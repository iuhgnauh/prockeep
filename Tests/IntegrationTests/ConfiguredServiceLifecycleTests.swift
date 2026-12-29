import Foundation
import Testing
@testable import ProcKeepCore
@testable import ProcKeepUI

@Suite("ConfiguredServiceLifecycleTests")
@MainActor
struct ConfiguredServiceLifecycleTests {
    @Test func guiCannotStartServiceRemovedByRPCWhileItsConfigurationIsStale() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-removed-service-" + UUID().uuidString, isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }
        let id = "stale-gui"
        try AppConfig.mutate(at: paths.configFile) { config in
            config.upsertDaemon(DaemonSpec(id: id, name: id, executable: "/bin/sleep", arguments: ["15"]))
        }

        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager())
        let dispatcher = CommandDispatcher(paths: paths, supervisor: state.supervisor, clamshellManager: makeTestClamshellManager())
        let removed = await dispatcher.dispatch(RPCRequest(method: "svc.remove", params: ["id": AnyCodable(id)]))
        try #require(removed.error == nil)
        try #require(state.config.daemon(for: id) != nil)

        await state.startService(id: id)
        #expect(state.supervisor.state(for: id) == .stopped)
        let ledger = StateLedger.load(from: paths.stateFile)
        #expect(!ledger.isServiceDesiredRunning(id))
        #expect(ledger.supervisedProcesses[id] == nil)
        await state.supervisor.stop(id: id)
    }

    private func makeUpdateFixture(_ name: String) throws -> (base: URL, paths: XDGPaths) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-update-\(name)-\(UUID().uuidString)", isDirectory: true)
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

    private func writeExecutableScript(_ url: URL, body: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @Test func updatingRunningServiceRunsCommandAndRestartsIt() async throws {
        let (base, paths) = try makeUpdateFixture("running")
        defer { try? FileManager.default.removeItem(at: base) }
        let script = base.appendingPathComponent("update.sh")
        try writeExecutableScript(script, body: "echo update-ok \"$1\"\ntouch updated.txt")
        let id = "updatable"
        try AppConfig.mutate(at: paths.configFile) { config in
            config.upsertDaemon(DaemonSpec(
                id: id,
                name: "Updatable",
                executable: "/bin/sleep",
                arguments: ["30"],
                workingDirectory: base.path,
                updateCommand: "\(script.path) hello"
            ))
        }
        let supervisor = ProcessSupervisor(paths: paths)
        try await supervisor.startConfiguredService(id: id)
        let initialPID = supervisor.state(for: id).pid
        do {
            let result = try await supervisor.updateConfiguredService(id: id)
            #expect(result.output.contains("update-ok hello"))
            #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("updated.txt").path))
            #expect(result.restarted)
            #expect(result.state == "running")
            #expect(supervisor.state(for: id).isRunning)
            #expect(supervisor.state(for: id).pid != initialPID)
        } catch {
            try? await supervisor.stopConfiguredService(id: id)
            throw error
        }
        try await supervisor.stopConfiguredService(id: id)

        let stoppedResult = try await supervisor.updateConfiguredService(id: id)
        #expect(stoppedResult.restarted == false)
        #expect(stoppedResult.state == "stopped")
    }

    @Test func failedUpdateLeavesRunningServiceUntouchedAndReportsOutput() async throws {
        let (base, paths) = try makeUpdateFixture("failure")
        defer { try? FileManager.default.removeItem(at: base) }
        let script = base.appendingPathComponent("fail.sh")
        try writeExecutableScript(script, body: "echo update exploded >&2\nexit 3")
        let id = "failing-update"
        try AppConfig.mutate(at: paths.configFile) { config in
            config.upsertDaemon(DaemonSpec(
                id: id,
                name: "Failing Update",
                executable: "/bin/sleep",
                arguments: ["30"],
                updateCommand: script.path
            ))
        }
        let supervisor = ProcessSupervisor(paths: paths)
        try await supervisor.startConfiguredService(id: id)
        let pidBefore = supervisor.state(for: id).pid
        do {
            _ = try await supervisor.updateConfiguredService(id: id)
            Issue.record("Expected the update command to fail")
        } catch let error as ServiceUpdateError {
            if case .updateCommandFailed(let exitStatus, let output) = error {
                #expect(exitStatus == 3)
                #expect(output.contains("update exploded"))
                #expect(error.localizedDescription.contains("update exploded"))
            } else {
                Issue.record("Unexpected update error: \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(supervisor.state(for: id).pid == pidBefore)
        #expect(supervisor.state(for: id).isRunning)
        try await supervisor.stopConfiguredService(id: id)
    }

    @Test func updateRequiresConfiguredCommandAndExposesRPC() async throws {
        let (base, paths) = try makeUpdateFixture("rpc")
        defer { try? FileManager.default.removeItem(at: base) }
        let id = "rpc-updatable"
        try AppConfig.mutate(at: paths.configFile) { config in
            config.upsertDaemon(DaemonSpec(
                id: id,
                name: "RPC Updatable",
                executable: "/bin/sleep",
                arguments: ["30"],
                updateCommand: "/bin/sh -c 'echo rpc-updated'"
            ))
        }
        let supervisor = ProcessSupervisor(paths: paths)
        let dispatcher = CommandDispatcher(paths: paths, supervisor: supervisor)
        let response = await dispatcher.dispatch(RPCRequest(method: "svc.update", params: ["id": AnyCodable(id)]))
        #expect(response.error == nil)
        #expect(response.result?.dictionaryValue?["output"]?.stringValue?.contains("rpc-updated") == true)
        #expect(response.result?.dictionaryValue?["restarted"]?.boolValue == false)

        try AppConfig.mutate(at: paths.configFile) { config in
            var spec = config.daemon(for: id)
            spec?.updateCommand = nil
            if let spec { config.upsertDaemon(spec) }
        }
        let missing = await dispatcher.dispatch(RPCRequest(method: "svc.update", params: ["id": AnyCodable(id)]))
        #expect(missing.error?.code == RPCErrorCode.preconditionFailed)
    }
}
