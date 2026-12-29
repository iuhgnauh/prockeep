import Foundation

extension CommandDispatcher {
    func handleSettingsSet(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        let requestedLaunchAtLogin = params["launchAtLogin"]?.boolValue
        _ = try AppConfig.mutate(at: paths.configFile) { config in
            if let value = params["hideDockIconWhenClosed"]?.boolValue {
                config.general.hideDockIconWhenClosed = value
            }
            if let value = params["showMenuBarIcon"]?.boolValue {
                config.general.showMenuBarIcon = value
            }
            if let value = params["appearance"]?.stringValue, ["system", "light", "dark"].contains(value) {
                config.general.appearance = value
            }
            if let value = params["language"]?.stringValue, ["system", "en", "zh-Hans"].contains(value) {
                config.general.language = value
            }
            if let value = params["watchNewAgents"]?.boolValue {
                config.launchAgentGuard.watchNewAgents = value
            }
        }

        if let requestedLaunchAtLogin {
            guard let onSetLaunchAtLogin = hooks.onSetLaunchAtLogin else {
                throw RPCError(
                    code: RPCErrorCode.preconditionFailed,
                    message: "Changing launch at login requires the running ProcKeep app"
                )
            }
            _ = try await onSetLaunchAtLogin(requestedLaunchAtLogin)
        }
        await hooks.onReloadConfig?()
        let config = AppConfig.load(from: paths.configFile)
        return [
            "hideDockIconWhenClosed": AnyCodable(config.general.hideDockIconWhenClosed),
            "showMenuBarIcon": AnyCodable(config.general.showMenuBarIcon),
            "appearance": AnyCodable(config.general.appearance),
            "language": AnyCodable(config.general.language),
            "launchAtLogin": AnyCodable(config.general.launchAtLogin),
            "watchNewAgents": AnyCodable(config.launchAgentGuard.watchNewAgents)
        ]
    }

    func handleEnvList() -> [[String: AnyCodable]] {
        let envConfig = EnvConfig.load(from: paths.envFile)
        let statuses = EnvPlanner.verifyLaunchctlStatus(for: envConfig)
        return statuses.map { status in
            [
                "key": AnyCodable(status.item.key),
                "value": AnyCodable(status.item.isSensitive ? status.item.maskedValue : status.item.value),
                "sensitive": AnyCodable(status.item.isSensitive),
                "enabled": AnyCodable(status.item.enabled),
                "note": AnyCodable(status.item.note),
                "syncState": AnyCodable(status.state.rawValue)
            ]
        }
    }

    func handleEnvSet(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let key = params["key"]?.stringValue, EnvItem.isValidKey(key) else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Invalid environment variable key")
        }
        let value = params["value"]?.stringValue ?? ""
        let enabled = params["enabled"]?.boolValue ?? true
        let note = params["note"]?.stringValue ?? ""

        try EnvConfig.mutate(at: paths.envFile) { envConfig in
            if let index = envConfig.variables.firstIndex(where: { $0.key == key }) {
                envConfig.variables[index].value = value
                envConfig.variables[index].enabled = enabled
                if params["note"] != nil { envConfig.variables[index].note = note }
            } else {
                envConfig.variables.append(EnvItem(key: key, value: value, enabled: enabled, note: note))
            }
        }

        let synced = enabled ? EnvPlanner.setLaunchctlEnv(key: key, value: value) : EnvPlanner.unsetLaunchctlEnv(key: key)
        await hooks.onReloadConfig?()
        return ["key": AnyCodable(key), "enabled": AnyCodable(enabled), "synced": AnyCodable(synced)]
    }

    func handleEnvUnset(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let key = params["key"]?.stringValue, EnvItem.isValidKey(key) else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Invalid key")
        }
        try EnvConfig.mutate(at: paths.envFile) { envConfig in
            envConfig.variables.removeAll { $0.key == key }
        }
        let unset = EnvPlanner.unsetLaunchctlEnv(key: key)
        await hooks.onReloadConfig?()
        return ["key": AnyCodable(key), "unset": AnyCodable(unset)]
    }

    func handleEnvApply() async -> [String: AnyCodable] {
        let envConfig = EnvConfig.load(from: paths.envFile)
        let result = EnvPlanner.applyAllToLaunchctl(current: envConfig)
        await hooks.onReloadConfig?()
        return [
            "applied": AnyCodable(result.applied),
            "unset": AnyCodable(result.unset),
            "failed": AnyCodable(result.failed.map { AnyCodable($0) })
        ]
    }
}
