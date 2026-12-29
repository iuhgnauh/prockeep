import Darwin
import Foundation

public struct LaunchctlCommandResult: Sendable, Equatable {
    public var exitStatus: Int32
    public var output: Data

    public init(exitStatus: Int32, output: Data = Data()) {
        self.exitStatus = exitStatus
        self.output = output
    }
}

/// Injectable launchctl runner so LaunchAgent mutations can be exercised with a
/// fake command surface instead of touching real user services.
public struct LaunchctlCommandRunner: Sendable {
    private let handler: @Sendable (String, [String]) -> LaunchctlCommandResult

    public init(_ handler: @escaping @Sendable (String, [String]) -> LaunchctlCommandResult) {
        self.handler = handler
    }

    public func run(_ arguments: [String], executable: String = "/bin/launchctl") -> LaunchctlCommandResult {
        handler(executable, arguments)
    }

    public static let system = LaunchctlCommandRunner { executable, arguments in
        let result = ProcessTable.runSync(
            executable: executable,
            arguments: arguments,
            captureOutput: true,
            mergeStderr: true
        )
        return LaunchctlCommandResult(exitStatus: result.exitStatus, output: result.output)
    }
}

enum LaunchdStateProbeError: Error, Equatable {
    case queryFailed(command: String, exitStatus: Int32)
}

/// Read-only launchd state probes shared by takeover and removal.
///
/// Every probe queries one explicit domain (the caller's gui/<uid>), so state
/// reads and mutations always address the same domain. A non-zero exit or a
/// missing/malformed block is a query failure rather than "not loaded".
enum LaunchdStateProbe {
    static func loadedPIDs(domain: String, runner: LaunchctlCommandRunner) throws -> [String: Int32?] {
        let result = runner.run(["print", domain])
        guard result.exitStatus == 0,
              let services = LaunchdOutputParser.parseLaunchctlPrintServices(
                  from: String(decoding: result.output, as: UTF8.self)
              ) else {
            throw LaunchdStateProbeError.queryFailed(command: "print \(domain)", exitStatus: result.exitStatus)
        }
        return services
    }

    static func disabledMap(domain: String, runner: LaunchctlCommandRunner) throws -> [String: Bool] {
        let result = runner.run(["print-disabled", domain])
        guard result.exitStatus == 0,
              let disabled = LaunchdOutputParser.parseDisabledMap(
                  from: String(decoding: result.output, as: UTF8.self)
              ) else {
            throw LaunchdStateProbeError.queryFailed(
                command: "print-disabled \(domain)",
                exitStatus: result.exitStatus
            )
        }
        return disabled
    }
}

/// Expected launchd state after a rollback. Readback compares these values with
/// fresh domain queries instead of trusting command exit codes.
struct LaunchdStateExpectation {
    var label: String
    var plistPath: String
    var wasLoaded: Bool
    var wasEnabled: Bool
}

enum LaunchdStateReadback {
    /// Re-queries the domain and reports every mismatch or failed readback.
    static func failures(
        for expectations: [LaunchdStateExpectation],
        domain: String,
        runner: LaunchctlCommandRunner
    ) -> [(label: String, failure: String)] {
        guard !expectations.isEmpty else { return [] }

        let disabledMap: [String: Bool]
        let loadedPIDs: [String: Int32?]
        do {
            disabledMap = try LaunchdStateProbe.disabledMap(domain: domain, runner: runner)
            loadedPIDs = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: runner)
        } catch let error as LaunchdStateProbeError {
            switch error {
            case .queryFailed(let command, let exitStatus):
                return expectations.map {
                    (label: $0.label, failure: "readback '\(command)' failed (exit \(exitStatus))")
                }
            }
        } catch {
            return expectations.map {
                (label: $0.label, failure: "readback failed: \(error.localizedDescription)")
            }
        }

