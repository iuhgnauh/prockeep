import Foundation

public struct GeneralConfig: Codable, Sendable, Equatable {
    public var launchAtLogin: Bool
    public var hideDockIconWhenClosed: Bool
    public var showMenuBarIcon: Bool
    public var appearance: String
    public var language: String
    public var autoSyncCliOnLaunch: Bool

    public init(
        launchAtLogin: Bool = false,
        hideDockIconWhenClosed: Bool = true,
        showMenuBarIcon: Bool = false,
        appearance: String = "system",
        language: String = "system",
        autoSyncCliOnLaunch: Bool = true
    ) {
        self.launchAtLogin = launchAtLogin
        self.hideDockIconWhenClosed = hideDockIconWhenClosed
        self.showMenuBarIcon = showMenuBarIcon
        self.appearance = appearance
        self.language = language
        self.autoSyncCliOnLaunch = autoSyncCliOnLaunch
    }

    private enum CodingKeys: String, CodingKey {
        case launchAtLogin
        case hideDockIconWhenClosed
        case showMenuBarIcon
        case appearance
        case language
        case autoSyncCliOnLaunch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.hideDockIconWhenClosed = try c.decodeIfPresent(Bool.self, forKey: .hideDockIconWhenClosed) ?? true
        self.showMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? false
        self.appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "system"
        self.autoSyncCliOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoSyncCliOnLaunch) ?? true
    }
}

public struct ServicesConfig: Codable, Sendable, Equatable {
    public var crashRecoveryWatchdog: Bool
    public var healthPollIntervalSeconds: Double

    public init(
        crashRecoveryWatchdog: Bool = false,
        healthPollIntervalSeconds: Double = 3.0
    ) {
        self.crashRecoveryWatchdog = crashRecoveryWatchdog
        self.healthPollIntervalSeconds = max(1.0, healthPollIntervalSeconds)
    }

    private enum CodingKeys: String, CodingKey {
        case crashRecoveryWatchdog
        case healthPollIntervalSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.crashRecoveryWatchdog = try c.decodeIfPresent(Bool.self, forKey: .crashRecoveryWatchdog) ?? false
        let interval = try c.decodeIfPresent(Double.self, forKey: .healthPollIntervalSeconds) ?? 3.0
        self.healthPollIntervalSeconds = max(1.0, interval)
    }
}

public struct ClamshellConfig: Codable, Sendable, Equatable {
    public var pauseOnBattery: Bool
    /// Auto-off duration in minutes (0 disables automatic turn-off).
    public var autoOffMinutes: Int

    public init(pauseOnBattery: Bool = true, autoOffMinutes: Int = 0) {
        self.pauseOnBattery = pauseOnBattery
        self.autoOffMinutes = max(0, autoOffMinutes)
    }

    private enum CodingKeys: String, CodingKey {
        case pauseOnBattery
        case autoOffMinutes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.pauseOnBattery = try c.decodeIfPresent(Bool.self, forKey: .pauseOnBattery) ?? true
        self.autoOffMinutes = max(0, try c.decodeIfPresent(Int.self, forKey: .autoOffMinutes) ?? 0)
    }
}

public struct ShortcutConfig: Codable, Sendable, Equatable {
    public static let shiftFlag: UInt = 1 << 17
    public static let controlFlag: UInt = 1 << 18
    public static let optionFlag: UInt = 1 << 19
    public static let commandFlag: UInt = 1 << 20
    public static let deviceIndependentMask: UInt = shiftFlag | controlFlag | optionFlag | commandFlag

    public var keyCode: UInt16?
    public var modifiers: UInt

    public init(keyCode: UInt16? = nil, modifiers: UInt = 0) {
        self.keyCode = keyCode
        self.modifiers = modifiers & Self.deviceIndependentMask
    }

    public var isConfigured: Bool {
        keyCode != nil && modifiers != 0
    }

    public func matches(eventKeyCode: UInt16, eventModifierFlags: UInt) -> Bool {
        guard let keyCode else { return false }
        let normalized = eventModifierFlags & Self.deviceIndependentMask
        return keyCode == eventKeyCode && modifiers == normalized
    }

    public var displayString: String {
        guard let keyCode else { return "" }
        var prefix = ""
        if (modifiers & Self.controlFlag) != 0 { prefix += "⌃" }
        if (modifiers & Self.optionFlag) != 0 { prefix += "⌥" }
        if (modifiers & Self.shiftFlag) != 0 { prefix += "⇧" }
        if (modifiers & Self.commandFlag) != 0 { prefix += "⌘" }
        return prefix + Self.keyLabel(for: keyCode)
    }

