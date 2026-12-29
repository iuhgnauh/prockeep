import Darwin
import Foundation

public enum PersistenceStore {
    private static let lock = NSRecursiveLock()

    public static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    public static func corruptBackupURL(for url: URL) -> URL {
        url.appendingPathExtension("corrupt")
    }

    public static func loadJSON<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        dateDecodingStrategy: JSONDecoder.DateDecodingStrategy = .deferredToDate,
        defaultValue: () -> T
    ) -> T {
        withLock {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return defaultValue()
            }
            do {
                let data = try Data(contentsOf: url)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = dateDecodingStrategy
                return try decoder.decode(T.self, from: data)
            } catch {
                preserveCorruptCopyLocked(from: url)
                return defaultValue()
            }
        }
    }

    public static func saveJSON<T: Encodable>(
        _ value: T,
        to url: URL,
        dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .deferredToDate
    ) throws {
        try withLock {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = dateEncodingStrategy
            let data = try encoder.encode(value)
            try data.write(to: url, options: .atomic)
            chmod(url.path, 0o600)
        }
    }

    @discardableResult
    public static func mutate<T: Codable>(
        _ type: T.Type,
        at url: URL,
        dateStrategy: (decode: JSONDecoder.DateDecodingStrategy, encode: JSONEncoder.DateEncodingStrategy) = (.deferredToDate, .deferredToDate),
        defaultValue: () -> T,
        transform: (inout T) throws -> Void
    ) throws -> T {
        try withLock {
            var current = loadJSON(type, from: url, dateDecodingStrategy: dateStrategy.decode, defaultValue: defaultValue)
            try transform(&current)
            try saveJSON(current, to: url, dateEncodingStrategy: dateStrategy.encode)
            return current
        }
    }

    private static func preserveCorruptCopyLocked(from url: URL) {
        let backupURL = corruptBackupURL(for: url)
        guard let raw = try? Data(contentsOf: url), !raw.isEmpty else { return }
        try? raw.write(to: backupURL, options: .atomic)
        chmod(backupURL.path, 0o600)
    }
}
