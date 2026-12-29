import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

@Suite("ClamshellResetIsolationTests")
struct ClamshellResetIsolationTests {
    private func sudoCommands(_ system: MockClamshellSystem) -> [(String, [String])] {
        system.executedCommands.filter { $0.0 == ClamshellManager.sudoPath }
    }

    @Test func resetWithoutToolRecordNeverRestoresExternalSleepDisabled() {
        for authorized in [true, false] {
            let system = MockClamshellSystem()
            system.authorized = authorized
            system.sleepDisabled = true
            let watchdog = MockWatchdog()
            let manager = ClamshellManager(system: system, watchdog: watchdog)
            var ledger = StateLedger()

            let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

            #expect(recovery.status == .notNeeded)
            #expect(recovery.failureReason == nil)
            #expect(sudoCommands(system).isEmpty)
            #expect(system.sleepDisabled == true)
            #expect(ledger.systemMutations.clamshellDisabledByTool == false)
            #expect(manager.isDesiredEnabled == false)
            let snapshot = manager.currentStatus(ledger: ledger)
            #expect(snapshot.desiredEnabled == false)
            #expect(snapshot.managedByTool == false)
            #expect(snapshot.state == (authorized ? .off : .notAuthorized))
        }
    }

    @Test func resetWithoutToolRecordTreatsUnreadableProbeAsNotNeeded() {
        let unreadable = MockClamshellSystem()
        unreadable.authorized = true
        unreadable.sleepDisabled = true
        unreadable.pmsetReadExitCode = 1
        let unreadableManager = ClamshellManager(system: unreadable, watchdog: MockWatchdog())
        var unreadableLedger = StateLedger()

        let unreadableRecovery = unreadableManager.restoreIfModifiedByTool(ledger: &unreadableLedger)
        #expect(unreadableRecovery.status == .notNeeded)
        #expect(sudoCommands(unreadable).isEmpty)
        #expect(unreadableLedger.systemMutations.clamshellDisabledByTool == false)

        let missing = MockClamshellSystem()
        missing.authorized = true
        missing.sleepDisabled = true
        missing.pmsetReadOutput = "System-wide power settings:\n Currently in use:\n standby              1\n"
        let missingManager = ClamshellManager(system: missing, watchdog: MockWatchdog())
        var missingLedger = StateLedger()

        let missingRecovery = missingManager.restoreIfModifiedByTool(ledger: &missingLedger)
        #expect(missingRecovery.status == .notNeeded)
        #expect(sudoCommands(missing).isEmpty)
        #expect(missingLedger.systemMutations.clamshellDisabledByTool == false)
    }

