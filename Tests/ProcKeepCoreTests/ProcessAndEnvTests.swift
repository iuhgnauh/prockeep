import Foundation
import Testing
@testable import ProcKeepCore

@Suite("ProcessAndEnvTests")
struct ProcessAndEnvTests {
    @Test func supervisorSpawnsWithWorkingDirAndEnvAndRotatesLogs() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-proc-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        let workDir = base.appendingPathComponent("workdir")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths)
        let logURL = supervisor.logFileURL(for: "rotator")
        // Seed an oversized >10MB log file to test rotation
        let bigData = Data(repeating: 0x41, count: Int(ProcessSupervisor.maxLogFileBytes) + 64)
        try bigData.write(to: logURL)

        let daemon = DaemonSpec(
            id: "rotator",
            name: "Rotator",
            executable: "/bin/sh",
            arguments: ["-c", "pwd; echo $TEST_GLOBAL_ENV; sleep 0.2"],
            workingDirectory: workDir.path,
            restartPolicy: .never
        )
        let envCfg = EnvConfig(variables: [
            EnvItem(key: "TEST_GLOBAL_ENV", value: "prockeep_ok", enabled: true)
        ])

        try await supervisor.start(daemon: daemon, envConfig: envCfg)
        #expect(supervisor.state(for: "rotator").isRunning)
        #expect(FileManager.default.fileExists(atPath: logURL.appendingPathExtension("1").path))

        try? await Task.sleep(nanoseconds: 500_000_000)
        await supervisor.stop(id: "rotator")

        let logs = supervisor.readLogs(id: "rotator")
        #expect(logs.contains("prockeep_ok"))
        #expect(logs.contains("workdir"))
    }

    @Test func adoptAndRestoreKeepAwakePreservesEnabledAcrossStalePID() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-awake-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths)
        var ledger = StateLedger()
        ledger.keepAwake = KeepAwakeState(enabled: true, pid: 999_999, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        defer { supervisor.stopKeepAwake(ledger: &ledger) }

        supervisor.adoptKeepAwake(ledger: &ledger)
        #expect(ledger.keepAwake.enabled == true)
        #expect(ledger.keepAwake.pid == nil)
        #expect(supervisor.isKeepAwakeActive == false)

        try supervisor.restoreKeepAwakeIfNeeded(ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == true)
        #expect(ledger.keepAwake.enabled == true)
        let spawnedPID = try #require(ledger.keepAwake.pid)

        supervisor.stopKeepAwake(ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == false)
        #expect(ledger.keepAwake.enabled == false)
        #expect(ProcessTable.isProcessAlive(pid: spawnedPID) == false)

        try supervisor.restoreKeepAwakeIfNeeded(ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == false)
        #expect(ledger.keepAwake.enabled == false)
    }

    @Test func serviceLinkedKeepAwakeUsesLogicalORWithoutOverwritingManualPreference() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-service-awake-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let spec = DaemonSpec(
            id: "awake-worker",
            name: "Awake Worker",
            executable: "/bin/sleep",
            arguments: ["60"],
            restartPolicy: .never,
            preventSleep: true
        )
        let supervisor = ProcessSupervisor(paths: paths)
        var ledger = StateLedger()
        defer {
            supervisor.stopKeepAwake(ledger: &ledger)
        }

        // Running a preventSleep service activates caffeinate while manual Keep Awake remains false.
        try await supervisor.start(daemon: spec)
        try supervisor.syncKeepAwakeForServices(daemons: [spec], ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == true)
        #expect(ledger.keepAwake.enabled == false)
        #expect(supervisor.activeKeepAwakeServiceIDs(daemons: [spec]) == ["awake-worker"])

        // Explicitly setting manual Keep Awake off must NOT stop service-held caffeinate.
        try supervisor.setKeepAwake(false, daemons: [spec], ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == true)
        #expect(ledger.keepAwake.enabled == false)

        // Stopping the service releases caffeinate when manual Keep Awake is off.
        await supervisor.stop(id: spec.id)
        try supervisor.syncKeepAwakeForServices(daemons: [spec], ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == false)
        #expect(ledger.keepAwake.enabled == false)

        // When manual Keep Awake is on, stopping the service keeps caffeinate alive.
        try supervisor.setKeepAwake(true, daemons: [spec], ledger: &ledger)
        try await supervisor.start(daemon: spec)
        try supervisor.syncKeepAwakeForServices(daemons: [spec], ledger: &ledger)
        await supervisor.stop(id: spec.id)
        try supervisor.syncKeepAwakeForServices(daemons: [spec], ledger: &ledger)
        #expect(supervisor.isKeepAwakeActive == true)
        #expect(ledger.keepAwake.enabled == true)
    }

    @Test func envPlannerEscapingAndExportScripts() {
        let cfg = EnvConfig(variables: [
            EnvItem(key: "API_TOKEN", value: "abc'def", enabled: true),
            EnvItem(key: "DISABLED_VAR", value: "ignored", enabled: false)
        ])
        let zsh = EnvPlanner.generateExportScript(from: cfg, shell: "zsh")
        #expect(zsh == "export API_TOKEN='abc'\"'\"'def'")
        let fish = EnvPlanner.generateExportScript(from: cfg, shell: "fish")
        #expect(fish == "set -gx API_TOKEN 'abc\\'def'")

        let launchDiff = EnvPlanner.calculateLaunchctlDiff(previous: EnvConfig(), current: cfg)
        #expect(launchDiff.toSet == ["API_TOKEN": "abc'def"])
        #expect(launchDiff.toUnset.isEmpty)

        // Passing previous: EnvConfig() preserves disabled entries without calling unsetenv.
        let disabledOnly = EnvConfig(variables: [
            EnvItem(key: "PROCKEEP_SHOULD_NOT_UNSET", value: "1", enabled: false)
        ])
        let launchRes = EnvPlanner.applyAllToLaunchctl(previous: EnvConfig(), current: disabledOnly)
        #expect(launchRes.applied == 0)
        #expect(launchRes.unset == 0)
        #expect(launchRes.failed.isEmpty)
    }

    @Test func serviceRecoveryCoordinatorRetriesOnFailureAndStopsAtMaxAttempts() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-recovery-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths)
        let spec = DaemonSpec(
            id: "crasher",
            name: "Crasher",
            executable: "/bin/sh",
            arguments: ["-c", "exit 1"],
            restartPolicy: .onFailure
        )

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var value: Int { lock.withLock { count } }
            func increment() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let attemptsCounter = Counter()
        let failedAfterTwoAttempts = BoundedSignal()
        let unexpectedExtraAttempt = BoundedSignal()
        supervisor.onStateChange { id, _, state, _ in
            if id == "crasher", case .failed = state, attemptsCounter.value == 2 {
                failedAfterTwoAttempts.fire()
            }
        }
        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(maxAttempts: 2, backoff: [0.05, 0.05], stableUptime: 1.0)
        )
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { id in id == "crasher" ? spec : nil },
            startService: { _, generation in
                if attemptsCounter.increment() > 2 { unexpectedExtraAttempt.fire() }
                try await supervisor.start(
                    daemon: spec,
                    origin: .recovery(expectedGeneration: generation)
                )
            }
        )
        defer { coordinator.stop() }

        try await supervisor.start(daemon: spec)
        let settled = await failedAfterTwoAttempts.wait()
        let state = supervisor.state(for: "crasher")
        #expect(settled, "Attempts: \(attemptsCounter.value); state: \(state)")
        #expect(!(await unexpectedExtraAttempt.wait(timeout: 0.3)))
        #expect(attemptsCounter.value == 2)
        #expect(state.label == "failed")
    }
}

