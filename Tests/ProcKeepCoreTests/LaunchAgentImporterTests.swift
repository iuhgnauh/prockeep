import Foundation
import Testing
@testable import ProcKeepCore

// MARK: - Shared test doubles for LaunchAgent takeover and removal

struct SimulatedFailure: Error {}

struct FakeLaunchctlState: Equatable {
    var loaded: Set<String>
    var disabled: Set<String>
}

/// Domain-bucketed launchctl double. It only understands the modern
/// `launchctl print <domain>` / `print-disabled <domain>` surface; the legacy
/// domainless `launchctl list` is deliberately unsupported so a regression to
/// domainless queries fails loudly.
final class FakeLaunchctl: @unchecked Sendable {
    static let defaultDomain = "gui/\(getuid())"

    private let lock = NSLock()
    private var recorded: [[String]] = []
    private var states: [String: FakeLaunchctlState] = [:]
    private var loadedPaths: [String: String]
    private var disabledQueryFailure: Int32?
    private var loadedQueryFailure: Int32?
    private var nextDisabledQueryFailure: Int32?
    private var nextLoadedQueryFailure: Int32?
    private var malformedDisabledOutput = false
    private var omittedDisabledOutputLabels: Set<String> = []
    private var malformedLoadedOutput = false
    private var failingBootoutLabels: Set<String> = []
    private var failingFallbackBootoutLabels: Set<String> = []
    private var failingBootstrapPaths: Set<String> = []
    private var failingEnableLabels: Set<String> = []
    private var failingDisableLabels: Set<String> = []
    private var ignoredBootstrapPaths: Set<String> = []
    private var ignoredEnableLabels: Set<String> = []
    private var ignoredDisableLabels: Set<String> = []
    private let rejectsBootstrapWhenDisabled: Bool

    init(
        domain: String = FakeLaunchctl.defaultDomain,
        loadedLabels: Set<String> = [],
        loadedPaths: [String: String] = [:],
        disabledLabels: Set<String> = [],
        rejectsBootstrapWhenDisabled: Bool = true
    ) {
        self.rejectsBootstrapWhenDisabled = rejectsBootstrapWhenDisabled
        self.loadedPaths = loadedPaths
        states[domain] = FakeLaunchctlState(loaded: loadedLabels, disabled: disabledLabels)
    }

    var commands: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var state: FakeLaunchctlState { state(in: Self.defaultDomain) }