    @Test func resetWhilePausedOnBatteryLeavesExternalSleepDisabledUntouched() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger).state == .pausedOnBattery)
        #expect(system.sleepDisabled == false)
        let sudoBeforeExternalChange = sudoCommands(system).count

        // The user (or another tool) disables sleep outside ProcKeep.
        system.sleepDisabled = true
        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .notNeeded)
        #expect(sudoCommands(system).count == sudoBeforeExternalChange)
        #expect(system.sleepDisabled == true)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(manager.isDesiredEnabled == false)
        #expect(manager.currentStatus(ledger: ledger).state == .off)
    }

    @Test func resetWithLedgerAndSleepAlreadyOffClearsRecordWithoutSudoEvenUnauthorized() {
        let system = MockClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        let watchdog = MockWatchdog()
        _ = watchdog.start()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()
        ledger.systemMutations.clamshellDisabledByTool = true

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .notNeeded)
        #expect(sudoCommands(system).isEmpty)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(watchdog.stopCount == 1)
        #expect(watchdog.activePID == nil)
    }

    @Test func explicitDisableRestoresExternalSleepEvenWithoutToolRecord() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        let snapshot = try manager.setEnabled(false, ledger: &ledger)

        #expect(sudoCommands(system).count == 1)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(snapshot.sleepDisabled == false)
        #expect(snapshot.desiredEnabled == false)
        #expect(snapshot.state == .off)
    }

    @Test func explicitDisableFailureWithoutToolRecordKeepsExternalSleepUntracked() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetSetExitCode = 1
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(false, ledger: &ledger)
        }

        // Explicit off restores an externally-owned SleepDisabled value but must never
        // claim ownership of it in the ledger.
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(manager.isDesiredEnabled == false)
        #expect(manager.currentStatus(ledger: ledger).desiredEnabled == false)
        #expect(manager.currentStatus(ledger: ledger).sleepDisabled == true)
        #expect(system.sleepDisabled == true)
    }

    @Test func explicitDisableWithSleepAlreadyOffNeedsNoAuthorizationOrSudo() throws {
        for ledgerFlag in [true, false] {
            let system = MockClamshellSystem()
            system.authorized = false
            system.sleepDisabled = false
            let watchdog = MockWatchdog()
            _ = watchdog.start()
            let manager = ClamshellManager(system: system, watchdog: watchdog)
            var ledger = StateLedger()
            ledger.systemMutations.clamshellDisabledByTool = ledgerFlag

            let snapshot = try manager.setEnabled(false, ledger: &ledger)

            #expect(sudoCommands(system).isEmpty)
            #expect(ledger.systemMutations.clamshellDisabledByTool == false)
            #expect(watchdog.stopCount == 1)
            #expect(snapshot.desiredEnabled == false)
        }
    }

    @Test func powerPauseLeavesExternalSleepDisabledUntouched() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        _ = try manager.setEnabled(true, pauseOnBattery: false, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger).state == .activeOnBattery)
        _ = try manager.setPauseOnBattery(true, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger).sleepDisabled == false)
        let sudoBeforeExternalChange = sudoCommands(system).count

        system.sleepDisabled = true
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: true, ledger: &ledger)

        #expect(sudoCommands(system).count == sudoBeforeExternalChange)
        #expect(system.sleepDisabled == true)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
    }

    // MARK: - P1-1: explicit off failure must not fabricate ownership

    @Test func explicitDisableFailureWithoutToolRecordDoesNotPersistOwnership() throws {
        let (base, paths) = try makeClamshellResetPaths("p1-1-explicit")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetSetExitCode = 1
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        try ledger.save(to: paths.stateFile)

        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(false, ledger: &ledger)
        }

        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
        #expect(manager.currentStatus(ledger: ledger).desiredEnabled == false)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
    }

    @Test func desktopMacWithoutSleepDisabledLineDoesNotPersistOwnershipAndResetCleansXDG() async throws {
        let (base, paths) = try makeClamshellResetPaths("p1-1-desktop")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetSetExitCode = 1
        system.pmsetReadOutput = "System-wide power settings:\n Currently in use:\n standby              1\n"
        let manager = ClamshellManager(system: system, watchdog: MockWatchdog())
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        try ledger.save(to: paths.stateFile)

        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(false, ledger: &ledger)
        }
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
        let sudoBeforeReset = sudoCommands(system).count

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: manager,
            removeXDG: true,
            unsetEnv: false
        )

        #expect(summary.clamshellSleepRecovery == .notNeeded)
        #expect(summary.hasFailures == false)
        #expect(summary.removedXDGDirs == true)
        #expect(sudoCommands(system).count == sudoBeforeReset)
        for dir in [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir] {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    // MARK: - P1-2: pre-write the ledger before disablesleep 1

    @Test func unwritableStateDirAbortsClamshellOnBeforePmsetAndWatchdog() throws {
        guard geteuid() != 0 else { return }
        let (base, paths) = try makeClamshellResetPaths("p1-2-on")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        let originalPermissions = try FileManager.default.attributesOfItem(atPath: paths.stateDir.path)[.posixPermissions] as? NSNumber
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: paths.stateDir.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: originalPermissions ?? NSNumber(value: 0o700)],
                ofItemAtPath: paths.stateDir.path
            )
        }

        #expect(throws: (any Error).self) {
            try manager.setEnabled(true, pauseOnBattery: false, ledger: &ledger)
        }

        #expect(sudoCommands(system).isEmpty)
        #expect(watchdog.startCount == 0)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
    }

    @Test func unwritableStateDirBlocksAsyncPowerNotificationBeforePmsetAndWatchdog() throws {
        guard geteuid() != 0 else { return }
        let (base, paths) = try makeClamshellResetPaths("p1-2-notification")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        try ledger.save(to: paths.stateFile)
        #expect(manager.currentStatus(ledger: ledger).state == .pausedOnBattery)
        let enabledCommandsBefore = sudoCommands(system).filter { $0.1.last == "1" }.count
        let originalPermissions = try FileManager.default.attributesOfItem(atPath: paths.stateDir.path)[.posixPermissions] as? NSNumber
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: paths.stateDir.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: originalPermissions ?? NSNumber(value: 0o700)],
                ofItemAtPath: paths.stateDir.path
            )
        }

        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 80)
        system.emitPowerChange(system.powerInfo)

        #expect(sudoCommands(system).filter { $0.1.last == "1" }.count == enabledCommandsBefore)
        #expect(watchdog.startCount == 0)
        #expect(system.sleepDisabled == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
    }

    @Test func failedEnableRollsBackPrewrittenOwnership() throws {
        let (base, paths) = try makeClamshellResetPaths("p1-2-rollback")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        system.pmsetSetExitCode = 1
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        try ledger.save(to: paths.stateFile)

        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(true, ledger: &ledger)
        }

        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
        #expect(watchdog.startCount == 1)
        #expect(watchdog.activePID == nil)
        #expect(system.sleepDisabled == false)
    }

    @Test func resetWithActiveWatchdogRestoresSleepConfirmed() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        let watchdog = MockWatchdog()
        _ = watchdog.start()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .restored)
        #expect(system.sleepDisabled == false)
        #expect(watchdog.stopCount == 1)
        #expect(watchdog.activePID == nil)
        #expect(sudoCommands(system).count == 1)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
    }

    @Test func resetWithActiveWatchdogKeepsItWhenRestoreFails() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetSetExitCode = 1
        let watchdog = MockWatchdog()
        _ = watchdog.start()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .failed)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
    }

    // MARK: - P1-3: sudoers revoked while paused must not fabricate ownership

    @Test func unauthorizedPauseOnBatteryPreservesExternalSleepUntracked() async throws {
        let (base, paths) = try makeClamshellResetPaths("p1-3-pause")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        try ledger.save(to: paths.stateFile)
        #expect(manager.currentStatus(ledger: ledger).state == .pausedOnBattery)

        system.sleepDisabled = true
        system.authorized = false
        _ = try manager.setPauseOnBattery(true, ledger: &ledger)

        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(watchdog.activePID == nil)
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: manager,
            removeXDG: true,
            unsetEnv: false
        )
        #expect(summary.clamshellSleepRecovery == .notNeeded)
        #expect(summary.hasFailures == false)
        #expect(summary.removedXDGDirs == true)
        for dir in [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir] {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func unauthorizedPowerChangePreservesExternalSleepUntracked() async throws {
        let (base, paths) = try makeClamshellResetPaths("p1-3-power")
        defer { try? FileManager.default.removeItem(at: base) }
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        var ledger = StateLedger()
        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        try ledger.save(to: paths.stateFile)

        system.sleepDisabled = true
        system.authorized = false
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: true, ledger: &ledger)

        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: manager,
            removeXDG: true,
            unsetEnv: false
        )
        #expect(summary.clamshellSleepRecovery == .notNeeded)
        #expect(summary.hasFailures == false)
        #expect(summary.removedXDGDirs == true)
    }

    private func makeClamshellResetPaths(_ prefix: String) throws -> (base: URL, paths: XDGPaths) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg", isDirectory: true),
            dataDir: base.appendingPathComponent("data", isDirectory: true),
            stateDir: base.appendingPathComponent("state", isDirectory: true),
            cacheDir: base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: base.appendingPathComponent("run", isDirectory: true)
        )
        try paths.ensureDirectoriesExist()
        return (base, paths)
    }
}
