import Foundation
import Testing
@testable import ProcKeepCore

@Suite("ProcessSupervisorLogTests")
struct ProcessSupervisorLogTests {
    @Test func clearingLogsPreservesOpenWriterAndDropsOldContent() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-log-clear-\(UUID().uuidString)", isDirectory: true)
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
        let logURL = supervisor.logFileURL(for: "writer")
        try FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        try "old line\n".write(to: logURL, atomically: true, encoding: .utf8)

        // A running service keeps this descriptor open while it writes.
        let writer = try FileHandle(forWritingTo: logURL)
        defer { try? writer.close() }
        try writer.seekToEnd()

        try supervisor.clearLogs(id: "writer")
        #expect(supervisor.readLogs(id: "writer") == "")

        try writer.write(contentsOf: Data("new line\n".utf8))
        try writer.synchronize()
        #expect(supervisor.readLogs(id: "writer").contains("new line"))
        #expect(!supervisor.readLogs(id: "writer").contains("old line"))
    }

    @Test func clearingLogsRemovesRotatedCopy() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-log-clear-rotated-\(UUID().uuidString)", isDirectory: true)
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
        let logURL = supervisor.logFileURL(for: "rotated")
        try FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        try "current\n".write(to: logURL, atomically: true, encoding: .utf8)
        try "previous\n".write(to: logURL.appendingPathExtension("1"), atomically: true, encoding: .utf8)

        try supervisor.clearLogs(id: "rotated")
        #expect(!FileManager.default.fileExists(atPath: logURL.appendingPathExtension("1").path))
        #expect(supervisor.readLogs(id: "rotated") == "")
    }

    @Test func runningServiceRotatesOnceWithoutLosingMarkersOrPayload() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-log-running-rotation-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let supervisor = ProcessSupervisor(paths: paths, maxLogFileBytes: 32 * 1024)
        let id = "running-rotation"
        let logURL = supervisor.logFileURL(for: id)
        let padding = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let payloadCount = 512
        let daemon = DaemonSpec(
            id: id,
            name: "Running rotation",
            executable: "/bin/sh",
            arguments: ["-c", """
                echo start-marker
                i=0
                while [ "$i" -lt \(payloadCount) ]; do
                    printf 'payload-%03d-\(padding)\n' "$i"
                    i=$((i + 1))
                done
                echo end-marker
                exec /bin/sleep 30
                """],
            restartPolicy: .never
        )

        try await supervisor.start(daemon: daemon)
        do {
            let deadline = Date().addingTimeInterval(5)
            while !supervisor.readLogs(id: id, lines: 2_000).contains("end-marker") {
                guard Date() < deadline else { throw LogRotationTestError.timeout }
                try await Task.sleep(nanoseconds: 20_000_000)
            }

            let current = supervisor.readLogs(id: id, lines: 2_000)
            let rotated = try String(contentsOf: logURL.appendingPathExtension("1"), encoding: .utf8)
            let combined = rotated + current
            let expectedPayload = (0..<payloadCount).map {
                String(format: "payload-%03d-%@", $0, padding)
            }
            let actualPayload = combined.split(separator: "\n").map(String.init).filter {
                $0.hasPrefix("payload-")
            }

            #expect(rotated.contains("start-marker"))
            #expect(current.contains("end-marker"))
            #expect(actualPayload == expectedPayload)
            #expect(supervisor.state(for: id).isRunning)
            let pid = try #require(supervisor.state(for: id).pid)
            #expect(ProcessTable.isProcessAlive(pid: pid))

            let logNames = try FileManager.default.contentsOfDirectory(atPath: paths.logsDir.path)
                .filter { $0 == logURL.lastPathComponent || $0.hasPrefix(logURL.lastPathComponent + ".") }
            #expect(Set(logNames) == Set([logURL.lastPathComponent, logURL.lastPathComponent + ".1"]))
            await supervisor.stop(id: id)
        } catch {
            await supervisor.stop(id: id)
            throw error
        }
    }
}

private enum LogRotationTestError: Error {
    case timeout
}
