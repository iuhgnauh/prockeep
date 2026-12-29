import Foundation
import Testing
@testable import ProcKeepCore

@Suite("LaunchAgentGuardTests")
struct LaunchAgentGuardTests {
    @Test func initialRunEstablishesBaselineWithoutFalsePositivesAndFlagsResurrectedBlocked() {
        let existing = UserLaunchAgentItem(
            label: "com.example.existing",
            scope: .userAgent,
            plistPath: "/Users/test/Library/LaunchAgents/com.example.existing.plist",
            executable: "/usr/bin/true"
        )
        let blocked = UserLaunchAgentItem(
            label: "com.valvesoftware.steamclean",
            scope: .userAgent,
            plistPath: "/Users/test/Library/LaunchAgents/com.valvesoftware.steamclean.plist",
            executable: "/usr/bin/true"
        )
        let sysDaemon = UserLaunchAgentItem(
            label: "com.nssurge.surge-mac.helper",
            scope: .systemDaemon,
            plistPath: "/Library/LaunchDaemons/com.nssurge.surge-mac.helper.plist",
            executable: "/usr/bin/true"
        )

        let firstEval = LaunchAgentGuard.evaluate(
            userAgents: [existing, blocked],
            systemAgents: [sysDaemon],
            knownLabels: nil,
            blockedLabels: ["com.valvesoftware.steamclean"]
        )
        #expect(firstEval.newlyDiscovered.isEmpty)
        #expect(firstEval.resurrectedBlocked.map(\.label) == ["com.valvesoftware.steamclean"])
        #expect(firstEval.initializedBaseline == ["com.example.existing", "com.nssurge.surge-mac.helper"])

        let newcomer = UserLaunchAgentItem(
            label: "com.vendor.sneaky",
            scope: .userAgent,
            plistPath: "/Users/test/Library/LaunchAgents/com.vendor.sneaky.plist",
            executable: "/usr/bin/true"
        )
        let secondEval = LaunchAgentGuard.evaluate(
            userAgents: [existing, newcomer],
            systemAgents: [sysDaemon],
            knownLabels: firstEval.initializedBaseline,
            blockedLabels: ["com.valvesoftware.steamclean"]
        )
        #expect(secondEval.initializedBaseline == nil)
        #expect(secondEval.newlyDiscovered.map(\.label) == ["com.vendor.sneaky"])
        #expect(secondEval.resurrectedBlocked.isEmpty)

        let acknowledged = LaunchAgentGuard.acknowledge(
            labels: ["com.vendor.sneaky"],
            into: firstEval.initializedBaseline
        )
        let thirdEval = LaunchAgentGuard.evaluate(
            userAgents: [existing, newcomer],
            systemAgents: [sysDaemon],
            knownLabels: acknowledged,
            blockedLabels: ["com.valvesoftware.steamclean"]
        )
        #expect(thirdEval.newlyDiscovered.isEmpty)
    }

    @Test func systemScopeScannerReadsAgentsAndDaemonsWithoutTakeover() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-sysscan-\(UUID().uuidString)", isDirectory: true)
        let agentsDir = base.appendingPathComponent("LaunchAgents", isDirectory: true)
        let daemonsDir = base.appendingPathComponent("LaunchDaemons", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: daemonsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let agentPlist: [String: Any] = [
            "Label": "com.vendor.sysagent",
            "ProgramArguments": ["/bin/echo", "hi"],
            "RunAtLoad": true
        ]
        let daemonPlist: [String: Any] = [
            "Label": "com.vendor.sysdaemon",
            "ProgramArguments": ["/bin/echo", "daemon"],
            "KeepAlive": true
        ]
        let applePlist: [String: Any] = [
            "Label": "com.apple.ignored",
            "ProgramArguments": ["/bin/echo", "apple"]
        ]
        try PropertyListSerialization.data(fromPropertyList: agentPlist, format: .xml, options: 0)
            .write(to: agentsDir.appendingPathComponent("com.vendor.sysagent.plist"))
        try PropertyListSerialization.data(fromPropertyList: daemonPlist, format: .xml, options: 0)
            .write(to: daemonsDir.appendingPathComponent("com.vendor.sysdaemon.plist"))
        try PropertyListSerialization.data(fromPropertyList: applePlist, format: .xml, options: 0)
            .write(to: daemonsDir.appendingPathComponent("com.apple.ignored.plist"))

        let items = UserLaunchAgentManager.scanSystemItems(
            agentsDirectory: agentsDir,
            daemonsDirectory: daemonsDir,
            disabledOverrides: [:],
            loadedPIDs: ["com.vendor.sysdaemon": 4242]
        )
        #expect(items.count == 2)
        #expect(items[0].label == "com.vendor.sysagent")
        #expect(items[0].scope == .systemAgent)
        #expect(items[0].canTakeOver == false)
        #expect(items[1].label == "com.vendor.sysdaemon")
        #expect(items[1].scope == .systemDaemon)
        #expect(items[1].pid == 4242)
        #expect(items[1].canTakeOver == false)
    }

