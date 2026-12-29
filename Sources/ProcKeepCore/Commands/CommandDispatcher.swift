import Foundation

public struct CommandHooks: Sendable {
    public var onOpenUI: (@Sendable (String?) async -> Void)?
    public var onQuit: (@Sendable () async -> Void)?
    public var onReloadConfig: (@Sendable () async -> Void)?
    public var onKeepAwakeChanged: (@Sendable (Bool) async -> Void)?
    public var onClamshellChanged: (@Sendable (ClamshellStatusSnapshot) async -> Void)?
    public var onWillReset: (@Sendable () async -> Void)?
    public var onSetLaunchAtLogin: (@Sendable (Bool) async throws -> Bool)?
    public var onClamshellConfigReload: (@Sendable () async -> Void)?

    public init(
        onOpenUI: (@Sendable (String?) async -> Void)? = nil,
        onQuit: (@Sendable () async -> Void)? = nil,
        onReloadConfig: (@Sendable () async -> Void)? = nil,
        onKeepAwakeChanged: (@Sendable (Bool) async -> Void)? = nil,
        onClamshellChanged: (@Sendable (ClamshellStatusSnapshot) async -> Void)? = nil,
        onWillReset: (@Sendable () async -> Void)? = nil,
        onSetLaunchAtLogin: (@Sendable (Bool) async throws -> Bool)? = nil,
        onClamshellConfigReload: (@Sendable () async -> Void)? = nil
    ) {
        self.onOpenUI = onOpenUI
        self.onQuit = onQuit
        self.onReloadConfig = onReloadConfig
        self.onKeepAwakeChanged = onKeepAwakeChanged
        self.onClamshellChanged = onClamshellChanged
        self.onWillReset = onWillReset
        self.onSetLaunchAtLogin = onSetLaunchAtLogin
        self.onClamshellConfigReload = onClamshellConfigReload
    }
}

public final class CommandDispatcher: @unchecked Sendable {
    public let paths: XDGPaths
    public let supervisor: ProcessSupervisor
    public let clamshellManager: ClamshellManager
    public let loginItem: any LoginItemResetting
    public let launchAgentScanDirectory: URL
    public let launchctlRunner: LaunchctlCommandRunner
    public var hooks: CommandHooks

