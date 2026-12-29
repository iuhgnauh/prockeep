import Foundation
import ProcKeepCore

@main
struct ProcKeepCLI {
    static let version = AppIdentity.version

    struct ParsedGlobalOptions: Equatable {
        var jsonOutput = false
        var offlineOnly = false
        var nonInteractive = false
        var socketOverride: String?
        var commandArgs: [String] = []
    }

    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let jsonRequestedEarly = rawArgs.contains("--json")
        let global: ParsedGlobalOptions
        do {
            global = try extractGlobalOptions(from: rawArgs)
        } catch {
            emitError(error, json: jsonRequestedEarly)
            Foundation.exit(1)
        }

        guard let first = global.commandArgs.first else {
            print(CLIHelp.usage())
            return
        }

        if first == "--help" || first == "-h" {
            print(CLIHelp.usage())
            return
        }
        if first == "help" {
            let topic = global.commandArgs.dropFirst().first
            print(CLIHelp.usage(for: topic))
            return
        }
        if first == "--version" || first == "-v" || first == "version" {
            if global.jsonOutput {
                CLIFormatters.printJSON(AnyCodable(["name": AnyCodable(AppIdentity.cliName), "version": AnyCodable(version)]))
            } else {
                print("\(AppIdentity.cliName) \(version)")
            }
            return
        }

        let restArgs = Array(global.commandArgs.dropFirst())
        if first == "svc" && restArgs.first == "add" {
            if isServiceAddHelpRequested(Array(restArgs.dropFirst())) {
                printServiceAddUsage()
                return
            }
        } else if restArgs.contains("--help") || restArgs.contains("-h") {
            print(CLIHelp.usage(for: first))
            return
        }

        let paths = XDGPaths.shared
        let socketURL = global.socketOverride.map { URL(fileURLWithPath: $0) } ?? paths.rpcSocketURL

