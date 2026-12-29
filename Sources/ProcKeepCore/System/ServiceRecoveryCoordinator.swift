import Foundation

public final class ServiceRecoveryCoordinator: @unchecked Sendable {
    public struct Policy: Sendable, Equatable {
        public var maxAttempts: Int
        public var backoff: [TimeInterval]
        public var stableUptime: TimeInterval

        public init(
            maxAttempts: Int = 5,
            backoff: [TimeInterval] = [1, 2, 4, 8, 16, 30],
            stableUptime: TimeInterval = 60
        ) {
            self.maxAttempts = max(1, maxAttempts)
            self.backoff = backoff.isEmpty ? [1] : backoff.map { max(0, $0) }
            self.stableUptime = max(0.01, stableUptime)
        }
    }

    private enum RestartDecision {
        case abandon
        case start
    }

    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).ServiceRecovery", qos: .utility)
    private let policy: Policy
    private var supervisor: ProcessSupervisor?
    private var daemonProvider: (@Sendable (String) -> DaemonSpec?)?
    private var startService: (@Sendable (String, UInt64) async throws -> Void)?
    private var retryTasks: [String: Task<Void, Never>] = [:]
    private var stableTasks: [String: Task<Void, Never>] = [:]
    private var attempts: [String: Int] = [:]
    /// Newest lifecycle generation observed for each service. Notifications and
    /// exit callbacks from older generations are discarded: with identical
    /// errors across two generations a stale notification would otherwise be
    /// indistinguishable from the current failure and could cancel its retry.
    private var latestGeneration: [String: UInt64] = [:]
    /// Token of the retry task currently authorized to start the service. An
    /// attemptRestart that lost its token must not write back any state.
    private var retryTokens: [String: UInt64] = [:]
    private var retryTokenSequence: UInt64 = 0
    private var callbacksRegistered = false
    private var isRunning = false

    public init(policy: Policy = Policy()) {
        self.policy = policy
    }

    public func start(
        supervisor: ProcessSupervisor,
        daemonProvider: @escaping @Sendable (String) -> DaemonSpec?,
        startService: @escaping @Sendable (String, UInt64) async throws -> Void
    ) {
        let action = queue.sync { () -> (started: Bool, registerCallbacks: Bool) in
            guard !isRunning else { return (false, false) }
            isRunning = true
            self.supervisor = supervisor
            self.daemonProvider = daemonProvider
            self.startService = startService
            let register = !callbacksRegistered
            callbacksRegistered = true
            return (true, register)
        }
        guard action.started, action.registerCallbacks else { return }

        supervisor.onStateChange { [weak self] id, generation, state, origin in
            self?.handle(id: id, generation: generation, state: state, origin: origin)
        }
        supervisor.onUnexpectedExit { [weak self] id, generation, error in
            self?.handleUnexpectedExit(id: id, generation: generation, error: error)
        }
    }

    public func stop() {
        queue.sync {
            isRunning = false
            for task in retryTasks.values { task.cancel() }
            for task in stableTasks.values { task.cancel() }
            retryTasks.removeAll()
            stableTasks.removeAll()
            attempts.removeAll()
            latestGeneration.removeAll()
            retryTokens.removeAll()
            supervisor = nil
            daemonProvider = nil
            startService = nil
        }
    }

    private func handle(
        id: String,
        generation: UInt64,
        state: RuntimeState,
        origin: ServiceStartOrigin?
    ) {
        queue.async { [weak self] in
            self?.handleLocked(id: id, generation: generation, state: state, origin: origin)
        }
    }

    private func handleLocked(
        id: String,
        generation: UInt64,
        state: RuntimeState,
        origin: ServiceStartOrigin?
    ) {
        guard isRunning else { return }
        // State notifications can be queued behind a retry's daemon lookup.
        // Anything older than the newest generation observed for this service
        // is stale and must not cancel the new generation's retry bookkeeping.
        if generation < (latestGeneration[id] ?? 0) { return }
        latestGeneration[id] = generation

        switch state {
        case .running:
            cancelRetry(id)
            scheduleStableReset(id: id, generation: generation)

        case .starting:
            cancelStableReset(id)
            // A user start supersedes any pending automatic retry. A recovery
            // start is the retry's own start and keeps both the attempt count
            // and the task token so the catch path can continue the cadence.
            if case .recovery = origin {
                break
            }
            cancelRetry(id)
            attempts.removeValue(forKey: id)

        case .failed(let error):
            cancelStableReset(id)
            // A crashed process also delivers an exit notification, but a
            // failed start has none. Scheduling from the state change keeps
            // both paths working; the atomic .failed -> .backoff transition
            // makes the duplicate trigger a no-op.
            scheduleRetryLocked(id: id, generation: generation, error: error)

        case .stopping, .stopped:
            cancelRetry(id)
            cancelStableReset(id)
            attempts.removeValue(forKey: id)

        case .backoff:
            break
        }
    }

    private func handleUnexpectedExit(id: String, generation: UInt64, error: ServiceError) {
        queue.async { [weak self] in
            self?.scheduleRetryLocked(id: id, generation: generation, error: error)
        }
    }

    private func scheduleRetryLocked(id: String, generation: UInt64, error: ServiceError) {
        guard isRunning else { return }
        // A late notification for an older generation must never steal the
        // newest generation's failure, even when both errors compare equal.
        guard latestGeneration[id] == generation else { return }
        guard let supervisor else { return }
        guard let daemon = daemonProvider?(id), daemon.restartPolicy == .onFailure else {
            attempts.removeValue(forKey: id)
            return
        }
        guard supervisor.userExplicitlyStoppedTime(for: id) == nil else { return }

        let nextAttempt = (attempts[id] ?? 0) + 1
        // Do not touch attempts here: a duplicate trigger (state change plus
        // exit notification) must not invalidate the retry task that is already
        // scheduled for this generation. attempts only advances when the
        // .failed -> .backoff transition actually commits.
        guard nextAttempt <= policy.maxAttempts else { return }

        let delay = policy.backoff[min(nextAttempt - 1, policy.backoff.count - 1)]
        let nextRetryAt = Date().addingTimeInterval(delay)
        let applied = supervisor.transitionState(
            for: id,
            expectedGeneration: generation,
            if: { state in
                if case .failed = state { return true }
                return false
            },
            to: .backoff(
                attempt: nextAttempt,
                nextRetryAt: nextRetryAt,
                lastExitStatus: error.exitStatus,
                lastLogLine: error.lastLogLine
            )
        )
        guard applied else { return }
        attempts[id] = nextAttempt

        cancelRetry(id)
        let token = nextRetryToken()
        retryTokens[id] = token
        retryTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.attemptRestart(id: id, attempt: nextAttempt, generation: generation, token: token)
        }
    }

    private func attemptRestart(id: String, attempt: Int, generation: UInt64, token: UInt64) async {
        let decision = queue.sync { () -> RestartDecision in
            guard isRunning,
                  attempts[id] == attempt,
                  retryTokens[id] == token,
                  latestGeneration[id] == generation,
                  let supervisor,
                  supervisor.userExplicitlyStoppedTime(for: id) == nil,
                  case .backoff(_, _, let lastExitStatus, let lastLogLine) = supervisor.state(for: id) else {
                return .abandon
            }

            guard let daemon = daemonProvider?(id) else {
                // The daemon was removed while it was backing off. Only a
                // generation that still owns the backoff may be stopped.
                _ = supervisor.transitionState(
                    for: id,
                    expectedGeneration: generation,
                    if: { state in
                        if case .running = state { return false }
                        return true
                    },
                    to: .stopped
                )
                clearRetryBookkeeping(id: id)
                return .abandon
            }
            guard daemon.restartPolicy == .onFailure else {
                _ = supervisor.transitionState(
                    for: id,
                    expectedGeneration: generation,
                    if: { state in
                        if case .backoff = state { return true }
                        return false
                    },
                    to: .failed(
                        ServiceError(
                            exitStatus: lastExitStatus,
                            message: "Automatic restart disabled",
                            lastLogLine: lastLogLine
                        )
                    )
                )
                clearRetryBookkeeping(id: id)
                return .abandon
            }
            return .start
        }
        guard decision == .start, let startService else { return }

        do {
            try await startService(id, generation)
        } catch {
            handleAttemptRestartFailure(
                id: id,
                attempt: attempt,
                generation: generation,
                token: token,
                error: error
            )
        }
    }

    private func handleAttemptRestartFailure(
        id: String,
        attempt: Int,
        generation: UInt64,
        token: UInt64,
        error: Error
    ) {
        queue.sync {
            guard isRunning,
                  attempts[id] == attempt,
                  retryTokens[id] == token,
                  let supervisor else {
                return
            }
            switch error {
            case ProcessSupervisorError.staleRecovery,
                 ProcessSupervisorError.alreadyRunning,
                 ProcessSupervisorError.explicitlyStopped:
                // A newer generation owns the service. Leave its state and
                // retry task untouched.
                return
            default:
                break
            }
            // Some start failures are reported to the caller before the
            // supervisor publishes anything (for example a missing spec). Turn
            // the still-current backoff into a failed state so the retry loop
            // keeps its cadence instead of hanging in .backoff.
            let serviceError = ServiceError(exitStatus: -1, message: error.localizedDescription)
            let applied = supervisor.transitionState(
                for: id,
                expectedGeneration: generation,
                if: { state in
                    if case .backoff = state { return true }
                    return false
                },
                to: .failed(serviceError)
            )
            guard applied else { return }
            scheduleRetryLocked(id: id, generation: generation, error: serviceError)
        }
    }

    // MARK: - Test seams

    /// Test-only synchronous delivery of a generation-tagged state
    /// notification. Production forwards these through queue.async.
    func handleStateForTesting(
        id: String,
        generation: UInt64,
        state: RuntimeState,
        origin: ServiceStartOrigin?
    ) {
        queue.sync {
            handleLocked(id: id, generation: generation, state: state, origin: origin)
        }
    }

    /// Test-only synchronous delivery of a generation-tagged exit callback.
    func handleUnexpectedExitForTesting(id: String, generation: UInt64, error: ServiceError) {
        queue.sync {
            scheduleRetryLocked(id: id, generation: generation, error: error)
        }
    }

    /// Test-only synchronous replay of a stable-reset timer body, so a reset
    /// that woke for an older generation can be applied after a newer
    /// generation took over the service.
    func applyStableResetForTesting(id: String, generation: UInt64) {
        queue.sync {
            applyStableReset(id: id, generation: generation)
        }
    }

    private func scheduleStableReset(id: String, generation: UInt64) {
        cancelStableReset(id)
        stableTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.policy.stableUptime ?? 60) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.queue.async {
                self.applyStableReset(id: id, generation: generation)
            }
        }
    }

    /// Runs on the coordinator queue. A reset task can wake just before its
    /// generation is superseded, so by the time this body runs a newer
    /// generation may already own the service. Applying the stale reset would
    /// erase the new generation's retry attempt count and drop its stable-reset
    /// task from the tracking map without cancelling it.
    private func applyStableReset(id: String, generation: UInt64) {
        guard isRunning, latestGeneration[id] == generation else { return }
        if case .running = supervisor?.state(for: id) {
            attempts.removeValue(forKey: id)
        }
        stableTasks.removeValue(forKey: id)
    }

    private func clearRetryBookkeeping(id: String) {
        retryTasks.removeValue(forKey: id)
        retryTokens.removeValue(forKey: id)
        attempts.removeValue(forKey: id)
    }

    private func nextRetryToken() -> UInt64 {
        retryTokenSequence &+= 1
        return retryTokenSequence
    }

    private func cancelRetry(_ id: String) {
        retryTasks.removeValue(forKey: id)?.cancel()
        retryTokens.removeValue(forKey: id)
    }

    private func cancelStableReset(_ id: String) {
        stableTasks.removeValue(forKey: id)?.cancel()
    }
}
