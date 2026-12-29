import AppKit
import ProcKeepCore
import SwiftUI

public final class ShortcutRecorderControl: NSControl {
    public var shortcut: ShortcutConfig = ShortcutConfig() {
        didSet { needsDisplay = true }
    }

    public var onShortcutChanged: ((ShortcutConfig) -> Void)?

    private var isRecording = false
    private var activeModifiers: UInt = 0

    public override var acceptsFirstResponder: Bool { true }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: 132, height: 28)
    }

    public override func becomeFirstResponder() -> Bool {
        isRecording = true
        activeModifiers = 0
        needsDisplay = true
        return true
    }

    public override func resignFirstResponder() -> Bool {
        isRecording = false
        activeModifiers = 0
        needsDisplay = true
        return true
    }

    public override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        if window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        } else {
            _ = window?.makeFirstResponder(self)
        }
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isRecording {
            capture(event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if isRecording {
            capture(event)
        } else if event.keyCode == 49 || event.keyCode == 36 {
            _ = window?.makeFirstResponder(self)
        } else {
            super.keyDown(with: event)
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        if isRecording {
            activeModifiers = Self.extractModifiers(event.modifierFlags)
            needsDisplay = true
        } else {
            super.flagsChanged(with: event)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        isRecording = false
        activeModifiers = 0
        window?.makeFirstResponder(nil)
        needsDisplay = true
    }

    private func capture(_ event: NSEvent) {
        if event.keyCode == 53 { // Esc cancels recording
            cancelOperation(nil)
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Backspace clears
            let cleared = ShortcutConfig()
            shortcut = cleared
            isRecording = false
            activeModifiers = 0
            window?.makeFirstResponder(nil)
            onShortcutChanged?(cleared)
            return
        }

        let mods = Self.extractModifiers(event.modifierFlags)
        guard mods != 0 else {
            NSSound.beep()
            return
        }

        let next = ShortcutConfig(keyCode: event.keyCode, modifiers: mods)
        shortcut = next
        isRecording = false
        activeModifiers = 0
        window?.makeFirstResponder(nil)
        onShortcutChanged?(next)
    }

    private static func extractModifiers(_ flags: NSEvent.ModifierFlags) -> UInt {
        var mask: UInt = 0
        if flags.contains(.shift) { mask |= ShortcutConfig.shiftFlag }
        if flags.contains(.control) { mask |= ShortcutConfig.controlFlag }
        if flags.contains(.option) { mask |= ShortcutConfig.optionFlag }
        if flags.contains(.command) { mask |= ShortcutConfig.commandFlag }
        return mask
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = bounds.insetBy(dx: 0.75, dy: 0.75)
        let path = NSBezierPath(roundedRect: inset, xRadius: 7, yRadius: 7)

        if isRecording {
            SurgeTheme.cyanNSColor.withAlphaComponent(0.16).setFill()
            path.fill()
            SurgeTheme.cyanNSColor.setStroke()
            path.lineWidth = 1.25
            path.stroke()

            let prompt = activeModifiers != 0
                ? modifierPreview(activeModifiers) + "…"
                : L("settings.shortcut.prompt")
            drawCentered(prompt, in: inset, color: SurgeTheme.cyanNSColor)
        } else {
            SurgeTheme.softButtonFillNSColor.setFill()
            path.fill()
            SurgeTheme.softButtonBorderNSColor.setStroke()
            path.lineWidth = 0.75
            path.stroke()

            let text = shortcut.displayString.isEmpty ? L("settings.shortcut.prompt") : shortcut.displayString
            drawCentered(text, in: inset, color: shortcut.displayString.isEmpty ? .secondaryLabelColor : .labelColor)
        }
    }

    private func modifierPreview(_ mask: UInt) -> String {
        var s = ""
        if (mask & ShortcutConfig.controlFlag) != 0 { s += "⌃" }
        if (mask & ShortcutConfig.optionFlag) != 0 { s += "⌥" }
        if (mask & ShortcutConfig.shiftFlag) != 0 { s += "⇧" }
        if (mask & ShortcutConfig.commandFlag) != 0 { s += "⌘" }
        return s
    }

    private func drawCentered(_ text: String, in rect: NSRect, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let sz = str.size()
        let drawRect = NSRect(x: rect.minX, y: rect.minY + (rect.height - sz.height) / 2, width: rect.width, height: sz.height)
        str.draw(in: drawRect)
    }
}

public struct ShortcutRecorderRow: View {
    public let title: String
    public let shortcut: ShortcutConfig
    public var warningText: String? = nil
    public let onChange: (ShortcutConfig) -> Void

    public var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                if let warningText, !warningText.isEmpty {
                    Text(warningText)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            if shortcut.isConfigured {
                Button(L("settings.shortcut.clear")) {
                    onChange(ShortcutConfig())
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            ShortcutRecorderRepresentable(shortcut: shortcut, onChange: onChange)
                .frame(width: 148, height: 26)
        }
    }
}

private struct ShortcutRecorderRepresentable: NSViewRepresentable {
    let shortcut: ShortcutConfig
    let onChange: (ShortcutConfig) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderControl {
        let ctrl = ShortcutRecorderControl()
        ctrl.shortcut = shortcut
        ctrl.onShortcutChanged = onChange
        return ctrl
    }

    func updateNSView(_ nsView: ShortcutRecorderControl, context: Context) {
        nsView.shortcut = shortcut
        nsView.onShortcutChanged = onChange
        nsView.needsDisplay = true
    }
}
