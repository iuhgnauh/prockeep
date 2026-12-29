import Foundation

extension CommandDispatcher {
    /// Scans third-party LaunchAgents when `scanOnly` is true (default), or takes over
    /// an explicit non-empty, de-duplicated `labels` array when `scanOnly` is false.
    func handleSvcImportAgents(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        let scanOnly = params["scanOnly"]?.boolValue ?? true
        if scanOnly {
            return ["agents": AnyCodable(discoverLaunchAgents().map(launchAgentSummary))]
        }

        guard let rawLabels = params["labels"]?.arrayValue else {
            throw RPCError(
                code: RPCErrorCode.invalidParams,
                message: "svc.importAgents requires a non-empty labels array when applying"
            )
        }
        var labels: [String] = []
        var seen = Set<String>()
        for item in rawLabels {
            guard let raw = item.stringValue else {
                throw RPCError(
                    code: RPCErrorCode.invalidParams,
                    message: "svc.importAgents labels must all be strings"
                )
            }
            let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else {
                throw RPCError(
                    code: RPCErrorCode.invalidParams,
                    message: "svc.importAgents labels must not be empty or whitespace"
                )
            }
            if seen.insert(label).inserted {
                labels.append(label)
            }
        }
        guard !labels.isEmpty else {
            throw RPCError(
                code: RPCErrorCode.invalidParams,
                message: "svc.importAgents requires a non-empty labels array when applying"
            )
        }
        return try await takeOverLaunchAgents(
            labels: labels,
            bootout: params["bootout"]?.boolValue ?? false
        )
    }

    func discoverLaunchAgents() -> [DiscoveredLaunchAgent] {
        LaunchAgentImporter.scan(
            directory: launchAgentScanDirectory,
            existingDaemons: AppConfig.load(from: paths.configFile).daemons
        )
    }

    func launchAgentSummary(_ agent: DiscoveredLaunchAgent) -> [String: AnyCodable] {
        [
            "label": AnyCodable(agent.label),
            "executable": AnyCodable(agent.executable),
            "plistPath": AnyCodable(agent.plistPath),
            "keepAlive": AnyCodable(agent.keepAlive),
            "alreadyManaged": AnyCodable(agent.isAlreadyManaged)
        ]
    }

    func takeOverLaunchAgents(labels: [String], bootout: Bool) async throws -> [String: AnyCodable] {
        let discovered = discoverLaunchAgents()
        var selected: [DiscoveredLaunchAgent] = []
        var missing: [String] = []
        for label in labels {
            if let agent = discovered.first(where: { $0.label == label }) {
                selected.append(agent)
            } else {
                missing.append(label)
            }
        }
        guard missing.isEmpty else {
            throw RPCError(
                code: RPCErrorCode.notFound,
                message: "LaunchAgent not found: \(missing.joined(separator: ", "))"
            )
        }
        let specs = try LaunchAgentImporter.takeOver(
            agents: selected,
            configFile: paths.configFile,
            bootoutAndArchivePlist: bootout,
            paths: paths,
            runner: launchctlRunner
        )
        await hooks.onReloadConfig?()
        return ["imported": AnyCodable(specs.map { AnyCodable($0.id) })]
    }

    func handleAgentsList(params: [String: AnyCodable]) -> [String: AnyCodable] {
        let includeSystem = params["includeSystem"]?.boolValue ?? true
        let cfg = AppConfig.load(from: paths.configFile)
        let ledger = StateLedger.load(from: paths.stateFile)
        let userAgents = UserLaunchAgentManager.scan(
            directory: launchAgentScanDirectory,
            existingDaemons: cfg.daemons
        )
        let systemAgents = includeSystem ? UserLaunchAgentManager.scanSystemItems() : []
        let evaluation = LaunchAgentGuard.evaluate(
            userAgents: userAgents,
            systemAgents: systemAgents,
            knownLabels: ledger.knownLaunchAgentLabels,
            blockedLabels: cfg.launchAgentGuard.blockedLabels
        )
        return [
            "watchNewAgents": AnyCodable(cfg.launchAgentGuard.watchNewAgents),
            "blockedLabels": AnyCodable(cfg.launchAgentGuard.blockedLabels.map { AnyCodable($0) }),
            "pendingNewLabels": AnyCodable(evaluation.newlyDiscovered.map { AnyCodable($0.label) }),
            "userAgents": AnyCodable(userAgents.map(agentDetailPayload)),
            "systemAgents": AnyCodable(systemAgents.map(agentDetailPayload))
        ]
    }

