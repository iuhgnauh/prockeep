import Foundation

public struct ParsedCommandLine: Sendable, Equatable {
    public var id: String
    public var name: String
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String?
    public var configPath: String?
    public var environment: [String: String]
    public var healthCheckPort: Int?

    public init(
        id: String,
        name: String,
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        configPath: String? = nil,
        environment: [String: String] = [:],
        healthCheckPort: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.configPath = configPath
        self.environment = environment
        self.healthCheckPort = healthCheckPort
    }

    public func toDaemonSpec(
        startupPolicy: ServiceStartupPolicy = .always,
        restartPolicy: ServiceRestartPolicy = .onFailure,
        healthCheckPort: Int? = nil
    ) -> DaemonSpec {
        DaemonSpec(
            id: id,
            name: name,
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            configPath: configPath,
            environment: environment,
            restartPolicy: restartPolicy,
            startupPolicy: startupPolicy,
            healthCheckPort: healthCheckPort ?? self.healthCheckPort
        )
    }
}

public enum CommandLineParser {
    public enum ParseError: Error, LocalizedError, Equatable {
        case emptyCommand
        case unterminatedQuote
        case missingExecutable

        public var errorDescription: String? {
            switch self {
            case .emptyCommand: return "Command line is empty"
            case .unterminatedQuote: return "Command line has an unterminated quote"
            case .missingExecutable: return "No executable found after environment assignments"
            }
        }
    }

    public static func tokenize(_ input: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false

        for ch in input {
            if escaping {
                current.append(ch)
                escaping = false
                hasToken = true
                continue
            }

            if inSingleQuote {
                if ch == "'" {
                    inSingleQuote = false
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }

            if inDoubleQuote {
                if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inDoubleQuote = false
                } else {
                    current.append(ch)
                }
                hasToken = true
                continue
            }

            if ch == "\\" {
                escaping = true
                hasToken = true
            } else if ch == "'" {
                inSingleQuote = true
                hasToken = true
            } else if ch == "\"" {
                inDoubleQuote = true
                hasToken = true
            } else if ch.isWhitespace {
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
            } else {
                current.append(ch)
                hasToken = true
            }
        }

        if escaping {
            current.append("\\")
        }
        if inSingleQuote || inDoubleQuote {
            throw ParseError.unterminatedQuote
        }
        if hasToken {
            tokens.append(current)
        }
        return tokens
    }

    public static func parse(
        _ commandLine: String,
        extraSearchPaths: [String] = []
    ) throws -> ParsedCommandLine {
        let rawTokens = try tokenize(commandLine)
        guard !rawTokens.isEmpty else { throw ParseError.emptyCommand }

        var index = 0
        var env: [String: String] = [:]

        while index < rawTokens.count {
            let token = rawTokens[index]
            if index == 0 && token == "env" {
                index += 1
                continue
            }
            if let eqIdx = token.firstIndex(of: "="), eqIdx != token.startIndex {
                let key = String(token[..<eqIdx])
                if EnvItem.isValidKey(key) {
                    env[key] = String(token[token.index(after: eqIdx)...])
                    index += 1
                    continue
                }
            }
            if token == "nohup" || token == "exec" {
                index += 1
                continue
            }
            break
        }

        guard index < rawTokens.count else {
            throw ParseError.missingExecutable
        }

        let rawExec = rawTokens[index]
        let expandedExec = XDGPaths.expandTilde(rawExec)
        let resolvedExec = ServiceRecipes.resolveExecutable(named: expandedExec, extraPaths: extraSearchPaths)
            ?? expandedExec

        let args = Array(rawTokens[(index + 1)...]).map { XDGPaths.expandTilde($0) }
        let extracted = extractMetadata(from: args)
        let binaryName = URL(fileURLWithPath: resolvedExec).lastPathComponent
        let slug = sanitizeID(binaryName)
        let displayName = binaryName.isEmpty ? "Service" : binaryName.prefix(1).uppercased() + binaryName.dropFirst()

        return ParsedCommandLine(
            id: slug,
            name: displayName,
            executable: resolvedExec,
            arguments: args,
            workingDirectory: extracted.workingDirectory,
            configPath: extracted.configPath,
            environment: env,
            healthCheckPort: extracted.healthCheckPort
        )
    }

    public static func sanitizeID(_ raw: String) -> String {
        let lower = raw.lowercased()
        var out = ""
        var lastWasDash = false
        for ch in lower {
            if (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") {
                out.append(ch)
                lastWasDash = false
            } else if !lastWasDash && !out.isEmpty {
                out.append("-")
                lastWasDash = true
            }
        }
        while out.last == "-" { out.removeLast() }
        return out.isEmpty ? "service" : out
    }

    private static func extractMetadata(from arguments: [String]) -> (workingDirectory: String?, configPath: String?, healthCheckPort: Int?) {
        var configPath: String?
        var workingDirectory: String?
        var healthCheckPort: Int?

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if (arg == "-c" || arg == "--config" || arg == "-f" || arg == "--config-file" || arg == "--conf"),
               i + 1 < arguments.count {
                configPath = configPath ?? arguments[i + 1]
                i += 2
                continue
            }
            if let eqVal = valueAfterPrefix(arg, prefixes: ["--config=", "--config-file=", "--conf="]) {
                configPath = configPath ?? eqVal
                i += 1
                continue
            }
            if (arg == "-d" || arg == "--dir" || arg == "--workdir" || arg == "--working-dir" || arg == "-C"),
               i + 1 < arguments.count {
                workingDirectory = workingDirectory ?? arguments[i + 1]
                i += 2
                continue
            }
            if let eqVal = valueAfterPrefix(arg, prefixes: ["--dir=", "--workdir=", "--working-dir="]) {
                workingDirectory = workingDirectory ?? eqVal
                i += 1
                continue
            }
            if (arg == "--port" || arg == "-p"), i + 1 < arguments.count,
               let parsedPort = validPort(arguments[i + 1]) {
                healthCheckPort = healthCheckPort ?? parsedPort
                i += 2
                continue
            }
            if let eqVal = valueAfterPrefix(arg, prefixes: ["--port=", "-p="]),
               let parsedPort = validPort(eqVal) {
                healthCheckPort = healthCheckPort ?? parsedPort
                i += 1
                continue
            }
            i += 1
        }
        return (workingDirectory, configPath, healthCheckPort)
    }

    private static func validPort(_ raw: String) -> Int? {
        guard let port = Int(raw), (1...65535).contains(port) else { return nil }
        return port
    }

    private static func valueAfterPrefix(_ arg: String, prefixes: [String]) -> String? {
        for prefix in prefixes where arg.hasPrefix(prefix) {
            return XDGPaths.expandTilde(String(arg.dropFirst(prefix.count)))
        }
        return nil
    }
}