        let fm = FileManager.default
        var failures: [(label: String, failure: String)] = []
        for expectation in expectations {
            let plistExists = fm.fileExists(atPath: expectation.plistPath)
            if !plistExists {
                failures.append((
                    label: expectation.label,
                    failure: "restore \(expectation.plistPath) (plist missing after rollback)"
                ))
            }
            let actualLoaded = loadedPIDs.keys.contains(expectation.label)
            if actualLoaded != expectation.wasLoaded {
                failures.append((
                    label: expectation.label,
                    failure: "readback loaded state mismatch (expected \(expectation.wasLoaded), actual \(actualLoaded))"
                ))
            }
            let plistDisabled: Bool?
            var plistFlagReadable = true
            if plistExists {
                do {
                    plistDisabled = try LaunchAgentPlistFlags.disabled(atPath: expectation.plistPath)
                } catch {
                    // A present but unreadable plist cannot confirm the
                    // enabled state. Reporting the failure keeps rollback
                    // from treating an unknown flag as "enabled".
                    plistDisabled = nil
                    plistFlagReadable = false
                    failures.append((
                        label: expectation.label,
                        failure: "readback \(expectation.plistPath) disabled flag failed: \(error)"
                    ))
                }
            } else {
                plistDisabled = nil
            }
            guard plistFlagReadable else { continue }
            let actualEnabled = !(disabledMap[expectation.label] ?? plistDisabled ?? false)
            if actualEnabled != expectation.wasEnabled {
                failures.append((
                    label: expectation.label,
                    failure: "readback enabled state mismatch (expected \(expectation.wasEnabled), actual \(actualEnabled))"
                ))
            }
        }
        return failures
    }
}

enum LaunchdOutputParser {
    /// Parses `launchctl print-disabled <domain>`. Returns nil when the
    /// `disabled services = { ... }` block is missing or unterminated.
    static func parseDisabledMap(from output: String) -> [String: Bool]? {
        guard let block = braceBlock(in: output, openingLine: "disabled services = {") else {
            return nil
        }
        var result: [String: Bool] = [:]
        for rawLine in block {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\""), let arrowRange = line.range(of: "\" => ") else {
                continue
            }
            let labelStart = line.index(after: line.startIndex)
            let label = String(line[labelStart..<arrowRange.lowerBound])
            let state = line[arrowRange.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
            if state == "disabled" || state == "true" {
                result[label] = true
            } else if state == "enabled" || state == "false" {
                result[label] = false
            }
        }
        return result
    }

    /// Parses the `services = { ... }` block of `launchctl print <domain>`.
    /// Each entry is `PID FLAGS LABEL`; a zero or `-` PID means loaded but idle.
    static func parseLaunchctlPrintServices(from output: String) -> [String: Int32?]? {
        guard let block = braceBlock(in: output, openingLine: "services = {") else {
            return nil
        }
        var result: [String: Int32?] = [:]
        for rawLine in block {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let parts = line.split(maxSplits: 2, omittingEmptySubsequences: true) {
                $0 == " " || $0 == "\t"
            }
            guard parts.count == 3 else { continue }
            let pidToken = String(parts[0])
            let label = String(parts[2]).trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty else { continue }
            let pid: Int32?
            if pidToken == "-" {
                pid = nil
            } else if let value = Int32(pidToken) {
                pid = value == 0 ? nil : value
            } else {
                continue
            }
            result[label] = pid
        }
        return result
    }

    /// Extracts the lines between an opening block line and the next line whose
    /// trimmed content is a closing brace. nil means absent or unterminated.
    private static func braceBlock(in output: String, openingLine: String) -> [String]? {
        var inside = false
        var block: [String] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if !inside {
                guard trimmed.hasPrefix(openingLine) else { continue }
                let remainder = trimmed.dropFirst(openingLine.count).trimmingCharacters(in: .whitespaces)
                if remainder == "}" { return [] }
                inside = true
                continue
            }
            if trimmed == "}" { return block }
            block.append(rawLine)
        }
        return nil
    }
}

