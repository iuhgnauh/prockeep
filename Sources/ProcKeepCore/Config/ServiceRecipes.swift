import Foundation

public struct ServiceRecipe: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let category: String
    public let binaryNames: [String]
    public let defaultArguments: [String]
    public let defaultConfigPath: String?
    public let defaultWorkingDirectory: String?
    public let defaultEnvironment: [String: String]
    public let defaultHealthPort: Int?

    public init(
        id: String,
        displayName: String,
        category: String,
        binaryNames: [String],
        defaultArguments: [String] = [],
        defaultConfigPath: String? = nil,
        defaultWorkingDirectory: String? = nil,
        defaultEnvironment: [String: String] = [:],
        defaultHealthPort: Int? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.category = category
        self.binaryNames = binaryNames
        self.defaultArguments = defaultArguments
        self.defaultConfigPath = defaultConfigPath
        self.defaultWorkingDirectory = defaultWorkingDirectory
        self.defaultEnvironment = defaultEnvironment
        self.defaultHealthPort = defaultHealthPort
    }

    public func makeDaemonSpec(resolvedExecutable: String? = nil) -> DaemonSpec {
        let exe = resolvedExecutable
            ?? ServiceRecipes.resolveExecutable(namedAnyOf: binaryNames)
            ?? "/opt/homebrew/bin/\(binaryNames.first ?? id)"
        return DaemonSpec(
            id: id,
            name: displayName,
            description: category,
            executable: exe,
            arguments: defaultArguments.map(XDGPaths.expandTilde),
            workingDirectory: defaultWorkingDirectory.map(XDGPaths.expandTilde),
            configPath: defaultConfigPath.map(XDGPaths.expandTilde),
            environment: defaultEnvironment,
            restartPolicy: .onFailure,
            startupPolicy: .manual,
            healthCheckPort: defaultHealthPort
        )
    }
}

public enum ServiceRecipes {
    public static let standardSearchPaths: [String] = [
        "/opt/homebrew/bin",
        "/opt/homebrew/sbin",
        "/usr/local/bin",
        "/usr/local/sbin",
        "\(NSHomeDirectory())/.local/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin"
    ]

    public static let all: [ServiceRecipe] = [
        ServiceRecipe(
            id: "ollama",
            displayName: "Ollama",
            category: "Local LLM",
            binaryNames: ["ollama"],
            defaultArguments: ["serve"],
            defaultEnvironment: ["OLLAMA_HOST": "127.0.0.1:11434"],
            defaultHealthPort: 11434
        ),
        ServiceRecipe(
            id: "caddy",
            displayName: "Caddy",
            category: "Web / Reverse Proxy",
            binaryNames: ["caddy"],
            defaultArguments: ["run", "--config", "~/.config/caddy/Caddyfile"],
            defaultConfigPath: "~/.config/caddy/Caddyfile",
            defaultWorkingDirectory: "~/.config/caddy"
        ),
        ServiceRecipe(
            id: "syncthing",
            displayName: "Syncthing",
            category: "File Sync",
            binaryNames: ["syncthing"],
            defaultArguments: ["--no-browser", "--no-restart"],
            defaultHealthPort: 8384
        ),
        ServiceRecipe(
            id: "cloudflared",
            displayName: "Cloudflared",
            category: "Tunnel",
            binaryNames: ["cloudflared"],
            defaultArguments: ["tunnel", "run"]
        ),
        ServiceRecipe(
            id: "redis",
            displayName: "Redis",
            category: "Cache / Store",
            binaryNames: ["redis-server"],
            defaultArguments: [],
            defaultHealthPort: 6379
        )
    ]

    public static func recipe(id: String) -> ServiceRecipe? {
        all.first { $0.id == id }
    }

    public static func resolveExecutable(named name: String, extraPaths: [String] = []) -> String? {
        resolveExecutable(namedAnyOf: [name], extraPaths: extraPaths)
    }

    public static func resolveExecutable(namedAnyOf names: [String], extraPaths: [String] = []) -> String? {
        let fm = FileManager.default
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        var searchDirs: [String] = []
        for dir in extraPaths + envPaths + standardSearchPaths where !dir.isEmpty {
            let expanded = XDGPaths.expandTilde(dir)
            if !searchDirs.contains(expanded) {
                searchDirs.append(expanded)
            }
        }

        for name in names where !name.isEmpty {
            if name.contains("/") {
                let expanded = XDGPaths.expandTilde(name)
                if fm.isExecutableFile(atPath: expanded) {
                    return expanded
                }
                continue
            }
            for dir in searchDirs {
                let candidate = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}
