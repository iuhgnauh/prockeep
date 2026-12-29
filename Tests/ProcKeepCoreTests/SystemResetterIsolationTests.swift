import Foundation
import Testing
@testable import ProcKeepCore

final class ResetFakeClamshellSystem: ClamshellSystemProviding, @unchecked Sendable {
    private let lock = NSLock()
    var authorized = true
    var sleepDisabled = true
    var pmsetRestoreExitCode: Int32 = 0

    var sudoersFilePath: String { "/private/tmp/prockeep-reset-test-sudoers" }

    private final class Token: ClamshellObserverToken, @unchecked Sendable {
        func invalidate() {}
    }

    func currentUsername() -> String { "resetter" }
    func isSudoersAuthorized() -> Bool { lock.lock(); defer { lock.unlock() }; return authorized }
    func currentPowerInfo() -> ClamshellPowerInfo { ClamshellPowerInfo(source: .ac, batteryPercent: 100) }
    func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)? {
        Token()
    }

    func runCommand(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String]
    ) -> ClamshellCommandResult {
        lock.lock()
        defer { lock.unlock() }
        if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
            return ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t\(sleepDisabled ? 1 : 0)\n")
        }
        if executable == ClamshellManager.sudoPath,
           arguments == ["-n", ClamshellManager.pmsetPath, "-a", "disablesleep", "0"] {
            let code = pmsetRestoreExitCode
            if code == 0 {
                sleepDisabled = false
            }
            return ClamshellCommandResult(exitStatus: code, output: code == 0 ? "" : "pmset denied")
        }
        return ClamshellCommandResult(exitStatus: 0)
    }

    func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult {
        ClamshellCommandResult(exitStatus: -1, output: "not used by this test")
    }
}

final class SpyLoginItemResetter: LoginItemResetting, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedFlags: [Bool] = []
    var result = true
    var failure: (any Error)?

    var calls: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return recordedFlags
    }

    func removeLoginItem(recordedInstalled: Bool) async throws -> Bool {
        let outcome = record(recordedInstalled)
        if let failure {
            throw failure
        }
        return outcome
    }

    private func record(_ recordedInstalled: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        recordedFlags.append(recordedInstalled)
        return result
    }
}

@Suite("SystemResetterIsolationTests")
struct SystemResetterIsolationTests {
    private struct LoginItemCallback: LoginItemResetting {
        let duringRemoval: @Sendable () throws -> Void

        func removeLoginItem(recordedInstalled: Bool) async throws -> Bool {
            try duringRemoval()
            return false
        }
    }