        do {
            try await handleCommand(
                args: global.commandArgs,
                jsonOutput: global.jsonOutput,
                offlineOnly: global.offlineOnly,
                nonInteractive: global.nonInteractive,
                socketURL: socketURL,
                paths: paths
            )
        } catch {
            emitError(error, json: global.jsonOutput)
            Foundation.exit(1)
        }
    }

    private static func emitError(_ error: Error, json: Bool) {
        if json {
            let code: AnyCodable
            let message: String
            if let rpcErr = error as? RPCError {
                code = AnyCodable(rpcErr.code)
                message = rpcErr.message
            } else if error is ParseIssue {
                code = AnyCodable(RPCErrorCode.invalidParams)
                message = error.localizedDescription
            } else {
                code = AnyCodable(RPCErrorCode.internalError)
                message = error.localizedDescription
            }
            let payload = AnyCodable([
                "error": AnyCodable([
                    "code": code,
                    "message": AnyCodable(message)
                ])
            ])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(payload),
               let str = String(data: data, encoding: .utf8) {
                fputs(str + "\n", stderr)
                return
            }
        }
        fputs("Error: \(error.localizedDescription)\n", stderr)
    }

    static func extractGlobalOptions(from rawArgs: [String]) throws -> ParsedGlobalOptions {
        let valueFlags: Set<String> = [
            "--recipe", "--command", "--id", "--name", "--workdir", "--config",
            "--restart-policy", "--port", "--startup", "--lines", "--label",
            "--note", "--shell", "--update-command",
            "--hide-dock", "--menu-bar", "--appearance", "--launch-at-login", "--language", "--watch-agents",
            "--pause-on-battery", "--auto-off-minutes"
        ]

        var result = ParsedGlobalOptions()
        var command: String?
        var subcommand: String?
        var positionalAfterSubcommand = 0
        var stopGlobalExtraction = false
        var idx = 0

        while idx < rawArgs.count {
            let arg = rawArgs[idx]
            if stopGlobalExtraction {
                result.commandArgs.append(arg)
                idx += 1
                continue
            }

            if arg == "--" {
                if command == "svc" && subcommand == "add" {
                    result.commandArgs.append("--")
                }
                stopGlobalExtraction = true
                idx += 1
                continue
            }

            if arg == "--json" {
                result.jsonOutput = true
                idx += 1
                continue
            }
            if arg == "--offline" {
                result.offlineOnly = true
                idx += 1
                continue
            }
            if arg == "--non-interactive" {
                result.nonInteractive = true
                idx += 1
                continue
            }
            if arg == "--socket" {
                guard idx + 1 < rawArgs.count else {
                    throw ParseIssue.invalid("Missing value for --socket")
                }
                result.socketOverride = rawArgs[idx + 1]
                idx += 2
                continue
            }

            if valueFlags.contains(arg), idx + 1 < rawArgs.count {
                result.commandArgs.append(arg)
                result.commandArgs.append(rawArgs[idx + 1])
                idx += 2
                continue
            }

            result.commandArgs.append(arg)
            if command == nil {
                command = arg
            } else if subcommand == nil {
                subcommand = arg
            } else if !arg.hasPrefix("-") {
                positionalAfterSubcommand += 1
                if (command == "svc" && subcommand == "add")
                    || (command == "env" && subcommand == "set" && positionalAfterSubcommand >= 2) {
                    stopGlobalExtraction = true
                }
            }
            idx += 1
        }

        return result
    }

    private static func handleCommand(
        args: [String],
        jsonOutput: Bool,
        offlineOnly: Bool,
        nonInteractive: Bool,
        socketURL: URL,
        paths: XDGPaths
    ) async throws {
        guard let command = args.first else { return }
        let rest = Array(args.dropFirst())

        if command == "svc" && rest.first == "recipes" {
            if jsonOutput {
                let items = ServiceRecipes.all.map {
                    AnyCodable(["id": AnyCodable($0.id), "name": AnyCodable($0.displayName), "category": AnyCodable($0.category)])
                }
                CLIFormatters.printJSON(AnyCodable(items))
            } else {
                for r in ServiceRecipes.all {
                    let found = ServiceRecipes.resolveExecutable(namedAnyOf: r.binaryNames) ?? "not installed"
                    print("\(r.id.padding(toLength: 14, withPad: " ", startingAt: 0)) \(r.displayName) (\(r.category)) -> \(found)")
                }
            }
            return
        }

        if command == "svc" && rest.first == "add" {
            let addArgs = Array(rest.dropFirst())
            if isServiceAddHelpRequested(addArgs) {
                printServiceAddUsage()
                return
            }
        }

        var (method, params, requiresLiveApp) = try parseRPCInvocation(command: command, args: rest)
        if nonInteractive {
            params["nonInteractive"] = AnyCodable(true)
        }

        if offlineOnly, requiresLiveApp {
            throw ParseIssue.invalid("This command requires the running \(AppIdentity.appName) app and cannot run with --offline")
        }

        let response: RPCResponse
        if offlineOnly {
            response = await dispatchOffline(method: method, params: params, paths: paths)
        } else {
            let client = RPCClient(socketURL: socketURL)
            let timeout = rpcTimeout(method: method, params: params)
            do {
                response = try client.send(method: method, params: params, timeout: timeout)
            } catch let error as RPCClientError where error.serviceUnavailable {
                if requiresLiveApp {
                    guard try await ensureAppRunning(
                        socketURL: socketURL,
                        foreground: method == "ui.open"
                    ) else {
                        throw error
                    }
                    response = try client.send(method: method, params: params, timeout: timeout)
                } else {
                    response = await dispatchOffline(method: method, params: params, paths: paths)
                }
            }
        }

        if let err = response.error {
            throw err
        }
        guard let result = response.result else { return }

        if jsonOutput {
            CLIFormatters.printJSON(result)
        } else {
            CLIFormatters.printHuman(method: method, result: result)
        }

        if method == "reset", resetResultHasFailures(result) {
            fflush(stdout)
            Foundation.exit(1)
        }
    }

    static func resetResultHasFailures(_ result: AnyCodable) -> Bool {
        guard let dict = result.dictionaryValue else { return false }
        if dict["clamshellSleepRecovery"]?.dictionaryValue?["status"]?.stringValue == "failed" {
            return true
        }
        if let failures = dict["failures"]?.arrayValue, !failures.isEmpty {
            return true
        }
        if dict["stateLedgerPersisted"]?.boolValue == false {
            return true
        }
        return false
    }

    static func rpcTimeout(method: String, params: [String: AnyCodable]) -> TimeInterval {
        method == "svc.update" ? 600 : 5
    }

    private static func dispatchOffline(
        method: String,
        params: [String: AnyCodable],
        paths: XDGPaths
    ) async -> RPCResponse {
        let supervisor = ProcessSupervisor(paths: paths)
        var ledger = StateLedger.load(from: paths.stateFile)
        let config = AppConfig.load(from: paths.configFile)
        supervisor.adoptRunningProcesses(daemons: config.daemons, ledger: &ledger)
        supervisor.adoptKeepAwake(ledger: &ledger)
        let dispatcher = CommandDispatcher(paths: paths, supervisor: supervisor)
        return await dispatcher.dispatch(RPCRequest(method: method, params: params))
    }

    private static func ensureAppRunning(socketURL: URL, foreground: Bool) async throws -> Bool {
        guard let appURL = locateAppBundle() else {
            return false
        }
        let args = foreground ? [appURL.path] : ["-g", appURL.path]
        let status = ProcessTable.runSync(executable: "/usr/bin/open", arguments: args).exitStatus
        guard status == 0 else { return false }

        let client = RPCClient(socketURL: socketURL)
        for _ in 0..<40 {
            if client.isServerReachable() {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return client.isServerReachable()
    }

    private static func locateAppBundle() -> URL? {
        let fm = FileManager.default
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let maybeContents = exeURL.deletingLastPathComponent().deletingLastPathComponent()
        if maybeContents.lastPathComponent == "Contents" {
            let candidate = maybeContents.deletingLastPathComponent()
            if candidate.pathExtension == "app", fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            URL(fileURLWithPath: "/Applications/\(AppIdentity.appName).app"),
            home.appendingPathComponent("Applications/\(AppIdentity.appName).app"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/\(AppIdentity.appName).app")
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    // MARK: - Command Parser

    private enum ParseIssue: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let msg): return msg }
        }
    }

    static func parseRPCInvocation(
        command: String,
        args: [String]
    ) throws -> (method: String, params: [String: AnyCodable], requiresLiveApp: Bool) {
        switch command {
        case "status":
            return ("status", [:], false)
        case "ui":
            let rawSection = args.first
            let section = rawSection == "env" ? "environment" : rawSection
            return ("ui.open", section.map { ["section": AnyCodable($0)] } ?? [:], true)
        case "quit":
            return ("app.quit", [:], true)
        case "doctor":
            return ("doctor", [:], false)
        case "awake":
            let sub = args.first ?? "status"
            switch sub {
            case "status": return ("awake.status", [:], false)
            case "on": return ("awake.on", [:], true)
            case "off": return ("awake.off", [:], true)
            case "toggle": return ("awake.toggle", [:], true)
            default: throw ParseIssue.invalid("Usage: prockeep awake [status|on|off|toggle]")
            }
        case "clamshell":
            let sub = args.first ?? "status"
            let rest = Array(args.dropFirst())
            switch sub {
            case "status": return ("clamshell.status", [:], false)
            case "on": return ("clamshell.on", [:], true)
            case "off": return ("clamshell.off", [:], false)
            case "toggle": return ("clamshell.toggle", [:], true)
            case "config":
                var params: [String: AnyCodable] = [:]
                if let raw = optionValue("--pause-on-battery", in: rest) {
                    switch raw.lowercased() {
                    case "true": params["pauseOnBattery"] = AnyCodable(true)
                    case "false": params["pauseOnBattery"] = AnyCodable(false)
                    default:
                        throw ParseIssue.invalid("Invalid --pause-on-battery value '\(raw)'. Expected true or false")
                    }
                } else if rest.contains("--pause-on-battery") {
                    throw ParseIssue.invalid("Missing value for --pause-on-battery")
                }
                if let rawMin = optionValue("--auto-off-minutes", in: rest) {
                    guard let minutes = Int(rawMin), minutes >= 0 else {
                        throw ParseIssue.invalid("Invalid --auto-off-minutes value '\(rawMin)'. Expected integer >= 0")
                    }
                    params["autoOffMinutes"] = AnyCodable(minutes)
                } else if rest.contains("--auto-off-minutes") {
                    throw ParseIssue.invalid("Missing value for --auto-off-minutes")
                }
                guard !params.isEmpty else {
                    throw ParseIssue.invalid("Usage: prockeep clamshell config [--pause-on-battery <true|false>] [--auto-off-minutes <0|N>]")
                }
                return ("clamshell.config", params, false)
            case "setup": return ("clamshell.setup", [:], false)
            case "remove-helper": return ("clamshell.removeHelper", [:], false)
            default: throw ParseIssue.invalid("Usage: prockeep clamshell [status|on|off|toggle|config|setup|remove-helper]")
            }
        case "svc":
            return try parseServiceCommand(args)
        case "agents":
            return try parseAgentsCommand(args)
        case "env":
            return try parseEnvCommand(args)
        case "settings":
            return try parseSettingsCommand(args)
        case "reset":
            return parseResetCommand(args)
        default:
            throw ParseIssue.invalid("Unknown command '\(command)'. Run 'prockeep --help' for usage.")
        }
    }

    private static func parseServiceCommand(_ args: [String]) throws -> (String, [String: AnyCodable], Bool) {
        guard let sub = args.first else {
            return ("svc.list", [:], false)
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            return ("svc.list", [:], false)
        case "start", "stop", "restart", "update":
            guard let id = rest.first else { throw ParseIssue.invalid("Usage: prockeep svc \(sub) <id>") }
            return ("svc.\(sub)", ["id": AnyCodable(id)], true)
        case "remove", "rm":
            guard let id = rest.first else { throw ParseIssue.invalid("Usage: prockeep svc remove <id>") }
            return ("svc.remove", ["id": AnyCodable(id)], true)
        case "logs":
            guard let id = rest.first else { throw ParseIssue.invalid("Usage: prockeep svc logs <id> [--lines n]") }
            var params: [String: AnyCodable] = ["id": AnyCodable(id)]
            if let linesRaw = optionValue("--lines", in: rest) {
                guard let lines = Int(linesRaw), lines > 0 else {
                    throw ParseIssue.invalid("--lines requires a positive integer")
                }
                params["lines"] = AnyCodable(lines)
            } else if rest.contains("--lines") {
                throw ParseIssue.invalid("Missing value for --lines")
            }
            return ("svc.logs", params, false)
        case "import-agents":
            let apply = rest.contains("--apply")
            let bootout = rest.contains("--bootout")
            let labels = try repeatedOptionValues("--label", in: rest)
            if apply {
                guard !labels.isEmpty else {
                    throw ParseIssue.invalid("svc import-agents --apply requires at least one explicit --label")
                }
                let params: [String: AnyCodable] = [
                    "scanOnly": AnyCodable(false),
                    "labels": AnyCodable(labels),
                    "bootout": AnyCodable(bootout)
                ]
                return (RPCMethod.importAgents, params, true)
            }
            if !labels.isEmpty {
                throw ParseIssue.invalid("--label requires --apply")
            }
            let params: [String: AnyCodable] = [
                "scanOnly": AnyCodable(true),
                "bootout": AnyCodable(bootout)
            ]
            return (RPCMethod.importAgents, params, false)
        case "add":
            return try parseServiceAdd(rest)
        default:
            throw ParseIssue.invalid("Unknown svc subcommand '\(sub)'")
        }
    }

    private static func parseServiceAdd(_ args: [String]) throws -> (String, [String: AnyCodable], Bool) {
        var params: [String: AnyCodable] = [:]
        var positional: [String] = []
        var passthrough: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" {
                passthrough = Array(args[(i + 1)...])
                break
            }
            switch a {
            case "--recipe", "--command", "--id", "--name", "--workdir", "--config", "--update-command":
                guard i + 1 < args.count, args[i + 1] != "--" else {
                    throw ParseIssue.invalid("Missing value for \(a)")
                }
                let key = switch a {
                case "--recipe": "recipe"
                case "--command": "command"
                case "--id": "id"
                case "--name": "name"
                case "--workdir": "workingDirectory"
                case "--config": "configPath"
                default: "updateCommand"
                }
                params[key] = AnyCodable(args[i + 1])
                i += 2
            case "--restart-policy":
                guard i + 1 < args.count, ServiceRestartPolicy(rawValue: args[i + 1]) != nil else {
                    throw ParseIssue.invalid("--restart-policy must be never or onFailure")
                }
                params["restartPolicy"] = AnyCodable(args[i + 1])
                i += 2
            case "--port":
                guard i + 1 < args.count, let port = Int(args[i + 1]), (1...65535).contains(port) else {
                    throw ParseIssue.invalid("--port requires an integer between 1 and 65535")
                }
                params["healthCheckPort"] = AnyCodable(port)
                i += 2
            case "--startup":
                guard i + 1 < args.count, ServiceStartupPolicy(rawValue: args[i + 1]) != nil else {
                    throw ParseIssue.invalid("--startup must be manual, always, or restore")
                }
                params["startupPolicy"] = AnyCodable(args[i + 1])
                i += 2
            case "--prevent-sleep":
                params["preventSleep"] = AnyCodable(true)
                i += 1
            default:
                positional.append(a)
                i += 1
            }
        }

        if params["recipe"] == nil && params["command"] == nil {
            let values = positional + passthrough
            guard let exe = values.first else {
                throw ParseIssue.invalid("Provide --recipe, --command, or <executable> [args...]")
            }
            params["executable"] = AnyCodable(exe)
            params["arguments"] = AnyCodable(Array(values.dropFirst()).map { AnyCodable($0) })
        } else if !passthrough.isEmpty {
            throw ParseIssue.invalid("Arguments after -- require an executable, not --recipe or --command")
        }
        return ("svc.add", params, false)
    }

    private static func isServiceAddHelpRequested(_ args: [String]) -> Bool {
        let valueFlags: Set<String> = [
            "--recipe", "--command", "--id", "--name", "--workdir", "--config",
            "--update-command", "--restart-policy", "--port", "--startup"
        ]
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" { return false }
            if arg == "--help" || arg == "-h" { return true }
            if valueFlags.contains(arg) { i += 2; continue }
            if !arg.hasPrefix("-") { return false }
            i += 1
        }
        return false
    }

    private static func printServiceAddUsage() {
        print("""
        Usage:
          prockeep svc add --command "<cmd>" [options]
          prockeep svc add --recipe <id> [options]
          prockeep svc add [options] [--] <executable> [args...]

        Options:
          --id <id>                       Service identifier
          --name <name>                   Display name
          --workdir <path>                Working directory
          --config <path>                 Config file path
          --update-command "<cmd>"        Update command (executable plus arguments)
          --port <1-65535>                Health check port
          --startup <manual|always|restore>
          --restart-policy <never|onFailure>
          --prevent-sleep                 Keep system awake while this service is running
        """)
    }

    private static func parseEnvCommand(_ args: [String]) throws -> (String, [String: AnyCodable], Bool) {
        guard let sub = args.first else { return ("env.list", [:], false) }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            return ("env.list", [:], false)
        case "set":
            guard rest.count >= 2 else { throw ParseIssue.invalid("Usage: prockeep env set <KEY> <VALUE> [--note <text>] [--disabled]") }
            var params: [String: AnyCodable] = [
                "key": AnyCodable(rest[0]),
                "value": AnyCodable(rest[1]),
                "enabled": AnyCodable(!rest.contains("--disabled"))
            ]
            if let note = optionValue("--note", in: rest) {
                params["note"] = AnyCodable(note)
            }
            return ("env.set", params, false)
        case "unset", "rm":
            guard let key = rest.first else { throw ParseIssue.invalid("Usage: prockeep env unset <KEY>") }
            return ("env.unset", ["key": AnyCodable(key)], false)
        case "apply":
            return ("env.apply", [:], false)
        case "export":
            let shell = optionValue("--shell", in: rest) ?? "zsh"
            return ("env.export", ["shell": AnyCodable(shell)], false)
        default:
            throw ParseIssue.invalid("Unknown env subcommand '\(sub)'")
        }
    }

    private static func parseAgentsCommand(_ args: [String]) throws -> (String, [String: AnyCodable], Bool) {
        guard let sub = args.first else {
            return ("agents.list", ["includeSystem": AnyCodable(true)], false)
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            let includeSystem = !rest.contains("--user-only")
            return ("agents.list", ["includeSystem": AnyCodable(includeSystem)], false)
        case "blocked":
            return ("agents.blocked", [:], false)
        case "block":
            guard let label = rest.first, !label.hasPrefix("-") else {
                throw ParseIssue.invalid("Usage: prockeep agents block <label>")
            }
            return ("agents.block", ["label": AnyCodable(label)], false)
        case "unblock":
            guard let label = rest.first, !label.hasPrefix("-") else {
                throw ParseIssue.invalid("Usage: prockeep agents unblock <label>")
            }
            return ("agents.unblock", ["label": AnyCodable(label)], false)
        case "ack":
            if rest.contains("--all") {
                return ("agents.ack", ["all": AnyCodable(true)], false)
            }
            guard let label = rest.first, !label.hasPrefix("-") else {
                throw ParseIssue.invalid("Usage: prockeep agents ack <label> | --all")
            }
            return ("agents.ack", ["label": AnyCodable(label)], false)
        default:
            throw ParseIssue.invalid("Unknown agents subcommand '\(sub)'. Run 'prockeep agents --help' for usage.")
        }
    }

    private static func parseSettingsCommand(_ args: [String]) throws -> (String, [String: AnyCodable], Bool) {
        var params: [String: AnyCodable] = [:]
        if let v = optionValue("--hide-dock", in: args) {
            params["hideDockIconWhenClosed"] = AnyCodable(v == "on" || v == "true")
        }
        if let v = optionValue("--menu-bar", in: args) {
            params["showMenuBarIcon"] = AnyCodable(v == "on" || v == "true")
        }
        if let v = optionValue("--appearance", in: args) {
            params["appearance"] = AnyCodable(v)
        }
        if let v = optionValue("--launch-at-login", in: args) {
            params["launchAtLogin"] = AnyCodable(v == "on" || v == "true")
        }
        if let v = optionValue("--language", in: args) {
            params["language"] = AnyCodable(v)
        }
        if let v = optionValue("--watch-agents", in: args) {
            params["watchNewAgents"] = AnyCodable(v == "on" || v == "true")
        }
        guard !params.isEmpty else {
            throw ParseIssue.invalid("Specify --hide-dock, --menu-bar, --appearance, --launch-at-login, --language, or --watch-agents")
        }
        return ("settings.set", params, params["launchAtLogin"] != nil)
    }

    private static func parseResetCommand(_ args: [String]) -> (String, [String: AnyCodable], Bool) {
        let params: [String: AnyCodable] = [
            "removeXdg": AnyCodable(args.contains("--remove-xdg")),
            "removeCli": AnyCodable(args.contains("--remove-cli")),
            "keepEnv": AnyCodable(args.contains("--keep-env"))
        ]
        return ("reset", params, false)
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func repeatedOptionValues(_ flag: String, in args: [String]) throws -> [String] {
        var values: [String] = []
        var seen = Set<String>()
        var i = 0
        while i < args.count {
            if args[i] == flag {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("-") else {
                    throw ParseIssue.invalid("Missing value for \(flag)")
                }
                let value = args[i + 1]
                if seen.insert(value).inserted {
                    values.append(value)
                }
                i += 2
            } else {
                i += 1
            }
        }
        return values
    }
}
