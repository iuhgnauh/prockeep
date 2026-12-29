import CoreFoundation
import Darwin
import Foundation
import IOKit.ps

public enum ClamshellPowerSource: String, Codable, Sendable, Equatable {
    case ac
    case battery
    case unknown
}

public struct ClamshellPowerInfo: Codable, Sendable, Equatable {
    public var source: ClamshellPowerSource
    public var batteryPercent: Int?

    public init(source: ClamshellPowerSource, batteryPercent: Int? = nil) {
        self.source = source
        self.batteryPercent = batteryPercent
    }
}

public struct ClamshellCommandResult: Sendable, Equatable {
    public let exitStatus: Int32
    public let output: String

    public init(exitStatus: Int32, output: String = "") {
        self.exitStatus = exitStatus
        self.output = output
    }
}

public protocol ClamshellObserverToken: AnyObject, Sendable {
    func invalidate()
}

/// Fixed administrator operations accepted by the privileged helper.
///
/// The privileged side never accepts a caller-supplied script, command or path.
/// Every payload is revalidated and used only to build a fixed command sequence.
public enum ClamshellPrivilegedOperation: Sendable, Equatable {
    case installSudoers(username: String)
    case removeSudoers(username: String)

    public var username: String {
        switch self {
        case .installSudoers(let username), .removeSudoers(let username):
            return username
        }
    }
}

public protocol ClamshellSystemProviding: Sendable {
    var sudoersFilePath: String { get }
    func currentUsername() -> String
    func isSudoersAuthorized() -> Bool
    func currentPowerInfo() -> ClamshellPowerInfo
    func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)?
    func runCommand(executable: String, arguments: [String], extraEnvironment: [String: String]) -> ClamshellCommandResult
    func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult
}

private final class PowerObserverToken: ClamshellObserverToken, @unchecked Sendable {
    private final class CallbackBox: @unchecked Sendable {
        let lock = NSLock()
        let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).clamshell.power", qos: .utility)
        var cancelled = false
        let handler: @Sendable (ClamshellPowerInfo) -> Void

        init(handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) {
            self.handler = handler
        }
    }

    private let box: CallbackBox
    private var source: CFRunLoopSource?

    init?(handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) {
        let box = CallbackBox(handler: handler)
        self.box = box

        let contextPtr = Unmanaged.passUnretained(box).toOpaque()
        guard let unmanagedSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
            box.lock.lock()
            let cancelled = box.cancelled
            box.lock.unlock()
            guard !cancelled else { return }
            box.queue.async {
                box.lock.lock()
                let stillCancelled = box.cancelled
                box.lock.unlock()
                guard !stillCancelled else { return }
                let info = DefaultClamshellSystem.readPowerInfoFromIOKit()
                box.handler(info)
            }
        }, contextPtr) else { return nil }
        let runLoopSource = unmanagedSource.takeRetainedValue()
        self.source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
    }

    func invalidate() {
        box.lock.lock()
        box.cancelled = true
        box.lock.unlock()

        if let source {
            self.source = nil
            let retainedBox = box
            if Thread.isMainThread {
                CFRunLoopSourceInvalidate(source)
                _ = retainedBox
            } else {
                DispatchQueue.main.async {
                    CFRunLoopSourceInvalidate(source)
                    _ = retainedBox
                }
            }
        }
    }

    deinit {
        invalidate()
    }
}

public struct DefaultClamshellSystem: ClamshellSystemProviding {
    public static let sudoersDirectory = "/private/etc/sudoers.d"

    public init() {}

    public var sudoersFilePath: String {
        Self.sudoersPath(forUsername: currentUsername())
    }

    public static func sudoersPath(forUsername username: String) -> String {
        guard ClamshellManager.isValidPOSIXUsername(username) else {
            return ""
        }
        // `sudo` skips files in /etc/sudoers.d whose names contain `.` or end with `~`.
        let safeSuffix = username.replacingOccurrences(of: ".", with: "_dot_")
        return "\(sudoersDirectory)/prockeep-clamshell-\(safeSuffix)"
    }

    public func currentUsername() -> String {
        NSUserName()
    }

