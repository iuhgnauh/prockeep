import Foundation
import Testing
@testable import ProcKeepCore

@Suite("LaunchAgentImporterTests")
struct LaunchAgentImporterTests {
    @Test func scansThirdPartyCLIAndSkipsSystemOrAppAgents() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-agents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validPlist: [String: Any] = [
            "Label": "homebrew.mxcl.caddy",
            "ProgramArguments": ["/opt/homebrew/bin/caddy", "run", "--config", "/tmp/Caddyfile"],
            "WorkingDirectory": "/tmp",
            "EnvironmentVariables": ["PORT": "8080"],
            "RunAtLoad": true,
            "KeepAlive": true
        ]
        let validData = try PropertyListSerialization.data(fromPropertyList: validPlist, format: .xml, options: 0)
        try validData.write(to: dir.appendingPathComponent("homebrew.mxcl.caddy.plist"))

        let ownPlist: [String: Any] = [
            "Label": AppIdentity.bundleIdentifier,
            "ProgramArguments": ["/Applications/ProcKeep.app/Contents/MacOS/ProcKeepApp"]
        ]
        let ownData = try PropertyListSerialization.data(fromPropertyList: ownPlist, format: .xml, options: 0)
        try ownData.write(to: dir.appendingPathComponent("\(AppIdentity.bundleIdentifier).plist"))

        let appWrapperPlist: [String: Any] = [
            "Label": "com.example.AppHelper",
            "ProgramArguments": ["/Applications/Foo.app/Contents/MacOS/Foo"]
        ]
        let appData = try PropertyListSerialization.data(fromPropertyList: appWrapperPlist, format: .xml, options: 0)
        try appData.write(to: dir.appendingPathComponent("com.example.AppHelper.plist"))

        let steamCleanPlist: [String: Any] = [
            "Label": "com.valvesoftware.steamclean",
            "Program": "/Users/admin/Library/Application Support/Steam/SteamApps/steamclean",
            "ProgramArguments": [
                "/Users/admin/Library/Application Support/Steam/SteamApps/steamclean",
                "Public"
            ],
            "WatchPaths": ["/Applications/Steam.app"]
        ]
        let steamData = try PropertyListSerialization.data(fromPropertyList: steamCleanPlist, format: .xml, options: 0)
        try steamData.write(to: dir.appendingPathComponent("com.valvesoftware.steamclean.plist"))

        let periodicCleanerPlist: [String: Any] = [
            "Label": "com.example.periodic-cleaner",
            "ProgramArguments": ["/usr/local/bin/some-cleaner"],
            "WatchPaths": ["/tmp/watch"]
        ]
        let cleanerData = try PropertyListSerialization.data(fromPropertyList: periodicCleanerPlist, format: .xml, options: 0)
        try cleanerData.write(to: dir.appendingPathComponent("com.example.periodic-cleaner.plist"))

        let scanned = LaunchAgentImporter.scan(directory: dir)
        #expect(scanned.count == 1)
        let first = try #require(scanned.first)
        #expect(first.label == "homebrew.mxcl.caddy")
        #expect(first.executable == "/opt/homebrew/bin/caddy")
        #expect(first.arguments == ["run", "--config", "/tmp/Caddyfile"])
        #expect(first.workingDirectory == "/tmp")
        #expect(first.keepAlive == true)

