import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

// MARK: - Bounded synchronization primitives

/// One-shot signal that can be awaited with a timeout. The timeout and task
/// cancellation both wake the waiter instead of leaving it suspended forever.
final class BoundedSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func fire() {
        lock.lock()
        fired = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: true)
    }

    func wait(timeout: TimeInterval = 5) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if fired {
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                self.continuation = continuation
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.resumePending()
                }
            }
        } onCancel: { [self] in
            resumePending()
        }
    }

    private func resumePending() {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: false)
    }
}

/// Pauses the supervisor monitor queue at the validated exit-callback phase and

private final class ExitPauseHook: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseGate = DispatchSemaphore(value: 0)
    private let validatedSignal = BoundedSignal()
    private let committedSignal = BoundedSignal()
    private var blockedPID: pid_t?

    var firstPID: pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return blockedPID
    }

    func handle(_ phase: ProcessExitTestPhase, id: String, pid: pid_t, expectedID: String) {
        guard id == expectedID else { return }
        switch phase {
        case .validated:
            lock.lock()
            let shouldBlock = blockedPID == nil
            if shouldBlock {
                blockedPID = pid
            }
            lock.unlock()
            validatedSignal.fire()
            if shouldBlock {
                // Called from the dispatch monitor queue, never from async code.
                _ = releaseGate.wait(timeout: .now() + 15)
            }
        case .committed:
            lock.lock()
            let isBlockedPID = blockedPID == pid
            lock.unlock()
            if isBlockedPID {
                committedSignal.fire()
            }
        }
    }

    func waitUntilValidated(timeout: TimeInterval = 5) async -> Bool {
        await validatedSignal.wait(timeout: timeout)
    }

    func waitUntilCommitted(timeout: TimeInterval = 5) async -> Bool {
        await committedSignal.wait(timeout: timeout)
    }

    func release() {
        releaseGate.signal()
    }
}


private final class ExitEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ServiceError] = []
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    var values: [ServiceError] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func append(_ error: ServiceError) {
        lock.lock()
        events.append(error)
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume(returning: true)
        }
    }

    func waitForEvent(timeout: TimeInterval = 5) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if !events.isEmpty {
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                waiters.append(continuation)
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.wakeWaiters(with: false)
                }
            }
        } onCancel: { [self] in
            wakeWaiters(with: false)
        }
    }

    private func wakeWaiters(with value: Bool) {
        lock.lock()
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume(returning: value)
        }
    }
}

/// Waits for a .failed notification. A timeout or cancellation resumes the

private final class FailedStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<RuntimeState?, Never>?
    private var pending: RuntimeState?
    private var finished = false

    func offer(_ state: RuntimeState) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        if let continuation {
            self.continuation = nil
            finished = true
            lock.unlock()
            continuation.resume(returning: state)
        } else {
            pending = state
            lock.unlock()
        }
    }

    func wait() async -> RuntimeState? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<RuntimeState?, Never>) in
                lock.lock()
                if finished {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if let pending {
                    self.pending = nil
                    finished = true
                    lock.unlock()
                    continuation.resume(returning: pending)
                    return
                }
                self.continuation = continuation
                lock.unlock()
            }
        } onCancel: { [self] in
            cancel()
        }
    }

    func cancel() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        pending = nil
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: nil)
    }
}

private func waitForFailedState(
    _ supervisor: ProcessSupervisor,
    id: String,
    exitStatus: Int32,
    timeout: TimeInterval = 8
) async -> RuntimeState? {
    let probe = FailedStateProbe()
    supervisor.onStateChange { changedID, _, state, _ in
        guard changedID == id, case .failed(let error) = state, error.exitStatus == exitStatus else { return }
        probe.offer(state)
    }
    let current = supervisor.state(for: id)
    if case .failed(let error) = current, error.exitStatus == exitStatus {
        probe.offer(current)
    }
    let timeoutTask = Task {
        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
        probe.cancel()
    }
    let result = await probe.wait()
    timeoutTask.cancel()
    return result
}

// MARK: - Process fixtures

struct GenerationFixture {
    let base: URL
    let paths: XDGPaths
}

func makeGenerationFixture(_ name: String) throws -> GenerationFixture {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("prockeep-generation-\(name)-\(UUID().uuidString)", isDirectory: true)
    let paths = XDGPaths(
        configDir: base.appendingPathComponent("cfg"),
        dataDir: base.appendingPathComponent("data"),
        stateDir: base.appendingPathComponent("state"),
        cacheDir: base.appendingPathComponent("cache"),
        runtimeDir: base.appendingPathComponent("run")
    )
    try paths.ensureDirectoriesExist()
    return GenerationFixture(base: base, paths: paths)
}

