import Darwin
import Foundation

public struct ProcessEntry: Sendable, Equatable {
    public let pid: Int32
    public let ppid: Int32
    public let startTimeSec: Int64
    public let startTimeUsec: Int32
    public let isZombie: Bool
    public let command: String
    public let executablePath: String?

    public init(
        pid: Int32,
        ppid: Int32,
        startTimeSec: Int64,
        startTimeUsec: Int32,
        isZombie: Bool,
        command: String,
        executablePath: String? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.startTimeSec = startTimeSec
        self.startTimeUsec = startTimeUsec
        self.isZombie = isZombie
        self.command = command
        self.executablePath = executablePath
    }
}

public enum ProcessTable: Sendable {
    public static func getProcessInfo(pid: Int32) -> ProcessEntry? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride

        let ret = sysctl(&mib, 4, &kp, &size, nil, 0)
        guard ret == 0, size >= MemoryLayout<kinfo_proc>.size, kp.kp_proc.p_pid == pid else {
            return nil
        }

        let isZombie = (Int32(kp.kp_proc.p_stat) == SZOMB)
        let comm: String = withUnsafeBytes(of: kp.kp_proc.p_comm) { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            return String(cString: ptr)
        }

        let execPath = getExecutablePath(pid: pid)

        return ProcessEntry(
            pid: kp.kp_proc.p_pid,
            ppid: kp.kp_eproc.e_ppid,
            startTimeSec: Int64(kp.kp_proc.p_starttime.tv_sec),
            startTimeUsec: Int32(kp.kp_proc.p_starttime.tv_usec),
            isZombie: isZombie,
            command: comm,
            executablePath: execPath
        )
    }

    public static func getExecutablePath(pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }

        var buf = [CChar](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size >= MemoryLayout<Int32>.size else {
            return nil
        }

        return buf.withUnsafeBufferPointer { ptr -> String? in
            guard let base = ptr.baseAddress else { return nil }
            let pathPtr = base.advanced(by: MemoryLayout<Int32>.size)
            return String(cString: pathPtr)
        }
    }

    public static func isProcessAlive(pid: Int32, expectedStartTimeSec: Int64? = nil) -> Bool {
        guard pid > 0 else { return false }
        guard let info = getProcessInfo(pid: pid) else {
            return false
        }
        if info.isZombie {
            return false
        }
        if let expected = expectedStartTimeSec, expected > 0 {
            return info.startTimeSec == expected
        }
        return true
    }

    public static func isPortListening(port: Int) -> Bool {
        guard port > 0 && port <= 65535 else { return false }

        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let connectRet = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }

        if connectRet == 0 {
            return true
        }

        if errno == EINPROGRESS {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let pollRet = poll(&pfd, 1, 50)
            if pollRet > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                var err: Int32 = 0
                var errLen = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &errLen)
                return err == 0
            }
        }

        return false
    }

    public struct ListeningPortOwner: Sendable, Equatable {
        public let pid: Int32
        public let processName: String

        public init(pid: Int32, processName: String) {
            self.pid = pid
            self.processName = processName
        }
    }

    public static func listeningProcess(onPort port: Int) -> ListeningPortOwner? {
        guard isPortListening(port: port) else { return nil }
        let res = runSync(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-F", "pc", "-iTCP:\(port)", "-sTCP:LISTEN"],
            captureOutput: true
        )
        guard res.exitStatus == 0 else { return nil }
        let output = String(decoding: res.output, as: UTF8.self)
        var pid: Int32?
        var name = ""
        for line in output.split(separator: "\n") {
            if line.hasPrefix("p"), pid == nil, let parsed = Int32(line.dropFirst()) {
                pid = parsed
            } else if line.hasPrefix("c"), name.isEmpty {
                name = String(line.dropFirst())
            }
        }
        guard let foundPID = pid else { return nil }
        let resolvedName = name.isEmpty ? "PID \(foundPID)" : name
        return ListeningPortOwner(pid: foundPID, processName: resolvedName)
    }

    @discardableResult
    public static func terminateProcess(pid: Int32, port: Int? = nil, timeoutSeconds: TimeInterval = 2.5) async -> Bool {
        guard pid > 0, isProcessAlive(pid: pid) else { return true }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let alive = isProcessAlive(pid: pid)
            let portBusy = port.map { isPortListening(port: $0) } ?? false
            if !alive && !portBusy {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return !isProcessAlive(pid: pid) && !(port.map { isPortListening(port: $0) } ?? false)
    }

    @discardableResult
    public static func runSync(
        executable: String,
        arguments: [String] = [],
        extraEnvironment: [String: String] = [:],
        captureOutput: Bool = false,
        mergeStderr: Bool = false,
        workingDirectory: String? = nil
    ) -> (exitStatus: Int32, output: Data) {
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        if let workingDirectory, !workingDirectory.isEmpty {
            posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)
        }

        var pipeFds: [Int32] = [-1, -1]
        if captureOutput {
            guard pipe(&pipeFds) == 0 else {
                return (-1, Data())
            }
            posix_spawn_file_actions_addclose(&fileActions, pipeFds[0])
            posix_spawn_file_actions_adddup2(&fileActions, pipeFds[1], STDOUT_FILENO)
            if mergeStderr {
                posix_spawn_file_actions_adddup2(&fileActions, pipeFds[1], STDERR_FILENO)
            } else {
                posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
            }
            posix_spawn_file_actions_addclose(&fileActions, pipeFds[1])
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }

        let fullArgs = [executable] + arguments
        var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgs.map { strdup($0) }
        cArgs.append(nil)
        defer { for ptr in cArgs where ptr != nil { free(ptr) } }

        var envMap = ProcessInfo.processInfo.environment
        for (k, v) in extraEnvironment {
            envMap[k] = v
        }
        let envStrings = envMap.map { "\($0.key)=\($0.value)" }
        var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnv.append(nil)
        defer { for ptr in cEnv where ptr != nil { free(ptr) } }

        var pid: pid_t = 0
        let spawnRet = posix_spawn(&pid, executable, &fileActions, nil, cArgs, cEnv)
        if spawnRet != 0 {
            if captureOutput {
                close(pipeFds[0])
                close(pipeFds[1])
            }
            return (-1, Data())
        }

        var output = Data()
        if captureOutput {
            close(pipeFds[1])
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(pipeFds[0], &buffer, buffer.count)
                if n > 0 {
                    output.append(buffer, count: n)
                } else if n == -1 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(pipeFds[0])
        }

        var statLoc: Int32 = 0
        while waitpid(pid, &statLoc, 0) == -1 && errno == EINTR {}

        let exitStatus: Int32
        if (statLoc & 0x7f) == 0 {
            exitStatus = (statLoc >> 8) & 0xff
        } else {
            exitStatus = 128 + (statLoc & 0x7f)
        }
        return (exitStatus, output)
    }
}
