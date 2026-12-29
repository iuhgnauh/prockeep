import AppKit
import Carbon
import Darwin
import ProcKeepCore
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    public static weak var shared: AppDelegate?

    public private(set) var appState: AppState!
    public private(set) var mainMenuController: MainMenuController!
    public private(set) var statusBarController: StatusBarController!

    private var rpcServer: RPCServer?
    private var dispatcher: CommandDispatcher?
    private var mainWindowController: NSWindowController?
    private var settingsWindow: NSWindow?
    private var aboutWindow: NSWindow?
    private var hotKeys: [GlobalHotKey] = []
    private var backgroundActivity: NSObjectProtocol?
    private var workspaceActivationDepth = 0
    private var suppressReopenUntil: TimeInterval = 0
    private var presentationGeneration: Int = 0
    private var idleMemoryTrimTask: Task<Void, Never>?
    internal private(set) var idleMemoryTrimCount = 0

    static let defaultIdleMemoryTrimDelay: Duration = .seconds(1)
    static let defaultMainContentSize = NSSize(width: 900, height: 600)
    static let minMainContentSize = NSSize(width: 840, height: 540)
    static let maxMainContentSize = NSSize(width: 1400, height: 940)

    public override init() {
        super.init()
        AppDelegate.shared = self
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Global hotkey dispatch and background service supervision"
        )
        let state = AppState()
        self.appState = state

        let canStartManagedServices: Bool
        do {
            try LaunchAgentImporter.recoverPendingTakeover(paths: state.paths)
            canStartManagedServices = true
        } catch {
            canStartManagedServices = false
            state.lastError = error.localizedDescription
            NSLog("ProcKeep: %@", error.localizedDescription)
        }

        state.syncCLIBinaryIfNeeded()
        state.syncLaunchAtLoginOnLaunch()
        let launchedInBackground = Self.performStartupLedgerTransaction(state: state)
        if Self.initialActivationPolicy(
            launchedInBackground: launchedInBackground,
            hideDockIconWhenClosed: state.config.general.hideDockIconWhenClosed
        ) == .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
        state.refreshAllState()

        if canStartManagedServices {
            let configPath = state.paths.configFile
            state.recoveryCoordinator.start(
                supervisor: state.supervisor,
                daemonProvider: { id in AppConfig.load(from: configPath).daemon(for: id) },
                startService: Self.makeRecoveryStartService(appState: state)
            )
        }

        state.crashRecovery.setEnabled(state.config.services.crashRecoveryWatchdog)

        self.mainMenuController = MainMenuController(appState: state, delegateHost: self)
        self.statusBarController = StatusBarController(appState: state, delegateHost: self)
        updateActivationPolicy(forcingRegular: !launchedInBackground)

        state.onMenusNeedRebuild = { [weak self] in
            self?.mainMenuController.install()
            self?.statusBarController.syncVisibilityAndAppearance()
            if let settingsWindow = self?.settingsWindow, settingsWindow.isVisible {
                settingsWindow.title = L("settings.title")
            }
            if let aboutWindow = self?.aboutWindow, aboutWindow.isVisible {
                aboutWindow.title = L("menu.about")
            }
        }
        state.onHotKeysNeedReload = { [weak self] in
            self?.reloadHotKeys()
        }
        state.onActivationPolicyNeedsUpdate = { [weak self] in
            self?.updateActivationPolicy()
        }
        state.onStatusBarNeedsUpdate = { [weak self] in
            self?.statusBarController.syncVisibilityAndAppearance()
        }

        mainMenuController.install()
        statusBarController.syncVisibilityAndAppearance()
        LaunchAgentNotifier.shared.configureIfAvailable { [weak self] in
            self?.openMainWindow(selecting: .services)
        }
        setupRPC()
        reloadHotKeys()

        Task {
            let startupEnv = state.envConfig
            if !startupEnv.enabledDictionary().isEmpty {
                state.syncEnvToLaunchctl()
            }
            if canStartManagedServices {
                await state.startStartupServices()
            }
            state.syncKeepAwakeForServices()
            statusBarController.syncVisibilityAndAppearance()
            if !launchedInBackground {
                openMainWindow(selecting: nil)
            }
        }
    }

    static func performStartupLedgerTransaction(state: AppState) -> Bool {
        var launchedInBackground = false
        do {
            state.ledger = try StateLedger.mutate(at: state.paths.stateFile) { ledger in
                launchedInBackground = StartupLaunchDetector.evaluateCurrentLaunch(
                    ledger: &ledger,
                    isLoginItemEnabled: state.isSystemLoginItemEnabled
                )
                state.supervisor.adoptRunningProcesses(daemons: state.config.daemons, ledger: &ledger)
                state.supervisor.adoptKeepAwake(ledger: &ledger)
                try? state.supervisor.restoreKeepAwakeIfNeeded(daemons: state.config.daemons, ledger: &ledger)
                state.clamshellManager.cleanupStaleStateOnLaunch(ledger: &ledger)
                state.clamshellManager.restoreDesiredStateOnLaunch(
                    pauseOnBattery: state.config.clamshell.pauseOnBattery,
                    autoOffMinutes: state.config.clamshell.autoOffMinutes,
                    ledger: &ledger
                )
            }
        } catch {
            state.lastError = error.localizedDescription
            return false
        }
        return launchedInBackground
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let mainWindow = mainWindowController?.window
        let isSuppressingReopen = workspaceActivationDepth > 0 || ProcessInfo.processInfo.systemUptime < suppressReopenUntil
        let shouldOpenMain = Self.shouldOpenMainWindowOnReopen(
            hasVisibleWindows: flag,
            isSuppressingReopen: isSuppressingReopen,
            hasOtherVisibleStandardWindow: hasVisibleStandardWindow(excluding: mainWindow),
            mainWindowExists: mainWindow != nil,
            mainWindowVisible: mainWindow?.isVisible == true,
            mainWindowMiniaturized: mainWindow?.isMiniaturized == true,
            mainWindowOnActiveSpace: mainWindow?.isOnActiveSpace == true
        )
        if shouldOpenMain {
            openMainWindow(selecting: nil, fromReopen: true)
        }
        return true
    }

    static func makeRecoveryStartService(
        appState state: AppState
    ) -> @Sendable (String, UInt64) async throws -> Void {
        { [weak state] id, generation in
            guard let state else { return }
            try await state.recoverService(id: id, generation: generation)
        }
    }

    static func shouldOpenMainWindowOnReopen(
        hasVisibleWindows: Bool,
        isSuppressingReopen: Bool,
        hasOtherVisibleStandardWindow: Bool,
        mainWindowExists: Bool,
        mainWindowVisible: Bool,
        mainWindowMiniaturized: Bool,
        mainWindowOnActiveSpace: Bool
    ) -> Bool {
        if isSuppressingReopen || hasOtherVisibleStandardWindow {
            return false
        }
        return !hasVisibleWindows
            || !mainWindowExists
            || !mainWindowVisible
            || mainWindowMiniaturized
            || !mainWindowOnActiveSpace
    }

    public func applicationWillTerminate(_ notification: Notification) {
        cancelIdleMemoryTrim()
        appState?.setHealthPollingEnabled(false)
        appState?.shutdownClamshellAwake()
        appState?.crashRecovery.markCleanExitAndStop()
        appState?.recoveryCoordinator.stop()
        statusBarController?.teardown()
        rpcServer?.stop()
    }

    public func relaunchApp() {
        let appURL = Bundle.main.bundleURL
        let escapedPath = appURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = "sleep 0.35 && /usr/bin/open -n '\(escapedPath)' --args --foreground"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try? process.run()
        NSApp.terminate(nil)
    }

    // MARK: - Window & Activation Policy Management

    public func openMainWindow(selecting section: SidebarSection?, fromReopen: Bool = false) {
        cancelIdleMemoryTrim()
        appState.refreshKeepAwakeStatus()
        appState.refreshClamshellStatus()
        appState.setHealthPollingEnabled(true)
        if let section {
            appState.selectedSection = section
            appState.mutateLedger { $0.ui.selectedSidebar = section.rawValue }
        }

        if let existing = mainWindowController?.window {
            let minWindowSize = Self.minMainContentSize
            let maxWindowSize = Self.maxMainContentSize
            if !existing.styleMask.contains(.fullScreen) {
                (existing as? ProcKeepWindow)?.enforcedMinContentSize = minWindowSize
                existing.contentMinSize = minWindowSize
                existing.contentMaxSize = maxWindowSize
                existing.minSize = existing.frameRect(forContentRect: NSRect(origin: .zero, size: minWindowSize)).size
                existing.maxSize = existing.frameRect(forContentRect: NSRect(origin: .zero, size: maxWindowSize)).size
            }
            existing.level = .normal
            existing.collectionBehavior = Self.standardWindowCollectionBehavior(isPrimary: true)
            appState.applyAppearance()
            presentStandardWindow(existing, fromReopen: fromReopen)
            return
        }

        let defaultSize = Self.defaultMainContentSize
        let minContentSize = Self.minMainContentSize
        let maxContentSize = Self.maxMainContentSize
        let savedWidth = appState.ledger.ui.windowWidth ?? Double(defaultSize.width)
        let savedHeight = appState.ledger.ui.windowHeight ?? Double(defaultSize.height)
        let clampedWidth = min(Double(maxContentSize.width), max(Double(minContentSize.width), savedWidth))
        let clampedHeight = min(Double(maxContentSize.height), max(Double(minContentSize.height), savedHeight))

        let rootView = MainView()
            .environmentObject(appState)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []

        let window = ProcKeepWindow(
            contentRect: NSRect(x: 0, y: 0, width: clampedWidth, height: clampedHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("app.name")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = SurgeTheme.canvasNSColor
        window.contentViewController = hosting
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        window.enforcedMinContentSize = minContentSize
        window.contentMaxSize = maxContentSize
        window.maxSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: maxContentSize)).size
        window.setContentSize(NSSize(width: clampedWidth, height: clampedHeight))
        window.center()

        let controller = NSWindowController(window: window)
        mainWindowController = controller

        window.level = .normal
        window.collectionBehavior = Self.standardWindowCollectionBehavior(isPrimary: true)
        appState.applyAppearance()
        presentStandardWindow(window, fromReopen: fromReopen)
    }

    public func openSettingsWindow() {
        cancelIdleMemoryTrim()
        let window: NSWindow
        if let existing = settingsWindow {
            window = existing
        } else {
            let minContentSize = NSSize(width: 520, height: 480)
            let defaultSize = NSSize(width: 560, height: 620)
            let rootView = SettingsView()
                .environmentObject(appState)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            let hosting = NSHostingController(rootView: rootView)
            hosting.sizingOptions = []

            let created = ProcKeepWindow(
                contentRect: NSRect(origin: .zero, size: defaultSize),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isMovableByWindowBackground = true
            created.backgroundColor = SurgeTheme.canvasNSColor
            created.contentViewController = hosting
            created.isReleasedWhenClosed = false
            created.isRestorable = false
            created.delegate = self
            created.enforcedMinContentSize = minContentSize
            created.setContentSize(defaultSize)
            created.center()
            settingsWindow = created
            window = created
        }
        window.title = L("settings.title")
        window.level = .normal
        window.collectionBehavior = Self.standardWindowCollectionBehavior(isPrimary: false)
        appState.applyAppearance()
        presentStandardWindow(window)
    }

    public func openAboutWindow() {
        cancelIdleMemoryTrim()
        let window: NSWindow
        if let existing = aboutWindow {
            window = existing
        } else {
            let size = NSSize(width: 380, height: 394)
            let hosting = NSHostingController(rootView: AboutWindowView().environmentObject(appState))
            hosting.sizingOptions = []

            let created = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.isMovableByWindowBackground = true
            created.backgroundColor = SurgeTheme.canvasNSColor
            created.contentViewController = hosting
            created.isReleasedWhenClosed = false
            created.isRestorable = false
            created.delegate = self
            created.setContentSize(size)
            created.center()
            aboutWindow = created
            window = created
        }
        window.title = L("menu.about")
        window.level = .normal
        window.collectionBehavior = Self.standardWindowCollectionBehavior(isPrimary: false)
        appState.applyAppearance()
        presentStandardWindow(window)
    }

    static func aboutVersionString(bundle: Bundle = .main) -> String {
        let info = bundle.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? AppIdentity.version
        let build = (info?["CFBundleVersion"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "1"
        return "\(short) (\(build))"
    }

    static func aboutDiagnosticsSummary(bundle: Bundle = .main) -> String {
        "ProcKeep (macOS Service & Runtime Manager) \(aboutVersionString(bundle: bundle)) | \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    static func initialActivationPolicy(
        launchedInBackground: Bool,
        hideDockIconWhenClosed: Bool = true
    ) -> NSApplication.ActivationPolicy {
        (launchedInBackground && hideDockIconWhenClosed) ? .accessory : .regular
    }

    static func standardWindowCollectionBehavior(isPrimary: Bool) -> NSWindow.CollectionBehavior {
        [.managed, .participatesInCycle, isPrimary ? .primary : .auxiliary]
    }

    private func presentStandardWindow(_ window: NSWindow, fromReopen: Bool = false) {
        cancelIdleMemoryTrim()
        presentationGeneration &+= 1
        let gen = presentationGeneration

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        let wasAccessory = NSApp.activationPolicy() != .regular
        updateActivationPolicy(forcingRegular: true)

        if NSApp.isActive && !wasAccessory {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let shouldOpenWorkspace = !fromReopen && Bundle.main.bundleURL.pathExtension == "app"
        if shouldOpenWorkspace || wasAccessory {
            if shouldOpenWorkspace {
                workspaceActivationDepth += 1
                suppressReopenUntil = ProcessInfo.processInfo.systemUptime + 2.0
            }
            Task { @MainActor [weak self, weak window] in
                if wasAccessory {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                if shouldOpenWorkspace {
                    if let self, let window, self.presentationGeneration == gen {
                        window.makeKeyAndOrderFront(nil)
                    }
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    config.addsToRecentItems = false
                    _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
                    if let self {
                        self.workspaceActivationDepth = max(0, self.workspaceActivationDepth - 1)
                        self.suppressReopenUntil = ProcessInfo.processInfo.systemUptime + 0.5
                    }
                }
                guard let self, let window, self.presentationGeneration == gen else { return }
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
            }
        } else {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func hasVisibleStandardWindow(excluding: NSWindow? = nil) -> Bool {
        let standardWindows: [NSWindow?] = [
            mainWindowController?.window,
            settingsWindow,
            aboutWindow
        ]
        return standardWindows.contains { win in
            guard let win, win !== excluding else { return false }
            return win.isVisible
        } || ServiceEditorWindowPresenter.shared.isVisible
    }

    static func resolvedActivationPolicy(
        forcingRegular: Bool,
        workspaceActivationDepth: Int,
        hasStandardVisible: Bool,
        hideDockIconWhenClosed: Bool
    ) -> NSApplication.ActivationPolicy {
        (forcingRegular || workspaceActivationDepth > 0 || hasStandardVisible || !hideDockIconWhenClosed)
            ? .regular
            : .accessory
    }

    public func updateActivationPolicy(forcingRegular: Bool = false, excluding: NSWindow? = nil) {
        let hasStandardVisible = hasVisibleStandardWindow(excluding: excluding)

        let desired = Self.resolvedActivationPolicy(
            forcingRegular: forcingRegular,
            workspaceActivationDepth: workspaceActivationDepth,
            hasStandardVisible: hasStandardVisible,
            hideDockIconWhenClosed: appState.config.general.hideDockIconWhenClosed
        )
        if NSApp.activationPolicy() != desired {
            NSApp.setActivationPolicy(desired)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing === mainWindowController?.window {
            if let closing {
                let contentSize = closing.contentRect(forFrameRect: closing.frame).size
                let sidebar = appState.selectedSection.rawValue
                if contentSize.width >= Self.minMainContentSize.width && contentSize.height >= Self.minMainContentSize.height {
                    appState.mutateLedger { ledger in
                        ledger.ui.windowWidth = Double(contentSize.width)
                        ledger.ui.windowHeight = Double(contentSize.height)
                        ledger.ui.selectedSidebar = sidebar
                    }
                }
            }
            appState.setHealthPollingEnabled(false)
            closing?.delegate = nil
            mainWindowController = nil
            DispatchQueue.main.async { [weak closing] in
                closing?.contentViewController = nil
            }
        } else if closing === settingsWindow {
            closing?.delegate = nil
            settingsWindow = nil
            DispatchQueue.main.async { [weak closing] in
                closing?.contentViewController = nil
            }
        } else if closing === aboutWindow {
            closing?.delegate = nil
            aboutWindow = nil
            DispatchQueue.main.async { [weak closing] in
                closing?.contentViewController = nil
            }
        }
        updateActivationPolicy(excluding: closing)
        if !hasVisibleStandardWindow(excluding: closing) {
            scheduleIdleMemoryTrim()
        }
    }

    var hasPendingIdleMemoryTrim: Bool {
        idleMemoryTrimTask != nil
    }

    func scheduleIdleMemoryTrim(delay: Duration = defaultIdleMemoryTrimDelay) {
        cancelIdleMemoryTrim()
        idleMemoryTrimTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.hasVisibleStandardWindow() else {
                return
            }
            self.idleMemoryTrimTask = nil
            self.idleMemoryTrimCount &+= 1
            Self.performIdleMemoryTrim()
        }
    }

    func cancelIdleMemoryTrim() {
        idleMemoryTrimTask?.cancel()
        idleMemoryTrimTask = nil
    }

    static func performIdleMemoryTrim() {
        _ = malloc_zone_pressure_relief(nil, 0)
    }

    public func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard (sender === mainWindowController?.window || sender === settingsWindow),
              !sender.styleMask.contains(.fullScreen) else {
            return frameSize
        }
        let minSize = sender.minSize
        let maxSize = sender.maxSize
        return NSSize(
            width: min(maxSize.width, max(minSize.width, frameSize.width)),
            height: min(maxSize.height, max(minSize.height, frameSize.height))
        )
    }

    public func windowDidResize(_ notification: Notification) {
        guard let win = notification.object as? NSWindow,
              win === mainWindowController?.window else { return }
        let contentSize = win.contentRect(forFrameRect: win.frame).size
        if contentSize.width >= Self.minMainContentSize.width && contentSize.height >= Self.minMainContentSize.height {
            appState.ledger.ui.windowWidth = Double(contentSize.width)
            appState.ledger.ui.windowHeight = Double(contentSize.height)
        }
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        guard let win = notification.object as? NSWindow,
              win === mainWindowController?.window else { return }
        win.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        guard let win = notification.object as? NSWindow,
              win === mainWindowController?.window else { return }
        let minContent = Self.minMainContentSize
        let maxContent = Self.maxMainContentSize
        (win as? ProcKeepWindow)?.enforcedMinContentSize = minContent
        win.minSize = win.frameRect(forContentRect: NSRect(origin: .zero, size: minContent)).size
        win.maxSize = win.frameRect(forContentRect: NSRect(origin: .zero, size: maxContent)).size
    }

    // MARK: - Shortcuts & RPC

    private func reloadHotKeys() {
        hotKeys.removeAll()
        let shortcuts = appState.config.shortcuts
        var statuses: [String: Bool] = [:]

        func register(_ id: String, config: ShortcutConfig, action: @escaping () -> Void) {
            guard config.isConfigured else { return }
            if let hk = GlobalHotKey(config: config, action: action) {
                statuses[id] = hk.isRegistered
                if hk.isRegistered {
                    hotKeys.append(hk)
                }
            }
        }

        register("keepAwakeToggle", config: shortcuts.keepAwakeToggle) { [weak self] in
            guard let self else { return }
            self.appState.toggleKeepAwake()
            QuickToastHUD.show(
                self.appState.manualKeepAwakeEnabled ? L("power.toast.awakeOn") : L("power.toast.awakeOff")
            )
        }
        register("clamshellToggle", config: shortcuts.clamshellToggle) { [weak self] in
            guard let self else { return }
            if self.appState.clamshellState == .notAuthorized {
                QuickToastHUD.show(L("power.toast.clamshellNeedsAuth"))
                return
            }
            self.appState.toggleClamshellAwake()
            switch self.appState.clamshellState {
            case .activeOnAC:
                QuickToastHUD.show(L("power.toast.clamshellOnAC"))
            case .activeOnBattery:
                QuickToastHUD.show(L("power.toast.clamshellOnBattery"))
            case .pausedOnBattery:
                QuickToastHUD.show(L("power.toast.clamshellPausedBattery"))
            case .pausedLowBattery:
                QuickToastHUD.show(L("power.toast.clamshellPausedLowBattery"))
            case .recoveryPending:
                QuickToastHUD.show(self.appState.lastError ?? L("power.toast.clamshellRecoveryPending"))
            case .off:
                QuickToastHUD.show(L("power.toast.clamshellOff"))
            case .notAuthorized:
                QuickToastHUD.show(L("power.toast.clamshellNeedsAuth"))
            }
        }
        appState.hotKeyStatuses = statuses
    }

    private func setupRPC() {
        let state = appState!
        let hooks = CommandHooks(
            onOpenUI: { [weak self] sectionName in
                await MainActor.run {
                    if sectionName == "settings" {
                        self?.openSettingsWindow()
                    } else {
                        let section = sectionName.flatMap { SidebarSection(rawValue: $0) }
                        self?.openMainWindow(selecting: section)
                    }
                }
            },
            onQuit: {
                await MainActor.run { NSApp.terminate(nil) }
            },
            onReloadConfig: { [weak state] in
                await MainActor.run { state?.reloadFromDisk() }
            },
            onKeepAwakeChanged: { [weak state] _ in
                await MainActor.run {
                    guard let state else { return }
                    state.ledger = StateLedger.load(from: state.paths.stateFile)
                    state.refreshKeepAwakeStatus()
                    state.onStatusBarNeedsUpdate?()
                }
            },
            onClamshellChanged: { [weak state] snapshot in
                await MainActor.run {
                    guard let state else { return }
                    state.ledger = StateLedger.load(from: state.paths.stateFile)
                    state.clamshellState = snapshot.state
                    state.clamshellPowerSource = snapshot.powerSource
                    state.clamshellBatteryPercent = snapshot.batteryPercent
                    state.clamshellAutoOffAt = snapshot.autoOffAt
                    state.lastError = snapshot.lastError
                    state.onStatusBarNeedsUpdate?()
                }
            },
            onWillReset: { [weak state] in
                await MainActor.run {
                    state?.crashRecovery.markCleanExitAndStop()
                }
            },
            onSetLaunchAtLogin: { [weak state] enabled in
                guard let state else {
                    throw RPCError(code: RPCErrorCode.internalError, message: "ProcKeep app state is unavailable")
                }
                return try await MainActor.run {
                    try state.setLaunchAtLogin(enabled)
                }
            },
            onClamshellConfigReload: { [weak state] in
                await MainActor.run {
                    state?.reloadFromDisk(applyClamshellPolicy: false)
                }
            }
        )

        let dispatcher = CommandDispatcher(
            paths: state.paths,
            supervisor: state.supervisor,
            clamshellManager: state.clamshellManager,
            hooks: hooks
        )
        self.dispatcher = dispatcher

        let server = RPCServer(socketURL: state.paths.rpcSocketURL) { request in
            await dispatcher.dispatch(request)
        }
        try? server.start()
        self.rpcServer = server
    }
}
