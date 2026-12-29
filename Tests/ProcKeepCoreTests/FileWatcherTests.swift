import Foundation
import Testing
@testable import ProcKeepCore

private final class FileWatcherEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var recordedContents: [String] = []

    init(url: URL) {
        self.url = url
    }

    var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedContents
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedContents.count
    }

    func record() {
        let contents = (try? String(contentsOf: url, encoding: .utf8)) ?? "<missing>"
        lock.lock()
        recordedContents.append(contents)
        lock.unlock()
    }
}

private func waitForFileWatcherEvents(
    _ log: FileWatcherEventLog,
    count: Int,
    timeout: TimeInterval = 5
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if log.count >= count { return true }
        if Task.isCancelled { return false }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return log.count >= count
}

private func makeFileWatcherFixture(_ name: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("prockeep-file-watcher-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func writeAtomically(_ contents: String, to url: URL) throws {
    try Data(contents.utf8).write(to: url, options: .atomic)
}

@Suite("FileWatcherTests")
struct FileWatcherTests {
    @Test func repeatedAtomicReplacementRearmsAndReadsEveryNewFile() async throws {
        let directory = try makeFileWatcherFixture("atomic-replace")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("config.json")
        try writeAtomically("version-0", to: target)
        let log = FileWatcherEventLog(url: target)
        let watcher = FileWatcher(url: target, debounceInterval: 0.05) { log.record() }
        watcher.start()
        defer { watcher.stop() }

        for version in 1...4 {
            try writeAtomically("version-\(version)", to: target)
            let received = await waitForFileWatcherEvents(log, count: version)
            #expect(received)
            guard received else { return }
            #expect(log.entries.last == "version-\(version)")
        }
        #expect(log.entries == (1...4).map { "version-\($0)" })
    }

    @Test func initiallyMissingFileIgnoresSiblingsThenObservesCreation() async throws {
        let directory = try makeFileWatcherFixture("initially-missing")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("later.env")
        let sibling = directory.appendingPathComponent("unrelated.env")
        let log = FileWatcherEventLog(url: target)
        let watcher = FileWatcher(url: target, debounceInterval: 0.05) { log.record() }
        watcher.start()
        defer { watcher.stop() }

        try writeAtomically("sibling", to: sibling)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(log.entries.isEmpty)

        try writeAtomically("created", to: target)
        let received = await waitForFileWatcherEvents(log, count: 1)
        #expect(received)
        #expect(log.entries == ["created"])
    }

    @Test func inPlaceWriteTriggersWithoutChangingIdentity() async throws {
        let directory = try makeFileWatcherFixture("in-place")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("config.json")
        try writeAtomically("before", to: target)
        let log = FileWatcherEventLog(url: target)
        let watcher = FileWatcher(url: target, debounceInterval: 0.05) { log.record() }
        watcher.start()
        defer { watcher.stop() }

        try Data("after".utf8).write(to: target)
        let received = await waitForFileWatcherEvents(log, count: 1)
        #expect(received)
        #expect(log.entries == ["after"])
    }

    @Test func deleteAndRecreateRearmsCurrentFile() async throws {
        let directory = try makeFileWatcherFixture("delete-recreate")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("config.json")
        try writeAtomically("before", to: target)
        let log = FileWatcherEventLog(url: target)
        let watcher = FileWatcher(url: target, debounceInterval: 0.05) { log.record() }
        watcher.start()
        defer { watcher.stop() }

        try FileManager.default.removeItem(at: target)
        let deletionObserved = await waitForFileWatcherEvents(log, count: 1)
        #expect(deletionObserved)
        guard deletionObserved else { return }
        #expect(log.entries == ["<missing>"])

        try writeAtomically("recreated", to: target)
        let recreationObserved = await waitForFileWatcherEvents(log, count: 2)
        #expect(recreationObserved)
        #expect(log.entries == ["<missing>", "recreated"])
    }

    @Test func burstIsDebouncedAndUnrelatedSiblingsDoNotTrigger() async throws {
        let directory = try makeFileWatcherFixture("debounce-siblings")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("config.json")
        let sibling = directory.appendingPathComponent("other.json")
        try writeAtomically("before", to: target)
        try writeAtomically("sibling-before", to: sibling)
        let log = FileWatcherEventLog(url: target)
        let watcher = FileWatcher(url: target, debounceInterval: 0.1) { log.record() }
        watcher.start()
        defer { watcher.stop() }

        for index in 0..<8 {
            try Data("sibling-\(index)".utf8).write(to: sibling, options: .atomic)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(log.entries.isEmpty)

        for index in 0..<8 {
            try Data("target-\(index)".utf8).write(to: target)
        }
        let received = await waitForFileWatcherEvents(log, count: 1)
        #expect(received)
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(log.entries == ["target-7"])
    }

    @Test func stopAndRestartRejectStaleGenerationEvents() async throws {
        let directory = try makeFileWatcherFixture("stop-restart")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("config.json")
        try writeAtomically("initial", to: target)
        let log = FileWatcherEventLog(url: target)
        let watcher = FileWatcher(url: target, debounceInterval: 0.4) { log.record() }

        watcher.start()
        try writeAtomically("stale", to: target)
        watcher.stop()
        watcher.start()
        try writeAtomically("current", to: target)

        let received = await waitForFileWatcherEvents(log, count: 1)
        #expect(received)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(log.entries == ["current"])

        watcher.stop()
        try writeAtomically("stopped", to: target)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(log.entries == ["current"])
    }

    @Test func directoryTargetWatchesItsOwnContents() async throws {
        let directory = try makeFileWatcherFixture("directory")
        defer { try? FileManager.default.removeItem(at: directory) }
        let watchedDirectory = directory.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: watchedDirectory, withIntermediateDirectories: true)
        let log = FileWatcherEventLog(url: watchedDirectory)
        let watcher = FileWatcher(url: watchedDirectory, debounceInterval: 0.05) { log.record() }
        watcher.start()
        defer { watcher.stop() }

        let child = watchedDirectory.appendingPathComponent("NewApp.app")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let received = await waitForFileWatcherEvents(log, count: 1)
        #expect(received)
        #expect(log.count == 1)
    }
}
