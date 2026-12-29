import Combine
import ProcKeepCore
import SwiftUI

@MainActor
private final class SettingsViewModel: ObservableObject {
    @Published var confirmReset = false
    @Published var resetFeedback: String?
    @Published var resetFailed = false
}

public struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var vm = SettingsViewModel()

    public init() {}

    private var selectedLanguageLabel: String {
        switch appState.config.general.language {
        case "en": return "English"
        case "zh-Hans": return "简体中文"
        default: return L("theme.system")
        }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("settings.title"))
                    .font(.system(size: 22, weight: .bold))
                    .textSelection(.enabled)

                SurgeCard(spacing: 4, padding: 14) {
                    SurgeCardHeader(L("settings.general.title"))
                        .padding(.bottom, 4)

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        SurgeToggleRow(
                            L("settings.hideDockOnClose"),
                            info: L("settings.hideDockOnClose.detail"),
                            isOn: Binding(
                                get: { appState.config.general.hideDockIconWhenClosed },
                                set: { appState.setHideDockIconWhenClosed($0) }
                            )
                        )
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        SurgeToggleRow(
                            L("settings.showMenuBarIcon"),
                            isOn: Binding(
                                get: { appState.config.general.showMenuBarIcon },
                                set: { appState.setShowMenuBarIcon($0) }
                            )
                        )
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        SurgeToggleRow(
                            L("settings.launchAtLogin"),
                            isOn: Binding(
                                get: { appState.config.general.launchAtLogin },
                                set: { enabled in
                                    do {
                                        try appState.setLaunchAtLogin(enabled)
                                    } catch {
                                        appState.lastError = error.localizedDescription
                                        QuickToastHUD.show(error.localizedDescription)
                                        appState.refreshLaunchAtLoginStatus()
                                    }
                                }
                            )
                        )
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        SurgeToggleRow(
                            L("settings.crashRecovery"),
                            isOn: Binding(
                                get: { appState.config.services.crashRecoveryWatchdog },
                                set: { val in
                                    appState.mutateConfig { $0.services.crashRecoveryWatchdog = val }
                                    appState.crashRecovery.setEnabled(val)
                                }
                            )
                        )
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        SurgeToggleRow(
                            L("settings.watchLaunchAgents"),
                            info: L("settings.watchLaunchAgents.detail"),
                            isOn: Binding(
                                get: { appState.config.launchAgentGuard.watchNewAgents },
                                set: { appState.setWatchNewLaunchAgents($0) }
                            )
                        )
                    }
                }

                SurgeCard(spacing: 4, padding: 14) {
                    SurgeCardHeader(L("settings.appearanceAndLang"))
                        .padding(.bottom, 4)

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        HStack {
                            Text(L("settings.appearance"))
                                .font(.system(size: 13, weight: .medium))
                                .textSelection(.enabled)
                            Spacer()
                            SurgeSegmentedPill(
                                options: [
                                    SurgeSegmentedOption(value: "system", title: L("theme.system")),
                                    SurgeSegmentedOption(value: "light", title: L("theme.light")),
                                    SurgeSegmentedOption(value: "dark", title: L("theme.dark"))
                                ],
                                selection: Binding(
                                    get: { appState.config.general.appearance },
                                    set: { appState.setAppearance($0) }
                                )
                            )
                        }
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        HStack {
                            Text(L("settings.language"))
                                .font(.system(size: 13, weight: .medium))
                                .textSelection(.enabled)
                            Spacer()
                            SurgeMenuButton(
                                selectedLanguageLabel,
                                entries: [
                                    PKMenuEntry(title: L("theme.system"), selected: appState.config.general.language == "system") {
                                        appState.setLanguage("system")
                                    },
                                    PKMenuEntry(title: "English", selected: appState.config.general.language == "en") {
                                        appState.setLanguage("en")
                                    },
                                    PKMenuEntry(title: "简体中文", selected: appState.config.general.language == "zh-Hans") {
                                        appState.setLanguage("zh-Hans")
                                    }
                                ]
                            )
                        }
                    }
                }

                SurgeCard(spacing: 4, padding: 14) {
                    SurgeCardHeader(L("settings.shortcuts.title")) {
                        SurgeButton(L("settings.shortcuts.clearAll"), disabled: !appState.config.shortcuts.hasAnyConfigured) {
                            appState.mutateConfig { $0.shortcuts = ShortcutsConfig() }
                            appState.onHotKeysNeedReload?()
                        }
                    }
                    .padding(.bottom, 4)

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        ShortcutRecorderRow(
                            title: L("settings.shortcut.awake"),
                            shortcut: appState.config.shortcuts.keepAwakeToggle,
                            warningText: shortcutWarning(id: "keepAwakeToggle", shortcut: appState.config.shortcuts.keepAwakeToggle)
                        ) { next in
                            appState.mutateConfig { $0.shortcuts.keepAwakeToggle = next }
                            appState.onHotKeysNeedReload?()
                        }
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        ShortcutRecorderRow(
                            title: L("settings.shortcut.clamshell"),
                            shortcut: appState.config.shortcuts.clamshellToggle,
                            warningText: shortcutWarning(id: "clamshellToggle", shortcut: appState.config.shortcuts.clamshellToggle)
                        ) { next in
                            appState.mutateConfig { $0.shortcuts.clamshellToggle = next }
                            appState.onHotKeysNeedReload?()
                        }
                    }
                }

                SurgeCard(spacing: 4, padding: 14) {
                    SurgeCardHeader(L("settings.tools.title"))
                        .padding(.bottom, 4)

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(appState.cliInstalled ? SurgeTheme.green : SurgeTheme.amber)
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("settings.cli.title"))
                                    .font(.system(size: 13, weight: .medium))
                                Text(appState.cliInstalled ? L("settings.cli.synced") : L("settings.cli.missing"))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .textSelection(.enabled)
                            Spacer()
                            SurgeButton(L("settings.cli.syncNow")) {
                                appState.syncCLIBinaryIfNeeded(force: true)
                                QuickToastHUD.show(appState.cliInstalled ? L("settings.cli.synced") : L("settings.cli.missing"))
                            }
                        }
                    }
                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("settings.reset.title"))
                                    .font(.system(size: 13, weight: .medium))
                                if let resetFeedback = vm.resetFeedback {
                                    Text(resetFeedback)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(vm.resetFailed ? SurgeTheme.amber : SurgeTheme.green)
                                }
                            }
                            .textSelection(.enabled)
                            Spacer()
                            SurgeButton(L("settings.reset.button"), tint: SurgeTheme.red) {
                                vm.confirmReset = true
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 42)
            .padding(.bottom, 22)
        }
        .background(SurgeTheme.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .id(appState.config.general.language)
        .alert(L("settings.reset.button"), isPresented: $vm.confirmReset) {
            Button(L("common.cancel"), role: .cancel) {}
            Button(L("common.restore"), role: .destructive) {
                Task {
                    let summary = await SystemResetter.resetAll(
                        paths: appState.paths,
                        supervisor: appState.supervisor,
                        crashRecovery: appState.crashRecovery,
                        clamshellManager: appState.clamshellManager,
                        loginItem: DefaultLoginItemResetter()
                    )
                    appState.reloadFromDisk()
                    if summary.hasFailures {
                        vm.resetFailed = true
                        var reasons: [String] = []
                        if summary.clamshellSleepRecovery.isFailure {
                            reasons.append(
                                summary.clamshellSleepRecovery.failureReason
                                    ?? L("settings.reset.unknownFailure")
                            )
                        }
                        reasons.append(contentsOf: summary.failures)
                        if reasons.isEmpty {
                            reasons.append(L("settings.reset.unknownFailure"))
                        }
                        vm.resetFeedback = String(
                            format: L("settings.reset.partialFailure"),
                            reasons.joined(separator: "\n")
                        )
                    } else {
                        vm.resetFailed = false
                        vm.resetFeedback = String(
                            format: L("settings.reset.feedback"),
                            summary.stoppedServices.count,
                            summary.unsetEnvKeys.count
                        )
                    }
                }
            }
        } message: {
            Text(L("settings.reset.detail"))
        }
        .onAppear {
            appState.refreshLaunchAtLoginStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshLaunchAtLoginStatus()
        }
    }

    private func shortcutWarning(id: String, shortcut: ShortcutConfig) -> String? {
        guard shortcut.isConfigured else { return nil }
        if appState.hotKeyStatuses[id] == false {
            return L("settings.shortcut.conflict")
        }
        return nil
    }
}
