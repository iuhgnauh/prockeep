import AppKit
import Foundation
import ProcKeepCore

public enum StatusBarIconState: Equatable, Sendable {
    case idle
    case active(runningCount: Int)
    case clamshellActive
    case failed(failedCount: Int)
}

/// Optional pure-AppKit menu bar status item. When disabled in settings, no `NSStatusItem`
/// is allocated and zero status bar resources are retained.
@MainActor
public final class StatusBarController: NSObject, NSMenuDelegate {
    private unowned let appState: AppState
    private weak var delegateHost: AppDelegate?
    private var statusItem: NSStatusItem?

    public var isInstalled: Bool {
        statusItem != nil
    }

    public init(appState: AppState, delegateHost: AppDelegate? = nil) {
        self.appState = appState
        self.delegateHost = delegateHost
        super.init()
    }

    public static func resolveIconState(
        services: [ServiceItemModel],
        keepAwakeActive: Bool,
        clamshellState: ClamshellState
    ) -> StatusBarIconState {
        let failedCount = services.reduce(into: 0) { count, item in
            if case .failed = item.state { count += 1 }
        }
        if failedCount > 0 {
            return .failed(failedCount: failedCount)
        }
        if clamshellState.shouldDisableSleep || clamshellState == .recoveryPending {
            return .clamshellActive
        }
        let runningCount = services.filter { $0.state.isRunning }.count
        if runningCount > 0 || keepAwakeActive {
            return .active(runningCount: runningCount)
        }
        return .idle
    }

    public func syncVisibilityAndAppearance() {
        let shouldShow = appState.config.general.showMenuBarIcon
        if !shouldShow {
            teardown()
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu()
            menu.delegate = self
            item.menu = menu
            statusItem = item
        }
        updateButtonAppearance()
    }