enum LaunchAgentPlistFlagsError: Error, Equatable {
    case unreadable(path: String)
}

enum LaunchAgentPlistFlags {
    /// Returns the plist-level Disabled flag, or nil when the key is absent.
    /// Throws when the plist cannot be read or parsed.
    static func disabled(atPath path: String) throws -> Bool? {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw LaunchAgentPlistFlagsError.unreadable(path: path)
        }
        guard let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = raw as? [String: Any] else {
            throw LaunchAgentPlistFlagsError.unreadable(path: path)
        }
        return dict["Disabled"] as? Bool
    }
}

public enum LaunchAgentTakeoverError: Error, LocalizedError, Equatable {
    case plistMissing(label: String, path: String)
    case plistUnreadable(label: String, path: String)
    case identityChanged(label: String, path: String)
    case recoveryFailed(message: String)
    case stateQueryFailed(command: String, exitStatus: Int32)
    case bootoutFailed(label: String, exitStatus: Int32)
    case archiveFailed(label: String, message: String)
    case configCommitFailed(message: String)
    case rollbackFailed(labels: [String], failedCommands: [String], message: String)

    public var errorDescription: String? {
        switch self {
        case .plistMissing(let label, let path):
            return "LaunchAgent plist for '\(label)' is missing at \(path)"
        case .plistUnreadable(let label, let path):
            return "LaunchAgent plist for '\(label)' is not readable at \(path)"
        case .identityChanged(let label, let path):
            return "LaunchAgent '\(label)' or its loaded source changed at \(path); rescan and try again"
        case .recoveryFailed(let message):
            return "LaunchAgent transaction recovery failed: \(message)"
        case .stateQueryFailed(let command, let exitStatus):
            return "Failed to query launchd state with '\(command)' (exit status \(exitStatus))"
        case .bootoutFailed(let label, let exitStatus):
            return "launchctl bootout failed for '\(label)' (exit status \(exitStatus))"
        case .archiveFailed(let label, let message):
            return "Failed to archive LaunchAgent '\(label)': \(message)"
        case .configCommitFailed(let message):
            return "Failed to commit imported services: \(message)"
        case .rollbackFailed(let labels, let failedCommands, let message):
            let commands = failedCommands.isEmpty ? "unknown" : failedCommands.joined(separator: ", ")
            return "Failed to roll back imported LaunchAgents \(labels.joined(separator: ", "))"
                + " (failed: \(commands)): \(message)"
        }
    }
}

private struct TakeoverPreflightItem {
    var agent: DiscoveredLaunchAgent
    var identity: LaunchAgentIdentity
    var wasLoaded: Bool
    var wasEnabled: Bool
}

private struct AppliedTakeover {
    var agent: DiscoveredLaunchAgent
    var digest: Data
    var wasLoaded: Bool
    var wasEnabled: Bool
    var bootedOut: Bool
    var archiveURL: URL?
}

public struct DiscoveredLaunchAgent: Sendable, Equatable, Identifiable {
    public var id: String { label }
    public var label: String
    public var plistPath: String
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String?
    public var environment: [String: String]
    public var runAtLoad: Bool
    public var keepAlive: Bool
    public var isAlreadyManaged: Bool
    var plistIdentity: LaunchAgentIdentity?

    public init(
        label: String,
        plistPath: String,
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        runAtLoad: Bool = false,
        keepAlive: Bool = false,
        isAlreadyManaged: Bool = false
    ) {
        self.label = label
        self.plistPath = plistPath
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.isAlreadyManaged = isAlreadyManaged
    }