    public func isSudoersAuthorized() -> Bool {
        let username = currentUsername()
        guard ClamshellManager.isValidPOSIXUsername(username) else {
            return false
        }
        let path = sudoersFilePath
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return false
        }
        let isRegular = (st.st_mode & S_IFMT) == S_IFREG
        let isRootWheel = (st.st_uid == 0 && st.st_gid == 0)
        let isMode0440 = (st.st_mode & 0o777) == 0o440
        return isRegular && isRootWheel && isMode0440
    }

    public func currentPowerInfo() -> ClamshellPowerInfo {
        Self.readPowerInfoFromIOKit()
    }

    public static func readPowerInfoFromIOKit() -> ClamshellPowerInfo {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return ClamshellPowerInfo(source: .unknown, batteryPercent: nil)
        }
        let source = parsePowerSource(from: info)
        let batteryPercent = parseBatteryPercent(from: info)
        return ClamshellPowerInfo(source: source, batteryPercent: batteryPercent)
    }

    private static func parsePowerSource(from info: CFTypeRef) -> ClamshellPowerSource {
        guard let rawType = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String? else {
            return .unknown
        }
        if rawType == kIOPMACPowerKey {
            return .ac
        }
        if rawType == kIOPMBatteryPowerKey {
            return .battery
        }
        return .unknown
    }

    private static func parseBatteryPercent(from info: CFTypeRef) -> Int? {
        guard let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for item in list {
            guard let desc = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let type = desc[kIOPSTypeKey] as? String, type != kIOPSInternalBatteryType {
                continue
            }
            if let isPresent = desc[kIOPSIsPresentKey] as? Bool, !isPresent {
                continue
            }
            guard let current = (desc[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue,
                  let maxCap = (desc[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue,
                  maxCap > 0 else {
                continue
            }
            let rawPct = Int((current * 100.0 / maxCap).rounded())
            return min(100, max(0, rawPct))
        }
        return nil
    }

    public func startPowerObserver(_ handler: @escaping @Sendable (ClamshellPowerInfo) -> Void) -> (any ClamshellObserverToken)? {
        PowerObserverToken(handler: handler)
    }

    public func runCommand(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:]
    ) -> ClamshellCommandResult {
        let res = ProcessTable.runSync(
            executable: executable,
            arguments: arguments,
            extraEnvironment: extraEnvironment,
            captureOutput: true,
            mergeStderr: true
        )
        return ClamshellCommandResult(
            exitStatus: res.exitStatus,
            output: String(decoding: res.output, as: UTF8.self)
        )
    }

    public func runPrivilegedOperation(_ operation: ClamshellPrivilegedOperation, prompt: String) -> ClamshellCommandResult {
        let commands: [String]
        do {
            switch operation {
            case .installSudoers(let username):
                commands = try Self.installSudoersCommands(username: username)
            case .removeSudoers(let username):
                commands = try Self.removeSudoersCommands(username: username)
            }
        } catch {
            return ClamshellCommandResult(exitStatus: -1, output: error.localizedDescription)
        }
        return runPrivilegedCommand(commands.joined(separator: " && "), prompt: prompt)
    }

    /// Fixed privileged command sequence for an install operation. Internal for tests; never reads user-owned files.
    static func installSudoersCommands(username: String) throws -> [String] {
        guard ClamshellManager.isValidPOSIXUsername(username) else {
            throw ClamshellError.invalidUsername(username)
        }
        let content = try ClamshellManager.sudoersRuleContent(username: username)
        let dst = sudoersPath(forUsername: username)
        return [
            "/usr/bin/install -d -m 0755 -o root -g wheel \(shellQuoted(sudoersDirectory))",
            "/usr/bin/printf '%s' \(shellQuoted(content)) > \(shellQuoted(dst))",
            "/usr/sbin/chown root:wheel \(shellQuoted(dst))",
            "/bin/chmod 0440 \(shellQuoted(dst))",
            "(\(ClamshellManager.visudoPath) -cf \(shellQuoted(dst)) || (/bin/rm -f \(shellQuoted(dst)) && exit 1))"
        ]
    }

    /// Fixed privileged command sequence for a remove operation. Internal for tests.
    static func removeSudoersCommands(username: String) throws -> [String] {
        guard ClamshellManager.isValidPOSIXUsername(username) else {
            throw ClamshellError.invalidUsername(username)
        }
        let dst = sudoersPath(forUsername: username)
        return [
            "\(ClamshellManager.pmsetPath) -a disablesleep 0",
            "/bin/rm -f \(shellQuoted(dst))"
        ]
    }

    /// Runs the system-built command string as root. The command text comes from the
    /// fixed templates above and never references a user-writable file or script.
    private func runPrivilegedCommand(_ command: String, prompt: String) -> ClamshellCommandResult {
        let appleScript = """
        on run argv
            set commandText to item 1 of argv
            set promptText to item 2 of argv
            do shell script commandText with prompt promptText with administrator privileges
        end run
        """
        return runCommand(
            executable: "/usr/bin/osascript",
            arguments: ["-e", appleScript, command, prompt],
            extraEnvironment: [:]
        )
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
