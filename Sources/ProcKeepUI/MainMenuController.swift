import AppKit
import Foundation
import ProcKeepCore

/// Builds and dynamically refreshes the localized top-level macOS menu bar (`ProcKeep`, `Edit`, `View`, `Window`).
@MainActor
public final class MainMenuController: NSObject, NSMenuDelegate {
    private unowned let appState: AppState
    private weak var delegateHost: AppDelegate?

    private var viewMenu: NSMenu?

    public init(appState: AppState, delegateHost: AppDelegate? = nil) {
        self.appState = appState
        self.delegateHost = delegateHost
        super.init()
    }

    public func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()
        mainMenu.addItem(makeAppMenuItem())
        mainMenu.addItem(makeEditMenuItem())
        mainMenu.addItem(makeViewMenuItem())
        mainMenu.addItem(makeWindowMenuItem())
        return mainMenu
    }

    public func install() {
        let mainMenu = buildMainMenu()
        NSApp.mainMenu = mainMenu
        if let windowSubmenu = mainMenu.items.last?.submenu {
            NSApp.windowsMenu = windowSubmenu
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === viewMenu {
            populateViewMenu(menu)
        }
    }

    // MARK: - Top-Level Menus

    private func makeAppMenuItem() -> NSMenuItem {
        let top = NSMenuItem()
        let menu = NSMenu(title: L("app.name"))
        menu.addItem(makeTargetedItem(title: L("menu.about"), action: #selector(handleAbout), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(makeTargetedItem(title: L("menu.settings"), action: #selector(handleSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(withTitle: L("menu.hideApp"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")

        let hideOthers = NSMenuItem(
            title: L("menu.hideOthers"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(hideOthers)

        menu.addItem(withTitle: L("menu.showAll"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        top.submenu = menu
        return top
    }

    private func makeEditMenuItem() -> NSMenuItem {
        let title = L("menubar.edit")
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.addItem(withTitle: L("menubar.edit.undo"), action: Selector(("undo:")), keyEquivalent: "z")
        menu.addItem(withTitle: L("menubar.edit.redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        menu.addItem(.separator())
        menu.addItem(withTitle: L("menubar.edit.cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: L("menubar.edit.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: L("menubar.edit.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: L("menubar.edit.selectAll"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        top.submenu = menu
        return top
    }

    private func makeViewMenuItem() -> NSMenuItem {
        let title = L("menubar.view")
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.delegate = self
        populateViewMenu(menu)
        viewMenu = menu
        top.submenu = menu
        return top
    }

    private func makeWindowMenuItem() -> NSMenuItem {
        let title = L("menubar.window")
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.addItem(withTitle: L("common.close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: L("menubar.window.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        menu.addItem(withTitle: L("menubar.window.zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(makeTargetedItem(title: L("menubar.window.main"), action: #selector(handleMainWindow), keyEquivalent: "0"))
        menu.addItem(.separator())
        menu.addItem(withTitle: L("menubar.window.bringAllToFront"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        top.submenu = menu
        return top
    }

    // MARK: - Dynamic Submenu Population

    private func populateViewMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let sections: [(SidebarSection, String)] = [
            (.services, "1"),
            (.environment, "2"),
            (.power, "3")
        ]
        for (section, key) in sections {
            let item = makeTargetedItem(
                title: section.title,
                action: #selector(handleSelectSection(_:)),
                keyEquivalent: key
            )
            item.representedObject = section.rawValue
            item.state = appState.selectedSection == section ? .on : .off
            menu.addItem(item)
        }
    }

    private func makeTargetedItem(
        title: String,
        action: Selector,
        keyEquivalent: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func handleAbout() {
        delegateHost?.openAboutWindow()
    }

    @objc private func handleSettings() {
        delegateHost?.openSettingsWindow()
    }

    @objc private func handleMainWindow() {
        delegateHost?.openMainWindow(selecting: nil)
    }

    @objc private func handleSelectSection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let section = SidebarSection(rawValue: raw) else { return }
        delegateHost?.openMainWindow(selecting: section)
    }
}
