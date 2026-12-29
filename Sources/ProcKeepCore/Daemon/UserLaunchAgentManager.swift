import Darwin
import Foundation
import Security

public enum LaunchAgentTrigger: String, Sendable, Equatable, Codable {
    case runAtLoad
    case keepAlive
    case watchPaths
    case scheduled
    case onDemand
}

public enum LaunchAgentScope: String, Sendable, Equatable, Codable {
    case userAgent
    case systemAgent
    case systemDaemon
}

public struct UserLaunchAgentItem: Sendable, Equatable, Identifiable {
    public var id: String { "\(scope.rawValue):\(label)" }
    public var label: String
    public var scope: LaunchAgentScope
    public var plistPath: String
    public var executable: String
    public var arguments: [String]
    public var workingDirectory: String?
    public var environment: [String: String]
    public var runAtLoad: Bool
    public var keepAlive: Bool
    public var triggers: [LaunchAgentTrigger]
    public var isDisabled: Bool
    public var pid: Int32?
    public var isLoaded: Bool
    public var canTakeOver: Bool
    public var isAlreadyManaged: Bool
    public var executableExists: Bool
    public var signerName: String?
    var plistIdentity: LaunchAgentIdentity?

    public init(
        label: String,
        scope: LaunchAgentScope = .userAgent,
        plistPath: String,
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        runAtLoad: Bool = false,
        keepAlive: Bool = false,
        triggers: [LaunchAgentTrigger] = [.onDemand],
        isDisabled: Bool = false,
        pid: Int32? = nil,
        isLoaded: Bool = false,
        canTakeOver: Bool = false,
        isAlreadyManaged: Bool = false,
        executableExists: Bool = true,
        signerName: String? = nil
    ) {
        self.label = label
        self.scope = scope
        self.plistPath = plistPath
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.runAtLoad = runAtLoad
        self.keepAlive = keepAlive
        self.triggers = triggers
        self.isDisabled = isDisabled
        self.pid = pid
        self.isLoaded = isLoaded
        self.canTakeOver = canTakeOver
        self.isAlreadyManaged = isAlreadyManaged
        self.executableExists = executableExists
        self.signerName = signerName
    }

    public var displayName: String {
        let base = URL(fileURLWithPath: executable).lastPathComponent
        return base.isEmpty ? label : base
    }

    public var fullCommand: String {
        executable + (arguments.isEmpty ? "" : " " + arguments.joined(separator: " "))
    }

    public func asDiscoveredAgent() -> DiscoveredLaunchAgent {
        var agent = DiscoveredLaunchAgent(
            label: label,
            plistPath: plistPath,
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            runAtLoad: runAtLoad,
            keepAlive: keepAlive,
            isAlreadyManaged: isAlreadyManaged
        )
        agent.plistIdentity = plistIdentity
        return agent
    }
}

public enum UserLaunchAgentRemovalError: Error, LocalizedError, Equatable {
    case plistMissing(label: String, path: String)
    case plistUnreadable(label: String, path: String)
    case identityChanged(label: String, path: String)
    case stateQueryFailed(command: String, exitStatus: Int32)
    case disableFailed(label: String, exitStatus: Int32)
    case bootoutFailed(label: String, exitStatus: Int32)

    public var errorDescription: String? {
        switch self {
        case .plistMissing(let label, let path):
            return "LaunchAgent plist for '\(label)' is missing at \(path)"
        case .plistUnreadable(let label, let path):
            return "LaunchAgent plist for '\(label)' is not readable at \(path)"
        case .identityChanged(let label, let path):
            return "LaunchAgent '\(label)' or its loaded source changed at \(path); rescan and try again"
        case .stateQueryFailed(let command, let exitStatus):
            return "Failed to query launchd state with '\(command)' (exit status \(exitStatus))"
        case .disableFailed(let label, let exitStatus):
            return "launchctl disable failed for '\(label)' (exit status \(exitStatus))"
        case .bootoutFailed(let label, let exitStatus):
            return "launchctl bootout failed for '\(label)' (exit status \(exitStatus))"
        }
    }
}

public enum UserLaunchAgentRestoreError: Error, LocalizedError, Equatable {
    case restoreFailed(label: String, failedCommands: [String], underlyingMessage: String)

    public var errorDescription: String? {
        switch self {
        case .restoreFailed(let label, let failedCommands, let underlyingMessage):
            let commands = failedCommands.isEmpty ? "unknown" : failedCommands.joined(separator: ", ")
            return "Failed to restore launchd state for LaunchAgent '\(label)' after a failed plist removal "
                + "(failed: \(commands)); the plist was kept. Original error: \(underlyingMessage)"
        }
    }
}

