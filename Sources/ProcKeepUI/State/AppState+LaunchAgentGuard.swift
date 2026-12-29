import Foundation
import ProcKeepCore

extension AppState {
    public func configureLaunchAgentWatchers() {
        for watcher in launchAgentWatchers {
            watcher.stop()
        }
        launchAgentWatchers = []

        guard watchersEnabled, config.launchAgentGuard.watchNewAgents else { return }

        let directories = [
            LaunchAgentImporter.defaultLaunchAgentsDirectory(),
            UserLaunchAgentManager.systemLaunchAgentsDirectory,
            UserLaunchAgentManager.systemLaunchDaemonsDirectory
        ]
        let fm = FileManager.default
        for dir in directories where fm.fileExists(atPath: dir.path) {
            let watcher = FileWatcher(url: dir, debounceInterval: 1.0) { [weak self] in
                Task { @MainActor in
                    self?.refreshUserLaunchAgents(notifyOnNew: true)
                }
            }
            watcher.start()
            launchAgentWatchers.append(watcher)
        }
    }

    public func setWatchNewLaunchAgents(_ enabled: Bool) {
        guard config.launchAgentGuard.watchNewAgents != enabled else { return }
        mutateConfig { $0.launchAgentGuard.watchNewAgents = enabled }
        configureLaunchAgentWatchers()
        if enabled {
            refreshUserLaunchAgents(notifyOnNew: false)
        }
    }

    public func acknowledgeLaunchAgents(_ labels: [String]) {
        guard !labels.isEmpty else { return }
        let updated = LaunchAgentGuard.acknowledge(labels: labels, into: ledger.knownLaunchAgentLabels)
        mutateLedger { $0.knownLaunchAgentLabels = updated }
        let acknowledged = Set(labels)
        pendingNewLaunchAgents.removeAll { acknowledged.contains($0.label) }
        notifiedNewAgentLabels.subtract(acknowledged)
        onStatusBarNeedsUpdate?()
    }

    public func acknowledgeAllNewLaunchAgents() {
        let labels = pendingNewLaunchAgents.map(\.label)
        acknowledgeLaunchAgents(labels)
    }

    @discardableResult
    public func blockUserLaunchAgent(_ agent: UserLaunchAgentItem) async -> Bool {
        guard agent.scope == .userAgent else { return false }
        mutateConfig { $0.launchAgentGuard.block(agent.label) }
        pendingNewLaunchAgents.removeAll { $0.label == agent.label }
        notifiedNewAgentLabels.remove(agent.label)

        let removed = await removeUserLaunchAgent(agent)
        onStatusBarNeedsUpdate?()
        return removed
    }

    public func unblockLaunchAgent(label: String) {
        mutateConfig { $0.launchAgentGuard.unblock(label) }
        refreshUserLaunchAgents(notifyOnNew: false)
    }

    func applyLaunchAgentGuardEvaluation(
        userAgents: [UserLaunchAgentItem],
        systemAgents: [UserLaunchAgentItem],
        notifyOnNew: Bool
    ) {
        let evaluation = LaunchAgentGuard.evaluate(
            userAgents: userAgents,
            systemAgents: systemAgents,
            knownLabels: ledger.knownLaunchAgentLabels,
            blockedLabels: config.launchAgentGuard.blockedLabels
        )

        if let baseline = evaluation.initializedBaseline {
            mutateLedger { $0.knownLaunchAgentLabels = baseline }
        }

        let newPending = evaluation.newlyDiscovered
        if pendingNewLaunchAgents != newPending {
            pendingNewLaunchAgents = newPending
            onStatusBarNeedsUpdate?()
        }

        if notifyOnNew && config.launchAgentGuard.watchNewAgents {
            let unnotified = newPending.filter { !notifiedNewAgentLabels.contains($0.label) }
            if !unnotified.isEmpty {
                for item in unnotified {
                    notifiedNewAgentLabels.insert(item.label)
                }
                LaunchAgentNotifier.shared.notifyNewLaunchAgents(unnotified)
            }
        }

        let toEnforce = evaluation.resurrectedBlocked.filter { !enforcingBlockedLabels.contains($0.label) }
        guard !toEnforce.isEmpty else { return }

        for item in toEnforce {
            enforcingBlockedLabels.insert(item.label)
        }
        Task { [weak self] in
            var removedItems: [UserLaunchAgentItem] = []
            for item in toEnforce {
                let removed = await Task.detached(priority: .utility) {
                    (try? UserLaunchAgentManager.remove(agent: item, moveToTrash: true)) != nil
                }.value
                if removed {
                    removedItems.append(item)
                }
            }
            await MainActor.run {
                guard let self else { return }
                for item in toEnforce {
                    self.enforcingBlockedLabels.remove(item.label)
                }
                if !removedItems.isEmpty {
                    let names = removedItems.map(\.displayName).joined(separator: ", ")
                    QuickToastHUD.show(String(format: L("guard.toast.autoBlocked"), names))
                    LaunchAgentNotifier.shared.notifyAutoBlockedLaunchAgents(removedItems)
                    self.refreshUserLaunchAgents(notifyOnNew: false)
                }
            }
        }
    }
}