        var cfg = AppConfig()
        let imported = try LaunchAgentImporter.importAgent(
            first,
            into: &cfg,
            bootoutAndArchivePlist: false
        )
        #expect(imported.id == "caddy")
        #expect(cfg.daemons.count == 1)
        #expect(imported.restartPolicy == .onFailure)
    }

    @Test func userLaunchAgentManagerScansAllControllableUserAgentsAndParsesLaunchctl() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-user-agents-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeCaddy = dir.appendingPathComponent("caddy")
        try Data("#!/bin/sh\n".utf8).write(to: fakeCaddy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCaddy.path)

        let caddyPlist: [String: Any] = [
            "Label": "homebrew.mxcl.caddy",
            "ProgramArguments": [fakeCaddy.path, "run"],
            "RunAtLoad": true,
            "KeepAlive": true
        ]
        try PropertyListSerialization.data(fromPropertyList: caddyPlist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("homebrew.mxcl.caddy.plist"))

        let steamPlist: [String: Any] = [
            "Label": "com.valvesoftware.steamclean",
            "Program": "/Users/admin/Library/Application Support/Steam/SteamApps/steamclean",
            "ProgramArguments": ["/Users/admin/Library/Application Support/Steam/SteamApps/steamclean", "Public"],
            "RunAtLoad": true,
            "WatchPaths": ["/Applications/Steam.app"]
        ]
        try PropertyListSerialization.data(fromPropertyList: steamPlist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("com.valvesoftware.steamclean.plist"))

        let applePlist: [String: Any] = [
            "Label": "com.apple.example.agent",
            "ProgramArguments": ["/usr/bin/true"]
        ]
        try PropertyListSerialization.data(fromPropertyList: applePlist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("com.apple.example.agent.plist"))

        let ownPlist: [String: Any] = [
            "Label": AppIdentity.bundleIdentifier,
            "ProgramArguments": ["/Applications/ProcKeep.app/Contents/MacOS/ProcKeepApp"]
        ]
        try PropertyListSerialization.data(fromPropertyList: ownPlist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("\(AppIdentity.bundleIdentifier).plist"))

        let disabledOutput = """
        disabled services = {
            "com.valvesoftware.steamclean" => disabled
            "homebrew.mxcl.caddy" => enabled
            "legacy.true.agent" => true
            "legacy.false.agent" => false
        }
        """
        let disabledMap = try #require(UserLaunchAgentManager.parseDisabledMap(from: disabledOutput))
        #expect(disabledMap["com.valvesoftware.steamclean"] == true)
        #expect(disabledMap["homebrew.mxcl.caddy"] == false)
        #expect(disabledMap["legacy.true.agent"] == true)
        #expect(disabledMap["legacy.false.agent"] == false)

        let printOutput = """
        gui/501 = {
            services = {
                4242   - homebrew.mxcl.caddy
                0      - com.valvesoftware.steamclean
            }
            disabled services = {
                "com.valvesoftware.steamclean" => disabled
                "homebrew.mxcl.caddy" => enabled
            }
        }
        """
        let loadedMap = try #require(LaunchdOutputParser.parseLaunchctlPrintServices(from: printOutput))
        #expect(loadedMap["homebrew.mxcl.caddy"] == Int32(4242))
        #expect(loadedMap.keys.contains("com.valvesoftware.steamclean"))
        #expect(loadedMap["com.valvesoftware.steamclean"] == Optional<Int32>.none)

        let scanned = UserLaunchAgentManager.scan(
            directory: dir,
            existingDaemons: [],
            disabledOverrides: disabledMap,
            loadedPIDs: loadedMap
        )
        #expect(scanned.map(\.label) == ["com.valvesoftware.steamclean", "homebrew.mxcl.caddy"])

        let steam = try #require(scanned.first { $0.label == "com.valvesoftware.steamclean" })
        #expect(steam.isDisabled == true)
        #expect(steam.pid == nil)
        #expect(steam.canTakeOver == false)
        #expect(steam.triggers == [.runAtLoad, .watchPaths])

        let caddy = try #require(scanned.first { $0.label == "homebrew.mxcl.caddy" })
        #expect(caddy.isDisabled == false)
        #expect(caddy.pid == 4242)
        #expect(caddy.canTakeOver == true)
        #expect(caddy.triggers == [.keepAlive, .runAtLoad])
    }

    @Test func inspectExecutableDetectsMissingBinariesAndSignatures() throws {
        let realCheck = UserLaunchAgentManager.inspectExecutable(at: "/bin/ls")
        #expect(realCheck.exists == true)

        let missingPath = "/nonexistent/prockeep-test-missing-\(UUID().uuidString)"
        let missingCheck = UserLaunchAgentManager.inspectExecutable(at: missingPath)
        #expect(missingCheck.exists == false)
        #expect(missingCheck.signerName == nil)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-missing-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stalePlist: [String: Any] = [
            "Label": "com.example.stale",
            "ProgramArguments": [missingPath, "--daemon"],
            "RunAtLoad": true,
            "KeepAlive": true
        ]
        let plistURL = dir.appendingPathComponent("com.example.stale.plist")
        try PropertyListSerialization.data(fromPropertyList: stalePlist, format: .xml, options: 0)
            .write(to: plistURL)

        let parsed = try #require(UserLaunchAgentManager.parsePlist(at: plistURL))
        #expect(parsed.executableExists == false)
        #expect(parsed.canTakeOver == false)
        #expect(parsed.signerName == nil)
    }
}

