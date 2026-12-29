import Darwin
import Foundation

public struct ServiceError: Codable, Sendable, Equatable, Error {
    public var exitStatus: Int32
    public var message: String
    public var lastLogLine: String?

    public init(exitStatus: Int32, message: String, lastLogLine: String? = nil) {
        self.exitStatus = exitStatus
        self.message = message
        self.lastLogLine = lastLogLine
    }
}

public enum RuntimeState: Sendable, Equatable {
    case stopped
    case starting
    case running(pid: Int32, startedAt: Date, startTimeSec: Int64)
    case stopping
    case failed(ServiceError)
    case backoff(attempt: Int, nextRetryAt: Date, lastExitStatus: Int32, lastLogLine: String?)

    public var label: String {
        switch self {
        case .stopped: return "stopped"
        case .starting: return "starting"
        case .running: return "running"
        case .stopping: return "stopping"
        case .failed: return "failed"
        case .backoff: return "backoff"
        }
    }

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public var pid: Int32? {
        if case .running(let pid, _, _) = self { return pid }
        return nil
    }
}

/// Distinguishes an explicit user start from an automatic recovery start.
/// Recovery starts are refused when the same service was explicitly stopped.
public enum ServiceStartOrigin: Sendable, Equatable {
    case user
    /// An automatic recovery start. When an expected generation is supplied,
    /// the start is only allowed while that generation is still the current one
    /// and the service is waiting in `.backoff`; otherwise the supervisor
    /// throws `ProcessSupervisorError.staleRecovery` without touching the state.
    case recovery(expectedGeneration: UInt64?)

    /// Recovery start without a generation expectation, for tests that exercise
    /// the explicit-stop guard on its own.
    public static let recovery = ServiceStartOrigin.recovery(expectedGeneration: nil)
}

/// Deterministic pause points for tests that exercise an exit callback which is
/// no longer allowed to commit after a new instance was started.
enum ProcessExitTestPhase: Sendable {
    /// The callback passed the initial generation/source/state guard, before
    /// the exit state is published.
    case validated
    /// The callback finished its commit attempt, whether it committed or was
    /// rejected as stale.
    case committed
}

public enum ProcessSupervisorError: Error, LocalizedError {
    case notConfigured(String)
    case alreadyRunning(String)
    case executableNotFound(String)
    case workingDirectoryNotFound(String)
    case spawnFailed(Int32, String)
    case explicitlyStopped(String)
    /// A recovery start targeted a generation that a newer start or stop has
    /// already replaced. The request is rejected without modifying any state.
    case staleRecovery(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let id):
            return "Service '\(id)' not found"
        case .alreadyRunning(let id):
            return "Service '\(id)' is already running"
        case .executableNotFound(let path):
            return "Executable not found or not executable: \(path)"
        case .workingDirectoryNotFound(let path):
            return "Working directory does not exist: \(path)"
        case .spawnFailed(let code, let reason):
            return "Failed to spawn process (errno \(code)): \(reason)"
        case .explicitlyStopped(let id):
            return "Service '\(id)' was explicitly stopped; automatic recovery will not restart it"
        case .staleRecovery(let id):
            return "Service '\(id)' recovery start is stale; a newer generation already owns the service"
        }
    }
}

private typealias StateChangeHandler =
    @Sendable (String, UInt64, RuntimeState, ServiceStartOrigin?) -> Void
private typealias UnexpectedExitHandler = @Sendable (String, UInt64, ServiceError) -> Void

public final class ProcessSupervisor: @unchecked Sendable {
    public static let maxLogFileBytes: Int64 = 10 * 1024 * 1024

