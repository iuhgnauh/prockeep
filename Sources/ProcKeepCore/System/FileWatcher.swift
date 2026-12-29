import Foundation

public final class FileWatcher: @unchecked Sendable {
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private let url: URL
    private let debounceInterval: TimeInterval
    private let onEvent: @Sendable () -> Void
    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).FileWatcher", qos: .utility)
    private let lock = NSLock()

    private var parentSource: DispatchSourceFileSystemObject?
    private var parentFileDescriptor: CInt = -1
    private var fileSource: DispatchSourceFileSystemObject?
    private var fileDescriptor: CInt = -1
    private var fileIdentity: FileIdentity?
    private var fileWatchID = 0
    private var watchesDirectory = false
    private var pendingWorkItem: DispatchWorkItem?
    private var generation = 0
    private var eventToken = 0

    public init(
        url: URL,
        debounceInterval: TimeInterval = 1.0,
        onEvent: @escaping @Sendable () -> Void
    ) {
        self.url = url
        self.debounceInterval = debounceInterval
        self.onEvent = onEvent
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }

        stopLocked()
        generation += 1
        let sourceGeneration = generation

        var info = stat()
        watchesDirectory = stat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
        if !watchesDirectory {
            armParentSourceLocked(generation: sourceGeneration)
        }
        armFileSourceLocked(generation: sourceGeneration)
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        generation += 1
        eventToken += 1
        fileWatchID += 1
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        fileIdentity = nil
        watchesDirectory = false

        let currentParentSource = parentSource
        parentSource = nil
        let currentParentFD = parentFileDescriptor
        parentFileDescriptor = -1
        if let currentParentSource {
            currentParentSource.cancel()
        } else if currentParentFD >= 0 {
            close(currentParentFD)
        }

        let currentFileSource = fileSource
        fileSource = nil
        let currentFileFD = fileDescriptor
        fileDescriptor = -1
        if let currentFileSource {
            currentFileSource.cancel()
        } else if currentFileFD >= 0 {
            close(currentFileFD)
        }
    }

    private func armParentSourceLocked(generation: Int) {
        let parentURL = url.deletingLastPathComponent()
        let fd = open(parentURL.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .link, .rename, .delete],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            self?.parentDirectoryChanged(generation: generation)
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        parentFileDescriptor = fd
        parentSource = src
    }

    private func armFileSourceLocked(generation: Int) {
        fileWatchID += 1
        let watchID = fileWatchID

        let oldSource = fileSource
        fileSource = nil
        let oldFD = fileDescriptor
        fileDescriptor = -1
        if let oldSource {
            oldSource.cancel()
        } else if oldFD >= 0 {
            close(oldFD)
        }

        fileIdentity = Self.identity(at: url)
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }

        var info = stat()
        if fstat(fd, &info) == 0 {
            fileIdentity = FileIdentity(info)
        }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .link, .rename, .delete],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            self?.fileChanged(generation: generation, watchID: watchID)
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        fileDescriptor = fd
        fileSource = src
    }

    private func parentDirectoryChanged(generation: Int) {
        lock.lock()
        guard self.generation == generation, !watchesDirectory else {
            lock.unlock()
            return
        }
        let targetChanged = refreshFileSourceLocked(generation: generation)
        lock.unlock()

        if targetChanged {
            scheduleDebouncedEvent(generation: generation)
        }
    }

    private func fileChanged(generation: Int, watchID: Int) {
        lock.lock()
        guard self.generation == generation, fileWatchID == watchID else {
            lock.unlock()
            return
        }
        if !watchesDirectory {
            refreshFileSourceLocked(generation: generation)
        }
        lock.unlock()

        scheduleDebouncedEvent(generation: generation)
    }

    @discardableResult
    private func refreshFileSourceLocked(generation: Int) -> Bool {
        guard Self.identity(at: url) != fileIdentity else { return false }
        armFileSourceLocked(generation: generation)
        return true
    }

    private static func identity(at url: URL) -> FileIdentity? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileIdentity(info)
    }

    private func scheduleDebouncedEvent(generation: Int) {
        lock.lock()
        guard self.generation == generation else {
            lock.unlock()
            return
        }

        pendingWorkItem?.cancel()
        eventToken += 1
        let token = eventToken
        let item = DispatchWorkItem { [weak self] in
            self?.fire(generation: generation, token: token)
        }
        pendingWorkItem = item
        lock.unlock()

        queue.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    private func fire(generation: Int, token: Int) {
        lock.lock()
        guard self.generation == generation, eventToken == token else {
            lock.unlock()
            return
        }
        pendingWorkItem = nil
        lock.unlock()

        onEvent()
    }

    deinit {
        stop()
    }
}
