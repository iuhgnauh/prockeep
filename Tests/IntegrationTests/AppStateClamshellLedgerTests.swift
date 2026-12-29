import Foundation
import Testing
@testable import ProcKeepCore
@testable import ProcKeepUI

@MainActor
@Suite("AppStateClamshellLedgerTests")
struct AppStateClamshellLedgerTests {
    @Test func failedExplicitDisableReloadsLedgerFromDisk() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-appstate-clamshell-\(UUID().uuidString)", isDirectory: true)
        let paths = makePaths(base: base)
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        var initialLedger = StateLedger()
        initialLedger.systemMutations.clamshellDisabledByTool = true
        try initialLedger.save(to: paths.stateFile)

        let system = AppStateClamshellSystem()
        system.authorized = false
        system.sleepDisabled = true
        let manager = ClamshellManager(system: system, watchdog: AppStateClamshellWatchdog())
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: manager)
        #expect(state.ledger.systemMutations.clamshellDisabledByTool == true)

        // Another process clears the record; the in-memory snapshot is now stale.
        try StateLedger().save(to: paths.stateFile)

        #expect(state.setClamshellAwake(false) == false)
        #expect(state.ledger.systemMutations.clamshellDisabledByTool == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
    }

    @Test func toggleRetriesOffWhenExternalSleepIsDisabledWithoutRecord() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-appstate-clamshell-\(UUID().uuidString)", isDirectory: true)
        let paths = makePaths(base: base)
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let system = AppStateClamshellSystem()
        system.authorized = true
        system.sleepDisabled = true
        system.pmsetSetExitCode = 1
        let manager = ClamshellManager(system: system, watchdog: AppStateClamshellWatchdog())
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: manager)

        state.toggleClamshellAwake()

        #expect(system.sudoCommands.filter { $0.1.last == "1" }.isEmpty)
        #expect(system.sudoCommands.filter { $0.1.last == "0" }.count == 1)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.clamshellDisabledByTool == false)
    }

    private func makePaths(base: URL) -> XDGPaths {
        XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
    }
}

private final class AppStateClamshellSystem: ClamshellSystemProviding, @unchecked Sendable {
    private let lock = NSLock()
    var authorized = true
    var sleepDisabled = false
    var pmsetSetExitCode: Int32 = 0
    private var executed: [(String, [String])] = []

    var sudoCommands: [(String, [String])] {
        lock.lock()
        defer { lock.unlock() }
        return executed.filter { $0.0 == ClamshellManager.sudoPath }
    }

    var sudoersFilePath: String { "/private/tmp/prockeep-appstate-clamshell-test" }

    private final class Token: ClamshellObserverToken, @unchecked Sendable {
        func invalidate() {}
    }

    func currentUsername() -> String { "tester" }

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
        let sleepValue = sleepDisabled
        let setCode = pmsetSetExitCode
        lock.unlock()
        if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
            return ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t\(sleepValue ? 1 : 0)\n")
        }
        if executable == ClamshellManager.sudoPath,
           arguments.count == 5,
           arguments[3] == "disablesleep" {
            if setCode == 0 {
                lock.lock()
                sleepDisabled = arguments[4] == "1"
                lock.unlock()
            }
            return ClamshellCommandResult(exitStatus: setCode, output: setCode == 0 ? "" : "sudo error")
        }
        return ClamshellCommandResult(exitStatus: 0)
    }

    func runPrivilegedOperation(
        _ operation: ClamshellPrivilegedOperation,
        prompt: String
    ) -> ClamshellCommandResult {
        ClamshellCommandResult(exitStatus: 1, output: "denied")
    }
}

private final class AppStateClamshellWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    var activePID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return running ? 8888 : nil
    }

    func start() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        running = true
        return 8888
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }
}