// MARK: - Process supervisor serialization and stop/start race tests

private struct StateWaitTimeout: Error {}

private final class RuntimeStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<RuntimeState?, Never>?
    private var pending: RuntimeState?

    func offer(_ state: RuntimeState) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: state)
        } else {
            pending = state
            lock.unlock()
        }
    }

    func wait() async -> RuntimeState? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let pending {
                self.pending = nil
                lock.unlock()
                continuation.resume(returning: pending)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func cancelWait() {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: nil)
    }
}

private func waitForRuntimeState(
    supervisor: ProcessSupervisor,
    id: String,
    timeoutNanoseconds: UInt64 = 5_000_000_000,
    matching predicate: @escaping @Sendable (RuntimeState) -> Bool
) async throws -> RuntimeState {
    let probe = RuntimeStateProbe()
    supervisor.onStateChange { changedID, _, state, _ in
        guard changedID == id, predicate(state) else { return }
        probe.offer(state)
    }
    let current = supervisor.state(for: id)
    if predicate(current) {
        probe.offer(current)
    }
    let waited: RuntimeState? = await withTaskGroup(of: RuntimeState?.self) { group in
        group.addTask { await probe.wait() }
        group.addTask {
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            probe.cancelWait()
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
    guard let waited else { throw StateWaitTimeout() }
    return waited
}

private struct ProcessTestFixture: Sendable {
    let base: URL
    let paths: XDGPaths
    let script: URL
    let counter: URL
}

private let longRunningServiceScript = """
#!/bin/sh
echo $$ >> "$TMP_COUNTER"
exec /bin/sleep 30
"""

private let gracefulStopServiceScript = """
#!/bin/sh
echo $$ >> "$TMP_COUNTER"
trap 'sleep 0.4; exit 0' TERM
while :; do sleep 0.05; done
"""

private let crashingServiceScript = """
#!/bin/sh
echo $$ >> "$TMP_COUNTER"
exit 1
"""

private func makeProcessFixture(name: String, scriptBody: String) throws -> ProcessTestFixture {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("prockeep-supervisor-\(name)-\(UUID().uuidString)", isDirectory: true)
    let paths = XDGPaths(
        configDir: base.appendingPathComponent("cfg"),
        dataDir: base.appendingPathComponent("data"),
        stateDir: base.appendingPathComponent("state"),
        cacheDir: base.appendingPathComponent("cache"),
        runtimeDir: base.appendingPathComponent("run")
    )
    try paths.ensureDirectoriesExist()
    let script = base.appendingPathComponent("service.sh")
    let counter = base.appendingPathComponent("counter.log")
    try scriptBody.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return ProcessTestFixture(base: base, paths: paths, script: script, counter: counter)
}

private func makeServiceSpec(
    id: String,
    fixture: ProcessTestFixture,
    restartPolicy: ServiceRestartPolicy = .never
) -> DaemonSpec {
    DaemonSpec(
        id: id,
        name: id,
        executable: "/bin/sh",
        arguments: [fixture.script.path],
        environment: ["TMP_COUNTER": fixture.counter.path],
        restartPolicy: restartPolicy
    )
}

private func counterLineCount(_ url: URL) -> Int {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
    return text.split(separator: "\n").count
}

private func waitForCounter(_ url: URL, atLeast expected: Int, timeout: TimeInterval = 3) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while counterLineCount(url) < expected {
        guard Date() < deadline else { throw StateWaitTimeout() }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

/// Tracks only services this test started and stops them through the
/// supervisor's lifecycle. Cleanup never inspects log/counter files for PIDs:
/// a raw PID from a log can belong to an exited, reaped, or unrelated process.
private final class SupervisorTestLifecycle: @unchecked Sendable {
    private let supervisor: ProcessSupervisor
    private let lock = NSLock()
    private var trackedIDs: [String] = []
    private var cleaned = false

    init(supervisor: ProcessSupervisor) {
        self.supervisor = supervisor
    }

    func track(_ id: String) {
        lock.lock()
        if !trackedIDs.contains(id) {
            trackedIDs.append(id)
        }
        lock.unlock()
    }

    /// Synchronous lock scope so async cleanup does not call NSLock directly.
    private func takeTrackedIDsIfNeeded() -> [String]? {
        lock.lock()
        defer { lock.unlock() }
        guard !cleaned else { return nil }
        cleaned = true
        return trackedIDs
    }

    /// Idempotent: after the first cleanup no signal is sent again, so an
    /// already-exited and reaped child cannot be targeted a second time.
    func cleanup() async {
        guard let ids = takeTrackedIDsIfNeeded() else { return }
        await supervisor.stopAll(ids: ids)
    }
}

private func withSupervisorCleanup(
    _ lifecycle: SupervisorTestLifecycle,
    _ body: () async throws -> Void
) async throws {
    do {
        try await body()
    } catch {
        await lifecycle.cleanup()
        throw error
    }
    await lifecycle.cleanup()
}

@Suite("ProcessSupervisorSerializationTests")
struct ProcessSupervisorSerializationTests {
    @Test func concurrentStartsSpawnExactlyOneInstance() async throws {
        let fixture = try makeProcessFixture(name: "double-start", scriptBody: longRunningServiceScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)

        try await withSupervisorCleanup(lifecycle) {
            for iteration in 0..<5 {
                let id = "double-start-\(iteration)"
                let spec = makeServiceSpec(id: id, fixture: fixture)
                lifecycle.track(id)
                let tasks = (0..<6).map { _ in
                    Task { try await supervisor.start(daemon: spec) }
                }
                var successes = 0
                var alreadyRunning = 0
                for task in tasks {
                    do {
                        try await task.value
                        successes += 1
                    } catch ProcessSupervisorError.alreadyRunning {
                        alreadyRunning += 1
                    } catch {
                        Issue.record("Unexpected start error: \(error)")
                    }
                }
                #expect(successes == 1, "expected exactly one successful start in iteration \(iteration), got \(successes)")
                #expect(alreadyRunning == 5, "expected five alreadyRunning errors in iteration \(iteration), got \(alreadyRunning)")
                #expect(supervisor.state(for: id).isRunning)
                try await waitForCounter(fixture.counter, atLeast: iteration + 1)
                #expect(
                    counterLineCount(fixture.counter) == iteration + 1,
                    "expected one spawned instance per iteration, counter has \(counterLineCount(fixture.counter)) lines"
                )
                await supervisor.stop(id: id)
            }
        }
    }

    @Test func startQueuedDuringStopFinishesWithNewPID() async throws {
        let fixture = try makeProcessFixture(name: "stop-start", scriptBody: gracefulStopServiceScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let spec = makeServiceSpec(id: "stop-start", fixture: fixture)
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)
        lifecycle.track("stop-start")

        try await withSupervisorCleanup(lifecycle) {
            try await supervisor.start(daemon: spec)
            let firstPID = try #require(supervisor.state(for: "stop-start").pid)

            let stopTask = Task { await supervisor.stop(id: "stop-start") }
            _ = try await waitForRuntimeState(
                supervisor: supervisor,
                id: "stop-start",
                matching: { $0 == .stopping }
            )
            let startTask = Task { try await supervisor.start(daemon: spec) }
            try await startTask.value
            await stopTask.value

            let finalState = supervisor.state(for: "stop-start")
            let secondPID = try #require(finalState.pid)
            #expect(finalState.isRunning)
            #expect(secondPID != firstPID)

            try await Task.sleep(nanoseconds: 300_000_000)
            guard case .running(let stablePID, _, _) = supervisor.state(for: "stop-start") else {
                Issue.record("New process state was overwritten after stop completed: \(supervisor.state(for: "stop-start"))")
                return
            }
            #expect(stablePID == secondPID)
            #expect(!ProcessTable.isProcessAlive(pid: firstPID))
        }
    }
}

/// Exercises the lifecycle cleanup directly, including the paths that used to
/// fall back to killing whatever PID happened to be recorded in a log.
@Suite("SupervisorTestLifecycleTests")
struct SupervisorTestLifecycleTests {
    private struct InjectedTestFailure: Error {}

    @Test func cleanupStopsTrackedServiceWhenBodyThrowsEarly() async throws {
        let fixture = try makeProcessFixture(name: "early-failure", scriptBody: longRunningServiceScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)
        let id = "early-failure"
        let spec = makeServiceSpec(id: id, fixture: fixture)
        var spawnedPID: Int32?

        do {
            try await withSupervisorCleanup(lifecycle) {
                lifecycle.track(id)
                try await supervisor.start(daemon: spec)
                spawnedPID = supervisor.state(for: id).pid
                throw InjectedTestFailure()
            }
            Issue.record("Expected the injected failure to escape")
        } catch is InjectedTestFailure {
            // Expected: cleanup must run before the error is rethrown.
        }

        #expect(supervisor.state(for: id) == .stopped)
        let pid = try #require(spawnedPID)
        #expect(!ProcessTable.isProcessAlive(pid: pid))
    }

    @Test func cleanupAfterNormalExitAndRepeatedCleanupSendNoFurtherSignals() async throws {
        let fixture = try makeProcessFixture(name: "normal-exit", scriptBody: "#!/bin/sh\nexit 0\n")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)
        let id = "normal-exit"
        lifecycle.track(id)

        try await supervisor.start(daemon: makeServiceSpec(id: id, fixture: fixture))
        _ = try await waitForRuntimeState(
            supervisor: supervisor,
            id: id,
            matching: { $0 == .stopped }
        )
        #expect(supervisor.state(for: id) == .stopped)

        await lifecycle.cleanup()
        await lifecycle.cleanup()
        #expect(supervisor.state(for: id) == .stopped)
    }

    @Test func cleanupIgnoresPIDsRecordedInLogsAndKeepsForeignProcessAlive() async throws {
        let fixture = try makeProcessFixture(name: "foreign-pid", scriptBody: longRunningServiceScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)

        // A process this test owns but the supervisor does not manage. Its PID is
        // written where the old cleanup used to look for PIDs to SIGKILL.
        let foreign = Process()
        foreign.executableURL = URL(fileURLWithPath: "/bin/sleep")
        foreign.arguments = ["30"]
        try foreign.run()
        let foreignPID = foreign.processIdentifier
        defer {
            if foreign.isRunning {
                foreign.terminate()
                foreign.waitUntilExit()
            }
        }
        try "\(foreignPID)\n".write(to: fixture.counter, atomically: true, encoding: .utf8)

        await lifecycle.cleanup()
        await lifecycle.cleanup()

        #expect(ProcessTable.isProcessAlive(pid: foreignPID))
    }
}

private final class RecoveryAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

@Suite("ServiceRecoveryOriginTests")
struct ServiceRecoveryOriginTests {
    @Test func recoveryStartIsAllowedUntilServiceIsExplicitlyStopped() async throws {
        let fixture = try makeProcessFixture(name: "recovery-origin", scriptBody: longRunningServiceScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "recovery-origin"
        let spec = makeServiceSpec(id: id, fixture: fixture)
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)
        lifecycle.track(id)

        try await withSupervisorCleanup(lifecycle) {
            try await supervisor.start(daemon: spec, origin: .recovery)
            #expect(supervisor.state(for: id).isRunning)
            try await waitForCounter(fixture.counter, atLeast: 1)

            await supervisor.stop(id: id)
            #expect(!supervisor.state(for: id).isRunning)

            do {
                try await supervisor.start(daemon: spec, origin: .recovery)
                Issue.record("Expected recovery start to be refused after an explicit stop")
            } catch ProcessSupervisorError.explicitlyStopped(let refusedID) {
                #expect(refusedID == id)
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
            #expect(!supervisor.state(for: id).isRunning)
            #expect(counterLineCount(fixture.counter) == 1)

            try await supervisor.start(daemon: spec)
            #expect(supervisor.state(for: id).isRunning)
            try await waitForCounter(fixture.counter, atLeast: 2)
        }
    }

    @Test func coordinatorDoesNotRestartExplicitlyStoppedService() async throws {
        let fixture = try makeProcessFixture(name: "coordinator-stale", scriptBody: crashingServiceScript)
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let id = "coordinator-stale"
        let spec = makeServiceSpec(id: id, fixture: fixture, restartPolicy: .onFailure)
        let attempts = RecoveryAttemptCounter()
        let lifecycle = SupervisorTestLifecycle(supervisor: supervisor)
        lifecycle.track(id)
        let coordinator = ServiceRecoveryCoordinator(
            policy: ServiceRecoveryCoordinator.Policy(
                maxAttempts: 3,
                backoff: [1.0, 1.0],
                stableUptime: 60
            )
        )
        coordinator.start(
            supervisor: supervisor,
            daemonProvider: { requestedID in requestedID == id ? spec : nil },
            startService: { _, generation in
                attempts.increment()
                try await supervisor.start(
                    daemon: spec,
                    origin: .recovery(expectedGeneration: generation)
                )
            }
        )
        defer { coordinator.stop() }

        try await withSupervisorCleanup(lifecycle) {
            try await supervisor.start(daemon: spec)
            _ = try await waitForRuntimeState(
                supervisor: supervisor,
                id: id,
                matching: { state in
                    if case .backoff = state { return true }
                    return false
                }
            )
            await supervisor.stop(id: id)
            #expect(supervisor.state(for: id) == .stopped)

            // Let the queued retry delay elapse; it must not spawn a new process.
            try await Task.sleep(nanoseconds: 1_400_000_000)
            #expect(attempts.count == 0)
            #expect(supervisor.state(for: id) == .stopped)
            #expect(counterLineCount(fixture.counter) == 1)
        }
    }
}
