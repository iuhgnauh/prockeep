import Foundation
import Testing
@testable import ProcKeepCore

@Suite("CommandDispatcherTests")
struct CommandDispatcherTests {
    @Test func startQueuedDuringRemoveCannotRunDeletedService() async throws {
        let fixture = try makeGenerationFixture("remove-then-start")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let supervisor = ProcessSupervisor(paths: fixture.paths)
        let dispatcher = CommandDispatcher(paths: fixture.paths, supervisor: supervisor, clamshellManager: makeIsolatedClamshell())
        let id = "remove-race"
        let params = ["id": AnyCodable(id)]
        try AppConfig.mutate(at: fixture.paths.configFile) { config in
            config.upsertDaemon(DaemonSpec(id: id, name: id, executable: "/bin/sleep", arguments: ["15"]))
        }
        let initialStart = await dispatcher.dispatch(RPCRequest(method: "svc.start", params: params))
        try #require(initialStart.error == nil)

        let beganStopping = BoundedSignal()
        let finishStopping = DispatchSemaphore(value: 0)
        supervisor.onStateChange { changedID, _, state, _ in
            guard changedID == id, state == .stopping else { return }
            beganStopping.fire()
            _ = finishStopping.wait(timeout: .now() + 5)
        }
        let removal = Task { await dispatcher.dispatch(RPCRequest(method: "svc.remove", params: params)) }
        let hasBegunStopping = await beganStopping.wait()
        #expect(hasBegunStopping)
        let start = Task { await dispatcher.dispatch(RPCRequest(method: "svc.start", params: params)) }
        // The stopping observer holds removal while the concurrent request enters.
        try? await Task.sleep(for: .milliseconds(150))
        finishStopping.signal()
        let removed = await removal.value
        let rejected = await start.value
        #expect(removed.error == nil)
        #expect(rejected.error?.code == RPCErrorCode.notFound)
        #expect(supervisor.state(for: id) == .stopped)
        #expect(AppConfig.load(from: fixture.paths.configFile).daemon(for: id) == nil)
        let ledger = StateLedger.load(from: fixture.paths.stateFile)
        #expect(!ledger.isServiceDesiredRunning(id))
        #expect(ledger.supervisedProcesses[id] == nil)
        finishStopping.signal()
        await supervisor.stop(id: id)
    }

