import Foundation
import Testing
@testable import ProcKeepCore

private struct LoginItemRemovalProbeError: LocalizedError {
    var errorDescription: String? { "login item service unavailable" }
}

@Suite("SystemResetterReportingTests")
struct SystemResetterReportingTests {
    private func makeIdleClamshell() -> ClamshellManager {
        let system = ResetFakeClamshellSystem()
        system.authorized = false
        system.sleepDisabled = false
        return ClamshellManager(system: system, watchdog: ResetFakeWatchdog())
    }

    // MARK: - Login item removal

    @Test func resetReportsLoginItemRemovalFailureAndKeepsLedgerRecord() async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()
        var ledger = StateLedger()
        ledger.systemMutations.loginItemInstalled = true
        try ledger.save(to: paths.stateFile)

        let loginItem = SpyLoginItemResetter()
        loginItem.failure = LoginItemRemovalProbeError()

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: makeIdleClamshell(),
            loginItem: loginItem,
            unsetEnv: false
        )

        #expect(loginItem.calls == [true])
        #expect(summary.removedLoginItem == false)
        #expect(summary.hasFailures)
        #expect(summary.failures.contains {
            $0.localizedCaseInsensitiveContains("login item")
                || $0.localizedCaseInsensitiveContains("service unavailable")
        })
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled == true)
    }

    @Test func resetCompletesWhenLoginItemNeedsNoRemoval() async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()
        var ledger = StateLedger()
        ledger.systemMutations.loginItemInstalled = false
        try ledger.save(to: paths.stateFile)

        let loginItem = SpyLoginItemResetter()
        loginItem.result = false

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: makeIdleClamshell(),
            loginItem: loginItem,
            unsetEnv: false
        )

        #expect(loginItem.calls == [false])
        #expect(summary.removedLoginItem == false)
        #expect(summary.hasFailures == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled == false)
    }

    // MARK: - CLI binary removal

    @Test func resetWithRemoveCliReportsDeletionFailureAndKeepsInstalledPath() async throws {
        guard geteuid() != 0 else { return }
        let base = try makeIsolatedBase()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: base.appendingPathComponent("locked").path
            )
            try? FileManager.default.removeItem(at: base)
        }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()

        let lockedDir = base.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let cliURL = lockedDir.appendingPathComponent("prockeep")
        try Data("cli".utf8).write(to: cliURL)
        var ledger = StateLedger()
        ledger.systemMutations.installedCliPath = cliURL.path
        try ledger.save(to: paths.stateFile)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: lockedDir.path
        )

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: makeIdleClamshell(),
            removeCli: true,
            unsetEnv: false
        )

        #expect(summary.removedCliBinary == false)
        #expect(summary.hasFailures)
        #expect(summary.failures.contains { $0.localizedCaseInsensitiveContains("cli") })
        #expect(FileManager.default.fileExists(atPath: cliURL.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.installedCliPath == cliURL.path)
    }

    @Test func resetWithRemoveCliDeletesBinaryAndClearsInstalledPath() async throws {
        let base = try makeIsolatedBase()
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = makeResetPaths(base: base)
        try paths.ensureDirectoriesExist()

        let cliURL = base.appendingPathComponent("installed-prockeep")
        try Data("cli".utf8).write(to: cliURL)
        var ledger = StateLedger()
        ledger.systemMutations.installedCliPath = cliURL.path
        try ledger.save(to: paths.stateFile)

        let summary = await SystemResetter.resetAll(
            paths: paths,
            clamshellManager: makeIdleClamshell(),
            removeCli: true,
            unsetEnv: false
        )

        #expect(summary.removedCliBinary)
        #expect(summary.hasFailures == false)
        #expect(!FileManager.default.fileExists(atPath: cliURL.path))
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.installedCliPath == nil)
    }

    // MARK: - DefaultLoginItemResetter

    @Test func defaultLoginItemResetterPropagatesUnregisterFailure() async throws {
        let resetter = DefaultLoginItemResetter(
            unregisterMainAppService: { throw LoginItemRemovalProbeError() }
        )
        await #expect(throws: LoginItemRemovalProbeError.self) {
            _ = try await resetter.removeLoginItem(recordedInstalled: false)
        }
    }

    @Test func defaultLoginItemResetterReportsUnregisterOutcome() async throws {
        let noopResetter = DefaultLoginItemResetter(unregisterMainAppService: { false })
        #expect(try await noopResetter.removeLoginItem(recordedInstalled: false) == false)

        let activeResetter = DefaultLoginItemResetter(unregisterMainAppService: { true })
        #expect(try await activeResetter.removeLoginItem(recordedInstalled: true) == true)
    }
}