    public init(
        paths: XDGPaths = .shared,
        supervisor: ProcessSupervisor,
        clamshellManager: ClamshellManager = ClamshellManager(),
        loginItem: any LoginItemResetting = DefaultLoginItemResetter(),
        launchAgentScanDirectory: URL = LaunchAgentImporter.defaultLaunchAgentsDirectory(),
        launchctlRunner: LaunchctlCommandRunner = .system,
        hooks: CommandHooks = CommandHooks()
    ) {
        self.paths = paths
        self.supervisor = supervisor
        self.clamshellManager = clamshellManager
        self.clamshellManager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)
        self.loginItem = loginItem
        self.launchAgentScanDirectory = launchAgentScanDirectory
        self.launchctlRunner = launchctlRunner
        self.hooks = hooks
    }

    public func dispatch(_ request: RPCRequest) async -> RPCResponse {
        do {
            let result = try await route(method: request.method, params: request.params ?? [:])
            return RPCResponse(id: request.id, result: AnyCodable(result))
        } catch let err as RPCError {
            return RPCResponse(id: request.id, error: err)
        } catch {
            return RPCResponse(
                id: request.id,
                error: RPCError(code: RPCErrorCode.internalError, message: error.localizedDescription)
            )
        }
    }

    private func route(method: String, params: [String: AnyCodable]) async throws -> (any Sendable) {
        switch method {
        case "status":
            return buildStatus()
        case "ui.open":
            let section = params["section"]?.stringValue
            await hooks.onOpenUI?(section)
            return ["opened": AnyCodable(true), "section": AnyCodable(section ?? "services")]
        case "app.quit":
            await hooks.onQuit?()
            return ["quitting": AnyCodable(true)]
        case "svc.list":
            return handleSvcList()
        case "svc.add":
            return try await handleSvcAdd(params: params)
        case "svc.remove":
            return try await handleSvcRemove(params: params)
        case "svc.start":
            return try await handleSvcStart(params: params)
        case "svc.stop":
            return try await handleSvcStop(params: params)
        case "svc.restart":
            return try await handleSvcRestart(params: params)
        case "svc.update":
            return try await handleSvcUpdate(params: params)
        case "svc.logs":
            return try handleSvcLogs(params: params)
        case RPCMethod.importAgents:
            return try await handleSvcImportAgents(params: params)
        case "agents.list":
            return handleAgentsList(params: params)
        case "agents.blocked":
            return handleAgentsBlocked()
        case "agents.block":
            return try await handleAgentsBlock(params: params)
        case "agents.unblock":
            return try await handleAgentsUnblock(params: params)
        case "agents.ack":
            return try await handleAgentsAck(params: params)
        case "awake.status":
            return handleAwakeStatus()
        case "awake.on":
            return try await handleAwakeSet(enabled: true)
        case "awake.off":
            return try await handleAwakeSet(enabled: false)
        case "awake.toggle":
            let manual = StateLedger.load(from: paths.stateFile).keepAwake.enabled
            return try await handleAwakeSet(enabled: !manual)
        case "clamshell.status":
            return handleClamshellStatus()
        case "clamshell.on":
            return try await handleClamshellSet(enabled: true)
        case "clamshell.off":
            return try await handleClamshellSet(enabled: false)
        case "clamshell.toggle":
            let ledger = StateLedger.load(from: paths.stateFile)
            let status = clamshellManager.currentStatus(ledger: ledger)
            let shouldDisable = status.desiredEnabled || status.sleepDisabled
            return try await handleClamshellSet(enabled: !shouldDisable)
        case "clamshell.config":
            return try await handleClamshellConfig(params: params)
        case "clamshell.setup":
            if params["nonInteractive"]?.boolValue == true {
                throw RPCError(
                    code: RPCErrorCode.preconditionFailed,
                    message: "clamshell setup requires interactive administrator authorization and cannot run with --non-interactive"
                )
            }
            return try await handleClamshellSetup()
        case "clamshell.removeHelper":
            if params["nonInteractive"]?.boolValue == true {
                throw RPCError(
                    code: RPCErrorCode.preconditionFailed,
                    message: "clamshell remove-helper requires interactive administrator authorization and cannot run with --non-interactive"
                )
            }
            return try await handleClamshellRemoveHelper()
        case "env.list":
            return handleEnvList()
        case "env.set":
            return try await handleEnvSet(params: params)
        case "env.unset":
            return try await handleEnvUnset(params: params)
        case "env.apply":
            return await handleEnvApply()
        case "env.export":
            let shell = params["shell"]?.stringValue ?? "zsh"
            let script = EnvPlanner.generateExportScript(from: EnvConfig.load(from: paths.envFile), shell: shell)
            return ["shell": AnyCodable(shell), "script": AnyCodable(script)]
        case "settings.set":
            return try await handleSettingsSet(params: params)
        case "doctor":
            return handleDoctor()
        case "reset":
            return try await handleReset(params: params)
        default:
            throw RPCError(code: RPCErrorCode.methodNotFound, message: "Unknown RPC method: \(method)")
        }
    }

    // MARK: - Status

    private func buildStatus() -> [String: AnyCodable] {
        let config = AppConfig.load(from: paths.configFile)
        let ledger = StateLedger.load(from: paths.stateFile)
        let envConfig = EnvConfig.load(from: paths.envFile)

        var runningCount = 0
        var failedCount = 0
        for daemon in config.daemons {
            switch supervisor.state(for: daemon.id) {
            case .running: runningCount += 1
            case .failed: failedCount += 1
            default: break
            }
        }

        let clamshell = clamshellManager.currentStatus(ledger: ledger, pauseOnBattery: config.clamshell.pauseOnBattery)
        let keepAwakeServices = supervisor.activeKeepAwakeServiceIDs(daemons: config.daemons)

        return [
            "app": AnyCodable(AppIdentity.appName),
            "version": AnyCodable(AppIdentity.version),
            "servicesTotal": AnyCodable(config.daemons.count),
            "servicesRunning": AnyCodable(runningCount),
            "servicesFailed": AnyCodable(failedCount),
            "keepAwake": AnyCodable(supervisor.isKeepAwakeActive),
            "manualKeepAwake": AnyCodable(ledger.keepAwake.enabled),
            "keepAwakeServices": AnyCodable(keepAwakeServices.map { AnyCodable($0) }),
            "clamshellState": AnyCodable(clamshell.state.rawValue),
            "clamshellAuthorized": AnyCodable(clamshell.authorized),
            "clamshellPowerSource": AnyCodable(clamshell.powerSource.rawValue),
            "clamshellBatteryPercent": AnyCodable(clamshell.batteryPercent),
            "clamshellPauseOnBattery": AnyCodable(clamshell.pauseOnBattery),
            "clamshellAutoOffMinutes": AnyCodable(clamshell.autoOffMinutes),
            "clamshellAutoOffAt": AnyCodable(clamshell.autoOffAt.map(Self.formatISO8601)),
            "clamshellSleepDisabled": AnyCodable(clamshell.sleepDisabled),
            "envCount": AnyCodable(envConfig.variables.count),
            "appearance": AnyCodable(config.general.appearance),
            "hideDockIconWhenClosed": AnyCodable(config.general.hideDockIconWhenClosed),
            "showMenuBarIcon": AnyCodable(config.general.showMenuBarIcon),
            "launchAtLogin": AnyCodable(config.general.launchAtLogin)
        ]
    }

    // MARK: - Services & Power

    private func handleSvcList() -> [[String: AnyCodable]] {
        let config = AppConfig.load(from: paths.configFile)
        return config.daemons.map { daemon in
            let st = supervisor.state(for: daemon.id)
            var dict: [String: AnyCodable] = [
                "id": AnyCodable(daemon.id),
                "name": AnyCodable(daemon.name),
                "executable": AnyCodable(daemon.executable),
                "arguments": AnyCodable(daemon.arguments.map { AnyCodable($0) }),
                "startupPolicy": AnyCodable(daemon.startupPolicy.rawValue),
                "restartPolicy": AnyCodable(daemon.restartPolicy.rawValue),
                "preventSleep": AnyCodable(daemon.preventSleep),
                "state": AnyCodable(st.label)
            ]
            if let wd = daemon.workingDirectory { dict["workingDirectory"] = AnyCodable(wd) }
            if let cfg = daemon.configPath { dict["configPath"] = AnyCodable(cfg) }
            if let updateCommand = daemon.updateCommand { dict["updateCommand"] = AnyCodable(updateCommand) }
            if let port = daemon.healthCheckPort {
                dict["healthCheckPort"] = AnyCodable(port)
                dict["portListening"] = AnyCodable(ProcessTable.isPortListening(port: port))
            }
            if case .running(let pid, _, _) = st {
                dict["pid"] = AnyCodable(Int(pid))
            } else if case .failed(let err) = st {
                dict["error"] = AnyCodable(err.message)
                dict["exitStatus"] = AnyCodable(Int(err.exitStatus))
            }
            return dict
        }
    }

    private func handleSvcAdd(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        var spec: DaemonSpec
        let extraSearchPaths = EnvConfig.load(from: paths.envFile).searchPaths()

        if let recipeID = params["recipe"]?.stringValue,
           let recipe = ServiceRecipes.recipe(id: recipeID) {
            spec = recipe.makeDaemonSpec()
        } else if let cmd = params["command"]?.stringValue, !cmd.trimmingCharacters(in: .whitespaces).isEmpty {
            let parsed = try CommandLineParser.parse(cmd, extraSearchPaths: extraSearchPaths)
            spec = parsed.toDaemonSpec()
        } else if let exe = params["executable"]?.stringValue, !exe.isEmpty {
            let expandedExe = XDGPaths.expandTilde(exe)
            let resolvedExe = ServiceRecipes.resolveExecutable(named: expandedExe, extraPaths: extraSearchPaths) ?? expandedExe
            let rawID = params["id"]?.stringValue ?? URL(fileURLWithPath: resolvedExe).lastPathComponent
            let id = CommandLineParser.sanitizeID(rawID)
            let name = params["name"]?.stringValue ?? id
            let args = params["arguments"]?.arrayValue?.compactMap(\.stringValue) ?? []
            spec = DaemonSpec(id: id, name: name, executable: resolvedExe, arguments: args)
        } else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Provide recipe, command, or executable")
        }

        if let idOverride = params["id"]?.stringValue, !idOverride.isEmpty {
            spec.id = CommandLineParser.sanitizeID(idOverride)
        }
        if let nameOverride = params["name"]?.stringValue, !nameOverride.isEmpty {
            spec.name = nameOverride
        }
        if let wd = params["workingDirectory"]?.stringValue, !wd.isEmpty { spec.workingDirectory = wd }
        if let cfg = params["configPath"]?.stringValue, !cfg.isEmpty { spec.configPath = cfg }
        if let sp = params["startupPolicy"]?.stringValue {
            guard let policy = ServiceStartupPolicy(rawValue: sp) else {
                throw RPCError(code: RPCErrorCode.invalidParams, message: "Invalid startupPolicy '\(sp)'. Expected manual, always, or restore")
            }
            spec.startupPolicy = policy
        }
        if let port = params["healthCheckPort"]?.intValue {
            guard (1...65535).contains(port) else {
                throw RPCError(code: RPCErrorCode.invalidParams, message: "Invalid healthCheckPort \(port). Expected 1...65535")
            }
            spec.healthCheckPort = port
        }
        if let rp = params["restartPolicy"]?.stringValue {
            guard let policy = ServiceRestartPolicy(rawValue: rp) else {
                throw RPCError(code: RPCErrorCode.invalidParams, message: "Invalid restartPolicy '\(rp)'. Expected never or onFailure")
            }
            spec.restartPolicy = policy
        }
        if let update = params["updateCommand"]?.stringValue {
            let trimmed = update.trimmingCharacters(in: .whitespacesAndNewlines)
            spec.updateCommand = trimmed.isEmpty ? nil : trimmed
        }
        if let preventSleep = params["preventSleep"]?.boolValue {
            spec.preventSleep = preventSleep
        }

        try AppConfig.mutate(at: paths.configFile) { config in
            if spec.description.isEmpty, let existing = config.daemon(for: spec.id) {
                spec.description = existing.description
            }
            config.upsertDaemon(spec)
        }
        await syncKeepAwakeForCurrentServices()
        await hooks.onReloadConfig?()
        return [
            "id": AnyCodable(spec.id),
            "name": AnyCodable(spec.name),
            "executable": AnyCodable(spec.executable),
            "preventSleep": AnyCodable(spec.preventSleep)
        ]
    }

    private func handleSvcRemove(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Missing id")
        }
        do {
            try await supervisor.removeConfiguredService(id: id)
        } catch ProcessSupervisorError.notConfigured(let missing) {
            throw RPCError(code: RPCErrorCode.notFound, message: "Service '\(missing)' not found")
        }
        await syncKeepAwakeForCurrentServices()
        await hooks.onReloadConfig?()
        return ["removed": AnyCodable(id)]
    }

    private func handleSvcStart(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Missing id")
        }
        let state: RuntimeState
        do {
            state = try await supervisor.startConfiguredService(id: id)
        } catch ProcessSupervisorError.notConfigured(let missing) {
            throw RPCError(code: RPCErrorCode.notFound, message: "Service '\(missing)' not found")
        }
        await syncKeepAwakeForCurrentServices()
        await hooks.onReloadConfig?()
        return ["id": AnyCodable(id), "state": AnyCodable(state.label), "pid": AnyCodable(state.pid.map(Int.init) ?? 0)]
    }

    private func handleSvcStop(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Missing id")
        }
        try await supervisor.stopConfiguredService(id: id)
        await syncKeepAwakeForCurrentServices()
        await hooks.onReloadConfig?()
        return ["id": AnyCodable(id), "state": AnyCodable("stopped")]
    }

    private func handleSvcRestart(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Missing id")
        }
        let state: RuntimeState
        do {
            state = try await supervisor.restartConfiguredService(id: id)
        } catch ProcessSupervisorError.notConfigured(let missing) {
            throw RPCError(code: RPCErrorCode.notFound, message: "Service '\(missing)' not found")
        }
        await syncKeepAwakeForCurrentServices()
        await hooks.onReloadConfig?()
        return ["id": AnyCodable(id), "state": AnyCodable(state.label)]
    }

    private func handleSvcLogs(params: [String: AnyCodable]) throws -> [String: AnyCodable] {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Missing id")
        }
        let lines = params["lines"]?.intValue ?? 100
        guard lines > 0 else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "lines must be a positive integer")
        }
        let content = supervisor.readLogs(id: id, lines: lines)
        return ["id": AnyCodable(id), "path": AnyCodable(supervisor.logFileURL(for: id).path), "logs": AnyCodable(content)]
    }

    private func handleSvcUpdate(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        guard let id = params["id"]?.stringValue, !id.isEmpty else {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "Missing id")
        }
        do {
            let result = try await supervisor.updateConfiguredService(id: id)
            await syncKeepAwakeForCurrentServices()
            await hooks.onReloadConfig?()
            return [
                "id": AnyCodable(result.id),
                "state": AnyCodable(result.state),
                "restarted": AnyCodable(result.restarted),
                "output": AnyCodable(result.output)
            ]
        } catch ProcessSupervisorError.notConfigured(let missing) {
            throw RPCError(code: RPCErrorCode.notFound, message: "Service '\(missing)' not found")
        } catch let error as ServiceUpdateError {
            let code = switch error {
            case .updateCommandNotConfigured, .invalidUpdateCommand: RPCErrorCode.preconditionFailed
            default: RPCErrorCode.internalError
            }
            throw RPCError(code: code, message: error.localizedDescription)
        }
    }

    private func syncKeepAwakeForCurrentServices() async {
        let daemons = AppConfig.load(from: paths.configFile).daemons
        _ = try? StateLedger.mutate(at: paths.stateFile) { ledger in
            try supervisor.syncKeepAwakeForServices(daemons: daemons, ledger: &ledger)
        }
        await hooks.onKeepAwakeChanged?(supervisor.isKeepAwakeActive)
    }

    private func handleAwakeStatus() -> [String: AnyCodable] {
        let config = AppConfig.load(from: paths.configFile)
        let ledger = StateLedger.load(from: paths.stateFile)
        let serviceIDs = supervisor.activeKeepAwakeServiceIDs(daemons: config.daemons)
        return [
            "enabled": AnyCodable(supervisor.isKeepAwakeActive),
            "manualEnabled": AnyCodable(ledger.keepAwake.enabled),
            "activeByServices": AnyCodable(serviceIDs.map { AnyCodable($0) }),
            "pid": AnyCodable(ledger.keepAwake.pid.map(Int.init) ?? 0)
        ]
    }

    private func handleAwakeSet(enabled: Bool) async throws -> [String: AnyCodable] {
        let daemons = AppConfig.load(from: paths.configFile).daemons
        try StateLedger.mutate(at: paths.stateFile) { ledger in
            try supervisor.setKeepAwake(enabled, daemons: daemons, ledger: &ledger)
        }
        await hooks.onKeepAwakeChanged?(supervisor.isKeepAwakeActive)
        let serviceIDs = supervisor.activeKeepAwakeServiceIDs(daemons: daemons)
        return [
            "enabled": AnyCodable(supervisor.isKeepAwakeActive),
            "manualEnabled": AnyCodable(enabled),
            "activeByServices": AnyCodable(serviceIDs.map { AnyCodable($0) })
        ]
    }

    private func handleClamshellStatus() -> [String: AnyCodable] {
        let config = AppConfig.load(from: paths.configFile)
        let ledger = StateLedger.load(from: paths.stateFile)
        return clamshellResponse(from: clamshellManager.currentStatus(ledger: ledger, pauseOnBattery: config.clamshell.pauseOnBattery))
    }

    private func handleClamshellSet(enabled: Bool) async throws -> [String: AnyCodable] {
        let clamshellConfig = AppConfig.load(from: paths.configFile).clamshell
        let snapshot: ClamshellStatusSnapshot
        do {
            var captured: ClamshellStatusSnapshot?
            try StateLedger.mutate(at: paths.stateFile) { ledger in
                captured = try clamshellManager.setEnabled(
                    enabled,
                    pauseOnBattery: clamshellConfig.pauseOnBattery,
                    autoOffMinutes: clamshellConfig.autoOffMinutes,
                    ledger: &ledger
                )
            }
            snapshot = captured ?? clamshellManager.currentStatus(
                ledger: StateLedger.load(from: paths.stateFile),
                pauseOnBattery: clamshellConfig.pauseOnBattery
            )
        } catch ClamshellError.notAuthorized {
            throw RPCError(code: RPCErrorCode.preconditionFailed, message: ClamshellError.notAuthorized.localizedDescription)
        }
        await hooks.onClamshellChanged?(snapshot)
        return clamshellResponse(from: snapshot)
    }

    private func handleClamshellConfig(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        let pauseOnBattery = params["pauseOnBattery"]?.boolValue
        let autoOffMinutes = params["autoOffMinutes"]?.intValue
        guard pauseOnBattery != nil || autoOffMinutes != nil else {
            throw RPCError(
                code: RPCErrorCode.invalidParams,
                message: "Provide 'pauseOnBattery' (boolean) and/or 'autoOffMinutes' (non-negative integer)"
            )
        }
        if let autoOffMinutes, autoOffMinutes < 0 {
            throw RPCError(code: RPCErrorCode.invalidParams, message: "'autoOffMinutes' must be >= 0")
        }

        var snapshot: ClamshellStatusSnapshot?
        if let pauseOnBattery {
            let result = try ClamshellPauseTransaction.apply(
                pauseOnBattery,
                configURL: paths.configFile,
                stateURL: paths.stateFile,
                manager: clamshellManager
            )
            snapshot = result.snapshot
        }
        if let autoOffMinutes {
            _ = try AppConfig.mutate(at: paths.configFile) { config in
                config.clamshell.autoOffMinutes = autoOffMinutes
            }
            let ledger = StateLedger.load(from: paths.stateFile)
            snapshot = clamshellManager.setAutoOffMinutes(autoOffMinutes, ledger: ledger)
        }

        let finalSnapshot = snapshot ?? clamshellManager.currentStatus(
            ledger: StateLedger.load(from: paths.stateFile)
        )
        if let onClamshellConfigReload = hooks.onClamshellConfigReload {
            await onClamshellConfigReload()
        } else {
            await hooks.onReloadConfig?()
        }
        await hooks.onClamshellChanged?(finalSnapshot)
        return clamshellResponse(from: finalSnapshot)
    }

    private func handleClamshellSetup() async throws -> [String: AnyCodable] {
        try clamshellManager.setupAuthorization()
        let config = AppConfig.load(from: paths.configFile)
        let snapshot = clamshellManager.currentStatus(ledger: StateLedger.load(from: paths.stateFile), pauseOnBattery: config.clamshell.pauseOnBattery)
        await hooks.onClamshellChanged?(snapshot)
        return clamshellResponse(from: snapshot)
    }

    private func handleClamshellRemoveHelper() async throws -> [String: AnyCodable] {
        let snapshot = try clamshellManager.removeAuthorization(stateFileURL: paths.stateFile)
        await hooks.onClamshellChanged?(snapshot)
        return clamshellResponse(from: snapshot)
    }

    private func clamshellResponse(from snapshot: ClamshellStatusSnapshot) -> [String: AnyCodable] {
        [
            "state": AnyCodable(snapshot.state.rawValue),
            "enabled": AnyCodable(snapshot.desiredEnabled),
            "authorized": AnyCodable(snapshot.authorized),
            "powerSource": AnyCodable(snapshot.powerSource.rawValue),
            "batteryPercent": AnyCodable(snapshot.batteryPercent),
            "pauseOnBattery": AnyCodable(snapshot.pauseOnBattery),
            "autoOffMinutes": AnyCodable(snapshot.autoOffMinutes),
            "autoOffAt": AnyCodable(snapshot.autoOffAt.map(Self.formatISO8601)),
            "sleepDisabled": AnyCodable(snapshot.sleepDisabled),
            "managedByTool": AnyCodable(snapshot.managedByTool),
            "sleepProbe": AnyCodable(snapshot.sleepProbe.rawValue),
            "lastError": AnyCodable(snapshot.lastError)
        ]
    }

    private static func formatISO8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // MARK: - Doctor & Reset

    private func handleDoctor() -> [String: AnyCodable] {
        let fm = FileManager.default
        let config = AppConfig.load(from: paths.configFile)
        let ledger = StateLedger.load(from: paths.stateFile)
        let envConfig = EnvConfig.load(from: paths.envFile)

        var checks: [[String: AnyCodable]] = []

        checks.append([
            "name": AnyCodable("xdg_directories"),
            "ok": AnyCodable(fm.fileExists(atPath: paths.configDir.path) && fm.fileExists(atPath: paths.stateDir.path)),
            "detail": AnyCodable(paths.configDir.path)
        ])

        let corruptFiles = [paths.configFile, paths.envFile, paths.stateFile]
            .map { PersistenceStore.corruptBackupURL(for: $0) }
            .filter { fm.fileExists(atPath: $0.path) }
            .map(\.lastPathComponent)
        checks.append([
            "name": AnyCodable("config_integrity"),
            "ok": AnyCodable(corruptFiles.isEmpty),
            "detail": AnyCodable(corruptFiles.isEmpty ? "ok" : "corrupt backups present: \(corruptFiles.joined(separator: ", "))")
        ])

        let cliInstalled = fm.isExecutableFile(atPath: paths.defaultCliInstallURL.path)
        checks.append([
            "name": AnyCodable("cli_prockeep"),
            "ok": AnyCodable(cliInstalled),
            "detail": AnyCodable(paths.defaultCliInstallURL.path)
        ])

        let brokenDaemons = config.daemons.filter { !fm.isExecutableFile(atPath: $0.resolvedExecutable) }
        checks.append([
            "name": AnyCodable("service_executables"),
            "ok": AnyCodable(brokenDaemons.isEmpty),
            "detail": AnyCodable(brokenDaemons.isEmpty ? "all valid" : brokenDaemons.map(\.id).joined(separator: ", "))
        ])

        let envStatuses = EnvPlanner.verifyLaunchctlStatus(for: envConfig)
        let driftedEnv = envStatuses.filter { $0.state == .drifted }
        checks.append([
            "name": AnyCodable("env_launchctl_sync"),
            "ok": AnyCodable(driftedEnv.isEmpty),
            "detail": AnyCodable(driftedEnv.isEmpty ? "in sync" : driftedEnv.map(\.item.key).joined(separator: ", "))
        ])

        let brokenAgents = UserLaunchAgentManager.scan(
            directory: launchAgentScanDirectory,
            existingDaemons: config.daemons,
            disabledOverrides: [:],
            loadedPIDs: [:]
        ).filter { !$0.executableExists }
        checks.append([
            "name": AnyCodable("user_launch_agents"),
            "ok": AnyCodable(brokenAgents.isEmpty),
            "detail": AnyCodable(brokenAgents.isEmpty ? "all valid" : brokenAgents.map(\.label).joined(separator: ", "))
        ])

        let clamshell = clamshellManager.currentStatus(ledger: ledger)
        let managedByTool = ledger.systemMutations.clamshellDisabledByTool
        let recoveryPending = clamshell.state == .recoveryPending
        let hasClamshellResidual = (!clamshellManager.isDesiredEnabled || recoveryPending) && managedByTool
        let clamshellDetail: String
        if hasClamshellResidual {
            clamshellDetail = "residual SleepDisabled=\(clamshell.sleepDisabled ? 1 : 0) (managedByTool=true); run 'prockeep clamshell off' or 'prockeep reset'"
        } else if recoveryPending {
            clamshellDetail = clamshell.lastError ?? "Clamshell policy recovery is pending"
        } else if clamshell.sleepDisabled {
            clamshellDetail = "external SleepDisabled=1 (managedByTool=false); owned outside ProcKeep and left unchanged"
        } else {
            clamshellDetail = "state=\(clamshell.state.rawValue), SleepDisabled=0, authorized=\(clamshell.authorized)"
        }
        checks.append([
            "name": AnyCodable("clamshell_sleep_residual"),
            "ok": AnyCodable(!hasClamshellResidual && !recoveryPending),
            "detail": AnyCodable(clamshellDetail)
        ])

        let allOk = checks.allSatisfy { $0["ok"]?.boolValue == true }
        return ["healthy": AnyCodable(allOk), "checks": AnyCodable(checks.map { AnyCodable($0) })]
    }

    private func handleReset(params: [String: AnyCodable]) async throws -> [String: AnyCodable] {
        let removeXdg = params["removeXdg"]?.boolValue ?? false
        let removeCli = params["removeCli"]?.boolValue ?? false
        let keepEnv = params["keepEnv"]?.boolValue ?? false
        await hooks.onWillReset?()
        let summary = await SystemResetter.resetAll(
            paths: paths,
            supervisor: supervisor,
            clamshellManager: clamshellManager,
            loginItem: loginItem,
            removeXDG: removeXdg,
            removeCli: removeCli,
            unsetEnv: !keepEnv
        )
        let data = try JSONEncoder().encode(summary)
        let decoded = try JSONDecoder().decode([String: AnyCodable].self, from: data)
        await hooks.onReloadConfig?()
        return decoded
    }
}
