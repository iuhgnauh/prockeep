import Darwin
import Foundation

struct ProcessExitMonitor {
    let source: DispatchSourceProcess
    let child: SupervisedChild?

    func detach() {
        // A live child still needs its exit handler even after its service stops owning it.
        if child?.isRunning() != true { source.cancel() }
    }
}

/// Owns waitpid and signaling for one process created by this supervisor. The PID
/// cannot be reused until reaped, and no caller signals it once that has happened.
final class SupervisedChild: @unchecked Sendable {
    private let pid: pid_t
    private let lock = NSLock()
    private var waiting = true
    private var exitCode: Int32?

    init(pid: pid_t) { self.pid = pid }

    func reap() -> Int32? {
        lock.withLock {
            reapLocked()
            return exitCode
        }
    }

    func isRunning() -> Bool {
        lock.withLock {
            reapLocked()
            return waiting
        }
    }

    func signalIfRunning(_ signal: Int32) -> Bool {
        lock.withLock {
            reapLocked()
            return waiting && kill(pid, signal) == 0
        }
    }

    private func reapLocked() {
        guard waiting else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
        if result == pid {
            waiting = false
            exitCode = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        } else if result == -1 && errno == ECHILD {
            waiting = false
        }
    }
}
