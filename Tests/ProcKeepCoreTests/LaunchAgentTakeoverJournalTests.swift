import Foundation
import Testing
@testable import ProcKeepCore

@Suite("LaunchAgentTakeoverJournalTests")
struct LaunchAgentTakeoverJournalTests {
    @Test(arguments: [false, true])
    func recoversInterruptedTakeover(archived: Bool) throws {
        let (base, paths) = try makeTakeoverWorkspace("journal-recovery")
        defer { try? FileManager.default.removeItem(at: base) }
        let dir = try makeAgentsDirectory(in: base)
        let label = "com.example.recovery"
        let source = try writeLaunchAgentPlist(label: label, in: dir)
        let original = try Data(contentsOf: source)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: source))
        let store = try LaunchAgentTakeoverJournal(paths: paths)
        try store.save(record(source: source, agent: agent, original: original))
        if archived {
            try FileManager.default.moveItem(at: source, to: store.directory.appendingPathComponent(source.lastPathComponent))
        }
        let launchctl = FakeLaunchctl(disabledLabels: [label])

        #expect(throws: LaunchAgentTakeoverError.self) {
            try LaunchAgentImporter.ensureNoPendingTakeover(paths: paths)
        }
        try LaunchAgentImporter.recoverPendingTakeover(paths: paths, runner: launchctl.runner)
        #expect(try Data(contentsOf: source) == original)
        #expect(launchctl.isLoaded(label))
        #expect(!launchctl.isEnabled(label))
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
        try LaunchAgentImporter.recoverPendingTakeover(paths: paths, runner: launchctl.runner)
        #expect(launchctl.commandCount(firstArgument: "bootstrap") == 1)
    }

    @Test func committedTakeoverRetainsBackupsAcrossResetDirectoryCleanup() throws {
        let (base, paths) = try makeTakeoverWorkspace("journal-commit")
        defer { try? FileManager.default.removeItem(at: base) }
        let dir = try makeAgentsDirectory(in: base)
        let label = "com.example.committed"
        let source = try writeLaunchAgentPlist(label: label, in: dir)
        let original = try Data(contentsOf: source)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: source))
        let store = try LaunchAgentTakeoverJournal(paths: paths)
        var committed = try record(source: source, agent: agent, original: original)
        committed.mayHaveCommitted = true
        try store.save(committed)
        let backup = store.directory.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.moveItem(at: source, to: backup)
        var config = AppConfig()
        config.daemons = [agent.makeDaemonSpec()]
        try config.save(to: paths.configFile)
        let launchctl = FakeLaunchctl()

        try LaunchAgentImporter.recoverPendingTakeover(paths: paths, runner: launchctl.runner)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(launchctl.commands.isEmpty)

        try paths.ensureDirectoriesExist()
        try LaunchAgentImporter.ensureNoPendingTakeover(paths: paths)
        try FileManager.default.removeItem(at: paths.stateDir)
        #expect(try Data(contentsOf: backup) == original)
    }

    @Test func refusesUnverifiedContentAndLaunchdSourcesBeforeMutation() throws {
        let (base, paths) = try makeTakeoverWorkspace("identity")
        defer { try? FileManager.default.removeItem(at: base) }
        let dir = try makeAgentsDirectory(in: base)
        let label = "com.example.identity"
        let source = try writeLaunchAgentPlist(label: label, in: dir)
        let oldAgent = try #require(LaunchAgentImporter.parsePlist(at: source))
        let oldItem = try #require(UserLaunchAgentManager.parsePlist(at: source))
        _ = try writeLaunchAgentPlist(label: label, in: dir, executable: "/bin/cat")
        let agent = try #require(LaunchAgentImporter.parsePlist(at: source))
        let item = try #require(UserLaunchAgentManager.parsePlist(at: source))
        let launchctl = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: base.appendingPathComponent("other.plist").path])
        for invalid in [oldAgent, agent] {
            #expect(throws: LaunchAgentTakeoverError.identityChanged(label: label, path: source.path)) {
                _ = try LaunchAgentImporter.takeOver(
                    agents: [invalid], configFile: paths.configFile, bootoutAndArchivePlist: true,
                    paths: paths, runner: launchctl.runner
                )
            }
        }
        for invalid in [oldItem, item] {
            #expect(throws: UserLaunchAgentRemovalError.identityChanged(label: label, path: source.path)) {
                try UserLaunchAgentManager.remove(agent: invalid, runner: launchctl.runner, trashItem: { _ in
                    Issue.record("Removal must not touch the plist")
                })
            }
        }
        #expect(launchctl.commandCount(firstArgument: "bootout") == 0)
        #expect(launchctl.commandCount(firstArgument: "disable") == 0)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    private func record(source: URL, agent: DiscoveredLaunchAgent, original: Data) throws -> LaunchAgentTakeoverJournal.Record {
        LaunchAgentTakeoverJournal.Record(
            items: [LaunchAgentTakeoverJournal.Item(
                label: agent.label, sourcePath: source.path, archiveName: source.lastPathComponent,
                digest: LaunchAgentIdentity.digest(of: original), wasLoaded: true, wasEnabled: false
            )],
            proposedServices: [try LaunchAgentTakeoverJournal.ProposedService(agent.makeDaemonSpec())],
            attemptedCount: 1
        )
    }
}
