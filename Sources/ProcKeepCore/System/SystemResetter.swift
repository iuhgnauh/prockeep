import Foundation
import ServiceManagement

public struct ResetSummary: Codable, Sendable, Equatable {
    public var stoppedServices: [String]
    public var keepAwakeStopped: Bool
    /// Tri-state detail for the clamshell sleep restore.
    public var clamshellSleepRecovery: ClamshellSleepRecovery
    public var unsetEnvKeys: [String]
    public var removedLoginItem: Bool
    public var removedCliBinary: Bool
    public var removedXDGDirs: Bool
    /// Human-readable descriptions of cleanup steps that failed during this reset.
    public var failures: [String]
    /// False when this reset could not write the recovery ledger to disk.
    public var stateLedgerPersisted: Bool

    public var hasFailures: Bool {
        clamshellSleepRecovery.isFailure || !failures.isEmpty || !stateLedgerPersisted
    }

    public init(
        stoppedServices: [String] = [],
        keepAwakeStopped: Bool = false,
        clamshellSleepRecovery: ClamshellSleepRecovery = .notNeeded,
        unsetEnvKeys: [String] = [],
        removedLoginItem: Bool = false,
        removedCliBinary: Bool = false,
        removedXDGDirs: Bool = false,
        failures: [String] = [],
        stateLedgerPersisted: Bool = true
    ) {
        self.stoppedServices = stoppedServices
        self.keepAwakeStopped = keepAwakeStopped
        self.clamshellSleepRecovery = clamshellSleepRecovery
        self.unsetEnvKeys = unsetEnvKeys
        self.removedLoginItem = removedLoginItem
        self.removedCliBinary = removedCliBinary
        self.removedXDGDirs = removedXDGDirs
        self.failures = failures
        self.stateLedgerPersisted = stateLedgerPersisted
    }

    private enum CodingKeys: String, CodingKey {
        case stoppedServices
        case keepAwakeStopped
        case clamshellSleepRecovery
        case unsetEnvKeys
        case removedLoginItem
        case removedCliBinary
        case removedXDGDirs
        case failures
        case stateLedgerPersisted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.stoppedServices = try c.decodeIfPresent([String].self, forKey: .stoppedServices) ?? []
        self.keepAwakeStopped = try c.decodeIfPresent(Bool.self, forKey: .keepAwakeStopped) ?? false
        self.clamshellSleepRecovery = try c.decodeIfPresent(
            ClamshellSleepRecovery.self,
            forKey: .clamshellSleepRecovery
        ) ?? .notNeeded
        self.unsetEnvKeys = try c.decodeIfPresent([String].self, forKey: .unsetEnvKeys) ?? []
        self.removedLoginItem = try c.decodeIfPresent(Bool.self, forKey: .removedLoginItem) ?? false
        self.removedCliBinary = try c.decodeIfPresent(Bool.self, forKey: .removedCliBinary) ?? false
        self.removedXDGDirs = try c.decodeIfPresent(Bool.self, forKey: .removedXDGDirs) ?? false
        self.failures = try c.decodeIfPresent([String].self, forKey: .failures) ?? []
        self.stateLedgerPersisted = try c.decodeIfPresent(Bool.self, forKey: .stateLedgerPersisted) ?? true
    }
}

public protocol LoginItemResetting: Sendable {
    func removeLoginItem(recordedInstalled: Bool) async throws -> Bool
}

public struct DefaultLoginItemResetter: LoginItemResetting {
    private let unregisterMainAppService: @Sendable () async throws -> Bool

    public init() {
        self.init(unregisterMainAppService: Self.unregisterSystemLoginItem)
    }

    init(unregisterMainAppService: @escaping @Sendable () async throws -> Bool) {
        self.unregisterMainAppService = unregisterMainAppService
    }

    public func removeLoginItem(recordedInstalled: Bool) async throws -> Bool {
        try await unregisterMainAppService()
    }

    private static func unregisterSystemLoginItem() async throws -> Bool {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return false
        }
        let service = SMAppService.mainApp
        guard service.status == .enabled || service.status == .requiresApproval else {
            return false
        }
        try await service.unregister()
        return true
    }
}

