import Foundation

public enum ServiceRestartPolicy: String, Codable, Sendable, CaseIterable {
    case never
    case onFailure
}

/// Controls how a managed service behaves when ProcKeep launches.
public enum ServiceStartupPolicy: String, Codable, Sendable, CaseIterable {
    case manual
    case always
    case restore
}

public struct DaemonSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var description: String
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String?
    public var configPath: String?
    public var environment: [String: String]
    public var restartPolicy: ServiceRestartPolicy
    public var startupPolicy: ServiceStartupPolicy
    public var healthCheckPort: Int?
    public var updateCommand: String?
    public var preventSleep: Bool

    public init(
        id: String,
        name: String,
        description: String = "",
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        configPath: String? = nil,
        environment: [String: String] = [:],
        restartPolicy: ServiceRestartPolicy = .onFailure,
        startupPolicy: ServiceStartupPolicy = .manual,
        healthCheckPort: Int? = nil,
        updateCommand: String? = nil,
        preventSleep: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.configPath = configPath
        self.environment = environment
        self.restartPolicy = restartPolicy
        self.startupPolicy = startupPolicy
        self.healthCheckPort = healthCheckPort
        self.updateCommand = updateCommand
        self.preventSleep = preventSleep
    }

    public var resolvedExecutable: String {
        XDGPaths.expandTilde(executable)
    }

    public var resolvedWorkingDirectory: String? {
        guard let workingDirectory, !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return XDGPaths.expandTilde(workingDirectory)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case executable
        case arguments
        case workingDirectory
        case configPath
        case environment
        case restartPolicy
        case startupPolicy
        case healthCheckPort
        case updateCommand
        case preventSleep
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.executable = try c.decode(String.self, forKey: .executable)
        self.arguments = try c.decodeIfPresent([String].self, forKey: .arguments) ?? []
        self.workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        self.configPath = try c.decodeIfPresent(String.self, forKey: .configPath)
        self.environment = try c.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        self.restartPolicy = try c.decodeIfPresent(ServiceRestartPolicy.self, forKey: .restartPolicy) ?? .onFailure
        self.startupPolicy = try c.decodeIfPresent(ServiceStartupPolicy.self, forKey: .startupPolicy) ?? .manual
        self.healthCheckPort = try c.decodeIfPresent(Int.self, forKey: .healthCheckPort)
        self.updateCommand = try c.decodeIfPresent(String.self, forKey: .updateCommand)
        self.preventSleep = try c.decodeIfPresent(Bool.self, forKey: .preventSleep) ?? false
    }
}
