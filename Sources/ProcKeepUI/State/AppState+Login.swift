import Foundation
import ProcKeepCore

public enum LoginItemError: Error, LocalizedError {
    case registrationDidNotBecomeActive

    public var errorDescription: String? {
        switch self {
        case .registrationDidNotBecomeActive:
            return "macOS did not enable ProcKeep at login. Check Login Items in System Settings."
        }
    }
}

@MainActor
extension AppState {
    public var isSystemLoginItemEnabled: Bool {
        loginItemManager.status == .enabled
    }

    @discardableResult
    public func setLaunchAtLogin(_ enabled: Bool) throws -> Bool {
        let sessionID = enabled ? StartupLaunchDetector.currentLoginSessionID() : nil

        guard loginItemManager.isAvailable else {
            try persistLaunchAtLogin(enabled, sessionID: sessionID)
            return enabled
        }

        do {
            if enabled {
                try loginItemManager.register()
            } else {
                try loginItemManager.unregister()
            }
            let active = loginItemManager.status.isActive
            if enabled && !active {
                throw LoginItemError.registrationDidNotBecomeActive
            }
            let finalEnabled = enabled ? active : false
            try persistLaunchAtLogin(finalEnabled, sessionID: sessionID)
            return finalEnabled
        } catch {
            let active = loginItemManager.status.isActive
            try? persistLaunchAtLogin(active, sessionID: active ? sessionID : nil)
            throw error
        }
    }

    public func syncLaunchAtLoginOnLaunch() {
        guard loginItemManager.isAvailable else { return }
        refreshLaunchAtLoginStatus()
    }

    public func refreshLaunchAtLoginStatus() {
        guard loginItemManager.isAvailable else { return }
        let active = loginItemManager.status.isActive
        guard config.general.launchAtLogin != active else { return }
        try? persistLaunchAtLogin(active, sessionID: nil)
    }

    private func persistLaunchAtLogin(_ enabled: Bool, sessionID: String?) throws {
        config = try AppConfig.mutate(at: paths.configFile) { config in
            config.general.launchAtLogin = enabled
        }
        ledger = try StateLedger.mutate(at: paths.stateFile) { ledger in
            ledger.systemMutations.loginItemInstalled = enabled
            if let sessionID {
                ledger.ui.lastLoginSessionID = sessionID
            }
        }
    }
}