    @Test func dispatchesServicesEnvSettingsAndDoctor() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-rpc-\(UUID().uuidString)", isDirectory: true)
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
        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: supervisor,
            clamshellManager: makeIsolatedClamshell(),
            launchAgentScanDirectory: try makeAgentsDirectory(base)
        )

        let addResp = await dispatcher.dispatch(RPCRequest(
            method: "svc.add",
            params: [
                "command": AnyCodable("/bin/sleep 5"),
                "id": AnyCodable("sleeper"),
                "startupPolicy": AnyCodable("restore"),
                "updateCommand": AnyCodable("brew upgrade sleeper")
            ]
        ))
        #expect(addResp.error == nil)
        #expect(addResp.result?.dictionaryValue?["id"]?.stringValue == "sleeper")

        let listResp = await dispatcher.dispatch(RPCRequest(method: "svc.list"))
        #expect(listResp.result?.arrayValue?.count == 1)
        #expect(listResp.result?.arrayValue?.first?.dictionaryValue?["startupPolicy"]?.stringValue == "restore")
        #expect(listResp.result?.arrayValue?.first?.dictionaryValue?["updateCommand"]?.stringValue == "brew upgrade sleeper")

        let startResp = await dispatcher.dispatch(RPCRequest(
            method: "svc.start",
            params: ["id": AnyCodable("sleeper")]
        ))
        #expect(startResp.error == nil)
        #expect(StateLedger.load(from: paths.stateFile).isServiceDesiredRunning("sleeper") == true)

        let stopResp = await dispatcher.dispatch(RPCRequest(
            method: "svc.stop",
            params: ["id": AnyCodable("sleeper")]
        ))
        #expect(stopResp.error == nil)
        #expect(StateLedger.load(from: paths.stateFile).isServiceDesiredRunning("sleeper") == false)

        let settingsResp = await dispatcher.dispatch(RPCRequest(
            method: "settings.set",
            params: [
                "hideDockIconWhenClosed": AnyCodable(false),
                "showMenuBarIcon": AnyCodable(true),
                "appearance": AnyCodable("dark")
            ]
        ))
        #expect(settingsResp.error == nil)
        #expect(settingsResp.result?.dictionaryValue?["appearance"]?.stringValue == "dark")
        #expect(settingsResp.result?.dictionaryValue?["hideDockIconWhenClosed"]?.boolValue == false)
        #expect(settingsResp.result?.dictionaryValue?["showMenuBarIcon"]?.boolValue == true)

        let docResp = await dispatcher.dispatch(RPCRequest(method: "doctor"))
        #expect(docResp.error == nil)
        #expect(docResp.result?.dictionaryValue?["checks"]?.arrayValue?.isEmpty == false)

        // Negative log lines must return invalidParams instead of crashing.
        #expect(supervisor.readLogs(id: "sleeper", lines: -5) == "")
        let badLogsResp = await dispatcher.dispatch(RPCRequest(
            method: "svc.logs",
            params: ["id": AnyCodable("sleeper"), "lines": AnyCodable(-1)]
        ))
        #expect(badLogsResp.error?.code == RPCErrorCode.invalidParams)

        // Invalid port and restartPolicy must be rejected.
        let badPortResp = await dispatcher.dispatch(RPCRequest(
            method: "svc.add",
            params: ["command": AnyCodable("/bin/sleep 1"), "healthCheckPort": AnyCodable(70000)]
        ))
        #expect(badPortResp.error?.code == RPCErrorCode.invalidParams)

        let badRestartResp = await dispatcher.dispatch(RPCRequest(
            method: "svc.add",
            params: ["command": AnyCodable("/bin/sleep 1"), "restartPolicy": AnyCodable("always")]
        ))
        #expect(badRestartResp.error?.code == RPCErrorCode.invalidParams)

        // Updating an existing service preserves list order and description.
        _ = await dispatcher.dispatch(RPCRequest(
            method: "svc.add",
            params: ["command": AnyCodable("/bin/sleep 2"), "id": AnyCodable("second")]
        ))
        try AppConfig.mutate(at: paths.configFile) { cfg in
            if let idx = cfg.daemons.firstIndex(where: { $0.id == "sleeper" }) {
                cfg.daemons[idx].description = "Kept description"
            }
        }
        _ = await dispatcher.dispatch(RPCRequest(
            method: "svc.add",
            params: ["command": AnyCodable("/bin/sleep 8"), "id": AnyCodable("sleeper")]
        ))
        let updatedConfig = AppConfig.load(from: paths.configFile)
        #expect(updatedConfig.daemons.map(\.id) == ["sleeper", "second"])
        #expect(updatedConfig.daemon(for: "sleeper")?.description == "Kept description")
    }

    @Test func importAgentsTakesOverOnlyExplicitNonEmptyLabels() async throws {
        let (base, paths) = try makeImportTestPaths("prockeep-import-v2")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = base.appendingPathComponent("agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        _ = try writeLaunchAgentPlist(label: "com.example.alpha", executable: "/bin/echo", in: agentsDir)
        _ = try writeLaunchAgentPlist(label: "com.example.beta", executable: "/bin/cat", in: agentsDir)

        let dispatcher = makeImportDispatcher(paths: paths, agentsDir: agentsDir)

        // Missing, empty, blank, and non-string labels must never import anything.
        let rejected: [[String: AnyCodable]] = [
            ["scanOnly": AnyCodable(false)],
            ["scanOnly": AnyCodable(false), "labels": AnyCodable([String]())],
            ["scanOnly": AnyCodable(false), "labels": AnyCodable([""])],
            ["scanOnly": AnyCodable(false), "labels": AnyCodable(["   "])],
            ["scanOnly": AnyCodable(false), "labels": AnyCodable([AnyCodable(1)])]
        ]
        for params in rejected {
            let response = await dispatcher.dispatch(RPCRequest(method: RPCMethod.importAgents, params: params))
            #expect(response.error?.code == RPCErrorCode.invalidParams)
        }
        #expect(AppConfig.load(from: paths.configFile).daemons.isEmpty)

        // Whitespace is trimmed and duplicates collapse before matching.
        let accepted = await dispatcher.dispatch(RPCRequest(
            method: RPCMethod.importAgents,
            params: [
                "scanOnly": AnyCodable(false),
                "labels": AnyCodable(["  com.example.alpha  ", "com.example.alpha"]),
                "bootout": AnyCodable(false)
            ]
        ))
        #expect(accepted.error == nil)
        #expect(accepted.result?.dictionaryValue?["imported"]?.arrayValue?.count == 1)
        let config = AppConfig.load(from: paths.configFile)
        #expect(config.daemons.count == 1)
        #expect(config.daemons.first?.executable == "/bin/echo")
    }

    @Test func importAgentsScanUsesInjectedDirectoryWithoutWritingConfig() async throws {
        let (base, paths) = try makeImportTestPaths("prockeep-import-scan")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = base.appendingPathComponent("agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        _ = try writeLaunchAgentPlist(label: "com.example.scan", executable: "/bin/echo", in: agentsDir)

        let dispatcher = makeImportDispatcher(paths: paths, agentsDir: agentsDir)
        let response = await dispatcher.dispatch(RPCRequest(
            method: RPCMethod.importAgents,
            params: ["scanOnly": AnyCodable(true)]
        ))
        #expect(response.error == nil)
        let agents = response.result?.dictionaryValue?["agents"]?.arrayValue ?? []
        #expect(agents.count == 1)
        #expect(agents.first?.dictionaryValue?["label"]?.stringValue == "com.example.scan")
        #expect(!FileManager.default.fileExists(atPath: paths.configFile.path))
    }

    @Test func clamshellToggleRetriesOffAfterFailedRestore() async throws {
        let (base, paths) = try makeImportTestPaths("prockeep-clamshell-toggle")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = DispatcherClamshellSystem()
        system.authorized = true
        let clamshell = ClamshellManager(system: system, watchdog: DispatcherClamshellWatchdog())
        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: ProcessSupervisor(paths: paths),
            clamshellManager: clamshell,
            launchAgentScanDirectory: try makeAgentsDirectory(base),
            launchctlRunner: LaunchctlCommandRunner { _, _ in LaunchctlCommandResult(exitStatus: 1) }
        )

        let onResponse = await dispatcher.dispatch(RPCRequest(method: "clamshell.on"))
        #expect(onResponse.error == nil)
        #expect(system.sleepDisabled == true)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)

        system.pmsetSetExitCode = 1
        let offResponse = await dispatcher.dispatch(RPCRequest(method: "clamshell.off"))
        #expect(offResponse.error != nil)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)

        let enabledRequestsBefore = system.sudoCommands.filter { $0.1.last == "1" }.count
        let toggleResponse = await dispatcher.dispatch(RPCRequest(method: "clamshell.toggle"))
        #expect(toggleResponse.error != nil)
        #expect(system.sudoCommands.filter { $0.1.last == "1" }.count == enabledRequestsBefore)
        #expect(system.sudoCommands.filter { $0.1.last == "0" }.count == 2)
    }

    @Test func clamshellToggleRetriesOffAfterExternalRestoreFailureWithoutRecord() async throws {
        let (base, paths) = try makeImportTestPaths("prockeep-clamshell-toggle-external")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = DispatcherClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetSetExitCode = 1
        let clamshell = ClamshellManager(system: system, watchdog: DispatcherClamshellWatchdog())
        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: ProcessSupervisor(paths: paths),
            clamshellManager: clamshell,
            launchAgentScanDirectory: try makeAgentsDirectory(base),
            launchctlRunner: LaunchctlCommandRunner { _, _ in LaunchctlCommandResult(exitStatus: 1) }
        )

        let offResponse = await dispatcher.dispatch(RPCRequest(method: "clamshell.off"))
        #expect(offResponse.error != nil)
        // A failed explicit off for an externally-owned SleepDisabled value must not
        // fabricate a ProcKeep ownership record.
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)

        // The toggle must still retry off because SleepDisabled is currently true.
        let toggleResponse = await dispatcher.dispatch(RPCRequest(method: "clamshell.toggle"))
        #expect(toggleResponse.error != nil)
        #expect(system.sudoCommands.filter { $0.1.last == "0" }.count == 2)
        #expect(system.sudoCommands.filter { $0.1.last == "1" }.isEmpty)

        // Reset must leave the external SleepDisabled value alone and must not report
        // a failure or retain the XDG tree.
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )
        #expect(summary.clamshellSleepRecovery == .notNeeded)
        #expect(summary.hasFailures == false)
        #expect(summary.removedXDGDirs == true)
        #expect(system.sudoCommands.filter { $0.1.last == "1" }.isEmpty)
    }

    @Test func doctorDoesNotSuggestResetForExternalSleepDisabled() async throws {
        let (base, paths) = try makeImportTestPaths("prockeep-doctor-clamshell")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = DispatcherClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: ProcessSupervisor(paths: paths),
            clamshellManager: ClamshellManager(system: system, watchdog: DispatcherClamshellWatchdog()),
            launchAgentScanDirectory: try makeAgentsDirectory(base),
            launchctlRunner: LaunchctlCommandRunner { _, _ in LaunchctlCommandResult(exitStatus: 1) }
        )

        let external = await dispatcher.dispatch(RPCRequest(method: "doctor"))
        let externalCheck = try #require(clamshellCheck(in: external))
        #expect(externalCheck["ok"]?.boolValue == true)
        let externalDetail = try #require(externalCheck["detail"]?.stringValue)
        #expect(externalDetail.contains("SleepDisabled=1"))
        #expect(!externalDetail.contains("prockeep reset"))

        try StateLedger.mutate(at: paths.stateFile) { ledger in
            ledger.systemMutations.clamshellDisabledByTool = true
        }
        let managed = await dispatcher.dispatch(RPCRequest(method: "doctor"))
        let managedCheck = try #require(clamshellCheck(in: managed))
        #expect(managedCheck["ok"]?.boolValue == false)
        let managedDetail = try #require(managedCheck["detail"]?.stringValue)
        #expect(managedDetail.contains("prockeep clamshell off"))
    }
}

