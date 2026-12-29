import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

final class MockClamshellSystem: ClamshellSystemProviding, @unchecked Sendable {
    private let lock = NSLock()
    var username: String = "tester"
    var authorized: Bool = false
    var powerInfo: ClamshellPowerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 80)
    var sleepDisabled: Bool = false
    var visudoExitCode: Int32 = 0
    var privilegedExitCode: Int32 = 0
    var pmsetSetExitCode: Int32 = 0
    var pmsetReadExitCode: Int32 = 0
    /// When false, a successful restore command leaves `sleepDisabled` unchanged so tests
    /// can model a command that exits 0 without actually restoring the system state.
    var pmsetRestoreApplies = true
    /// Overrides the read-only `pmset -g` output, e.g. to model an unparseable probe.
    var pmsetReadOutput: String?
    var powerObserverAvailable = true
    var onDisableSleep: (@Sendable () -> Void)?
    var onPrivilegedOperationHook: (@Sendable () -> Void)?

    private(set) var executedCommands: [(String, [String])] = []
    private(set) var privilegedOperations: [ClamshellPrivilegedOperation] = []
    private var powerHandler: (@Sendable (ClamshellPowerInfo) -> Void)?

    final class MockToken: ClamshellObserverToken, @unchecked Sendable {
        func invalidate() {}
    }

    var sudoersFilePath: String {
        DefaultClamshellSystem.sudoersPath(forUsername: currentUsername())
    }

    func currentUsername() -> String {
        lock.lock()
        defer { lock.unlock() }
        return username
    }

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
        lock.lock()
        defer { lock.unlock() }
        guard powerObserverAvailable else { return nil }
        powerHandler = handler
        return MockToken()
    }

    func emitPowerChange(_ next: ClamshellPowerInfo) {
        lock.lock()
        powerInfo = next
        let handler = powerHandler
        lock.unlock()
        handler?(next)
    }

    func runCommand(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String]
    ) -> ClamshellCommandResult {
        lock.lock()
        executedCommands.append((executable, arguments))
        let currentSleepDisabled = sleepDisabled
        let visudoCode = visudoExitCode
        let pmsetCode = pmsetSetExitCode
        let pmsetReadCode = pmsetReadExitCode
        let restoreApplies = pmsetRestoreApplies
        let readOutputOverride = pmsetReadOutput
        let disableHook = onDisableSleep
        lock.unlock()

        if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
            let val = currentSleepDisabled ? 1 : 0
            return ClamshellCommandResult(
                exitStatus: pmsetReadCode,
                output: readOutputOverride
                    ?? "System-wide power settings:\n SleepDisabled\t\t\(val)\nCurrently in use:\n standby              1\n"
            )
        }

        if executable == ClamshellManager.sudoPath,
           arguments == ["-n", ClamshellManager.pmsetPath, "-a", "disablesleep", "1"] {
            disableHook?()
            if pmsetCode == 0 {
                lock.lock()
                sleepDisabled = true
                lock.unlock()
            }
            return ClamshellCommandResult(exitStatus: pmsetCode, output: pmsetCode == 0 ? "" : "sudo error")
        }

        if executable == ClamshellManager.sudoPath,
           arguments == ["-n", ClamshellManager.pmsetPath, "-a", "disablesleep", "0"] {
            if pmsetCode == 0 && restoreApplies {
                lock.lock()
                sleepDisabled = false
                lock.unlock()
            }
            return ClamshellCommandResult(exitStatus: pmsetCode, output: pmsetCode == 0 ? "" : "sudo error")
        }

        if executable == ClamshellManager.visudoPath {
            return ClamshellCommandResult(exitStatus: visudoCode, output: visudoCode == 0 ? "parsed OK" : "syntax error")
        }

        return ClamshellCommandResult(exitStatus: 0)
    }

    func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult {
        lock.lock()
        privilegedOperations.append(operation)
        let code = privilegedExitCode
        let hook = onPrivilegedOperationHook
        lock.unlock()

        hook?()

        if code == 0 {
            lock.lock()
            switch operation {
            case .installSudoers:
                authorized = true
            case .removeSudoers:
                authorized = false
                sleepDisabled = false
            }
            lock.unlock()
        }
        return ClamshellCommandResult(exitStatus: code, output: code == 0 ? "" : "denied")
    }
}