    public func makeDaemonSpec(existingIDs: Set<String> = []) -> DaemonSpec {
        let baseName = URL(fileURLWithPath: executable).lastPathComponent
        var candidate = CommandLineParser.sanitizeID(baseName.isEmpty ? label : baseName)
        if existingIDs.contains(candidate) {
            candidate = CommandLineParser.sanitizeID(label)
        }
        if existingIDs.contains(candidate) {
            var suffix = 2
            while existingIDs.contains("\(candidate)-\(suffix)") {
                suffix += 1
            }
            candidate = "\(candidate)-\(suffix)"
        }

        let displayName = baseName.isEmpty ? label : baseName
        return DaemonSpec(
            id: candidate,
            name: displayName,
            description: "Imported from LaunchAgent \(label)",
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            restartPolicy: keepAlive ? .onFailure : .never,
            startupPolicy: (runAtLoad || keepAlive) ? .always : .manual
        )
    }
}

public enum LaunchAgentImporter {
    public static func defaultLaunchAgentsDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    public static func scan(
        directory: URL = defaultLaunchAgentsDirectory(),
        existingDaemons: [DaemonSpec] = []
    ) -> [DiscoveredLaunchAgent] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let existingExecutables = Set(existingDaemons.map { $0.resolvedExecutable })

        var results: [DiscoveredLaunchAgent] = []
        for url in items where url.pathExtension == "plist" {
            guard let agent = parsePlist(at: url, existingExecutables: existingExecutables) else {
                continue
            }
            results.append(agent)
        }
        return results.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    public static func parsePlist(
        at url: URL,
        existingExecutables: Set<String> = []
    ) -> DiscoveredLaunchAgent? {
        guard let (identity, plist) = try? LaunchAgentIdentity.read(url) else { return nil }
        return parsePlist(at: url, dict: plist, identity: identity, existingExecutables: existingExecutables)
    }

    static func parsePlist(
        at url: URL, dict: [String: Any], identity: LaunchAgentIdentity,
        existingExecutables: Set<String> = []
    ) -> DiscoveredLaunchAgent? {

        guard let label = dict["Label"] as? String, !label.isEmpty else {
            return nil
        }
        if label == AppIdentity.bundleIdentifier || label.hasPrefix("com.apple.") || isVendorHelperLabel(label) {
            return nil
        }

        // Skip .app GUI wrapper LaunchAgents so ProcKeep remains focused on CLI daemons
        if dict["BundleProgram"] != nil {
            return nil
        }

        let programArgs = (dict["ProgramArguments"] as? [String]) ?? []
        let explicitProgram = dict["Program"] as? String
        let executable: String
        let args: [String]
        if let explicitProgram, !explicitProgram.isEmpty {
            executable = XDGPaths.expandTilde(explicitProgram)
            args = programArgs.count > 1 && programArgs.first == explicitProgram
                ? Array(programArgs.dropFirst())
                : programArgs
        } else if let first = programArgs.first, !first.isEmpty {
            executable = XDGPaths.expandTilde(first)
            args = Array(programArgs.dropFirst())
        } else {
            return nil
        }

        if executable.contains(".app/Contents/") || executable.contains("/Library/Application Support/") {
            return nil
        }

        let workDir = (dict["WorkingDirectory"] as? String).map { XDGPaths.expandTilde($0) }
        let env = (dict["EnvironmentVariables"] as? [String: String]) ?? [:]
        let runAtLoad = (dict["RunAtLoad"] as? Bool) ?? false
        let keepAlive: Bool
        if let b = dict["KeepAlive"] as? Bool {
            keepAlive = b
        } else if dict["KeepAlive"] is [String: Any] {
            keepAlive = true
        } else {
            keepAlive = false
        }

        // Skip event/watch/schedule-triggered one-shot helpers (such as steamclean) when not persistent
        let hasEventTriggers = dict["WatchPaths"] != nil
            || dict["StartInterval"] != nil
            || dict["StartCalendarInterval"] != nil
            || dict["QueueDirectories"] != nil
            || dict["LaunchEvents"] != nil
        if hasEventTriggers && !keepAlive {
            return nil
        }

        let alreadyManaged = existingExecutables.contains(executable)

        var agent = DiscoveredLaunchAgent(
            label: label,
            plistPath: url.path,
            executable: executable,
            arguments: args,
            workingDirectory: workDir,
            environment: env,
            runAtLoad: runAtLoad,
            keepAlive: keepAlive,
            isAlreadyManaged: alreadyManaged
        )
        agent.plistIdentity = identity
        return agent
    }