    let paths: XDGPaths
    private let configuredMaxLogFileBytes: Int64
    let lock = NSLock()
    private let monitorQueue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).ProcessMonitor", qos: .utility)

    private var states: [String: RuntimeState] = [:]
    private var sources: [String: ProcessExitMonitor] = [:]
    private var explicitStopTimes: [String: Date] = [:]
    private var processGenerations: [String: UInt64] = [:]
    private var serviceOrigins: [String: ServiceStartOrigin] = [:]
    private var serviceGates: [String: AsyncServiceGate] = [:]
    private var logSinks: [String: ServiceLogSink] = [:]
    private var stateChangeHandlers: [StateChangeHandler] = []
    private var unexpectedExitHandlers: [UnexpectedExitHandler] = []
    private var processExitTestHook: (@Sendable (ProcessExitTestPhase, String, pid_t) -> Void)?

    var keepAwakePID: Int32?
    var keepAwakeStartSec: Int64?
    var keepAwakeMonitor: ProcessExitMonitor?

    public init(paths: XDGPaths = .shared, maxLogFileBytes: Int64 = ProcessSupervisor.maxLogFileBytes) {
        self.paths = paths
        self.configuredMaxLogFileBytes = maxLogFileBytes
    }

    public var logsDirectory: URL {
        paths.logsDir
    }

    public func logFileURL(for id: String) -> URL {
        logsDirectory.appendingPathComponent("\(id).log", isDirectory: false)
    }

    public func onStateChange(
        _ handler: @escaping @Sendable (String, UInt64, RuntimeState, ServiceStartOrigin?) -> Void
    ) {
        lock.lock()
        stateChangeHandlers.append(handler)
        lock.unlock()
    }

    public func onUnexpectedExit(
        _ handler: @escaping @Sendable (String, UInt64, ServiceError) -> Void
    ) {
        lock.lock()
        unexpectedExitHandlers.append(handler)
        lock.unlock()
    }

    /// Test-only synchronization seam. Production leaves this unset.
    func setProcessExitTestHook(_ hook: (@Sendable (ProcessExitTestPhase, String, pid_t) -> Void)?) {
        lock.lock()
        processExitTestHook = hook
        lock.unlock()
    }

    private func notifyProcessExitTestHook(_ phase: ProcessExitTestPhase, id: String, pid: pid_t) {
        lock.lock()
        let hook = processExitTestHook
        lock.unlock()
        hook?(phase, id, pid)
    }

    public func state(for id: String) -> RuntimeState {
        lock.lock()
        defer { lock.unlock() }
        return states[id] ?? .stopped
    }

    public func allStates() -> [String: RuntimeState] {
        lock.lock()
        defer { lock.unlock() }
        return states
    }

    /// Current lifecycle generation of a service. Every start and every
    /// explicit stop advances it; recovery starts are pinned to a generation so
    /// callbacks from an older instance can never mutate the newer one.
    public func generation(for id: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return processGenerations[id] ?? 0
    }

    /// Atomically replaces a state only when both the generation and the state
    /// predicate still match. Generation bookkeeping, predicate evaluation and
    /// the write happen under one lock acquisition so a delayed retry or exit
    /// callback can never overwrite a newer start/stop state.
    @discardableResult
    public func transitionState(
        for id: String,
        expectedGeneration: UInt64,
        if predicate: (RuntimeState) -> Bool,
        to newState: RuntimeState
    ) -> Bool {
        lock.lock()
        guard (processGenerations[id] ?? 0) == expectedGeneration else {
            lock.unlock()
            return false
        }
        guard predicate(states[id] ?? .stopped) else {
            lock.unlock()
            return false
        }
        let dispatch = commitStateLocked(id: id, to: newState)
        lock.unlock()

        deliverStateChange(dispatch, id: id, state: newState)
        return true
    }

    private struct StateChangeDispatch {
        let generation: UInt64
        let origin: ServiceStartOrigin?
        let handlers: [StateChangeHandler]
    }

    /// Caller must hold the supervisor lock.
    private func commitStateLocked(id: String, to newState: RuntimeState) -> StateChangeDispatch {
        states[id] = newState
        return StateChangeDispatch(
            generation: processGenerations[id] ?? 0,
            origin: serviceOrigins[id],
            handlers: stateChangeHandlers
        )
    }

    private func deliverStateChange(_ dispatch: StateChangeDispatch, id: String, state: RuntimeState) {
        for handler in dispatch.handlers {
            handler(id, dispatch.generation, state, dispatch.origin)
        }
    }

    /// Caller must hold the supervisor lock.
    private func bumpProcessGenerationLocked(for id: String) -> UInt64 {
        let next = (processGenerations[id] ?? 0) + 1
        processGenerations[id] = next
        return next
    }

    public func userExplicitlyStoppedTime(for id: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return explicitStopTimes[id]
    }

    public func clearExplicitStopTime(for id: String) {
        lock.lock()
        explicitStopTimes.removeValue(forKey: id)
        lock.unlock()
    }

    public func start(
        daemon: DaemonSpec,
        envConfig: EnvConfig? = nil,
        origin: ServiceStartOrigin = .user
    ) async throws {
        try await withServiceGate(id: daemon.id) {
            try startLocked(daemon: daemon, envConfig: envConfig, origin: origin)
        }
    }

    func startLocked(
        daemon: DaemonSpec,
        envConfig: EnvConfig?,
        origin: ServiceStartOrigin
    ) throws {
        let id = daemon.id
        let execPath = daemon.resolvedExecutable

        // Origin validation, generation reservation and the .starting publish
        // share one critical section. A stale recovery therefore observes the
        // newest generation atomically and leaves state and processes alone.
        lock.lock()
        if case .recovery = origin, explicitStopTimes[id] != nil {
            lock.unlock()
            throw ProcessSupervisorError.explicitlyStopped(id)
        }
        if case .recovery(let expectedGeneration) = origin, let expectedGeneration {
            guard (processGenerations[id] ?? 0) == expectedGeneration,
                  case .backoff = states[id] ?? .stopped else {
                lock.unlock()
                throw ProcessSupervisorError.staleRecovery(id)
            }
        }
        if case .user = origin {
            explicitStopTimes.removeValue(forKey: id)
        }
        if case .running(let pid, _, let startSec) = states[id] ?? .stopped,
           ProcessTable.isProcessAlive(pid: pid, expectedStartTimeSec: startSec) {
            lock.unlock()
            throw ProcessSupervisorError.alreadyRunning(id)
        }
        let generation = bumpProcessGenerationLocked(for: id)
        serviceOrigins[id] = origin
        let startingDispatch = commitStateLocked(id: id, to: .starting)
        lock.unlock()
        deliverStateChange(startingDispatch, id: id, state: .starting)

        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: execPath) else {
            let error = ProcessSupervisorError.executableNotFound(execPath)
            failStart(id: id, generation: generation, error: error)
            throw error
        }

        if let workDir = daemon.resolvedWorkingDirectory {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: workDir, isDirectory: &isDir), isDir.boolValue else {
                let error = ProcessSupervisorError.workingDirectoryNotFound(workDir)
                failStart(id: id, generation: generation, error: error)
                throw error
            }
        }

        let logsDir = logsDirectory
        do {
            try fm.createDirectory(at: logsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            // Publish the failure instead of leaving the service stuck in
            // .starting when the log directory cannot be created.
            failStart(id: id, generation: generation, error: error)
            throw error
        }
        let logSink: ServiceLogSink
        do {
            logSink = try logSinkForWriting(id: id)
        } catch {
            failStart(id: id, generation: generation, error: error)
            throw error
        }
        let logPipe: Pipe
        do {
            logPipe = try ServiceLogSink.makePipe()
        } catch {
            failStart(id: id, generation: generation, error: error)
            throw error
        }

        let mergedEnv = buildEnvironment(daemon: daemon, envConfig: envConfig)

        let pid: pid_t
        do {
            pid = try spawnDetached(
                executable: execPath,
                arguments: daemon.arguments,
                workingDirectory: daemon.resolvedWorkingDirectory,
                environment: mergedEnv,
                logPipe: logPipe
            )
            logPipe.fileHandleForWriting.closeFile()
            logSink.attach(readHandle: logPipe.fileHandleForReading)
        } catch {
            logPipe.fileHandleForWriting.closeFile()
            logPipe.fileHandleForReading.closeFile()
            failStart(id: id, generation: generation, error: error)
            throw error
        }

        let procInfo = ProcessTable.getProcessInfo(pid: pid)
        let startSec = procInfo?.startTimeSec ?? Int64(Date().timeIntervalSince1970)
        let child = SupervisedChild(pid: pid)
        let runningState = RuntimeState.running(pid: pid, startedAt: Date(), startTimeSec: startSec)
        guard transitionState(for: id, expectedGeneration: generation, if: { _ in true }, to: runningState) else {
            makeExitSource(pid: pid, child: child) { _ in _ = child.reap() }.activate()
            _ = child.signalIfRunning(SIGKILL)
            throw ProcessSupervisorError.staleRecovery(id)
        }

        attachProcessMonitor(id: id, pid: pid, startTimeSec: startSec, generation: generation, child: child)
    }

    /// Publishes a .failed state for a start attempt that already reserved its
    /// generation, without touching a newer generation's state.
    private func failStart(id: String, generation: UInt64, error: Error) {
        let serviceError = ServiceError(exitStatus: -1, message: error.localizedDescription)
        _ = transitionState(
            for: id,
            expectedGeneration: generation,
            if: { _ in true },
            to: .failed(serviceError)
        )
    }

    public func stop(id: String) async {
        await withServiceGate(id: id) { await stopLocked(id: id) }
    }

    func stopLocked(id: String) async {
        let (currentState, monitor, generation) = beginExplicitStop(id: id)
        monitor?.detach()

        guard case .running(let pid, _, let startSec) = currentState else {
            _ = transitionState(for: id, expectedGeneration: generation, if: { _ in true }, to: .stopped)
            return
        }

        _ = transitionState(for: id, expectedGeneration: generation, if: { _ in true }, to: .stopping)

        func isRunning() -> Bool {
            monitor?.child?.isRunning() ?? ProcessTable.isProcessAlive(pid: pid, expectedStartTimeSec: startSec)
        }
        func sendSignal(_ signal: Int32) -> Bool {
            if let child = monitor?.child { return child.signalIfRunning(signal) }
            guard isRunning() else { return false }
            return kill(pid, signal) == 0
        }
        if sendSignal(SIGTERM) {
            let deadline = ContinuousClock.now + .milliseconds(2500)
            while isRunning(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if sendSignal(SIGKILL) {
                let deadline = ContinuousClock.now + .milliseconds(150)
                while isRunning(), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }

        _ = transitionState(for: id, expectedGeneration: generation, if: { _ in true }, to: .stopped)
    }

    public func stopAll(ids: [String]) async {
        for id in ids {
            await stop(id: id)
        }
    }

    public func restart(
        daemon: DaemonSpec,
        envConfig: EnvConfig? = nil,
        origin: ServiceStartOrigin = .user
    ) async throws {
        try await withServiceGate(id: daemon.id) {
            await stopLocked(id: daemon.id)
            try startLocked(daemon: daemon, envConfig: envConfig, origin: origin)
        }
    }

    func withServiceGate<T>(id: String, _ operation: () async throws -> T) async rethrows -> T {
        let gate = serviceGate(for: id)
        await gate.acquire()
        defer { gate.release() }
        return try await operation()
    }

    private func beginExplicitStop(
        id: String
    ) -> (RuntimeState, ProcessExitMonitor?, UInt64) {
        lock.lock()
        defer { lock.unlock() }
        explicitStopTimes[id] = Date()
        let currentState = states[id] ?? .stopped
        let existingSource = sources.removeValue(forKey: id)
        let generation = bumpProcessGenerationLocked(for: id)
        return (currentState, existingSource, generation)
    }

    private func serviceGate(for id: String) -> AsyncServiceGate {
        lock.lock()
        defer { lock.unlock() }
        if let gate = serviceGates[id] {
            return gate
        }
        let gate = AsyncServiceGate()
        serviceGates[id] = gate
        return gate
    }

    public func adoptRunningProcesses(daemons: [DaemonSpec], ledger: inout StateLedger) {
        for daemon in daemons {
            let id = daemon.id
            guard let record = ledger.supervisedProcesses[id] else { continue }
            if ProcessTable.isProcessAlive(pid: record.pid, expectedStartTimeSec: record.startTimeSec) {
                let startedAt = Date(timeIntervalSince1970: TimeInterval(record.startTimeSec))
                let runningState = RuntimeState.running(
                    pid: record.pid,
                    startedAt: startedAt,
                    startTimeSec: record.startTimeSec
                )
                let (generation, dispatch) = reserveGenerationState(id: id, newState: runningState)
                deliverStateChange(dispatch, id: id, state: runningState)
                attachProcessMonitor(
                    id: id,
                    pid: record.pid,
                    startTimeSec: record.startTimeSec,
                    generation: generation
                )
                ledger.setServiceDesiredRunning(id, running: true)
            } else {
                ledger.supervisedProcesses.removeValue(forKey: id)
                let (_, dispatch) = reserveGenerationState(id: id, newState: .stopped)
                deliverStateChange(dispatch, id: id, state: .stopped)
            }
        }
    }

    /// Advances the generation and publishes the given state atomically. Used
    /// for process adoption, where the start origin is unknown after relaunch.
    private func reserveGenerationState(
        id: String,
        newState: RuntimeState
    ) -> (UInt64, StateChangeDispatch) {
        lock.lock()
        let generation = bumpProcessGenerationLocked(for: id)
        serviceOrigins.removeValue(forKey: id)
        let dispatch = commitStateLocked(id: id, to: newState)
        lock.unlock()
        return (generation, dispatch)
    }

    public func syncLedgerRecords(into ledger: inout StateLedger) {
        lock.lock()
        let snapshot = states
        lock.unlock()

        for (id, st) in snapshot {
            syncLedgerRecord(for: id, state: st, into: &ledger)
        }
    }

    func syncLedgerRecord(for id: String, state: RuntimeState, into ledger: inout StateLedger) {
        if case .running(let pid, _, let startSec) = state {
            let exe = ledger.supervisedProcesses[id]?.executable
                ?? ProcessTable.getExecutablePath(pid: pid)
                ?? ""
            ledger.supervisedProcesses[id] = SupervisedProcessRecord(pid: pid, startTimeSec: startSec, executable: exe)
        } else {
            ledger.supervisedProcesses.removeValue(forKey: id)
        }
    }

    public func readLogs(id: String, lines: Int = 200) -> String {
        guard lines > 0 else { return "" }
        if let sink = existingLogSink(for: id) {
            return sink.read(lines: lines)
        }
        let url = logFileURL(for: id)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return ""
        }
        let content = String(decoding: data, as: UTF8.self)
        let split = content.components(separatedBy: .newlines)
        if split.count <= lines {
            return content
        }
        return split.suffix(lines).joined(separator: "\n")
    }

    public func clearLogs(id: String) throws {
        if let sink = existingLogSink(for: id) {
            try sink.clear()
            return
        }
        let url = logFileURL(for: id)
        let rotated = url.appendingPathExtension("1")
        if FileManager.default.fileExists(atPath: url.path) {
            // Truncate in place: a running service still holds this inode and
            // must keep appending to the same file, not an unlinked replacement.
            let fd = Darwin.open(url.path, O_WRONLY | O_TRUNC)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            close(fd)
        }
        if FileManager.default.fileExists(atPath: rotated.path) {
            try? FileManager.default.removeItem(at: rotated)
        }
    }

    // MARK: - Private Spawn & Monitoring

    func buildEnvironment(daemon: DaemonSpec, envConfig: EnvConfig?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment

        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var pathEntries = ServiceRecipes.standardSearchPaths
        for component in existingPath.split(separator: ":").map(String.init) where !component.isEmpty {
            if !pathEntries.contains(component) {
                pathEntries.append(component)
            }
        }
        env["PATH"] = pathEntries.joined(separator: ":")

        if let envConfig {
            for (key, value) in envConfig.enabledDictionary() {
                env[key] = EnvPlanner.expandLaunchctlValue(value, currentEnv: env)
            }
        }

        for (key, value) in daemon.environment where EnvItem.isValidKey(key) {
            env[key] = EnvPlanner.expandLaunchctlValue(value, currentEnv: env)
        }

        return env
    }

    private func existingLogSink(for id: String) -> ServiceLogSink? {
        lock.lock()
        defer { lock.unlock() }
        return logSinks[id]
    }

    private func logSinkForWriting(id: String) throws -> ServiceLogSink {
        if let sink = existingLogSink(for: id) { return sink }
        let sink = try ServiceLogSink(
            logURL: logFileURL(for: id),
            maxLogFileBytes: configuredMaxLogFileBytes
        )
        lock.lock()
        if let existing = logSinks[id] {
            lock.unlock()
            return existing
        }
        logSinks[id] = sink
        lock.unlock()
        return sink
    }

    func spawnDetached(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String],
        logPipe: Pipe?
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // Swift concurrency worker threads block SIGTERM, and a posix_spawn child
        // inherits the calling thread's signal mask. Clear it so services can be
        // asked to shut down gracefully instead of waiting for SIGKILL.
        var emptySignalMask = sigset_t()
        sigemptyset(&emptySignalMask)
        posix_spawnattr_setsigmask(&attrs, &emptySignalMask)
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK))

        if let workingDirectory, !workingDirectory.isEmpty {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)
        }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        if let logPipe {
            let writeFD = logPipe.fileHandleForWriting.fileDescriptor
            posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDERR_FILENO)
            if writeFD != STDOUT_FILENO && writeFD != STDERR_FILENO {
                posix_spawn_file_actions_addclose(&fileActions, writeFD)
            }
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }

        let fullArgs = [executable] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgs.map { strdup($0) }
        cArgs.append(nil)
        defer { for ptr in cArgs where ptr != nil { free(ptr) } }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer { for ptr in cEnv where ptr != nil { free(ptr) } }

        var pid: pid_t = 0
        let ret = posix_spawn(&pid, executable, &fileActions, &attrs, cArgs, cEnv)
        guard ret == 0 else {
            throw ProcessSupervisorError.spawnFailed(ret, String(cString: strerror(ret)))
        }
        return pid
    }

    private func makeExitSource(
        pid: pid_t,
        child: SupervisedChild?,
        handler: @escaping @Sendable (DispatchSourceProcess) -> Void
    ) -> DispatchSourceProcess {
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: monitorQueue)
        let exited: @Sendable () -> Void = {
            defer { src.cancel() }
            handler(src)
        }
        src.setEventHandler(handler: exited)
        if let child {
            // An immediate child exit can precede installation of the kernel watch.
            src.setRegistrationHandler {
                if !child.isRunning() { exited() }
            }
        }
        return src
    }

    private func attachProcessMonitor(id: String, pid: pid_t, startTimeSec: Int64, generation: UInt64, child: SupervisedChild? = nil) {
        let src = makeExitSource(pid: pid, child: child) { [weak self] src in
            if let self {
                self.handleProcessExit(id: id, pid: pid, expectedStartSec: startTimeSec, generation: generation, source: src, child: child)
            } else {
                _ = child?.reap()
            }
        }
        lock.lock()
        let oldMonitor = sources.updateValue(ProcessExitMonitor(source: src, child: child), forKey: id)
        lock.unlock()
        oldMonitor?.detach()
        src.activate()
    }

    func attachKeepAwakeMonitor(pid: pid_t, startTimeSec: Int64, child: SupervisedChild? = nil) {
        let src = makeExitSource(pid: pid, child: child) { [weak self] src in
            _ = child?.reap()
            guard let self else { return }
            self.lock.lock()
            if self.keepAwakeMonitor?.source === src && self.keepAwakePID == pid && self.keepAwakeStartSec == startTimeSec {
                self.keepAwakePID = nil
                self.keepAwakeStartSec = nil
                self.keepAwakeMonitor = nil
            }
            self.lock.unlock()
        }

        lock.lock()
        let old = keepAwakeMonitor
        keepAwakeMonitor = ProcessExitMonitor(source: src, child: child)
        lock.unlock()
        old?.detach()
        src.activate()
    }

    private func handleProcessExit(
        id: String,
        pid: pid_t,
        expectedStartSec: Int64,
        generation: UInt64,
        source: DispatchSourceProcess,
        child: SupervisedChild?
    ) {
        // Even a stale or dropped state notification must not abandon its child.
        defer { _ = child?.reap() }

        // Phase 1: verify that this monitor and PID still belong to the current
        // generation. Do not remove bookkeeping yet: a new instance may start
        // while the child is reaped or its log is read outside the lock.
        lock.lock()
        guard processGenerations[id] == generation,
              sources[id]?.source === source else {
            lock.unlock()
            return
        }
        let current = states[id] ?? .stopped
        guard case .running(let statePID, _, let stateStartSec) = current,
              statePID == pid, stateStartSec == expectedStartSec else {
            lock.unlock()
            return
        }
        lock.unlock()

        notifyProcessExitTestHook(.validated, id: id, pid: pid)

        // Outside the lock: reaping and log reads may block, and an old callback
        // must never hold up a new start/stop transition.
        let exitCode = child?.reap()
        let code = exitCode ?? -1
        let newState: RuntimeState
        let serviceError: ServiceError?
        if code == 0 {
            newState = .stopped
            serviceError = nil
        } else {
            let lastLine = readLogs(id: id, lines: 20)
                .components(separatedBy: .newlines)
                .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let error = ServiceError(
                exitStatus: code,
                message: exitCode == nil ? "Process exited unexpectedly" : "Exited with status \(code)",
                lastLogLine: lastLine
            )
            newState = .failed(error)
            serviceError = error
        }

        // Phase 2: re-check the same generation, source, and running instance
        // atomically with the commit. Removing the monitor or publishing
        // .stopped/.failed without this check would let a stale callback erase
        // a new process, its monitor, and its ledger/retry bookkeeping.
        lock.lock()
        guard processGenerations[id] == generation,
              sources[id]?.source === source else {
            lock.unlock()
            notifyProcessExitTestHook(.committed, id: id, pid: pid)
            return
        }
        guard case .running(let commitPID, _, let commitStartSec) = states[id] ?? .stopped,
              commitPID == pid, commitStartSec == expectedStartSec else {
            lock.unlock()
            notifyProcessExitTestHook(.committed, id: id, pid: pid)
            return
        }
        sources.removeValue(forKey: id)
        let dispatch = commitStateLocked(id: id, to: newState)
        let exitHandlers = unexpectedExitHandlers
        lock.unlock()

        deliverStateChange(dispatch, id: id, state: newState)
        if let serviceError {
            for handler in exitHandlers {
                handler(id, generation, serviceError)
            }
        }
        notifyProcessExitTestHook(.committed, id: id, pid: pid)
    }

}

/// Per-service async serialization gate so concurrent start/stop operations for
/// one service execute in order instead of racing on the state table.
private final class AsyncServiceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            addWaiterOrResume(continuation)
        }
    }

    private func addWaiterOrResume(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if !isHeld {
            isHeld = true
            lock.unlock()
            continuation.resume()
        } else {
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            isHeld = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}
