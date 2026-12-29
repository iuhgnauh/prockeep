import Darwin
import Foundation

/// Serializes pipe reads, file writes, rotation, reads, and clears for one service.
/// Reading one bounded chunk per dispatch event preserves pipe backpressure.
final class ServiceLogSink: @unchecked Sendable {
    private static let readChunkSize = 16 * 1024

    private final class ActiveInput: @unchecked Sendable {
        let readHandle: FileHandle
        let source: DispatchSourceRead

        init(readHandle: FileHandle, source: DispatchSourceRead) {
            self.readHandle = readHandle
            self.source = source
        }
    }

    private let logURL: URL
    private let rotatedURL: URL
    private let maxLogFileBytes: Int64
    private let queue: DispatchQueue

    private var output: FileHandle?
    private var currentSize: Int64 = 0
    private var activeInput: ActiveInput?
    private var pendingReadHandles: [FileHandle] = []

    init(logURL: URL, maxLogFileBytes: Int64) throws {
        self.logURL = logURL
        self.rotatedURL = logURL.appendingPathExtension("1")
        self.maxLogFileBytes = maxLogFileBytes
        self.queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).ServiceLogSink.\(logURL.lastPathComponent)", qos: .utility)

        currentSize = Self.fileSize(at: logURL)
        if currentSize >= maxLogFileBytes {
            try Self.rotate(logURL: logURL, rotatedURL: rotatedURL)
        }
        try openOutput()
    }

    static func makePipe() throws -> Pipe {
        let pipe = Pipe()
        do {
            for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] {
                let fd = handle.fileDescriptor
                let flags = fcntl(fd, F_GETFD)
                guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return pipe
        } catch {
            pipe.fileHandleForReading.closeFile()
            pipe.fileHandleForWriting.closeFile()
            throw error
        }
    }

    deinit {
        activeInput?.source.cancel()
        for handle in pendingReadHandles {
            handle.closeFile()
        }
    }

    /// Adds a new process generation. Inputs are activated one at a time so an
    /// older generation drains to EOF before a restarted process is read.
    func attach(readHandle: FileHandle) {
        queue.async {
            self.pendingReadHandles.append(readHandle)
            self.startNextInputIfNeeded()
        }
    }

    func read(lines: Int) -> String {
        guard lines > 0 else { return "" }
        return queue.sync {
            guard let data = try? Data(contentsOf: logURL), !data.isEmpty else { return "" }
            let content = String(decoding: data, as: UTF8.self)
            let split = content.components(separatedBy: .newlines)
            if split.count <= lines { return content }
            return split.suffix(lines).joined(separator: "\n")
        }
    }

    func clear() throws {
        try queue.sync {
            if let output {
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
                currentSize = 0
            } else if FileManager.default.fileExists(atPath: logURL.path) {
                let fd = Darwin.open(logURL.path, O_WRONLY | O_TRUNC)
                guard fd >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                close(fd)
                currentSize = 0
            }
            if FileManager.default.fileExists(atPath: rotatedURL.path) {
                try? FileManager.default.removeItem(at: rotatedURL)
            }
        }
    }

    private func startNextInputIfNeeded() {
        guard activeInput == nil, !pendingReadHandles.isEmpty else { return }
        let needsRotate = currentSize >= maxLogFileBytes
        if needsRotate || output == nil {
            rotateAndReopenOutput(rotate: needsRotate)
        }

        let readHandle = pendingReadHandles.removeFirst()
        let fd = readHandle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let input = ActiveInput(readHandle: readHandle, source: source)
        activeInput = input
        source.setEventHandler { [weak self, weak input] in
            guard let self, let input else { return }
            self.readChunk(for: input)
        }
        source.setCancelHandler {
            try? readHandle.close()
        }
        source.activate()
    }

    private func readChunk(for input: ActiveInput) {
        guard activeInput === input else { return }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.readChunkSize)
        defer { buffer.deallocate() }
        let count = Darwin.read(input.readHandle.fileDescriptor, buffer, Self.readChunkSize)
        if count > 0 {
            writeChunk(Data(bytes: buffer, count: count))
        } else if count == 0 {
            finish(input)
        } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
            finish(input)
        }
    }

    private func finish(_ input: ActiveInput) {
        guard activeInput === input else { return }
        activeInput = nil
        input.source.cancel()
        startNextInputIfNeeded()
    }

    private func writeChunk(_ data: Data) {
        // Rotate before the chunk, while the only file descriptor belongs to
        // this sink. The child holds pipe descriptors, never this file's inode.
        let needsRotate = currentSize >= maxLogFileBytes
            || (currentSize > 0 && currentSize + Int64(data.count) > maxLogFileBytes)
        if needsRotate || output == nil {
            rotateAndReopenOutput(rotate: needsRotate)
        }
        guard let output else { return }
        do {
            try output.write(contentsOf: data)
            currentSize += Int64(data.count)
        } catch {
            // Logging must not terminate the supervised service. A later chunk
            // retries opening the output if the descriptor has become unusable.
            try? output.close()
            self.output = nil
        }
    }

    private func rotateAndReopenOutput(rotate: Bool) {
        if let output {
            try? output.close()
            self.output = nil
        }
        do {
            if rotate {
                try Self.rotate(logURL: logURL, rotatedURL: rotatedURL)
            }
            try openOutput()
        } catch {
            // Keep the service alive and retry on the next chunk. If rotation
            // itself failed, reopening the current file avoids dropping output.
            try? openOutput()
        }
    }

    private func openOutput() throws {
        let fd = Darwin.open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let size = lseek(fd, 0, SEEK_END)
        guard size >= 0 else {
            let errorNumber = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errorNumber) ?? .EIO)
        }
        currentSize = Int64(size)
        output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return 0 }
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func rotate(logURL: URL, rotatedURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rotatedURL.path) {
            try fm.removeItem(at: rotatedURL)
        }
        if fm.fileExists(atPath: logURL.path) {
            try fm.moveItem(at: logURL, to: rotatedURL)
        }
    }
}
