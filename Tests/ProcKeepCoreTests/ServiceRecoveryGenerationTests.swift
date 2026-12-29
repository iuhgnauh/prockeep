import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

private struct SupervisorTestTimeout: Error {}

// MARK: - Generation-aware test helpers

private struct StartOutcome: Sendable, Equatable {
    let generation: UInt64
    let failure: AttemptFailure?
}

private enum AttemptFailure: Sendable, Equatable {
    case staleRecovery
    case explicitlyStopped
    case alreadyRunning
    case other
}

private func attemptFailure(_ error: Error) -> AttemptFailure {
    guard let error = error as? ProcessSupervisorError else { return .other }
    switch error {
    case .staleRecovery: return .staleRecovery
    case .explicitlyStopped: return .explicitlyStopped
    case .alreadyRunning: return .alreadyRunning
    default: return .other
    }
}

private final class AttemptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [StartOutcome] = []

    var values: [StartOutcome] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func append(_ entry: StartOutcome) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }
}

private final class StateEventLog: @unchecked Sendable {
    struct Event: Sendable {
        let generation: UInt64
        let state: RuntimeState
        let origin: ServiceStartOrigin?
    }

    private let lock = NSLock()
    private var events: [Event] = []

    var values: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func append(_ event: Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func waitFor(
        timeout: TimeInterval = 5,
        matching predicate: @escaping @Sendable (Event) -> Bool
    ) async -> Event? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let match = values.first(where: predicate) {
                return match
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return values.first(where: predicate)
    }
}

private func waitUntilCondition(
    timeout: TimeInterval = 5,
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if Task.isCancelled { return condition() }
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func isBackoff(_ state: RuntimeState) -> Bool {
    if case .backoff = state { return true }
    return false
}

private func isFailed(_ state: RuntimeState) -> Bool {
    if case .failed = state { return true }
    return false
}

private func failedExitStatus(_ state: RuntimeState) -> Int32? {
    switch state {
    case .failed(let error):
        return error.exitStatus
    case .backoff(_, _, let lastExitStatus, _):
        return lastExitStatus
    default:
        return nil
    }
}

private func makeDaemonSpec(
    id: String,
    script: URL,
    restartPolicy: ServiceRestartPolicy,
    counter: URL,
    generation: Int
) -> DaemonSpec {
    DaemonSpec(
        id: id,
        name: id,
        executable: "/bin/sh",
        arguments: [script.path],
        environment: [
            "TMP_COUNTER": counter.path,
            "TEST_GENERATION": String(generation)
        ],
        restartPolicy: restartPolicy
    )
}

private func counterScript(exitStatus: Int32, output: String) -> String {
    return """
    #!/bin/sh
    echo "$$:${TEST_GENERATION:-unknown}" >> "$TMP_COUNTER"
    echo "\(output)" >&2
    exit \(exitStatus)
    """
}

private let successfulCounterScript = """
#!/bin/sh
echo "$$:${TEST_GENERATION:-unknown}" >> "$TMP_COUNTER"
exit 0
"""


private func counterGenerations(_ url: URL) -> [Int] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(separator: "\n").compactMap { line in
        guard let suffix = line.split(separator: ":").last else { return nil }
        return Int(suffix)
    }
}

/// Blocks a coordinator startService callback before it reaches the
/// supervisor, so a stale attempt can be released after a newer generation
/// already started and failed.
private final class StartServiceGate: @unchecked Sendable {
    private let lock = NSLock()
    private let enteredSignal = BoundedSignal()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var aborted = false

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }

    func noteEntered() {
        enteredSignal.fire()
    }

    func waitUntilEntered(timeout: TimeInterval = 5) async -> Bool {
        await enteredSignal.wait(timeout: timeout)
    }

    /// Returns false when the test aborted cleanup instead of releasing the
    /// stale attempt it expects to run.
    func blockUntilReleased(timeout: TimeInterval = 15) -> Bool {
        _ = releaseSemaphore.wait(timeout: .now() + timeout)
        return !isAborted
    }

    func release() {
        releaseSemaphore.signal()
    }

    func abort() {
        lock.lock()
        aborted = true
        lock.unlock()
        releaseSemaphore.signal()
    }
}

