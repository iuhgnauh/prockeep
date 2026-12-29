import AppKit
import Carbon
import ProcKeepCore

@MainActor
public final class GlobalHotKey {
    nonisolated(unsafe) private var ref: EventHotKeyRef?
    private let id: UInt32
    public let registrationStatus: OSStatus

    public var isRegistered: Bool {
        registrationStatus == noErr && ref != nil
    }

    private static var actions: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var handlerInstalled = false

    public init(keyCode: Int, carbonModifiers: Int, action: @escaping () -> Void) {
        if !Self.handlerInstalled {
            var spec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            InstallEventHandler(
                GetEventDispatcherTarget(),
                { _, event, _ in
                    var pressed = EventHotKeyID()
                    GetEventParameter(
                        event,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &pressed
                    )
                    let targetID = pressed.id
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            GlobalHotKey.actions[targetID]?()
                        }
                    } else {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                GlobalHotKey.actions[targetID]?()
                            }
                        }
                    }
                    return noErr
                },
                1,
                &spec,
                nil,
                nil
            )
            Self.handlerInstalled = true
        }

        id = Self.nextID
        Self.nextID += 1
        let hotKeyID = EventHotKeyID(signature: OSType(0x5052_4B50), id: id) // "PRKP"
        var outRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(keyCode),
            UInt32(carbonModifiers),
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &outRef
        )
        self.ref = outRef
        self.registrationStatus = status
        if status == noErr, outRef != nil {
            Self.actions[id] = action
        }
    }

    public convenience init?(config: ShortcutConfig, action: @escaping () -> Void) {
        guard let keyCode = config.keyCode, config.modifiers != 0 else { return nil }
        var carbon = 0
        if (config.modifiers & ShortcutConfig.commandFlag) != 0 { carbon |= cmdKey }
        if (config.modifiers & ShortcutConfig.controlFlag) != 0 { carbon |= controlKey }
        if (config.modifiers & ShortcutConfig.optionFlag) != 0 { carbon |= optionKey }
        if (config.modifiers & ShortcutConfig.shiftFlag) != 0 { carbon |= shiftKey }
        self.init(keyCode: Int(keyCode), carbonModifiers: carbon, action: action)
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        let currentID = id
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                Self.actions[currentID] = nil
            }
        } else {
            DispatchQueue.main.async {
                Self.actions[currentID] = nil
            }
        }
    }
}

@MainActor
public final class QuickToastHUD {
    private static var currentWindow: NSPanel?
    private static var dismissTask: Task<Void, Never>?

    public static func show(_ message: String, duration: TimeInterval = 1.6) {
        dismissTask?.cancel()
        currentWindow?.close()

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.sizeToFit()

        let padW: CGFloat = 28
        let padH: CGFloat = 16
        let size = NSSize(width: label.frame.width + padW, height: label.frame.height + padH)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isRestorable = false

        let container = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        container.material = .hudWindow
        container.blendingMode = .withinWindow
        container.state = .active
        container.appearance = NSAppearance(named: .darkAqua)
        container.wantsLayer = true
        container.layer?.cornerRadius = size.height / 2
        container.layer?.masksToBounds = true

        label.frame.origin = NSPoint(x: padW / 2, y: padH / 2)
        container.addSubview(label)
        panel.contentView = container

        if let vf = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: (vf.midX - size.width / 2).rounded(), y: vf.minY + 90))
        }
        panel.orderFrontRegardless()
        currentWindow = panel

        dismissTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            panel.close()
            if currentWindow === panel { currentWindow = nil }
        }
    }
}
