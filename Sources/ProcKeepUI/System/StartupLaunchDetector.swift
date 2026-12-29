import AppKit
import Carbon
import CoreGraphics
import Darwin
import Foundation
import ProcKeepCore

public struct StartupLaunchInputs: Sendable, Equatable {
    public var arguments: [String]
    public var isAppBundle: Bool
    public var appleEventID: AEEventID?
    public var appleEventPropEnum: OSType?
    public var isHiddenLaunch: Bool
    public var parentPID: pid_t
    public var isLoginItemEnabled: Bool
    public var currentLoginSessionID: String?
    public var previousLoginSessionID: String?
    public var secondsSinceConsoleLogin: TimeInterval?

    public init(
        arguments: [String],
        isAppBundle: Bool,
        appleEventID: AEEventID?,
        appleEventPropEnum: OSType?,
        isHiddenLaunch: Bool,
        parentPID: pid_t,
        isLoginItemEnabled: Bool,
        currentLoginSessionID: String?,
        previousLoginSessionID: String?,
        secondsSinceConsoleLogin: TimeInterval?
    ) {
        self.arguments = arguments
        self.isAppBundle = isAppBundle
        self.appleEventID = appleEventID
        self.appleEventPropEnum = appleEventPropEnum
        self.isHiddenLaunch = isHiddenLaunch
        self.parentPID = parentPID
        self.isLoginItemEnabled = isLoginItemEnabled
        self.currentLoginSessionID = currentLoginSessionID
        self.previousLoginSessionID = previousLoginSessionID
        self.secondsSinceConsoleLogin = secondsSinceConsoleLogin
    }
}

public enum StartupLaunchDetector {
    /// Grace window for unrecorded sessions so manual launches after an app upgrade do not
    /// get misclassified as login-item startups days after console login.
    public static let unrecordedSessionGraceWindowSeconds: TimeInterval = 180

    public static func evaluate(_ inputs: StartupLaunchInputs) -> Bool {
        if inputs.arguments.contains("--background") || inputs.arguments.contains("--silent") {
            return true
        }
        if inputs.arguments.contains("--foreground") {
            return false
        }
        if inputs.isHiddenLaunch {
            return true
        }
        if inputs.appleEventID == AEEventID(kAEOpenApplication),
           let prop = inputs.appleEventPropEnum,
           prop == OSType(keyAELaunchedAsLogInItem) || prop == OSType(keyAELaunchedAsServiceItem) {
            return true
        }
        // launchd-spawned app bundles have no LaunchServices oapp Apple Event and parent PID 1.
        if inputs.isAppBundle && inputs.appleEventID == nil && inputs.parentPID == 1 {
            return true
        }
        // Fallback when SMAppService.mainApp launches at login without setting keyAELaunchedAsLogInItem:
        // treat the first launch in a new GUI login session as a silent login-item start.
        if inputs.isAppBundle,
           inputs.isLoginItemEnabled,
           let currentSession = inputs.currentLoginSessionID,
           inputs.previousLoginSessionID != currentSession {
            if inputs.previousLoginSessionID != nil {
                return true
            }
            if let elapsed = inputs.secondsSinceConsoleLogin,
               elapsed >= 0,
               elapsed <= unrecordedSessionGraceWindowSeconds {
                return true
            }
        }
        return false
    }

    @MainActor
    public static func evaluateCurrentLaunch(
        ledger: inout StateLedger,
        isLoginItemEnabled: Bool
    ) -> Bool {
        // Must be read synchronously inside applicationDidFinishLaunching before async dispatch clears currentAppleEvent.
        let currentEvent = NSAppleEventManager.shared().currentAppleEvent
        let propEnum = currentEvent?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        let currentSession = currentLoginSessionID()
        let inputs = StartupLaunchInputs(
            arguments: CommandLine.arguments,
            isAppBundle: Bundle.main.bundleURL.pathExtension == "app",
            appleEventID: currentEvent?.eventID,
            appleEventPropEnum: propEnum,
            isHiddenLaunch: NSRunningApplication.current.isHidden,
            parentPID: getppid(),
            isLoginItemEnabled: isLoginItemEnabled,
            currentLoginSessionID: currentSession,
            previousLoginSessionID: ledger.ui.lastLoginSessionID,
            secondsSinceConsoleLogin: secondsSinceConsoleLogin()
        )
        let shouldRunInBackground = evaluate(inputs)
        if let currentSession {
            ledger.ui.lastLoginSessionID = currentSession
        }
        return shouldRunInBackground
    }

    public static func currentLoginSessionID() -> String? {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return nil
        }
        if let uuid = dict["CGSSessionUniqueSessionUUID"] as? String, !uuid.isEmpty {
            return uuid
        }
        if let auditID = dict["kCGSSessionAuditIDKey"] {
            return "audit-\(auditID)"
        }
        return nil
    }

    public static func secondsSinceConsoleLogin(now: Date = Date()) -> TimeInterval? {
        setutxent()
        defer { endutxent() }
        var latestConsoleSec: Int64?
        while let ptr = getutxent() {
            var entry = ptr.pointee
            guard entry.ut_type == USER_PROCESS else { continue }
            let line = withUnsafePointer(to: &entry.ut_line) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(_UTX_LINESIZE)) {
                    String(cString: $0)
                }
            }
            if line == "console" {
                let sec = Int64(entry.ut_tv.tv_sec)
                if latestConsoleSec == nil || sec > latestConsoleSec! {
                    latestConsoleSec = sec
                }
            }
        }
        guard let latestConsoleSec else { return nil }
        return now.timeIntervalSince1970 - TimeInterval(latestConsoleSec)
    }
}
