import CryptoKit
import Darwin
import Foundation

enum LaunchAgentMutationLock {
    static let lock = NSRecursiveLock()
}

struct LaunchAgentIdentity: Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let digest: Data

    static func digest(of data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func read(_ url: URL) throws -> (identity: Self, plist: [String: Any]) {
        var before = stat()
        guard lstat(url.path, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        let data = try Data(contentsOf: url)
        var after = stat()
        guard lstat(url.path, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (Self(device: before.st_dev, inode: before.st_ino, digest: digest(of: data)), plist)
    }

    func matches(_ url: URL) -> Bool { (try? Self.read(url).identity) == self }

    static func matchesContent(_ url: URL, label: String, digest: Data) -> Bool {
        guard let (identity, plist) = try? read(url) else { return false }
        return identity.digest == digest && plist["Label"] as? String == label
    }

    static func launchdSourceMatches(
        _ url: URL, label: String, domain: String, runner: LaunchctlCommandRunner
    ) -> Bool {
        let target = "\(domain)/\(label)"
        let result = runner.run(["print", target])
        guard result.exitStatus == 0 else { return false }
        let lines = String(decoding: result.output, as: UTF8.self).split(whereSeparator: { $0.isNewline })
        guard let header = lines.first?.trimmingCharacters(in: .whitespaces), header == "\(target) = {" else {
            return false
        }
        for line in lines.dropFirst() {
            let field = line.trimmingCharacters(in: .whitespaces)
            if field == "}" || field.hasSuffix(" = {") { break }
            guard field.hasPrefix("path = ") else { continue }
            let path = String(field.dropFirst("path = ".count))
            return path.hasPrefix("/") && URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
                == url.standardizedFileURL.resolvingSymlinksInPath()
        }
        return false
    }
}