    @Test(arguments: [true, false])
    func resetRestoresSleepEnabledDuringAsynchronousCleanup(removeXDG: Bool) async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }
        let system = MockClamshellSystem()
        system.authorized = true
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        let loginItem = LoginItemCallback {
            try StateLedger.mutate(at: paths.stateFile) { ledger in
                let status = try manager.setEnabled(true, ledger: &ledger)
                #expect(status.sleepDisabled)
                ledger.ui.selectedSidebar = "settings"
            }
        }

        let summary = await SystemResetter.resetAll(
            paths: paths, clamshellManager: manager, loginItem: loginItem, removeXDG: removeXDG, unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery == .restored)
        #expect(!system.sleepDisabled)
        #expect(!manager.isDesiredEnabled)
        #expect(watchdog.activePID == nil)
        // A notification already queued while the observer was active must not recreate state.
        system.emitPowerChange(ClamshellPowerInfo(source: .ac, batteryPercent: 80))
        let result = StateLedger.load(from: paths.stateFile)
        #expect(!result.systemMutations.clamshellDisabledByTool)
        if removeXDG {
            #expect(summary.removedXDGDirs)
            #expect(!FileManager.default.fileExists(atPath: paths.stateDir.path))
        } else {
            #expect(result.ui.selectedSidebar == "settings")
        }
    }

    private func makePaths() throws -> XDGPaths {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-reset-isolation-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        return paths
    }

    @Test func resetRefusesToRemoveXDGWhileTakeoverIsPending() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }
        let journal = try LaunchAgentTakeoverJournal(paths: paths)
        try journal.createDirectory()
        try Data().write(to: journal.file)
        let manager = ClamshellManager(system: MockClamshellSystem(), watchdog: MockWatchdog())

        let summary = await SystemResetter.resetAll(
            paths: paths, clamshellManager: manager, removeXDG: true, unsetEnv: false
        )

        #expect(summary.hasFailures)
        #expect(!summary.removedXDGDirs)
        #expect(FileManager.default.fileExists(atPath: journal.file.path))
        #expect(FileManager.default.fileExists(atPath: paths.cacheDir.path))
    }

    @Test func resetUsesOnlyInjectedSideEffectClients() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }

        var ledger = StateLedger()
        ledger.systemMutations.loginItemInstalled = true
        ledger.systemMutations.clamshellDisabledByTool = true
        try ledger.save(to: paths.stateFile)
        try AppConfig.mutate(at: paths.configFile) { $0.general.launchAtLogin = true }

        let system = ResetFakeClamshellSystem()
        let clamshell = ClamshellManager(system: system, watchdog: ResetFakeWatchdog())
        let loginItem = SpyLoginItemResetter()

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            loginItem: loginItem,
            unsetEnv: false
        )

        #expect(loginItem.calls == [true])
        #expect(summary.removedLoginItem == true)
        #expect(summary.clamshellSleepRecovery.status == .restored)
        #expect(summary.clamshellSleepRecovery.failureReason == nil)
        #expect(system.sleepDisabled == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
        #expect(AppConfig.load(from: paths.configFile).general.launchAtLogin == false)
    }

    @Test func resetSleepRestoreFailureKeepsLedgerAndWatchdogThenLaunchRetryClears() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }

        var ledger = StateLedger()
        ledger.systemMutations.clamshellDisabledByTool = true
        try ledger.save(to: paths.stateFile)

        let system = ResetFakeClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetRestoreExitCode = 1
        let watchdog = ResetFakeWatchdog()
        _ = watchdog.start()
        let clamshell = ClamshellManager(system: system, watchdog: watchdog)

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.status == .failed)
        #expect(summary.clamshellSleepRecovery.failureReason?.isEmpty == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)

        system.pmsetRestoreExitCode = 0
        var retryLedger = StateLedger.load(from: paths.stateFile)
        #expect(clamshell.cleanupStaleStateOnLaunch(ledger: &retryLedger) == true)
        #expect(retryLedger.systemMutations.clamshellDisabledByTool == false)
        #expect(system.sleepDisabled == false)
        #expect(watchdog.stopCount == 1)
        try retryLedger.save(to: paths.stateFile)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
    }

    @Test func resetWithRemoveXDGKeepsSleepRecoveryRecordWhenRestoreFails() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }

        var ledger = StateLedger()
        ledger.systemMutations.clamshellDisabledByTool = true
        try ledger.save(to: paths.stateFile)
        try FileManager.default.createDirectory(at: paths.dataDir, withIntermediateDirectories: true)

        let system = ResetFakeClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetRestoreExitCode = 1
        let watchdog = ResetFakeWatchdog()
        _ = watchdog.start()
        let clamshell = ClamshellManager(system: system, watchdog: watchdog)

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.status == .failed)
        #expect(summary.clamshellSleepRecovery.failureReason?.isEmpty == false)
        #expect(summary.removedXDGDirs == false)
        #expect(FileManager.default.fileExists(atPath: paths.stateFile.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
        // Directories that are not the recovery record can still be removed.
        #expect(!FileManager.default.fileExists(atPath: paths.dataDir.path))

        // A later launch retries and clears the record once the restore can be confirmed.
        system.pmsetRestoreExitCode = 0
        var retryLedger = StateLedger.load(from: paths.stateFile)
        #expect(clamshell.cleanupStaleStateOnLaunch(ledger: &retryLedger) == true)
        #expect(retryLedger.systemMutations.clamshellDisabledByTool == false)
        #expect(system.sleepDisabled == false)
        #expect(watchdog.stopCount == 1)
        try retryLedger.save(to: paths.stateFile)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
    }

    @Test(arguments: [PmsetProbeFailure.unreadable, PmsetProbeFailure.missingLine])
    func resetWithoutToolRecordAndUnreadableProbeRemovesXDG(probe: PmsetProbeFailure) async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }

        let system = UnreadableProbeClamshellSystem(probe: probe)
        let clamshell = ClamshellManager(system: system, watchdog: ResetFakeWatchdog())
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        // No ProcKeep record and no watchdog: an external SleepDisabled value is not
        // ProcKeep's to restore, and an unreadable probe must not fail the reset.
        #expect(summary.clamshellSleepRecovery.status == .notNeeded)
        #expect(summary.hasFailures == false)
        #expect(summary.removedXDGDirs == true)
        #expect(system.sudoCommands.isEmpty)
        #expect(system.sleepDisabled == true)
        for dir in [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir] {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func resetSummaryEncodesTriStateClamshellRecovery() throws {
        let failed = ResetSummary(clamshellSleepRecovery: .failed("sudo: a password is required"))
        let failedData = try JSONEncoder().encode(failed)
        let failedObject = try #require(
            JSONSerialization.jsonObject(with: failedData) as? [String: Any]
        )
        let failedRecovery = try #require(failedObject["clamshellSleepRecovery"] as? [String: Any])
        #expect(failedRecovery["status"] as? String == "failed")
        #expect(failedRecovery["failureReason"] as? String == "sudo: a password is required")

        // The RPC/CLI path decodes the summary into AnyCodable dictionaries.
        let cliDecoded = try JSONDecoder().decode([String: AnyCodable].self, from: failedData)
        let cliRecovery = try #require(cliDecoded["clamshellSleepRecovery"]?.dictionaryValue)
        #expect(cliRecovery["status"]?.stringValue == "failed")
        #expect(cliRecovery["failureReason"]?.stringValue == "sudo: a password is required")

        let restored = ResetSummary(clamshellSleepRecovery: .restored)
        let restoredData = try JSONEncoder().encode(restored)
        let restoredObject = try #require(
            JSONSerialization.jsonObject(with: restoredData) as? [String: Any]
        )
        let restoredRecovery = try #require(restoredObject["clamshellSleepRecovery"] as? [String: Any])
        #expect(restoredRecovery["status"] as? String == "restored")
    }

    @Test func resetWithRemoveXDGReportsRemovedOnlyWhenAllDirectoriesAreGone() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }

        var ledger = StateLedger()
        ledger.systemMutations.loginItemInstalled = true
        try ledger.save(to: paths.stateFile)
        try AppConfig.mutate(at: paths.configFile) { $0.general.launchAtLogin = true }

        let system = ResetFakeClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        let clamshell = ClamshellManager(system: system, watchdog: ResetFakeWatchdog())

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.status == .notNeeded)
        #expect(summary.removedXDGDirs == true)
        for dir in [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir] {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func resetWithoutClientsDoesNotClaimSystemRemovals() async throws {
        let paths = try makePaths()
        defer { try? FileManager.default.removeItem(at: paths.configDir.deletingLastPathComponent()) }

        var ledger = StateLedger()
        ledger.systemMutations.loginItemInstalled = true
        try ledger.save(to: paths.stateFile)

        // Inject a fake clamshell system so this reset never probes the real pmset/sudo.
        let system = ResetFakeClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        let clamshell = ClamshellManager(system: system, watchdog: ResetFakeWatchdog())

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            unsetEnv: false
        )

        #expect(summary.removedLoginItem == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled == true)
    }

    // MARK: - removeXDG path retention

    @Test(arguments: ResetAliasedDir.allCases)
    func resetFailureWithRemoveXDGKeepsStateFileWhenRemovalDirEqualsStateDir(alias: ResetAliasedDir) async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let stateURL = base.appendingPathComponent("state", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg", isDirectory: true),
            dataDir: alias == .data ? stateURL : base.appendingPathComponent("data", isDirectory: true),
            stateDir: stateURL,
            cacheDir: alias == .cache ? stateURL : base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: alias == .runtime ? stateURL : base.appendingPathComponent("run", isDirectory: true)
        )
        try paths.ensureDirectoriesExist()
        try saveFailingClamshellLedger(paths: paths)

        let (clamshell, _, watchdog) = makeFailingClamshell()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.isFailure)
        #expect(summary.hasFailures)
        #expect(summary.removedXDGDirs == false)
        #expect(FileManager.default.fileExists(atPath: paths.stateFile.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.stopCount == 0)
    }

    @Test(arguments: ResetAliasedDir.allCases)
    func resetFailureWithRemoveXDGKeepsStateFileWhenStateDirIsNestedInRemovalDir(alias: ResetAliasedDir) async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let hostURL = base.appendingPathComponent("\(alias.rawValue)-host", isDirectory: true)
        let stateURL = hostURL.appendingPathComponent("state", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg", isDirectory: true),
            dataDir: alias == .data ? hostURL : base.appendingPathComponent("data", isDirectory: true),
            stateDir: stateURL,
            cacheDir: alias == .cache ? hostURL : base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: alias == .runtime ? hostURL : base.appendingPathComponent("run", isDirectory: true)
        )
        try paths.ensureDirectoriesExist()
        try saveFailingClamshellLedger(paths: paths)

        let (clamshell, _, watchdog) = makeFailingClamshell()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.isFailure)
        #expect(summary.removedXDGDirs == false)
        #expect(FileManager.default.fileExists(atPath: paths.stateFile.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
        #expect(FileManager.default.fileExists(atPath: hostURL.path))
        #expect(watchdog.stopCount == 0)
    }

    @Test func resetFailureWithRemoveXDGKeepsStateFileWhenStateDirIsSymlinkAliasOfDataDir() async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let dataURL = base.appendingPathComponent("data", isDirectory: true)
        let stateLinkURL = base.appendingPathComponent("state-link", isDirectory: true)
        try FileManager.default.createDirectory(at: dataURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: stateLinkURL, withDestinationURL: dataURL)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg", isDirectory: true),
            dataDir: dataURL,
            stateDir: stateLinkURL,
            cacheDir: base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: base.appendingPathComponent("run", isDirectory: true)
        )
        try paths.ensureDirectoriesExist()
        try saveFailingClamshellLedger(paths: paths)

        let (clamshell, _, watchdog) = makeFailingClamshell()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.isFailure)
        #expect(summary.removedXDGDirs == false)
        #expect(FileManager.default.fileExists(atPath: paths.stateFile.path))
        #expect(FileManager.default.fileExists(atPath: dataURL.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.stopCount == 0)
    }

    @Test(arguments: ResetAliasedDir.allCases)
    func resetFailureWithRemoveXDGKeepsConfigFileWhenConfigDirIsNestedInRemovalDir(alias: ResetAliasedDir) async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let hostURL = base.appendingPathComponent("\(alias.rawValue)-host", isDirectory: true)
        let configURL = hostURL.appendingPathComponent("cfg", isDirectory: true)
        let paths = XDGPaths(
            configDir: configURL,
            dataDir: alias == .data ? hostURL : base.appendingPathComponent("data", isDirectory: true),
            stateDir: base.appendingPathComponent("state", isDirectory: true),
            cacheDir: alias == .cache ? hostURL : base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: alias == .runtime ? hostURL : base.appendingPathComponent("run", isDirectory: true)
        )
        try paths.ensureDirectoriesExist()
        try saveFailingClamshellLedger(paths: paths)

        let (clamshell, _, _) = makeFailingClamshell()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.isFailure)
        #expect(summary.removedXDGDirs == false)
        #expect(FileManager.default.fileExists(atPath: paths.configFile.path))
        #expect(FileManager.default.fileExists(atPath: hostURL.path))
    }

    // MARK: - Persistence failure reporting

    @Test func resetReportsLedgerWriteFailureWhenStateDirIsReadOnly() async throws {
        guard geteuid() != 0 else { return }
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()
        try saveFailingClamshellLedger(paths: paths)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: paths.stateDir.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: paths.stateDir.path
            )
        }

        let (clamshell, _, _) = makeFailingClamshell()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.isFailure)
        #expect(summary.hasFailures)
        #expect(summary.stateLedgerPersisted == false)
        #expect(summary.failures.contains { $0.localizedCaseInsensitiveContains("ledger") })
        // The pre-existing retry record survives even though the new write failed.
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
    }

    @Test func resetWithRemoveXDGKeepsRecoveryRecordWhenLedgerWriteFails() async throws {
        guard geteuid() != 0 else { return }
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()
        try saveFailingClamshellLedger(paths: paths)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: paths.stateDir.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: paths.stateDir.path
            )
        }

        let (clamshell, _, _) = makeFailingClamshell()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery.isFailure)
        #expect(summary.stateLedgerPersisted == false)
        #expect(summary.removedXDGDirs == false)
        #expect(FileManager.default.fileExists(atPath: paths.stateFile.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == true)
    }

    @Test func resetReportsConfigSaveFailure() async throws {
        guard geteuid() != 0 else { return }
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: paths.configDir.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: paths.configDir.path
            )
        }

        let system = ResetFakeClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        let clamshell = ClamshellManager(system: system, watchdog: ResetFakeWatchdog())

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            unsetEnv: false
        )

        #expect(summary.hasFailures)
        #expect(summary.failures.contains { $0.localizedCaseInsensitiveContains("config") })
    }

    @Test func resetReportsXDGRemovalFailure() async throws {
        guard geteuid() != 0 else { return }
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let blockedURL = base.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg", isDirectory: true),
            dataDir: blockedURL.appendingPathComponent("data", isDirectory: true),
            stateDir: base.appendingPathComponent("state", isDirectory: true),
            cacheDir: base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: base.appendingPathComponent("run", isDirectory: true)
        )
        try paths.ensureDirectoriesExist()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: blockedURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: blockedURL.path
            )
        }

        let system = ResetFakeClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        let clamshell = ClamshellManager(system: system, watchdog: ResetFakeWatchdog())

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: clamshell,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.removedXDGDirs == false)
        #expect(summary.hasFailures)
        #expect(summary.failures.contains {
            $0.localizedCaseInsensitiveContains("xdg")
                || $0.localizedCaseInsensitiveContains("remove")
                || $0.localizedCaseInsensitiveContains("data")
        })
        #expect(FileManager.default.fileExists(atPath: paths.dataDir.path))
        #expect(!FileManager.default.fileExists(atPath: paths.stateDir.path))
    }

    @Test func resetSummaryEncodesFailuresAndLedgerPersistence() throws {
        let summary = ResetSummary(
            clamshellSleepRecovery: .failed("pmset denied"),
            failures: ["Failed to save recovery ledger: read-only"],
            stateLedgerPersisted: false
        )
        #expect(summary.hasFailures)
        let data = try JSONEncoder().encode(summary)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["failures"] as? [String] == ["Failed to save recovery ledger: read-only"])
        #expect(object["stateLedgerPersisted"] as? Bool == false)
    }

}

