import Foundation

public struct ServiceUpdateResult: Sendable, Equatable {
    public let id: String
    public let output: String
    public let restarted: Bool
    public let state: String

    public init(id: String, output: String, restarted: Bool, state: String) {
        self.id = id
        self.output = output
        self.restarted = restarted
        self.state = state
    }
}

public enum ServiceUpdateError: Error, LocalizedError, Sendable, Equatable {
    case updateCommandNotConfigured(id: String)
    case invalidUpdateCommand(String)
    case updateCommandCouldNotStart(executable: String)
    case updateCommandFailed(exitStatus: Int32, output: String)
    case restartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .updateCommandNotConfigured(let id):
            return "No update command is configured for service '\(id)'"
        case .invalidUpdateCommand(let detail):
            return "Invalid update command: \(detail)"
        case .updateCommandCouldNotStart(let executable):
            return "Could not start update command: \(executable)"
        case .updateCommandFailed(let exitStatus, let output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = trimmed.count > 4000 ? "…" + String(trimmed.suffix(4000)) : trimmed
            return detail.isEmpty
                ? "Update command failed with exit status \(exitStatus)"
                : "Update command failed with exit status \(exitStatus):\n\(detail)"
        case .restartFailed(let detail):
            return "Update succeeded but restarting the service failed: \(detail)"
        }
    }
}

extension ProcessSupervisor {
    @discardableResult
    public func startConfiguredService(id: String) async throws -> RuntimeState {
        try await withServiceGate(id: id) {
            let spec = try configuredService(id: id)
            try startConfiguredLocked(spec, origin: .user)
            return try persistConfiguredState(id: id, desiredRunning: true)
        }
    }

    public func restartConfiguredService(id: String) async throws -> RuntimeState {
        try await withServiceGate(id: id) {
            let spec = try configuredService(id: id)
            await stopLocked(id: id)
            try startConfiguredLocked(spec, origin: .user)
            return try persistConfiguredState(id: id, desiredRunning: true)
        }
    }

    public func stopConfiguredService(id: String) async throws {
        try await withServiceGate(id: id) {
            await stopLocked(id: id)
            _ = try persistConfiguredState(id: id, desiredRunning: false)
        }
    }

    public func removeConfiguredService(id: String) async throws {
        try await withServiceGate(id: id) {
            _ = try configuredService(id: id)
            await stopLocked(id: id)
            try AppConfig.mutate(at: paths.configFile) { config in
                config.daemons.removeAll { $0.id == id }
            }
            _ = try persistConfiguredState(id: id, desiredRunning: false)
        }
    }

    public func startConfiguredServiceAtLaunch(id: String) async throws {
        try await withServiceGate(id: id) {
            guard userExplicitlyStoppedTime(for: id) == nil, !state(for: id).isRunning,
                  let spec = AppConfig.load(from: paths.configFile).daemon(for: id) else { return }
            switch spec.startupPolicy {
            case .always: break
            case .restore:
                guard StateLedger.load(from: paths.stateFile).isServiceDesiredRunning(id) else { return }
            case .manual: return
            }
            try startConfiguredLocked(spec, origin: .user)
            _ = try persistConfiguredState(id: id, desiredRunning: true)
        }
    }

    public func recoverConfiguredService(id: String, generation: UInt64) async throws {
        try await withServiceGate(id: id) {
            guard let spec = AppConfig.load(from: paths.configFile).daemon(for: id) else {
                _ = transitionState(for: id, expectedGeneration: generation, if: {
                    if case .backoff = $0 { return true }
                    return false
                }, to: .stopped)
                return
            }
            guard spec.restartPolicy == .onFailure else {
                if case .backoff(_, _, let status, let line) = state(for: id) {
                    _ = transitionState(for: id, expectedGeneration: generation, if: {
                        if case .backoff = $0 { return true }
                        return false
                    }, to: .failed(ServiceError(exitStatus: status, message: "Automatic restart disabled", lastLogLine: line)))
                }
                return
            }
            try startConfiguredLocked(spec, origin: .recovery(expectedGeneration: generation))
            _ = try persistConfiguredState(id: id, desiredRunning: nil)
        }
    }

    @discardableResult
    public func updateConfiguredService(id: String) async throws -> ServiceUpdateResult {
        try await withServiceGate(id: id) {
            let spec = try configuredService(id: id)
            guard let rawCommand = spec.updateCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawCommand.isEmpty else {
                throw ServiceUpdateError.updateCommandNotConfigured(id: id)
            }
            let envConfig = EnvConfig.load(from: paths.envFile)
            let parsed: ParsedCommandLine
            do {
                parsed = try CommandLineParser.parse(rawCommand, extraSearchPaths: envConfig.searchPaths())
            } catch {
                throw ServiceUpdateError.invalidUpdateCommand(error.localizedDescription)
            }
            guard parsed.executable.hasPrefix("/") else {
                throw ServiceUpdateError.invalidUpdateCommand("Executable not found: \(parsed.executable)")
            }

            var updateEnvironment = buildEnvironment(daemon: spec, envConfig: envConfig)
            for (key, value) in parsed.environment where EnvItem.isValidKey(key) {
                updateEnvironment[key] = EnvPlanner.expandLaunchctlValue(value, currentEnv: updateEnvironment)
            }
            let workingDirectory = spec.resolvedWorkingDirectory
            let outcome = await Task.detached(priority: .userInitiated) {
                ProcessTable.runSync(
                    executable: parsed.executable,
                    arguments: parsed.arguments,
                    extraEnvironment: updateEnvironment,
                    captureOutput: true,
                    mergeStderr: true,
                    workingDirectory: workingDirectory
                )
            }.value
            let output = String(decoding: outcome.output, as: UTF8.self)
            guard outcome.exitStatus != -1 else {
                throw ServiceUpdateError.updateCommandCouldNotStart(executable: parsed.executable)
            }
            guard outcome.exitStatus == 0 else {
                throw ServiceUpdateError.updateCommandFailed(exitStatus: outcome.exitStatus, output: output)
            }

            let wasRunning = state(for: id).isRunning
            var restarted = false
            if wasRunning {
                await stopLocked(id: id)
                do {
                    try startConfiguredLocked(spec, origin: .user)
                } catch {
                    throw ServiceUpdateError.restartFailed(error.localizedDescription)
                }
                _ = try persistConfiguredState(id: id, desiredRunning: true)
                restarted = true
            }
            return ServiceUpdateResult(id: id, output: output, restarted: restarted, state: state(for: id).label)
        }
    }

    private func configuredService(id: String) throws -> DaemonSpec {
        guard let spec = AppConfig.load(from: paths.configFile).daemon(for: id) else {
            throw ProcessSupervisorError.notConfigured(id)
        }
        return spec
    }

    private func startConfiguredLocked(_ spec: DaemonSpec, origin: ServiceStartOrigin) throws {
        try startLocked(daemon: spec, envConfig: EnvConfig.load(from: paths.envFile), origin: origin)
    }

    private func persistConfiguredState(id: String, desiredRunning: Bool?) throws -> RuntimeState {
        let state = state(for: id)
        try StateLedger.mutate(at: paths.stateFile) { ledger in
            if let desiredRunning { ledger.setServiceDesiredRunning(id, running: desiredRunning) }
            syncLedgerRecord(for: id, state: state, into: &ledger)
        }
        return state
    }
}
