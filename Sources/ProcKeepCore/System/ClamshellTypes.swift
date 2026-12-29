import Foundation

public enum ClamshellState: String, Codable, Sendable, Equatable {
    case notAuthorized = "not_authorized"
    case off = "off"
    case activeOnAC = "active_on_ac"
    case activeOnBattery = "active_on_battery"
    case pausedOnBattery = "paused_on_battery"
    case pausedLowBattery = "paused_low_battery"
    case recoveryPending = "recovery_pending"

    public var isEnabled: Bool {
        switch self {
        case .activeOnAC, .activeOnBattery, .pausedOnBattery, .pausedLowBattery, .recoveryPending:
            return true
        case .notAuthorized, .off:
            return false
        }
    }

    public var shouldDisableSleep: Bool {
        self == .activeOnAC || self == .activeOnBattery
    }
}

public enum ClamshellSleepProbe: String, Codable, Sendable, Equatable {
    case sleepEnabled = "sleep_enabled"
    case sleepDisabled = "sleep_disabled"
    case unknown
}

public struct ClamshellStatusSnapshot: Codable, Sendable, Equatable {
    public var state: ClamshellState
    public var desiredEnabled: Bool
    public var authorized: Bool
    public var powerSource: ClamshellPowerSource
    public var batteryPercent: Int?
    public var pauseOnBattery: Bool
    public var autoOffMinutes: Int
    public var autoOffAt: Date?
    public var sleepDisabled: Bool
    public var managedByTool: Bool
    public var watchdogPID: Int32?
    public var sleepProbe: ClamshellSleepProbe
    public var lastError: String?

    public init(
        state: ClamshellState,
        desiredEnabled: Bool,
        authorized: Bool,
        powerSource: ClamshellPowerSource,
        batteryPercent: Int? = nil,
        pauseOnBattery: Bool = true,
        autoOffMinutes: Int = 0,
        autoOffAt: Date? = nil,
        sleepDisabled: Bool,
        managedByTool: Bool,
        watchdogPID: Int32? = nil,
        sleepProbe: ClamshellSleepProbe? = nil,
        lastError: String? = nil
    ) {
        self.state = state
        self.desiredEnabled = desiredEnabled
        self.authorized = authorized
        self.powerSource = powerSource
        self.batteryPercent = batteryPercent
        self.pauseOnBattery = pauseOnBattery
        self.autoOffMinutes = max(0, autoOffMinutes)
        self.autoOffAt = autoOffAt
        self.sleepDisabled = sleepDisabled
        self.managedByTool = managedByTool
        self.watchdogPID = watchdogPID
        self.sleepProbe = sleepProbe ?? (sleepDisabled ? .sleepDisabled : .sleepEnabled)
        self.lastError = lastError
    }
}

/// Outcome of an attempt to undo `pmset -a disablesleep 1`.
public struct ClamshellSleepRecovery: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case notNeeded = "not_needed"
        case restored
        case failed
    }

    public let status: Status
    public let failureReason: String?

    public init(status: Status, failureReason: String? = nil) {
        self.status = status
        self.failureReason = failureReason
    }

    public static let notNeeded = ClamshellSleepRecovery(status: .notNeeded)
    public static let restored = ClamshellSleepRecovery(status: .restored)
    public static func failed(_ reason: String) -> ClamshellSleepRecovery {
        ClamshellSleepRecovery(status: .failed, failureReason: reason)
    }

    public var isRestored: Bool { status == .restored }
    public var isFailure: Bool { status == .failed }
}

protocol ClamshellRetryScheduling: AnyObject {
    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void)
    func cancel()
}

final class DispatchClamshellRetryScheduler: ClamshellRetryScheduling, @unchecked Sendable {
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?

    init(label: String = "\(AppIdentity.bundleIdentifier).clamshell.recovery") {
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) {
        let item = DispatchWorkItem(block: action)
        lock.lock()
        workItem?.cancel()
        workItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        lock.lock()
        workItem?.cancel()
        workItem = nil
        lock.unlock()
    }
}

public enum ClamshellError: Error, LocalizedError, Equatable {
    case invalidUsername(String)
    case notAuthorized
    case visudoValidationFailed(String)
    case authorizationFailed(String)
    case pmsetFailed(String)
    case authorizationRemovalInProgress
    case powerObserverUnavailable
    case watchdogUnavailable
    case sleepProbeUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidUsername(let name):
            return "Invalid macOS username for sudoers rule: '\(name)'"
        case .notAuthorized:
            return "Clamshell Awake requires one-time administrator setup to install a user-scoped rule in /private/etc/sudoers.d/."
        case .visudoValidationFailed(let detail):
            return "visudo syntax check failed: \(detail)"
        case .authorizationFailed(let detail):
            return "Administrator authorization failed: \(detail)"
        case .pmsetFailed(let detail):
            return "Failed to update pmset disablesleep: \(detail)"
        case .authorizationRemovalInProgress:
            return "Clamshell Awake authorization is being removed."
        case .powerObserverUnavailable:
            return "Clamshell Awake could not observe power-source changes."
        case .watchdogUnavailable:
            return "Clamshell Awake could not start its sleep recovery watchdog."
        case .sleepProbeUnavailable:
            return "Clamshell Awake could not confirm the current SleepDisabled value."
        }
    }
}