final class MockWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var canStart = true
    private var running = false

    var activePID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return running ? 99999 : nil
    }

    func start() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        startCount += 1
        guard canStart else { return nil }
        running = true
        return 99999
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopCount += 1
        running = false
    }
}

@Suite("ClamshellManagerTests")
struct ClamshellManagerTests {
    @Test(arguments: [true, false])
    func enableRequiresBothPowerObserverAndWatchdog(observerAvailable: Bool) {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerObserverAvailable = observerAvailable
        let watchdog = MockWatchdog()
        watchdog.canStart = !observerAvailable
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(true, ledger: &ledger)
        }
        #expect(!manager.isDesiredEnabled)
        #expect(!system.sleepDisabled)
        #expect(!ledger.systemMutations.clamshellDisabledByTool)
        #expect(watchdog.activePID == nil)
        #expect(!system.executedCommands.contains { $0.0 == ClamshellManager.sudoPath && $0.1.last == "1" })
    }

    @Test func watchdogIsAlreadyArmedWhenSleepIsDisabled() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        let watchdog = MockWatchdog()
        system.onDisableSleep = { #expect(watchdog.activePID != nil) }
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        let status = try manager.setEnabled(true, ledger: &ledger)
        #expect(status.sleepDisabled)
        #expect(status.watchdogPID != nil)
    }

    @Test func resumingOnACDoesNotDisableSleepWhenWatchdogCannotStart() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        watchdog.canStart = false
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()
        let status = try manager.setEnabled(true, ledger: &ledger)
        #expect(status.state == .pausedOnBattery)

        manager.handlePowerInfoChange(ClamshellPowerInfo(source: .ac), ledger: &ledger)

        #expect(manager.isDesiredEnabled)
        #expect(manager.currentStatus(ledger: ledger).state == .recoveryPending)
        #expect(!system.sleepDisabled)
        #expect(!ledger.systemMutations.clamshellDisabledByTool)
        #expect(!system.executedCommands.contains { $0.0 == ClamshellManager.sudoPath && $0.1.last == "1" })
    }

    @Test func parsesSleepDisabledFromPmsetOutput() {
        let disabledSample = """
        System-wide power settings:
         SleepDisabled\t\t1
        Currently in use:
         standby              1
        """
        let enabledSample = """
        System-wide power settings:
         SleepDisabled\t\t0
        """
        let colonSample = "  sleepdisabled: 1\n"
        let missingSample = "Currently in use:\n standby 1\n"

        #expect(ClamshellManager.parseSleepDisabled(from: disabledSample) == true)
        #expect(ClamshellManager.parseSleepDisabled(from: enabledSample) == false)
        #expect(ClamshellManager.parseSleepDisabled(from: colonSample) == true)
        #expect(ClamshellManager.parseSleepDisabled(from: missingSample) == nil)
    }

    @Test func isolatesSudoersPathPerUserAndValidatesWithVisudo() throws {
        #expect(ClamshellManager.isValidPOSIXUsername("admin") == true)
        #expect(ClamshellManager.isValidPOSIXUsername("john.doe_1-2") == true)
        #expect(ClamshellManager.isValidPOSIXUsername("bad user") == false)
        #expect(ClamshellManager.isValidPOSIXUsername("admin\nALL=(ALL)") == false)
        #expect(ClamshellManager.isValidPOSIXUsername("") == false)

        #expect(DefaultClamshellSystem.sudoersPath(forUsername: "alice") == "/private/etc/sudoers.d/prockeep-clamshell-alice")
        #expect(DefaultClamshellSystem.sudoersPath(forUsername: "bob") == "/private/etc/sudoers.d/prockeep-clamshell-bob")
        let dottedPath = DefaultClamshellSystem.sudoersPath(forUsername: "john.doe")
        #expect(dottedPath == "/private/etc/sudoers.d/prockeep-clamshell-john_dot_doe")
        #expect(!URL(fileURLWithPath: dottedPath).lastPathComponent.contains("."))

        let content = try ClamshellManager.sudoersRuleContent(username: "alice")
        let expectedLine = "alice ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        #expect(content.contains(expectedLine))

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-sudoers-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        try Data(content.utf8).write(to: tmpURL)

        let visudoRes = ProcessTable.runSync(
            executable: "/usr/sbin/visudo",
            arguments: ["-cf", tmpURL.path],
            captureOutput: true,
            mergeStderr: true
        )
        #expect(visudoRes.exitStatus == 0)
    }

    @Test func privilegedOperationsRejectInjectedUsernamesAndUseFixedCommands() throws {
        let injection = "tester; /bin/rm -rf /"
        #expect(throws: ClamshellError.invalidUsername(injection)) {
            _ = try DefaultClamshellSystem.installSudoersCommands(username: injection)
        }
        #expect(throws: ClamshellError.invalidUsername(injection)) {
            _ = try DefaultClamshellSystem.removeSudoersCommands(username: injection)
        }

        let installScript = try DefaultClamshellSystem.installSudoersCommands(username: "tester")
            .joined(separator: " && ")
        let expectedRule = try ClamshellManager.sudoersRuleContent(username: "tester")
        #expect(installScript.contains("'/private/etc/sudoers.d/prockeep-clamshell-tester'"))
        #expect(installScript.contains("tester ALL=(root) NOPASSWD:"))
        #expect(installScript.contains("printf '%s'"))
        #expect(installScript.contains(expectedRule)) // rule content is inlined, not staged under /tmp
        #expect(!installScript.contains("prockeep-clamshell-priv-"))
        #expect(!installScript.contains(FileManager.default.temporaryDirectory.path))
        #expect(!installScript.contains("osascript"))
        #expect(!installScript.contains(injection))

        let removeScript = try DefaultClamshellSystem.removeSudoersCommands(username: "tester")
            .joined(separator: " && ")
        #expect(removeScript.contains("/usr/bin/pmset -a disablesleep 0"))
        #expect(removeScript.contains("'/private/etc/sudoers.d/prockeep-clamshell-tester'"))
        #expect(!removeScript.contains(injection))

        let system = MockClamshellSystem()
        system.username = injection
        let manager = ClamshellManager(system: system, watchdog: MockWatchdog())
        #expect(throws: ClamshellError.invalidUsername(injection)) {
            try manager.setupAuthorization()
        }
        #expect(system.privilegedOperations.isEmpty)
    }

    @Test func clamshellAutoOffTimerDisablesSleepAndCanBeCancelled() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-autooff-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 100)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(
            system: system,
            watchdog: watchdog,
            retryScheduler: DispatchClamshellRetryScheduler(),
            autoOffScheduler: DispatchClamshellRetryScheduler(label: "test.autooff"),
            autoOffMinuteSeconds: 0.05
        )
        manager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)

        var ledger = StateLedger()
        let armed = try manager.setEnabled(true, autoOffMinutes: 2, ledger: &ledger)
        #expect(armed.state == .activeOnAC)
        #expect(armed.autoOffMinutes == 2)
        #expect(armed.autoOffAt != nil)
        #expect(system.sleepDisabled == true)

        // Setting autoOffMinutes to 0 cancels the timer without turning Clamshell off.
        let cleared = manager.setAutoOffMinutes(0, ledger: ledger)
        #expect(cleared.autoOffMinutes == 0)
        #expect(cleared.autoOffAt == nil)
        try await Task.sleep(for: .milliseconds(160))
        #expect(manager.isDesiredEnabled == true)
        #expect(system.sleepDisabled == true)

        // Arming a 1-unit timer (50ms) automatically turns Clamshell off and restores sleep.
        let rescheduled = manager.setAutoOffMinutes(1, ledger: ledger)
        #expect(rescheduled.autoOffAt != nil)
        for _ in 0..<150 {
            if !manager.isDesiredEnabled
                && !system.sleepDisabled
                && watchdog.activePID == nil
                && !StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.isDesiredEnabled == false)
        #expect(system.sleepDisabled == false)
        #expect(watchdog.activePID == nil)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
    }

    @Test func stateMachineCoversPauseOnBatteryAndLowBatteryGuardAndNonBlockingRemoval() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-sm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let stateURL = base.appendingPathComponent("state.json")

        let system = MockClamshellSystem()
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        // 1. Not authorized blocks activation.
        #expect(manager.currentStatus(ledger: ledger).state == .notAuthorized)
        #expect(throws: ClamshellError.notAuthorized) {
            try manager.setEnabled(true, ledger: &ledger)
        }
        #expect(system.sleepDisabled == false)

        // 2. Setup installs user-scoped sudoers rule and cleans legacy rule.
        try manager.setupAuthorization()
        #expect(system.authorized == true)
        #expect(system.privilegedOperations.last == .installSudoers(username: "tester"))
        #expect(manager.currentStatus(ledger: ledger).state == .off)

        // 3. Default pauseOnBattery == true: AC activates, battery pauses.
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 85)
        let acSnap = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        #expect(acSnap.state == .activeOnAC)
        #expect(system.sleepDisabled == true)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.startCount == 1)

        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 85)
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: true, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger, pauseOnBattery: true).state == .pausedOnBattery)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)

        // 4. Switching pauseOnBattery -> false while on 85% battery immediately activates activeOnBattery.
        let allowBattSnap = try manager.setPauseOnBattery(false, ledger: &ledger)
        #expect(allowBattSnap.state == .activeOnBattery)
        #expect(allowBattSnap.batteryPercent == 85)
        #expect(allowBattSnap.pauseOnBattery == false)
        #expect(system.sleepDisabled == true)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.startCount == 2)

        // 5. Battery drops to <= 20% -> forces SleepDisabled = 0 and enters pausedLowBattery.
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 20)
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: false, ledger: &ledger)
        let lowSnap = manager.currentStatus(ledger: ledger, pauseOnBattery: false)
        #expect(lowSnap.state == .pausedLowBattery)
        #expect(lowSnap.batteryPercent == 20)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)

        // 6. Battery charges back > 20% -> automatically restores activeOnBattery.
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 21)
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: false, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger, pauseOnBattery: false).state == .activeOnBattery)
        #expect(system.sleepDisabled == true)

        // 7. Switching pauseOnBattery back to true while on battery immediately pauses and resets SleepDisabled = 0.
        let repauseSnap = try manager.setPauseOnBattery(true, ledger: &ledger)
        #expect(repauseSnap.state == .pausedOnBattery)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)

        // 8. Reconnecting AC at 15% battery still activates activeOnAC.
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 15)
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: false, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger, pauseOnBattery: false).state == .activeOnAC)
        #expect(system.sleepDisabled == true)

        // 9. Remove authorization must NOT hold PersistenceStore lock during privileged prompt,
        //    must clean both user-scoped rule and legacy path, and must clear StateLedger.
        try ledger.save(to: stateURL)
        let lockAccessibleDuringPrompt = LockedFlag()
        system.onPrivilegedOperationHook = {
            let sem = DispatchSemaphore(value: 0)
            let probeThread = Thread {
                PersistenceStore.withLock {
                    lockAccessibleDuringPrompt.set(true)
                }
                sem.signal()
            }
            probeThread.start()
            _ = sem.wait(timeout: .now() + 5.0)
        }

        let removedSnap = try manager.removeAuthorization(stateFileURL: stateURL)
        #expect(lockAccessibleDuringPrompt.value == true)
        #expect(removedSnap.state == .notAuthorized)
        #expect(system.authorized == false)
        #expect(system.sleepDisabled == false)
        #expect(StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool == false)
        #expect(system.privilegedOperations.last == .removeSudoers(username: "tester"))
    }

    @Test func cancelledRemoveAuthorizationClearsLedgerFlagAndNotifiesStateChange() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let stateURL = base.appendingPathComponent("state.json")

        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)

        var ledger = StateLedger()
        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        try ledger.save(to: stateURL)
        #expect(system.sleepDisabled == true)
        #expect(StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool == true)

        let recordedStates = LockedList<ClamshellState>()
        manager.onStateChange { snapshot in
            recordedStates.append(snapshot.state)
        }

        // Simulate user cancelling the administrator removal prompt.
        system.privilegedExitCode = 1
        #expect(throws: ClamshellError.self) {
            try manager.removeAuthorization(stateFileURL: stateURL)
        }

        #expect(system.sleepDisabled == false)
        #expect(manager.isDesiredEnabled == false)
        #expect(StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool == false)
        #expect(recordedStates.values.last == .off)
    }

    @Test func sleepRestoreFailuresRetainLedgerAndWatchdogUntilRetrySucceeds() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        _ = try manager.setEnabled(true, ledger: &ledger)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)

        system.pmsetSetExitCode = 1
        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(false, ledger: &ledger)
        }
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)

        let failedRecovery = manager.restoreIfModifiedByTool(ledger: &ledger)
        #expect(failedRecovery.status == .failed)
        #expect(failedRecovery.failureReason?.isEmpty == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)

        manager.shutdown(ledger: &ledger)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)

        #expect(manager.cleanupStaleStateOnLaunch(ledger: &ledger) == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)

        system.pmsetSetExitCode = 0
        #expect(manager.cleanupStaleStateOnLaunch(ledger: &ledger) == true)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(system.sleepDisabled == false)
        #expect(watchdog.stopCount == 1)
    }

    private func makeActiveManager() throws -> (MockClamshellSystem, MockWatchdog, ClamshellManager, StateLedger) {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()
        _ = try manager.setEnabled(true, ledger: &ledger)
        return (system, watchdog, manager, ledger)
    }

    private func temporaryStateFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-state-\(UUID().uuidString).json")
    }

    @Test func restoreCommandFailureReportsFailedAndKeepsPersistedRecordAndWatchdog() throws {
        let active = try makeActiveManager()
        let system = active.0
        let watchdog = active.1
        let manager = active.2
        var ledger = active.3
        let stateURL = temporaryStateFileURL()
        defer { try? FileManager.default.removeItem(at: stateURL) }
        try ledger.save(to: stateURL)
        system.pmsetSetExitCode = 1

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .failed)
        #expect(recovery.failureReason?.isEmpty == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func restoreCommandSucceedingWithoutChangingSleepStateIsFailure() throws {
        let active = try makeActiveManager()
        let system = active.0
        let watchdog = active.1
        let manager = active.2
        var ledger = active.3
        system.pmsetRestoreApplies = false

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .failed)
        #expect(recovery.failureReason?.contains("still enabled") == true)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func restoreWithUnreadableOrUnparseableProbeIsFailure() throws {
        let active = try makeActiveManager()
        let system = active.0
        let watchdog = active.1
        let manager = active.2
        var ledger = active.3
        system.pmsetReadExitCode = 1

        let unreadable = manager.restoreIfModifiedByTool(ledger: &ledger)
        #expect(unreadable.status == .failed)
        #expect(unreadable.failureReason?.isEmpty == false)
        #expect(manager.currentStatus(ledger: ledger).sleepProbe == .unknown)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.activePID != nil)

        let unparseableActive = try makeActiveManager()
        let unparseableSystem = unparseableActive.0
        let unparseableWatchdog = unparseableActive.1
        let unparseableManager = unparseableActive.2
        var unparseableLedger = unparseableActive.3
        unparseableSystem.pmsetReadOutput = "System-wide power settings:\n Currently in use:\n standby              1\n"

        let unparseable = unparseableManager.restoreIfModifiedByTool(ledger: &unparseableLedger)
        #expect(unparseable.status == .failed)
        #expect(unparseable.failureReason?.isEmpty == false)
        #expect(unparseableLedger.systemMutations.clamshellDisabledByTool == true)
        #expect(unparseableWatchdog.stopCount == 0)
        #expect(unparseableWatchdog.activePID != nil)
    }

    @Test func restoreWithoutAuthorizationFailsAndRetainsRecordAndWatchdog() throws {
        let active = try makeActiveManager()
        let system = active.0
        let watchdog = active.1
        let manager = active.2
        var ledger = active.3
        system.authorized = false

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .failed)
        #expect(recovery.failureReason?.isEmpty == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func restoreWithoutToolStateAndSleepDisabledOffIsNotNeeded() {
        let system = MockClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        let recovery = manager.restoreIfModifiedByTool(ledger: &ledger)

        #expect(recovery.status == .notNeeded)
        #expect(recovery.failureReason == nil)
        #expect(recovery.isRestored == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
    }

    @Test func disablingWithUnconfirmedReadbackKeepsLedgerAndWatchdog() throws {
        let active = try makeActiveManager()
        let system = active.0
        let watchdog = active.1
        let manager = active.2
        var ledger = active.3
        system.pmsetRestoreApplies = false

        #expect(throws: ClamshellError.self) {
            try manager.setEnabled(false, ledger: &ledger)
        }

        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func cancelledRemoveAuthorizationKeepsLedgerAndWatchdogWhenSleepRestoreFailed() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-remove-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let stateURL = base.appendingPathComponent("state.json")

        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)

        var ledger = StateLedger()
        _ = try manager.setEnabled(true, ledger: &ledger)
        try ledger.save(to: stateURL)
        #expect(system.sleepDisabled == true)

        system.pmsetSetExitCode = 1
        system.privilegedExitCode = 1
        #expect(throws: ClamshellError.self) {
            try manager.removeAuthorization(stateFileURL: stateURL)
        }

        #expect(StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(manager.isDesiredEnabled == false)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func removeAuthorizationKeepsLedgerWhenCommandSucceedsButReadbackStillDisabled() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-remove-readback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let stateURL = base.appendingPathComponent("state.json")

        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)

        var ledger = StateLedger()
        _ = try manager.setEnabled(true, ledger: &ledger)
        try ledger.save(to: stateURL)

        // The restore command exits 0 but the probe still reports SleepDisabled=1.
        system.pmsetRestoreApplies = false
        system.privilegedExitCode = 1
        #expect(throws: ClamshellError.self) {
            try manager.removeAuthorization(stateFileURL: stateURL)
        }

        #expect(StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool == true)
        #expect(system.sleepDisabled == true)
        #expect(manager.isDesiredEnabled == false)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func setPauseOnBatteryFailureRollsBackCachedPolicy() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        #expect(manager.currentStatus(ledger: ledger).state == .pausedOnBattery)

        system.pmsetSetExitCode = 1
        #expect(throws: ClamshellError.self) {
            try manager.setPauseOnBattery(false, ledger: &ledger)
        }

        let snap = manager.currentStatus(ledger: ledger)
        #expect(snap.pauseOnBattery == true)
        #expect(snap.state == .recoveryPending)
    }

    @Test func unauthorizedPauseKeepsLedgerAndWatchdogWhenSleepMayRemainDisabled() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        _ = try manager.setEnabled(true, ledger: &ledger)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.activePID != nil)

        system.authorized = false
        _ = try manager.setPauseOnBattery(true, ledger: &ledger)

        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
        #expect(manager.isDesiredEnabled == false)
    }

    @Test func powerChangeKeepsLedgerAndWatchdogWhenRestoreUnconfirmed() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)
        var ledger = StateLedger()

        _ = try manager.setEnabled(true, pauseOnBattery: false, ledger: &ledger)
        #expect(system.sleepDisabled == true)
        #expect(watchdog.activePID != nil)

        system.pmsetSetExitCode = 1
        system.pmsetReadExitCode = 1
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 80)
        manager.handlePowerInfoChange(system.powerInfo, pauseOnBattery: true, ledger: &ledger)

        #expect(ledger.systemMutations.clamshellDisabledByTool == true)
        #expect(watchdog.stopCount == 0)
        #expect(watchdog.activePID != nil)
    }

    @Test func launchCleanupAndShutdownAndSystemResetterRestoreSleepDisabled() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-reset-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(system: system, watchdog: watchdog)

        system.sleepDisabled = true
        var ledger = StateLedger()
        ledger.systemMutations.clamshellDisabledByTool = true
        let cleaned = manager.cleanupStaleStateOnLaunch(ledger: &ledger)
        #expect(cleaned == true)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(manager.isDesiredEnabled == false)

        _ = try manager.setEnabled(true, ledger: &ledger)
        #expect(system.sleepDisabled == true)
        manager.shutdown(ledger: &ledger)
        #expect(system.sleepDisabled == false)
        #expect(ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(manager.isDesiredEnabled == false)

        try AppConfig.mutate(at: paths.configFile) { $0.clamshell.pauseOnBattery = false }
        _ = try manager.setEnabled(true, pauseOnBattery: false, ledger: &ledger)
        try ledger.save(to: paths.stateFile)
        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: manager
        )
        #expect(summary.clamshellSleepRecovery.status == .restored)
        #expect(system.sleepDisabled == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
        #expect(AppConfig.load(from: paths.configFile).clamshell.pauseOnBattery == true)

        let secondSummary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: manager
        )
        #expect(secondSummary.clamshellSleepRecovery.status == .notNeeded)
    }


    @Test func pipeWatchdogCancelsCleanlyOnStopAndFiresCommandOnPipeEOF() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-watchdog-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let cleanMarker = base.appendingPathComponent("clean.marker")
        let cleanWatchdog = PipeClamshellWatchdog(onEOFCommand: "/usr/bin/touch '\(cleanMarker.path)'")
        let pid1 = cleanWatchdog.start()
        #expect(pid1 != nil)
        #expect(cleanWatchdog.activePID == pid1)
        cleanWatchdog.stop()
        #expect(cleanWatchdog.activePID == nil)
        usleep(100_000)
        #expect(!FileManager.default.fileExists(atPath: cleanMarker.path))

        let crashMarker = base.appendingPathComponent("crash.marker")
        let childScript = """
        r_w=$(/usr/bin/python3 -c '
        import os, subprocess, signal, time
        r, w = os.pipe()
        p = subprocess.Popen(
            ["/bin/sh", "-c", "IFS= read -r cmd; if [ \\"$cmd\\" = \\"cancel\\" ]; then exit 0; fi; exec /usr/bin/touch \(crashMarker.path)"],
            stdin=r, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True
        )
        os.close(r)
        time.sleep(0.05)
        os.kill(os.getpid(), signal.SIGKILL)
        ')
        """
        _ = ProcessTable.runSync(executable: "/bin/sh", arguments: ["-c", childScript])
        for _ in 0..<30 {
            if FileManager.default.fileExists(atPath: crashMarker.path) {
                break
            }
            usleep(50_000)
        }
        #expect(FileManager.default.fileExists(atPath: crashMarker.path))
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        _value = newValue
        lock.unlock()
    }
}

final class LockedList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    var values: [Element] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func append(_ item: Element) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
}
