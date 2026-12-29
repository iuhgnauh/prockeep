import AppKit
import ProcKeepCore
import SwiftUI

@MainActor
public final class ServiceEditorWindowPresenter: NSObject, NSWindowDelegate {
    public static let shared = ServiceEditorWindowPresenter()

    static let minContentSize = NSSize(width: 540, height: 500)
    static let editDefaultSize = NSSize(width: 580, height: 556)
    static let addDefaultSize = NSSize(width: 580, height: 644)

    public var isVisible: Bool {
        controller?.window?.isVisible == true
    }

    private var controller: NSWindowController?

    public func present(appState: AppState, spec: DaemonSpec? = nil) {
        controller?.close()

        let defaultSize = spec == nil ? Self.addDefaultSize : Self.editDefaultSize
        let root = ServiceEditorSheet(initialSpec: spec, onClose: { [weak self] in
            self?.close()
        })
        .environmentObject(appState)
        .frame(maxWidth: .infinity, maxHeight: .infinity)

        let hosting = NSHostingController(rootView: root)
        hosting.sizingOptions = []

        let window = ProcKeepWindow(
            contentRect: NSRect(origin: .zero, size: defaultSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = spec == nil ? L("editor.title.add") : L("editor.title.edit")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = SurgeTheme.canvasNSColor
        window.contentViewController = hosting
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        window.enforcedMinContentSize = Self.minContentSize
        window.setContentSize(defaultSize)
        window.center()

        controller = NSWindowController(window: window)
        AppDelegate.shared?.updateActivationPolicy(forcingRegular: true)
        AppDelegate.shared?.appState.applyAppearance()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let minSize = sender.minSize
        return NSSize(width: max(minSize.width, frameSize.width), height: max(minSize.height, frameSize.height))
    }

    public func close() {
        controller?.close()
        controller = nil
        AppDelegate.shared?.updateActivationPolicy()
    }

    public func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        controller = nil
        AppDelegate.shared?.updateActivationPolicy(excluding: closing)
    }
}