enum ResetAliasedDir: String, CaseIterable, Sendable {
    case data
    case cache
    case runtime
}

func makeIsolatedBase() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("prockeep-reset-isolation-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: base,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    return base
}

func makeResetPaths(base: URL) -> XDGPaths {
    XDGPaths(
        configDir: base.appendingPathComponent("cfg", isDirectory: true),
        dataDir: base.appendingPathComponent("data", isDirectory: true),
        stateDir: base.appendingPathComponent("state", isDirectory: true),
        cacheDir: base.appendingPathComponent("cache", isDirectory: true),
        runtimeDir: base.appendingPathComponent("run", isDirectory: true)
    )
}

private func saveFailingClamshellLedger(paths: XDGPaths) throws {
    var ledger = StateLedger()
    ledger.systemMutations.clamshellDisabledByTool = true
    try ledger.save(to: paths.stateFile)
}

private func makeFailingClamshell() -> (ClamshellManager, ResetFakeClamshellSystem, ResetFakeWatchdog) {
    let system = ResetFakeClamshellSystem()
    system.authorized = true
    system.sleepDisabled = true
    system.pmsetRestoreExitCode = 1
    let watchdog = ResetFakeWatchdog()
    _ = watchdog.start()
    let manager = ClamshellManager(system: system, watchdog: watchdog)
    return (manager, system, watchdog)
}

