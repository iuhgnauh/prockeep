import Darwin
import Foundation

public protocol ClamshellWatchdogControlling: Sendable {
    var activePID: Int32? { get }
    func start() -> Int32?
    func stop()
}

public final class PipeClamshellWatchdog: ClamshellWatchdogControlling, @unchecked Sendable {
    private let lock = NSLock()
    private let onEOFCommand: String
    private var pid: Int32?
    private var writeFD: Int32 = -1

    public init(onEOFCommand: String = "exec /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0") {
        self.onEOFCommand = onEOFCommand
    }

    public var activePID: Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let pid, ProcessTable.isProcessAlive(pid: pid) else {
            return nil
        }
        return pid
    }

    @discardableResult
    public func start() -> Int32? {
        lock.lock()
        defer { lock.unlock() }

        if let existing = pid, ProcessTable.isProcessAlive(pid: existing), writeFD >= 0 {
            return existing
        }
        stopLocked()

        var pipeFds: [Int32] = [-1, -1]
        guard pipe(&pipeFds) == 0 else { return nil }
        let readFD = pipeFds[0]
        let parentWriteFD = pipeFds[1]
        defer { close(readFD) }
        var started = false
        defer { if !started { close(parentWriteFD) } }
        guard fcntl(parentWriteFD, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(parentWriteFD, F_SETNOSIGPIPE, 1) != -1 else { return nil }

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if readFD != STDIN_FILENO {
            guard posix_spawn_file_actions_adddup2(&fileActions, readFD, STDIN_FILENO) == 0,
                  posix_spawn_file_actions_addclose(&fileActions, readFD) == 0 else { return nil }
        }
        guard posix_spawn_file_actions_addclose(&fileActions, parentWriteFD) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }

        var attrs: posix_spawnattr_t?
        guard posix_spawnattr_init(&attrs) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID)) == 0 else { return nil }

        let script = "IFS= read -r cmd; if [ \"$cmd\" = \"cancel\" ]; then exit 0; fi; \(onEOFCommand)"
        let fullArgs = ["/bin/sh", "-c", script]
        var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgs.map { strdup($0) }
        cArgs.append(nil)
        defer { for ptr in cArgs where ptr != nil { free(ptr) } }

        let envStrings = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer { for ptr in cEnv where ptr != nil { free(ptr) } }

        var childPID: pid_t = 0
        let ret = posix_spawn(&childPID, "/bin/sh", &fileActions, &attrs, cArgs, cEnv)
        guard ret == 0 else { return nil }

        started = true
        pid = childPID
        writeFD = parentWriteFD
        return childPID
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        let fd = writeFD
        let childPID = pid
        writeFD = -1
        pid = nil

        if fd >= 0 {
            let cancelBytes = Array("cancel\n".utf8)
            _ = cancelBytes.withUnsafeBytes { raw in
                write(fd, raw.baseAddress, raw.count)
            }
            close(fd)
        }

        guard let childPID, childPID > 0 else { return }
        var statLoc: Int32 = 0
        for _ in 0..<25 {
            let waited = waitpid(childPID, &statLoc, WNOHANG)
            if waited == childPID || (waited == -1 && errno == ECHILD) {
                return
            }
            usleep(2_000)
        }
        kill(childPID, SIGTERM)
        for _ in 0..<20 {
            let waited = waitpid(childPID, &statLoc, WNOHANG)
            if waited == childPID || (waited == -1 && errno == ECHILD) {
                return
            }
            usleep(2_000)
        }
        kill(childPID, SIGKILL)
        _ = waitpid(childPID, &statLoc, 0)
    }

    deinit {
        stop()
    }
}
