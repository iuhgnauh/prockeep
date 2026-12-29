import ProcKeepCore
import SwiftUI

public struct PowerView: View {
    @EnvironmentObject private var appState: AppState

    private static let autoOffTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 10) {
                    Text(L("power.card.title"))
                        .font(.system(size: 22, weight: .bold))
                    Spacer()
                    SurgeIconButton(systemImage: "arrow.clockwise", help: L("common.refresh")) {
                        appState.refreshKeepAwakeStatus()
                        appState.refreshClamshellStatus()
                        QuickToastHUD.show(L("common.refreshedToast"))
                    }
                    SurgeIconButton(systemImage: "gearshape", help: L("settings.title")) {
                        AppDelegate.shared?.openSettingsWindow()
                    }
                }

                SurgeMetaStrip(summaryMetrics)

                HStack(alignment: .top, spacing: 14) {
                    keepAwakeCard
                    clamshellCard
                }

                SurgeCard(spacing: 10, padding: 16) {
                    SurgeCardHeader(L("power.policy.title"))

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        SurgeToggleRow(
                            L("power.clamshell.pauseOnBattery"),
                            info: appState.config.clamshell.pauseOnBattery
                                ? L("power.clamshell.pauseOnBattery.onDetail")
                                : L("power.clamshell.pauseOnBattery.offDetail"),
                            isOn: Binding(
                                get: { appState.config.clamshell.pauseOnBattery },
                                set: { pause in
                                    Task {
                                        let ok = await appState.setClamshellPauseOnBattery(pause)
                                        if !ok, let err = appState.lastError {
                                            QuickToastHUD.show(err)
                                        }
                                    }
                                }
                            )
                        )
                    }

                    SurgeDivider()

                    SurgeRow(horizontalPadding: 6, verticalPadding: 6) {
                        clamshellAutoOffRow
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 22)
        }
        .onAppear {
            appState.refreshKeepAwakeStatus()
            appState.refreshClamshellStatus()
        }
    }

    private var summaryMetrics: [SurgeMetricItem] {
        let powerSource: String = switch appState.clamshellPowerSource {
        case .ac: L("power.source.ac")
        case .battery:
            appState.clamshellBatteryPercent.map { String(format: L("power.source.battery"), $0) }
                ?? L("power.source.batteryUnknown")
        case .unknown: "—"
        }

        let timerValue: String = {
            if let deadline = appState.clamshellAutoOffAt, appState.clamshellState.isEnabled {
                return Self.autoOffTimeFormatter.string(from: deadline)
            }
            return autoOffLabel(minutes: appState.config.clamshell.autoOffMinutes)
        }()

        return [
            SurgeMetricItem(id: "source", label: L("meta.power"), value: powerSource),
            SurgeMetricItem(
                id: "awake",
                label: L("power.awake"),
                value: appState.keepAwakeActive ? L("power.status.on") : L("power.status.off"),
                valueColor: appState.keepAwakeActive ? SurgeTheme.green : nil
            ),
            SurgeMetricItem(
                id: "clamshell",
                label: L("power.clamshell"),
                value: clamshellStatusText,
                valueColor: clamshellDotColor == SurgeTheme.mutedDot ? nil : clamshellDotColor
            ),
            SurgeMetricItem(id: "timer", label: L("power.clamshell.autoOff"), value: timerValue)
        ]
    }

    private var keepAwakeCard: some View {
        let active = appState.keepAwakeActive
        return SurgeCard(spacing: 12, padding: 16) {
            HStack(alignment: .center) {
                Text(L("power.awake"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                if appState.config.shortcuts.keepAwakeToggle.isConfigured {
                    PKKeycapBadge(appState.config.shortcuts.keepAwakeToggle.displayString)
                }
                Spacer()
                Circle()
                    .fill(active ? SurgeTheme.green : SurgeTheme.mutedDot)
                    .frame(width: 10, height: 10)
            }

            Text(active ? L("power.status.on") : L("power.status.off"))
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            if !appState.keepAwakeServiceIDs.isEmpty {
                StatusPill(
                    label: String(
                        format: L("power.awake.byServices"),
                        appState.keepAwakeServiceIDs.joined(separator: ", ")
                    ),
                    color: SurgeTheme.green
                )
            }

            Spacer(minLength: 4)

            HStack {
                SurgeToggle(isOn: Binding(
                    get: { appState.manualKeepAwakeEnabled },
                    set: { appState.setKeepAwake($0) }
                ))
                Spacer()
                SurgeButton(appState.manualKeepAwakeEnabled ? L("power.action.disable") : L("power.action.enable")) {
                    appState.toggleKeepAwake()
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
    }

    private var clamshellCard: some View {
        let state = appState.clamshellState
        return SurgeCard(spacing: 12, padding: 16) {
            HStack(alignment: .center, spacing: 4) {
                Text(L("power.clamshell"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .tracking(0.4)
                SurgeInfoPopoverButton(L("power.clamshell.detail"))
                if appState.config.shortcuts.clamshellToggle.isConfigured {
                    PKKeycapBadge(appState.config.shortcuts.clamshellToggle.displayString)
                }
                Spacer()
                Circle()
                    .fill(clamshellDotColor)
                    .frame(width: 10, height: 10)
            }

            Text(clamshellStatusText)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .textSelection(.enabled)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                SurgeToggle(
                    isOn: Binding(
                        get: { appState.clamshellState.isEnabled },
                        set: { handleClamshellSwitch($0) }
                    ),
                    disabled: appState.isClamshellAuthorizing
                )
                Spacer()
                if state == .notAuthorized {
                    SurgeButton(
                        appState.isClamshellAuthorizing ? L("power.clamshell.authorizing") : L("power.clamshell.authorize"),
                        tint: SurgeTheme.amber,
                        disabled: appState.isClamshellAuthorizing
                    ) {
                        Task {
                            let ok = await appState.setupClamshellAuthorization()
                            if !ok, let err = appState.lastError {
                                QuickToastHUD.show(err)
                            }
                        }
                    }
                } else {
                    SurgeButton(L("power.clamshell.removeAuth"), disabled: appState.isClamshellAuthorizing) {
                        Task {
                            let ok = await appState.removeClamshellAuthorization()
                            if ok {
                                QuickToastHUD.show(L("power.toast.clamshellAuthRemoved"))
                            } else if let err = appState.lastError {
                                QuickToastHUD.show(err)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
    }

    private var clamshellAutoOffRow: some View {
        let presetValues = [0, 30, 60, 120, 240]
        let current = appState.config.clamshell.autoOffMinutes
        let options: [SurgeSegmentedOption<Int>] = {
            var base = [
                SurgeSegmentedOption(value: 0, title: L("power.clamshell.autoOff.off")),
                SurgeSegmentedOption(value: 30, title: "30m"),
                SurgeSegmentedOption(value: 60, title: "1h"),
                SurgeSegmentedOption(value: 120, title: "2h"),
                SurgeSegmentedOption(value: 240, title: "4h")
            ]
            if !presetValues.contains(current) {
                base.append(SurgeSegmentedOption(value: current, title: "\(current)m"))
            }
            return base
        }()

        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("power.clamshell.autoOff"))
                    .font(.system(size: 13, weight: .medium))
                if let deadline = appState.clamshellAutoOffAt, appState.clamshellState.isEnabled {
                    Text(String(
                        format: L("power.clamshell.autoOff.activeDetail"),
                        Self.autoOffTimeFormatter.string(from: deadline)
                    ))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(SurgeTheme.cyan)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 10)
            SurgeSegmentedPill(
                options: options,
                selection: Binding(
                    get: { appState.config.clamshell.autoOffMinutes },
                    set: { appState.setClamshellAutoOffMinutes($0) }
                )
            )
        }
    }

    private func autoOffLabel(minutes: Int) -> String {
        switch minutes {
        case 0: return L("power.clamshell.autoOff.off")
        case 30: return L("power.clamshell.autoOff.30m")
        case 60: return L("power.clamshell.autoOff.60m")
        case 120: return L("power.clamshell.autoOff.120m")
        case 240: return L("power.clamshell.autoOff.240m")
        default: return "\(minutes)m"
        }
    }

    private var clamshellDotColor: Color {
        switch appState.clamshellState {
        case .activeOnAC, .activeOnBattery: return SurgeTheme.green
        case .pausedOnBattery, .pausedLowBattery, .recoveryPending, .notAuthorized: return SurgeTheme.amber
        case .off: return SurgeTheme.mutedDot
        }
    }

    private var clamshellStatusText: String {
        switch appState.clamshellState {
        case .activeOnAC: return L("power.clamshell.status.activeOnAC")
        case .activeOnBattery: return L("power.clamshell.status.activeOnBattery")
        case .pausedOnBattery: return L("power.clamshell.status.pausedBattery")
        case .pausedLowBattery: return L("power.clamshell.status.pausedLowBattery")
        case .recoveryPending: return L("power.clamshell.status.recoveryPending")
        case .notAuthorized: return L("power.clamshell.status.needsAuth")
        case .off: return L("power.status.off")
        }
    }

    private func handleClamshellSwitch(_ enabled: Bool) {
        if enabled && appState.clamshellState == .notAuthorized {
            Task {
                let authorized = await appState.setupClamshellAuthorization()
                if authorized {
                    _ = appState.setClamshellAwake(true)
                    showClamshellToast(for: appState.clamshellState)
                } else {
                    QuickToastHUD.show(L("power.toast.clamshellNeedsAuth"))
                }
            }
            return
        }
        let ok = appState.setClamshellAwake(enabled)
        if ok {
            showClamshellToast(for: appState.clamshellState)
        } else if let err = appState.lastError {
            QuickToastHUD.show(err)
        }
    }

    private func showClamshellToast(for state: ClamshellState) {
        switch state {
        case .activeOnAC: QuickToastHUD.show(L("power.toast.clamshellOnAC"))
        case .activeOnBattery: QuickToastHUD.show(L("power.toast.clamshellOnBattery"))
        case .pausedOnBattery: QuickToastHUD.show(L("power.toast.clamshellPausedBattery"))
        case .pausedLowBattery: QuickToastHUD.show(L("power.toast.clamshellPausedLowBattery"))
        case .recoveryPending: QuickToastHUD.show(appState.lastError ?? L("power.toast.clamshellRecoveryPending"))
        case .off: QuickToastHUD.show(L("power.toast.clamshellOff"))
        case .notAuthorized: QuickToastHUD.show(L("power.toast.clamshellNeedsAuth"))
        }
    }
}
