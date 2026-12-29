import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

private enum CLISocketTestError: Error {
    case executableMissing
    case socketSetup(String)
    case timedOut(String)
}

private struct CLIRunResult {
    let status: Int32
    let output: String
}

private func cliExecutableURL() -> URL? {
    let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    let url = dir.appendingPathComponent("prockeep")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
}

private func makeCLIBase() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("mc-\(UUID().uuidString.prefix(8))", isDirectory: true)
    for name in ["cfg", "data", "state", "cache"] {
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent(name),
            withIntermediateDirectories: true
        )
    }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func cliEnvironment(base: URL) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["XDG_CONFIG_HOME"] = base.appendingPathComponent("cfg").path
    env["XDG_DATA_HOME"] = base.appendingPathComponent("data").path
    env["XDG_STATE_HOME"] = base.appendingPathComponent("state").path
    env["XDG_CACHE_HOME"] = base.appendingPathComponent("cache").path
    env["XDG_RUNTIME_DIR"] = base.path
    return env
}

private final class CLIOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private let handle: FileHandle
    private var data = Data()

    init(handle: FileHandle) {
        self.handle = handle
    }

    func start() {
        let thread = Thread { [self] in
            let output = handle.readDataToEndOfFile()
            lock.lock()
            data = output
            lock.unlock()
            done.signal()
        }
        thread.start()
    }

    func wait(timeout: TimeInterval) -> Bool {
        done.wait(timeout: .now() + timeout) == .success
    }

    var output: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Terminates and reaps a child even when the test throws while it is still running.
private func terminateAndReap(_ process: Process) {
    guard process.isRunning else { return }
    process.terminate()
    let deadline = Date().addingTimeInterval(2)
    while process.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
    }
    process.waitUntilExit()
}

private func runCLI(
    _ args: [String],
    environment: [String: String],
    timeout: TimeInterval = 20
) throws -> CLIRunResult {
    guard let executable = cliExecutableURL() else {
        throw CLISocketTestError.executableMissing
    }
    let process = Process()
    process.executableURL = executable
    process.arguments = args
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    defer { terminateAndReap(process) }

    // Drain the pipe while the child runs. Waiting for exit first can deadlock
    // once the child fills the pipe buffer.
    let collector = CLIOutputCollector(handle: pipe.fileHandleForReading)
    collector.start()

    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    guard !process.isRunning else {
        throw CLISocketTestError.timedOut(
            "prockeep \(args.joined(separator: " ")) did not exit within \(timeout)s"
        )
    }
    process.waitUntilExit()
    guard collector.wait(timeout: 5) else {
        throw CLISocketTestError.timedOut("prockeep output pipe did not close")
    }
    return CLIRunResult(
        status: process.terminationStatus,
        output: String(decoding: collector.output, as: UTF8.self)
    )
}

private func makeSocketPath(_ url: URL) throws -> [CChar] {
    let bytes = Array(url.path.utf8CString)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        throw CLISocketTestError.socketSetup("Socket path too long: \(url.path)")
    }
    return bytes
}

private func bindSocket(at url: URL, listen: Bool) throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw CLISocketTestError.socketSetup("socket() failed")
    }
    let bytes = try makeSocketPath(url)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (idx, byte) in bytes.enumerated() {
            raw[idx] = UInt8(bitPattern: byte)
        }
    }
    let ret = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard ret == 0 else {
        let reason = String(cString: strerror(errno))
        close(fd)
        throw CLISocketTestError.socketSetup("bind() failed at \(url.path): \(reason)")
    }
    if listen && Darwin.listen(fd, 1) != 0 {
        let reason = String(cString: strerror(errno))
        close(fd)
        throw CLISocketTestError.socketSetup("listen() failed: \(reason)")
    }
    return fd
}

private final class AcceptedConnectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func dropAfterReadingOneRequest(at url: URL) throws -> (fd: Int32, accepted: @Sendable () -> Int, done: DispatchSemaphore) {
    let listener = try bindSocket(at: url, listen: true)
    let counter = AcceptedConnectionCounter()
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        defer { done.signal() }
        let deadline = Date().addingTimeInterval(5)
        func remainingMilliseconds() -> Int32 {
            max(0, Int32(deadline.timeIntervalSinceNow * 1000))
        }

