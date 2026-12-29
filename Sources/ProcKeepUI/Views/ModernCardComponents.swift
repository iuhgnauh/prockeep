import AppKit
import Combine
import SwiftUI

/// Surge-inspired soft neutral adaptive color system (Light, Dark, and System modes).
public enum SurgeTheme {
    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        }
    }

    /// Airy cool mist in Light mode; calm luminous smoky slate in Dark mode (never harsh pitch-black).
    public static let canvasNSColor = dynamic(
        light: NSColor(srgbRed: 0.910, green: 0.918, blue: 0.933, alpha: 1),
        dark: NSColor(srgbRed: 0.212, green: 0.220, blue: 0.243, alpha: 1)
    )
    /// Soft frosted white cards in Light; subtly deeper matte slate tiles in Dark.
    public static let cardNSColor = dynamic(
        light: NSColor(srgbRed: 0.961, green: 0.965, blue: 0.973, alpha: 0.92),
        dark: NSColor(srgbRed: 0.165, green: 0.173, blue: 0.192, alpha: 0.94)
    )
    public static let cardBorderNSColor = dynamic(
        light: NSColor.white.withAlphaComponent(0.65),
        dark: NSColor.white.withAlphaComponent(0.055)
    )
    public static let cardShadowNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.05),
        dark: NSColor.black.withAlphaComponent(0.18)
    )
    public static let sidebarSelectionNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.065),
        dark: NSColor.white.withAlphaComponent(0.115)
    )
    public static let pillTrackNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.055),
        dark: NSColor.white.withAlphaComponent(0.08)
    )
    public static let pillSelectedNSColor = dynamic(
        light: NSColor(srgbRed: 0.545, green: 0.561, blue: 0.596, alpha: 1),
        dark: NSColor(srgbRed: 0.541, green: 0.553, blue: 0.584, alpha: 1)
    )
    public static let pillSelectedTextNSColor = dynamic(
        light: NSColor.white,
        dark: NSColor(srgbRed: 0.118, green: 0.125, blue: 0.145, alpha: 1)
    )
    public static let softButtonFillNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.045),
        dark: NSColor.white.withAlphaComponent(0.075)
    )
    public static let softButtonBorderNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.09),
        dark: NSColor.white.withAlphaComponent(0.12)
    )
    public static let hairlineNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.065),
        dark: NSColor.white.withAlphaComponent(0.07)
    )
    public static let rowHoverNSColor = dynamic(
        light: NSColor.black.withAlphaComponent(0.03),
        dark: NSColor.white.withAlphaComponent(0.04)
    )
    public static let greenNSColor = dynamic(
        light: NSColor(srgbRed: 0.196, green: 0.745, blue: 0.345, alpha: 1),
        dark: NSColor(srgbRed: 0.255, green: 0.808, blue: 0.420, alpha: 1)
    )
    public static let amberNSColor = dynamic(
        light: NSColor(srgbRed: 0.855, green: 0.490, blue: 0.043, alpha: 1),
        dark: NSColor(srgbRed: 1.000, green: 0.651, blue: 0.145, alpha: 1)
    )
    public static let redNSColor = dynamic(
        light: NSColor(srgbRed: 0.863, green: 0.196, blue: 0.196, alpha: 1),
        dark: NSColor(srgbRed: 1.000, green: 0.369, blue: 0.341, alpha: 1)
    )
    public static let cyanNSColor = dynamic(
        light: NSColor(srgbRed: 0.180, green: 0.569, blue: 0.863, alpha: 1),
        dark: NSColor(srgbRed: 0.353, green: 0.784, blue: 0.980, alpha: 1)
    )

    public static let canvas = Color(nsColor: canvasNSColor)
    public static let card = Color(nsColor: cardNSColor)
    public static let cardBorder = Color(nsColor: cardBorderNSColor)
    public static let cardShadow = Color(nsColor: cardShadowNSColor)
    public static let sidebarSelection = Color(nsColor: sidebarSelectionNSColor)
    public static let pillTrack = Color(nsColor: pillTrackNSColor)
    public static let pillSelected = Color(nsColor: pillSelectedNSColor)
    public static let pillSelectedText = Color(nsColor: pillSelectedTextNSColor)
    public static let softButtonFill = Color(nsColor: softButtonFillNSColor)
    public static let softButtonBorder = Color(nsColor: softButtonBorderNSColor)
    public static let hairline = Color(nsColor: hairlineNSColor)
    public static let rowHover = Color(nsColor: rowHoverNSColor)
    public static let green = Color(nsColor: greenNSColor)
    public static let amber = Color(nsColor: amberNSColor)
    public static let red = Color(nsColor: redNSColor)
    public static let cyan = Color(nsColor: cyanNSColor)
    public static let mutedDot = Color.secondary.opacity(0.45)
}

