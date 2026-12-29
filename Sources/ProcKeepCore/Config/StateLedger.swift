import Foundation

public struct UIState: Codable, Sendable, Equatable {
    public var selectedSidebar: String?
    public var windowWidth: Double?
    public var windowHeight: Double?
    public var lastLoginSessionID: String?

    public init(
        selectedSidebar: String? = nil,
        windowWidth: Double? = nil,
        windowHeight: Double? = nil,
        lastLoginSessionID: String? = nil
    ) {
        self.selectedSidebar = selectedSidebar
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.lastLoginSessionID = lastLoginSessionID
    }
}

public struct SupervisedProcessRecord: Codable, Sendable, Equatable {
    public var pid: Int32
    public var startTimeSec: Int64
    public var executable: String

    public init(pid: Int32, startTimeSec: Int64, executable: String) {
        self.pid = pid
        self.startTimeSec = startTimeSec
        self.executable = executable
    }
}

public struct KeepAwakeState: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var pid: Int32?
    public var startedAt: Date?

    public init(enabled: Bool = false, pid: Int32? = nil, startedAt: Date? = nil) {
        self.enabled = enabled
        self.pid = pid
        self.startedAt = startedAt
    }
}

public struct SystemMutationsLedger: Codable, Sendable, Equatable {
    public var loginItemInstalled: Bool
    public var installedCliPath: String?
    public var clamshellDisabledByTool: Bool

    public init(
        loginItemInstalled: Bool = false,
        installedCliPath: String? = nil,
        clamshellDisabledByTool: Bool = false
    ) {
        self.loginItemInstalled = loginItemInstalled
        self.installedCliPath = installedCliPath
        self.clamshellDisabledByTool = clamshellDisabledByTool
    }

    private enum CodingKeys: String, CodingKey {
        case loginItemInstalled
        case installedCliPath
        case clamshellDisabledByTool
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.loginItemInstalled = try c.decodeIfPresent(Bool.self, forKey: .loginItemInstalled) ?? false
        self.installedCliPath = try c.decodeIfPresent(String.self, forKey: .installedCliPath)
        self.clamshellDisabledByTool = try c.decodeIfPresent(Bool.self, forKey: .clamshellDisabledByTool) ?? false
    }
}

public struct StateLedger: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var ui: UIState
    public var supervisedProcesses: [String: SupervisedProcessRecord]
    public var desiredRunningServices: [String]
    public var keepAwake: KeepAwakeState
    public var clamshellDesiredEnabled: Bool
    public var systemMutations: SystemMutationsLedger
    public var knownLaunchAgentLabels: [String]?

    public init(
        schemaVersion: Int = 1,
        ui: UIState = UIState(),
        supervisedProcesses: [String: SupervisedProcessRecord] = [:],
        desiredRunningServices: [String] = [],
        keepAwake: KeepAwakeState = KeepAwakeState(),
        clamshellDesiredEnabled: Bool = false,
        systemMutations: SystemMutationsLedger = SystemMutationsLedger(),
        knownLaunchAgentLabels: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.ui = ui
        self.supervisedProcesses = supervisedProcesses
        self.desiredRunningServices = Array(Set(desiredRunningServices)).sorted()
        self.keepAwake = keepAwake
        self.clamshellDesiredEnabled = clamshellDesiredEnabled
        self.systemMutations = systemMutations
        self.knownLaunchAgentLabels = knownLaunchAgentLabels.map(LaunchAgentGuardConfig.normalize)
    }

    public func isServiceDesiredRunning(_ id: String) -> Bool {
        desiredRunningServices.contains(id)
    }

    public mutating func setServiceDesiredRunning(_ id: String, running: Bool) {
        var set = Set(desiredRunningServices)
        if running {
            set.insert(id)
        } else {
            set.remove(id)
        }
        desiredRunningServices = set.sorted()
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case ui
        case supervisedProcesses
        case desiredRunningServices
        case keepAwake
        case clamshellDesiredEnabled
        case systemMutations
        case knownLaunchAgentLabels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.ui = try c.decodeIfPresent(UIState.self, forKey: .ui) ?? UIState()
        self.supervisedProcesses = try c.decodeIfPresent([String: SupervisedProcessRecord].self, forKey: .supervisedProcesses) ?? [:]
        self.desiredRunningServices = Array(Set(try c.decodeIfPresent([String].self, forKey: .desiredRunningServices) ?? [])).sorted()
        self.keepAwake = try c.decodeIfPresent(KeepAwakeState.self, forKey: .keepAwake) ?? KeepAwakeState()
        self.clamshellDesiredEnabled = try c.decodeIfPresent(Bool.self, forKey: .clamshellDesiredEnabled) ?? false
        self.systemMutations = try c.decodeIfPresent(SystemMutationsLedger.self, forKey: .systemMutations) ?? SystemMutationsLedger()
        self.knownLaunchAgentLabels = try c.decodeIfPresent([String].self, forKey: .knownLaunchAgentLabels).map(LaunchAgentGuardConfig.normalize)
    }

    public static func load(from url: URL = XDGPaths.shared.stateFile) -> StateLedger {
        PersistenceStore.loadJSON(
            StateLedger.self,
            from: url,
            dateDecodingStrategy: .iso8601,
            defaultValue: { StateLedger() }
        )
    }

    public func save(to url: URL = XDGPaths.shared.stateFile) throws {
        try PersistenceStore.saveJSON(self, to: url, dateEncodingStrategy: .iso8601)
    }

    @discardableResult
    public static func mutate(
        at url: URL = XDGPaths.shared.stateFile,
        _ transform: (inout StateLedger) throws -> Void
    ) throws -> StateLedger {
        try PersistenceStore.mutate(
            StateLedger.self,
            at: url,
            dateStrategy: (.iso8601, .iso8601),
            defaultValue: { StateLedger() },
            transform: transform
        )
    }
}
