import Foundation

public struct ClamshellPauseRollbackError: Error, LocalizedError {
    public let originalError: Error
    public let rollbackError: Error

    public var errorDescription: String? {
        "Failed to apply clamshell policy (\(originalError.localizedDescription)); restoring the previous configuration also failed (\(rollbackError.localizedDescription))."
    }
}

public enum ClamshellPauseTransaction {
    public static func apply(
        _ pauseOnBattery: Bool,
        configURL: URL,
        stateURL: URL,
        manager: ClamshellManager
    ) throws -> (ledger: StateLedger, snapshot: ClamshellStatusSnapshot) {
        try PersistenceStore.withLock {
            let previous = AppConfig.load(from: configURL).clamshell.pauseOnBattery
            if previous == pauseOnBattery {
                let ledger = StateLedger.load(from: stateURL)
                return (ledger, manager.currentStatus(ledger: ledger, pauseOnBattery: pauseOnBattery))
            }

            _ = try AppConfig.mutate(at: configURL) { config in
                config.clamshell.pauseOnBattery = pauseOnBattery
            }
            do {
                var captured: ClamshellStatusSnapshot?
                let ledger = try StateLedger.mutate(at: stateURL) { ledger in
                    captured = try manager.setPauseOnBattery(pauseOnBattery, ledger: &ledger)
                }
                guard let snapshot = captured else {
                    throw ClamshellError.sleepProbeUnavailable
                }
                return (ledger, snapshot)
            } catch {
                let originalError = error
                do {
                    _ = try AppConfig.mutate(at: configURL) { config in
                        config.clamshell.pauseOnBattery = previous
                    }
                } catch {
                    throw ClamshellPauseRollbackError(originalError: originalError, rollbackError: error)
                }
                throw originalError
            }
        }
    }
}
