import AppKit
import Foundation
import Testing
@testable import ProcKeepCore


/// In-memory clamshell system for AppState integration tests.
///
/// `AppState` refreshes the clamshell status during initialization, which
/// otherwise runs `pmset -g` and reads the host's power source. The double
/// keeps tests independent from the real machine state and spawns nothing.
final class TestClamshellSystem: ClamshellSystemProviding, @unchecked Sendable {
    final class Token: ClamshellObserverToken, @unchecked Sendable {
        func invalidate() {}
    }

    let sudoersFilePath = "/private/etc/sudoers.d/prockeep-clamshell-tests"
    var authorized = false
    var powerInfo = ClamshellPowerInfo(source: .ac)

    func currentUsername() -> String { "tester" }

    func isSudoersAuthorized() -> Bool { authorized }

    func currentPowerInfo() -> ClamshellPowerInfo { powerInfo }

    func startPowerObserver(
        _ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void
    ) -> (any ClamshellObserverToken)? { Token() }

    func runCommand(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String]
    ) -> ClamshellCommandResult {
        ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t0\n")
    }

    func runPrivilegedOperation(
        _ operation: ClamshellPrivilegedOperation,
        prompt: String
    ) -> ClamshellCommandResult {
        ClamshellCommandResult(exitStatus: 1, output: "denied")
    }
}

final class TestClamshellWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
    var activePID: Int32? { nil }
    func start() -> Int32? { nil }
    func stop() {}
}

/// Returns a clamshell manager backed only by in-memory doubles.
func makeTestClamshellManager() -> ClamshellManager {
    ClamshellManager(system: TestClamshellSystem(), watchdog: TestClamshellWatchdog())
}

@MainActor
@Suite("TestRunnerEnvironmentTests")
struct TestRunnerEnvironmentTests {
    @Test func runnerDoesNotAppearInDock() {
        #expect(NSApp.activationPolicy() == .accessory)
    }

    @Test func runnerUsesIsolatedXDGDirectories() {
        let configHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? ""
        #expect(configHome.contains("prockeep-tests-"))
        #expect(XDGPaths.shared.configDir.path.hasPrefix(configHome))
    }

    @Test func helpFlagPrintsUsageWithoutStartingATestRun() throws {
        let executable = try #require(Bundle.main.executableURL)
        // Under a non-ProcKeepTestRunner host this child invocation would not exercise the runner.
        guard executable.lastPathComponent == "ProcKeepTestRunner" else { return }

        let process = Process()
        process.executableURL = executable
        // The filter matches nothing, so a regression that ignores --help cannot recurse into this suite.
        process.arguments = ["--help", "--filter", "ProcKeepHelpProbeNeverMatches"]
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        process.waitUntilExit()

        let output = String(
            decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        #expect(process.terminationStatus == 0)
        #expect(output.contains("Usage: ProcKeepTestRunner"))
        #expect(!output.contains("Test run started"))
    }
}