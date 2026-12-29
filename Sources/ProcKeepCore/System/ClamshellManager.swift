import Foundation

public final class ClamshellManager: @unchecked Sendable {
    public static let pmsetPath = "/usr/bin/pmset"
    public static let sudoPath = "/usr/bin/sudo"
    public static let visudoPath = "/usr/sbin/visudo"
    public static let lowBatteryThresholdPercent = 20
    public static let defaultPrompt = "ProcKeep needs administrator privileges to configure or remove the Clamshell Awake sudoers rule."

    private let system: any ClamshellSystemProviding
    private let watchdog: any ClamshellWatchdogControlling
    private let retryScheduler: any ClamshellRetryScheduling
    private let autoOffScheduler: any ClamshellRetryScheduling
    private let autoOffMinuteSeconds: TimeInterval
    private let stateLock = NSLock()

    // Transitions share PersistenceStore’s recursive lock with the config and ledger.
    private var authorizationRemovalInProgress = false
    private var desiredEnabled = false
    private var cachedPauseOnBattery = true
    private var cachedAutoOffMinutes = 0
    private var autoOffDeadline: Date?
    private var autoOffGeneration: UInt64 = 0
    private var powerObserver: (any ClamshellObserverToken)?
    private var stateChangeHandlers: [@Sendable (ClamshellStatusSnapshot) -> Void] = []
    private var configURLForEvents: URL?
    private var stateURLForEvents: URL?
    private var retryGeneration: UInt64 = 0
    private var pendingRetryGeneration: UInt64?
    private var retryAttempt = 0
    private var lastTransitionError: String?

    public convenience init(
        system: any ClamshellSystemProviding = DefaultClamshellSystem(),
        watchdog: any ClamshellWatchdogControlling = PipeClamshellWatchdog()
    ) {
        self.init(
            system: system,
            watchdog: watchdog,
            retryScheduler: DispatchClamshellRetryScheduler(),
            autoOffScheduler: DispatchClamshellRetryScheduler(label: "\(AppIdentity.bundleIdentifier).clamshell.autooff"),
            autoOffMinuteSeconds: 60.0
        )
    }

    init(
        system: any ClamshellSystemProviding,
        watchdog: any ClamshellWatchdogControlling,
        retryScheduler: any ClamshellRetryScheduling,
        autoOffScheduler: (any ClamshellRetryScheduling)? = nil,
        autoOffMinuteSeconds: TimeInterval = 60.0
    ) {
        self.system = system
        self.watchdog = watchdog
        self.retryScheduler = retryScheduler
        self.autoOffScheduler = autoOffScheduler
            ?? DispatchClamshellRetryScheduler(label: "\(AppIdentity.bundleIdentifier).clamshell.autooff")
        self.autoOffMinuteSeconds = autoOffMinuteSeconds
    }

