import AppKit
import Combine
import Foundation
import ProcKeepCore

public enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case services
    case environment
    case power

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .services: return L("sidebar.services")
        case .environment: return L("sidebar.environment")
        case .power: return L("sidebar.power")
        }
    }

    public var systemImage: String {
        switch self {
        case .services: return "square.stack.3d.up"
        case .environment: return "terminal"
        case .power: return "power"
        }
    }
}

public struct ServiceItemModel: Identifiable, Equatable, Sendable {
    public var spec: DaemonSpec
    public var state: RuntimeState
    public var portListening: Bool?

    public var id: String { spec.id }
}

@MainActor
public final class AppState: ObservableObject {
    public let paths: XDGPaths
    public let supervisor: ProcessSupervisor
    public let clamshellManager: ClamshellManager
    public let recoveryCoordinator: ServiceRecoveryCoordinator
    public let crashRecovery: CrashRecoveryController
    let loginItemManager: any LoginItemManaging
    let envLaunchctlWriter: any EnvLaunchctlWriting
    let envStatusVerifier: @Sendable (EnvConfig) -> [EnvItemStatus]

    @Published public var selectedSection: SidebarSection = .services
    @Published public var config: AppConfig
    @Published public var envConfig: EnvConfig
    @Published public var envStatuses: [EnvItemStatus] = []
    @Published public var ledger: StateLedger
    @Published public var services: [ServiceItemModel] = []
    @Published public var userLaunchAgents: [UserLaunchAgentItem] = []
    @Published public var systemLaunchAgents: [UserLaunchAgentItem] = []
    @Published public var pendingNewLaunchAgents: [UserLaunchAgentItem] = []
    @Published public var keepAwakeActive: Bool = false
    @Published public var manualKeepAwakeEnabled: Bool = false
    @Published public var keepAwakeServiceIDs: [String] = []
    @Published public var clamshellState: ClamshellState = .notAuthorized
    @Published public var clamshellPowerSource: ClamshellPowerSource = .unknown
    @Published public var clamshellBatteryPercent: Int? = nil
    @Published public var clamshellAutoOffAt: Date? = nil
    @Published public var isClamshellAuthorizing: Bool = false
    @Published public var hotKeyStatuses: [String: Bool] = [:]
    @Published public var cliInstalled: Bool = false
    @Published public var lastError: String?
    @Published public var updatingServiceIDs: Set<String> = []

    public var onMenusNeedRebuild: (() -> Void)?
    public var onHotKeysNeedReload: (() -> Void)?
    public var onActivationPolicyNeedsUpdate: (() -> Void)?
    public var onStatusBarNeedsUpdate: (() -> Void)?

    let watchersEnabled: Bool
    private var healthTimer: Timer?
    private var configWatcher: FileWatcher?
    private var envWatcher: FileWatcher?
    var launchAgentWatchers: [FileWatcher] = []
    var notifiedNewAgentLabels: Set<String> = []
    var enforcingBlockedLabels: Set<String> = []
    private var isReloadingFromDisk = false
    private var portProbeGeneration = 0
    var envProbeGeneration = 0
    private var launchAgentProbeGeneration = 0
    private var cachedPortStatus: [String: Bool] = [:]

    public var isHealthPollingActive: Bool {
        healthTimer != nil
    }