    @discardableResult
    public static func importAgent(
        _ agent: DiscoveredLaunchAgent,
        into config: inout AppConfig,
        bootoutAndArchivePlist: Bool,
        paths: XDGPaths = .shared
    ) throws -> DaemonSpec {
        let specs = try takeOver(
            agents: [agent],
            config: &config,
            bootoutAndArchivePlist: bootoutAndArchivePlist,
            paths: paths,
            commit: { candidate in
                if bootoutAndArchivePlist { try candidate.save(to: paths.configFile) }
            }
        )
        return specs[0]
    }

    /// Transactional batch takeover used by the GUI and CLI import flows.
    ///
    /// The proposal is applied to a copy of the config. All targets are
    /// preflighted first: each plist must exist and be readable, and the launchd
    /// state queries must succeed against the caller's gui/<uid> domain. Any
    /// preflight failure aborts before a bootout or archive move. Loaded items
    /// are then booted out and their plists moved to unique archive names; the
    /// commit closure receives the proposed config and is expected to persist
    /// it. When anything fails, archived plists are moved back and the original
    /// enabled/loaded state is restored (flag first, then bootstrap) before the
    /// error is rethrown. The caller's config is only mutated after a
    /// successful commit.
    @discardableResult
    public static func takeOver(
        agents: [DiscoveredLaunchAgent],
        config: inout AppConfig,
        bootoutAndArchivePlist: Bool,
        paths: XDGPaths = .shared,
        runner: LaunchctlCommandRunner = .system,
        commit: (inout AppConfig) throws -> Void
    ) throws -> [DaemonSpec] {
        try takeOver(
            agents: agents, config: &config, bootoutAndArchivePlist: bootoutAndArchivePlist,
            paths: paths, runner: runner, persistedConfig: paths.configFile, commit: commit
        )
    }