private func clamshellCheck(in response: RPCResponse) -> [String: AnyCodable]? {
    response.result?.dictionaryValue?["checks"]?.arrayValue?
        .compactMap(\.dictionaryValue)
        .first { $0["name"]?.stringValue == "clamshell_sleep_residual" }
}

private func makeAgentsDirectory(_ base: URL) throws -> URL {
    let url = base.appendingPathComponent("agents", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeIsolatedClamshell() -> ClamshellManager {
    ClamshellManager(system: DispatcherClamshellSystem(), watchdog: DispatcherClamshellWatchdog())
}

private final class DispatcherClamshellSystem: ClamshellSystemProviding, @unchecked Sendable {
    private let lock = NSLock()
    var authorized = false
    var sleepDisabled = false
    var pmsetSetExitCode: Int32 = 0
    var privilegedExitCode: Int32 = 0
    private var executed: [(String, [String])] = []

    var sudoCommands: [(String, [String])] {
        lock.lock()
        defer { lock.unlock() }
        return executed.filter { $0.0 == ClamshellManager.sudoPath }
    }

    var sudoersFilePath: String { "/private/tmp/prockeep-dispatch-clamshell-test" }

    private final class Token: ClamshellObserverToken, @unchecked Sendable {
        func invalidate() {}
    }

    func currentUsername() -> String { "dispatcher" }

    func isSudoersAuthorized() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return authorized
    }

    func currentPowerInfo() -> ClamshellPowerInfo {
        ClamshellPowerInfo(source: .ac, batteryPercent: 100)
    }

    func startPowerObserver(
        _ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void
    ) -> (any ClamshellObserverToken)? {
        Token()
    }

    func runCommand(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String]
    ) -> ClamshellCommandResult {
        lock.lock()
        executed.append((executable, arguments))
        let code = pmsetSetExitCode
        if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
            let value = sleepDisabled ? 1 : 0
            lock.unlock()
            return ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t\(value)\n")
        }
        if executable == ClamshellManager.sudoPath,
           arguments.count == 5,
           arguments[3] == "disablesleep" {
            if code == 0 {
                sleepDisabled = arguments[4] == "1"
            }
            lock.unlock()
            return ClamshellCommandResult(exitStatus: code, output: code == 0 ? "" : "sudo error")
        }
        lock.unlock()
        return ClamshellCommandResult(exitStatus: 0)
    }

    func runPrivilegedOperation(
        _ operation: ClamshellPrivilegedOperation,
        prompt: String
    ) -> ClamshellCommandResult {
        lock.lock()
        let code = privilegedExitCode
        lock.unlock()
        return ClamshellCommandResult(exitStatus: code, output: code == 0 ? "" : "denied")
    }
}

private final class DispatcherClamshellWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    var activePID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return running ? 9999 : nil
    }

    func start() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        running = true
        return 9999
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }
}

private func makeImportTestPaths(_ prefix: String) throws -> (base: URL, paths: XDGPaths) {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    let paths = XDGPaths(
        configDir: base.appendingPathComponent("cfg"),
        dataDir: base.appendingPathComponent("data"),
        stateDir: base.appendingPathComponent("state"),
        cacheDir: base.appendingPathComponent("cache"),
        runtimeDir: base.appendingPathComponent("run")
    )
    try paths.ensureDirectoriesExist()
    return (base, paths)
}

private func makeImportDispatcher(paths: XDGPaths, agentsDir: URL) -> CommandDispatcher {
    CommandDispatcher(
        paths: paths,
        supervisor: ProcessSupervisor(paths: paths),
        clamshellManager: makeIsolatedClamshell(),
        launchAgentScanDirectory: agentsDir,
        launchctlRunner: LaunchctlCommandRunner { _, _ in
            Issue.record("launchctl must not be invoked when bootout=false")
            return LaunchctlCommandResult(exitStatus: 1)
        }
    )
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