    public init(
        paths: XDGPaths = .shared,
        enableWatchers: Bool = true,
        clamshellManager: ClamshellManager = ClamshellManager(),
        loginItemManager: (any LoginItemManaging)? = nil,
        envLaunchctlWriter: any EnvLaunchctlWriting = DispatchEnvLaunchctlWriter(),
        envStatusVerifier: @escaping @Sendable (EnvConfig) -> [EnvItemStatus] = {
            EnvPlanner.verifyLaunchctlStatus(for: $0)
        }
    ) {
        self.paths = paths
        self.watchersEnabled = enableWatchers
        self.loginItemManager = loginItemManager ?? SystemLoginItemManager()
        self.envLaunchctlWriter = envLaunchctlWriter
        self.envStatusVerifier = envStatusVerifier
        self.supervisor = ProcessSupervisor(paths: paths)
        self.clamshellManager = clamshellManager
        self.recoveryCoordinator = ServiceRecoveryCoordinator()
        self.crashRecovery = CrashRecoveryController(paths: paths)

        try? paths.ensureDirectoriesExist()
        let loadedConfig = AppConfig.load(from: paths.configFile)
        let loadedEnv = EnvConfig.load(from: paths.envFile)
        let loadedLedger = StateLedger.load(from: paths.stateFile)

        self.config = loadedConfig
        self.envConfig = loadedEnv
        self.ledger = loadedLedger
        self.clamshellManager.configurePaths(configFileURL: paths.configFile, stateFileURL: paths.stateFile)

        Localization.setLanguage(loadedConfig.general.language)

        if let savedSection = loadedLedger.ui.selectedSidebar,
           let parsed = SidebarSection(rawValue: savedSection) {
            self.selectedSection = parsed
        }

        supervisor.onStateChange { [weak self] _, _, _, _ in
            Task { @MainActor in
                self?.syncKeepAwakeForServices()
                self?.refreshServices()
                self?.onStatusBarNeedsUpdate?()
            }
        }
        clamshellManager.onStateChange { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.ledger = StateLedger.load(from: self.paths.stateFile)
                self.refreshClamshellStatus()
                self.onStatusBarNeedsUpdate?()
            }
        }

