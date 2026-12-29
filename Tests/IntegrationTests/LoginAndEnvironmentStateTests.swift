import Foundation
import Testing
@testable import ProcKeepCore
@testable import ProcKeepUI

private enum LoginEnvironmentTestError: Error { case registrationFailed }

@MainActor
private final class FakeLoginItemManager: LoginItemManaging {
    var isAvailable = true
    var status: ManagedLoginItemStatus = .disabled
    var registerError: Error?
    private(set) var registerCount = 0
    func register() throws {
        registerCount += 1
        if let registerError { throw registerError }
        status = .enabled
    }
    func unregister() throws { status = .disabled }
}

private final class GatedEnvVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private let started = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    func waitUntilStarted() { _ = started.wait(timeout: .now() + 5) }
    func releaseFirstProbe() { release.signal() }
    func verify(_ config: EnvConfig) -> [EnvItemStatus] {
        lock.lock()
        callCount += 1
        let current = callCount
        lock.unlock()
        if current == 1 {
            started.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        return config.variables.map { EnvItemStatus(item: $0, state: .active, launchctlValue: $0.value) }
    }
}

private final class LockedOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
}

@MainActor
@Suite("LoginAndEnvironmentStateTests")
struct LoginAndEnvironmentStateTests {
    private func makePaths() throws -> (URL, XDGPaths) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prockeep-login-env-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(configDir: base.appendingPathComponent("cfg"), dataDir: base.appendingPathComponent("data"), stateDir: base.appendingPathComponent("state"), cacheDir: base.appendingPathComponent("cache"), runtimeDir: base.appendingPathComponent("run"))
        try paths.ensureDirectoriesExist()
        return (base, paths)
    }

    @Test func loginItemAndSessionSurviveDiskReloadAndUnrelatedMutation() throws {
        let (base, paths) = try makePaths()
        defer { try? FileManager.default.removeItem(at: base) }
        let manager = FakeLoginItemManager()
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager(), loginItemManager: manager, envStatusVerifier: { _ in [] })
        let session = StartupLaunchDetector.currentLoginSessionID()
        #expect(try state.setLaunchAtLogin(true) == true)
        #expect(manager.registerCount == 1)
        var disk = StateLedger.load(from: paths.stateFile)
        #expect(disk.systemMutations.loginItemInstalled == true)
        #expect(disk.ui.lastLoginSessionID == session)
        try StateLedger.mutate(at: paths.stateFile) { $0.ui.selectedSidebar = "settings" }
        disk = StateLedger.load(from: paths.stateFile)
        #expect(disk.ui.lastLoginSessionID == session)
        #expect(try state.setLaunchAtLogin(false) == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled == false)
    }

    @Test func failedRegistrationDoesNotPersistOptimisticSetting() throws {
        let (base, paths) = try makePaths()
        defer { try? FileManager.default.removeItem(at: base) }
        let manager = FakeLoginItemManager()
        manager.registerError = LoginEnvironmentTestError.registrationFailed
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager(), loginItemManager: manager, envStatusVerifier: { _ in [] })
        #expect(throws: LoginEnvironmentTestError.self) { try state.setLaunchAtLogin(true) }
        #expect(AppConfig.load(from: paths.configFile).general.launchAtLogin == false)
        #expect(StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled == false)
    }

    @Test func startupTransactionPersistsSessionBeforeAnyLaterReload() throws {
        let (base, paths) = try makePaths()
        defer { try? FileManager.default.removeItem(at: base) }
        var initial = StateLedger()
        initial.ui.lastLoginSessionID = "old-session"
        try initial.save(to: paths.stateFile)
        let manager = FakeLoginItemManager()
        manager.status = .enabled
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager(), loginItemManager: manager, envStatusVerifier: { _ in [] })
        _ = AppDelegate.performStartupLedgerTransaction(state: state)
        let session = StartupLaunchDetector.currentLoginSessionID()
        #expect(state.ledger.ui.lastLoginSessionID == session)
        #expect(StateLedger.load(from: paths.stateFile).ui.lastLoginSessionID == session)
    }

    @Test func deletingLastEnvironmentVariableInvalidatesInflightProbe() async throws {
        let (base, paths) = try makePaths()
        defer { try? FileManager.default.removeItem(at: base) }
        let item = EnvItem(key: "PROCKEEP_STALE_PROBE", value: "old")
        try EnvConfig(variables: [item]).save(to: paths.envFile)
        let verifier = GatedEnvVerifier()
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager(), envStatusVerifier: { config in verifier.verify(config) })
        verifier.waitUntilStarted()
        state.mutateEnvConfig { $0.variables.removeAll() }
        #expect(state.envStatuses.isEmpty)
        verifier.releaseFirstProbe()
        for _ in 0..<100 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.envStatuses.isEmpty)
    }

    @Test func launchctlWriterRunsOperationsInSubmissionOrder() async throws {
        let writer = DispatchEnvLaunchctlWriter()
        let release = DispatchSemaphore(value: 0)
        let order = LockedOrder()
        writer.enqueue {
            order.append("started")
            _ = release.wait(timeout: .now() + 5)
            order.append("first")
        }
        for _ in 0..<100 {
            if order.values == ["started"] { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        writer.enqueue { order.append("second") }
        release.signal()
        for _ in 0..<100 {
            if order.values == ["started", "first", "second"] { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(order.values == ["started", "first", "second"])
    }
}
