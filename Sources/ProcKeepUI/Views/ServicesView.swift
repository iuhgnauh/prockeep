import AppKit
import Combine
import ProcKeepCore
import SwiftUI

@MainActor
private struct LogInspectionTarget: Identifiable {
    let id: String
    let name: String
    let isRunning: Bool
}

private struct PortConflictTarget: Identifiable {
    let serviceID: String
    let serviceName: String
    let port: Int
    let owner: ProcessTable.ListeningPortOwner
    var id: String { "\(serviceID)-\(port)-\(owner.pid)" }
}

private struct ServiceUpdateFailure: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

private enum ServicesAlert: Identifiable {
    case portConflict(PortConflictTarget)
    case updateFailed(ServiceUpdateFailure)

    var id: String {
        switch self {
        case .portConflict(let target): return target.id
        case .updateFailed(let failure): return failure.id.uuidString
        }
    }
}

@MainActor
private final class ServicesViewModel: ObservableObject {
    @Published var inspectingLog: LogInspectionTarget?
    @Published var activeAlert: ServicesAlert?
}

public struct ServicesView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = ServicesViewModel()

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 10) {
                    Text(L("sidebar.services"))
                        .font(.system(size: 22, weight: .bold))
                        .lineLimit(1)
                    Spacer()
                    SurgeButton(L("services.openSystemSettings"), systemImage: "arrow.up.forward.app") {
                        NSWorkspace.shared.open(UserLaunchAgentManager.systemLoginItemsSettingsURL)
                    }
                    SurgeButton(L("services.addCustom"), systemImage: "plus") {
                        ServiceEditorWindowPresenter.shared.present(appState: appState)
                    }
                    SurgeIconButton(systemImage: "arrow.clockwise", help: L("common.refresh")) {
                        appState.refreshServices()
                        appState.refreshUserLaunchAgents()
                        QuickToastHUD.show(L("common.refreshedToast"))
                    }
                    SurgeIconButton(systemImage: "gearshape", help: L("settings.title")) {
                        AppDelegate.shared?.openSettingsWindow()
                    }
                }

                if !appState.pendingNewLaunchAgents.isEmpty {
                    newLaunchAgentsCard
                }

                SurgeCard(spacing: 8, padding: 14) {
                    SurgeCardHeader(L("services.managed.title"))

                    if appState.services.isEmpty {
                        emptyStateInline
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(appState.services.enumerated()), id: \.element.id) { index, item in
                                if index > 0 {
                                    SurgeDivider()
                                }
                                SurgeRow {
                                    serviceRow(item)
                                }
                            }
                        }
                    }
                }

                SurgeCard(spacing: 8, padding: 14) {
                    SurgeCardHeader(L("services.launchAgents.title"))

                    if appState.userLaunchAgents.isEmpty {
                        Text(L("services.launchAgents.empty"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 18)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(appState.userLaunchAgents.enumerated()), id: \.element.id) { index, agent in
                                if index > 0 {
                                    SurgeDivider()
                                }
                                SurgeRow {
                                    launchAgentRow(agent)
                                }
                            }
                        }
                    }

                    if !appState.config.launchAgentGuard.blockedLabels.isEmpty {
                        SurgeDivider()
                        blockedLabelsSection
                    }
                }

                if !appState.systemLaunchAgents.isEmpty {
                    systemLaunchAgentsCard
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 22)
        }
        .onAppear {
            appState.refreshUserLaunchAgents()
        }
        .sheet(item: $vm.inspectingLog) { target in
            ServiceLogSheetView(
                target: target,
                supervisor: appState.supervisor,
                onClose: { vm.inspectingLog = nil }
            )
        }
        .alert(item: $vm.activeAlert) { alert in
            switch alert {
            case .portConflict(let conflict):
                return Alert(
                    title: Text(String(format: L("services.portConflict.title"), conflict.port)),
                    message: Text(String(
                        format: L("services.portConflict.message"),
                        conflict.port,
                        conflict.owner.processName,
                        conflict.owner.pid,
                        conflict.serviceName
                    )),
                    primaryButton: .destructive(Text(L("services.portConflict.replaceAndStart"))) {
                        Task {
                            await appState.replaceAndStartService(
                                id: conflict.serviceID,
                                conflictingPID: conflict.owner.pid
                            )
                        }
                    },
                    secondaryButton: .cancel(Text(L("common.cancel")))
                )
            case .updateFailed(let failure):
                return Alert(
                    title: Text(failure.title),
                    message: Text(failure.message),
                    dismissButton: .default(Text(L("common.close")))
                )
            }
        }
    }

    private var emptyStateInline: some View {
        VStack(spacing: 6) {
            Text(L("services.empty.title"))
                .font(.system(size: 13.5, weight: .semibold))
            Text(L("services.empty.detail"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
    }

    private func serviceRow(_ item: ServiceItemModel) -> some View {
        let isUpdating = appState.updatingServiceIDs.contains(item.spec.id)
        return HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(stateDotColor(for: item.state))
                .frame(width: 7.5, height: 7.5)

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(item.spec.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .textSelection(.enabled)

                    if item.spec.preventSleep {
                        HStack(spacing: 3) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text(L("services.badge.preventSleep"))
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(item.state.isRunning ? SurgeTheme.amber : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(SurgeTheme.pillTrack, in: Capsule())
                    }
                }

                if case .failed(let err) = item.state {
                    Text(err.lastLogLine ?? err.message)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(SurgeTheme.red)
                        .lineLimit(2)
                        .textSelection(.enabled)
                } else {
                    Text(serviceSummary(for: item))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                }
            }
            .frame(minWidth: 0, alignment: .leading)
            .help("\(item.spec.id) · \(item.spec.executable)")

            Spacer(minLength: 8)

            Text(stateLabel(for: item.state))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(stateDotColor(for: item.state) == SurgeTheme.mutedDot ? .secondary : stateDotColor(for: item.state))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)

            HStack(spacing: 6) {
                if item.state.isRunning {
                    SurgeButton(L("services.stop"), disabled: isUpdating) {
                        Task { await appState.stopService(id: item.spec.id) }
                    }
                    SurgeButton(L("services.restart"), disabled: isUpdating) {
                        Task { await appState.restartService(id: item.spec.id) }
                    }
                } else {
                    SurgeButton(L("services.start"), tint: SurgeTheme.green, disabled: isUpdating) {
                        if let port = item.spec.healthCheckPort,
                           let owner = appState.conflictingPortOwner(for: item.spec) {
                            vm.activeAlert = .portConflict(PortConflictTarget(
                                serviceID: item.spec.id,
                                serviceName: item.spec.name,
                                port: port,
                                owner: owner
                            ))
                        } else {
                            Task { await appState.startService(id: item.spec.id) }
                        }
                    }
                }

                if item.spec.updateCommand != nil {
                    SurgeButton(isUpdating ? L("services.updating") : L("services.update"), disabled: isUpdating) {
                        performServiceUpdate(item)
                    }
                    .help(L("services.update.help"))
                }

                SurgeIconButton(systemImage: "doc.text.magnifyingglass", help: L("services.logs")) {
                    vm.inspectingLog = LogInspectionTarget(
                        id: item.spec.id,
                        name: item.spec.name,
                        isRunning: item.state.isRunning
                    )
                }

                PKActionMenuButton(
                    systemImage: "ellipsis.circle",
                    showsIndicator: false,
                    entries: serviceMenuEntries(for: item)
                )
                .frame(width: 24, height: 22)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func serviceMenuEntries(for item: ServiceItemModel) -> [PKMenuEntry] {
        var entries: [PKMenuEntry] = [
            PKMenuEntry(title: L("services.inspectAndEdit"), systemImage: "pencil") {
                ServiceEditorWindowPresenter.shared.present(appState: appState, spec: item.spec)
            }
        ]
        var addedPathAction = false
        if let rawConfig = item.spec.configPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawConfig.isEmpty {
            let expanded = XDGPaths.expandTilde(rawConfig)
            entries.append(PKMenuEntry(title: L("services.openConfig"), systemImage: "doc.text") {
                let url = URL(fileURLWithPath: expanded)
                if FileManager.default.fileExists(atPath: expanded) {
                    NSWorkspace.shared.open(url)
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([url.deletingLastPathComponent()])
                }
            })
            addedPathAction = true
        }
        if let rawWorkdir = item.spec.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawWorkdir.isEmpty {
            let expanded = XDGPaths.expandTilde(rawWorkdir)
            entries.append(PKMenuEntry(title: L("services.revealWorkdir"), systemImage: "folder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded)
            })
            addedPathAction = true
        }
        if addedPathAction {
            entries.append(.separator)
        }
        entries.append(PKMenuEntry(title: L("common.delete"), systemImage: "trash") {
            Task { await appState.removeDaemon(id: item.spec.id) }
        })
        return entries
    }

    private func performServiceUpdate(_ item: ServiceItemModel) {
        guard !appState.updatingServiceIDs.contains(item.spec.id) else { return }
        Task {
            do {
                let result = try await appState.updateService(id: item.spec.id)
                let key = result.restarted ? "services.update.successRestarted" : "services.update.success"
                QuickToastHUD.show(String(format: L(key), item.spec.name))
            } catch {
                vm.activeAlert = .updateFailed(ServiceUpdateFailure(
                    title: String(format: L("services.update.failedTitle"), item.spec.name),
                    message: error.localizedDescription
                ))
            }
        }
    }

    private func launchAgentRow(_ agent: UserLaunchAgentItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(agentDotColor(for: agent))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(agent.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(launchAgentSummary(for: agent))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .textSelection(.enabled)
            .frame(minWidth: 0, alignment: .leading)
            .help("\(agent.label)\n\(agent.fullCommand)")

            Spacer(minLength: 8)

            Text(agentStatusText(for: agent))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)

            if !agent.executableExists {
                SurgeButton(L("services.launchAgents.trash"), tint: SurgeTheme.amber) {
                    Task { _ = await appState.removeUserLaunchAgent(agent) }
                }
            } else {
                if agent.canTakeOver && !agent.isAlreadyManaged {
                    SurgeButton(L("services.launchAgents.takeOver")) {
                        Task {
                            if await appState.takeOverUserLaunchAgent(agent) != nil {
                                QuickToastHUD.show(L("services.launchAgents.takenOverToast"))
                            }
                        }
                    }
                }

                SurgeToggle(isOn: Binding(
                    get: { !agent.isDisabled },
                    set: { next in
                        Task {
                            let ok = await appState.setUserLaunchAgentEnabled(agent, enabled: next)
                            if !ok {
                                QuickToastHUD.show(L("services.launchAgents.toggleFailedToast"))
                            }
                        }
                    }
                ))
            }

            PKActionMenuButton(
                systemImage: "ellipsis.circle",
                showsIndicator: false,
                entries: [
                    PKMenuEntry(title: L("common.openFinder"), systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.plistPath)])
                    },
                    PKMenuEntry(title: L("guard.blockPermanently"), systemImage: "nosign") {
                        Task {
                            _ = await appState.blockUserLaunchAgent(agent)
                            QuickToastHUD.show(String(format: L("guard.toast.blocked"), agent.displayName))
                        }
                    },
                    .separator,
                    PKMenuEntry(title: L("services.launchAgents.trash"), systemImage: "trash") {
                        Task { _ = await appState.removeUserLaunchAgent(agent) }
                    }
                ]
            )
            .frame(width: 24, height: 22)
        }
    }

    private var newLaunchAgentsCard: some View {
        SurgeCard(spacing: 8, padding: 14) {
            SurgeCardHeader(L("guard.newAgents.title")) {
                SurgeButton(L("guard.acknowledgeAll")) {
                    appState.acknowledgeAllNewLaunchAgents()
                }
            }

            VStack(spacing: 0) {
                ForEach(Array(appState.pendingNewLaunchAgents.enumerated()), id: \.element.id) { index, agent in
                    if index > 0 {
                        SurgeDivider()
                    }
                    SurgeRow {
                        newLaunchAgentRow(agent)
                    }
                }
            }
        }
    }

    private func newLaunchAgentRow(_ agent: UserLaunchAgentItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(SurgeTheme.amber)
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(agent.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    StatusPill(label: scopeBadgeLabel(for: agent.scope), color: SurgeTheme.amber)
                }
                Text("\(agent.label) · \(launchAgentSummary(for: agent))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .textSelection(.enabled)
            .frame(minWidth: 0, alignment: .leading)
            .help(agent.plistPath)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if agent.scope == .userAgent {
                    SurgeButton(L("guard.blockShort"), tint: SurgeTheme.red) {
                        Task {
                            _ = await appState.blockUserLaunchAgent(agent)
                            QuickToastHUD.show(String(format: L("guard.toast.blocked"), agent.displayName))
                        }
                    }
                    SurgeButton(L("services.launchAgents.trash"), tint: SurgeTheme.amber) {
                        Task {
                            _ = await appState.removeUserLaunchAgent(agent)
                            appState.acknowledgeLaunchAgents([agent.label])
                        }
                    }
                } else {
                    SurgeButton(L("common.openFinder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.plistPath)])
                    }
                }
                SurgeButton(L("guard.acknowledge")) {
                    appState.acknowledgeLaunchAgents([agent.label])
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var blockedLabelsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("guard.blocked.title"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 4)

            ForEach(appState.config.launchAgentGuard.blockedLabels, id: \.self) { label in
                HStack(spacing: 10) {
                    Circle()
                        .fill(SurgeTheme.red.opacity(0.8))
                        .frame(width: 6, height: 6)
                    Text(label)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    SurgeButton(L("guard.unblock")) {
                        appState.unblockLaunchAgent(label: label)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
            }
        }
    }

    private var systemLaunchAgentsCard: some View {
        SurgeCard(spacing: 8, padding: 14) {
            SurgeCardHeader(L("services.systemAgents.title")) {
                Text(L("services.systemAgents.readOnly"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
            }

            VStack(spacing: 0) {
                ForEach(Array(appState.systemLaunchAgents.enumerated()), id: \.element.id) { index, agent in
                    if index > 0 {
                        SurgeDivider()
                    }
                    SurgeRow {
                        systemLaunchAgentRow(agent)
                    }
                }
            }
        }
    }

    private func systemLaunchAgentRow(_ agent: UserLaunchAgentItem) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(agentDotColor(for: agent))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(agent.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(scopeBadgeLabel(for: agent.scope))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(SurgeTheme.pillTrack, in: Capsule())
                }
                Text(launchAgentSummary(for: agent))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .textSelection(.enabled)
            .frame(minWidth: 0, alignment: .leading)
            .help("\(agent.label)\n\(agent.plistPath)")

            Spacer(minLength: 8)

            Text(agentStatusText(for: agent))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)

            SurgeIconButton(systemImage: "folder", help: L("common.openFinder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.plistPath)])
            }
        }
    }

    private func scopeBadgeLabel(for scope: LaunchAgentScope) -> String {
        switch scope {
        case .userAgent: return L("guard.scope.user")
        case .systemAgent: return L("guard.scope.systemAgent")
        case .systemDaemon: return L("guard.scope.systemDaemon")
        }
    }

    private func launchAgentSummary(for agent: UserLaunchAgentItem) -> String {
        var parts = agent.triggers.map { trigger -> String in
            switch trigger {
            case .keepAlive: return L("services.trigger.keepAlive")
            case .runAtLoad: return L("services.trigger.runAtLoad")
            case .watchPaths: return L("services.trigger.watchPaths")
            case .scheduled: return L("services.trigger.scheduled")
            case .onDemand: return L("services.trigger.onDemand")
            }
        }
        if let signer = agent.signerName, !signer.isEmpty {
            parts.append(signer)
        }
        return parts.joined(separator: " · ")
    }

    private func agentDotColor(for agent: UserLaunchAgentItem) -> Color {
        if !agent.executableExists { return SurgeTheme.amber }
        if agent.pid != nil { return SurgeTheme.green }
        if agent.isDisabled { return SurgeTheme.mutedDot }
        return SurgeTheme.cyan
    }

    private func agentStatusText(for agent: UserLaunchAgentItem) -> String {
        if !agent.executableExists { return L("services.launchAgents.missingExec") }
        if let pid = agent.pid { return "\(L("services.status.running")) · \(pid)" }
        return agent.isDisabled ? L("services.launchAgents.disabled") : L("services.launchAgents.enabled")
    }

    private func serviceSummary(for item: ServiceItemModel) -> String {
        var parts: [String] = []
        if let port = item.spec.healthCheckPort {
            parts.append(String(format: L("services.summary.port"), port))
            if item.state.isRunning {
                parts.append(
                    item.portListening == true
                        ? L("services.summary.listening")
                        : L("services.summary.notListening")
                )
            }
        }
        let policyLabel: String = switch item.spec.startupPolicy {
        case .manual: L("services.summary.manual")
        case .restore: L("services.summary.restore")
        case .always: L("services.summary.always")
        }
        parts.append(policyLabel)
        return parts.joined(separator: " · ")
    }

    private func stateDotColor(for state: RuntimeState) -> Color {
        switch state {
        case .running: return SurgeTheme.green
        case .stopped: return SurgeTheme.mutedDot
        case .starting: return SurgeTheme.cyan
        case .stopping, .backoff: return SurgeTheme.amber
        case .failed: return SurgeTheme.red
        }
    }

    private func stateLabel(for state: RuntimeState) -> String {
        switch state {
        case .running(let pid, _, _): return "\(L("services.status.running")) · \(pid)"
        case .stopped: return L("services.status.stopped")
        case .starting: return L("services.status.starting")
        case .stopping: return L("services.status.stopping")
        case .failed: return L("services.status.failed")
        case .backoff(let attempt, _, _, _): return "\(L("services.status.backoff")) #\(attempt)"
        }
    }
}

@MainActor
private final class ServiceLogSheetViewModel: ObservableObject {
    @Published var logText = ""
    @Published var logPath = ""
}

private struct ServiceLogSheetView: View {
    let target: LogInspectionTarget
    let supervisor: ProcessSupervisor
    let onClose: () -> Void

    @StateObject private var vm = ServiceLogSheetViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(target.name) · \(L("services.logs"))")
                        .font(.system(size: 14, weight: .semibold))
                    if !vm.logPath.isEmpty {
                        Text(vm.logPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .textSelection(.enabled)
                Spacer()
                SurgeButton(L("common.copy"), disabled: vm.logText.isEmpty) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(vm.logText, forType: .string)
                    QuickToastHUD.show(L("common.copy"))
                }
                SurgeButton(L("common.refresh")) { reload() }
                SurgeButton(L("services.logs.clear")) {
                    try? supervisor.clearLogs(id: target.id)
                    vm.logText = ""
                }
                SurgeButton(L("common.close"), tint: SurgeTheme.cyan) { onClose() }
            }

            ScrollView {
                Group {
                    if vm.logText.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("services.logs.empty"))
                            if target.isRunning {
                                Text(L("services.logs.adoptedHint"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text(vm.logText)
                            .textSelection(.enabled)
                    }
                }
                .font(.system(size: 11.5, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(SurgeTheme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(SurgeTheme.cardBorder, lineWidth: 0.75)
            )
        }
        .padding(18)
        .frame(minWidth: 620, minHeight: 400)
        .background(SurgeTheme.canvas)
        .onAppear { reload() }
    }

    private func reload() {
        vm.logPath = supervisor.logFileURL(for: target.id).path
        vm.logText = supervisor.readLogs(id: target.id, lines: 500)
    }
}