        if enableWatchers {
            setupFileWatchers()
        }
        refreshAllState()
    }

    public func refreshAllState() {
        refreshServices()
        refreshUserLaunchAgents()
        refreshEnvStatuses()
        refreshKeepAwakeStatus()
        refreshClamshellStatus()
        cliInstalled = FileManager.default.isExecutableFile(atPath: paths.defaultCliInstallURL.path)
        applyAppearance()
        onStatusBarNeedsUpdate?()
    }

    public func applyAppearance() {
        let resolved: NSAppearance?
        switch config.general.appearance {
        case "light":
            resolved = NSAppearance(named: .aqua)
        case "dark":
            resolved = NSAppearance(named: .darkAqua)
        default:
            resolved = nil
        }
        NSApp.appearance = resolved
        for window in NSApp.windows where window.styleMask.contains(.titled) {
            window.appearance = resolved
            window.contentView?.needsLayout = true
            window.contentView?.needsDisplay = true
        }
    }

    public func reloadFromDisk(applyClamshellPolicy: Bool = true) {
        guard !isReloadingFromDisk else { return }
        isReloadingFromDisk = true
        defer { isReloadingFromDisk = false }

        let newConfig = AppConfig.load(from: paths.configFile)
        let newEnv = EnvConfig.load(from: paths.envFile)
        let newLedger = StateLedger.load(from: paths.stateFile)

        let prevHideDock = config.general.hideDockIconWhenClosed
        let prevShowMenuBar = config.general.showMenuBarIcon
        let prevLang = config.general.language
        let prevLaunchAtLogin = config.general.launchAtLogin
        let prevShortcuts = config.shortcuts
        let prevPollInterval = config.services.healthPollIntervalSeconds
        let prevPauseOnBattery = config.clamshell.pauseOnBattery
        let prevAutoOffMinutes = config.clamshell.autoOffMinutes

        config = newConfig
        envConfig = newEnv
        ledger = newLedger

        if prevLang != newConfig.general.language {
            Localization.setLanguage(newConfig.general.language)
            onMenusNeedRebuild?()
        }
        if prevHideDock != newConfig.general.hideDockIconWhenClosed {
            onActivationPolicyNeedsUpdate?()
        }
        if prevShowMenuBar != newConfig.general.showMenuBarIcon {
            onStatusBarNeedsUpdate?()
        }
        if prevLaunchAtLogin != newConfig.general.launchAtLogin {
            do {
                try setLaunchAtLogin(newConfig.general.launchAtLogin)
            } catch {
                lastError = error.localizedDescription
            }
        }
        if prevShortcuts != newConfig.shortcuts {
            onHotKeysNeedReload?()
        }
        if prevPollInterval != newConfig.services.healthPollIntervalSeconds, healthTimer != nil {
            setHealthPollingEnabled(false)
            setHealthPollingEnabled(true)
        }
        if applyClamshellPolicy && prevPauseOnBattery != newConfig.clamshell.pauseOnBattery {
            do {
                ledger = try StateLedger.mutate(at: paths.stateFile) { current in
                    _ = try clamshellManager.setPauseOnBattery(newConfig.clamshell.pauseOnBattery, ledger: &current)
                }
            } catch {
                lastError = error.localizedDescription
                ledger = StateLedger.load(from: paths.stateFile)
            }
        }
        if prevAutoOffMinutes != newConfig.clamshell.autoOffMinutes {
            _ = clamshellManager.setAutoOffMinutes(newConfig.clamshell.autoOffMinutes, ledger: ledger)
        }

        syncKeepAwakeForServices()
        refreshAllState()
    }

    public func mutateConfig(_ transform: (inout AppConfig) -> Void) {
        do {
            config = try AppConfig.mutate(at: paths.configFile, transform)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func mutateLedger(_ transform: (inout StateLedger) -> Void) {
        if let updated = try? StateLedger.mutate(at: paths.stateFile, transform) {
            ledger = updated
        }
    }

    // MARK: - Services & Keep Awake

    public func refreshServices() {
        refreshKeepAwakeStatus()
        let stateMap = supervisor.allStates()
        let daemons = config.daemons
        let nextServices = daemons.map { spec in
            let state = stateMap[spec.id] ?? .stopped
            let cached = spec.healthCheckPort != nil ? cachedPortStatus[spec.id] : nil
            return ServiceItemModel(spec: spec, state: state, portListening: cached)
        }
        if services != nextServices {
            services = nextServices
        }

        let portsToProbe = daemons.compactMap { spec -> (String, Int)? in
            guard let port = spec.healthCheckPort else { return nil }
            return (spec.id, port)
        }
        guard !portsToProbe.isEmpty else {
            if !cachedPortStatus.isEmpty {
                cachedPortStatus.removeAll()
            }
            return
        }

        portProbeGeneration &+= 1
        let gen = portProbeGeneration
        Task { @MainActor [weak self] in
            let probed = await Task.detached(priority: .utility) {
                var result: [String: Bool] = [:]
                for (id, port) in portsToProbe {
                    result[id] = ProcessTable.isPortListening(port: port)
                }
                return result
            }.value
            guard let self, self.portProbeGeneration == gen else { return }
            self.cachedPortStatus = probed
            let latestStates = self.supervisor.allStates()
            let updatedServices = self.config.daemons.map { spec in
                let state = latestStates[spec.id] ?? .stopped
                let portOpen = spec.healthCheckPort != nil ? probed[spec.id] : nil
                return ServiceItemModel(spec: spec, state: state, portListening: portOpen)
            }
            if self.services != updatedServices {
                self.services = updatedServices
            }
        }
    }

    public func createDaemon(_ spec: DaemonSpec) throws {
        config = try AppConfig.mutate(at: paths.configFile) { config in
            try config.createDaemon(spec)
        }
        syncKeepAwakeForServices()
        refreshServices()
        onStatusBarNeedsUpdate?()
    }

    public func updateDaemon(_ spec: DaemonSpec) throws {
        config = try AppConfig.mutate(at: paths.configFile) { config in
            config.upsertDaemon(spec)
        }
        syncKeepAwakeForServices()
        refreshServices()
        onStatusBarNeedsUpdate?()
    }

    public func removeDaemon(id: String) async {
        do {
            try await supervisor.removeConfiguredService(id: id)
        } catch {
            lastError = error.localizedDescription
        }
        reloadFromDisk()
    }

    public func conflictingPortOwner(for spec: DaemonSpec) -> ProcessTable.ListeningPortOwner? {
        guard let port = spec.healthCheckPort else { return nil }
        if case .running(let pid, _, let startSec) = supervisor.state(for: spec.id),
           ProcessTable.isProcessAlive(pid: pid, expectedStartTimeSec: startSec) {
            return nil
        }
        return ProcessTable.listeningProcess(onPort: port)
    }

    public func replaceAndStartService(id: String, conflictingPID: Int32) async {
        guard let spec = config.daemon(for: id) else { return }
        _ = await ProcessTable.terminateProcess(pid: conflictingPID, port: spec.healthCheckPort)
        await startService(id: id)
    }

    public func startService(id: String) async {
        do {
            try await supervisor.startConfiguredService(id: id)
        } catch {
            lastError = error.localizedDescription
        }
        ledger = StateLedger.load(from: paths.stateFile)
        refreshServices()
    }

    public func stopService(id: String) async {
        do {
            try await supervisor.stopConfiguredService(id: id)
        } catch {
            lastError = error.localizedDescription
        }
        ledger = StateLedger.load(from: paths.stateFile)
        refreshServices()
    }

    public func restartService(id: String) async {
        do {
            _ = try await supervisor.restartConfiguredService(id: id)
        } catch {
            lastError = error.localizedDescription
        }
        ledger = StateLedger.load(from: paths.stateFile)
        refreshServices()
    }

    @discardableResult
    public func updateService(id: String) async throws -> ServiceUpdateResult {
        updatingServiceIDs.insert(id)
        defer { updatingServiceIDs.remove(id) }
        do {
            let result = try await supervisor.updateConfiguredService(id: id)
            ledger = StateLedger.load(from: paths.stateFile)
            refreshServices()
            lastError = nil
            return result
        } catch {
            lastError = error.localizedDescription
            refreshServices()
            throw error
        }
    }

    public func stopAllServices() async {
        for id in services.map(\.spec.id) {
            do {
                try await supervisor.stopConfiguredService(id: id)
            } catch {
                lastError = error.localizedDescription
            }
        }
        ledger = StateLedger.load(from: paths.stateFile)
        refreshServices()
    }

    public func refreshUserLaunchAgents(notifyOnNew: Bool = false) {
        let daemons = config.daemons
        launchAgentProbeGeneration &+= 1
        let gen = launchAgentProbeGeneration
        Task { @MainActor [weak self] in
            let (scannedUser, scannedSystem) = await Task.detached(priority: .utility) {
                (
                    UserLaunchAgentManager.scan(existingDaemons: daemons),
                    UserLaunchAgentManager.scanSystemItems()
                )
            }.value
            guard let self, self.launchAgentProbeGeneration == gen else { return }
            if self.userLaunchAgents != scannedUser {
                self.userLaunchAgents = scannedUser
            }
            if self.systemLaunchAgents != scannedSystem {
                self.systemLaunchAgents = scannedSystem
            }
            self.applyLaunchAgentGuardEvaluation(
                userAgents: scannedUser,
                systemAgents: scannedSystem,
                notifyOnNew: notifyOnNew
            )
        }
    }

    @discardableResult
    public func setUserLaunchAgentEnabled(_ agent: UserLaunchAgentItem, enabled: Bool) async -> Bool {
        let ok = await Task.detached(priority: .userInitiated) {
            UserLaunchAgentManager.setEnabled(enabled, agent: agent)
        }.value
        refreshUserLaunchAgents()
        return ok
    }

    public func takeOverUserLaunchAgent(_ agent: UserLaunchAgentItem) async -> DaemonSpec? {
        do {
            let discovered = agent.asDiscoveredAgent()
            let specs = try LaunchAgentImporter.takeOver(
                agents: [discovered],
                configFile: paths.configFile,
                bootoutAndArchivePlist: true,
                paths: paths
            )
            config = AppConfig.load(from: paths.configFile)
            refreshServices()
            refreshUserLaunchAgents()
            return specs.first
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    public func removeUserLaunchAgent(_ agent: UserLaunchAgentItem) async -> Bool {
        do {
            try await Task.detached(priority: .userInitiated) {
                try UserLaunchAgentManager.remove(agent: agent, moveToTrash: true)
            }.value
            refreshUserLaunchAgents()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    public func startStartupServices() async {
        for id in config.daemons.map(\.id) {
            try? await supervisor.startConfiguredServiceAtLaunch(id: id)
        }
        ledger = StateLedger.load(from: paths.stateFile)
        refreshServices()
    }

    func recoverService(id: String, generation: UInt64) async throws {
        try await supervisor.recoverConfiguredService(id: id, generation: generation)
        ledger = StateLedger.load(from: paths.stateFile)
        refreshServices()
    }

    public func refreshKeepAwakeStatus() {
        let active = supervisor.isKeepAwakeActive
        let manual = ledger.keepAwake.enabled
        let holders = supervisor.activeKeepAwakeServiceIDs(daemons: config.daemons)
        if keepAwakeActive != active {
            keepAwakeActive = active
        }
        if manualKeepAwakeEnabled != manual {
            manualKeepAwakeEnabled = manual
        }
        if keepAwakeServiceIDs != holders {
            keepAwakeServiceIDs = holders
        }
    }

    public func syncKeepAwakeForServices() {
        let daemons = config.daemons
        do {
            let updated = try StateLedger.mutate(at: paths.stateFile) { current in
                try supervisor.syncKeepAwakeForServices(daemons: daemons, ledger: &current)
            }
            ledger = updated
        } catch {
            lastError = error.localizedDescription
        }
        refreshKeepAwakeStatus()
    }

    public func toggleKeepAwake() {
        setKeepAwake(!manualKeepAwakeEnabled)
    }

    public func setKeepAwake(_ enabled: Bool) {
        let daemons = config.daemons
        do {
            let updated = try StateLedger.mutate(at: paths.stateFile) { current in
                try supervisor.setKeepAwake(enabled, daemons: daemons, ledger: &current)
            }
            ledger = updated
            refreshKeepAwakeStatus()
            onStatusBarNeedsUpdate?()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func refreshClamshellStatus() {
        let snapshot = clamshellManager.currentStatus(ledger: ledger, pauseOnBattery: config.clamshell.pauseOnBattery)
        if clamshellState != snapshot.state {
            clamshellState = snapshot.state
        }
        if clamshellPowerSource != snapshot.powerSource {
            clamshellPowerSource = snapshot.powerSource
        }
        if clamshellBatteryPercent != snapshot.batteryPercent {
            clamshellBatteryPercent = snapshot.batteryPercent
        }
        if clamshellAutoOffAt != snapshot.autoOffAt {
            clamshellAutoOffAt = snapshot.autoOffAt
        }
        lastError = snapshot.lastError
    }

    @discardableResult
    public func setClamshellAwake(_ enabled: Bool) -> Bool {
        do {
            let pause = config.clamshell.pauseOnBattery
            let autoOff = config.clamshell.autoOffMinutes
            let updated = try StateLedger.mutate(at: paths.stateFile) { current in
                _ = try clamshellManager.setEnabled(
                    enabled,
                    pauseOnBattery: pause,
                    autoOffMinutes: autoOff,
                    ledger: &current
                )
            }
            ledger = updated
            refreshClamshellStatus()
            onStatusBarNeedsUpdate?()
            return true
        } catch {
            lastError = error.localizedDescription
            self.ledger = StateLedger.load(from: paths.stateFile)
            refreshClamshellStatus()
            onStatusBarNeedsUpdate?()
            return false
        }
    }

    public func setClamshellAutoOffMinutes(_ minutes: Int) {
        let clamped = max(0, minutes)
        mutateConfig { $0.clamshell.autoOffMinutes = clamped }
        _ = clamshellManager.setAutoOffMinutes(clamped, ledger: ledger)
        refreshClamshellStatus()
        onStatusBarNeedsUpdate?()
    }

    public func toggleClamshellAwake() {
        // Retry off while either the desired state or the live probe says sleep is
        // disabled; an external SleepDisabled value must be turned off without a
        // fabricated ownership record.
        let status = clamshellManager
            .currentStatus(ledger: ledger, pauseOnBattery: config.clamshell.pauseOnBattery)
        setClamshellAwake(!(status.desiredEnabled || status.sleepDisabled))
    }

    @discardableResult
    public func setClamshellPauseOnBattery(_ pause: Bool) async -> Bool {
        let manager = clamshellManager
        let configURL = paths.configFile
        let stateURL = paths.stateFile
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try ClamshellPauseTransaction.apply(
                    pause,
                    configURL: configURL,
                    stateURL: stateURL,
                    manager: manager
                )
            }.value
            self.ledger = result.ledger
            self.config = AppConfig.load(from: configURL)
            self.lastError = nil
            self.refreshClamshellStatus()
            return true
        } catch {
            self.lastError = error.localizedDescription
            self.config = AppConfig.load(from: configURL)
            self.ledger = StateLedger.load(from: stateURL)
            self.refreshClamshellStatus()
            return false
        }
    }

    @discardableResult
    public func setupClamshellAuthorization() async -> Bool {
        guard !isClamshellAuthorizing else { return false }
        isClamshellAuthorizing = true
        defer { isClamshellAuthorizing = false }

        let manager = clamshellManager
        let prompt = L("power.clamshell.askpassPrompt")
        do {
            try await Task.detached(priority: .userInitiated) {
                try manager.setupAuthorization(prompt: prompt)
            }.value
            refreshClamshellStatus()
            return clamshellState != .notAuthorized
        } catch {
            lastError = error.localizedDescription
            refreshClamshellStatus()
            return false
        }
    }

    @discardableResult
    public func removeClamshellAuthorization() async -> Bool {
        guard !isClamshellAuthorizing else { return false }
        isClamshellAuthorizing = true
        defer { isClamshellAuthorizing = false }

        let manager = clamshellManager
        let stateURL = paths.stateFile
        let prompt = L("power.clamshell.askpassPrompt")
        do {
            try await Task.detached(priority: .userInitiated) {
                _ = try manager.removeAuthorization(stateFileURL: stateURL, prompt: prompt)
            }.value
            ledger = StateLedger.load(from: stateURL)
            refreshClamshellStatus()
            return true
        } catch {
            lastError = error.localizedDescription
            ledger = StateLedger.load(from: stateURL)
            refreshClamshellStatus()
            return false
        }
    }

    public func shutdownClamshellAwake() {
        mutateLedger { current in
            clamshellManager.shutdown(ledger: &current)
        }
        refreshClamshellStatus()
    }

    // MARK: - General Settings & CLI Sync

    public func setHideDockIconWhenClosed(_ hide: Bool) {
        mutateConfig { $0.general.hideDockIconWhenClosed = hide }
        onActivationPolicyNeedsUpdate?()
    }

    public func setShowMenuBarIcon(_ show: Bool) {
        mutateConfig { $0.general.showMenuBarIcon = show }
        onStatusBarNeedsUpdate?()
    }

    public func setAppearance(_ mode: String) {
        mutateConfig { $0.general.appearance = mode }
        applyAppearance()
    }

    public func setLanguage(_ lang: String) {
        Localization.setLanguage(lang)
        mutateConfig { $0.general.language = lang }
        onMenusNeedRebuild?()
    }

    public func syncCLIBinaryIfNeeded(force: Bool = false) {
        let fm = FileManager.default
        guard let bundledCLI = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(AppIdentity.cliName),
              fm.isExecutableFile(atPath: bundledCLI.path) else {
            cliInstalled = fm.isExecutableFile(atPath: paths.defaultCliInstallURL.path)
            return
        }

        let targetURL = paths.defaultCliInstallURL
        let binDir = targetURL.deletingLastPathComponent()

        if !force {
            if !config.general.autoSyncCliOnLaunch {
                cliInstalled = fm.isExecutableFile(atPath: targetURL.path)
                return
            }
            if let srcAttrs = try? fm.attributesOfItem(atPath: bundledCLI.path),
               let dstAttrs = try? fm.attributesOfItem(atPath: targetURL.path),
               let srcSize = srcAttrs[.size] as? Int64,
               let dstSize = dstAttrs[.size] as? Int64,
               srcSize == dstSize,
               (srcAttrs[.modificationDate] as? Date) == (dstAttrs[.modificationDate] as? Date) {
                cliInstalled = true
                return
            }
        }

        do {
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            // Copy binary instead of creating a symbolic link
            try fm.copyItem(at: bundledCLI, to: targetURL)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetURL.path)
            mutateLedger { $0.systemMutations.installedCliPath = targetURL.path }
            cliInstalled = true
        } catch {
            cliInstalled = fm.isExecutableFile(atPath: targetURL.path)
        }
    }

    // MARK: - Watchers

    private func setupFileWatchers() {
        let cw = FileWatcher(url: paths.configFile, debounceInterval: 0.4) { [weak self] in
            Task { @MainActor in self?.reloadFromDisk() }
        }
        cw.start()
        configWatcher = cw

        let ew = FileWatcher(url: paths.envFile, debounceInterval: 0.4) { [weak self] in
            Task { @MainActor in self?.reloadFromDisk() }
        }
        ew.start()
        envWatcher = ew

        configureLaunchAgentWatchers()
    }

    public func setHealthPollingEnabled(_ enabled: Bool) {
        if !enabled {
            healthTimer?.invalidate()
            healthTimer = nil
            return
        }
        guard watchersEnabled, healthTimer == nil else { return }
        refreshServices()
        healthTimer = Timer.scheduledTimer(withTimeInterval: config.services.healthPollIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshServices()
            }
        }
    }
}