    public func teardown() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    public func updateButtonAppearance() {
        guard let button = statusItem?.button else { return }
        let iconState = Self.resolveIconState(
            services: appState.services,
            keepAwakeActive: appState.keepAwakeActive,
            clamshellState: appState.clamshellState
        )

        let symbolName: String
        switch iconState {
        case .failed:
            symbolName = "square.stack.3d.up.trianglebadge.exclamationmark"
        case .clamshellActive, .active:
            symbolName = "square.stack.3d.up.fill"
        case .idle:
            symbolName = "square.stack.3d.up"
        }

        let resolvedImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: L("app.name"))
            ?? NSImage(systemSymbolName: "square.stack.3d.up.fill", accessibilityDescription: L("app.name"))
        if let baseImage = resolvedImage {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let configured = baseImage.withSymbolConfiguration(config) ?? baseImage
            configured.isTemplate = true
            button.image = configured
        }
        button.toolTip = statusSummaryLine()
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        populate(menu)
    }

    public func buildMenu() -> NSMenu {
        let menu = NSMenu()
        populate(menu)
        return menu
    }

    private func populate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: statusSummaryLine(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if !appState.pendingNewLaunchAgents.isEmpty {
            menu.addItem(makeActionItem(
                title: "● \(L("topbar.newLaunchAgent"))",
                action: #selector(handleOpenServices)
            ))
        }
        menu.addItem(.separator())

        if appState.services.isEmpty {
            let empty = NSMenuItem(title: L("statusbar.services.empty"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for item in appState.services {
                menu.addItem(makeServiceMenuItem(item))
            }
        }

        menu.addItem(.separator())
        menu.addItem(makeKeepAwakeMenuItem())
        menu.addItem(makeClamshellMenuItem())

        menu.addItem(.separator())
        menu.addItem(makeActionItem(title: L("statusbar.openMain"), action: #selector(handleOpenMain)))
        menu.addItem(makeActionItem(title: L("menu.settings"), action: #selector(handleOpenSettings)))
        menu.addItem(makeActionItem(title: L("menu.about"), action: #selector(handleOpenAbout)))
        menu.addItem(.separator())
        menu.addItem(makeActionItem(title: L("menu.quit"), action: #selector(handleQuit)))
    }

    private func statusSummaryLine() -> String {
        let iconState = Self.resolveIconState(
            services: appState.services,
            keepAwakeActive: appState.keepAwakeActive,
            clamshellState: appState.clamshellState
        )
        let label: String
        switch iconState {
        case .failed:
            label = L("statusbar.status.failed")
        case .active, .clamshellActive:
            label = L("statusbar.status.running")
        case .idle:
            label = L("statusbar.status.idle")
        }
        return "\(L("app.name")) · \(label)"
    }

    private func makeServiceMenuItem(_ service: ServiceItemModel) -> NSMenuItem {
        let prefix: String
        switch service.state {
        case .running: prefix = "● "
        case .failed: prefix = "✕ "
        case .starting, .stopping, .backoff: prefix = "◐ "
        case .stopped: prefix = "○ "
        }
        let item = NSMenuItem(title: prefix + service.spec.name, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if service.state.isRunning {
            let stopItem = makeActionItem(title: L("services.stop"), action: #selector(handleStopService(_:)))
            stopItem.representedObject = service.spec.id
            sub.addItem(stopItem)

            let restartItem = makeActionItem(title: L("services.restart"), action: #selector(handleRestartService(_:)))
            restartItem.representedObject = service.spec.id
            sub.addItem(restartItem)
        } else {
            let startItem = makeActionItem(title: L("services.start"), action: #selector(handleStartService(_:)))
            startItem.representedObject = service.spec.id
            sub.addItem(startItem)
        }
        sub.addItem(.separator())
        let editItem = makeActionItem(title: L("services.inspectAndEdit"), action: #selector(handleEditService(_:)))
        editItem.representedObject = service.spec.id
        sub.addItem(editItem)
        item.submenu = sub
        return item
    }

    private func makeKeepAwakeMenuItem() -> NSMenuItem {
        var title = L("power.awake")
        if !appState.keepAwakeServiceIDs.isEmpty {
            let names = appState.keepAwakeServiceIDs.joined(separator: ", ")
            title += " (\(String(format: L("power.awake.byServices"), names)))"
        }
        let item = makeActionItem(title: title, action: #selector(handleToggleKeepAwake))
        item.state = appState.keepAwakeActive ? .on : .off
        return item
    }

    private func makeClamshellMenuItem() -> NSMenuItem {
        var title = L("power.clamshell")
        switch appState.clamshellState {
        case .activeOnAC:
            title += " (\(L("power.clamshell.status.activeOnAC")))"
        case .activeOnBattery:
            title += " (\(L("power.clamshell.status.activeOnBattery")))"
        case .pausedOnBattery:
            title += " (\(L("power.clamshell.status.pausedBattery")))"
        case .pausedLowBattery:
            title += " (\(L("power.clamshell.status.pausedLowBattery")))"
        case .recoveryPending:
            title += " (\(L("power.clamshell.status.recoveryPending")))"
        case .notAuthorized:
            title += " (\(L("power.clamshell.status.needsAuth")))"
        case .off:
            break
        }
        let item = makeActionItem(title: title, action: #selector(handleToggleClamshell))
        item.state = appState.clamshellState.isEnabled ? .on : .off
        return item
    }

    private func makeActionItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func handleOpenMain() {
        delegateHost?.openMainWindow(selecting: nil)
    }

    @objc private func handleOpenServices() {
        delegateHost?.openMainWindow(selecting: .services)
    }

    @objc private func handleOpenSettings() {
        delegateHost?.openSettingsWindow()
    }

    @objc private func handleOpenAbout() {
        delegateHost?.openAboutWindow()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }

    @objc private func handleToggleKeepAwake() {
        appState.toggleKeepAwake()
        updateButtonAppearance()
    }

    @objc private func handleToggleClamshell() {
        if appState.clamshellState == .notAuthorized {
            delegateHost?.openMainWindow(selecting: .power)
            return
        }
        appState.toggleClamshellAwake()
        updateButtonAppearance()
    }

    @objc private func handleStartService(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Task { await appState.startService(id: id) }
    }

    @objc private func handleStopService(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Task { await appState.stopService(id: id) }
    }

    @objc private func handleRestartService(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Task { await appState.restartService(id: id) }
    }

    @objc private func handleEditService(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let spec = appState.config.daemon(for: id) else { return }
        ServiceEditorWindowPresenter.shared.present(appState: appState, spec: spec)
    }
}