/// Native vibrant translucent sidebar backdrop matching Surge for Mac.
public struct SurgeSidebarBackdrop: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Signature Surge soft rounded modular card without heavy borders.
public struct SurgeCard<Content: View>: View {
    private let padding: CGFloat
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 12, padding: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.padding = padding
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SurgeTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SurgeTheme.cardBorder, lineWidth: 0.75)
        )
        .shadow(color: SurgeTheme.cardShadow, radius: 7, y: 2)
    }
}

/// Surge-style card header with subtle uppercase-style title on left and optional trailing control.
public struct SurgeCardHeader<Accessory: View>: View {
    public let title: String
    public let count: Int?
    private let accessory: Accessory

    public init(_ title: String, count: Int? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.count = count
        self.accessory = accessory()
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.4)
            if let count {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(SurgeTheme.pillTrack, in: Capsule())
            }
            Spacer(minLength: 8)
            accessory
        }
    }
}

public extension SurgeCardHeader where Accessory == EmptyView {
    init(_ title: String, count: Int? = nil) {
        self.init(title, count: count, accessory: { EmptyView() })
    }
}

/// Surge 4-column summary metric strip directly beneath the page title.
public struct SurgeMetricItem: Identifiable {
    public let id: String
    public let label: String
    public let value: String
    public let valueColor: Color?

    public init(id: String, label: String, value: String, valueColor: Color? = nil) {
        self.id = id
        self.label = label
        self.value = value
        self.valueColor = valueColor
    }
}

public struct SurgeMetaStrip: View {
    public let items: [SurgeMetricItem]

    public init(_ items: [SurgeMetricItem]) {
        self.items = items
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 24) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .tracking(0.4)
                    Text(item.value)
                        .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(item.valueColor ?? .primary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                }
                .frame(minWidth: 88, alignment: .leading)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Interactive top-bar capsule pill (mirrors Surge's `[ ● System Proxy ]` and `[ ● Enhanced Mode ]`).
public struct SurgeStatusTogglePill: View {
    public let title: String
    public let dotColor: Color
    public let isInteractive: Bool
    public let action: () -> Void

    public init(title: String, dotColor: Color, isInteractive: Bool = true, action: @escaping () -> Void = {}) {
        self.title = title
        self.dotColor = dotColor
        self.isInteractive = isInteractive
        self.action = action
    }

    public var body: some View {
        Group {
            if isInteractive {
                Button(action: action) { pillLabel }
                    .buttonStyle(.plain)
            } else {
                pillLabel
            }
        }
    }

    private var pillLabel: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.88))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(SurgeTheme.pillTrack, in: Capsule())
        .contentShape(Capsule())
    }
}

/// Surge's soft neutral segmented control (mirrors Surge's `[ ALL | PROXY ONLY ]` and `[ TODAY | MONTH ]`).
public struct SurgeSegmentedOption<Value: Hashable>: Identifiable {
    public let id: Value
    public let title: String

    public init(value: Value, title: String) {
        self.id = value
        self.title = title
    }
}

public struct SurgeSegmentedPill<Value: Hashable>: View {
    public let options: [SurgeSegmentedOption<Value>]
    @Binding public var selection: Value

    public init(options: [SurgeSegmentedOption<Value>], selection: Binding<Value>) {
        self.options = options
        self._selection = selection
    }