public enum SystemResetter {
    public static func resetAll(
        paths: XDGPaths = .shared,
        supervisor: ProcessSupervisor? = nil,
        crashRecovery: CrashRecoveryController? = nil,
        clamshellManager: ClamshellManager? = nil,
        loginItem: (any LoginItemResetting)? = nil,
        removeXDG: Bool = false,
        removeCli: Bool = false,
        unsetEnv: Bool = true
    ) async -> ResetSummary {
        crashRecovery?.markCleanExitAndStop()
        let envConfig = EnvConfig.load(from: paths.envFile)

        var stoppedServices: [String] = []
        if let supervisor {
            let ids = AppConfig.load(from: paths.configFile).daemons.map(\.id)
            stoppedServices = ids.filter { supervisor.state(for: $0).isRunning }
            await supervisor.stopAll(ids: ids)
        }

        var failures: [String] = []
        var removedLoginItem = false
        if let loginItem {
            do {
                let recorded = StateLedger.load(from: paths.stateFile).systemMutations.loginItemInstalled
                removedLoginItem = try await loginItem.removeLoginItem(recordedInstalled: recorded)
            } catch {
                failures.append("Failed to remove the login item: \(error.localizedDescription)")
            }
        }

        return PersistenceStore.withLock {
            var config = AppConfig.load(from: paths.configFile)
            var ledger = StateLedger.load(from: paths.stateFile)
            ledger.desiredRunningServices = []
            ledger.clamshellDesiredEnabled = false

            let hadKeepAwake = ledger.keepAwake.enabled || supervisor?.isKeepAwakeActive == true
            supervisor?.stopKeepAwake(ledger: &ledger)

            let effectiveClamshell = clamshellManager ?? ClamshellManager()
            let clamshellRecovery = effectiveClamshell.restoreIfModifiedByTool(ledger: &ledger)

            var unsetEnvKeys: [String] = []
            if unsetEnv {
                for item in envConfig.variables where item.enabled && EnvItem.isValidKey(item.key) {
                    if EnvPlanner.unsetLaunchctlEnv(key: item.key) {
                        unsetEnvKeys.append(item.key)
                    }
                }
            }

            if removedLoginItem {
                ledger.systemMutations.loginItemInstalled = false
            }

            var removedCliBinary = false
            if removeCli, let cliPath = ledger.systemMutations.installedCliPath {
                do {
                    try FileManager.default.removeItem(atPath: cliPath)
                    removedCliBinary = true
                    ledger.systemMutations.installedCliPath = nil
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    ledger.systemMutations.installedCliPath = nil
                } catch {
                    failures.append("Failed to remove CLI binary \(cliPath): \(error.localizedDescription)")
                }
            }

            config.general.launchAtLogin = false
            config.services.crashRecoveryWatchdog = false
            config.clamshell = ClamshellConfig()

            let fm = FileManager.default
            var removedXDGDirs = false
            var stateLedgerPersisted = true

            func persistConfig() {
                do {
                    try config.save(to: paths.configFile)
                } catch {
                    failures.append(
                        "Failed to save reset configuration \(paths.configFile.path): \(error.localizedDescription)"
                    )
                }
            }

            func persistLedger() {
                do {
                    try ledger.save(to: paths.stateFile)
                } catch {
                    stateLedgerPersisted = false
                    failures.append(
                        "Failed to save recovery ledger \(paths.stateFile.path): \(error.localizedDescription)"
                    )
                }
            }

            var canRemoveXDG = removeXDG
            if removeXDG {
                do {
                    try LaunchAgentImporter.ensureNoPendingTakeover(paths: paths)
                } catch {
                    canRemoveXDG = false
                    failures.append("Preserved XDG directories because a LaunchAgent takeover is pending: \(error.localizedDescription)")
                }
            }

            if canRemoveXDG {
                if clamshellRecovery.isFailure {
                    persistConfig()
                    persistLedger()

                    let retryRecordOnDisk = stateLedgerPersisted
                        || hasValidRetryLedgerOnDisk(at: paths.stateFile)
                    if retryRecordOnDisk {
                        let protectedPaths = [
                            normalizedPath(paths.stateFile),
                            normalizedPath(paths.configFile)
                        ]
                        for dir in [paths.dataDir, paths.cacheDir, paths.runtimeDir] {
                            let dirPath = normalizedPath(dir)
                            guard !protectedPaths.contains(where: {
                                isSameOrAncestorPath(dirPath, of: $0)
                            }) else { continue }
                            removeDirectory(dir, failures: &failures)
                        }
                    } else {
                        failures.append(
                            "Skipped XDG cleanup because the failed sleep recovery record could not be persisted"
                        )
                    }
                } else {
                    let dirs = [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir]
                    var removedAll = true
                    for dir in dirs {
                        do {
                            if fm.fileExists(atPath: dir.path) {
                                try fm.removeItem(at: dir)
                            }
                        } catch {
                            removedAll = false
                            failures.append(
                                "Failed to remove XDG directory \(dir.path): \(error.localizedDescription)"
                            )
                        }
                    }
                    removedXDGDirs = removedAll && dirs.allSatisfy { !fm.fileExists(atPath: $0.path) }
                }
            } else {
                persistConfig()
                persistLedger()
            }

            return ResetSummary(
                stoppedServices: stoppedServices,
                keepAwakeStopped: hadKeepAwake,
                clamshellSleepRecovery: clamshellRecovery,
                unsetEnvKeys: unsetEnvKeys,
                removedLoginItem: removedLoginItem,
                removedCliBinary: removedCliBinary,
                removedXDGDirs: removedXDGDirs,
                failures: failures,
                stateLedgerPersisted: stateLedgerPersisted
            )
        }
    }

    private static func normalizedPath(_ url: URL) -> String {
        let fm = FileManager.default
        var existingAncestor = url.standardizedFileURL
        var trailingComponents: [String] = []
        while existingAncestor.path != "/" && !fm.fileExists(atPath: existingAncestor.path) {
            trailingComponents.insert(existingAncestor.lastPathComponent, at: 0)
            existingAncestor.deleteLastPathComponent()
        }
        var resolved = existingAncestor.resolvingSymlinksInPath()
        for component in trailingComponents {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    private static func isSameOrAncestorPath(_ ancestorPath: String, of descendantPath: String) -> Bool {
        let ancestor = NSString(string: ancestorPath).pathComponents
        let descendant = NSString(string: descendantPath).pathComponents
        guard ancestor.count <= descendant.count else { return false }
        return ancestor == Array(descendant.prefix(ancestor.count))
    }

    private static func removeDirectory(_ url: URL, failures: inout [String]) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            failures.append("Failed to remove XDG directory \(url.path): \(error.localizedDescription)")
        }
    }

    private static func hasValidRetryLedgerOnDisk(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return StateLedger.load(from: url).systemMutations.clamshellDisabledByTool
    }
}
