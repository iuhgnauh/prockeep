import Darwin
import Foundation

extension ProcessSupervisor {
    public var isKeepAwakeActive: Bool {
        lock.lock()
        let pid = keepAwakePID
        let startSec = keepAwakeStartSec
        lock.unlock()
        guard let pid else { return false }
        return ProcessTable.isProcessAlive(pid: pid, expectedStartTimeSec: startSec)
    }

    public func activeKeepAwakeServiceIDs(daemons: [DaemonSpec]) -> [String] {
        daemons
            .filter { $0.preventSleep && state(for: $0.id).isRunning }
            .map(\.id)
            .sorted()
    }

    /// Updates the user's manual Keep Awake preference while preserving sleep
    /// prevention for any running service with `preventSleep == true`.
    public func setKeepAwake(
        _ enabled: Bool,
        daemons: [DaemonSpec] = [],
        ledger: inout StateLedger
    ) throws {
        ledger.keepAwake.enabled = enabled
        try reconcileKeepAwakeProcess(daemons: daemons, ledger: &ledger)
    }

    /// Synchronizes `caffeinate` with the logical OR of manual Keep Awake and
    /// any currently running `preventSleep` service without modifying `ledger.keepAwake.enabled`.
    public func syncKeepAwakeForServices(
        daemons: [DaemonSpec],
        ledger: inout StateLedger
    ) throws {
        try reconcileKeepAwakeProcess(daemons: daemons, ledger: &ledger)
    }

    /// Unconditionally terminates `caffeinate` and clears manual Keep Awake state.
    public func stopKeepAwake(ledger: inout StateLedger) {
        terminateKeepAwakeProcess(fallbackPID: ledger.keepAwake.pid)
        ledger.keepAwake = KeepAwakeState(enabled: false, pid: nil, startedAt: nil)
    }

    public func adoptKeepAwake(ledger: inout StateLedger) {
        guard let pid = ledger.keepAwake.pid,
              let info = ProcessTable.getProcessInfo(pid: pid),
              !info.isZombie,
              info.command.lowercased().contains("caffeinate") else {
            ledger.keepAwake = KeepAwakeState(enabled: ledger.keepAwake.enabled, pid: nil, startedAt: nil)
            return
        }
        lock.lock()
        keepAwakePID = pid
        keepAwakeStartSec = info.startTimeSec
        lock.unlock()
        attachKeepAwakeMonitor(pid: pid, startTimeSec: info.startTimeSec)
    }

    /// Re-launches or reconciles `caffeinate` on startup based on manual state and adopted services.
    public func restoreKeepAwakeIfNeeded(
        daemons: [DaemonSpec] = [],
        ledger: inout StateLedger
    ) throws {
        try reconcileKeepAwakeProcess(daemons: daemons, ledger: &ledger)
    }

    private func reconcileKeepAwakeProcess(
        daemons: [DaemonSpec],
        ledger: inout StateLedger
    ) throws {
        let shouldRun = ledger.keepAwake.enabled || !activeKeepAwakeServiceIDs(daemons: daemons).isEmpty
        if shouldRun {
            if isKeepAwakeActive {
                lock.lock()
                let pid = keepAwakePID
                lock.unlock()
                ledger.keepAwake.pid = pid
                if ledger.keepAwake.startedAt == nil {
                    ledger.keepAwake.startedAt = Date()
                }
                return
            }
            let pid = try spawnDetached(
                executable: "/usr/bin/caffeinate",
                arguments: ["-i", "-d"],
                workingDirectory: nil,
                environment: ProcessInfo.processInfo.environment,
                logPipe: nil
            )
            let startSec = ProcessTable.getProcessInfo(pid: pid)?.startTimeSec ?? Int64(Date().timeIntervalSince1970)
            lock.lock()
            keepAwakePID = pid
            keepAwakeStartSec = startSec
            lock.unlock()
            attachKeepAwakeMonitor(pid: pid, startTimeSec: startSec, child: SupervisedChild(pid: pid))
            ledger.keepAwake.pid = pid
            ledger.keepAwake.startedAt = Date()
        } else {
            terminateKeepAwakeProcess(fallbackPID: ledger.keepAwake.pid)
            ledger.keepAwake.pid = nil
            ledger.keepAwake.startedAt = nil
        }
    }

    private func terminateKeepAwakeProcess(fallbackPID: Int32?) {
        lock.lock()
        let pid = keepAwakePID ?? fallbackPID
        let startSec = keepAwakeStartSec
        let monitor = keepAwakeMonitor
        keepAwakePID = nil
        keepAwakeStartSec = nil
        keepAwakeMonitor = nil
        lock.unlock()

        monitor?.detach()
        if let child = monitor?.child {
            if child.signalIfRunning(SIGKILL) {
                let deadline = ContinuousClock.now + .milliseconds(40)
                while child.isRunning(), ContinuousClock.now < deadline { usleep(1_000) }
            }
        } else if let pid, ProcessTable.isProcessAlive(pid: pid, expectedStartTimeSec: startSec) {
            kill(pid, SIGKILL)
        }
    }
}