    func handleAgentsBlocked() -> [String: AnyCodable] {
        let cfg = AppConfig.load(from: paths.configFile)
        return [
            "watchNewAgents": AnyCodable(cfg.launchAgentGuard.watchNewAgents),
            "blockedLabels": AnyCodable(cfg.launchAgentGuard.blockedLabels.map { AnyCodable($0) })
        ]
    }

    func handleAgentsBlock(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let rawLabel = params["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLabel.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "agents.block requires a non-empty 'label'")
        }
        let updated = try AppConfig.mutate(at: paths.configFile) { cfg in
            cfg.launchAgentGuard.block(rawLabel)
        }
        let userAgents = UserLaunchAgentManager.scan(
            directory: launchAgentScanDirectory,
            existingDaemons: updated.daemons
        )
        var removedPlist = false
        if let match = userAgents.first(where: { $0.label == rawLabel }) {
            try UserLaunchAgentManager.remove(agent: match, moveToTrash: true, runner: launchctlRunner)
            removedPlist = true
        }
        await hooks.onReloadConfig?()
        return [
            "label": AnyCodable(rawLabel),
            "blocked": AnyCodable(true),
            "removedPlist": AnyCodable(removedPlist),
            "blockedLabels": AnyCodable(updated.launchAgentGuard.blockedLabels.map { AnyCodable($0) })
        ]
    }

    func handleAgentsUnblock(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let rawLabel = params["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawLabel.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "agents.unblock requires a non-empty 'label'")
        }
        let updated = try AppConfig.mutate(at: paths.configFile) { cfg in
            cfg.launchAgentGuard.unblock(rawLabel)
        }
        await hooks.onReloadConfig?()
        return [
            "label": AnyCodable(rawLabel),
            "blocked": AnyCodable(false),
            "blockedLabels": AnyCodable(updated.launchAgentGuard.blockedLabels.map { AnyCodable($0) })
        ]
    }

    func handleAgentsAck(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        let ackAll = params["all"]?.boolValue ?? false
        let cfg = AppConfig.load(from: paths.configFile)
        var labelsToAck: [String] = []
        if ackAll {
            let userAgents = UserLaunchAgentManager.scan(
                directory: launchAgentScanDirectory,
                existingDaemons: cfg.daemons
            )
            let systemAgents = UserLaunchAgentManager.scanSystemItems()
            labelsToAck = (userAgents + systemAgents).map(\.label)
        } else if let rawLabel = params["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawLabel.isEmpty {
            labelsToAck = [rawLabel]
        } else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "agents.ack requires 'label' or 'all: true'")
        }

        let updatedLedger = try StateLedger.mutate(at: paths.stateFile) { ledger in
            ledger.knownLaunchAgentLabels = LaunchAgentGuard.acknowledge(
                labels: labelsToAck,
                into: ledger.knownLaunchAgentLabels
            )
        }
        await hooks.onReloadConfig?()
        return [
            "acknowledged": AnyCodable(labelsToAck.sorted().map { AnyCodable($0) }),
            "knownCount": AnyCodable(updatedLedger.knownLaunchAgentLabels?.count ?? 0)
        ]
    }

    private func agentDetailPayload(_ agent: UserLaunchAgentItem) -> [String: AnyCodable] {
        var dict: [String: AnyCodable] = [
            "label": AnyCodable(agent.label),
            "displayName": AnyCodable(agent.displayName),
            "scope": AnyCodable(agent.scope.rawValue),
            "plistPath": AnyCodable(agent.plistPath),
            "executable": AnyCodable(agent.executable),
            "executableExists": AnyCodable(agent.executableExists),
            "disabled": AnyCodable(agent.isDisabled),
            "loaded": AnyCodable(agent.isLoaded),
            "triggers": AnyCodable(agent.triggers.map { AnyCodable($0.rawValue) }),
            "canTakeOver": AnyCodable(agent.canTakeOver),
            "alreadyManaged": AnyCodable(agent.isAlreadyManaged)
        ]
        if let pid = agent.pid {
            dict["pid"] = AnyCodable(Int(pid))
        }
        if let signer = agent.signerName {
            dict["signer"] = AnyCodable(signer)
        }
        return dict
    }
}