@Suite("LaunchAgentImporterTestsRemoval")
struct LaunchAgentImporterTestsRemoval {
    @Test func removeRestoresLoadedEnabledStateWhenTrashFails() throws {
        let (base, _) = try makeTakeoverWorkspace("trash-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.trash-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected trash failure to be surfaced")
        } catch is SimulatedFailure {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))
        #expect(fake.commandCount(firstArgument: "bootout") == 1)
        assertEnableBeforeBootstrap(fake, label: label, plistPath: plistURL.path)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func removeReportsRestoreFailureAndKeepsPlist() throws {
        let (base, _) = try makeTakeoverWorkspace("restore-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.restore-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.failEnable(for: label)
        fake.failBootstrap(for: plistURL.path)

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected a restore failure to be reported")
        } catch let error as UserLaunchAgentRestoreError {
            guard case .restoreFailed(let failedLabel, let commands, _) = error else {
                Issue.record("Unexpected restore error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(commands.contains { $0.contains("enable") && $0.contains(domainPath(for: label)) })
            #expect(commands.contains { $0.contains("bootstrap") && $0.contains(plistURL.path) })
            #expect(commands.contains { $0.contains("readback") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label) == false)
    }

    @Test func removeRestoresDisabledUnloadedStateWhenTrashFails() throws {
        let (base, _) = try makeTakeoverWorkspace("disabled-restore")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.disabled-restore"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: true,
            isLoaded: false
        )
        let fake = FakeLaunchctl(disabledLabels: [label])

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected trash failure to be surfaced")
        } catch is SimulatedFailure {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label) == false)
        #expect(fake.commandCount(firstArgument: "disable") == 2)
        #expect(fake.commandCount(firstArgument: "enable") == 0)
        #expect(fake.commandCount(firstArgument: "bootstrap") == 0)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func removeRestoresEnabledUnloadedStateWithoutBootstrap() throws {
        let (base, _) = try makeTakeoverWorkspace("enabled-unloaded")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.enabled-unloaded"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: false
        )
        let fake = FakeLaunchctl()

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected trash failure to be surfaced")
        } catch is SimulatedFailure {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label))
        #expect(fake.commandCount(firstArgument: "disable") == 1)
        #expect(fake.commandCount(firstArgument: "enable") == 1)
        #expect(fake.commandCount(firstArgument: "bootstrap") == 0)
    }

    @Test func removeMovesPlistToTrashOnSuccess() throws {
        let (base, _) = try makeTakeoverWorkspace("trash-success")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.trash-success"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        let trashDir = base.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)

        try UserLaunchAgentManager.remove(
            agent: agent,
            moveToTrash: true,
            runner: fake.runner,
            trashItem: { url in
                try FileManager.default.moveItem(
                    at: url,
                    to: trashDir.appendingPathComponent(url.lastPathComponent)
                )
            }
        )

        #expect(!FileManager.default.fileExists(atPath: plistURL.path))
        #expect(FileManager.default.fileExists(atPath: trashDir.appendingPathComponent(plistURL.lastPathComponent).path))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label) == false)
        #expect(fake.commandCount(firstArgument: "enable") == 0)
        #expect(fake.commandCount(firstArgument: "bootstrap") == 0)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func removeStopsBeforeMutationWhenPlistIsMissing() throws {
        let (base, _) = try makeTakeoverWorkspace("remove-missing")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.remove-missing"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        try FileManager.default.removeItem(at: plistURL)
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var trashCalled = false

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in trashCalled = true }
            )
            Issue.record("Expected missing plist failure")
        } catch let error as UserLaunchAgentRemovalError {
            guard case .plistMissing(let failedLabel, let path) = error else {
                Issue.record("Unexpected removal error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(path == plistURL.path)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(trashCalled == false)
        #expect(fake.commands.isEmpty)
        #expect(fake.isLoaded(label))
    }

    @Test func removeStopsWhenStateQueryFails() throws {
        let (base, _) = try makeTakeoverWorkspace("remove-query")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.remove-query"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )

        let disabledFake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        disabledFake.failDisabledQuery(status: 9)
        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                runner: disabledFake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected disabled state query failure")
        } catch let error as UserLaunchAgentRemovalError {
            guard case .stateQueryFailed(let command, let status) = error else {
                Issue.record("Unexpected removal error: \(error)")
                return
            }
            #expect(command.hasPrefix("print-disabled"))
            #expect(status == 9)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(disabledFake.commandCount(firstArgument: "disable") == 0)
        #expect(disabledFake.commandCount(firstArgument: "bootout") == 0)

        let loadedFake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        loadedFake.failLoadedQuery(status: 11)
        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                runner: loadedFake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected loaded state query failure")
        } catch let error as UserLaunchAgentRemovalError {
            guard case .stateQueryFailed(let command, let status) = error else {
                Issue.record("Unexpected removal error: \(error)")
                return
            }
            #expect(command == "print \(FakeLaunchctl.defaultDomain)")
            #expect(status == 11)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(loadedFake.commandCount(firstArgument: "disable") == 0)
        #expect(loadedFake.commandCount(firstArgument: "bootout") == 0)
    }

    @Test func removeRejectsCorruptPlistBeforeMutation() throws {
        let (base, _) = try makeTakeoverWorkspace("remove-corrupt")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.remove-corrupt"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        try Data("broken".utf8).write(to: plistURL)
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var trashCalled = false

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                runner: fake.runner,
                trashItem: { _ in trashCalled = true }
            )
            Issue.record("Expected corrupt plist failure")
        } catch let error as UserLaunchAgentRemovalError {
            guard case .plistUnreadable(let failedLabel, let path) = error else {
                Issue.record("Unexpected removal error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(path == plistURL.path)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(trashCalled == false)
        #expect(fake.commands.isEmpty)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }
    @Test func removeAbortsWhenDisableFails() throws {
        let (base, _) = try makeTakeoverWorkspace("disable-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.disable-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.failDisable(for: label)
        var trashCalled = false

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in trashCalled = true }
            )
            Issue.record("Expected disable failure")
        } catch let error as UserLaunchAgentRemovalError {
            guard case .disableFailed(let failedLabel, let status) = error else {
                Issue.record("Unexpected removal error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(status == 4)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(trashCalled == false)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))
        #expect(fake.commandCount(firstArgument: "bootout") == 0)
        #expect(fake.commandCount(firstArgument: "enable") == 0)
    }

    @Test func removeAbortsWhenBootoutAndFallbackFail() throws {
        let (base, _) = try makeTakeoverWorkspace("bootout-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.bootout-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.failBootout(for: label)
        var trashCalled = false

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in trashCalled = true }
            )
            Issue.record("Expected bootout failure")
        } catch let error as UserLaunchAgentRemovalError {
            guard case .bootoutFailed(let failedLabel, let status) = error else {
                Issue.record("Unexpected removal error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(status == 3)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(trashCalled == false)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))
        #expect(fake.commandCount(firstArgument: "bootout") == 2)
        #expect(fake.commandCount(firstArgument: "enable") == 1)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func removeFallsBackToPlistBootoutWhenTargetBootoutFails() throws {
        let (base, _) = try makeTakeoverWorkspace("bootout-fallback")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.bootout-fallback"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.failPrimaryBootout(for: label)
        let trashDir = base.appendingPathComponent("trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)

        try UserLaunchAgentManager.remove(
            agent: agent,
            moveToTrash: true,
            runner: fake.runner,
            trashItem: { url in
                try FileManager.default.moveItem(
                    at: url,
                    to: trashDir.appendingPathComponent(url.lastPathComponent)
                )
            }
        )

        #expect(!FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label) == false)
        #expect(fake.commands.contains(["bootout", domainPath(for: label)]))
        #expect(fake.commands.contains { command in
            command.first == "bootout" && command.count == 3
                && command[1] == FakeLaunchctl.defaultDomain && command[2] == plistURL.path
        })
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func removeRestoresLoadedDisabledStateThroughTemporaryEnable() throws {
        let (base, _) = try makeTakeoverWorkspace("loaded-disabled-restore")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.loaded-disabled-restore"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: true,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path], disabledLabels: [label])

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected trash failure to be surfaced")
        } catch is SimulatedFailure {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label) == false)
        let target = domainPath(for: label)
        let forwardDisable = fake.firstCommandIndex(firstArgument: "disable", containing: target)
        let enableIndex = fake.firstCommandIndex(firstArgument: "enable", containing: target)
        let bootstrapIndex = fake.firstCommandIndex(firstArgument: "bootstrap", containing: plistURL.path)
        let lastDisable = fake.commands.lastIndex { $0.first == "disable" && $0.contains(target) }
        #expect(forwardDisable != nil)
        #expect(enableIndex != nil)
        #expect(bootstrapIndex != nil)
        #expect(lastDisable != nil)
        if let forwardDisable, let enableIndex, let bootstrapIndex, let lastDisable {
            #expect(forwardDisable < enableIndex)
            #expect(enableIndex < bootstrapIndex)
            #expect(bootstrapIndex < lastDisable)
        }
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func removeReportsRestoreFailureWhenBootstrapDoesNotTakeEffect() throws {
        let (base, _) = try makeTakeoverWorkspace("restore-bootstrap-noop")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.restore-bootstrap-noop"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.ignoreBootstrap(for: plistURL.path)

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected restore failure")
        } catch let error as UserLaunchAgentRestoreError {
            guard case .restoreFailed(let failedLabel, let commands, _) = error else {
                Issue.record("Unexpected restore error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(commands.contains { $0.contains("readback") && $0.contains("loaded") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(fake.isLoaded(label) == false)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }

    @Test func removeReportsRestoreFailureWhenReadbackQueryFails() throws {
        let (base, _) = try makeTakeoverWorkspace("restore-readback-query")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.restore-readback-query"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: false,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in
                    fake.failNextLoadedQuery(status: 17)
                    throw SimulatedFailure()
                }
            )
            Issue.record("Expected restore failure")
        } catch let error as UserLaunchAgentRestoreError {
            guard case .restoreFailed(let failedLabel, let commands, _) = error else {
                Issue.record("Unexpected restore error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(commands.contains { $0.contains("readback") && $0.contains("17") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }

    @Test func removeReportsRestoreFailureWhenDisableDoesNotTakeEffect() throws {
        let (base, _) = try makeTakeoverWorkspace("restore-disable-noop")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.restore-disable-noop"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: true,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path], disabledLabels: [label])
        fake.ignoreDisable(for: label)

        do {
            try UserLaunchAgentManager.remove(
                agent: agent,
                moveToTrash: true,
                runner: fake.runner,
                trashItem: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected restore failure")
        } catch let error as UserLaunchAgentRestoreError {
            guard case .restoreFailed(let failedLabel, let commands, _) = error else {
                Issue.record("Unexpected restore error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(commands.contains { $0.contains("readback") && $0.contains("enabled") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }
}
@Suite("LaunchAgentImporterTestsProbes")
struct LaunchAgentImporterTestsProbes {
    @Test func probesQueryAndMutateOnlyInGuiDomain() throws {
        let (base, paths) = try makeTakeoverWorkspace("probe-domain")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.probe-domain"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var config = AppConfig()

        _ = try LaunchAgentImporter.takeOver(
            agents: [agent],
            config: &config,
            bootoutAndArchivePlist: true,
            paths: paths,
            runner: fake.runner,
            commit: { _ in }
        )

        let domain = FakeLaunchctl.defaultDomain
        #expect(fake.commands.contains(["print", domain]))
        #expect(fake.commands.contains(["print-disabled", domain]))
        #expect(!fake.commands.contains(["list"]))
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func probeReadsPrintServicesAndDisabledOverrides() throws {
        let domain = FakeLaunchctl.defaultDomain
        let fake = FakeLaunchctl(
            loadedLabels: ["com.example.loaded"],
            disabledLabels: ["com.example.disabled"]
        )

        let loaded = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: fake.runner)
        #expect(loaded.keys.sorted() == ["com.example.loaded"])
        #expect(loaded["com.example.loaded"] == Int32(4242))

        let disabled = try LaunchdStateProbe.disabledMap(domain: domain, runner: fake.runner)
        #expect(disabled["com.example.disabled"] == true)
        #expect(disabled["com.example.loaded"] == false)
    }

    @Test func probesRejectMalformedAndFailedQueries() throws {
        let domain = FakeLaunchctl.defaultDomain

        let malformed = FakeLaunchctl(loadedLabels: ["com.example.malformed"])
        malformed.useMalformedLoadedOutput()
        #expect(throws: LaunchdStateProbeError.queryFailed(command: "print \(domain)", exitStatus: 0)) {
            _ = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: malformed.runner)
        }
        malformed.useMalformedDisabledOutput()
        #expect(throws: LaunchdStateProbeError.queryFailed(command: "print-disabled \(domain)", exitStatus: 0)) {
            _ = try LaunchdStateProbe.disabledMap(domain: domain, runner: malformed.runner)
        }

        let failed = FakeLaunchctl(loadedLabels: ["com.example.failed"])
        failed.failLoadedQuery(status: 21)
        failed.failDisabledQuery(status: 22)
        #expect(throws: LaunchdStateProbeError.queryFailed(command: "print \(domain)", exitStatus: 21)) {
            _ = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: failed.runner)
        }
        #expect(throws: LaunchdStateProbeError.queryFailed(command: "print-disabled \(domain)", exitStatus: 22)) {
            _ = try LaunchdStateProbe.disabledMap(domain: domain, runner: failed.runner)
        }
    }

    @Test func plistFlagsThrowForCorruptPlistAndTreatMissingKeyAsUnset() throws {
        let (base, _) = try makeTakeoverWorkspace("plist-flags")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let validURL = try writeLaunchAgentPlist(label: "com.example.flags", in: agentsDir)
        let validFlag = try LaunchAgentPlistFlags.disabled(atPath: validURL.path)
        #expect(validFlag == nil)

        let corruptURL = agentsDir.appendingPathComponent("com.example.corrupt.plist")
        try Data("definitely not a plist".utf8).write(to: corruptURL)
        #expect(throws: LaunchAgentPlistFlagsError.unreadable(path: corruptURL.path)) {
            _ = try LaunchAgentPlistFlags.disabled(atPath: corruptURL.path)
        }
    }
}

@Suite("LaunchAgentImporterTestsEnableToggle")
struct LaunchAgentImporterTestsEnableToggle {
    @Test func setEnabledLoadsAndUnloadsThroughInjectedRunner() throws {
        let (base, _) = try makeTakeoverWorkspace("enable-toggle")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.enable-toggle"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo"
        )
        let fake = FakeLaunchctl()

        #expect(UserLaunchAgentManager.setEnabled(true, agent: agent, runner: fake.runner))
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))

        #expect(UserLaunchAgentManager.setEnabled(false, agent: agent, runner: fake.runner))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label) == false)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func setEnabledReturnsFalseWhenLoadFails() throws {
        let (base, _) = try makeTakeoverWorkspace("enable-load-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.enable-load-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo"
        )

        // enable only runs for a currently disabled service.
        let failingEnable = FakeLaunchctl(disabledLabels: [label])
        failingEnable.failEnable(for: label)
        #expect(UserLaunchAgentManager.setEnabled(true, agent: agent, runner: failingEnable.runner) == false)
        #expect(failingEnable.commandCount(firstArgument: "bootstrap") == 0)

        let failingBootstrap = FakeLaunchctl()
        failingBootstrap.failBootstrap(for: plistURL.path)
        #expect(UserLaunchAgentManager.setEnabled(true, agent: agent, runner: failingBootstrap.runner) == false)
        #expect(failingBootstrap.commandCount(firstArgument: "bootstrap") == 1)
        #expect(failingBootstrap.isLoaded(label) == false)
    }

    @Test func setEnabledReturnsFalseWhenUnloadFails() throws {
        let (base, _) = try makeTakeoverWorkspace("enable-unload-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.enable-unload-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo"
        )

        let failingDisable = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        failingDisable.failDisable(for: label)
        #expect(UserLaunchAgentManager.setEnabled(false, agent: agent, runner: failingDisable.runner) == false)
        #expect(failingDisable.commandCount(firstArgument: "bootout") == 0)

        let failingBootout = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        failingBootout.failBootout(for: label)
        #expect(UserLaunchAgentManager.setEnabled(false, agent: agent, runner: failingBootout.runner) == false)
        #expect(failingBootout.commandCount(firstArgument: "bootout") == 2)
        #expect(failingBootout.isLoaded(label))
    }
}
