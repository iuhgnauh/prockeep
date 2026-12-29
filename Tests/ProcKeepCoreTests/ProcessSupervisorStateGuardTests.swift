import Foundation
import Testing
@testable import ProcKeepCore

private struct StateGuardTimeout: Error {}

private func waitUntilGuardCondition(
    timeout: TimeInterval = 5,
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if Task.isCancelled { return condition() }
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

@Suite("ProcessSupervisorStateGuardTests")
struct ProcessSupervisorStateGuardTests {
    @Test func staleBackoffTransitionDoesNotOverwriteRunningService() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-state-guard-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths)
        let id = "guarded"
        let spec = DaemonSpec(
            id: id,
            name: "Guarded",
            executable: "/bin/sleep",
            arguments: ["30"],
            restartPolicy: .never
        )

        do {
            try await supervisor.start(daemon: spec)
            let generation = supervisor.generation(for: id)
            #expect(generation == 1)

            let applied = supervisor.transitionState(
                for: id,
                expectedGeneration: generation,
                if: { state in
                    if case .failed = state { return true }
                    return false
                },
                to: .backoff(
                    attempt: 1,
                    nextRetryAt: Date().addingTimeInterval(1),
                    lastExitStatus: 1,
                    lastLogLine: nil
                )
            )

            #expect(applied == false)
            #expect(supervisor.state(for: id).isRunning)

            // A stale generation is rejected before the predicate is considered,
            // even when the predicate would accept the current state.
            let staleApplied = supervisor.transitionState(
                for: id,
                expectedGeneration: generation - 1,
                if: { _ in true },
                to: .stopped
            )
            #expect(staleApplied == false)
            #expect(supervisor.state(for: id).isRunning)
        } catch {
            await supervisor.stop(id: id)
            throw error
        }

        await supervisor.stop(id: id)
        #expect(supervisor.state(for: id) == .stopped)
        #expect(supervisor.generation(for: id) == 2)
    }

    @Test func stateCallbacksCarryGenerationAndStartOrigin() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-state-guard-origin-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        final class EventBox: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [(UInt64, RuntimeState, ServiceStartOrigin?)] = []
            var values: [(UInt64, RuntimeState, ServiceStartOrigin?)] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }

            func append(_ event: (UInt64, RuntimeState, ServiceStartOrigin?)) {
                lock.lock()
                events.append(event)
                lock.unlock()
            }
        }

        let box = EventBox()
        let supervisor = ProcessSupervisor(paths: paths)
        let id = "origin"
        supervisor.onStateChange { changedID, generation, state, origin in
            guard changedID == id else { return }
            box.append((generation, state, origin))
        }
        let spec = DaemonSpec(
            id: id,
            name: "Origin",
            executable: "/bin/sleep",
            arguments: ["30"],
            restartPolicy: .never
        )

        do {
            try await supervisor.start(daemon: spec, origin: .recovery)
            guard await waitUntilGuardCondition({
                box.values.contains { $0.1.isRunning }
            }) else { throw StateGuardTimeout() }

            let starting = box.values.first { $0.1 == .starting }
            #expect(starting?.0 == 1)
            #expect(starting?.2 == .recovery)
            let running = box.values.first { $0.1.isRunning }
            #expect(running?.0 == 1)
            #expect(running?.2 == .recovery)
        } catch {
            await supervisor.stop(id: id)
            throw error
        }

        await supervisor.stop(id: id)
        let stopEvent = box.values.last { $0.1 == .stopped }
        #expect(stopEvent?.0 == 2)
    }
}
