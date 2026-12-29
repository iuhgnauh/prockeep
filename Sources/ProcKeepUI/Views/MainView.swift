import ProcKeepCore
import SwiftUI

public struct MainView: View {
    @EnvironmentObject private var appState: AppState

    public init() {}

    public var body: some View {
        HStack(spacing: 0) {
            surgeSidebar
                .frame(width: 192)
                .background(SurgeSidebarBackdrop())

            Rectangle()
                .fill(SurgeTheme.hairline)
                .frame(width: 1)

            VStack(spacing: 0) {
                if hasFailedService || !appState.pendingNewLaunchAgents.isEmpty {
                    alertBar
                }
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(SurgeTheme.canvas)
        }
        .ignoresSafeArea(.container, edges: .top)
        .id(appState.config.general.language)
    }

    private var surgeSidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            sidebarButton(.services, dotColor: servicesSidebarDot)
            sidebarButton(.environment)
            sidebarButton(.power, dotColor: powerSidebarDot)
        }
        .padding(.horizontal, 10)
        .padding(.top, 50)
        .padding(.bottom, 14)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func sidebarButton(_ section: SidebarSection, dotColor: Color? = nil) -> some View {
        let selected = appState.selectedSection == section
        return Button {
            appState.selectedSection = section
            appState.mutateLedger { $0.ui.selectedSidebar = section.rawValue }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .frame(width: 18, alignment: .center)

                Text(section.title)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.84))

                Spacer(minLength: 4)

                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6.5, height: 6.5)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? SurgeTheme.sidebarSelection : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var alertBar: some View {
        HStack(spacing: 8) {
            if hasFailedService {
                SurgeStatusTogglePill(
                    title: L("topbar.failedIssue"),
                    dotColor: SurgeTheme.red,
                    isInteractive: true
                ) {
                    appState.selectedSection = .services
                    appState.mutateLedger { $0.ui.selectedSidebar = SidebarSection.services.rawValue }
                }
            } else if !appState.pendingNewLaunchAgents.isEmpty {
                SurgeStatusTogglePill(
                    title: L("topbar.newLaunchAgent"),
                    dotColor: SurgeTheme.amber,
                    isInteractive: true
                ) {
                    appState.selectedSection = .services
                    appState.mutateLedger { $0.ui.selectedSidebar = SidebarSection.services.rawValue }
                }
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .padding(.bottom, 2)
    }

    private var hasFailedService: Bool {
        appState.services.contains {
            if case .failed = $0.state { return true }
            return false
        }
    }

    private var servicesSidebarDot: Color? {
        if hasFailedService {
            return SurgeTheme.red
        }
        if !appState.pendingNewLaunchAgents.isEmpty {
            return SurgeTheme.amber
        }
        if appState.services.contains(where: { $0.state.isRunning }) {
            return SurgeTheme.green
        }
        return nil
    }

    private var powerSidebarDot: Color? {
        if appState.keepAwakeActive || appState.clamshellState.shouldDisableSleep {
            return SurgeTheme.green
        }
        if appState.clamshellState == .pausedOnBattery || appState.clamshellState == .pausedLowBattery {
            return SurgeTheme.amber
        }
        return nil
    }

    @ViewBuilder
    private var detailContent: some View {
        switch appState.selectedSection {
        case .services:
            ServicesView()
        case .environment:
            EnvironmentView()
        case .power:
            PowerView()
        }
    }
}