    @Test func inspectExecutableRecognizesRootStyleExecuteBitsAndRejectsNonExecutableFiles() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-execbits-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        // Mode 0o441 has an execute bit set for another class while owner lacks X_OK,
        // mirroring root-owned 0544 helpers in /Library/PrivilegedHelperTools.
        let helperURL = base.appendingPathComponent("privileged.helper")
        try Data("#!/bin/sh\n".utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o441], ofItemAtPath: helperURL.path)
        #expect(UserLaunchAgentManager.inspectExecutable(at: helperURL.path).exists == true)

        // Mode 0o644 has no execute bits at all and must still be treated as non-executable.
        let plainURL = base.appendingPathComponent("plain.txt")
        try Data("not executable\n".utf8).write(to: plainURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: plainURL.path)
        #expect(UserLaunchAgentManager.inspectExecutable(at: plainURL.path).exists == false)
    }

    @Test func guardConfigNormalizesAndPersistsBlockedLabels() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-guardcfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var cfg = AppConfig()
        #expect(cfg.launchAgentGuard.watchNewAgents == true)
        cfg.launchAgentGuard.block("  com.valvesoftware.steamclean  ")
        cfg.launchAgentGuard.block("com.valvesoftware.steamclean")
        cfg.launchAgentGuard.block("com.adobe.armdc")
        #expect(cfg.launchAgentGuard.blockedLabels == ["com.adobe.armdc", "com.valvesoftware.steamclean"])

        let cfgURL = base.appendingPathComponent("config.json")
        try cfg.save(to: cfgURL)
        let loaded = AppConfig.load(from: cfgURL)
        #expect(loaded.launchAgentGuard == cfg.launchAgentGuard)

        var mutable = loaded
        mutable.launchAgentGuard.unblock("com.adobe.armdc")
        #expect(mutable.launchAgentGuard.blockedLabels == ["com.valvesoftware.steamclean"])
    }

    @Test func clamshellDesiredStatePersistsAcrossCleanShutdownAndRestoresOnLaunch() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-persist-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        final class MockSystem: ClamshellSystemProviding, @unchecked Sendable {
            var sleepDisabled = false
            var powerSource: ClamshellPowerSource = .ac
            var batteryPercent: Int? = 85
            func isSudoersAuthorized() -> Bool { true }
            var sudoersFilePath: String { "/tmp/mock-sudoers" }
            func currentUsername() -> String { "admin" }
            func currentPowerInfo() -> ClamshellPowerInfo {
                ClamshellPowerInfo(source: powerSource, batteryPercent: batteryPercent)
            }
            func runCommand(executable: String, arguments: [String], extraEnvironment: [String: String]) -> ClamshellCommandResult {
                if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
                    return ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t\(sleepDisabled ? 1 : 0)\n")
                }
                if executable == ClamshellManager.sudoPath, let last = arguments.last {
                    sleepDisabled = (last == "1")
                    return ClamshellCommandResult(exitStatus: 0, output: "")
                }
                return ClamshellCommandResult(exitStatus: 0, output: "")
            }
            func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult {
                ClamshellCommandResult(exitStatus: 0, output: "")
            }
            func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)? {
                final class DummyToken: ClamshellObserverToken { func invalidate() {} }
                return DummyToken()
            }
        }

        final class MockWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
            var activePID: Int32? = nil
            func start() -> Int32? { activePID = 9999; return 9999 }
            func stop() { activePID = nil }
        }

        let sys = MockSystem()
        let wd = MockWatchdog()
        let mgr1 = ClamshellManager(system: sys, watchdog: wd)
        mgr1.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)

        var ledger = StateLedger()
        _ = try mgr1.setEnabled(true, pauseOnBattery: true, autoOffMinutes: 0, ledger: &ledger)
        #expect(ledger.clamshellDesiredEnabled == true)
        #expect(sys.sleepDisabled == true)

        // Clean shutdown restores OS sleep for safety, but preserves desired intent.
        mgr1.shutdown(ledger: &ledger)
        #expect(sys.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(ledger.clamshellDesiredEnabled == true)

        // Relaunch restores permanent Clamshell Awake automatically.
        let mgr2 = ClamshellManager(system: sys, watchdog: wd)
        mgr2.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        let restored = mgr2.restoreDesiredStateOnLaunch(pauseOnBattery: true, autoOffMinutes: 0, ledger: &ledger)
        #expect(restored?.state == .activeOnAC)
        #expect(sys.sleepDisabled == true)

        // Explicit disable clears persisted desire.
        _ = try mgr2.setEnabled(false, pauseOnBattery: true, autoOffMinutes: 0, ledger: &ledger)
        #expect(ledger.clamshellDesiredEnabled == false)
        #expect(sys.sleepDisabled == false)
    }

    @Test func commandDispatcherHandlesAgentsAndNonInteractivePrecondition() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-agents-rpc-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        let scanDir = base.appendingPathComponent("LaunchAgents", isDirectory: true)
        try paths.ensureDirectoriesExist()
        try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths)
        let dispatcher = CommandDispatcher(
            paths: paths,
            supervisor: supervisor,
            launchAgentScanDirectory: scanDir
        )

        let blockResp = await dispatcher.dispatch(RPCRequest(
            method: "agents.block",
            params: ["label": AnyCodable("com.vendor.noisy")]
        ))
        #expect(blockResp.error == nil)
        #expect(AppConfig.load(from: paths.configFile).launchAgentGuard.isBlocked("com.vendor.noisy"))

        let blockedResp = await dispatcher.dispatch(RPCRequest(method: "agents.blocked", params: [:]))
        #expect(blockedResp.result?.dictionaryValue?["blockedLabels"]?.arrayValue?.compactMap(\.stringValue) == ["com.vendor.noisy"])

        let unblockResp = await dispatcher.dispatch(RPCRequest(
            method: "agents.unblock",
            params: ["label": AnyCodable("com.vendor.noisy")]
        ))
        #expect(unblockResp.error == nil)
        #expect(!AppConfig.load(from: paths.configFile).launchAgentGuard.isBlocked("com.vendor.noisy"))

        let setupNonInteractive = await dispatcher.dispatch(RPCRequest(
            method: "clamshell.setup",
            params: ["nonInteractive": AnyCodable(true)]
        ))
        #expect(setupNonInteractive.error?.code == RPCErrorCode.preconditionFailed)
    }
}
