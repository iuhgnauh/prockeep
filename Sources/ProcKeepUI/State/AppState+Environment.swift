import Foundation
import ProcKeepCore

public protocol EnvLaunchctlWriting {
    func enqueue(_ operation: @escaping @Sendable () -> Void)
}

public final class DispatchEnvLaunchctlWriter: EnvLaunchctlWriting {
    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).EnvLaunchctlWriter", qos: .userInitiated)

    public init() {}

    public func enqueue(_ operation: @escaping @Sendable () -> Void) {
        queue.async(execute: operation)
    }
}

@MainActor
extension AppState {
    public func syncEnvToLaunchctl() {
        let snapshot = envConfig
        envLaunchctlWriter.enqueue { [weak self] in
            _ = EnvPlanner.applyAllToLaunchctl(current: snapshot)
            Task { @MainActor in
                self?.refreshEnvStatuses()
            }
        }
    }

    public func mutateEnvConfig(syncToLaunchctl: Bool = false, _ transform: (inout EnvConfig) -> Void) {
        do {
            envConfig = try EnvConfig.mutate(at: paths.envFile, transform)
            if syncToLaunchctl {
                syncEnvToLaunchctl()
            } else {
                refreshEnvStatuses()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func setEnvironmentVariableEnabled(key: String, enabled: Bool) {
        var toggledItem: EnvItem?
        mutateEnvConfig { config in
            guard let index = config.variables.firstIndex(where: { $0.key == key }) else { return }
            config.variables[index].enabled = enabled
            toggledItem = config.variables[index]
        }
        guard let toggledItem else { return }
        envLaunchctlWriter.enqueue { [weak self] in
            if enabled {
                _ = EnvPlanner.setLaunchctlEnv(key: toggledItem.key, value: toggledItem.value)
            } else {
                _ = EnvPlanner.unsetLaunchctlEnv(key: toggledItem.key)
            }
            Task { @MainActor in
                self?.refreshEnvStatuses()
            }
        }
    }

    public func deleteEnvironmentVariable(key: String) {
        mutateEnvConfig { config in
            config.variables.removeAll { $0.key == key }
        }
        envLaunchctlWriter.enqueue { [weak self] in
            _ = EnvPlanner.unsetLaunchctlEnv(key: key)
            Task { @MainActor in
                self?.refreshEnvStatuses()
            }
        }
    }

    public func refreshEnvStatuses() {
        envProbeGeneration &+= 1
        let generation = envProbeGeneration
        let previousByKey = Dictionary(uniqueKeysWithValues: envStatuses.map { ($0.item.key, $0) })
        let snapshot = envConfig
        envStatuses = snapshot.variables.map { item in
            if let existing = previousByKey[item.key] {
                let fallbackState: EnvSyncState = item.enabled ? existing.state : (existing.launchctlValue == nil ? .disabled : .drifted)
                return EnvItemStatus(item: item, state: fallbackState, launchctlValue: existing.launchctlValue)
            }
            return EnvItemStatus(item: item, state: item.enabled ? .drifted : .disabled, launchctlValue: nil)
        }

        guard !snapshot.variables.isEmpty else { return }
        let verifier = envStatusVerifier
        Task { @MainActor [weak self] in
            let verified = await Task.detached(priority: .utility) {
                verifier(snapshot)
            }.value
            guard let self, self.envProbeGeneration == generation else { return }
            self.envStatuses = verified
        }
    }
}
