import Darwin
import Foundation

public enum RPCClientError: Error, LocalizedError, Sendable {
    case appNotRunning(socketPath: String)
    case connectionFailed(String)
    case requestOutcomeUnknown(String)
    case invalidResponse
    case rpcError(RPCError)
    case timeout

    /// True only when the connection failed before the request was sent and
    /// the failure proves the app is not there: the socket file is missing, or
    /// nothing is listening on it (ECONNREFUSED / ENOENT). Only this case may be
    /// resolved by launching the app or by dispatching the request offline.
    /// Other connection failures (EACCES, ENAMETOOLONG, ENOTDIR, socket() errors)
    /// are configuration problems and must be reported instead of swallowed.
    public var serviceUnavailable: Bool {
        if case .appNotRunning = self { return true }
        return false
    }

    /// True only when the request may have reached the server. Callers must not
    /// replay or fall back to a local write in that case.
    public var requestWasSent: Bool {
        switch self {
        case .requestOutcomeUnknown, .invalidResponse, .rpcError, .timeout:
            return true
        case .appNotRunning, .connectionFailed:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .appNotRunning(let path):
            return "ProcKeep app is not running (no listening socket at \(path))"
        case .connectionFailed(let reason):
            return "RPC connection failed before the request was sent: \(reason)"
        case .requestOutcomeUnknown(let reason):
            return "RPC request was sent but its outcome is unknown: \(reason)"
        case .invalidResponse:
            return "Invalid RPC response from ProcKeep app"
        case .rpcError(let err):
            return "RPC Error [\(err.code)]: \(err.message)"
        case .timeout:
            return "RPC request timed out after it was sent"
        }
    }
}

public final class RPCClient: Sendable {
    public let socketURL: URL

    public init(socketURL: URL = XDGPaths.shared.rpcSocketURL) {
        self.socketURL = socketURL
    }

    /// Probes by actually connecting. A leftover socket file without a listener is not reachable.
    public func isServerReachable() -> Bool {
        guard let fd = try? openConnection(timeout: 0.5) else { return false }
        close(fd)
        return true
    }

    public func send(
        method: String,
        params: [String: AnyCodable]? = nil,
        timeout: TimeInterval = 5.0
    ) throws -> RPCResponse {
        let req = RPCRequest(method: method, params: params)
        var reqData = try JSONEncoder().encode(req)
        reqData.append(0x0A)

        let fd = try openConnection(timeout: timeout)
        defer { close(fd) }

        var sentBytes = 0
        do {
            try reqData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, base.advanced(by: offset), raw.count - offset)
                    if n > 0 {
                        offset += n
                        sentBytes += n
                    } else if n == -1 && errno == EINTR {
                        continue
                    } else {
                        let reason = String(cString: strerror(errno))
                        if sentBytes == 0 {
                            throw RPCClientError.connectionFailed("Write error before any request bytes: \(reason)")
                        }
                        throw RPCClientError.requestOutcomeUnknown("Write error after \(sentBytes) request bytes: \(reason)")
                    }
                }
            }
        } catch let error as RPCClientError {
            throw error
        } catch {
            throw RPCClientError.requestOutcomeUnknown(error.localizedDescription)
        }

        var respData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                respData.append(buffer, count: n)
                if buffer[..<n].contains(0x0A) {
                    break
                }
            } else if n == -1 && errno == EINTR {
                continue
            } else if n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                throw RPCClientError.timeout
            } else if n == 0 {
                throw RPCClientError.requestOutcomeUnknown("Connection closed before a complete response")
            } else {
                throw RPCClientError.requestOutcomeUnknown(
                    "Read error after the request was sent: \(String(cString: strerror(errno)))"
                )
            }
        }

        if let newlineIdx = respData.firstIndex(of: 0x0A) {
            respData = respData[..<newlineIdx]
        }
        guard !respData.isEmpty else {
            throw RPCClientError.requestOutcomeUnknown("Empty response after the request was sent")
        }

        do {
            return try JSONDecoder().decode(RPCResponse.self, from: respData)
        } catch {
            throw RPCClientError.invalidResponse
        }
    }

    private func openConnection(timeout: TimeInterval) throws -> CInt {
        let socketPath = socketURL.path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8CString)
        // Check the UNIX socket limit first: an over-long path is a configuration
        // error even when lstat would report ENOENT for the missing file.
        guard pathBytes.count <= maxLen else {
            throw RPCClientError.connectionFailed("Socket path too long")
        }
        // lstat distinguishes "socket does not exist" (safe to launch the app and
        // retry) from permission or path errors, which must surface instead of
        // being treated as a missing app.
        var fileInfo = stat()
        let statResult = socketPath.withCString { lstat($0, &fileInfo) }
        if statResult != 0 {
            let err = errno
            if err == ENOENT {
                throw RPCClientError.appNotRunning(socketPath: socketPath)
            }
            throw RPCClientError.connectionFailed(
                "Cannot inspect socket path (errno \(err)): \(String(cString: strerror(err)))"
            )
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw RPCClientError.connectionFailed("Failed to create socket")
        }

        var tv = timeval(
            tv_sec: Int(timeout),
            tv_usec: Int32((timeout.truncatingRemainder(dividingBy: 1.0)) * 1_000_000)
        )
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (idx, byte) in pathBytes.enumerated() {
                raw[idx] = UInt8(bitPattern: byte)
            }
        }

        let connectRet = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRet != 0 {
            let err = errno
            close(fd)
            if err == ECONNREFUSED || err == ENOENT {
                throw RPCClientError.appNotRunning(socketPath: socketPath)
            }
            throw RPCClientError.connectionFailed(String(cString: strerror(err)))
        }
        return fd
    }
}