    public var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = selection == option.id
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = option.id
                    }
                } label: {
                    Text(option.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? SurgeTheme.pillSelectedText : Color.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selected ? SurgeTheme.pillSelected : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(SurgeTheme.pillTrack, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Crisp, compact tactile pill switch matching Surge's understated emerald/neutral aesthetic.
public struct SurgeToggle: View {
    @Binding public var isOn: Bool
    public var disabled: Bool = false

    public init(isOn: Binding<Bool>, disabled: Bool = false) {
        self._isOn = isOn
        self.disabled = disabled
    }

    public var body: some View {
        Button {
            guard !disabled else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? SurgeTheme.green : SurgeTheme.pillTrack)
                    .frame(width: 34, height: 19)
                    .overlay(
                        Capsule()
                            .strokeBorder(isOn ? Color.clear : SurgeTheme.softButtonBorder, lineWidth: 0.75)
                    )
                Circle()
                    .fill(Color.white)
                    .frame(width: 15, height: 15)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, y: 0.75)
                    .padding(.horizontal, 2)
            }
            .opacity(disabled ? 0.5 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

/// Soft neutral Surge-style rounded action button (mirrors `Diagnostics` in Surge Mac).
public struct SurgeButton: View {
    public let title: String
    public let systemImage: String?
    public let tint: Color?
    public let disabled: Bool
    public let action: () -> Void

    public init(
        _ title: String,
        systemImage: String? = nil,
        tint: Color? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.disabled = disabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(tint ?? .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                (tint?.opacity(0.14) ?? SurgeTheme.softButtonFill),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(tint?.opacity(0.28) ?? SurgeTheme.softButtonBorder, lineWidth: 0.75)
            )
            .opacity(disabled ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

public struct SurgeIconButton: View {
    public let systemImage: String
    public let helpText: String
    public let disabled: Bool
    public let action: () -> Void

    public init(systemImage: String, help: String = "", disabled: Bool = false, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.helpText = help
        self.disabled = disabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 24)
                .background(SurgeTheme.softButtonFill, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        .strokeBorder(SurgeTheme.softButtonBorder, lineWidth: 0.75)
                )
                .opacity(disabled ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(helpText)
    }
}

public struct SurgeToggleRow: View {
    public let title: String
    public let subtitle: String?
    public let info: String?
    @Binding public var isOn: Bool

    public init(_ title: String, subtitle: String? = nil, info: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self.info = info
        self._isOn = isOn
    }

    public var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .textSelection(.enabled)
                    if let info, !info.isEmpty {
                        SurgeInfoPopoverButton(info)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 12)
            SurgeToggle(isOn: $isOn)
        }
    }
}

@MainActor
private final class RowHoverState: ObservableObject {
    @Published var isHovered = false
}

public struct SurgeRow<Content: View>: View {
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private let content: Content
    @StateObject private var hover = RowHoverState()

    public init(
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 8,
        @ViewBuilder content: () -> Content
    ) {
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content()
    }

    public var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hover.isHovered ? SurgeTheme.rowHover : Color.clear)
            )
            .contentShape(Rectangle())
            .onHover { hover.isHovered = $0 }
    }
}

public struct SurgeDivider: View {
    public init() {}

    public var body: some View {
        Rectangle()
            .fill(SurgeTheme.hairline)
            .frame(height: 1)
            .padding(.horizontal, 10)
    }
}

public struct StatusPill: View {
    public let label: String
    public let color: Color

    public init(label: String, color: Color) {
        self.label = label
        self.color = color
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .textSelection(.enabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }
}

public struct PKKeycapBadge: View {
    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(SurgeTheme.pillTrack, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

/// Soft-neutral recessed single-line input matching SurgeTheme in Light and Dark modes.
public struct SurgeTextField: View {
    public let placeholder: String
    @Binding public var text: String
    public var monospaced: Bool = false
    public var monospacedDigit: Bool = false
    public var disabled: Bool = false
    public var onSubmit: (() -> Void)? = nil
    @FocusState private var isFocused: Bool

    public init(
        _ placeholder: String,
        text: Binding<String>,
        monospaced: Bool = false,
        monospacedDigit: Bool = false,
        disabled: Bool = false,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.monospaced = monospaced
        self.monospacedDigit = monospacedDigit
        self.disabled = disabled
        self.onSubmit = onSubmit
    }

    private var fieldFont: Font {
        if monospaced {
            return .system(size: 12.5, design: .monospaced)
        }
        if monospacedDigit {
            return .system(size: 12.5).monospacedDigit()
        }
        return .system(size: 12.5)
    }

    public var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(fieldFont)
            .disabled(disabled)
            .focused($isFocused)
            .onSubmit { onSubmit?() }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(SurgeTheme.pillTrack, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.primary.opacity(0.28) : SurgeTheme.softButtonBorder,
                        lineWidth: isFocused ? 1 : 0.75
                    )
            )
            .opacity(disabled ? 0.6 : 1)
    }
}

/// Soft-neutral recessed multiline code/args input matching SurgeTheme.
public struct SurgeCodeEditor: View {
    @Binding public var text: String
    public var height: CGFloat = 78
    @FocusState private var isFocused: Bool

    public init(text: Binding<String>, height: CGFloat = 78) {
        self._text = text
        self.height = height
    }

    public var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 12, design: .monospaced))
            .scrollContentBackground(.hidden)
            .focused($isFocused)
            .padding(7)
            .frame(height: height)
            .background(SurgeTheme.pillTrack, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.primary.opacity(0.28) : SurgeTheme.softButtonBorder,
                        lineWidth: isFocused ? 1 : 0.75
                    )
            )
    }
}

