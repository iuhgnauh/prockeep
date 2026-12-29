import Foundation

public enum EnvSyncState: String, Codable, Sendable, Equatable {
    case active
    case drifted
    case disabled
}

public struct EnvItemStatus: Codable, Sendable, Equatable, Identifiable {
    public var id: String { item.key }
    public var item: EnvItem
    public var state: EnvSyncState
    public var launchctlValue: String?

    public init(item: EnvItem, state: EnvSyncState, launchctlValue: String? = nil) {
        self.item = item
        self.state = state
        self.launchctlValue = launchctlValue
    }
}

public enum EnvPlanner {
    public static func escapePosixValue(_ value: String) -> String {
        if value.isEmpty { return "''" }
        let escaped = value.replacingOccurrences(of: "'", with: "'\"'\"'")
        return "'\(escaped)'"
    }

    public static func escapeFishValue(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    public static func expandLaunchctlValue(_ value: String, currentEnv: [String: String] = ProcessInfo.processInfo.environment) -> String {
        var result = value
        if result.hasPrefix("~/") || result == "~" {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            result = result == "~" ? home : home + String(result.dropFirst())
        }
        // Replace $VAR or ${VAR} references if present in currentEnv
        let pattern = "\\$\\{([A-Za-z_][A-Za-z0-9_]*)\\}|\\$([A-Za-z_][A-Za-z0-9_]*)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return result
        }
        let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
        let matches = regex.matches(in: result, range: nsRange).reversed()
        var mutable = result
        for match in matches {
            let keyRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let fullRange = Range(match.range, in: mutable),
                  let swiftKeyRange = Range(keyRange, in: mutable) else { continue }
            let key = String(mutable[swiftKeyRange])
            if let replacement = currentEnv[key] {
                mutable.replaceSubrange(fullRange, with: replacement)
            }
        }
        return mutable
    }

    public static func generateExportScript(from config: EnvConfig, shell: String = "zsh") -> String {
        let enabled = config.variables.filter { $0.enabled && EnvItem.isValidKey($0.key) }
        if shell == "fish" {
            return enabled.map { item in
                let expanded = expandLaunchctlValue(item.value)
                return "set -gx \(item.key) \(escapeFishValue(expanded))"
            }.joined(separator: "\n")
        }
        return enabled.map { item in
            let expanded = expandLaunchctlValue(item.value)
            return "export \(item.key)=\(escapePosixValue(expanded))"
        }.joined(separator: "\n")
    }

    public static func calculateLaunchctlDiff(
        previous: EnvConfig,
        current: EnvConfig
    ) -> (toSet: [String: String], toUnset: [String]) {
        let prevEnabled = previous.enabledDictionary()
        let currEnabled = current.enabledDictionary()

        var toSet: [String: String] = [:]
        var toUnset: [String] = []

        for (key, value) in currEnabled {
            toSet[key] = expandLaunchctlValue(value)
        }
        for key in prevEnabled.keys where currEnabled[key] == nil {
            toUnset.append(key)
        }
        return (toSet, toUnset.sorted())
    }

    public static func getLaunchctlEnv(_ key: String) -> String? {
        guard EnvItem.isValidKey(key) else { return nil }
        let res = ProcessTable.runSync(
            executable: "/bin/launchctl",
            arguments: ["getenv", key],
            captureOutput: true
        )
        guard res.exitStatus == 0,
              let raw = String(data: res.output, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    public static func setLaunchctlEnv(key: String, value: String) -> Bool {
        guard EnvItem.isValidKey(key) else { return false }
        let expanded = expandLaunchctlValue(value)
        let res = ProcessTable.runSync(
            executable: "/bin/launchctl",
            arguments: ["setenv", key, expanded]
        )
        return res.exitStatus == 0
    }

    @discardableResult
    public static func unsetLaunchctlEnv(key: String) -> Bool {
        guard EnvItem.isValidKey(key) else { return false }
        let res = ProcessTable.runSync(
            executable: "/bin/launchctl",
            arguments: ["unsetenv", key]
        )
        return res.exitStatus == 0
    }

    public static func applyAllToLaunchctl(previous: EnvConfig? = nil, current: EnvConfig) -> (applied: Int, unset: Int, failed: [String]) {
        var applied = 0
        var unsetCount = 0
        var failed: [String] = []

        if let previous {
            let diff = calculateLaunchctlDiff(previous: previous, current: current)
            for key in diff.toUnset {
                if unsetLaunchctlEnv(key: key) {
                    unsetCount += 1
                } else {
                    failed.append(key)
                }
            }
        }

        for item in current.variables where EnvItem.isValidKey(item.key) {
            if item.enabled {
                if setLaunchctlEnv(key: item.key, value: item.value) {
                    applied += 1
                } else {
                    failed.append(item.key)
                }
            } else if previous == nil {
                if unsetLaunchctlEnv(key: item.key) {
                    unsetCount += 1
                }
            }
        }
        return (applied, unsetCount, failed)
    }

    public static func verifyLaunchctlStatus(for config: EnvConfig) -> [EnvItemStatus] {
        config.variables.map { item in
            let currentLaunchctl = getLaunchctlEnv(item.key)
            if !item.enabled {
                let state: EnvSyncState = currentLaunchctl == nil ? .disabled : .drifted
                return EnvItemStatus(item: item, state: state, launchctlValue: currentLaunchctl)
            }
            let expected = expandLaunchctlValue(item.value)
            let state: EnvSyncState = (currentLaunchctl == expected) ? .active : .drifted
            return EnvItemStatus(item: item, state: state, launchctlValue: currentLaunchctl)
        }
    }
}