enum PmsetProbeFailure: Sendable {
    case unreadable
    case missingLine
}

private final class UnreadableProbeClamshellSystem: ClamshellSystemProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let probe: PmsetProbeFailure
    private(set) var sleepDisabled = true
    private var executed: [(String, [String])] = []

    init(probe: PmsetProbeFailure) {
        self.probe = probe
    }

    var sudoCommands: [(String, [String])] {
        lock.lock()
        defer { lock.unlock() }
        return executed.filter { $0.0 == ClamshellManager.sudoPath }
    }

    var sudoersFilePath: String { "/private/tmp/prockeep-reset-unreadable-test-sudoers" }

    private final class Token: ClamshellObserverToken, @unchecked Sendable {
        func invalidate() {}
    }

    func currentUsername() -> String { "resetter" }
    func isSudoersAuthorized() -> Bool { true }
    func currentPowerInfo() -> ClamshellPowerInfo { ClamshellPowerInfo(source: .ac, batteryPercent: 100) }
    func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)? {
        Token()
    }

    func runCommand(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String]
    ) -> ClamshellCommandResult {
        lock.lock()
        executed.append((executable, arguments))
        let mode = probe
        lock.unlock()
        guard executable == ClamshellManager.pmsetPath && arguments == ["-g"] else {
            return ClamshellCommandResult(exitStatus: 0)
        }
        switch mode {
        case .unreadable:
            return ClamshellCommandResult(exitStatus: 1, output: "pmset: must be run as root")
        case .missingLine:
            return ClamshellCommandResult(exitStatus: 0, output: "System-wide power settings:\n Currently in use:\n standby 1\n")
        }
    }

    func runPrivilegedOperation(
        _ operation: ClamshellPrivilegedOperation,
        prompt: String
    ) -> ClamshellCommandResult {
        ClamshellCommandResult(exitStatus: 0)
    }
}

final class ResetFakeWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    var activePID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return running ? 4242 : nil
    }

    func start() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        running = true
        return 4242
    }

    private(set) var stopCount = 0

    func stop() {
        lock.lock()
        running = false
        stopCount += 1
        lock.unlock()
    }
}