    func state(in domain: String) -> FakeLaunchctlState {
        lock.lock()
        defer { lock.unlock() }
        return states[domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
    }

    var runner: LaunchctlCommandRunner {
        LaunchctlCommandRunner { [self] _, arguments in handle(arguments) }
    }

    func isLoaded(_ label: String, domain: String = FakeLaunchctl.defaultDomain) -> Bool {
        state(in: domain).loaded.contains(label)
    }

    func isEnabled(_ label: String, domain: String = FakeLaunchctl.defaultDomain) -> Bool {
        !state(in: domain).disabled.contains(label)
    }

    func failDisabledQuery(status: Int32) { lock.lock(); disabledQueryFailure = status; lock.unlock() }
    func failLoadedQuery(status: Int32) { lock.lock(); loadedQueryFailure = status; lock.unlock() }
    func failNextDisabledQuery(status: Int32) { lock.lock(); nextDisabledQueryFailure = status; lock.unlock() }
    func failNextLoadedQuery(status: Int32) { lock.lock(); nextLoadedQueryFailure = status; lock.unlock() }
    func useMalformedDisabledOutput() { lock.lock(); malformedDisabledOutput = true; lock.unlock() }
    func useMalformedLoadedOutput() { lock.lock(); malformedLoadedOutput = true; lock.unlock() }
    func omitFromDisabledOutput(_ label: String) {
        lock.lock()
        omittedDisabledOutputLabels.insert(label)
        lock.unlock()
    }

    func failBootout(for label: String) {
        lock.lock()
        failingBootoutLabels.insert(label)
        failingFallbackBootoutLabels.insert(label)
        lock.unlock()
    }

    func failPrimaryBootout(for label: String) {
        lock.lock()
        failingBootoutLabels.insert(label)
        lock.unlock()
    }

    func failFallbackBootout(for label: String) {
        lock.lock()
        failingFallbackBootoutLabels.insert(label)
        lock.unlock()
    }

    func failBootstrap(for path: String) { lock.lock(); failingBootstrapPaths.insert(path); lock.unlock() }
    func failEnable(for label: String) { lock.lock(); failingEnableLabels.insert(label); lock.unlock() }
    func failDisable(for label: String) { lock.lock(); failingDisableLabels.insert(label); lock.unlock() }
    func ignoreBootstrap(for path: String) { lock.lock(); ignoredBootstrapPaths.insert(path); lock.unlock() }
    func ignoreEnable(for label: String) { lock.lock(); ignoredEnableLabels.insert(label); lock.unlock() }
    func ignoreDisable(for label: String) { lock.lock(); ignoredDisableLabels.insert(label); lock.unlock() }

    func commandCount(firstArgument: String) -> Int {
        commands.filter { $0.first == firstArgument }.count
    }

    func firstCommandIndex(firstArgument: String, containing value: String) -> Int? {
        commands.firstIndex { $0.first == firstArgument && $0.contains(value) }
    }

    private func handle(_ arguments: [String]) -> LaunchctlCommandResult {
        lock.lock()
        recorded.append(arguments)
        lock.unlock()

        guard let command = arguments.first else { return result(1) }
        switch command {
        case "print":
            guard arguments.count == 2 else { return result(1) }
            if let parts = targetParts(arguments[1]) {
                lock.lock()
                let path = states[parts.domain]?.loaded.contains(parts.label) == true ? loadedPaths[parts.label] : nil
                lock.unlock()
                guard let path else { return result(3) }
                return result(0, "\(arguments[1]) = {\n    path = \(path)\n}")
            }
            return handlePrint(domain: arguments[1])
        case "print-disabled":
            guard arguments.count == 2 else { return result(1) }
            return handlePrintDisabled(domain: arguments[1])
        case "list":
            return result(64)
        case "bootout":
            return handleBootout(arguments)
        case "bootstrap":
            return handleBootstrap(arguments)
        case "enable", "disable":
            return handleFlag(command: command, arguments: arguments)
        default:
            return result(1)
        }
    }

    private func handlePrint(domain: String) -> LaunchctlCommandResult {
        lock.lock()
        if let failure = loadedQueryFailure {
            lock.unlock()
            return result(failure)
        }
        if let failure = nextLoadedQueryFailure {
            nextLoadedQueryFailure = nil
            lock.unlock()
            return result(failure)
        }
        let malformed = malformedLoadedOutput
        let snapshot = states[domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
        lock.unlock()

        guard !malformed else {
            return result(0, "\(domain) = {\n    no services here\n}")
        }

        var lines = ["\(domain) = {", "    type = LaunchAgent", "    services = {"]
        for label in snapshot.loaded.sorted() {
            lines.append("        4242   - \(label)")
        }
        lines.append("    }")
        lines.append("    disabled services = {")
        for label in snapshot.disabled.sorted() {
            lines.append("        \"\(label)\" => disabled")
        }
        lines.append("    }")
        lines.append("}")
        return result(0, lines.joined(separator: "\n"))
    }

    private func handlePrintDisabled(domain: String) -> LaunchctlCommandResult {
        lock.lock()
        if let failure = disabledQueryFailure {
            lock.unlock()
            return result(failure)
        }
        if let failure = nextDisabledQueryFailure {
            nextDisabledQueryFailure = nil
            lock.unlock()
            return result(failure)
        }
        let malformed = malformedDisabledOutput
        let snapshot = states[domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
        let omitted = omittedDisabledOutputLabels
        lock.unlock()

        guard !malformed else {
            return result(0, "\(domain) = {\n    no disabled services here\n}")
        }

        let labels = snapshot.loaded.union(snapshot.disabled).subtracting(omitted).sorted()
        var lines = ["disabled services = {"]
        for label in labels {
            let value = snapshot.disabled.contains(label) ? "disabled" : "enabled"
            lines.append("    \"\(label)\" => \(value)")
        }
        lines.append("}")
        return result(0, lines.joined(separator: "\n"))
    }

    private func handleBootout(_ arguments: [String]) -> LaunchctlCommandResult {
        switch arguments.count {
        case 2:
            guard let parts = targetParts(arguments[1]) else { return result(1) }
            lock.lock()
            if failingBootoutLabels.contains(parts.label) {
                lock.unlock()
                return result(3)
            }
            var state = states[parts.domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
            // Real launchctl exits 3 when booting out a service that is not loaded.
            guard state.loaded.contains(parts.label) else {
                lock.unlock()
                return result(3)
            }
            state.loaded.remove(parts.label)
            states[parts.domain] = state
            lock.unlock()
            return result(0)
        case 3:
            let domain = arguments[1]
            let label = labelFromPlistPath(arguments[2])
            lock.lock()
            if failingFallbackBootoutLabels.contains(label) {
                lock.unlock()
                return result(3)
            }
            var state = states[domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
            guard state.loaded.contains(label) else {
                lock.unlock()
                return result(3)
            }
            state.loaded.remove(label)
            states[domain] = state
            lock.unlock()
            return result(0)
        default:
            return result(1)
        }
    }

    private func handleBootstrap(_ arguments: [String]) -> LaunchctlCommandResult {
        guard arguments.count == 3 else { return result(1) }
        let domain = arguments[1]
        let path = arguments[2]
        let label = labelFromPlistPath(path)
        lock.lock()
        if failingBootstrapPaths.contains(path) {
            lock.unlock()
            return result(2)
        }
        if ignoredBootstrapPaths.contains(path) {
            lock.unlock()
            return result(0)
        }
        var state = states[domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
        // Real launchctl exits 5 when the service is already loaded.
        if state.loaded.contains(label) || (rejectsBootstrapWhenDisabled && state.disabled.contains(label)) {
            lock.unlock()
            return result(5)
        }
        state.loaded.insert(label)
        loadedPaths[label] = path
        states[domain] = state
        lock.unlock()
        return result(0)
    }

    private func handleFlag(command: String, arguments: [String]) -> LaunchctlCommandResult {
        guard arguments.count == 2, let parts = targetParts(arguments[1]) else { return result(1) }
        lock.lock()
        let failing = command == "enable" ? failingEnableLabels : failingDisableLabels
        if failing.contains(parts.label) {
            lock.unlock()
            return result(4)
        }
        let ignored = command == "enable" ? ignoredEnableLabels : ignoredDisableLabels
        if ignored.contains(parts.label) {
            lock.unlock()
            return result(0)
        }
        var state = states[parts.domain] ?? FakeLaunchctlState(loaded: [], disabled: [])
        if command == "enable" {
            state.disabled.remove(parts.label)
        } else {
            state.disabled.insert(parts.label)
        }
        states[parts.domain] = state
        lock.unlock()
        return result(0)
    }

    private func result(_ status: Int32, _ output: String = "") -> LaunchctlCommandResult {
        LaunchctlCommandResult(exitStatus: status, output: Data(output.utf8))
    }

    private func targetParts(_ target: String) -> (domain: String, label: String)? {
        let parts = target.split(separator: "/")
        guard parts.count >= 3, let label = parts.last else { return nil }
        return (parts.dropLast().joined(separator: "/"), String(label))
    }

    private func labelFromPlistPath(_ path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
}

func makeTakeoverWorkspace(_ name: String) throws -> (base: URL, paths: XDGPaths) {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("prockeep-takeover-" + name + "-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let paths = XDGPaths(
        configDir: base.appendingPathComponent("cfg"),
        dataDir: base.appendingPathComponent("data"),
        stateDir: base.appendingPathComponent("state"),
        cacheDir: base.appendingPathComponent("cache"),
        runtimeDir: base.appendingPathComponent("run")
    )
    return (base, paths)
}

@discardableResult
func writeLaunchAgentPlist(
    label: String,
    in directory: URL,
    executable: String = "/bin/echo"
) throws -> URL {
    let url = directory.appendingPathComponent(label + ".plist")
    let plist: [String: Any] = [
        "Label": label,
        "ProgramArguments": [executable, "run"]
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: url)
    return url
}

func makeAgentsDirectory(in base: URL) throws -> URL {
    let directory = base.appendingPathComponent("agents", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

func domainPath(for label: String) -> String {
    "\(FakeLaunchctl.defaultDomain)/\(label)"
}

func takeoverArchiveDirectory(_ paths: XDGPaths) -> URL {
    paths.stateDir.deletingLastPathComponent().appendingPathComponent("state-launchagent-recovery", isDirectory: true)
}

func archivedFiles(_ paths: XDGPaths) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: takeoverArchiveDirectory(paths).path)) ?? []
}

func assertEnableBeforeBootstrap(_ fake: FakeLaunchctl, label: String, plistPath: String) {
    let enableIndex = fake.firstCommandIndex(firstArgument: "enable", containing: domainPath(for: label))
    let bootstrapIndex = fake.firstCommandIndex(firstArgument: "bootstrap", containing: plistPath)
    #expect(enableIndex != nil)
    #expect(bootstrapIndex != nil)
    if let enableIndex, let bootstrapIndex {
        #expect(enableIndex < bootstrapIndex)
    }
}

/// Temporary enable, then bootstrap, then restore the disabled override.
func assertTemporaryEnableBeforeBootstrapThenDisable(
    _ fake: FakeLaunchctl,
    label: String,
    plistPath: String
) {
    let target = domainPath(for: label)
    let enableIndex = fake.firstCommandIndex(firstArgument: "enable", containing: target)
    let bootstrapIndex = fake.firstCommandIndex(firstArgument: "bootstrap", containing: plistPath)
    let disableIndex = fake.commands.lastIndex { $0.first == "disable" && $0.contains(target) }
    #expect(enableIndex != nil)
    #expect(bootstrapIndex != nil)
    #expect(disableIndex != nil)
    if let enableIndex, let bootstrapIndex, let disableIndex {
        #expect(enableIndex < bootstrapIndex)
        #expect(bootstrapIndex < disableIndex)
    }
}

/// Proves queries and mutations all address the same gui/<uid> domain and that
/// the domainless `launchctl list` surface is never used.
func assertCommandsStayInGuiDomain(
    _ fake: FakeLaunchctl,
    domain: String = FakeLaunchctl.defaultDomain
) {
    let commands = fake.commands
    #expect(commands.contains { $0.first == "list" } == false)
    for command in commands {
        switch command.first {
        case "print", "print-disabled":
            #expect(command.count == 2 && (command[1] == domain || command[1].hasPrefix(domain + "/")))
        case "bootstrap":
            #expect(command.count == 3 && command[1] == domain)
        case "bootout":
            if command.count == 3 {
                #expect(command[1] == domain)
            } else {
                #expect(command.count == 2 && command[1].hasPrefix(domain + "/"))
            }
        case "enable", "disable":
            #expect(command.count == 2 && command[1].hasPrefix(domain + "/"))
        default:
            Issue.record("Unexpected launchctl command: \(command)")
        }
    }
}
@Suite("LaunchAgentImporterTestsTakeover")
struct LaunchAgentImporterTestsTakeover {
    @Test func takeoverArchivesUniqueBackupAndCommitsConfig() throws {
        let (base, paths) = try makeTakeoverWorkspace("success")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.unique"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let originalData = try Data(contentsOf: plistURL)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))

        let archiveDir = takeoverArchiveDirectory(paths)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let existingBackup = archiveDir.appendingPathComponent(label + ".plist")
        let existingData = Data("previous backup".utf8)
        try existingData.write(to: existingBackup)

        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var config = AppConfig()
        var committedConfig: AppConfig?
        let specs = try LaunchAgentImporter.takeOver(
            agents: [agent],
            config: &config,
            bootoutAndArchivePlist: true,
            paths: paths,
            runner: fake.runner,
            commit: { candidate in committedConfig = candidate }
        )

        #expect(specs.count == 1)
        #expect(config.daemons.count == 1)
        #expect(committedConfig?.daemons.count == 1)
        #expect(!FileManager.default.fileExists(atPath: plistURL.path))
        #expect(try Data(contentsOf: existingBackup) == existingData)
        let uniqueBackup = archiveDir.appendingPathComponent(label + "-1.plist")
        #expect(try Data(contentsOf: uniqueBackup) == originalData)
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label))
        #expect(fake.commands.contains(["bootout", domainPath(for: label)]))
        #expect(fake.commandCount(firstArgument: "bootstrap") == 0)
        #expect(fake.commandCount(firstArgument: "enable") == 0)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func takeoverStopsWhenDisabledQueryFails() throws {
        let (base, paths) = try makeTakeoverWorkspace("disabled-query")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.disabled-query"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.failDisabledQuery(status: 5)
        var config = AppConfig()
        var commitCalled = false

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in commitCalled = true }
            )
            Issue.record("Expected disabled state query failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .stateQueryFailed(let command, let status) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(command.hasPrefix("print-disabled"))
            #expect(status == 5)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(commitCalled == false)
        #expect(config.daemons.isEmpty)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.commandCount(firstArgument: "bootout") == 0)
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))
    }

    @Test func takeoverStopsWhenLoadedQueryFails() throws {
        let (base, paths) = try makeTakeoverWorkspace("loaded-query")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.loaded-query"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.failLoadedQuery(status: 7)
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in Issue.record("Commit must not run after a failed preflight") }
            )
            Issue.record("Expected loaded state query failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .stateQueryFailed(let command, let status) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(command == "print \(FakeLaunchctl.defaultDomain)")
            #expect(status == 7)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(config.daemons.isEmpty)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.commandCount(firstArgument: "bootout") == 0)
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))
    }

    @Test func takeoverStopsWhenPrintOutputIsMalformed() throws {
        let (base, paths) = try makeTakeoverWorkspace("malformed-print")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.malformed-print"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.useMalformedLoadedOutput()
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in Issue.record("Commit must not run after a malformed state query") }
            )
            Issue.record("Expected malformed print output to be rejected")
        } catch let error as LaunchAgentTakeoverError {
            guard case .stateQueryFailed(let command, let status) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(command == "print \(FakeLaunchctl.defaultDomain)")
            #expect(status == 0)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.commandCount(firstArgument: "bootout") == 0)
        #expect(fake.isLoaded(label))
    }

    @Test func takeoverStopsBeforeBootoutWhenPlistIsMissing() throws {
        let (base, paths) = try makeTakeoverWorkspace("missing-plist")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.missing"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        try FileManager.default.removeItem(at: plistURL)
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var config = AppConfig()
        var commitCalled = false

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in commitCalled = true }
            )
            Issue.record("Expected missing plist failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .plistMissing(let failedLabel, let path) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(path == plistURL.path)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(commitCalled == false)
        #expect(config.daemons.isEmpty)
        #expect(fake.commands.isEmpty)
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label))
    }

    @Test func takeoverPreflightRejectsCorruptPlistBeforeQueryingLaunchd() throws {
        let (base, paths) = try makeTakeoverWorkspace("corrupt-plist")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.corrupt-plist"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        try Data("this is not a property list".utf8).write(to: plistURL)
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in Issue.record("Commit must not run for a corrupt plist") }
            )
            Issue.record("Expected corrupt plist to fail preflight")
        } catch let error as LaunchAgentTakeoverError {
            guard case .plistUnreadable(let failedLabel, let path) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(failedLabel == label)
            #expect(path == plistURL.path)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(fake.commands.isEmpty)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(config.daemons.isEmpty)
    }

    @Test func takeoverRollsBackEarlierItemsWhenLaterBootoutFails() throws {
        let (base, paths) = try makeTakeoverWorkspace("mid-batch")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let firstLabel = "com.example.mid-a"
        let secondLabel = "com.example.mid-b"
        let firstURL = try writeLaunchAgentPlist(label: firstLabel, in: agentsDir)
        let secondURL = try writeLaunchAgentPlist(label: secondLabel, in: agentsDir)
        let firstAgent = try #require(LaunchAgentImporter.parsePlist(at: firstURL))
        let secondAgent = try #require(LaunchAgentImporter.parsePlist(at: secondURL))
        let fake = FakeLaunchctl(loadedLabels: [firstLabel, secondLabel], loadedPaths: [firstLabel: firstURL.path, secondLabel: secondURL.path])
        fake.failBootout(for: secondLabel)
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [firstAgent, secondAgent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in Issue.record("Commit must not run after a mid-batch failure") }
            )
            Issue.record("Expected mid-batch bootout failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .bootoutFailed(let failedLabel, let status) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(failedLabel == secondLabel)
            #expect(status == 3)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(config.daemons.isEmpty)
        #expect(FileManager.default.fileExists(atPath: firstURL.path))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))
        #expect(archivedFiles(paths).isEmpty)
        #expect(fake.isLoaded(firstLabel))
        #expect(fake.isEnabled(firstLabel))
        #expect(fake.firstCommandIndex(firstArgument: "enable", containing: domainPath(for: firstLabel)) == nil)
        #expect(fake.firstCommandIndex(firstArgument: "bootstrap", containing: firstURL.path) != nil)
        #expect(fake.isLoaded(secondLabel))
        #expect(fake.firstCommandIndex(firstArgument: "enable", containing: domainPath(for: secondLabel)) == nil)
        #expect(fake.firstCommandIndex(firstArgument: "bootstrap", containing: secondURL.path) == nil)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func takeoverReportsRollbackFailureWhenArchiveFails() throws {
        let (base, paths) = try makeTakeoverWorkspace("archive-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.archive-fail"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var config = AppConfig()
        fake.failBootstrap(for: plistURL.path)
        let conflict = takeoverArchiveDirectory(paths).appendingPathComponent(plistURL.lastPathComponent)
        let runner = LaunchctlCommandRunner { executable, args in
            if args.first == "bootout" {
                try? FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)
            }
            return fake.runner.run(args, executable: executable)
        }

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: runner,
                commit: { _ in Issue.record("Commit must not run after an archive failure") }
            )
            Issue.record("Expected archive failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .rollbackFailed(let labels, let failedCommands, _) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(labels == [label])
            #expect(failedCommands.contains { $0.contains("bootstrap") && $0.contains(plistURL.path) })
            #expect(failedCommands.contains { $0.contains("readback") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(config.daemons.isEmpty)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label))
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func takeoverRollsBackAllItemsWhenConfigCommitFails() throws {
        let (base, paths) = try makeTakeoverWorkspace("commit-fail")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let firstLabel = "com.example.commit-a"
        let secondLabel = "com.example.commit-b"
        let firstURL = try writeLaunchAgentPlist(label: firstLabel, in: agentsDir)
        let secondURL = try writeLaunchAgentPlist(label: secondLabel, in: agentsDir)
        let firstAgent = try #require(LaunchAgentImporter.parsePlist(at: firstURL))
        let secondAgent = try #require(LaunchAgentImporter.parsePlist(at: secondURL))
        let fake = FakeLaunchctl(loadedLabels: [firstLabel], loadedPaths: [firstLabel: firstURL.path], disabledLabels: [secondLabel])
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [firstAgent, secondAgent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected config commit failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .configCommitFailed = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(config.daemons.isEmpty)
        #expect(FileManager.default.fileExists(atPath: firstURL.path))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))
        #expect(archivedFiles(paths).isEmpty)
        #expect(fake.isLoaded(firstLabel))
        #expect(fake.isEnabled(firstLabel))
        #expect(fake.firstCommandIndex(firstArgument: "enable", containing: domainPath(for: firstLabel)) == nil)
        #expect(fake.firstCommandIndex(firstArgument: "bootstrap", containing: firstURL.path) != nil)
        #expect(fake.isLoaded(secondLabel) == false)
        #expect(fake.isEnabled(secondLabel) == false)
        #expect(fake.firstCommandIndex(firstArgument: "bootstrap", containing: secondURL.path) == nil)
        #expect(fake.firstCommandIndex(firstArgument: "enable", containing: domainPath(for: secondLabel)) == nil)
        #expect(fake.firstCommandIndex(firstArgument: "disable", containing: domainPath(for: secondLabel)) == nil)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func takeoverRollbackRestoresDisabledLoadedServiceThroughTemporaryEnable() throws {
        let (base, paths) = try makeTakeoverWorkspace("disabled-loaded-rollback")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.disabled-loaded"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path], disabledLabels: [label])
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected config commit failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .configCommitFailed = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
        #expect(archivedFiles(paths).isEmpty)
        #expect(fake.isLoaded(label))
        #expect(fake.isEnabled(label) == false)
        assertTemporaryEnableBeforeBootstrapThenDisable(fake, label: label, plistPath: plistURL.path)
        assertCommandsStayInGuiDomain(fake)
    }

    @Test func takeoverReportsRollbackFailureWhenBootstrapDoesNotTakeEffect() throws {
        let (base, paths) = try makeTakeoverWorkspace("bootstrap-noop")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.bootstrap-noop"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        fake.ignoreBootstrap(for: plistURL.path)
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected rollback failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .rollbackFailed(let labels, let failedCommands, _) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(labels == [label])
            #expect(failedCommands.contains { $0.contains("readback") && $0.contains("loaded") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(fake.isLoaded(label) == false)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }

    @Test func takeoverReportsRollbackFailureWhenReadbackQueryFails() throws {
        let (base, paths) = try makeTakeoverWorkspace("readback-query")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.readback-query"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path])
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in
                    fake.failNextLoadedQuery(status: 13)
                    throw SimulatedFailure()
                }
            )
            Issue.record("Expected rollback failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .rollbackFailed(let labels, let failedCommands, _) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(labels == [label])
            #expect(failedCommands.contains { $0.contains("readback") && $0.contains("13") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }

    @Test func takeoverReportsRollbackFailureWhenTemporaryEnableDoesNotTakeEffect() throws {
        let (base, paths) = try makeTakeoverWorkspace("enable-noop")
        defer { try? FileManager.default.removeItem(at: base) }
        let agentsDir = try makeAgentsDirectory(in: base)
        let label = "com.example.enable-noop"
        let plistURL = try writeLaunchAgentPlist(label: label, in: agentsDir)
        let agent = try #require(LaunchAgentImporter.parsePlist(at: plistURL))
        let fake = FakeLaunchctl(loadedLabels: [label], loadedPaths: [label: plistURL.path], disabledLabels: [label])
        fake.ignoreEnable(for: label)
        var config = AppConfig()

        do {
            _ = try LaunchAgentImporter.takeOver(
                agents: [agent],
                config: &config,
                bootoutAndArchivePlist: true,
                paths: paths,
                runner: fake.runner,
                commit: { _ in throw SimulatedFailure() }
            )
            Issue.record("Expected rollback failure")
        } catch let error as LaunchAgentTakeoverError {
            guard case .rollbackFailed(let labels, let failedCommands, _) = error else {
                Issue.record("Unexpected takeover error: \(error)")
                return
            }
            #expect(labels == [label])
            #expect(failedCommands.contains { $0.contains("bootstrap") })
            #expect(failedCommands.contains { $0.contains("readback") && $0.contains("loaded") })
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(fake.isLoaded(label) == false)
        #expect(fake.isEnabled(label) == false)
        #expect(FileManager.default.fileExists(atPath: plistURL.path))
    }
}