        // poll() bounds the accept so a CLI that never connects cannot pin this thread.
        var acceptPoll = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&acceptPoll, 1, remainingMilliseconds()) > 0 else { return }

        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        counter.increment()
        defer {
            shutdown(client, SHUT_RDWR)
            close(client)
        }

        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var readPoll = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            let remaining = remainingMilliseconds()
            guard remaining > 0, poll(&readPoll, 1, remaining) > 0 else { return }
            let n = read(client, &buffer, buffer.count)
            if n > 0 {
                if buffer[..<n].contains(0x0A) { return }
            } else {
                return
            }
        }
    }
    thread.start()
    return (listener, { counter.count }, done)
}

@Suite("CLIArgumentAndRPCTests")
struct CLIArgumentAndRPCTests {
    @Test func svcAddSeparatorPassesChildFlagsVerbatim() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)

        let result = try runCLI([
            "--offline", "svc", "add", "--id", "echoer", "--",
            "/bin/echo", "--config", "/tmp/child.conf", "--port", "7000", "--help"
        ], environment: env)

        #expect(result.status == 0)
        let paths = XDGPaths(environment: env)
        let daemon = AppConfig.load(from: paths.configFile).daemon(for: "echoer")
        #expect(daemon?.executable == "/bin/echo")
        #expect(daemon?.arguments == ["--config", "/tmp/child.conf", "--port", "7000", "--help"])
        #expect(daemon?.healthCheckPort == nil)
    }

    @Test(arguments: ["start", "stop", "restart", "remove"])
    func offlineCannotBypassTheServiceSupervisor(action: String) throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let result = try runCLI(["--offline", "svc", action, "missing-service"], environment: cliEnvironment(base: base))
        #expect(result.status != 0)
        #expect(result.output.contains("cannot run with --offline"))
    }

    @Test func offlineLaunchAtLoginFailsWithoutWritingConfiguration() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let environment = cliEnvironment(base: base)
        let paths = XDGPaths(environment: environment)
        try AppConfig().save(to: paths.configFile)

        let result = try runCLI(
            ["--offline", "settings", "--launch-at-login", "on"],
            environment: environment
        )
        #expect(result.status != 0)
        #expect(result.output.contains("cannot run with --offline"))
        #expect(AppConfig.load(from: paths.configFile) == AppConfig())

        let appearance = try runCLI(
            ["--offline", "settings", "--appearance", "dark"],
            environment: environment
        )
        #expect(appearance.status == 0)
        #expect(AppConfig.load(from: paths.configFile).general.appearance == "dark")
        #expect(AppConfig.load(from: paths.configFile).general.launchAtLogin == false)
    }

    @Test func svcAddStillParsesProcKeepOptionsBeforeSeparator() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)

        let result = try runCLI([
            "--offline", "svc", "add", "--id", "opts", "--port", "8123", "--",
            "/bin/echo", "--port", "9000"
        ], environment: env)

        #expect(result.status == 0)
        let paths = XDGPaths(environment: env)
        let daemon = AppConfig.load(from: paths.configFile).daemon(for: "opts")
        #expect(daemon?.healthCheckPort == 8123)
        #expect(daemon?.arguments == ["--port", "9000"])
    }

    @Test func importAgentsRejectsMissingLabelValue() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let result = try runCLI(
            ["--offline", "svc", "import-agents", "--apply", "--label"],
            environment: cliEnvironment(base: base)
        )
        #expect(result.status != 0)
        #expect(result.output.contains("Missing value for --label"))
    }

    @Test func importAgentsApplyRequiresExplicitSelection() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let result = try runCLI(
            ["--offline", "svc", "import-agents", "--apply"],
            environment: cliEnvironment(base: base)
        )
        #expect(result.status != 0)
        #expect(result.output.contains("requires at least one explicit --label"))
    }

    @Test func staleSocketFallsBackToOfflineWithoutLaunchingApp() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()
        let listener = try bindSocket(at: paths.rpcSocketURL, listen: false)
        close(listener)

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "status", "--json"],
            environment: env
        )
        #expect(result.status == 0)
        let data = Data(result.output.utf8)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["app"] as? String == "ProcKeep")
    }

    @Test func dropAfterRequestDoesNotReplayAsOfflineMutation() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()
        let server = try dropAfterReadingOneRequest(at: paths.rpcSocketURL)
        defer {
            close(server.fd)
            try? FileManager.default.removeItem(at: paths.rpcSocketURL)
        }

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "svc", "add", "--id", "replay", "/bin/echo"],
            environment: env
        )

        #expect(server.done.wait(timeout: .now() + 5) == .success)
        #expect(result.status != 0)
        #expect(server.accepted() == 1)
        #expect(AppConfig.load(from: paths.configFile).daemon(for: "replay") == nil)
    }

    @Test func importAgentsApplySendsExplicitLabels() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let recorder = RPCRequestRecorder()
        let server = RPCServer(socketURL: paths.rpcSocketURL) { request in
            recorder.record(request)
            return RPCResponse(
                id: request.id,
                error: RPCError(
                    code: RPCErrorCode.methodNotFound,
                    message: "Unknown RPC method: \(request.method)"
                )
            )
        }
        try server.start()
        defer { server.stop() }

        let single = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "svc", "import-agents", "--apply", "--label", "com.example.single"],
            environment: env
        )
        #expect(single.status != 0)
        #expect(recorder.requests.count == 1)

        let multi = try runCLI(
            [
                "--socket", paths.rpcSocketURL.path, "svc", "import-agents", "--apply",
                "--label", "com.example.a", "--label", "com.example.b", "--bootout"
            ],
            environment: env
        )
        #expect(multi.status != 0)

        let recorded = recorder.requests
        #expect(recorded.count == 2)
        #expect(recorded.map(\.method) == [RPCMethod.importAgents, RPCMethod.importAgents])
        #expect(recorded[0].params?["scanOnly"]?.boolValue == false)
        #expect(recorded[0].params?["labels"]?.arrayValue?.compactMap(\.stringValue) == ["com.example.single"])
        #expect(recorded[1].params?["scanOnly"]?.boolValue == false)
        #expect(recorded[1].params?["labels"]?.arrayValue?.compactMap(\.stringValue) == ["com.example.a", "com.example.b"])
        #expect(recorded[1].params?["bootout"]?.boolValue == true)
        #expect(!FileManager.default.fileExists(atPath: paths.configFile.path))
    }

    @Test func importAgentsScanStillUsesLegacyMethod() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let recorder = RPCRequestRecorder()
        let server = RPCServer(socketURL: paths.rpcSocketURL) { request in
            recorder.record(request)
            return RPCResponse(
                id: request.id,
                result: AnyCodable(["agents": AnyCodable([String]())])
            )
        }
        try server.start()
        defer { server.stop() }

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "svc", "import-agents", "--json"],
            environment: env
        )
        #expect(result.status == 0)
        #expect(recorder.requests.count == 1)
        #expect(recorder.requests.first?.method == RPCMethod.importAgents)
        #expect(recorder.requests.first?.params?["scanOnly"]?.boolValue == true)
        #expect(recorder.requests.first?.params?["labels"] == nil)
    }

    @Test func newCLIApplyThroughNewAppTakesOverSelectedAgent() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let agentsDir = base.appendingPathComponent("agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        _ = try writeLaunchAgentPlist(
            label: "com.example.takeover",
            executable: "/bin/echo",
            in: agentsDir
        )

        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: ProcessSupervisor(paths: paths),
            launchAgentScanDirectory: agentsDir,
            launchctlRunner: LaunchctlCommandRunner { _, _ in
                Issue.record("launchctl must not run when bootout=false")
                return LaunchctlCommandResult(exitStatus: 1)
            }
        )
        let server = RPCServer(socketURL: paths.rpcSocketURL) { request in
            await dispatcher.dispatch(request)
        }
        try server.start()
        defer { server.stop() }

        let result = try runCLI(
            [
                "--socket", paths.rpcSocketURL.path, "svc", "import-agents",
                "--apply", "--label", "com.example.takeover"
            ],
            environment: env
        )
        #expect(result.status == 0)
        let config = AppConfig.load(from: paths.configFile)
        #expect(config.daemons.count == 1)
        #expect(config.daemons.first?.executable == "/bin/echo")
    }

    @Test func unresolvableSocketPathsAreNotOfflineFallbacks() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)

        let longPath = base.appendingPathComponent(String(repeating: "a", count: 200)).path
        let longResult = try runCLI(
            ["--socket", longPath, "svc", "add", "--id", "longpath", "/bin/echo"],
            environment: env
        )
        #expect(longResult.status != 0)
        #expect(longResult.output.contains("RPC connection failed"))
        #expect(!FileManager.default.fileExists(atPath: paths.configFile.path))

        let blocker = base.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: blocker)
        let invalidPath = blocker.appendingPathComponent("sock").path
        let invalidResult = try runCLI(
            ["--socket", invalidPath, "svc", "add", "--id", "notdir", "/bin/echo"],
            environment: env
        )
        #expect(invalidResult.status != 0)
        #expect(invalidResult.output.contains("RPC connection failed"))
        #expect(AppConfig.load(from: paths.configFile).daemon(for: "notdir") == nil)
    }

    @Test func permissionDeniedSocketPathIsReportedNotTreatedAsMissingApp() throws {
        guard geteuid() != 0 else { return }
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)

        let lockedDir = base.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let socketURL = lockedDir.appendingPathComponent("sock")
        let socketFD = try bindSocket(at: socketURL, listen: false)
        close(socketFD)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
        }

        let result = try runCLI(
            ["--socket", socketURL.path, "svc", "add", "--id", "denied", "/bin/echo"],
            environment: env
        )
        #expect(result.status != 0)
        #expect(result.output.contains("RPC connection failed"))
        #expect(AppConfig.load(from: paths.configFile).daemon(for: "denied") == nil)
    }

    @Test func resetFailureSummaryExitsNonZeroAndReportsErrors() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let summary = ResetSummary(
            clamshellSleepRecovery: .failed("pmset: SleepDisabled is still enabled"),
            failures: ["Failed to save recovery ledger: disk is read-only"],
            stateLedgerPersisted: false
        )
        let server = try startResetServer(at: paths.rpcSocketURL, summary: summary)
        defer { server.stop() }

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "reset"],
            environment: env
        )

        #expect(result.status == 1)
        #expect(result.output.contains("Reset finished with errors"))
        #expect(result.output.contains("pmset: SleepDisabled is still enabled"))
        #expect(result.output.contains("Failed to save recovery ledger"))
        #expect(!result.output.contains("record was kept"))
        #expect(result.output.contains("could not be written"))
    }

    @Test func resetFailureSummaryKeepsJSONOutputAndExitsNonZero() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let summary = ResetSummary(
            clamshellSleepRecovery: .failed("pmset denied"),
            failures: ["Failed to save recovery ledger: disk is read-only"],
            stateLedgerPersisted: false
        )
        let server = try startResetServer(at: paths.rpcSocketURL, summary: summary)
        defer { server.stop() }

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "reset", "--json"],
            environment: env
        )

        #expect(result.status == 1)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        )
        #expect(object["stateLedgerPersisted"] as? Bool == false)
        #expect((object["failures"] as? [String])?.count == 1)
        let recovery = try #require(object["clamshellSleepRecovery"] as? [String: Any])
        #expect(recovery["status"] as? String == "failed")
    }

    @Test func resetNonClamshellFailureAlsoExitsNonZero() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let summary = ResetSummary(
            clamshellSleepRecovery: .restored,
            failures: ["Failed to remove login item: service unavailable"]
        )
        let server = try startResetServer(at: paths.rpcSocketURL, summary: summary)
        defer { server.stop() }

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "reset"],
            environment: env
        )

        #expect(result.status == 1)
        #expect(result.output.contains("Reset finished with errors"))
        #expect(result.output.contains("service unavailable"))
        #expect(!result.output.contains("record was kept"))
    }

    @Test func resetSuccessExitsZero() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let summary = ResetSummary(clamshellSleepRecovery: .notNeeded)
        let server = try startResetServer(at: paths.rpcSocketURL, summary: summary)
        defer { server.stop() }

        let result = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "reset"],
            environment: env
        )

        #expect(result.status == 0)
        #expect(result.output.contains("Reset complete"))
        #expect(!result.output.contains("Reset finished with errors"))
    }

    @Test func rpcClientErrorClassificationGatesFallback() {
        #expect(RPCClientError.appNotRunning(socketPath: "/tmp/x").serviceUnavailable)
        #expect(RPCClientError.appNotRunning(socketPath: "/tmp/x").requestWasSent == false)
        #expect(RPCClientError.connectionFailed("permission denied").serviceUnavailable == false)
        #expect(RPCClientError.connectionFailed("permission denied").requestWasSent == false)
        #expect(RPCClientError.requestOutcomeUnknown("closed").requestWasSent)
        #expect(RPCClientError.requestOutcomeUnknown("closed").serviceUnavailable == false)
        #expect(RPCClientError.timeout.requestWasSent)
        #expect(RPCClientError.timeout.serviceUnavailable == false)
        #expect(RPCClientError.invalidResponse.requestWasSent)
        #expect(RPCClientError.invalidResponse.serviceUnavailable == false)
        #expect(RPCClientError.rpcError(RPCError(code: RPCErrorCode.methodNotFound, message: "no")).serviceUnavailable == false)
    }

    @Test func newCLIFlagsPersistMenuBarPreventSleepAndAutoOff() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)

        let menuRes = try runCLI(["--offline", "settings", "--menu-bar", "on"], environment: env)
        #expect(menuRes.status == 0)
        #expect(AppConfig.load(from: paths.configFile).general.showMenuBarIcon == true)

        let svcRes = try runCLI(
            ["--offline", "svc", "add", "--id", "worker", "--prevent-sleep", "/bin/sleep", "10"],
            environment: env
        )
        #expect(svcRes.status == 0)
        #expect(AppConfig.load(from: paths.configFile).daemon(for: "worker")?.preventSleep == true)

        let autoOffRes = try runCLI(
            ["--offline", "clamshell", "config", "--auto-off-minutes", "60", "--json"],
            environment: env
        )
        #expect(autoOffRes.status == 0)
        #expect(AppConfig.load(from: paths.configFile).clamshell.autoOffMinutes == 60)
    }

    @Test func svcUpdateAndAddUpdateCommandReachRPC() throws {
        let base = try makeCLIBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let env = cliEnvironment(base: base)
        let paths = XDGPaths(environment: env)
        try paths.ensureDirectoriesExist()

        let recorder = RPCRequestRecorder()
        let server = RPCServer(socketURL: paths.rpcSocketURL) { request in
            recorder.record(request)
            if request.method == "svc.update" {
                try? await Task.sleep(for: .seconds(6))
                return RPCResponse(id: request.id, result: AnyCodable([
                    "id": AnyCodable("demo"),
                    "state": AnyCodable("running"),
                    "restarted": AnyCodable(true),
                    "output": AnyCodable("updated\n")
                ]))
            }
            return RPCResponse(id: request.id, result: AnyCodable(["id": AnyCodable("demo")]))
        }
        try server.start()
        defer { server.stop() }

        let add = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "svc", "add", "--command", "/bin/sleep 5", "--id", "demo", "--update-command", "brew upgrade demo"],
            environment: env
        )
        #expect(add.status == 0)
        let update = try runCLI(
            ["--socket", paths.rpcSocketURL.path, "svc", "update", "demo"],
            environment: env
        )
        #expect(update.status == 0)
        #expect(update.output.contains("Service restarted (running)"))
        #expect(update.output.contains("updated"))

        let recorded = recorder.requests
        #expect(recorded.count == 2)
        #expect(recorded[0].params?["updateCommand"]?.stringValue == "brew upgrade demo")
        #expect(recorded[1].method == "svc.update")
        #expect(recorded[1].params?["id"]?.stringValue == "demo")
    }
}

private func resetSummaryResult(_ summary: ResetSummary) throws -> AnyCodable {
    let data = try JSONEncoder().encode(summary)
    let object = try JSONDecoder().decode([String: AnyCodable].self, from: data)
    return AnyCodable(object)
}

private func startResetServer(at url: URL, summary: ResetSummary) throws -> RPCServer {
    let result = try resetSummaryResult(summary)
    let server = RPCServer(socketURL: url) { request in
        RPCResponse(id: request.id, result: result)
    }
    try server.start()
    return server
}

private final class RPCRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [RPCRequest] = []

    func record(_ request: RPCRequest) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(request)
    }

    var requests: [RPCRequest] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private func writeLaunchAgentPlist(label: String, executable: String, in directory: URL) throws -> URL {
    let plist: [String: Any] = [
        "Label": label,
        "ProgramArguments": [executable, "hello"],
        "RunAtLoad": false
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    let url = directory.appendingPathComponent("\(label).plist")
    try data.write(to: url)
    return url
}