/// Stalls the coordinator's daemonProvider lookup for a chosen call so a user
/// start can race the delayed retry decision.
private final class DaemonProviderGate: @unchecked Sendable {
    private let lock = NSLock()
    private let blockedSignal = BoundedSignal()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var callCount = 0
    private var didBlock = false
    private var aborted = false

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }

    func nextCall() -> Int {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        return callCount
    }

    func blockIfNeeded(call: Int, target: Int) {
        lock.lock()
        let shouldBlock = !aborted && !didBlock && call == target
        if shouldBlock {
            didBlock = true
        }
        lock.unlock()
        guard shouldBlock else { return }
        blockedSignal.fire()
        _ = releaseSemaphore.wait(timeout: .now() + 15)
    }

    func waitUntilBlocked(timeout: TimeInterval = 5) async -> Bool {
        await blockedSignal.wait(timeout: timeout)
    }

    func release() {
        releaseSemaphore.signal()
    }

    func abort() {
        lock.lock()
        aborted = true
        lock.unlock()
        releaseSemaphore.signal()
    }
}

@Suite("ServiceRecoveryGenerationTests")
struct ServiceRecoveryGenerationTests {
    /// Two generations fail with the exact same ServiceError. Gen1's failure
    /// notification and retry are delayed until after Gen2 failed; the stale
    /// events must not cancel Gen2's retry task or leave the service in .backoff.
    @Test func identicalFailureAcrossGenerationsDoesNotStallRetry() async throws {
        let fixture = try makeGenerationFixture("identical-failure")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "identical"
        let counter = fixture.base.appendingPathComponent("counter.log")
        let failingScript = try makeScript(
            fixture,
            name: "identical-fail",
            body: counterScript(exitStatus: 1, output: "identical-boom")
        )
        let firstSpec = makeDaemonSpec(
            id: id,
            script: failingScript,
            restartPolicy: .onFailure,
            counter: counter,
            generation: 1
        )

        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 2, backoff: [0.3, 0.3], stableUptime: 60)
        )
        defer { coordinator.stop() }
        let gate = StartServiceGate()
        let attempts = AttemptLog()
        defer { gate.abort() }
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in requestedID == id ? firstSpec : nil },
            startService: { _, generation in
                if gate.isAborted { throw SupervisorTestTimeout() }
                if generation == 1 {
                    gate.noteEntered()
                    guard gate.blockUntilReleased() else { throw SupervisorTestTimeout() }
                }
                if gate.isAborted { throw SupervisorTestTimeout() }
                let spec = makeDaemonSpec(
                    id: id,
                    script: failingScript,
                    restartPolicy: .onFailure,
                    counter: counter,
                    generation: Int(generation)
                )
                do {
                    try await supervisor.start(daemon: spec, origin: .recovery(expectedGeneration: generation))
                    attempts.append(StartOutcome(generation: generation, failure: nil))
                } catch {
                    attempts.append(StartOutcome(generation: generation, failure: attemptFailure(error)))
                    throw error
                }
            }
        )

        let stateLog = StateEventLog()
        supervisor.onStateChange { changedID, generation, state, origin in
            guard changedID == id else { return }
            stateLog.append(.init(generation: generation, state: state, origin: origin))
        }

        do {
            try await supervisor.start(daemon: firstSpec)
            guard await stateLog.waitFor(matching: { $0.generation == 1 && isBackoff($0.state) }) != nil else {
                Issue.record("Gen1 never entered backoff")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }
            guard await gate.waitUntilEntered() else {
                Issue.record("Gen1 retry never reached startService")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }

            // Gen2 fails with the exact same exit status and log line while the
            // Gen1 retry is still suspended before touching the supervisor.
            let secondSpec = makeDaemonSpec(
                id: id,
                script: failingScript,
                restartPolicy: .onFailure,
                counter: counter,
                generation: 2
            )
            try await supervisor.start(daemon: secondSpec)
            guard let gen2Failure = await stateLog.waitFor(matching: { $0.generation == 2 && isFailed($0.state) }),
                  case .failed(let identicalError) = gen2Failure.state else {
                Issue.record("Gen2 never reported its failure")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }
            guard let gen2Backoff = await stateLog.waitFor(matching: { $0.generation == 2 && isBackoff($0.state) }) else {
                Issue.record("Gen2 never entered backoff")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }
            #expect(supervisor.state(for: id) == gen2Backoff.state)

            // Deliver Gen1's failure and exit notifications after Gen2 already
            // failed with an equal error. They are stale and must be dropped.
            coordinator.handleStateForTesting(
                id: id,
                generation: 1,
                state: .failed(identicalError),
                origin: .user
            )
            coordinator.handleUnexpectedExitForTesting(id: id, generation: 1, error: identicalError)
            #expect(supervisor.state(for: id) == gen2Backoff.state)

            // Release the stale Gen1 retry: it must observe the newer generation.
            gate.release()
            guard await waitUntilCondition(timeout: 5, {
                attempts.values.contains { $0.generation == 1 }
            }) else {
                Issue.record("Stale Gen1 retry never completed")
                await supervisor.stop(id: id)
                return
            }
            #expect(attempts.values.contains { $0.generation == 1 && $0.failure == .staleRecovery })

            // Gen2's retry cadence must still run to completion.
            guard await waitUntilCondition(timeout: 8, { isFailed(supervisor.state(for: id)) }) else {
                let events = stateLog.values.suffix(14).map { "\($0.generation):\($0.state)" }
                Issue.record("Service stuck in \(supervisor.state(for: id)) events=\(events) attempts=\(attempts.values) counter=\(counterGenerations(counter))")
                await supervisor.stop(id: id)
                return
            }
            #expect(failedExitStatus(supervisor.state(for: id)) == 1)
            #expect(attempts.values.contains { $0.generation == 2 && $0.failure == nil })
            // The script records the generation that authorized each start: the
            // user started generations 1 and 2; the retries authorized by the
            // Gen2 and Gen3 backoff entries spawn with labels 2 and 3.
            #expect(counterGenerations(counter) == [1, 2, 2, 3])
        } catch {
            gate.abort()
            await supervisor.stop(id: id)
            throw error
        }
        gate.abort()
        await supervisor.stop(id: id)
    }

    /// Gen1's stalled retry decision (daemonProvider window) resumes after Gen2
    /// failed with a different exit code. It must be rejected as stale and must
    /// not overwrite Gen2's failure or spawn a process for Gen1.
    @Test func staleRecoveryCannotOverwriteNewerDifferentFailure() async throws {
        let fixture = try makeGenerationFixture("different-failure")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "different"
        let counter = fixture.base.appendingPathComponent("counter.log")
        let oneScript = try makeScript(
            fixture,
            name: "exit-one",
            body: counterScript(exitStatus: 1, output: "boom-one")
        )
        let threeScript = try makeScript(
            fixture,
            name: "exit-three",
            body: counterScript(exitStatus: 3, output: "boom-three")
        )
        let firstSpec = makeDaemonSpec(
            id: id,
            script: oneScript,
            restartPolicy: .onFailure,
            counter: counter,
            generation: 1
        )
        let secondSpec = makeDaemonSpec(
            id: id,
            script: threeScript,
            restartPolicy: .onFailure,
            counter: counter,
            generation: 2
        )

        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 2, backoff: [0.3, 0.3], stableUptime: 60)
        )
        defer { coordinator.stop() }
        let providerGate = DaemonProviderGate()
        let attempts = AttemptLog()
        defer { providerGate.abort() }
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in
                guard requestedID == id else { return nil }
                let call = providerGate.nextCall()
                // Calls 1 and 2 are the .failed state change and its duplicate
                // exit notification; both schedule/verify the backoff. Call 3 is
                // the delayed attemptRestart decision for Gen1.
                providerGate.blockIfNeeded(call: call, target: 3)
                return providerGate.isAborted ? nil : secondSpec
            },
            startService: { _, generation in
                if providerGate.isAborted { throw SupervisorTestTimeout() }
                let script = generation == 1 ? oneScript : threeScript
                let spec = makeDaemonSpec(
                    id: id,
                    script: script,
                    restartPolicy: .onFailure,
                    counter: counter,
                    generation: Int(generation)
                )
                do {
                    try await supervisor.start(daemon: spec, origin: .recovery(expectedGeneration: generation))
                    attempts.append(StartOutcome(generation: generation, failure: nil))
                } catch {
                    attempts.append(StartOutcome(generation: generation, failure: attemptFailure(error)))
                    throw error
                }
            }
        )

        let stateLog = StateEventLog()
        supervisor.onStateChange { changedID, generation, state, origin in
            guard changedID == id else { return }
            stateLog.append(.init(generation: generation, state: state, origin: origin))
        }

        do {
            try await supervisor.start(daemon: firstSpec)
            guard await stateLog.waitFor(matching: { $0.generation == 1 && isBackoff($0.state) }) != nil else {
                Issue.record("Gen1 never entered backoff")
                providerGate.abort()
                await supervisor.stop(id: id)
                return
            }
            guard await providerGate.waitUntilBlocked() else {
                Issue.record("Gen1 retry decision never reached daemonProvider")
                providerGate.abort()
                await supervisor.stop(id: id)
                return
            }

            // Gen2 fails with a different exit code while Gen1's retry is stalled.
            try await supervisor.start(daemon: secondSpec)
            guard let gen2Failure = await stateLog.waitFor(matching: { $0.generation == 2 && isFailed($0.state) }) else {
                Issue.record("Gen2 never reported its failure")
                providerGate.abort()
                await supervisor.stop(id: id)
                return
            }
            #expect(failedExitStatus(gen2Failure.state) == 3)

            providerGate.release()
            guard await waitUntilCondition(timeout: 5, {
                attempts.values.contains { $0.generation == 1 }
            }) else {
                Issue.record("Stale Gen1 recovery never completed")
                await supervisor.stop(id: id)
                return
            }
            #expect(attempts.values.contains { $0.generation == 1 && $0.failure == .staleRecovery })

            guard let gen2Backoff = await stateLog.waitFor(matching: {
                $0.generation == 2 && isBackoff($0.state)
            }) else {
                Issue.record("Gen2 failure did not schedule its retry")
                await supervisor.stop(id: id)
                return
            }
            #expect(failedExitStatus(gen2Backoff.state) == 3)
            #expect(stateLog.values.allSatisfy { event in
                !(event.generation >= 2 && failedExitStatus(event.state) == 1)
            })

            guard await waitUntilCondition(timeout: 8, { isFailed(supervisor.state(for: id)) }) else {
                Issue.record("Gen2 retries did not settle in .failed: \(supervisor.state(for: id))")
                await supervisor.stop(id: id)
                return
            }
            #expect(failedExitStatus(supervisor.state(for: id)) == 3)
            #expect(attempts.values.contains { $0.generation == 2 && $0.failure == nil })
            #expect(counterGenerations(counter).filter { $0 == 1 }.count == 1)
        } catch {
            providerGate.abort()
            await supervisor.stop(id: id)
            throw error
        }
        providerGate.abort()
        await supervisor.stop(id: id)
    }

    /// The old retry is suspended before startService. While it is suspended the
    /// user starts a new generation that exits cleanly; releasing the old retry
    /// must throw staleRecovery, spawn nothing, and leave the stopped state alone.
    @Test func staleAttemptRestartCannotDisturbCleanUserStart() async throws {
        let fixture = try makeGenerationFixture("clean-user-start")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "clean-start"
        let counter = fixture.base.appendingPathComponent("counter.log")
        let failingScript = try makeScript(
            fixture,
            name: "clean-fail",
            body: counterScript(exitStatus: 1, output: "clean-boom")
        )
        let successScript = try makeScript(
            fixture,
            name: "clean-success",
            body: successfulCounterScript
        )
        let failingSpec = makeDaemonSpec(
            id: id,
            script: failingScript,
            restartPolicy: .onFailure,
            counter: counter,
            generation: 1
        )

        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 3, backoff: [0.2, 0.2], stableUptime: 60)
        )
        defer { coordinator.stop() }
        let gate = StartServiceGate()
        let attempts = AttemptLog()
        defer { gate.abort() }
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in requestedID == id ? failingSpec : nil },
            startService: { _, generation in
                if gate.isAborted { throw SupervisorTestTimeout() }
                if generation == 1 {
                    gate.noteEntered()
                    guard gate.blockUntilReleased() else { throw SupervisorTestTimeout() }
                }
                if gate.isAborted { throw SupervisorTestTimeout() }
                let spec = makeDaemonSpec(
                    id: id,
                    script: failingScript,
                    restartPolicy: .onFailure,
                    counter: counter,
                    generation: Int(generation)
                )
                do {
                    try await supervisor.start(daemon: spec, origin: .recovery(expectedGeneration: generation))
                    attempts.append(StartOutcome(generation: generation, failure: nil))
                } catch {
                    attempts.append(StartOutcome(generation: generation, failure: attemptFailure(error)))
                    throw error
                }
            }
        )

        let stateLog = StateEventLog()
        supervisor.onStateChange { changedID, generation, state, origin in
            guard changedID == id else { return }
            stateLog.append(.init(generation: generation, state: state, origin: origin))
        }

        do {
            try await supervisor.start(daemon: failingSpec)
            guard await stateLog.waitFor(matching: { $0.generation == 1 && isBackoff($0.state) }) != nil,
                  await gate.waitUntilEntered() else {
                Issue.record("Gen1 retry was not suspended before startService")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }

            let successSpec = makeDaemonSpec(
                id: id,
                script: successScript,
                restartPolicy: .onFailure,
                counter: counter,
                generation: 2
            )
            try await supervisor.start(daemon: successSpec)
            guard await stateLog.waitFor(matching: { $0.generation == 2 && $0.state == .stopped }) != nil else {
                Issue.record("New generation never exited cleanly")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }
            #expect(supervisor.state(for: id) == .stopped)

            gate.release()
            guard await waitUntilCondition(timeout: 5, {
                attempts.values.contains { $0.generation == 1 }
            }) else {
                Issue.record("Stale Gen1 retry never completed")
                await supervisor.stop(id: id)
                return
            }
            #expect(attempts.values.contains { $0.generation == 1 && $0.failure == .staleRecovery })
            #expect(supervisor.state(for: id) == .stopped)
            #expect(counterGenerations(counter) == [1, 2])

            // Give a wrong implementation time to spawn a retry after the stale start.
            try? await Task.sleep(nanoseconds: 500_000_000)
            #expect(counterGenerations(counter) == [1, 2])
            #expect(supervisor.state(for: id) == .stopped)
        } catch {
            gate.abort()
            await supervisor.stop(id: id)
            throw error
        }
        gate.abort()
        await supervisor.stop(id: id)
    }

    /// Same as above, but the new generation fails and is already waiting in its
    /// own .backoff when the old retry is released. The old retry must not cancel
    /// the new retry task or overwrite the new backoff.
    @Test func staleAttemptRestartCannotDisturbNewGenerationBackoff() async throws {
        let fixture = try makeGenerationFixture("new-backoff")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "new-backoff"
        let counter = fixture.base.appendingPathComponent("counter.log")
        let failingScript = try makeScript(
            fixture,
            name: "backoff-fail",
            body: counterScript(exitStatus: 1, output: "backoff-boom")
        )
        let failingSpec = makeDaemonSpec(
            id: id,
            script: failingScript,
            restartPolicy: .onFailure,
            counter: counter,
            generation: 1
        )

        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 1, backoff: [0.2, 0.2], stableUptime: 60)
        )
        defer { coordinator.stop() }
        let gate = StartServiceGate()
        let attempts = AttemptLog()
        defer { gate.abort() }
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in requestedID == id ? failingSpec : nil },
            startService: { _, generation in
                if gate.isAborted { throw SupervisorTestTimeout() }
                if generation == 1 {
                    gate.noteEntered()
                    guard gate.blockUntilReleased() else { throw SupervisorTestTimeout() }
                }
                if gate.isAborted { throw SupervisorTestTimeout() }
                let spec = makeDaemonSpec(
                    id: id,
                    script: failingScript,
                    restartPolicy: .onFailure,
                    counter: counter,
                    generation: Int(generation)
                )
                do {
                    try await supervisor.start(daemon: spec, origin: .recovery(expectedGeneration: generation))
                    attempts.append(StartOutcome(generation: generation, failure: nil))
                } catch {
                    attempts.append(StartOutcome(generation: generation, failure: attemptFailure(error)))
                    throw error
                }
            }
        )

        let stateLog = StateEventLog()
        supervisor.onStateChange { changedID, generation, state, origin in
            guard changedID == id else { return }
            stateLog.append(.init(generation: generation, state: state, origin: origin))
        }

        do {
            try await supervisor.start(daemon: failingSpec)
            guard await stateLog.waitFor(matching: { $0.generation == 1 && isBackoff($0.state) }) != nil,
                  await gate.waitUntilEntered() else {
                Issue.record("Gen1 retry was not suspended before startService")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }

            let secondSpec = makeDaemonSpec(
                id: id,
                script: failingScript,
                restartPolicy: .onFailure,
                counter: counter,
                generation: 2
            )
            try await supervisor.start(daemon: secondSpec)
            guard let gen2Backoff = await stateLog.waitFor(matching: {
                $0.generation == 2 && isBackoff($0.state)
            }) else {
                Issue.record("New generation never entered backoff")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }
            #expect(supervisor.state(for: id) == gen2Backoff.state)

            gate.release()
            guard await waitUntilCondition(timeout: 5, {
                attempts.values.contains { $0.generation == 1 }
            }) else {
                Issue.record("Stale Gen1 retry never completed")
                await supervisor.stop(id: id)
                return
            }
            #expect(attempts.values.contains { $0.generation == 1 && $0.failure == .staleRecovery })

            // The new generation's retry still runs and exhausts maxAttempts.
            guard await waitUntilCondition(timeout: 8, { isFailed(supervisor.state(for: id)) }) else {
                Issue.record("New generation retry was cancelled: \(supervisor.state(for: id))")
                await supervisor.stop(id: id)
                return
            }
            #expect(attempts.values.contains { $0.generation == 2 && $0.failure == nil })
            #expect(counterGenerations(counter).filter { $0 == 1 }.count == 1)
        } catch {
            gate.abort()
            await supervisor.stop(id: id)
            throw error
        }
        gate.abort()
        await supervisor.stop(id: id)
    }

    /// An old retry released after the user explicitly stopped the service must
    /// throw explicitlyStopped and leave the stopped state untouched.
    @Test func staleAttemptRestartCannotRestartExplicitlyStoppedService() async throws {
        let fixture = try makeGenerationFixture("explicit-stop")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "explicit-stop"
        let counter = fixture.base.appendingPathComponent("counter.log")
        let failingScript = try makeScript(
            fixture,
            name: "stop-fail",
            body: counterScript(exitStatus: 1, output: "stop-boom")
        )
        let failingSpec = makeDaemonSpec(
            id: id,
            script: failingScript,
            restartPolicy: .onFailure,
            counter: counter,
            generation: 1
        )

        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 3, backoff: [0.2, 0.2], stableUptime: 60)
        )
        defer { coordinator.stop() }
        let gate = StartServiceGate()
        let attempts = AttemptLog()
        defer { gate.abort() }
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in requestedID == id ? failingSpec : nil },
            startService: { _, generation in
                if gate.isAborted { throw SupervisorTestTimeout() }
                if generation == 1 {
                    gate.noteEntered()
                    guard gate.blockUntilReleased() else { throw SupervisorTestTimeout() }
                }
                if gate.isAborted { throw SupervisorTestTimeout() }
                let spec = makeDaemonSpec(
                    id: id,
                    script: failingScript,
                    restartPolicy: .onFailure,
                    counter: counter,
                    generation: Int(generation)
                )
                do {
                    try await supervisor.start(daemon: spec, origin: .recovery(expectedGeneration: generation))
                    attempts.append(StartOutcome(generation: generation, failure: nil))
                } catch {
                    attempts.append(StartOutcome(generation: generation, failure: attemptFailure(error)))
                    throw error
                }
            }
        )

        let stateLog = StateEventLog()
        supervisor.onStateChange { changedID, generation, state, origin in
            guard changedID == id else { return }
            stateLog.append(.init(generation: generation, state: state, origin: origin))
        }

        do {
            try await supervisor.start(daemon: failingSpec)
            guard await stateLog.waitFor(matching: { $0.generation == 1 && isBackoff($0.state) }) != nil,
                  await gate.waitUntilEntered() else {
                Issue.record("Gen1 retry was not suspended before startService")
                gate.abort()
                await supervisor.stop(id: id)
                return
            }

            await supervisor.stop(id: id)
            #expect(supervisor.state(for: id) == .stopped)

            gate.release()
            guard await waitUntilCondition(timeout: 5, {
                attempts.values.contains { $0.generation == 1 }
            }) else {
                Issue.record("Stale Gen1 retry never completed")
                await supervisor.stop(id: id)
                return
            }
            #expect(attempts.values.contains { $0.generation == 1 && $0.failure == .explicitlyStopped })
            #expect(supervisor.state(for: id) == .stopped)
            #expect(counterGenerations(counter) == [1])
        } catch {
            gate.abort()
            await supervisor.stop(id: id)
            throw error
        }
        gate.abort()
        await supervisor.stop(id: id)
    }

    /// A stable-reset timer that woke for an older generation can run after
    /// a newer generation took over. Applying it late must not clear the
    /// newer generation's retry attempt count; otherwise the service earns
    /// an extra retry beyond its maxAttempts budget.
    @Test func staleStableResetCannotResetNewerGenerationAttempts() async throws {
        let fixture = try makeGenerationFixture("stale-stable-reset")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "stable-reset"
        let failingSpec = DaemonSpec(
            id: id,
            name: id,
            executable: "/bin/sh",
            arguments: ["-c", "exit 1"],
            restartPolicy: .onFailure
        )
        let recoverySpec = DaemonSpec(
            id: id,
            name: id,
            executable: "/bin/sleep",
            arguments: ["30"],
            restartPolicy: .onFailure
        )
        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 1, backoff: [60], stableUptime: 60)
        )
        defer { coordinator.stop() }
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in requestedID == id ? recoverySpec : nil },
            startService: { _, _ in }
        )

        do {
            try await supervisor.start(daemon: failingSpec)
            guard await waitUntilCondition(timeout: 5, { isBackoff(supervisor.state(for: id)) }) else {
                Issue.record("first generation never entered backoff: \(supervisor.state(for: id))")
                await supervisor.stop(id: id)
                return
            }

            // This is exactly what the coordinator's delayed retry does: the
            // recovery start consumes the backoff generation while the
            // attempt count stays recorded for the running service.
            try await supervisor.start(daemon: recoverySpec, origin: .recovery(expectedGeneration: 1))
            guard case .running(let pid, _, _) = supervisor.state(for: id) else {
                Issue.record("recovery generation never started: \(supervisor.state(for: id))")
                await supervisor.stop(id: id)
                return
            }
            // Synchronously deliver the running notification the supervisor
            // just published, so the coordinator has accepted generation 2.
            coordinator.handleStateForTesting(
                id: id,
                generation: 2,
                state: .running(pid: pid, startedAt: Date(), startTimeSec: 0),
                origin: .recovery(expectedGeneration: 1)
            )

            // The generation-1 stable-reset timer wakes late, after generation
            // 2 already scheduled its own stable reset.
            coordinator.applyStableResetForTesting(id: id, generation: 1)

            // The current generation then fails once. maxAttempts=1 was
            // already consumed, so preserving the attempt count leaves the
            // service failed instead of scheduling another backoff.
            kill(pid, SIGKILL)
            let reenteredBackoff = await waitUntilCondition(timeout: 1, {
                isBackoff(supervisor.state(for: id))
            })
            #expect(
                !reenteredBackoff,
                "stale stable reset cleared the current generation's attempt count"
            )
            #expect(isFailed(supervisor.state(for: id)), "unexpected state \(supervisor.state(for: id))")
        } catch {
            await supervisor.stop(id: id)
            throw error
        }
        await supervisor.stop(id: id)
    }
}