private struct SurgeMenuTriggerOverlay: NSViewRepresentable {
    let entries: [PKMenuEntry]

    func makeCoordinator() -> Coordinator { Coordinator(entries: entries) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.showMenu(_:)))
        button.isBordered = false
        button.isTransparent = true
        button.image = nil
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.entries = entries
    }

    @MainActor
    final class Coordinator: NSObject {
        var entries: [PKMenuEntry]
        init(entries: [PKMenuEntry]) { self.entries = entries }

        @objc func showMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, entry) in entries.enumerated() {
                if entry.isSeparator { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: entry.title, action: #selector(handleSelection(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.state = entry.selected ? .on : .off
                if let systemImage = entry.systemImage {
                    item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
                }
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc private func handleSelection(_ sender: NSMenuItem) {
            guard entries.indices.contains(sender.tag) else { return }
            entries[sender.tag].action()
        }
    }
}

public struct SurgeMenuButton: View {
    public let title: String
    public let systemImage: String?
    public let entries: [PKMenuEntry]

    public init(_ title: String, systemImage: String? = nil, entries: [PKMenuEntry]) {
        self.title = title
        self.systemImage = systemImage
        self.entries = entries
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(SurgeTheme.softButtonFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(SurgeTheme.softButtonBorder, lineWidth: 0.75)
        )
        .overlay(SurgeMenuTriggerOverlay(entries: entries))
    }
}

// Keep lightweight editor helpers used by ServiceEditorSheet cleanly unified with SurgeTheme.
public struct PKSection<Accessory: View, Content: View>: View {
    public let title: String
    public let subtitle: String?
    private let accessory: Accessory
    private let content: Content

    public init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.accessory = accessory()
        self.content = content()
    }

    public var body: some View {
        SurgeCard(spacing: 6, padding: 12) {
            SurgeCardHeader(title) {
                accessory
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            content
        }
    }
}

public extension PKSection where Accessory == EmptyView {
    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

public struct PKMenuEntry: Identifiable {
    public let id = UUID()
    public let title: String
    public let systemImage: String?
    public let selected: Bool
    public let isSeparator: Bool
    public let action: @MainActor () -> Void

    public init(title: String, systemImage: String? = nil, selected: Bool = false, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.selected = selected
        self.isSeparator = false
        self.action = action
    }

    private init(separator: Bool) {
        self.title = ""
        self.systemImage = nil
        self.selected = false
        self.isSeparator = separator
        self.action = {}
    }

    public static var separator: PKMenuEntry {
        PKMenuEntry(separator: true)
    }
}

public struct PKActionMenuButton: NSViewRepresentable {
    public let title: String?
    public let systemImage: String?
    public let showsIndicator: Bool
    public let entries: [PKMenuEntry]

    public init(
        title: String? = nil,
        systemImage: String? = nil,
        showsIndicator: Bool = true,
        entries: [PKMenuEntry]
    ) {
        self.title = title
        self.systemImage = systemImage
        self.showsIndicator = showsIndicator
        self.entries = entries
    }

