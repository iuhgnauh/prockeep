import Foundation

public struct EnvItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { key }
    public var key: String
    public var value: String
    public var enabled: Bool
    public var note: String

    public init(
        key: String,
        value: String,
        enabled: Bool = true,
        note: String = ""
    ) {
        self.key = key
        self.value = value
        self.enabled = enabled
        self.note = note
    }

    private static let sensitivePattern = try! NSRegularExpression(
        pattern: "(SECRET|TOKEN|KEY|PASS|PWD|CREDENTIAL|AUTH)",
        options: .caseInsensitive
    )

    public var isSensitive: Bool {
        let range = NSRange(key.startIndex..<key.endIndex, in: key)
        return Self.sensitivePattern.firstMatch(in: key, range: range) != nil
    }

    public var maskedValue: String {
        guard isSensitive, !value.isEmpty else { return value }
        if value.count <= 4 {
            return String(repeating: "*", count: value.count)
        }
        return String(value.prefix(2)) + String(repeating: "*", count: min(8, value.count - 4)) + String(value.suffix(2))
    }

    public static func isValidKey(_ key: String) -> Bool {
        let pattern = "^[A-Za-z_][A-Za-z0-9_]*$"
        return key.range(of: pattern, options: .regularExpression) != nil
    }
}

public struct EnvConfig: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var variables: [EnvItem]

    public init(schemaVersion: Int = 1, variables: [EnvItem] = []) {
        self.schemaVersion = schemaVersion
        self.variables = variables
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case variables
    }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self),
           container.contains(.variables) {
            self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.variables = try container.decode([EnvItem].self, forKey: .variables)
            return
        }

        if let single = try? decoder.singleValueContainer(),
           let dict = try? single.decode([String: String].self) {
            self.schemaVersion = 1
            self.variables = dict.keys.sorted().map { key in
                EnvItem(key: key, value: dict[key] ?? "", enabled: true, note: "")
            }
            return
        }

        self.schemaVersion = 1
        self.variables = []
    }

    public static func load(from url: URL = XDGPaths.shared.envFile) -> EnvConfig {
        PersistenceStore.loadJSON(EnvConfig.self, from: url, defaultValue: { EnvConfig() })
    }

    public func save(to url: URL = XDGPaths.shared.envFile) throws {
        try PersistenceStore.saveJSON(self, to: url)
    }

    @discardableResult
    public static func mutate(
        at url: URL = XDGPaths.shared.envFile,
        _ transform: (inout EnvConfig) throws -> Void
    ) throws -> EnvConfig {
        try PersistenceStore.mutate(EnvConfig.self, at: url, defaultValue: { EnvConfig() }, transform: transform)
    }

    public func enabledDictionary() -> [String: String] {
        var result: [String: String] = [:]
        for item in variables where item.enabled && EnvItem.isValidKey(item.key) {
            result[item.key] = item.value
        }
        return result
    }

    public func searchPaths() -> [String] {
        guard let rawPath = enabledDictionary()["PATH"], !rawPath.isEmpty else {
            return []
        }
        return rawPath.split(separator: ":").map(String.init).filter { !$0.isEmpty }
    }
}
