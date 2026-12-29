import Foundation
import Testing
@testable import ProcKeepCore

// State-machine regressions for launchd readback, enable/disable toggles and
// the plist-level Disabled flag fallback used by removal.

@Suite("LaunchAgentStateReadbackTests")
struct LaunchAgentStateReadbackTests {
    @Test func readbackReportsUnreadablePlistDisabledFlag() throws {
        let (base, _) = try makeTakeoverWorkspace("readback-unreadable-flag")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.readback-unreadable"
        let plistURL = agentsDir.appendingPathComponent(label + ".plist")
        try Data("definitely not a property list".utf8).write(to: plistURL)
        let fake = FakeLaunchctl()

        let failures = LaunchdStateReadback.failures(
            for: [
                LaunchdStateExpectation(
                    label: label,
                    plistPath: plistURL.path,
                    wasLoaded: false,
                    wasEnabled: true
                )
            ],
            domain: FakeLaunchctl.defaultDomain,
            runner: fake.runner
        )

        #expect(failures.count == 1)
        let failure = try #require(failures.first)
        #expect(failure.label == label)
        #expect(failure.failure.contains("readback"))
        #expect(failure.failure.contains(plistURL.path))
    }
}

@Suite("LaunchAgentEnableToggleStateTests")
struct LaunchAgentEnableToggleStateTests {
    private func makeFixture(
        _ name: String
    ) throws -> (base: URL, label: String, plistURL: URL, agent: UserLaunchAgentItem) {
        let (base, _) = try makeTakeoverWorkspace(name)
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example." + name
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo"
        )
        return (base, label, plistURL, agent)
    }

    @Test func disableOfUnloadedServiceSkipsBootout() throws {
        let fixture = try makeFixture("disable-unloaded")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let fake = FakeLaunchctl()

        #expect(UserLaunchAgentManager.setEnabled(false, agent: fixture.agent, runner: fake.runner))

        #expect(fake.isLoaded(fixture.label) == false)
        #expect(fake.isEnabled(fixture.label) == false)
        #expect(fake.commandCount(firstArgument: "disable") == 1)
        #expect(fake.commandCount(firstArgument: "bootout") == 0)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func enableOfLoadedDisabledServiceSkipsBootstrap() throws {
        let fixture = try makeFixture("enable-loaded-disabled")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let fake = FakeLaunchctl(
            loadedLabels: [fixture.label], loadedPaths: [fixture.label: fixture.plistURL.path],
            disabledLabels: [fixture.label]
        )

        #expect(UserLaunchAgentManager.setEnabled(true, agent: fixture.agent, runner: fake.runner))

        #expect(fake.isLoaded(fixture.label))
        #expect(fake.isEnabled(fixture.label))
        #expect(fake.commandCount(firstArgument: "enable") == 1)
        #expect(fake.commandCount(firstArgument: "bootstrap") == 0)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func disableRollsBackEnableWhenBootoutFails() throws {
        let fixture = try makeFixture("disable-bootout-fail")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let fake = FakeLaunchctl(loadedLabels: [fixture.label], loadedPaths: [fixture.label: fixture.plistURL.path])
        fake.failBootout(for: fixture.label)

        #expect(UserLaunchAgentManager.setEnabled(false, agent: fixture.agent, runner: fake.runner) == false)

        #expect(fake.isLoaded(fixture.label))
        #expect(fake.isEnabled(fixture.label))
        #expect(fake.commandCount(firstArgument: "bootout") == 2)
        #expect(fake.commandCount(firstArgument: "enable") == 1)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func queryFailureReturnsFalseWithoutMutations() throws {
        let fixture = try makeFixture("state-query-fail")
        defer { try? FileManager.default.removeItem(at: fixture.base) }

        let disabledQueryFailure = FakeLaunchctl()
        disabledQueryFailure.failDisabledQuery(status: 9)
        let disabledResult = UserLaunchAgentManager.setEnabled(
            true,
            agent: fixture.agent,
            runner: disabledQueryFailure.runner
        )
        #expect(disabledResult == false)
        #expect(disabledQueryFailure.commandCount(firstArgument: "enable") == 0)
        #expect(disabledQueryFailure.commandCount(firstArgument: "bootstrap") == 0)
        #expect(disabledQueryFailure.commandCount(firstArgument: "disable") == 0)
        #expect(disabledQueryFailure.commandCount(firstArgument: "bootout") == 0)

        let loadedQueryFailure = FakeLaunchctl(loadedLabels: [fixture.label], loadedPaths: [fixture.label: fixture.plistURL.path])
        loadedQueryFailure.failLoadedQuery(status: 11)
        let loadedResult = UserLaunchAgentManager.setEnabled(
            false,
            agent: fixture.agent,
            runner: loadedQueryFailure.runner
        )
        #expect(loadedResult == false)
        #expect(loadedQueryFailure.commandCount(firstArgument: "enable") == 0)
        #expect(loadedQueryFailure.commandCount(firstArgument: "bootstrap") == 0)
        #expect(loadedQueryFailure.commandCount(firstArgument: "disable") == 0)
        #expect(loadedQueryFailure.commandCount(firstArgument: "bootout") == 0)
    }

    @Test func enableRollsBackDisableWhenBootstrapFails() throws {
        let fixture = try makeFixture("enable-bootstrap-fail")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let fake = FakeLaunchctl(disabledLabels: [fixture.label])
        fake.failBootstrap(for: fixture.plistURL.path)

        #expect(UserLaunchAgentManager.setEnabled(true, agent: fixture.agent, runner: fake.runner) == false)

        #expect(fake.isLoaded(fixture.label) == false)
        #expect(fake.isEnabled(fixture.label) == false)
        #expect(fake.commandCount(firstArgument: "enable") == 1)
        #expect(fake.commandCount(firstArgument: "disable") == 1)
        #expect(fake.commandCount(firstArgument: "bootstrap") == 1)
        assertCommandsStayInGuiDomain(fake)
    }
}

@Suite("LaunchAgentRemovalPlistFlagFallbackTests")
struct LaunchAgentRemovalPlistFlagFallbackTests {
    @Test func trashFailureKeepsEnabledStateWhenPlistHasNoDisabledKey() throws {
        let (base, _) = try makeTakeoverWorkspace("removal-no-disabled-key")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.removal-no-disabled-key"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = UserLaunchAgentItem(
            label: label,
            plistPath: plistURL.path,
            executable: "/bin/echo",
            isDisabled: true,
            isLoaded: true
        )
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        // A loaded service with no explicit disabled override falls back to the plist flag.
        fake.omitFromDisabledOutput(label)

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
    }
}
