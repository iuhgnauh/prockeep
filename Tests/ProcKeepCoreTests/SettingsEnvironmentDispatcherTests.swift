import Foundation
import Testing
@testable import ProcKeepCore

private final class SettingsHookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

@Suite("SettingsEnvironmentDispatcherTests")
struct SettingsEnvironmentDispatcherTests {
    private func makeDispatcher(base: URL, hooks: CommandHooks) throws -> (XDGPaths, CommandDispatcher) {
        let paths = XDGPaths(configDir: base.appendingPathComponent("cfg"), dataDir: base.appendingPathComponent("data"), stateDir: base.appendingPathComponent("state"), cacheDir: base.appendingPathComponent("cache"), runtimeDir: base.appendingPathComponent("run"))
        try paths.ensureDirectoriesExist()
        return (paths, CommandDispatcher(paths: paths, supervisor: ProcessSupervisor(paths: paths), hooks: hooks))
    }

    @Test func launchAtLoginReturnsPersistedSystemResult() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prockeep-settings-hook-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = XDGPaths(configDir: base.appendingPathComponent("cfg"), dataDir: base.appendingPathComponent("data"), stateDir: base.appendingPathComponent("state"), cacheDir: base.appendingPathComponent("cache"), runtimeDir: base.appendingPathComponent("run"))
        try paths.ensureDirectoriesExist()
        let hooks = CommandHooks(onSetLaunchAtLogin: { enabled in
            try AppConfig.mutate(at: paths.configFile) { $0.general.launchAtLogin = enabled }
            return enabled
        })
        let dispatcher = CommandDispatcher(paths: paths, supervisor: ProcessSupervisor(paths: paths), hooks: hooks)
        let response = await dispatcher.dispatch(RPCRequest(method: "settings.set", params: ["launchAtLogin": AnyCodable(true)]))
        #expect(response.error == nil)
        #expect(response.result?.dictionaryValue?["launchAtLogin"]?.boolValue == true)
        #expect(AppConfig.load(from: paths.configFile).general.launchAtLogin == true)
    }

    @Test func failedLaunchAtLoginHookDoesNotWriteRequestedValue() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prockeep-settings-failure-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let paths = XDGPaths(configDir: base.appendingPathComponent("cfg"), dataDir: base.appendingPathComponent("data"), stateDir: base.appendingPathComponent("state"), cacheDir: base.appendingPathComponent("cache"), runtimeDir: base.appendingPathComponent("run"))
        try paths.ensureDirectoriesExist()
        let hooks = CommandHooks(onSetLaunchAtLogin: { _ in
            throw RPCError(code: RPCErrorCode.preconditionFailed, message: "registration failed")
        })
        let dispatcher = CommandDispatcher(paths: paths, supervisor: ProcessSupervisor(paths: paths), hooks: hooks)
        let response = await dispatcher.dispatch(RPCRequest(method: "settings.set", params: ["launchAtLogin": AnyCodable(true)]))
        #expect(response.error?.code == RPCErrorCode.preconditionFailed)
        #expect(AppConfig.load(from: paths.configFile).general.launchAtLogin == false)
    }

    @Test func emptyEnvironmentApplyAwaitsReloadHook() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prockeep-env-hook-(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let counter = SettingsHookCounter()
        let hooks = CommandHooks(onReloadConfig: { counter.increment() })
        let (_, dispatcher) = try makeDispatcher(base: base, hooks: hooks)
        let response = await dispatcher.dispatch(RPCRequest(method: "env.apply"))
        #expect(response.error == nil)
        #expect(counter.value == 1)
    }
}