@discardableResult
func makeScript(_ fixture: GenerationFixture, name: String, body: String) throws -> URL {
    let url = fixture.base.appendingPathComponent("\(name).sh")
    try body.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

// MARK: - Suites

@Suite("ProcessSupervisorExitGenerationTests")
struct ProcessSupervisorExitGenerationTests {
    @Test func explicitStopReapsExitedChildEvenWhenExitCallbackCannotRun() async throws {
        let fixture = try makeGenerationFixture("stop-reaps-zombie")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let hook = ExitPauseHook()
        supervisor.setProcessExitTestHook { phase, id, pid in
            hook.handle(phase, id: id, pid: pid, expectedID: "blocker")
        }
        defer { hook.release() }

        try await supervisor.start(daemon: DaemonSpec(id: "blocker", name: "blocker", executable: "/usr/bin/false"))
        guard await hook.waitUntilValidated() else {
            Issue.record("The monitor queue did not pause")
            return
        }

        try await supervisor.start(daemon: DaemonSpec(id: "victim", name: "victim", executable: "/usr/bin/true"))
        let pid = try #require(supervisor.state(for: "victim").pid)
        let deadline = ContinuousClock.now + .seconds(3)
        while ProcessTable.getProcessInfo(pid: pid)?.isZombie != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(ProcessTable.getProcessInfo(pid: pid)?.isZombie == true)
        await supervisor.stop(id: "victim")
        #expect(supervisor.state(for: "victim") == .stopped)
        #expect(ProcessTable.getProcessInfo(pid: pid) == nil)
        // Avoid leaking a zombie from the runner when testing an older implementation.
        var status: Int32 = 0
        _ = waitpid(pid, &status, WNOHANG)
        hook.release()
        #expect(await hook.waitUntilCommitted())
    }

    @Test func staleExitCallbackCannotOverwriteNewInstanceOrTriggerRetry() async throws {
        let fixture = try makeGenerationFixture("stale-exit")
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "generation"
        let hook = ExitPauseHook()
        let events = ExitEventLog()
        supervisor.onUnexpectedExit { _, _, error in
            events.append(error)
        }
        supervisor.setProcessExitTestHook { phase, callbackID, pid in
            hook.handle(phase, id: callbackID, pid: pid, expectedID: id)
        }
        defer { hook.release() }

        let oldScript = try makeScript(
            fixture,
            name: "old",
            body: "#!/bin/sh\nexit 1\n"
        )
        let oldSpec = DaemonSpec(
            id: id,
            name: id,
            executable: "/bin/sh",
            arguments: [oldScript.path],
            restartPolicy: .never
        )

        do {
            try await supervisor.start(daemon: oldSpec)
            guard await hook.waitUntilValidated() else {
                Issue.record("Timed out waiting for the old exit callback to validate")
                hook.release()
                await supervisor.stop(id: id)
                return
            }
            let oldPID = try #require(hook.firstPID)

            // The old callback is paused after its first check. Replace the
            // instance: a new PID, a new monitor source, and a new ledger record.
            await supervisor.stop(id: id)
            #expect(supervisor.state(for: id) == .stopped)

            let exitMarker = fixture.base.appendingPathComponent("exit-new-instance")
            let markerScript = try makeScript(
                fixture,
                name: "new",
                body: """
                #!/bin/sh
                deadline=$(( $(date +%s) + 20 ))
                while [ ! -f "$EXIT_MARKER" ] && [ "$(date +%s)" -lt "$deadline" ]; do
                  sleep 0.02
                done
                exit 7
                """
            )
            let newSpec = DaemonSpec(
                id: id,
                name: id,
                executable: "/bin/sh",
                arguments: [markerScript.path],
                environment: ["EXIT_MARKER": exitMarker.path],
                restartPolicy: .never
            )
            try await supervisor.start(daemon: newSpec)
            let newPID = try #require(supervisor.state(for: id).pid)
            #expect(newPID != oldPID)
            var ledger = StateLedger()
            supervisor.syncLedgerRecords(into: &ledger)
            #expect(ledger.supervisedProcesses[id]?.pid == newPID)

            hook.release()
            guard await hook.waitUntilCommitted() else {
                Issue.record("Timed out waiting for the stale exit callback to finish")
                await supervisor.stop(id: id)
                return
            }

            // The stale callback must neither publish .failed(old) nor remove the
            // new monitor. The new process is still running until its marker appears.
            #expect(supervisor.state(for: id).isRunning)
            #expect(supervisor.state(for: id).pid == newPID)
            #expect(ledger.supervisedProcesses[id]?.pid == newPID)
            #expect(events.values.isEmpty)

            // Let the new instance exit only after the stale callback was rejected;
            // the retained monitor must still deliver its real exit status.
            try Data().write(to: exitMarker)
            let failed = await waitForFailedState(supervisor, id: id, exitStatus: 7)
            #expect(failed != nil)
            guard await events.waitForEvent() else {
                Issue.record("Timed out waiting for the new instance exit notification")
                await supervisor.stop(id: id)
                return
            }
            #expect(events.values.map(\.exitStatus) == [7])
            #expect(!events.values.contains { $0.exitStatus == 1 })
        } catch {
            hook.release()
            await supervisor.stop(id: id)
            throw error
        }
        await supervisor.stop(id: id)
    }
}
