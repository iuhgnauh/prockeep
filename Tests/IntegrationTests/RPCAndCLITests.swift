import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

@Suite("RPCAndCLITests")
struct RPCAndCLITests {
    @Test func liveRPCServerRoundtripAndClientDisconnectSafety() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ms-\(shortID)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths)
        let dispatcher = CommandDispatcher(paths: paths, supervisor: supervisor)
        let server = RPCServer(socketURL: paths.rpcSocketURL) { req in
            await dispatcher.dispatch(req)
        }
        try server.start()
        defer { server.stop() }

        let client = RPCClient(socketURL: paths.rpcSocketURL)
        #expect(client.isServerReachable() == true)

        let resp = try client.send(method: "status")
        #expect(resp.error == nil)
        #expect(resp.result?.dictionaryValue?["app"]?.stringValue == "ProcKeep")
        #expect(resp.result?.dictionaryValue?["version"]?.stringValue == AppIdentity.version)

        // Simulate a client disconnecting immediately after sending a request (SIGPIPE safety).
        let rawFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(rawFD >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(paths.rpcSocketURL.path.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (idx, byte) in pathBytes.enumerated() {
                raw[idx] = UInt8(bitPattern: byte)
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(rawFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connected == 0)
        let payload = Data("{\"jsonrpc\":\"2.0\",\"id\":\"drop\",\"method\":\"status\"}\n".utf8)
        _ = payload.withUnsafeBytes { write(rawFD, $0.baseAddress!, payload.count) }
        close(rawFD)

        // Server remains alive and serves subsequent requests cleanly.
        try? await Task.sleep(nanoseconds: 100_000_000)
        let followUp = try client.send(method: "status")
        #expect(followUp.error == nil)
        #expect(followUp.result?.dictionaryValue?["app"]?.stringValue == "ProcKeep")
    }

    @Test func cliExecutablePreservesCommandFlagsAndRejectsInvalidLines() throws {
        let runnerDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let cliURL = runnerDir.appendingPathComponent("prockeep")
        try #require(FileManager.default.isExecutableFile(atPath: cliURL.path), "Build prockeep next to ProcKeepTestRunner")

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-cli-e2e-\(UUID().uuidString)", isDirectory: true)
        let cfgDir = base.appendingPathComponent("cfg")
        let dataDir = base.appendingPathComponent("data")
        let stateDir = base.appendingPathComponent("state")
        let cacheDir = base.appendingPathComponent("cache")
        let runDir = base.appendingPathComponent("run")
        for dir in [cfgDir, dataDir, stateDir, cacheDir, runDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }

        func runCLI(_ args: [String]) throws -> (status: Int32, stdout: String, env: [String: String]) {
            let p = Process()
            p.executableURL = cliURL
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["XDG_CONFIG_HOME"] = cfgDir.path
            env["XDG_DATA_HOME"] = dataDir.path
            env["XDG_STATE_HOME"] = stateDir.path
            env["XDG_CACHE_HOME"] = cacheDir.path
            env["XDG_RUNTIME_DIR"] = runDir.path
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (p.terminationStatus, String(decoding: data, as: UTF8.self), env)
        }

        let addRes = try runCLI(["--offline", "svc", "add", "--id", "echoer", "/bin/echo", "--json"])
        #expect(addRes.status == 0)
        let paths = XDGPaths(environment: addRes.env)
        let cfg = AppConfig.load(from: paths.configFile)
        #expect(cfg.daemon(for: "echoer")?.arguments == ["--json"])

        let badLogsRes = try runCLI(["--offline", "svc", "logs", "echoer", "--lines", "-3"])
        #expect(badLogsRes.status != 0)

        let helpRes = try runCLI(["--offline", "svc", "add", "--help"])
        #expect(helpRes.status == 0)
        #expect(helpRes.stdout.contains("Usage:"))
        let cfgAfterHelp = AppConfig.load(from: paths.configFile)
        #expect(cfgAfterHelp.daemon(for: "help") == nil)

        let clamshellStatusRes = try runCLI(["--offline", "clamshell", "status", "--json"])
        #expect(clamshellStatusRes.status == 0)
        let statusData = Data(clamshellStatusRes.stdout.utf8)
        let statusObj = try JSONSerialization.jsonObject(with: statusData) as? [String: Any]
        #expect(statusObj?["state"] as? String != nil)
        #expect(statusObj?["authorized"] as? Bool != nil)
        #expect(statusObj?["powerSource"] as? String != nil)
        #expect(statusObj?["pauseOnBattery"] as? Bool == true)

        let configCLIRes = try runCLI(["--offline", "clamshell", "config", "--pause-on-battery", "false", "--json"])
        #expect(configCLIRes.status == 0)
        let configObj = try JSONSerialization.jsonObject(with: Data(configCLIRes.stdout.utf8)) as? [String: Any]
        #expect(configObj?["pauseOnBattery"] as? Bool == false)
        #expect(AppConfig.load(from: paths.configFile).clamshell.pauseOnBattery == false)

        let badConfigCLIRes = try runCLI(["--offline", "clamshell", "config", "--pause-on-battery", "maybe"])
        #expect(badConfigCLIRes.status != 0)

        let badClamshellRes = try runCLI(["--offline", "clamshell", "invalid-sub"])
        #expect(badClamshellRes.status != 0)
    }

    @Test func clamshellRPCMethodsRouteAndReportResidualInDoctor() async throws {
        final class FakeToken: ClamshellObserverToken, @unchecked Sendable {
            func invalidate() {}
        }

        final class FakeSystem: ClamshellSystemProviding, @unchecked Sendable {
            private let lock = NSLock()
            var sudoersFilePath: String { "/private/etc/sudoers.d/prockeep-clamshell-tester" }
            var authorized = false
            var powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 85)
            var sleepDisabled = false
            var pmsetSetExitCode: Int32 = 0

            func currentUsername() -> String { "tester" }
            func isSudoersAuthorized() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return authorized
            }
            func currentPowerInfo() -> ClamshellPowerInfo {
                lock.lock()
                defer { lock.unlock() }
                return powerInfo
            }
            func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)? {
                FakeToken()
            }
            func runCommand(executable: String, arguments: [String], extraEnvironment: [String: String]) -> ClamshellCommandResult {
                lock.lock()
                defer { lock.unlock() }
                if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
                    return ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t\(sleepDisabled ? 1 : 0)\n")
                }
                if executable == ClamshellManager.sudoPath && arguments == ["-n", ClamshellManager.pmsetPath, "-a", "disablesleep", "1"] {
                    if pmsetSetExitCode == 0 { sleepDisabled = true }
                    return ClamshellCommandResult(exitStatus: pmsetSetExitCode, output: "pmset failure")
                }
                if executable == ClamshellManager.sudoPath && arguments == ["-n", ClamshellManager.pmsetPath, "-a", "disablesleep", "0"] {
                    if pmsetSetExitCode == 0 { sleepDisabled = false }
                    return ClamshellCommandResult(exitStatus: pmsetSetExitCode, output: "pmset failure")
                }
                return ClamshellCommandResult(exitStatus: 0)
            }
            func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult {
                lock.lock()
                defer { lock.unlock() }
                switch operation {
                case .installSudoers:
                    authorized = true
                case .removeSudoers:
                    authorized = false
                    sleepDisabled = false
                }
                return ClamshellCommandResult(exitStatus: 0)
            }
        }

        final class FakeWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
            var activePID: Int32?
            func start() -> Int32? { activePID = 4242; return 4242 }
            func stop() { activePID = nil }
        }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-rpc-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let system = FakeSystem()
        let clamshell = ClamshellManager(system: system, watchdog: FakeWatchdog())
        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: ProcessSupervisor(paths: paths),
            clamshellManager: clamshell
        )

        let unauthOn = await dispatcher.dispatch(RPCRequest(method: "clamshell.on"))
        #expect(unauthOn.error?.code == RPCErrorCode.preconditionFailed)

        let setupResp = await dispatcher.dispatch(RPCRequest(method: "clamshell.setup"))
        #expect(setupResp.error == nil)
        #expect(setupResp.result?.dictionaryValue?["state"]?.stringValue == "off")
        #expect(setupResp.result?.dictionaryValue?["authorized"]?.boolValue == true)
        #expect(setupResp.result?.dictionaryValue?["pauseOnBattery"]?.boolValue == true)
        #expect(setupResp.result?.dictionaryValue?["batteryPercent"]?.intValue == 85)

        // Turn on while on battery with default pauseOnBattery == true -> paused_on_battery
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 85)
        let toggleOnBatt = await dispatcher.dispatch(RPCRequest(method: "clamshell.toggle"))
        #expect(toggleOnBatt.error == nil)
        #expect(toggleOnBatt.result?.dictionaryValue?["state"]?.stringValue == "paused_on_battery")
        #expect(toggleOnBatt.result?.dictionaryValue?["sleepDisabled"]?.boolValue == false)

        // Update config pauseOnBattery=false via RPC -> immediately transitions to active_on_battery
        let cfgAllowBatt = await dispatcher.dispatch(RPCRequest(
            method: "clamshell.config",
            params: ["pauseOnBattery": AnyCodable(false)]
        ))
        #expect(cfgAllowBatt.error == nil)
        #expect(cfgAllowBatt.result?.dictionaryValue?["state"]?.stringValue == "active_on_battery")
        #expect(cfgAllowBatt.result?.dictionaryValue?["pauseOnBattery"]?.boolValue == false)
        #expect(cfgAllowBatt.result?.dictionaryValue?["sleepDisabled"]?.boolValue == true)

        let globalStatus = await dispatcher.dispatch(RPCRequest(method: "status"))
        #expect(globalStatus.result?.dictionaryValue?["clamshellState"]?.stringValue == "active_on_battery")
        #expect(globalStatus.result?.dictionaryValue?["clamshellPauseOnBattery"]?.boolValue == false)
        #expect(globalStatus.result?.dictionaryValue?["clamshellBatteryPercent"]?.intValue == 85)

        system.pmsetSetExitCode = 1
        let failedPause = await dispatcher.dispatch(RPCRequest(
            method: "clamshell.config",
            params: ["pauseOnBattery": AnyCodable(true)]
        ))
        #expect(failedPause.error != nil)
        #expect(AppConfig.load(from: paths.configFile).clamshell.pauseOnBattery == false)
        #expect(clamshell.currentStatus(ledger: StateLedger.load(from: paths.stateFile)).pauseOnBattery == false)
        #expect(system.sleepDisabled == true)
        system.pmsetSetExitCode = 0

        let badCfg = await dispatcher.dispatch(RPCRequest(method: "clamshell.config", params: [:]))
        #expect(badCfg.error?.code == RPCErrorCode.invalidParams)

        let toggleOff = await dispatcher.dispatch(RPCRequest(method: "clamshell.toggle"))
        #expect(toggleOff.error == nil)
        #expect(toggleOff.result?.dictionaryValue?["state"]?.stringValue == "off")
        #expect(toggleOff.result?.dictionaryValue?["sleepDisabled"]?.boolValue == false)

        try StateLedger.mutate(at: paths.stateFile) { $0.systemMutations.clamshellDisabledByTool = true }
        let doctorResidual = await dispatcher.dispatch(RPCRequest(method: "doctor"))
        let checks = doctorResidual.result?.dictionaryValue?["checks"]?.arrayValue?.compactMap(\.dictionaryValue) ?? []
        let residualCheck = checks.first { $0["name"]?.stringValue == "clamshell_sleep_residual" }
        #expect(residualCheck?["ok"]?.boolValue == false)

        _ = await dispatcher.dispatch(RPCRequest(method: "clamshell.off"))
        let doctorClean = await dispatcher.dispatch(RPCRequest(method: "doctor"))
        let cleanChecks = doctorClean.result?.dictionaryValue?["checks"]?.arrayValue?.compactMap(\.dictionaryValue) ?? []
        let cleanResidualCheck = cleanChecks.first { $0["name"]?.stringValue == "clamshell_sleep_residual" }
        #expect(cleanResidualCheck?["ok"]?.boolValue == true)

        let removeResp = await dispatcher.dispatch(RPCRequest(method: "clamshell.removeHelper"))
        #expect(removeResp.error == nil)
        #expect(removeResp.result?.dictionaryValue?["state"]?.stringValue == "not_authorized")
        #expect(removeResp.result?.dictionaryValue?["authorized"]?.boolValue == false)
    }
}