    public func makeCoordinator() -> Coordinator { Coordinator(entries: entries) }

    public func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.showMenu(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.isBordered = (title != nil)
        button.imagePosition = title != nil ? .imageLeading : .imageOnly
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        configureButton(button)
        return button
    }

    public func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.entries = entries
        configureButton(nsView)
    }

    private func configureButton(_ button: NSButton) {
        let label = (title != nil && showsIndicator) ? "\(title!) ▾" : (title ?? "")
        button.title = label
        button.isBordered = (title != nil)
        if let systemImage, let img = NSImage(systemSymbolName: systemImage, accessibilityDescription: title) {
            button.image = img
        } else {
            button.image = nil
        }
    }

    @MainActor
    public final class Coordinator: NSObject {
        var entries: [PKMenuEntry]
        init(entries: [PKMenuEntry]) { self.entries = entries }

        @objc func showMenu(_ sender: NSButton) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, entry) in entries.enumerated() {
                if entry.isSeparator { menu.addItem(.separator()); continue }
                let item = NSMenuItem(title: entry.title, action: #selector(handleSelection(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.state = entry.selected ? .on : .off
                if let systemImage = entry.systemImage {
                    item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil)
                }
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc private func handleSelection(_ sender: NSMenuItem) {
            guard entries.indices.contains(sender.tag) else { return }
            entries[sender.tag].action()
        }
    }
}

@MainActor
public final class ProcKeepWindow: NSWindow {
    /// Prevents NSHostingController layout passes from zeroing window minSize on macOS 27+.
    public var enforcedMinContentSize: NSSize = .zero {
        didSet {
            applyEnforcedMinSize()
        }
    }

    public override var contentMinSize: NSSize {
        get {
            let current = super.contentMinSize
            return NSSize(
                width: max(current.width, enforcedMinContentSize.width),
                height: max(current.height, enforcedMinContentSize.height)
            )
        }
        set {
            super.contentMinSize = NSSize(
                width: max(newValue.width, enforcedMinContentSize.width),
                height: max(newValue.height, enforcedMinContentSize.height)
            )
        }
    }

    public override var minSize: NSSize {
        get {
            let current = super.minSize
            let floor = frameRect(forContentRect: NSRect(origin: .zero, size: enforcedMinContentSize)).size
            return NSSize(width: max(current.width, floor.width), height: max(current.height, floor.height))
        }
        set {
            let floor = frameRect(forContentRect: NSRect(origin: .zero, size: enforcedMinContentSize)).size
            super.minSize = NSSize(width: max(newValue.width, floor.width), height: max(newValue.height, floor.height))
        }
    }

    private func applyEnforcedMinSize() {
        guard enforcedMinContentSize.width > 0 || enforcedMinContentSize.height > 0 else { return }
        super.contentMinSize = enforcedMinContentSize
        super.minSize = frameRect(forContentRect: NSRect(origin: .zero, size: enforcedMinContentSize)).size
    }

    static func isEditableTextInputView(_ view: NSView?) -> Bool {
        var current = view
        while let v = current {
            if let tv = v as? NSTextView, tv.isEditable { return true }
            if let combo = v as? NSComboBox, combo.isEditable { return true }
            if let tf = v as? NSTextField, tf.isEditable { return true }
            current = v.superview
        }
        return false
    }

    static func shouldResignTextInputFocus(firstResponder: NSResponder?, hitView: NSView?) -> Bool {
        let isEditingText: Bool
        if let tv = firstResponder as? NSTextView {
            isEditingText = tv.isEditable
        } else if let tf = firstResponder as? NSTextField {
            isEditingText = tf.isEditable
        } else {
            isEditingText = false
        }
        guard isEditingText else { return false }
        return !isEditableTextInputView(hitView)
    }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            let hitPoint = contentView?.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            let hitView = contentView?.hitTest(hitPoint)
            if Self.shouldResignTextInputFocus(firstResponder: firstResponder, hitView: hitView) {
                makeFirstResponder(nil)
            }
        }
        super.sendEvent(event)
    }
}
