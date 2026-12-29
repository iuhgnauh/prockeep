import Combine
import SwiftUI

@MainActor
private final class SurgeInfoPopoverState: ObservableObject {
    @Published var isPresented = false
    @Published var isHovered = false
}

/// Lightweight inline `info.circle` button that opens a selectable popover and also provides a hover tooltip.
public struct SurgeInfoPopoverButton: View {
    public let text: String
    @StateObject private var state = SurgeInfoPopoverState()

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Button {
            state.isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(state.isHovered || state.isPresented ? Color.secondary : Color.secondary.opacity(0.55))
                .frame(width: 18, height: 18)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { state.isHovered = $0 }
        .help(text)
        .popover(isPresented: $state.isPresented, arrowEdge: .bottom) {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 264, alignment: .leading)
                .padding(12)
                .textSelection(.enabled)
        }
    }
}
