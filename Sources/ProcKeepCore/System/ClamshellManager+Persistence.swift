import Foundation

public extension ClamshellManager {
    /// Restores a previously persisted permanent Clamshell Awake preference on app launch.
    /// Timed sessions (`autoOffMinutes > 0`) are never silently re-armed across restarts.
    @discardableResult
    func restoreDesiredStateOnLaunch(
        pauseOnBattery: Bool,
        autoOffMinutes: Int,
        ledger: inout StateLedger
    ) -> ClamshellStatusSnapshot? {
        guard ledger.clamshellDesiredEnabled else { return nil }
        guard autoOffMinutes == 0 else {
            ledger.clamshellDesiredEnabled = false
            return nil
        }
        guard isAuthorized else { return nil }
        return try? setEnabled(
            true,
            pauseOnBattery: pauseOnBattery,
            autoOffMinutes: 0,
            ledger: &ledger
        )
    }
}