    public static func keyLabel(for keyCode: UInt16) -> String {
        let mapping: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
            11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
            27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
            36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
            45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫", 53: "⎋",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
        ]
        return mapping[keyCode] ?? "Key(\(keyCode))"
    }

    private enum CodingKeys: String, CodingKey {
        case keyCode
        case modifiers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.keyCode = try c.decodeIfPresent(UInt16.self, forKey: .keyCode)
        let rawMods = try c.decodeIfPresent(UInt.self, forKey: .modifiers) ?? 0
        self.modifiers = rawMods & Self.deviceIndependentMask
    }
}

public struct ShortcutsConfig: Codable, Sendable, Equatable {
    public var keepAwakeToggle: ShortcutConfig
    public var clamshellToggle: ShortcutConfig

    public init(
        keepAwakeToggle: ShortcutConfig = ShortcutConfig(),
        clamshellToggle: ShortcutConfig = ShortcutConfig()
    ) {
        self.keepAwakeToggle = keepAwakeToggle
        self.clamshellToggle = clamshellToggle
    }

    public var hasAnyConfigured: Bool {
        keepAwakeToggle.isConfigured || clamshellToggle.isConfigured
    }

    private enum CodingKeys: String, CodingKey {
        case keepAwakeToggle
        case clamshellToggle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ShortcutsConfig()
        self.keepAwakeToggle = try c.decodeIfPresent(ShortcutConfig.self, forKey: .keepAwakeToggle) ?? defaults.keepAwakeToggle
        self.clamshellToggle = try c.decodeIfPresent(ShortcutConfig.self, forKey: .clamshellToggle) ?? defaults.clamshellToggle
    }
}

public enum AppConfigError: Error, LocalizedError, Sendable, Equatable {
    case duplicateDaemonID(String)

    public var errorDescription: String? {
        switch self {
        case .duplicateDaemonID(let id):
            return "A service with ID \"\(id)\" already exists."
        }
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var general: GeneralConfig
    public var services: ServicesConfig
    public var launchAgentGuard: LaunchAgentGuardConfig
    public var clamshell: ClamshellConfig
    public var shortcuts: ShortcutsConfig
    public var daemons: [DaemonSpec]

    public init(
        schemaVersion: Int = AppConfig.currentSchemaVersion,
        general: GeneralConfig = GeneralConfig(),
        services: ServicesConfig = ServicesConfig(),
        launchAgentGuard: LaunchAgentGuardConfig = LaunchAgentGuardConfig(),
        clamshell: ClamshellConfig = ClamshellConfig(),
        shortcuts: ShortcutsConfig = ShortcutsConfig(),
        daemons: [DaemonSpec] = []
    ) {
        self.schemaVersion = schemaVersion
        self.general = general
        self.services = services
        self.launchAgentGuard = launchAgentGuard
        self.clamshell = clamshell
        self.shortcuts = shortcuts
        self.daemons = daemons
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case general
        case services
        case launchAgentGuard
        case clamshell
        case shortcuts
        case daemons
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        self.general = try c.decodeIfPresent(GeneralConfig.self, forKey: .general) ?? GeneralConfig()
        self.services = try c.decodeIfPresent(ServicesConfig.self, forKey: .services) ?? ServicesConfig()
        self.launchAgentGuard = try c.decodeIfPresent(LaunchAgentGuardConfig.self, forKey: .launchAgentGuard) ?? LaunchAgentGuardConfig()
        self.clamshell = try c.decodeIfPresent(ClamshellConfig.self, forKey: .clamshell) ?? ClamshellConfig()
        self.shortcuts = try c.decodeIfPresent(ShortcutsConfig.self, forKey: .shortcuts) ?? ShortcutsConfig()
        self.daemons = try c.decodeIfPresent([DaemonSpec].self, forKey: .daemons) ?? []
    }

    public static func load(from url: URL = XDGPaths.shared.configFile) -> AppConfig {
        PersistenceStore.loadJSON(AppConfig.self, from: url, defaultValue: { AppConfig() })
    }

    public func save(to url: URL = XDGPaths.shared.configFile) throws {
        try PersistenceStore.saveJSON(self, to: url)
    }

    @discardableResult
    public static func mutate(
        at url: URL = XDGPaths.shared.configFile,
        _ transform: (inout AppConfig) throws -> Void
    ) throws -> AppConfig {
        try PersistenceStore.mutate(AppConfig.self, at: url, defaultValue: { AppConfig() }, transform: transform)
    }

    public func daemon(for id: String) -> DaemonSpec? {
        daemons.first { $0.id == id }
    }

    public mutating func createDaemon(_ spec: DaemonSpec) throws {
        guard daemon(for: spec.id) == nil else {
            throw AppConfigError.duplicateDaemonID(spec.id)
        }
        daemons.append(spec)
    }

    public mutating func upsertDaemon(_ spec: DaemonSpec) {
        if let idx = daemons.firstIndex(where: { $0.id == spec.id }) {
            daemons[idx] = spec
        } else {
            daemons.append(spec)
        }
    }
}
