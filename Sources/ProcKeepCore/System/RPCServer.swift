import Darwin
import Foundation

public final class RPCServer: @unchecked Sendable {
    public let socketURL: URL
    private let handler: @Sendable (RPCRequest) async -> RPCResponse
    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).RPCServer", qos: .userInitiated, attributes: .concurrent)

    private var serverFD: CInt = -1
    private var acceptSource: DispatchSourceRead?
    private let lock = NSLock()

    public init(
        socketURL: URL = XDGPaths.shared.rpcSocketURL,
        handler: @escaping @Sendable (RPCRequest) async -> RPCResponse
    ) {
        self.socketURL = socketURL
        self.handler = handler
    }

    private static let ignoreSIGPIPE: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    public func start() throws {
        _ = Self.ignoreSIGPIPE
        lock.lock()
        defer { lock.unlock() }

        guard acceptSource == nil else { return }

        let dir = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: socketURL.path) {
            try? FileManager.default.removeItem(at: socketURL)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw RPCClientError.connectionFailed("Failed to create server socket: \(String(cString: strerror(errno)))")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketURL.path.utf8CString)
        guard pathBytes.count <= maxLen else {
            close(fd)
            throw RPCClientError.connectionFailed("Socket path exceeds UNIX limit")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (idx, byte) in pathBytes.enumerated() {
                raw[idx] = UInt8(bitPattern: byte)
            }
        }

        let bindRet = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRet == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw RPCClientError.connectionFailed("Bind failed: \(reason)")
        }

        chmod(socketURL.path, 0o600)

        guard listen(fd, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            throw RPCClientError.connectionFailed("Listen failed: \(reason)")
        }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(listenFD: fd)
        }
        source.setCancelHandler {
            close(fd)
        }

        self.serverFD = fd
        self.acceptSource = source
        source.resume()
    }

    public func stop() {
        lock.lock()
        let source = acceptSource
        acceptSource = nil
        serverFD = -1
        lock.unlock()

        source?.cancel()
        try? FileManager.default.removeItem(at: socketURL)
    }

    private func acceptPendingConnections(listenFD: CInt) {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR {
                    break
                }
                break
            }

            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            Task.detached(priority: .userInitiated) { [handler] in
                await Self.handleClient(clientFD, handler: handler)
            }
        }
    }

    private static func handleClient(_ fd: CInt, handler: @escaping @Sendable (RPCRequest) async -> RPCResponse) async {
        defer { close(fd) }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var requestData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                requestData.append(buffer, count: n)
                if buffer[..<n].contains(0x0A) || requestData.count > 1_048_576 {
                    break
                }
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }

        if let newlineIdx = requestData.firstIndex(of: 0x0A) {
            requestData = requestData[..<newlineIdx]
        }

        guard !requestData.isEmpty else {
            return
        }

        let response: RPCResponse
        do {
            let request = try JSONDecoder().decode(RPCRequest.self, from: requestData)
            response = await handler(request)
        } catch {
            response = RPCResponse(
                id: "",
                error: RPCError(code: RPCErrorCode.parseError, message: "Invalid JSON-RPC request: \(error.localizedDescription)")
            )
        }

        if var respData = try? JSONEncoder().encode(response) {
            respData.append(0x0A)
            respData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, base.advanced(by: offset), raw.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n == -1 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    deinit {
        stop()
    }
}