    private static func takeOver(
        agents: [DiscoveredLaunchAgent], config: inout AppConfig, bootoutAndArchivePlist: Bool,
        paths: XDGPaths, runner: LaunchctlCommandRunner, persistedConfig: URL,
        commit: (inout AppConfig) throws -> Void
    ) throws -> [DaemonSpec] {
        guard !agents.isEmpty else { return [] }

        var proposed = config
        let specs = appendSpecs(for: agents, to: &proposed)
        guard bootoutAndArchivePlist else {
            try commitProposal(proposed, into: &config, commit: commit)
            return specs
        }

        return try PersistenceStore.withLock {
            LaunchAgentMutationLock.lock.lock()
            defer { LaunchAgentMutationLock.lock.unlock() }
            let journal = try LaunchAgentTakeoverJournal(paths: paths)
            try journal.recover(configFile: paths.configFile, runner: runner)
            let domain = "gui/\(getuid())"
            let preflight = try preflightTakeover(agents: agents, domain: domain, runner: runner)
            var sourcePaths = Set<String>()
            var labels = Set<String>()
            var reserved = Set<String>()
            let items = try preflight.map { item in
                let source = URL(fileURLWithPath: item.agent.plistPath)
                guard sourcePaths.insert(source.standardizedFileURL.resolvingSymlinksInPath().path).inserted,
                      labels.insert(item.agent.label).inserted else {
                    throw LaunchAgentTakeoverError.identityChanged(label: item.agent.label, path: source.path)
                }
                let name = uniqueArchiveURL(for: source, in: journal.directory, reserved: &reserved).lastPathComponent
                return LaunchAgentTakeoverJournal.Item(
                    label: item.agent.label, sourcePath: source.path, archiveName: name, digest: item.identity.digest,
                    wasLoaded: item.wasLoaded, wasEnabled: item.wasEnabled
                )
            }
            var record = LaunchAgentTakeoverJournal.Record(
                items: items, proposedServices: try specs.map(LaunchAgentTakeoverJournal.ProposedService.init),
                configPath: persistedConfig.standardizedFileURL.path
            )
            try journal.save(record)
            var applied: [AppliedTakeover] = []
            do {
                for (offset, item) in preflight.enumerated() {
                    let source = URL(fileURLWithPath: item.agent.plistPath)
                    let loaded = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: runner).keys.contains(item.agent.label)
                    guard loaded == item.wasLoaded,
                          !loaded || LaunchAgentIdentity.launchdSourceMatches(
                              source, label: item.agent.label, domain: domain, runner: runner
                          ),
                          item.identity.matches(source) else {
                        throw LaunchAgentTakeoverError.identityChanged(label: item.agent.label, path: source.path)
                    }
                    record.attemptedCount = offset + 1
                    try journal.save(record)
                    applied.append(AppliedTakeover(
                        agent: item.agent, digest: item.identity.digest, wasLoaded: item.wasLoaded, wasEnabled: item.wasEnabled,
                        bootedOut: false, archiveURL: nil
                    ))
                    if item.wasLoaded {
                        let bootout = runner.run(["bootout", "\(domain)/\(item.agent.label)"])
                        guard bootout.exitStatus == 0 else {
                            throw LaunchAgentTakeoverError.bootoutFailed(label: item.agent.label, exitStatus: bootout.exitStatus)
                        }
                        applied[offset].bootedOut = true
                    }
                    guard item.identity.matches(source) else {
                        throw LaunchAgentTakeoverError.identityChanged(label: item.agent.label, path: source.path)
                    }
                    let backup = journal.directory.appendingPathComponent(items[offset].archiveName)
                    do {
                        try FileManager.default.moveItem(at: source, to: backup)
                        applied[offset].archiveURL = backup
                    } catch {
                        throw LaunchAgentTakeoverError.archiveFailed(label: item.agent.label, message: error.localizedDescription)
                    }
                    guard LaunchAgentIdentity.matchesContent(backup, label: item.agent.label, digest: item.identity.digest) else {
                        throw LaunchAgentTakeoverError.identityChanged(label: item.agent.label, path: backup.path)
                    }
                }
                record.mayHaveCommitted = true
                try journal.save(record)
                try commitProposal(proposed, into: &config, commit: commit)
            } catch {
                let rollback = rollbackTakeover(applied, domain: domain, runner: runner)
                guard rollback.failedLabels.isEmpty else {
                    throw LaunchAgentTakeoverError.rollbackFailed(
                        labels: rollback.failedLabels.sorted(), failedCommands: rollback.failedCommands,
                        message: error.localizedDescription
                    )
                }
                try journal.clear()
                throw error
            }
            try journal.clear()
            return specs
        }
    }

    /// Loads the config, runs the takeover transaction and persists the config
    /// atomically under the persistence lock. This is the preferred entry point
    /// for command handlers because a failed save rolls the takeover back.
    @discardableResult
    public static func takeOver(
        agents: [DiscoveredLaunchAgent],
        configFile: URL,
        bootoutAndArchivePlist: Bool,
        paths: XDGPaths = .shared,
        runner: LaunchctlCommandRunner = .system
    ) throws -> [DaemonSpec] {
        try PersistenceStore.withLock {
            var config = AppConfig.load(from: configFile)
            return try takeOver(
                agents: agents,
                config: &config,
                bootoutAndArchivePlist: bootoutAndArchivePlist,
                paths: paths,
                runner: runner,
                persistedConfig: configFile,
                commit: { candidate in
                    try candidate.save(to: configFile)
                }
            )
        }
    }

    private static func uniqueArchiveURL(for sourceURL: URL, in directory: URL, reserved: inout Set<String>) -> URL {
        let fm = FileManager.default
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let ext = sourceURL.pathExtension
        var candidate = directory.appendingPathComponent(sourceURL.lastPathComponent)
        var suffix = 1
        while fm.fileExists(atPath: candidate.path) || reserved.contains(candidate.lastPathComponent) {
            let name = ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)"
            candidate = directory.appendingPathComponent(name)
            suffix += 1
        }
        reserved.insert(candidate.lastPathComponent)
        return candidate
    }

    private static func appendSpecs(
        for agents: [DiscoveredLaunchAgent],
        to proposed: inout AppConfig
    ) -> [DaemonSpec] {
        var specs: [DaemonSpec] = []
        for agent in agents {
            let spec = agent.makeDaemonSpec(existingIDs: Set(proposed.daemons.map(\.id)))
            proposed.daemons.append(spec)
            specs.append(spec)
        }
        return specs
    }

    private static func commitProposal(
        _ proposal: AppConfig,
        into config: inout AppConfig,
        commit: (inout AppConfig) throws -> Void
    ) throws {
        var committed = proposal
        do {
            try commit(&committed)
        } catch {
            throw LaunchAgentTakeoverError.configCommitFailed(message: error.localizedDescription)
        }
        config = committed
    }

    private static func preflightTakeover(
        agents: [DiscoveredLaunchAgent],
        domain: String,
        runner: LaunchctlCommandRunner
    ) throws -> [TakeoverPreflightItem] {
        let fm = FileManager.default
        var snapshots: [(LaunchAgentIdentity, Bool)] = []
        for agent in agents {
            let source = URL(fileURLWithPath: agent.plistPath)
            guard fm.fileExists(atPath: source.path) else {
                throw LaunchAgentTakeoverError.plistMissing(label: agent.label, path: source.path)
            }
            guard let (identity, plist) = try? LaunchAgentIdentity.read(source) else {
                throw LaunchAgentTakeoverError.plistUnreadable(label: agent.label, path: source.path)
            }
            guard source.pathExtension == "plist" else {
                throw LaunchAgentTakeoverError.identityChanged(label: agent.label, path: source.path)
            }
            var expected = agent
            expected.plistIdentity = identity
            expected.isAlreadyManaged = false
            guard agent.plistIdentity == nil || agent.plistIdentity == identity,
                  parsePlist(at: source, dict: plist, identity: identity) == expected else {
                throw LaunchAgentTakeoverError.identityChanged(label: agent.label, path: source.path)
            }
            snapshots.append((identity, plist["Disabled"] as? Bool ?? false))
        }

        let disabledMap: [String: Bool]
        let loadedPIDs: [String: Int32?]
        do {
            disabledMap = try LaunchdStateProbe.disabledMap(domain: domain, runner: runner)
            loadedPIDs = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: runner)
        } catch let error as LaunchdStateProbeError {
            switch error {
            case .queryFailed(let command, let exitStatus):
                throw LaunchAgentTakeoverError.stateQueryFailed(command: command, exitStatus: exitStatus)
            }
        }

        return try zip(agents, snapshots).map { agent, snapshot in
            let wasLoaded = loadedPIDs.keys.contains(agent.label)
            if wasLoaded, !LaunchAgentIdentity.launchdSourceMatches(
                URL(fileURLWithPath: agent.plistPath), label: agent.label, domain: domain, runner: runner
            ) {
                throw LaunchAgentTakeoverError.identityChanged(label: agent.label, path: agent.plistPath)
            }
            return TakeoverPreflightItem(
                agent: agent, identity: snapshot.0, wasLoaded: wasLoaded,
                wasEnabled: !(disabledMap[agent.label] ?? snapshot.1)
            )
        }
    }

    private struct RollbackOutcome {
        var failedLabels: Set<String> = []
        var failedCommands: [String] = []

        mutating func recordFailure(label: String, command: String) {
            failedLabels.insert(label)
            failedCommands.append("\(label): \(command)")
        }
    }

    private static func rollbackTakeover(
        _ applied: [AppliedTakeover],
        domain: String,
        runner: LaunchctlCommandRunner
    ) -> RollbackOutcome {
        var outcome = RollbackOutcome()
        let fm = FileManager.default

        for item in applied.reversed() {
            let sourceURL = URL(fileURLWithPath: item.agent.plistPath)
            if let archiveURL = item.archiveURL {
                guard LaunchAgentIdentity.matchesContent(archiveURL, label: item.agent.label, digest: item.digest) else {
                    outcome.recordFailure(label: item.agent.label, command: "archive contents changed")
                    continue
                }
                if fm.fileExists(atPath: sourceURL.path) {
                    outcome.recordFailure(
                        label: item.agent.label,
                        command: "restore \(archiveURL.path) -> \(sourceURL.path) (destination exists)"
                    )
                } else {
                    do {
                        try fm.moveItem(at: archiveURL, to: sourceURL)
                    } catch {
                        outcome.recordFailure(
                            label: item.agent.label,
                            command: "restore \(archiveURL.path) -> \(sourceURL.path): \(error.localizedDescription)"
                        )
                    }
                }
            }

            // Forward takeover only changes launchd state for services it
            // booted out; it never rewrites the disabled override. Rollback
            // therefore writes no flag command unless it must temporarily
            // enable a disabled service so it can be bootstrapped again.
            guard item.bootedOut, item.wasLoaded else { continue }
            guard LaunchAgentIdentity.matchesContent(sourceURL, label: item.agent.label, digest: item.digest) else {
                outcome.recordFailure(label: item.agent.label, command: "original plist identity changed; cannot bootstrap")
                continue
            }

            let target = "\(domain)/\(item.agent.label)"
            if !item.wasEnabled {
                let enable = runner.run(["enable", target])
                if enable.exitStatus != 0 {
                    outcome.recordFailure(
                        label: item.agent.label,
                        command: "enable \(target) (exit \(enable.exitStatus))"
                    )
                }
            }

            if fm.fileExists(atPath: sourceURL.path) {
                let bootstrap = runner.run(["bootstrap", domain, item.agent.plistPath])
                if bootstrap.exitStatus != 0 {
                    outcome.recordFailure(
                        label: item.agent.label,
                        command: "bootstrap \(domain) \(item.agent.plistPath) (exit \(bootstrap.exitStatus))"
                    )
                }
            } else {
                outcome.recordFailure(
                    label: item.agent.label,
                    command: "bootstrap \(domain) \(item.agent.plistPath) (plist missing)"
                )
            }

            if !item.wasEnabled {
                let disable = runner.run(["disable", target])
                if disable.exitStatus != 0 {
                    outcome.recordFailure(
                        label: item.agent.label,
                        command: "disable \(target) (exit \(disable.exitStatus))"
                    )
                }
            }
        }

        let expectations = applied.map {
            LaunchdStateExpectation(
                label: $0.agent.label,
                plistPath: $0.agent.plistPath,
                wasLoaded: $0.wasLoaded,
                wasEnabled: $0.wasEnabled
            )
        }
        for failure in LaunchdStateReadback.failures(for: expectations, domain: domain, runner: runner) {
            outcome.recordFailure(label: failure.label, command: failure.failure)
        }
        return outcome
    }

    private static let vendorHelperPrefixes: [String] = [
        "com.valvesoftware.",
        "com.google.keystone.",
        "com.adobe.",
        "com.microsoft.update.",
        "org.mozilla.updater."
    ]

    private static func isVendorHelperLabel(_ label: String) -> Bool {
        let lower = label.lowercased()
        return vendorHelperPrefixes.contains { lower.hasPrefix($0) }
    }
}