public enum UserLaunchAgentManager {
    public static let systemLoginItemsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    )!

    public static func scan(
        directory: URL = LaunchAgentImporter.defaultLaunchAgentsDirectory(),
        existingDaemons: [DaemonSpec] = [],
        disabledOverrides: [String: Bool]? = nil,
        loadedPIDs: [String: Int32?]? = nil
    ) -> [UserLaunchAgentItem] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let disabledMap = disabledOverrides ?? queryDisabledMap()
        let loadedMap = loadedPIDs ?? queryLoadedPIDMap()
        let existingExecutables = Set(existingDaemons.map { $0.resolvedExecutable })

        var results: [UserLaunchAgentItem] = []
        for url in items where url.pathExtension == "plist" {
            guard let item = parsePlist(
                at: url,
                existingExecutables: existingExecutables,
                disabledMap: disabledMap,
                loadedMap: loadedMap
            ) else {
                continue
            }
            results.append(item)
        }
        return results.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    public static let systemLaunchAgentsDirectory = URL(fileURLWithPath: "/Library/LaunchAgents", isDirectory: true)
    public static let systemLaunchDaemonsDirectory = URL(fileURLWithPath: "/Library/LaunchDaemons", isDirectory: true)

    public static func scanSystemItems(
        agentsDirectory: URL = systemLaunchAgentsDirectory,
        daemonsDirectory: URL = systemLaunchDaemonsDirectory,
        disabledOverrides: [String: Bool]? = nil,
        loadedPIDs: [String: Int32?]? = nil
    ) -> [UserLaunchAgentItem] {
        let disabledMap = disabledOverrides ?? querySystemDisabledMap()
        let loadedMap = loadedPIDs ?? querySystemLoadedPIDMap()
        let fm = FileManager.default

        func scanDir(_ dir: URL, scope: LaunchAgentScope) -> [UserLaunchAgentItem] {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }
            var out: [UserLaunchAgentItem] = []
            for url in items where url.pathExtension == "plist" {
                if let item = parsePlist(
                    at: url,
                    scope: scope,
                    existingExecutables: [],
                    disabledMap: disabledMap,
                    loadedMap: loadedMap
                ) {
                    out.append(item)
                }
            }
            return out
        }

        let combined = scanDir(agentsDirectory, scope: .systemAgent)
            + scanDir(daemonsDirectory, scope: .systemDaemon)
        return combined.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    public static func parsePlist(
        at url: URL,
        scope: LaunchAgentScope = .userAgent,
        existingExecutables: Set<String> = [],
        disabledMap: [String: Bool] = [:],
        loadedMap: [String: Int32?] = [:]
    ) -> UserLaunchAgentItem? {
        guard let (identity, dict) = try? LaunchAgentIdentity.read(url) else { return nil }

        guard let label = dict["Label"] as? String, !label.isEmpty else {
            return nil
        }
        if label == AppIdentity.bundleIdentifier || label.hasPrefix("com.apple.") {
            return nil
        }

        let programArgs = (dict["ProgramArguments"] as? [String]) ?? []
        let explicitProgram = dict["Program"] as? String
        let bundleProgram = dict["BundleProgram"] as? String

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
        } else if let bundleProgram, !bundleProgram.isEmpty {
            executable = bundleProgram
            args = []
        } else {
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

        var triggers: [LaunchAgentTrigger] = []
        if keepAlive { triggers.append(.keepAlive) }
        if runAtLoad { triggers.append(.runAtLoad) }
        if dict["WatchPaths"] != nil || dict["QueueDirectories"] != nil {
            triggers.append(.watchPaths)
        }
        if dict["StartInterval"] != nil || dict["StartCalendarInterval"] != nil {
            triggers.append(.scheduled)
        }
        if triggers.isEmpty {
            triggers.append(.onDemand)
        }

        let plistDisabled = (dict["Disabled"] as? Bool) ?? false
        let isDisabled = disabledMap[label] ?? plistDisabled
        let isLoaded = loadedMap.keys.contains(label)
        let pid = loadedMap[label] ?? nil
        let execInspection = inspectExecutable(at: executable)
        let isAlreadyManaged = scope == .userAgent && existingExecutables.contains(executable)
        let canTakeOver = scope == .userAgent
            && execInspection.exists
            && LaunchAgentImporter.parsePlist(at: url, dict: dict, identity: identity, existingExecutables: existingExecutables) != nil

        var item = UserLaunchAgentItem(
            label: label,
            scope: scope,
            plistPath: url.path,
            executable: executable,
            arguments: args,
            workingDirectory: workDir,
            environment: env,
            runAtLoad: runAtLoad,
            keepAlive: keepAlive,
            triggers: triggers,
            isDisabled: isDisabled,
            pid: pid,
            isLoaded: isLoaded,
            canTakeOver: canTakeOver,
            isAlreadyManaged: isAlreadyManaged,
            executableExists: execInspection.exists,
            signerName: execInspection.signerName
        )
        item.plistIdentity = identity
        return item
    }

    static func isExecutableCandidate(atPath path: String) -> Bool {
        if FileManager.default.isExecutableFile(atPath: path) {
            return true
        }
        var st = stat()
        if stat(path, &st) != 0 {
            return errno == EACCES || errno == EPERM
        }
        // Root-owned PrivilegedHelperTools binaries are commonly mode 0544 (-r-xr--r--):
        // executable by root even when `access(X_OK)` fails for a non-root user.
        let isRegularFile = (st.st_mode & S_IFMT) == S_IFREG
        let hasAnyExecuteBit = (st.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) != 0
        return isRegularFile && hasAnyExecuteBit
    }

    public static func inspectExecutable(at path: String) -> (exists: Bool, signerName: String?) {
        guard path.hasPrefix("/") else {
            return (true, nil)
        }
        guard isExecutableCandidate(atPath: path) else {
            return (false, nil)
        }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            return (true, nil)
        }

        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            return (true, nil)
        }

        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certs.first {
            var commonName: CFString?
            if SecCertificateCopyCommonName(leaf, &commonName) == errSecSuccess,
               let raw = commonName as String?,
               !raw.isEmpty {
                let prefixes = ["Developer ID Application: ", "Apple Development: ", "Mac Developer: "]
                for prefix in prefixes where raw.hasPrefix(prefix) {
                    let stripped = String(raw.dropFirst(prefix.count))
                    return (true, stripped.isEmpty ? raw : stripped)
                }
                return (true, raw)
            }
        }

        if let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String, !teamID.isEmpty {
            return (true, teamID)
        }

        return (true, nil)
    }

    public static func parseDisabledMap(from output: String) -> [String: Bool]? {
        LaunchdOutputParser.parseDisabledMap(from: output)
    }

    /// Enables or disables a user LaunchAgent and verifies the result.
    ///
    /// The plist and the current domain state are probed before the first
    /// mutation, so a missing or unreadable plist and a failed state query
    /// change nothing. Enabling clears a disabled override only when one is
    /// set and bootstraps only when the service is not loaded; a failed
    /// bootstrap restores a pre-existing disabled override. Disabling always
    /// writes the disabled override, boots the service out only when it was
    /// loaded, and restores the enabled override when both bootout forms fail.
    /// The resulting state is read back from the same domain; any mismatch or
    /// failed readback returns false.
    @discardableResult
    public static func setEnabled(
        _ enabled: Bool,
        agent: UserLaunchAgentItem,
        runner: LaunchctlCommandRunner = .system
    ) -> Bool {
        LaunchAgentMutationLock.lock.lock()
        defer { LaunchAgentMutationLock.lock.unlock() }
        let domain = "gui/\(getuid())"
        let target = "\(domain)/\(agent.label)"
        let url = URL(fileURLWithPath: agent.plistPath)
        let fm = FileManager.default

        guard fm.fileExists(atPath: url.path),
              fm.isReadableFile(atPath: url.path) else {
            return false
        }
        let plistDisabled: Bool?
        do {
            plistDisabled = try LaunchAgentPlistFlags.disabled(atPath: url.path)
        } catch {
            return false
        }

        let disabledMap: [String: Bool]
        let loadedPIDs: [String: Int32?]
        do {
            disabledMap = try LaunchdStateProbe.disabledMap(domain: domain, runner: runner)
            loadedPIDs = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: runner)
        } catch {
            return false
        }

        let wasLoaded = loadedPIDs.keys.contains(agent.label)
        let wasEnabled = !(disabledMap[agent.label] ?? plistDisabled ?? false)

        if enabled {
            if !wasEnabled {
                let enable = runner.run(["enable", target])
                guard enable.exitStatus == 0 else { return false }
            }
            if !wasLoaded {
                let bootstrap = runner.run(["bootstrap", domain, url.path])
                guard bootstrap.exitStatus == 0 else {
                    if !wasEnabled {
                        _ = runner.run(["disable", target])
                    }
                    return false
                }
            }
        } else {
            let disable = runner.run(["disable", target])
            guard disable.exitStatus == 0 else { return false }
            if wasLoaded {
                let primary = runner.run(["bootout", target])
                if primary.exitStatus != 0 {
                    let fallback = runner.run(["bootout", domain, url.path])
                    guard fallback.exitStatus == 0 else {
                        if wasEnabled {
                            _ = runner.run(["enable", target])
                        }
                        return false
                    }
                }
            }
        }

        return LaunchdStateReadback.failures(
            for: [
                LaunchdStateExpectation(
                    label: agent.label,
                    plistPath: url.path,
                    wasLoaded: enabled,
                    wasEnabled: enabled
                )
            ],
            domain: domain,
            runner: runner
        ).isEmpty
    }

    /// Removes a user LaunchAgent plist.
    ///
    /// The plist and the launchd state are preflighted and the plist-level
    /// Disabled flag must be readable before any mutation. A failing disable
    /// aborts immediately. When bootout (including the plist-path fallback)
    /// fails, the plist is kept, the disabled override is rolled back, and the
    /// restored state is read back from the same domain; any rollback mismatch
    /// surfaces as `restoreFailed`. Trash failures follow the same restore
    /// path, and a successful restore rethrows the original trash error.
    public static func remove(
        agent: UserLaunchAgentItem,
        moveToTrash: Bool = true,
        runner: LaunchctlCommandRunner = .system,
        trashItem: ((URL) throws -> Void)? = nil
    ) throws {
        LaunchAgentMutationLock.lock.lock()
        defer { LaunchAgentMutationLock.lock.unlock() }
        let domain = "gui/\(getuid())"
        let target = "\(domain)/\(agent.label)"
        let url = URL(fileURLWithPath: agent.plistPath)
        let fm = FileManager.default

        guard fm.fileExists(atPath: url.path) else {
            throw UserLaunchAgentRemovalError.plistMissing(label: agent.label, path: url.path)
        }
        guard fm.isReadableFile(atPath: url.path) else {
            throw UserLaunchAgentRemovalError.plistUnreadable(label: agent.label, path: url.path)
        }

        guard let (identity, plist) = try? LaunchAgentIdentity.read(url) else {
            throw UserLaunchAgentRemovalError.plistUnreadable(label: agent.label, path: url.path)
        }
        guard url.pathExtension == "plist", plist["Label"] as? String == agent.label,
              agent.label != AppIdentity.bundleIdentifier, !agent.label.hasPrefix("com.apple."),
              (agent.plistIdentity.map { $0 == identity }
                ?? (parsePlist(at: url)?.executable == agent.executable)) else {
            throw UserLaunchAgentRemovalError.identityChanged(label: agent.label, path: url.path)
        }

        let disabledMap: [String: Bool]
        let loadedPIDs: [String: Int32?]
        do {
            disabledMap = try LaunchdStateProbe.disabledMap(domain: domain, runner: runner)
            loadedPIDs = try LaunchdStateProbe.loadedPIDs(domain: domain, runner: runner)
        } catch let error as LaunchdStateProbeError {
            switch error {
            case .queryFailed(let command, let exitStatus):
                throw UserLaunchAgentRemovalError.stateQueryFailed(command: command, exitStatus: exitStatus)
            }
        }

        let wasLoaded = loadedPIDs.keys.contains(agent.label)
        // A label absent from print-disabled falls back to the plist Disabled
        // key, which defaults to false. `agent.isDisabled` is a scan-time
        // snapshot and must not drive the rollback target.
        let plistDisabled = plist["Disabled"] as? Bool ?? false
        let wasEnabled = !(disabledMap[agent.label] ?? plistDisabled)
        guard (!wasLoaded || LaunchAgentIdentity.launchdSourceMatches(url, label: agent.label, domain: domain, runner: runner)),
              identity.matches(url) else {
            throw UserLaunchAgentRemovalError.identityChanged(label: agent.label, path: url.path)
        }

        let disable = runner.run(["disable", target])
        guard disable.exitStatus == 0 else {
            throw UserLaunchAgentRemovalError.disableFailed(
                label: agent.label,
                exitStatus: disable.exitStatus
            )
        }

        var bootedOut = false
        if wasLoaded {
            let primary = runner.run(["bootout", target])
            if primary.exitStatus == 0 {
                bootedOut = true
            } else {
                let fallback = runner.run(["bootout", domain, url.path])
                guard fallback.exitStatus == 0 else {
                    let bootoutMessage = "launchctl bootout failed for '\(agent.label)'"
                        + " (target exit \(primary.exitStatus), plist exit \(fallback.exitStatus))"
                    let failedCommands = restoreLaunchState(
                        wasEnabled: wasEnabled,
                        wasLoaded: wasLoaded,
                        bootedOut: false,
                        label: agent.label,
                        plistPath: url.path,
                        domain: domain,
                        runner: runner
                    )
                    if !failedCommands.isEmpty {
                        throw UserLaunchAgentRestoreError.restoreFailed(
                            label: agent.label,
                            failedCommands: failedCommands,
                            underlyingMessage: bootoutMessage
                        )
                    }
                    throw UserLaunchAgentRemovalError.bootoutFailed(
                        label: agent.label,
                        exitStatus: fallback.exitStatus
                    )
                }
                bootedOut = true
            }
        }

        do {
            guard identity.matches(url) else {
                throw UserLaunchAgentRemovalError.identityChanged(label: agent.label, path: url.path)
            }
            if moveToTrash {
                if let trashItem {
                    try trashItem(url)
                } else {
                    try fm.trashItem(at: url, resultingItemURL: nil)
                }
            } else {
                try fm.removeItem(at: url)
            }
        } catch {
            let failedCommands = restoreLaunchState(
                wasEnabled: wasEnabled,
                wasLoaded: wasLoaded,
                bootedOut: bootedOut,
                label: agent.label,
                plistPath: agent.plistPath,
                domain: domain,
                runner: runner,
                expectedIdentity: identity
            )
            if !failedCommands.isEmpty {
                throw UserLaunchAgentRestoreError.restoreFailed(
                    label: agent.label,
                    failedCommands: failedCommands,
                    underlyingMessage: error.localizedDescription
                )
            }
            throw error
        }
    }

    /// Restores the pre-removal launchd state, then re-queries the same domain
    /// and returns every command or state mismatch. A disabled service that was
    /// booted out is temporarily enabled so bootstrapping succeeds, then its
    /// disabled override is restored.
    private static func restoreLaunchState(
        wasEnabled: Bool,
        wasLoaded: Bool,
        bootedOut: Bool,
        label: String,
        plistPath: String,
        domain: String,
        runner: LaunchctlCommandRunner,
        expectedIdentity: LaunchAgentIdentity? = nil
    ) -> [String] {
        var failedCommands: [String] = []
        let target = "\(domain)/\(label)"
        let fm = FileManager.default
        let needsBootstrap = wasLoaded && bootedOut
        let needsTemporaryEnable = needsBootstrap && !wasEnabled

        if needsTemporaryEnable {
            let enableResult = runner.run(["enable", target])
            if enableResult.exitStatus != 0 {
                failedCommands.append("enable \(target) (exit \(enableResult.exitStatus))")
            }
        } else {
            let flagCommand = wasEnabled ? "enable" : "disable"
            let flagResult = runner.run([flagCommand, target])
            if flagResult.exitStatus != 0 {
                failedCommands.append("\(flagCommand) \(target) (exit \(flagResult.exitStatus))")
            }
        }

        if needsBootstrap {
            if fm.fileExists(atPath: plistPath),
               expectedIdentity?.matches(URL(fileURLWithPath: plistPath)) ?? true {
                let bootstrap = runner.run(["bootstrap", domain, plistPath])
                if bootstrap.exitStatus != 0 {
                    failedCommands.append("bootstrap \(domain) \(plistPath) (exit \(bootstrap.exitStatus))")
                }
            } else {
                failedCommands.append("bootstrap \(domain) \(plistPath) (plist missing)")
            }
        }

        if needsTemporaryEnable {
            let disableResult = runner.run(["disable", target])
            if disableResult.exitStatus != 0 {
                failedCommands.append("disable \(target) (exit \(disableResult.exitStatus))")
            }
        }

        let failures = LaunchdStateReadback.failures(
            for: [
                LaunchdStateExpectation(
                    label: label,
                    plistPath: plistPath,
                    wasLoaded: wasLoaded,
                    wasEnabled: wasEnabled
                )
            ],
            domain: domain,
            runner: runner
        )
        failedCommands.append(contentsOf: failures.map { $0.failure })
        return failedCommands
    }

    private static func queryDisabledMap() -> [String: Bool] {
        (try? LaunchdStateProbe.disabledMap(domain: "gui/\(getuid())", runner: .system)) ?? [:]
    }

    private static func queryLoadedPIDMap() -> [String: Int32?] {
        (try? LaunchdStateProbe.loadedPIDs(domain: "gui/\(getuid())", runner: .system)) ?? [:]
    }

    private static func querySystemDisabledMap() -> [String: Bool] {
        (try? LaunchdStateProbe.disabledMap(domain: "system", runner: .system)) ?? [:]
    }

    private static func querySystemLoadedPIDMap() -> [String: Int32?] {
        (try? LaunchdStateProbe.loadedPIDs(domain: "system", runner: .system)) ?? [:]
    }
}