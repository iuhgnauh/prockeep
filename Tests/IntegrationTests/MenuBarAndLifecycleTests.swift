import AppKit
import Carbon
import Foundation
import SwiftUI
import Testing
@testable import ProcKeepCore
@testable import ProcKeepUI

@MainActor
@Suite("MenuBarAndLifecycleTests", .serialized)
struct MenuBarAndLifecycleTests {
    @Test func activationPolicyRespectsHideDockSettingAndWindowVisibility() {
        #expect(AppDelegate.initialActivationPolicy(launchedInBackground: true, hideDockIconWhenClosed: true) == .accessory)
        #expect(AppDelegate.initialActivationPolicy(launchedInBackground: true, hideDockIconWhenClosed: false) == .regular)
        #expect(AppDelegate.initialActivationPolicy(launchedInBackground: false, hideDockIconWhenClosed: true) == .regular)

        #expect(AppDelegate.resolvedActivationPolicy(
            forcingRegular: false,
            workspaceActivationDepth: 0,
            hasStandardVisible: false,
            hideDockIconWhenClosed: true
        ) == .accessory)
        #expect(AppDelegate.resolvedActivationPolicy(
            forcingRegular: false,
            workspaceActivationDepth: 0,
            hasStandardVisible: true,
            hideDockIconWhenClosed: true
        ) == .regular)
        #expect(AppDelegate.resolvedActivationPolicy(
            forcingRegular: false,
            workspaceActivationDepth: 0,
            hasStandardVisible: false,
            hideDockIconWhenClosed: false
        ) == .regular)
    }

    @Test func mainMenuBuildsLocalizedTopLevelMenusAndBundleLocalizations() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-mainmenu-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let state = AppState(paths: paths, enableWatchers: false)
        let controller = MainMenuController(appState: state)

        Localization.setLanguage("zh-Hans")
        let zhMenu = controller.buildMainMenu()
        let zhTitles = zhMenu.items.compactMap { $0.submenu?.title }
        #expect(zhTitles == ["ProcKeep", "编辑", "视图", "窗口"])

        let appMenu = try #require(zhMenu.items[0].submenu)
        #expect(appMenu.items.contains { $0.title == "设置…" && $0.keyEquivalent == "," })

        let viewMenu = try #require(zhMenu.items[2].submenu)
        #expect(viewMenu.items.contains { $0.title == "后台项目" && $0.keyEquivalent == "1" })
        #expect(viewMenu.items.contains { $0.title == "环境变量" && $0.keyEquivalent == "2" })
        #expect(viewMenu.items.contains { $0.title == "防休眠" && $0.keyEquivalent == "3" })
        #expect(viewMenu.items.count == 3)

        Localization.setLanguage("en")
        let enMenu = controller.buildMainMenu()
        let enTitles = enMenu.items.compactMap { $0.submenu?.title }
        #expect(enTitles == ["ProcKeep", "Edit", "View", "Window"])

        Localization.setLanguage("system")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistData = try Data(contentsOf: repoRoot.appendingPathComponent("Info.plist"))
        let plist = try #require(
            PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        let localizations = try #require(plist["CFBundleLocalizations"] as? [String])
        #expect(localizations.contains("en"))
        #expect(localizations.contains("zh-Hans"))
    }

    @Test func startupLaunchDetectorHandlesLoginItemAppleEventsAndFlags() {
        let base = StartupLaunchInputs(
            arguments: ["/Applications/ProcKeep.app/Contents/MacOS/ProcKeepApp"],
            isAppBundle: true,
            appleEventID: AEEventID(kAEOpenApplication),
            appleEventPropEnum: nil,
            isHiddenLaunch: false,
            parentPID: 1,
            isLoginItemEnabled: false,
            currentLoginSessionID: "sess-1",
            previousLoginSessionID: "sess-1",
            secondsSinceConsoleLogin: 600
        )
        #expect(StartupLaunchDetector.evaluate(base) == false)

        var loginEvent = base
        loginEvent.appleEventPropEnum = OSType(keyAELaunchedAsLogInItem)
        #expect(StartupLaunchDetector.evaluate(loginEvent) == true)

        var serviceEvent = base
        serviceEvent.appleEventPropEnum = OSType(keyAELaunchedAsServiceItem)
        #expect(StartupLaunchDetector.evaluate(serviceEvent) == true)

        var bgArg = base
        bgArg.arguments.append("--background")
        #expect(StartupLaunchDetector.evaluate(bgArg) == true)

        var silentArg = base
        silentArg.arguments.append("--silent")
        #expect(StartupLaunchDetector.evaluate(silentArg) == true)

        var hidden = base
        hidden.isHiddenLaunch = true
        #expect(StartupLaunchDetector.evaluate(hidden) == true)

        var launchdSpawn = base
        launchdSpawn.appleEventID = nil
        launchdSpawn.parentPID = 1
        #expect(StartupLaunchDetector.evaluate(launchdSpawn) == true)

        var terminalSpawn = base
        terminalSpawn.appleEventID = nil
        terminalSpawn.parentPID = 4242
        #expect(StartupLaunchDetector.evaluate(terminalSpawn) == false)
    }

    @Test func startupLaunchDetectorHandlesNewLoginSessionFallback() {
        var inputs = StartupLaunchInputs(
            arguments: ["/Applications/ProcKeep.app/Contents/MacOS/ProcKeepApp"],
            isAppBundle: true,
            appleEventID: AEEventID(kAEOpenApplication),
            appleEventPropEnum: nil,
            isHiddenLaunch: false,
            parentPID: 1,
            isLoginItemEnabled: true,
            currentLoginSessionID: "sess-2",
            previousLoginSessionID: "sess-1",
            secondsSinceConsoleLogin: 15
        )
        #expect(StartupLaunchDetector.evaluate(inputs) == true)

        inputs.arguments.append("--foreground")
        #expect(StartupLaunchDetector.evaluate(inputs) == false)
        inputs.arguments.removeLast()

        inputs.previousLoginSessionID = "sess-2"
        #expect(StartupLaunchDetector.evaluate(inputs) == false)

        inputs.previousLoginSessionID = nil
        inputs.secondsSinceConsoleLogin = 45
        #expect(StartupLaunchDetector.evaluate(inputs) == true)

        inputs.secondsSinceConsoleLogin = 3600
        #expect(StartupLaunchDetector.evaluate(inputs) == false)

        inputs.previousLoginSessionID = "sess-1"
        inputs.isLoginItemEnabled = false
        #expect(StartupLaunchDetector.evaluate(inputs) == false)
    }

    @Test func evaluateCurrentLaunchRecordsLoginSessionIntoLedger() {
        var ledger = StateLedger()
        let result = StartupLaunchDetector.evaluateCurrentLaunch(
            ledger: &ledger,
            isLoginItemEnabled: false
        )
        #expect(result == false)
        if let expectedSession = StartupLaunchDetector.currentLoginSessionID() {
            #expect(ledger.ui.lastLoginSessionID == expectedSession)
        }
    }

    @Test func reopenPolicyDoesNotOpenMainWindowWhenAboutOrSuppressed() {
        #expect(AppDelegate.shouldOpenMainWindowOnReopen(
            hasVisibleWindows: false,
            isSuppressingReopen: true,
            hasOtherVisibleStandardWindow: false,
            mainWindowExists: false,
            mainWindowVisible: false,
            mainWindowMiniaturized: false,
            mainWindowOnActiveSpace: false
        ) == false)

        #expect(AppDelegate.shouldOpenMainWindowOnReopen(
            hasVisibleWindows: true,
            isSuppressingReopen: false,
            hasOtherVisibleStandardWindow: true,
            mainWindowExists: false,
            mainWindowVisible: false,
            mainWindowMiniaturized: false,
            mainWindowOnActiveSpace: false
        ) == false)

        #expect(AppDelegate.shouldOpenMainWindowOnReopen(
            hasVisibleWindows: false,
            isSuppressingReopen: false,
            hasOtherVisibleStandardWindow: false,
            mainWindowExists: false,
            mainWindowVisible: false,
            mainWindowMiniaturized: false,
            mainWindowOnActiveSpace: false
        ) == true)

        #expect(AppDelegate.shouldOpenMainWindowOnReopen(
            hasVisibleWindows: true,
            isSuppressingReopen: false,
            hasOtherVisibleStandardWindow: false,
            mainWindowExists: true,
            mainWindowVisible: true,
            mainWindowMiniaturized: true,
            mainWindowOnActiveSpace: true
        ) == true)
    }

    @Test func standardWindowCollectionBehaviorIsolatesDesktopSpaces() throws {
        let primary = AppDelegate.standardWindowCollectionBehavior(isPrimary: true)
        #expect(primary.contains(.managed))
        #expect(primary.contains(.participatesInCycle))
        #expect(primary.contains(.primary))
        #expect(!primary.contains(.canJoinAllSpaces))
        #expect(!primary.contains(.fullScreenAuxiliary))
        #expect(!primary.contains(.canJoinAllApplications))
        #expect(!primary.contains(.moveToActiveSpace))
        #expect(!primary.contains(.transient))
        #expect(!primary.contains(.stationary))

        let auxiliary = AppDelegate.standardWindowCollectionBehavior(isPrimary: false)
        #expect(auxiliary.contains(.managed))
        #expect(auxiliary.contains(.participatesInCycle))
        #expect(auxiliary.contains(.auxiliary))
        #expect(!auxiliary.contains(.canJoinAllSpaces))
        #expect(!auxiliary.contains(.fullScreenAuxiliary))
        #expect(!auxiliary.contains(.transient))
        #expect(!auxiliary.contains(.stationary))

        #expect(AppDelegate.initialActivationPolicy(launchedInBackground: false) == .regular)
        #expect(AppDelegate.initialActivationPolicy(launchedInBackground: true) == .accessory)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let plistData = try Data(contentsOf: repoRoot.appendingPathComponent("Info.plist"))
        let plist = try #require(
            PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        #expect((plist["LSUIElement"] as? Bool) != true)
    }

    @Test func aboutDiagnosticsSummaryIncludesFullNameAndVersion() {
        let summary = AppDelegate.aboutDiagnosticsSummary()
        #expect(summary.contains("ProcKeep (macOS Service & Runtime Manager)"))
        #expect(summary.contains(AppDelegate.aboutVersionString()))
    }

    @Test func startupServicesRespectAlwaysRestoreAndManualPolicies() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-startup-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        var cfg = AppConfig()
        cfg.daemons = [
            DaemonSpec(id: "always-svc", name: "Always", executable: "/bin/sleep", arguments: ["300"], restartPolicy: .never, startupPolicy: .always),
            DaemonSpec(id: "restore-on", name: "RestoreOn", executable: "/bin/sleep", arguments: ["300"], restartPolicy: .never, startupPolicy: .restore),
            DaemonSpec(id: "restore-off", name: "RestoreOff", executable: "/bin/sleep", arguments: ["300"], restartPolicy: .never, startupPolicy: .restore),
            DaemonSpec(id: "manual-svc", name: "Manual", executable: "/bin/sleep", arguments: ["300"], restartPolicy: .never, startupPolicy: .manual)
        ]
        try cfg.save(to: paths.configFile)

        var ledger = StateLedger()
        ledger.setServiceDesiredRunning("restore-on", running: true)
        ledger.setServiceDesiredRunning("manual-svc", running: true)
        try ledger.save(to: paths.stateFile)

        let state = AppState(paths: paths, enableWatchers: false)
        await state.startStartupServices()

        let alwaysState = state.supervisor.state(for: "always-svc")
        #expect(alwaysState.isRunning == true, "always-svc ended in \(alwaysState) after the startup pass")
        let restoreState = state.supervisor.state(for: "restore-on")
        #expect(restoreState.isRunning == true, "restore-on ended in \(restoreState) after the startup pass")
        #expect(state.supervisor.state(for: "restore-off").isRunning == false)
        #expect(state.supervisor.state(for: "manual-svc").isRunning == false)

        await state.stopService(id: "restore-on")
        #expect(state.ledger.isServiceDesiredRunning("restore-on") == false)
        await state.stopAllServices()
    }

    @Test func recoveryStartWithoutDaemonSpecDoesNotStayInBackoff() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-recovery-missing-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let id = "vanishing-service"
        var config = AppConfig()
        config.daemons = [DaemonSpec(
            id: id, name: "Vanishing", executable: "/bin/sleep", arguments: ["30"], restartPolicy: .onFailure
        )]
        try config.save(to: paths.configFile)
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager())
        let generation = state.supervisor.generation(for: id)
        try #require(state.supervisor.transitionState(
            for: id, expectedGeneration: generation, if: { $0 == .stopped },
            to: .backoff(attempt: 1, nextRetryAt: Date(), lastExitStatus: 1, lastLogLine: nil)
        ))

        try AppConfig.mutate(at: paths.configFile) { $0.daemons.removeAll() }
        #expect(state.config.daemon(for: id) != nil)
        try await AppDelegate.makeRecoveryStartService(appState: state)(id, generation)
        #expect(state.supervisor.state(for: id) == .stopped)
    }

    @Test func menuRebuildOnlyTriggersOnLanguageChangeAndPollingIsOffWhenIdle() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-lifecycle-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let state = AppState(paths: paths, enableWatchers: true)
        defer { state.setHealthPollingEnabled(false) }

        #expect(state.isHealthPollingActive == false)

        var rebuildCount = 0
        state.onMenusNeedRebuild = { rebuildCount += 1 }

        state.refreshServices()
        state.reloadFromDisk()
        #expect(rebuildCount == 0)

        state.setHealthPollingEnabled(true)
        #expect(state.isHealthPollingActive == true)
        state.setHealthPollingEnabled(false)
        #expect(state.isHealthPollingActive == false)

        state.setLanguage("en")
        #expect(rebuildCount == 1)

        try AppConfig.mutate(at: paths.configFile) { $0.general.language = "zh-Hans" }
        state.reloadFromDisk()
        #expect(rebuildCount == 2)

        Localization.setLanguage("system")
    }

    @Test func procKeepWindowResignsTextFocusOnlyWhenClickingOutsideEditableInputs() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let editableField = NSTextField(string: "https://example.com")
        editableField.isEditable = true
        let staticLabel = NSTextField(labelWithString: "Executable Path")
        let button = NSButton(title: "Test", target: nil, action: nil)
        let editor = NSTextView()
        editor.isEditable = true
        let editorChild = NSView()
        editor.addSubview(editorChild)

        container.addSubview(editableField)
        container.addSubview(staticLabel)
        container.addSubview(button)
        container.addSubview(editor)

        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: container) == true)
        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: staticLabel) == true)
        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: button) == true)
        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: nil) == true)

        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: editor) == false)
        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: editorChild) == false)
        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: editor, hitView: editableField) == false)

        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: button, hitView: container) == false)
        #expect(ProcKeepWindow.shouldResignTextInputFocus(firstResponder: nil, hitView: container) == false)
    }

    @Test func clamshellPauseOnBatteryFailureRecordsErrorAndRevertsConfig() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-appstate-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        final class FailingPmsetSystem: ClamshellSystemProviding, @unchecked Sendable {
            final class Token: ClamshellObserverToken, @unchecked Sendable { func invalidate() {} }
            let sudoersFilePath = "/private/etc/sudoers.d/prockeep-clamshell-tester"
            func currentUsername() -> String { "tester" }
            func isSudoersAuthorized() -> Bool { true }
            func currentPowerInfo() -> ClamshellPowerInfo { ClamshellPowerInfo(source: .battery, batteryPercent: 80) }
            func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)? { Token() }
            func runCommand(executable: String, arguments: [String], extraEnvironment: [String: String]) -> ClamshellCommandResult {
                if executable == ClamshellManager.pmsetPath && arguments == ["-g"] {
                    return ClamshellCommandResult(exitStatus: 0, output: " SleepDisabled\t\t0\n")
                }
                return ClamshellCommandResult(exitStatus: 1, output: "sudo: a password is required")
            }
            func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult {
                ClamshellCommandResult(exitStatus: 1, output: "denied")
            }
        }

        final class StubWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
            private let lock = NSLock()
            private var pid: Int32?

            var activePID: Int32? { lock.withLock { pid } }
            func start() -> Int32? {
                lock.withLock {
                    pid = 99999
                    return pid
                }
            }
            func stop() { lock.withLock { pid = nil } }
        }

        final class ManualRetryScheduler: ClamshellRetryScheduling {
            func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) {}
            func cancel() {}
        }

        let manager = ClamshellManager(
            system: FailingPmsetSystem(),
            watchdog: StubWatchdog(),
            retryScheduler: ManualRetryScheduler()
        )
        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: manager)

        #expect(state.setClamshellAwake(true) == true)
        #expect(state.clamshellState == .pausedOnBattery)

        let ok = await state.setClamshellPauseOnBattery(false)
        #expect(ok == false)
        #expect(state.lastError?.contains("password") == true)
        #expect(state.config.clamshell.pauseOnBattery == true)
        #expect(AppConfig.load(from: paths.configFile).clamshell.pauseOnBattery == true)
        #expect(state.clamshellState == .recoveryPending)
    }

    @Test func idleMemoryTrimFiresAndCancelsWhenReopened() async throws {
        let previousShared = AppDelegate.shared
        let delegate = AppDelegate()
        defer {
            delegate.cancelIdleMemoryTrim()
            AppDelegate.shared = previousShared
        }

        delegate.scheduleIdleMemoryTrim(delay: .milliseconds(60))
        #expect(delegate.hasPendingIdleMemoryTrim == true)
        delegate.cancelIdleMemoryTrim()
        #expect(delegate.hasPendingIdleMemoryTrim == false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(delegate.idleMemoryTrimCount == 0)

        delegate.scheduleIdleMemoryTrim(delay: .milliseconds(25))
        #expect(delegate.hasPendingIdleMemoryTrim == true)
        try await Task.sleep(for: .milliseconds(90))
        #expect(delegate.hasPendingIdleMemoryTrim == false)
        #expect(delegate.idleMemoryTrimCount == 1)
    }

    @Test func statusBarControllerRespectsSettingAndResolvesIconAndMenu() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("prockeep-statusbar-\(UUID().uuidString)", isDirectory: true)
        let paths = XDGPaths(
            configDir: base.appendingPathComponent("cfg"),
            dataDir: base.appendingPathComponent("data"),
            stateDir: base.appendingPathComponent("state"),
            cacheDir: base.appendingPathComponent("cache"),
            runtimeDir: base.appendingPathComponent("run")
        )
        try paths.ensureDirectoriesExist()
        defer { try? FileManager.default.removeItem(at: base) }

        let state = AppState(paths: paths, enableWatchers: false, clamshellManager: makeTestClamshellManager())
        let controller = StatusBarController(appState: state)
        defer { controller.teardown() }

        #expect(state.config.general.showMenuBarIcon == false)
        controller.syncVisibilityAndAppearance()
        #expect(controller.isInstalled == false)

        state.setShowMenuBarIcon(true)
        controller.syncVisibilityAndAppearance()
        #expect(controller.isInstalled == true)

        let runningSpec = DaemonSpec(id: "ollama", name: "Ollama", executable: "/bin/sleep", preventSleep: true)
        let runningItem = ServiceItemModel(spec: runningSpec, state: .running(pid: 100, startedAt: Date(), startTimeSec: 1), portListening: nil)
        let failedItem = ServiceItemModel(spec: runningSpec, state: .failed(ServiceError(exitStatus: 1, message: "err")), portListening: nil)

        #expect(StatusBarController.resolveIconState(services: [], keepAwakeActive: false, clamshellState: .off) == .idle)
        #expect(StatusBarController.resolveIconState(services: [runningItem], keepAwakeActive: false, clamshellState: .off) == .active(runningCount: 1))
        #expect(StatusBarController.resolveIconState(services: [runningItem], keepAwakeActive: true, clamshellState: .activeOnAC) == .clamshellActive)
        #expect(StatusBarController.resolveIconState(services: [failedItem], keepAwakeActive: true, clamshellState: .activeOnAC) == .failed(failedCount: 1))

        Localization.setLanguage("en")
        state.services = [runningItem]
        state.keepAwakeActive = true
        state.keepAwakeServiceIDs = ["ollama"]
        let menu = controller.buildMenu()
        let titles = menu.items.map(\.title)
        #expect(titles.contains { $0 == "ProcKeep · Running" })
        #expect(!titles.contains { $0.contains("1/1") })
        #expect(titles.contains { $0.contains("Ollama") })
        #expect(titles.contains { $0.contains("Keep Awake") && $0.contains("ollama") })
        #expect(titles.contains { $0 == "Open ProcKeep" })
        #expect(titles.contains { $0 == "About ProcKeep" })
        Localization.setLanguage("system")

        state.setShowMenuBarIcon(false)
        controller.syncVisibilityAndAppearance()
        #expect(controller.isInstalled == false)
    }

    @Test @MainActor func mainWindowEnforcesMinimumSizeAcrossRunLoopLayout() async {
        let minContent = AppDelegate.minMainContentSize
        let hosting = NSHostingController(
            rootView: Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        hosting.sizingOptions = []

        let window = ProcKeepWindow(
            contentRect: NSRect(origin: .zero, size: AppDelegate.defaultMainContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        window.enforcedMinContentSize = minContent
        window.setContentSize(AppDelegate.defaultMainContentSize)
        window.layoutIfNeeded()
        defer {
            window.contentViewController = nil
            window.close()
        }

        try? await Task.sleep(for: .milliseconds(120))

        #expect(window.contentMinSize.width >= minContent.width)
        #expect(window.contentMinSize.height >= minContent.height)
        #expect(window.minSize.width >= minContent.width)
        #expect(window.minSize.height >= minContent.height)
    }

    @Test func releaseVersionComparatorHandlesSemver() {
        #expect(GitHubReleaseChecker.isNewerVersion("v0.0.2", than: "0.0.1") == true)
        #expect(GitHubReleaseChecker.isNewerVersion("0.1.0", than: "0.0.9") == true)
        #expect(GitHubReleaseChecker.isNewerVersion("1.0.0", than: "0.9.9") == true)
        #expect(GitHubReleaseChecker.isNewerVersion("v0.0.1", than: "0.0.1") == false)
        #expect(GitHubReleaseChecker.isNewerVersion("0.0.1", than: "0.0.2") == false)
        #expect(GitHubReleaseChecker.isNewerVersion("invalid", than: "0.0.1") == false)
    }
}