    public var isDesiredEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return desiredEnabled
    }

    public var isAuthorized: Bool {
        system.isSudoersAuthorized()
    }

    public var sudoersFilePath: String {
        system.sudoersFilePath
    }

    public func configurePaths(configFileURL: URL, stateFileURL: URL) {
        PersistenceStore.withLock {
            let clamshellConfig = AppConfig.load(from: configFileURL).clamshell
            stateLock.lock()
            configURLForEvents = configFileURL
            stateURLForEvents = stateFileURL
            cachedPauseOnBattery = clamshellConfig.pauseOnBattery
            cachedAutoOffMinutes = clamshellConfig.autoOffMinutes
            stateLock.unlock()
        }
    }

    public func onStateChange(_ handler: @escaping @Sendable (ClamshellStatusSnapshot) -> Void) {
        stateLock.lock()
        stateChangeHandlers.append(handler)
        stateLock.unlock()
    }

    public static func isValidPOSIXUsername(_ username: String) -> Bool {
        guard !username.isEmpty, username.count <= 64 else { return false }
        let scalars = Array(username.unicodeScalars)
        guard let first = scalars.first,
              (first >= "a" && first <= "z")
                || (first >= "A" && first <= "Z")
                || (first >= "0" && first <= "9")
                || first == "_" else {
            return false
        }
        return scalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
                || scalar == "-"
                || scalar == "."
        }
    }

    public static func sudoersRuleContent(username: String) throws -> String {
        guard isValidPOSIXUsername(username) else {
            throw ClamshellError.invalidUsername(username)
        }
        return """
        # Managed by ProcKeep (Clamshell Awake)
        \(username) ALL=(root) NOPASSWD: \(pmsetPath) -a disablesleep 0, \(pmsetPath) -a disablesleep 1

        """
    }

    public static func parseSleepDisabled(from pmsetOutput: String) -> Bool? {
        for rawLine in pmsetOutput.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = trimmed
                .replacingOccurrences(of: ":", with: " ")
                .replacingOccurrences(of: "=", with: " ")
            let parts = normalized.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, parts[0].caseInsensitiveCompare("SleepDisabled") == .orderedSame else {
                continue
            }
            if let num = Int(parts[1]) {
                return num != 0
            }
        }
        return nil
    }

    public func isSleepDisabled() -> Bool { readSleepDisabledProbe() != .sleepEnabled }

    /// Returns nil when the read-only pmset probe itself failed, so callers never treat an
    /// unreadable sleep state as successfully restored.
    public func readSleepDisabled() -> Bool? {
        let probe = readSleepDisabledProbe()
        return probe == .unknown ? nil : probe == .sleepDisabled
    }

    public func readSleepDisabledProbe() -> ClamshellSleepProbe {
        let res = system.runCommand(executable: Self.pmsetPath, arguments: ["-g"], extraEnvironment: [:])
        guard res.exitStatus == 0 else { return .unknown }
        switch Self.parseSleepDisabled(from: res.output) {
        case .some(false): return .sleepEnabled
        case .some(true): return .sleepDisabled
        case .none: return .unknown
        }
    }

    public static func resolveState(
        authorized: Bool,
        desiredEnabled: Bool,
        powerInfo: ClamshellPowerInfo,
        pauseOnBattery: Bool
    ) -> ClamshellState {
        guard authorized else { return .notAuthorized }
        guard desiredEnabled else { return .off }
        switch powerInfo.source {
        case .ac:
            return .activeOnAC
        case .battery:
            if pauseOnBattery {
                return .pausedOnBattery
            }
            if let pct = powerInfo.batteryPercent, pct > lowBatteryThresholdPercent {
                return .activeOnBattery
            }
            return .pausedLowBattery
        case .unknown:
            return pauseOnBattery ? .pausedOnBattery : .pausedLowBattery
        }
    }

    public func currentStatus(
        ledger: StateLedger? = nil,
        pauseOnBattery: Bool? = nil,
        autoOffMinutes: Int? = nil
    ) -> ClamshellStatusSnapshot {
        let authorized = system.isSudoersAuthorized()
        let powerInfo = system.currentPowerInfo()
        let sleepProbe = readSleepDisabledProbe()
        let managedByTool = ledger?.systemMutations.clamshellDisabledByTool ?? false
        let effectivePause = effectivePauseOnBattery(override: pauseOnBattery)
        let effectiveAutoOff = effectiveAutoOffMinutes(override: autoOffMinutes)
        let effectiveDesired = isDesiredEnabled
            || (sleepProbe == .sleepDisabled && (managedByTool || watchdog.activePID != nil))
        let transitionError = lastTransitionErrorLocked()
        let deadline = effectiveDesired ? currentAutoOffDeadlineLocked() : nil

        let resolvedState = Self.resolveState(
            authorized: authorized,
            desiredEnabled: effectiveDesired,
            powerInfo: powerInfo,
            pauseOnBattery: effectivePause
        )
        let policyConfirmed = resolvedState.shouldDisableSleep
            ? sleepProbe == .sleepDisabled && (managedByTool || watchdog.activePID != nil)
            : sleepProbe == .sleepEnabled
        let state = authorized && effectiveDesired && (transitionError != nil || !policyConfirmed)
            ? .recoveryPending
            : resolvedState

        return ClamshellStatusSnapshot(
            state: state,
            desiredEnabled: effectiveDesired,
            authorized: authorized,
            powerSource: powerInfo.source,
            batteryPercent: powerInfo.batteryPercent,
            pauseOnBattery: effectivePause,
            autoOffMinutes: effectiveAutoOff,
            autoOffAt: deadline,
            sleepDisabled: sleepProbe != .sleepEnabled,
            managedByTool: managedByTool,
            watchdogPID: watchdog.activePID,
            sleepProbe: sleepProbe,
            lastError: transitionError
        )
    }

    @discardableResult
    public func setEnabled(
        _ enabled: Bool,
        pauseOnBattery: Bool? = nil,
        autoOffMinutes: Int? = nil,
        ledger: inout StateLedger
    ) throws -> ClamshellStatusSnapshot {
        let snapshot = try PersistenceStore.withLock {
            invalidateRetryLocked()
            let effectivePause = effectivePauseOnBattery(override: pauseOnBattery)
            let effectiveAutoOff = effectiveAutoOffMinutes(override: autoOffMinutes)
            if let pauseOnBattery {
                setCachedPauseOnBatteryLocked(pauseOnBattery)
            }
            if let autoOffMinutes {
                setCachedAutoOffMinutesLocked(max(0, autoOffMinutes))
            }
            if enabled {
                guard !authorizationRemovalInProgress else {
                    throw ClamshellError.authorizationRemovalInProgress
                }
                guard system.isSudoersAuthorized() else {
                    throw ClamshellError.notAuthorized
                }
                do {
                    try ensurePowerObserverStartedLocked()
                    setDesiredEnabledLocked(true)
                    let nextState = Self.resolveState(
                        authorized: true,
                        desiredEnabled: true,
                        powerInfo: system.currentPowerInfo(),
                        pauseOnBattery: effectivePause
                    )
                    try applySleepPolicy(for: nextState, ledger: &ledger)
                    ledger.clamshellDesiredEnabled = true
                    try persistConfiguredLedger(ledger)
                    scheduleAutoOffLocked(minutes: effectiveAutoOff)
                } catch {
                    cancelAutoOffLocked()
                    stopPowerObserverLocked()
                    setDesiredEnabledLocked(false)
                    ledger.clamshellDesiredEnabled = false
                    if !ledger.systemMutations.clamshellDisabledByTool {
                        watchdog.stop()
                    }
                    recordTransitionFailureLocked(error)
                    throw error
                }
            } else {
                cancelAutoOffLocked()
                setDesiredEnabledLocked(false)
                stopPowerObserverLocked()

                let hadToolState = ledger.systemMutations.clamshellDisabledByTool
                let wasAuthorized = system.isSudoersAuthorized()
                let recovery = restoreSleepForExplicitDisable(ledger: &ledger, hadToolState: hadToolState)
                guard !recovery.isFailure else {
                    if wasAuthorized && hadToolState {
                        try persistExplicitDisableRetryRecord()
                    }
                    recordTransitionFailureLocked(recoveryError(recovery))
                    throw recoveryError(recovery)
                }
                let hadDesiredState = ledger.clamshellDesiredEnabled
                ledger.systemMutations.clamshellDisabledByTool = false
                ledger.clamshellDesiredEnabled = false
                do {
                    try persistConfiguredLedger(ledger)
                } catch {
                    ledger.systemMutations.clamshellDisabledByTool = hadToolState
                    ledger.clamshellDesiredEnabled = hadDesiredState
                    recordTransitionFailureLocked(error)
                    throw error
                }
                watchdog.stop()
            }

            clearTransitionFailureLocked()
            return currentStatus(ledger: ledger, pauseOnBattery: effectivePause, autoOffMinutes: effectiveAutoOff)
        }

        notifyStateChange(snapshot)
        return snapshot
    }

    @discardableResult
    public func setAutoOffMinutes(
        _ minutes: Int,
        ledger: StateLedger? = nil
    ) -> ClamshellStatusSnapshot {
        let clamped = max(0, minutes)
        let snapshot = PersistenceStore.withLock {
            setCachedAutoOffMinutesLocked(clamped)
            if isDesiredEnabled {
                scheduleAutoOffLocked(minutes: clamped)
            } else {
                cancelAutoOffLocked()
            }
            return currentStatus(ledger: ledger, autoOffMinutes: clamped)
        }
        notifyStateChange(snapshot)
        return snapshot
    }

    @discardableResult
    public func setPauseOnBattery(
        _ pauseOnBattery: Bool,
        ledger: inout StateLedger
    ) throws -> ClamshellStatusSnapshot {
        let snapshot = try PersistenceStore.withLock {
            let previousPause = cachedPauseOnBatteryLocked()
            setCachedPauseOnBatteryLocked(pauseOnBattery)
            do {
                try updatePausePolicy(pauseOnBattery, ledger: &ledger)
                try persistConfiguredLedger(ledger)
            } catch {
                setCachedPauseOnBatteryLocked(previousPause)
                recordTransitionFailureLocked(error)
                throw error
            }
            invalidateRetryLocked()
            return currentStatus(ledger: ledger, pauseOnBattery: pauseOnBattery)
        }
        notifyStateChange(snapshot)
        return snapshot
    }

    private func updatePausePolicy(_ pauseOnBattery: Bool, ledger: inout StateLedger) throws {
        guard isDesiredEnabled else { return }
        guard system.isSudoersAuthorized() else {
            stopAfterAuthorizationLoss(ledger: &ledger)
            return
        }
        let nextState = Self.resolveState(
            authorized: true,
            desiredEnabled: true,
            powerInfo: system.currentPowerInfo(),
            pauseOnBattery: pauseOnBattery
        )
        try applySleepPolicy(for: nextState, ledger: &ledger)
    }

    @discardableResult
    public func handlePowerInfoChange(
        _ powerInfo: ClamshellPowerInfo,
        pauseOnBattery: Bool? = nil,
        ledger: inout StateLedger
    ) -> Result<ClamshellStatusSnapshot?, Error> {
        let result = PersistenceStore.withLock {
            Result {
                let snapshot = try performPowerPolicy(powerInfo, pauseOnBattery: pauseOnBattery, ledger: &ledger)
                invalidateRetryLocked()
                return snapshot
            }
        }
        if case .success(let snapshot) = result, let snapshot {
            notifyStateChange(snapshot)
        }
        return result
    }

    private func performPowerPolicy(
        _ powerInfo: ClamshellPowerInfo,
        pauseOnBattery: Bool?,
        ledger: inout StateLedger
    ) throws -> ClamshellStatusSnapshot? {
        guard isDesiredEnabled else { return nil }
        let effectivePause = effectivePauseOnBattery(override: pauseOnBattery)
        do {
            if system.isSudoersAuthorized() {
                let nextState = Self.resolveState(
                    authorized: true,
                    desiredEnabled: true,
                    powerInfo: powerInfo,
                    pauseOnBattery: effectivePause
                )
                try applySleepPolicy(for: nextState, ledger: &ledger)
            } else {
                stopAfterAuthorizationLoss(ledger: &ledger)
            }
            try persistConfiguredLedger(ledger)
            clearTransitionFailureLocked()
            return currentStatus(ledger: ledger, pauseOnBattery: effectivePause)
        } catch {
            recordTransitionFailureLocked(error)
            throw error
        }
    }

    /// Runs on startup: never enables `disablesleep 1`, including after a crash.
    @discardableResult
    public func cleanupStaleStateOnLaunch(ledger: inout StateLedger) -> Bool {
        restoreOwnedSleep(ledger: &ledger).isRestored
    }

    /// Retains the watchdog and ledger if sleep restoration cannot be confirmed.
    public func shutdown(ledger: inout StateLedger) {
        _ = restoreOwnedSleep(ledger: &ledger)
    }

    @discardableResult
    public func restoreIfModifiedByTool(ledger: inout StateLedger) -> ClamshellSleepRecovery {
        let (recovery, snapshot) = PersistenceStore.withLock {
            let recovery = restoreOwnedSleep(ledger: &ledger)
            return (recovery, recovery.isRestored ? currentStatus(ledger: ledger) : nil)
        }
        if let snapshot { notifyStateChange(snapshot) }
        return recovery
    }

    private func restoreOwnedSleep(ledger: inout StateLedger) -> ClamshellSleepRecovery {
        PersistenceStore.withLock {
            invalidateRetryLocked()
            cancelAutoOffLocked()
            setDesiredEnabledLocked(false)
            stopPowerObserverLocked()

            // An untracked system setting belongs to another owner unless our watchdog is armed.
            let hasOwnership = ledger.systemMutations.clamshellDisabledByTool || watchdog.activePID != nil
            let recovery = restoreSleepIfManagedByTool(hadToolState: hasOwnership)
            if !recovery.isFailure {
                ledger.systemMutations.clamshellDisabledByTool = false
                do {
                    try persistConfiguredLedger(ledger)
                    watchdog.stop()
                    clearTransitionFailureLocked()
                } catch {
                    ledger.systemMutations.clamshellDisabledByTool = hasOwnership
                    recordTransitionFailureLocked(error)
                    return .failed(error.localizedDescription)
                }
            } else {
                recordTransitionFailureLocked(recoveryError(recovery))
            }
            return recovery
        }
    }

    private func stopAfterAuthorizationLoss(ledger: inout StateLedger) {
        invalidateRetryLocked()
        cancelAutoOffLocked()
        stopPowerObserverLocked()
        setDesiredEnabledLocked(false)
        let probe = readSleepDisabledProbe()
        if probe == .sleepEnabled {
            watchdog.stop()
            ledger.systemMutations.clamshellDisabledByTool = false
        } else if probe == .sleepDisabled && !ledger.systemMutations.clamshellDisabledByTool {
            watchdog.stop()
        }
    }

    public func setupAuthorization(prompt: String = ClamshellManager.defaultPrompt) throws {
        let username = system.currentUsername()
        let content = try Self.sudoersRuleContent(username: username)

        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory
            .appendingPathComponent("prockeep-clamshell-\(UUID().uuidString)", isDirectory: false)
        try Data(content.utf8).write(to: tempURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        defer { try? fm.removeItem(at: tempURL) }

        let checkRes = system.runCommand(
            executable: Self.visudoPath,
            arguments: ["-cf", tempURL.path],
            extraEnvironment: [:]
        )
        guard checkRes.exitStatus == 0 else {
            throw ClamshellError.visudoValidationFailed(checkRes.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let authRes = system.runPrivilegedOperation(.installSudoers(username: username), prompt: prompt)
        guard authRes.exitStatus == 0, system.isSudoersAuthorized() else {
            let msg = authRes.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClamshellError.authorizationFailed(msg.isEmpty ? "exit \(authRes.exitStatus)" : msg)
        }
    }

    /// The authorization prompt runs outside the persistence transaction.
    @discardableResult
    public func removeAuthorization(
        stateFileURL: URL? = nil,
        prompt: String = ClamshellManager.defaultPrompt
    ) throws -> ClamshellStatusSnapshot {
        try PersistenceStore.withLock {
            guard !authorizationRemovalInProgress else {
                throw ClamshellError.authorizationRemovalInProgress
            }
            authorizationRemovalInProgress = true
            invalidateRetryLocked()
            cancelAutoOffLocked()
            setDesiredEnabledLocked(false)
            stopPowerObserverLocked()
        }
        defer { PersistenceStore.withLock { authorizationRemovalInProgress = false } }
        let phase = try PersistenceStore.withLock {
            let stateURL = stateFileURL ?? self.stateURLForEvents ?? XDGPaths.shared.stateFile
            let authorized = system.isSudoersAuthorized()
            let username = system.currentUsername()
            let owned = StateLedger.load(from: stateURL).systemMutations.clamshellDisabledByTool
            let sleepDisabled = readSleepDisabled()
            var recovery = ClamshellSleepRecovery.notNeeded
            if authorized && (sleepDisabled == true || (sleepDisabled == nil && owned)) {
                recovery = restoreSleepDisabledConfirmed()
            }
            if sleepDisabled == false || recovery.isRestored {
                if owned {
                    _ = try StateLedger.mutate(at: stateURL) {
                        $0.systemMutations.clamshellDisabledByTool = false
                    }
                }
                watchdog.stop()
            }
            if recovery.isFailure { recordTransitionFailureLocked(recoveryError(recovery)) }
            let recoveryError = recovery.isFailure ? self.recoveryError(recovery) : nil
            return (stateURL, authorized, username, recoveryError)
        }
        let (stateURL, hadAuthorizedRule, username, restoreError) = phase

        let dst = system.sudoersFilePath
        let fm = FileManager.default
        let needsRemoval = hadAuthorizedRule || (!dst.isEmpty && fm.fileExists(atPath: dst))
        if needsRemoval {
            let authRes = system.runPrivilegedOperation(.removeSudoers(username: username), prompt: prompt)
            guard authRes.exitStatus == 0 else {
                notifyStateChange(currentStatus(ledger: StateLedger.load(from: stateURL)))
                let msg = authRes.output.trimmingCharacters(in: .whitespacesAndNewlines)
                throw ClamshellError.authorizationFailed(msg.isEmpty ? "exit \(authRes.exitStatus)" : msg)
            }
        }

        let snapshot = try PersistenceStore.withLock {
            let finalSleepState = readSleepDisabled()
            guard finalSleepState == false else {
                if let restoreError { throw restoreError }
                throw ClamshellError.pmsetFailed(
                    finalSleepState == true ? "SleepDisabled is still enabled" : "Unable to read SleepDisabled"
                )
            }
            let updatedLedger = try StateLedger.mutate(at: stateURL) {
                $0.systemMutations.clamshellDisabledByTool = false
                $0.clamshellDesiredEnabled = false
            }
            watchdog.stop()
            clearTransitionFailureLocked()
            return currentStatus(ledger: updatedLedger)
        }
        notifyStateChange(snapshot)
        return snapshot
    }

    // MARK: - Private Helpers

    private func applySleepPolicy(for nextState: ClamshellState, ledger: inout StateLedger) throws {
        if nextState.shouldDisableSleep {
            try enableSleepWithOwnership(ledger: &ledger)
        } else {
            if !ledger.systemMutations.clamshellDisabledByTool && readSleepDisabledProbe() == .unknown {
                throw ClamshellError.sleepProbeUnavailable
            }
            // Stop the watchdog only after the restore is confirmed by a read-back probe.
            let recovery = restoreSleepIfManagedByTool(
                hadToolState: ledger.systemMutations.clamshellDisabledByTool
            )
            guard !recovery.isFailure else {
                throw recoveryError(recovery)
            }
            watchdog.stop()
            ledger.systemMutations.clamshellDisabledByTool = false
        }
    }

    /// Runs `pmset -a disablesleep 0` and confirms the result with a read-back probe.
    ///
    /// The command exit status alone is never treated as success: an unreadable or
    /// still-disabled `pmset -g` result is reported as a failure.
    private func restoreSleepDisabledConfirmed() -> ClamshellSleepRecovery {
        guard system.isSudoersAuthorized() else {
            return .failed(ClamshellError.notAuthorized.localizedDescription)
        }
        do {
            try applyDisablesleep(false)
        } catch {
            return .failed(error.localizedDescription)
        }
        let probe = readSleepDisabledProbe()
        guard probe != .unknown else {
            return .failed("Unable to read SleepDisabled after running the restore command")
        }
        guard probe == .sleepEnabled else {
            return .failed("SleepDisabled is still enabled after the restore command")
        }
        return .restored
    }

    /// Undo only a sleep state that the ledger attributes to ProcKeep. Used by reset,
    /// shutdown, and the policy/power pause branches: an external SleepDisabled value
    /// (or an unreadable probe) must not trigger a privileged restore.
    private func restoreSleepIfManagedByTool(hadToolState: Bool) -> ClamshellSleepRecovery {
        guard hadToolState else { return .notNeeded }
        guard readSleepDisabledProbe() != .sleepEnabled else { return .notNeeded }
        return restoreSleepDisabledConfirmed()
    }

    /// Explicit `clamshell off` also restores a SleepDisabled value set outside ProcKeep.
    /// The ledger may only keep an ownership record that already existed before the
    /// attempt; an external value is restored without ever being claimed as ProcKeep's.
    private func restoreSleepForExplicitDisable(
        ledger: inout StateLedger,
        hadToolState: Bool
    ) -> ClamshellSleepRecovery {
        guard readSleepDisabledProbe() != .sleepEnabled else {
            return .notNeeded
        }
        if hadToolState {
            ledger.systemMutations.clamshellDisabledByTool = true
        }
        return restoreSleepDisabledConfirmed()
    }

    /// Arms recovery before making the system change. A failed command only clears
    /// ownership when the live state confirms that sleep is safe.
    private func enableSleepWithOwnership(ledger: inout StateLedger) throws {
        let hadToolState = ledger.systemMutations.clamshellDisabledByTool
        try prewriteClamshellOwnership(ledger: &ledger)
        guard watchdog.start() != nil else {
            if !hadToolState || !restoreSleepIfManagedByTool(hadToolState: true).isFailure {
                try rollbackClamshellOwnership(ledger: &ledger)
            }
            throw ClamshellError.watchdogUnavailable
        }
        do {
            try applyDisablesleep(true)
            let probe = readSleepDisabledProbe()
            guard probe == .sleepDisabled else {
                throw probe == .unknown
                    ? ClamshellError.sleepProbeUnavailable
                    : ClamshellError.pmsetFailed("SleepDisabled is still off after the enable command")
            }
        } catch {
            if readSleepDisabledProbe() == .sleepEnabled {
                watchdog.stop()
                try rollbackClamshellOwnership(ledger: &ledger)
            }
            throw error
        }
    }

    /// Persists the ownership record before the privileged command runs. When no
    /// state URL is configured the caller's ledger is saved by its own transaction.
    private func prewriteClamshellOwnership(ledger: inout StateLedger) throws {
        guard !ledger.systemMutations.clamshellDisabledByTool else { return }
        stateLock.lock()
        let url = stateURLForEvents
        stateLock.unlock()
        if let url {
            do {
                _ = try StateLedger.mutate(at: url) { current in
                    current.systemMutations.clamshellDisabledByTool = true
                }
            } catch {
                ledger.systemMutations.clamshellDisabledByTool = false
                throw error
            }
        }
        ledger.systemMutations.clamshellDisabledByTool = true
    }

    private func rollbackClamshellOwnership(ledger: inout StateLedger) throws {
        ledger.systemMutations.clamshellDisabledByTool = false
        stateLock.lock()
        let url = stateURLForEvents
        stateLock.unlock()
        guard let url else { return }
        do {
            _ = try StateLedger.mutate(at: url) { current in
                current.systemMutations.clamshellDisabledByTool = false
            }
        } catch {
            ledger.systemMutations.clamshellDisabledByTool = true
            throw error
        }
    }

    private func persistConfiguredLedger(_ ledger: StateLedger) throws {
        stateLock.lock()
        let url = stateURLForEvents
        stateLock.unlock()
        if let url { try ledger.save(to: url) }
    }

    /// Persists the retry record for a failed explicit disable. Callers normally save
    /// the inout ledger only after success, so the failure path writes it here while
    /// the persistence lock is already held (recursive lock).
    private func persistExplicitDisableRetryRecord() throws {
        stateLock.lock()
        let url = stateURLForEvents
        stateLock.unlock()
        guard let url else { return }
        _ = try StateLedger.mutate(at: url) { ledger in
            ledger.systemMutations.clamshellDisabledByTool = true
        }
    }

    private func recoveryError(_ recovery: ClamshellSleepRecovery) -> Error {
        if !system.isSudoersAuthorized() {
            return ClamshellError.notAuthorized
        }
        return ClamshellError.pmsetFailed(
            recovery.failureReason ?? "Unable to confirm SleepDisabled=0"
        )
    }

    private func applyDisablesleep(_ disable: Bool) throws {
        let value = disable ? "1" : "0"
        let res = system.runCommand(
            executable: Self.sudoPath,
            arguments: ["-n", Self.pmsetPath, "-a", "disablesleep", value],
            extraEnvironment: [:]
        )
        guard res.exitStatus == 0 else {
            let msg = res.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClamshellError.pmsetFailed(msg.isEmpty ? "exit \(res.exitStatus)" : msg)
        }
    }

    private func effectivePauseOnBattery(override: Bool?) -> Bool {
        if let override {
            return override
        }
        stateLock.lock()
        let url = configURLForEvents
        let cached = cachedPauseOnBattery
        stateLock.unlock()
        if let url {
            let loaded = AppConfig.load(from: url).clamshell.pauseOnBattery
            setCachedPauseOnBatteryLocked(loaded)
            return loaded
        }
        return cached
    }

    private func cachedPauseOnBatteryLocked() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedPauseOnBattery
    }

    private func setCachedPauseOnBatteryLocked(_ value: Bool) {
        stateLock.lock()
        cachedPauseOnBattery = value
        stateLock.unlock()
    }

    private func effectiveAutoOffMinutes(override: Int?) -> Int {
        if let override {
            return max(0, override)
        }
        stateLock.lock()
        let url = configURLForEvents
        let cached = cachedAutoOffMinutes
        stateLock.unlock()
        if let url {
            let loaded = AppConfig.load(from: url).clamshell.autoOffMinutes
            setCachedAutoOffMinutesLocked(loaded)
            return loaded
        }
        return cached
    }

    private func setCachedAutoOffMinutesLocked(_ value: Int) {
        stateLock.lock()
        cachedAutoOffMinutes = max(0, value)
        stateLock.unlock()
    }

    private func currentAutoOffDeadlineLocked() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return autoOffDeadline
    }

    private func scheduleAutoOffLocked(minutes: Int) {
        guard minutes > 0 else {
            cancelAutoOffLocked()
            return
        }
        let delay = TimeInterval(minutes) * autoOffMinuteSeconds
        let deadline = Date().addingTimeInterval(delay)
        stateLock.lock()
        autoOffGeneration &+= 1
        let generation = autoOffGeneration
        autoOffDeadline = deadline
        stateLock.unlock()
        autoOffScheduler.schedule(after: delay) { [weak self] in
            self?.handleAutoOffFired(expectedGeneration: generation)
        }
    }

    private func cancelAutoOffLocked() {
        stateLock.lock()
        autoOffGeneration &+= 1
        autoOffDeadline = nil
        stateLock.unlock()
        autoOffScheduler.cancel()
    }

    private func handleAutoOffFired(expectedGeneration: UInt64) {
        stateLock.lock()
        let stillValid = autoOffGeneration == expectedGeneration && desiredEnabled
        let stateURL = stateURLForEvents
        stateLock.unlock()
        guard stillValid else { return }

        if let stateURL {
            do {
                _ = try StateLedger.mutate(at: stateURL) { ledger in
                    _ = try self.setEnabled(false, ledger: &ledger)
                }
            } catch {
                notifyStateChange(currentStatus(ledger: StateLedger.load(from: stateURL)))
            }
        } else {
            var tmpLedger = StateLedger()
            tmpLedger.systemMutations.clamshellDisabledByTool = true
            _ = try? setEnabled(false, ledger: &tmpLedger)
        }
    }

    private func setDesiredEnabledLocked(_ value: Bool) {
        stateLock.lock()
        desiredEnabled = value
        stateLock.unlock()
    }

    private func ensurePowerObserverStartedLocked() throws {
        stateLock.lock()
        let alreadyObserving = powerObserver != nil
        stateLock.unlock()
        guard !alreadyObserving else { return }

        guard let token = system.startPowerObserver({ [weak self] powerInfo in
            self?.handleAsyncPowerNotification(powerInfo)
        }) else {
            throw ClamshellError.powerObserverUnavailable
        }
        stateLock.lock()
        powerObserver = token
        stateLock.unlock()
    }

    private func stopPowerObserverLocked() {
        stateLock.lock()
        let token = powerObserver
        powerObserver = nil
        stateLock.unlock()
        token?.invalidate()
    }

    private func handleAsyncPowerNotification(_ powerInfo: ClamshellPowerInfo) {
        performPersistedPowerPolicy(powerInfo, pauseOnBattery: nil, retryGeneration: nil)
    }

    private func performPersistedPowerPolicy(
        _ powerInfo: ClamshellPowerInfo,
        pauseOnBattery: Bool?,
        retryGeneration: UInt64?
    ) {
        let outcome: (result: Result<ClamshellStatusSnapshot?, Error>, stateURL: URL)? = PersistenceStore.withLock {
            if let retryGeneration {
                guard beginRetryLocked(generation: retryGeneration) else { return nil }
            } else {
                // Invalidated observer callbacks must not recreate a reset ledger.
                guard isDesiredEnabled else { return nil }
            }
            let stateURL = configuredStateURL() ?? XDGPaths.shared.stateFile
            let result = Result { () -> ClamshellStatusSnapshot? in
                var snapshot: ClamshellStatusSnapshot?
                _ = try StateLedger.mutate(at: stateURL) { ledger in
                    snapshot = try performPowerPolicy(powerInfo, pauseOnBattery: pauseOnBattery, ledger: &ledger)
                }
                invalidateRetryLocked()
                return snapshot
            }
            if case .failure(let error) = result { recordTransitionFailureLocked(error) }
            return (result, stateURL)
        }
        guard let outcome else { return }
        switch outcome.result {
        case .success(let snapshot):
            if let snapshot { notifyStateChange(snapshot) }
        case .failure:
            notifyStateChange(currentStatus(ledger: StateLedger.load(from: outcome.stateURL)))
        }
    }
    private func performScheduledRetry(generation: UInt64) {
        performPersistedPowerPolicy(system.currentPowerInfo(), pauseOnBattery: nil, retryGeneration: generation)
    }
    private func beginRetryLocked(generation: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard retryGeneration == generation,
              pendingRetryGeneration == generation,
              desiredEnabled,
              stateURLForEvents != nil else { return false }
        pendingRetryGeneration = nil
        return true
    }
    private func recordTransitionFailureLocked(_ error: Error) {
        stateLock.lock()
        lastTransitionError = error.localizedDescription
        let shouldSchedule = desiredEnabled && stateURLForEvents != nil && pendingRetryGeneration == nil
        let generation = retryGeneration
        let attempt = retryAttempt
        if shouldSchedule {
            pendingRetryGeneration = generation
            retryAttempt += 1
        }
        stateLock.unlock()
        guard shouldSchedule else { return }
        let delay = TimeInterval(min(30, 1 << min(attempt, 5)))
        retryScheduler.schedule(after: delay) { [weak self] in
            self?.performScheduledRetry(generation: generation)
        }
    }
    private func invalidateRetryLocked() {
        stateLock.lock()
        retryGeneration &+= 1
        pendingRetryGeneration = nil
        retryAttempt = 0
        lastTransitionError = nil
        stateLock.unlock()
        retryScheduler.cancel()
    }
    private func clearTransitionFailureLocked() { stateLock.lock(); lastTransitionError = nil; stateLock.unlock() }
    private func lastTransitionErrorLocked() -> String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastTransitionError
    }
    private func configuredStateURL() -> URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stateURLForEvents
    }
    private func notifyStateChange(_ snapshot: ClamshellStatusSnapshot) {
        stateLock.lock()
        let handlers = stateChangeHandlers
        stateLock.unlock()
        for handler in handlers {
            handler(snapshot)
        }
    }
}
