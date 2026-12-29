import Foundation
import Testing
@testable import ProcKeepCore

private struct CrashRecoveryFixture: Sendable {
    let base: URL
    let paths: XDGPaths
    let appURL: URL
    let openerURL: URL
    let argumentsURL: URL
    let finishedURL: URL

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-crash-recovery-\(UUID().uuidString)", isDirectory: true)
        paths = XDGPaths(
            configDir: base.appendingPathComponent("config", isDirectory: true),
            dataDir: base.appendingPathComponent("data", isDirectory: true),
            stateDir: base.appendingPathComponent("state", isDirectory: true),
            cacheDir: base.appendingPathComponent("cache", isDirectory: true),
            runtimeDir: base.appendingPathComponent("runtime", isDirectory: true)
        )
        appURL = base.appendingPathComponent("Test App.app", isDirectory: true)
        openerURL = base.appendingPathComponent("fake-open.sh", isDirectory: false)
        argumentsURL = base.appendingPathComponent("open-args", isDirectory: false)
        finishedURL = base.appendingPathComponent("open-finished", isDirectory: false)

        try paths.ensureDirectoriesExist()
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        let opener = """
        #!/bin/sh
        printf '%s\n' "$@" > "${0%/*}/open-args"
        : > "${0%/*}/open-finished"
        """
        try opener.write(to: openerURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: openerURL.path)
    }

    var didOpen: Bool {
        FileManager.default.fileExists(atPath: finishedURL.path)
    }

    func recordedArguments() throws -> [String]? {
        guard FileManager.default.fileExists(atPath: argumentsURL.path) else { return nil }
        return try String(contentsOf: argumentsURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
    }
}

private func waitForOpen(
    _ fixture: CrashRecoveryFixture,
    timeout: TimeInterval
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if fixture.didOpen { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return fixture.didOpen
}

private func terminateChild(_ child: Process) {
    guard child.isRunning else { return }
    child.terminate()
    child.waitUntilExit()
}

private func withCrashRecovery(
    _ body: (CrashRecoveryFixture, CrashRecoveryController, Process) async throws -> Void
) async throws {
    let fixture = try CrashRecoveryFixture()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "sleep 0.2"]
    child.standardInput = FileHandle.nullDevice
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    do {
        try child.run()
    } catch {
        try? FileManager.default.removeItem(at: fixture.base)
        throw error
    }

    let appPID = child.processIdentifier
    let controller = CrashRecoveryController(
        paths: fixture.paths,
        appPID: { appPID },
        openExecutableURL: fixture.openerURL
    )
    do {
        try await body(fixture, controller, child)
    } catch {
        controller.setEnabled(false)
        terminateChild(child)
        try? FileManager.default.removeItem(at: fixture.base)
        throw error
    }
    controller.setEnabled(false)
    terminateChild(child)
    try? FileManager.default.removeItem(at: fixture.base)
}

@Suite("CrashRecoveryControllerTests")
struct CrashRecoveryControllerTests {
    @Test func crashReopensAppWithExpectedArguments() async throws {
        try await withCrashRecovery { fixture, controller, _ in
            controller.setEnabled(true, bundlePath: fixture.appURL.path)

            #expect(await waitForOpen(fixture, timeout: 5))
            let recordedArguments = try fixture.recordedArguments()
            let arguments = try #require(recordedArguments)
            #expect(arguments == ["-g", fixture.appURL.path, "--args", "--background"])
        }
    }

    @Test func matchingCleanExitPIDDoesNotReopenApp() async throws {
        try await withCrashRecovery { fixture, controller, child in
            try "\(child.processIdentifier)".write(
                to: controller.cleanExitMarkerURL,
                atomically: true,
                encoding: .utf8
            )
            controller.setEnabled(true, bundlePath: fixture.appURL.path)

            #expect(await waitForOpen(fixture, timeout: 2.5) == false)
        }
    }

    @Test func recentRecoveryStampDoesNotReopenApp() async throws {
        try await withCrashRecovery { fixture, controller, _ in
            let stampURL = fixture.paths.stateDir
                .appendingPathComponent("app-watchdog-stamp", isDirectory: false)
            try "\(Int(Date().timeIntervalSince1970))".write(
                to: stampURL,
                atomically: true,
                encoding: .utf8
            )
            controller.setEnabled(true, bundlePath: fixture.appURL.path)

            #expect(await waitForOpen(fixture, timeout: 2.5) == false)
        }
    }

    @Test func disablingWatchdogPreventsReopen() async throws {
        try await withCrashRecovery { fixture, controller, _ in
            controller.setEnabled(true, bundlePath: fixture.appURL.path)
            controller.setEnabled(false)

            #expect(await waitForOpen(fixture, timeout: 2.5) == false)
        }
    }

    @Test func cleanExitAndStopPreventsReopen() async throws {
        try await withCrashRecovery { fixture, controller, _ in
            controller.setEnabled(true, bundlePath: fixture.appURL.path)
            controller.markCleanExitAndStop()

            #expect(await waitForOpen(fixture, timeout: 2.5) == false)
        }
    }
}
