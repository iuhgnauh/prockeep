import Darwin
import Foundation
import Testing
@testable import ProcKeepCore

@Suite("ClamshellRecoveryTests")
struct ClamshellRecoveryTests {
    @Test(arguments: [false, true])
    func failedPowerTransitionReturnsErrorWithoutPublishingExpectedState(ledgerFailure: Bool) throws {
        guard !ledgerFailure || geteuid() != 0 else { return }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let active = try makeActiveManager()
        let (system, watchdog, manager) = (active.0, active.1, active.2)
        var ledger = active.3
        let states = LockedList<ClamshellState>()
        manager.onStateChange { states.append($0.state) }
        if ledgerFailure {
            let stateURL = base.appendingPathComponent("state.json")
            manager.configurePaths(configFileURL: base.appendingPathComponent("config.json"), stateFileURL: stateURL)
            try ledger.save(to: stateURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: base.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path) }
            system.emitPowerChange(ClamshellPowerInfo(source: .battery, batteryPercent: 90))
            #expect(states.values == [.recoveryPending])
        } else {
            system.pmsetSetExitCode = 1
            let result = manager.handlePowerInfoChange(
                ClamshellPowerInfo(source: .battery, batteryPercent: 90),
                pauseOnBattery: true,
                ledger: &ledger
            )
            guard case .failure = result else { Issue.record("Expected a visible transition failure"); return }
            #expect(states.values.isEmpty)
            #expect(ledger.systemMutations.clamshellDisabledByTool)
            #expect(watchdog.activePID != nil)
        }
        #expect(manager.currentStatus(ledger: ledger).state == .recoveryPending)
    }

    @Test func confirmationRetriesDeduplicateBackOffAndRestore() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let scheduler = ManualClamshellRetryScheduler()
        let active = try makeActiveManager(retryScheduler: scheduler)
        let (system, watchdog, manager) = (active.0, active.1, active.2)
        var ledger = active.3
        let stateURL = base.appendingPathComponent("state.json")
        manager.configurePaths(configFileURL: base.appendingPathComponent("config.json"), stateFileURL: stateURL)
        try ledger.save(to: stateURL)
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 90)
        system.pmsetSetExitCode = 1
        for _ in 0..<2 {
            _ = manager.handlePowerInfoChange(ClamshellPowerInfo(source: .battery), pauseOnBattery: true, ledger: &ledger)
        }
        #expect(scheduler.delays == [1])
        scheduler.runNext()
        #expect(scheduler.delays == [1, 2])
        system.pmsetSetExitCode = 0
        scheduler.runNext()
        #expect(!system.sleepDisabled)
        #expect(!StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool)
        #expect(watchdog.activePID == nil)
    }

    @Test func pausedEnableRejectsUnknownProbeInsteadOfReturningHealthyState() throws {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 90)
        system.pmsetReadExitCode = 1
        let manager = ClamshellManager(system: system, watchdog: MockWatchdog())
        var ledger = StateLedger()
        #expect(throws: ClamshellError.sleepProbeUnavailable) {
            _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        }
        #expect(!manager.isDesiredEnabled)
    }

    @Test func scheduledRetryReadsLatestPowerConfigAndLedger() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let configURL = base.appendingPathComponent("config.json")
        let stateURL = base.appendingPathComponent("state.json")
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 90)
        let watchdog = MockWatchdog()
        watchdog.canStart = false
        let scheduler = ManualClamshellRetryScheduler()
        let manager = ClamshellManager(system: system, watchdog: watchdog, retryScheduler: scheduler)
        manager.configurePaths(configFileURL: configURL, stateFileURL: stateURL)
        var ledger = StateLedger()
        _ = try manager.setEnabled(true, pauseOnBattery: true, ledger: &ledger)
        _ = manager.handlePowerInfoChange(ClamshellPowerInfo(source: .ac), ledger: &ledger)
        #expect(scheduler.delays.count == 1)
        try AppConfig.mutate(at: configURL) { $0.clamshell.pauseOnBattery = false }
        try StateLedger.mutate(at: stateURL) { $0.desiredRunningServices = ["latest"] }
        system.powerInfo = ClamshellPowerInfo(source: .battery, batteryPercent: 90)
        watchdog.canStart = true
        scheduler.runNext()
        let persisted = StateLedger.load(from: stateURL)
        #expect(system.sleepDisabled)
        #expect(manager.currentStatus(ledger: persisted).state == .activeOnBattery)
        #expect(persisted.desiredRunningServices == ["latest"])
        #expect(persisted.systemMutations.clamshellDisabledByTool)
    }

    @Test func staleRetryCannotReenablePolicyAfterExplicitDisable() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let scheduler = ManualClamshellRetryScheduler()
        let active = try makeActiveManager(retryScheduler: scheduler)
        let system = active.0
        var ledger = active.3
        let manager = active.2
        manager.configurePaths(configFileURL: base.appendingPathComponent("config.json"), stateFileURL: base.appendingPathComponent("state.json"))
        system.pmsetSetExitCode = 1
        _ = manager.handlePowerInfoChange(ClamshellPowerInfo(source: .battery), pauseOnBattery: true, ledger: &ledger)
        #expect(scheduler.delays.count == 1)
        system.pmsetSetExitCode = 0
        _ = try manager.setEnabled(false, ledger: &ledger)
        let commandCount = system.executedCommands.count
        scheduler.runNext()
        #expect(system.executedCommands.count == commandCount)
        #expect(!manager.isDesiredEnabled)
        #expect(!system.sleepDisabled)
    }

    private func makeActiveManager(retryScheduler: (any ClamshellRetryScheduling)? = nil) throws -> (MockClamshellSystem, MockWatchdog, ClamshellManager, StateLedger) {
        let system = MockClamshellSystem()
        system.authorized = true
        system.powerInfo = ClamshellPowerInfo(source: .ac, batteryPercent: 90)
        let watchdog = MockWatchdog()
        let manager = ClamshellManager(
            system: system,
            watchdog: watchdog,
            retryScheduler: retryScheduler ?? DispatchClamshellRetryScheduler()
        )
        var ledger = StateLedger()
        _ = try manager.setEnabled(true, ledger: &ledger)
        return (system, watchdog, manager, ledger)
    }
}

private final class ManualClamshellRetryScheduler: ClamshellRetryScheduling {
    private(set) var delays: [TimeInterval] = []
    private var actions: [@Sendable () -> Void] = []

    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) {
        delays.append(delay)
        actions.append(action)
    }

    func cancel() {}

    func runNext() {
        guard !actions.isEmpty else { return }
        actions.removeFirst()()
    }
}
