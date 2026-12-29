import AppKit
import Combine
import ProcKeepCore
import SwiftUI

@MainActor
private final class EnvironmentViewModel: ObservableObject {
    @Published var showingAdd = false
    @Published var draftKey = ""
    @Published var draftValue = ""
    @Published var draftNote = ""
    @Published var revealedKeys: Set<String> = []
}

public struct EnvironmentView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = EnvironmentViewModel()

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 10) {
                    Text(L("sidebar.environment"))
                        .font(.system(size: 22, weight: .bold))
                    Spacer()
                    SurgeButton(L("env.applyAll"), systemImage: "arrow.triangle.2.circlepath") {
                        appState.syncEnvToLaunchctl()
                        QuickToastHUD.show(L("env.syncedToast"))
                    }
                    SurgeButton(L("env.addVariable"), systemImage: "plus") {
                        vm.draftKey = ""
                        vm.draftValue = ""
                        vm.draftNote = ""
                        vm.showingAdd = true
                    }
                    SurgeIconButton(systemImage: "arrow.clockwise", help: L("common.refresh")) {
                        appState.refreshEnvStatuses()
                        QuickToastHUD.show(L("common.refreshedToast"))
                    }
                    SurgeIconButton(systemImage: "gearshape", help: L("settings.title")) {
                        AppDelegate.shared?.openSettingsWindow()
                    }
                }

                SurgeCard(spacing: 8, padding: 14) {
                    SurgeCardHeader(L("env.title"))

                    if appState.envStatuses.isEmpty {
                        Text(L("env.empty"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(appState.envStatuses.enumerated()), id: \.element.id) { index, status in
                                if index > 0 {
                                    SurgeDivider()
                                }
                                SurgeRow {
                                    envRow(status)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 22)
        }
        .sheet(isPresented: $vm.showingAdd) {
            addVariableSheet
        }
    }

    private func envRow(_ status: EnvItemStatus) -> some View {
        let item = status.item
        let isRevealed = vm.revealedKeys.contains(item.key)
        return HStack(spacing: 10) {
            Circle()
                .fill(stateColor(status.state))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.key)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                Text(item.isSensitive && !isRevealed ? item.maskedValue : item.value)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !item.note.isEmpty {
                    Text(item.note)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .textSelection(.enabled)

            Spacer(minLength: 8)

            Text(stateLabel(status.state))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(status.state == .disabled ? .secondary : stateColor(status.state))
                .textSelection(.enabled)

            if item.isSensitive {
                SurgeIconButton(systemImage: isRevealed ? "eye.slash" : "eye") {
                    if isRevealed { vm.revealedKeys.remove(item.key) }
                    else { vm.revealedKeys.insert(item.key) }
                }
            }

            SurgeToggle(isOn: Binding(
                get: { item.enabled },
                set: { toggleVariable(key: item.key, enabled: $0) }
            ))

            SurgeIconButton(systemImage: "trash", help: L("common.delete")) {
                deleteVariable(key: item.key)
            }
        }
    }

    private func stateColor(_ state: EnvSyncState) -> Color {
        switch state {
        case .active: return SurgeTheme.green
        case .drifted: return SurgeTheme.amber
        case .disabled: return SurgeTheme.mutedDot
        }
    }

    private func stateLabel(_ state: EnvSyncState) -> String {
        switch state {
        case .active: return L("env.state.active")
        case .drifted: return L("env.state.drifted")
        case .disabled: return L("env.state.disabled")
        }
    }

    private var addVariableSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("env.addVariable"))
                .font(.system(size: 16, weight: .bold))
            SurgeTextField(L("env.key"), text: $vm.draftKey, monospaced: true)
            SurgeTextField(L("env.value"), text: $vm.draftValue, monospaced: true)
            SurgeTextField(L("env.note"), text: $vm.draftNote)

            HStack {
                Spacer()
                SurgeButton(L("common.cancel")) { vm.showingAdd = false }
                SurgeButton(
                    L("common.save"),
                    tint: SurgeTheme.green,
                    disabled: !EnvItem.isValidKey(vm.draftKey.trimmingCharacters(in: .whitespacesAndNewlines))
                ) {
                    let cleanKey = vm.draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard EnvItem.isValidKey(cleanKey) else { return }
                    appState.mutateEnvConfig(syncToLaunchctl: true) { cfg in
                        cfg.variables.removeAll { $0.key == cleanKey }
                        cfg.variables.append(
                            EnvItem(key: cleanKey, value: vm.draftValue, enabled: true, note: vm.draftNote)
                        )
                    }
                    vm.showingAdd = false
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(SurgeTheme.canvas)
    }

    private func toggleVariable(key: String, enabled: Bool) {
        appState.setEnvironmentVariableEnabled(key: key, enabled: enabled)
    }

    private func deleteVariable(key: String) {
        appState.deleteEnvironmentVariable(key: key)
    }
}
