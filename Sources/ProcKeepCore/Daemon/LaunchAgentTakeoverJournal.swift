import Darwin
import Foundation

extension LaunchAgentImporter {
    /// Rejects destructive XDG cleanup while an interrupted takeover journal is still pending.
    public static func ensureNoPendingTakeover(paths: XDGPaths) throws {
        LaunchAgentMutationLock.lock.lock()
        defer { LaunchAgentMutationLock.lock.unlock() }
        let store = try LaunchAgentTakeoverJournal(paths: paths)
        guard !FileManager.default.fileExists(atPath: store.file.path) else {
            throw LaunchAgentTakeoverError.recoveryFailed(message: "resolve the interrupted takeover before resetting")
        }
    }

    /// Resolves an interrupted batch before the app starts managed services.
    public static func recoverPendingTakeover(
        paths: XDGPaths = .shared, runner: LaunchctlCommandRunner = .system
    ) throws {
        try PersistenceStore.withLock {
            LaunchAgentMutationLock.lock.lock()
            defer { LaunchAgentMutationLock.lock.unlock() }
            try LaunchAgentTakeoverJournal(paths: paths).recover(configFile: paths.configFile, runner: runner)
        }
    }
}

struct LaunchAgentTakeoverJournal {
    struct Item: Codable {
        let label: String
        let sourcePath: String
        let archiveName: String
        let digest: Data
        let wasLoaded: Bool
        let wasEnabled: Bool
    }

    struct ProposedService: Codable {
        let id: String
        let digest: Data

        init(_ spec: DaemonSpec) throws {
            id = spec.id
            digest = try Self.digest(of: spec)
        }

        func matches(_ config: AppConfig) -> Bool {
            guard let spec = config.daemon(for: id) else { return false }
            return (try? Self.digest(of: spec)) == digest
        }

        private static func digest(of spec: DaemonSpec) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return LaunchAgentIdentity.digest(of: try encoder.encode(spec))
        }
    }

    struct Record: Codable {
        let items: [Item]
        let proposedServices: [ProposedService]
        var attemptedCount = 0
        var mayHaveCommitted = false
        var configPath: String?
    }

    let directory: URL
    var file: URL { directory.appendingPathComponent("pending.json") }

    init(paths: XDGPaths) throws {
        let state = Self.canonical(paths.stateDir)
        let candidate = state.deletingLastPathComponent()
            .appendingPathComponent(state.lastPathComponent + "-launchagent-recovery", isDirectory: true)
        directory = Self.canonical(candidate)
        let resetDirs = [paths.configDir, paths.dataDir, paths.stateDir, paths.cacheDir, paths.runtimeDir]
        guard directory.path == candidate.path,
              !resetDirs.map(Self.canonical).contains(where: {
                  directory.pathComponents.starts(with: $0.pathComponents)
                    || $0.pathComponents.starts(with: directory.pathComponents)
              }) else {
            throw LaunchAgentTakeoverError.recoveryFailed(message: "backup directory overlaps a reset directory")
        }
    }

    private static func canonical(_ url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            tail.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        return tail.reversed().reduce(ancestor.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }
    }

    func createDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    func save(_ record: Record) throws {
        try createDirectory()
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
    }

    func clear() throws { try FileManager.default.removeItem(at: file) }

    func recover(configFile: URL, runner: LaunchctlCommandRunner) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return }
        do {
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
            guard (0...record.items.count).contains(record.attemptedCount),
                  record.items.count == record.proposedServices.count,
                  record.items.allSatisfy({ item in
                      item.sourcePath.hasPrefix("/") && !item.archiveName.isEmpty
                          && item.archiveName != "." && item.archiveName != ".." && !item.archiveName.contains("/")
                  }) else {
                throw LaunchAgentTakeoverError.recoveryFailed(message: "invalid takeover journal")
            }

            // The config is atomically saved. A matching batch and intact backups
            // mean the process exited after committing but before clearing the journal.
            if record.mayHaveCommitted, record.attemptedCount == record.items.count {
                let configURL = record.configPath.map { URL(fileURLWithPath: $0) } ?? configFile
                let config: AppConfig?
                do {
                    config = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: configURL))
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    config = nil
                }
                if let config, record.proposedServices.allSatisfy({ $0.matches(config) }) {
                    guard record.items.allSatisfy({ item in
                        LaunchAgentIdentity.matchesContent(
                            directory.appendingPathComponent(item.archiveName), label: item.label, digest: item.digest
                        )
                    }) else {
                        throw LaunchAgentTakeoverError.recoveryFailed(message: "committed takeover has a missing or changed backup")
                    }
                    try clear()
                    return
                }
            }

            let domain = "gui/\(getuid())"
            for item in record.items.prefix(record.attemptedCount).reversed() {
                try restore(item, domain: domain, runner: runner)
            }
            try clear()
        } catch {
            throw LaunchAgentTakeoverError.recoveryFailed(message: "\(file.path): \(error.localizedDescription)")
        }
    }

    private func restore(_ item: Item, domain: String, runner: LaunchctlCommandRunner) throws {
        let fm = FileManager.default
        let source = URL(fileURLWithPath: item.sourcePath)
        let backup = directory.appendingPathComponent(item.archiveName)
        if !fm.fileExists(atPath: source.path),
           LaunchAgentIdentity.matchesContent(backup, label: item.label, digest: item.digest) {
            try fm.moveItem(at: backup, to: source)
        }
        guard LaunchAgentIdentity.matchesContent(source, label: item.label, digest: item.digest) else {
            throw LaunchAgentTakeoverError.identityChanged(label: item.label, path: item.sourcePath)
        }

        let loaded = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: runner).keys.contains(item.label)
        if loaded {
            guard item.wasLoaded, LaunchAgentIdentity.launchdSourceMatches(
                source, label: item.label, domain: domain, runner: runner
            ) else {
                throw LaunchAgentTakeoverError.identityChanged(label: item.label, path: item.sourcePath)
            }
        }
        let target = "\(domain)/\(item.label)"
        func run(_ arguments: [String]) throws {
            let result = runner.run(arguments)
            guard result.exitStatus == 0 else {
                throw LaunchAgentTakeoverError.recoveryFailed(
                    message: "\(arguments.joined(separator: " ")) exited with status \(result.exitStatus)"
                )
            }
        }
        func enabled() throws -> Bool {
            let flags = try LaunchdStateProbe.disabledMap(domain: domain, runner: runner)
            let plistFlag = try LaunchAgentPlistFlags.disabled(atPath: source.path)
            return !(flags[item.label] ?? plistFlag ?? false)
        }
        if item.wasLoaded && !loaded {
            if try !enabled() { try run(["enable", target]) }
            try run(["bootstrap", domain, source.path])
        }
        if try enabled() != item.wasEnabled {
            try run([item.wasEnabled ? "enable" : "disable", target])
        }
        let expected = LaunchdStateExpectation(
            label: item.label, plistPath: source.path, wasLoaded: item.wasLoaded, wasEnabled: item.wasEnabled
        )
        let failures = LaunchdStateReadback.failures(for: [expected], domain: domain, runner: runner)
        guard failures.isEmpty else {
            throw LaunchAgentTakeoverError.recoveryFailed(message: failures.map(\.failure).joined(separator: "; "))
        }
    }
}
