import Foundation

public struct AnyCodable: Codable, Sendable, Equatable, Hashable {
    public let value: AnySendable

    public init(_ value: (any Sendable)?) {
        if let dictArray = value as? [[String: AnyCodable]] {
            self.value = AnySendable(dictArray.map { AnyCodable($0) })
        } else if let strArray = value as? [String] {
            self.value = AnySendable(strArray.map { AnyCodable($0) })
        } else if let value {
            self.value = AnySendable(value)
        } else {
            self.value = AnySendable(())
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self.value = AnySendable(())
        } else if let boolVal = try? container.decode(Bool.self) {
            self.value = AnySendable(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self.value = AnySendable(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self.value = AnySendable(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self.value = AnySendable(stringVal)
        } else if let arrayVal = try? container.decode([AnyCodable].self) {
            self.value = AnySendable(arrayVal)
        } else if let dictVal = try? container.decode([String: AnyCodable].self) {
            self.value = AnySendable(dictVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported AnyCodable value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value.base {
        case is Void:
            try container.encodeNil()
        case let boolVal as Bool:
            try container.encode(boolVal)
        case let intVal as Int:
            try container.encode(intVal)
        case let intVal as Int64:
            try container.encode(intVal)
        case let intVal as Int32:
            try container.encode(intVal)
        case let doubleVal as Double:
            try container.encode(doubleVal)
        case let stringVal as String:
            try container.encode(stringVal)
        case let arrayVal as [AnyCodable]:
            try container.encode(arrayVal)
        case let dictArray as [[String: AnyCodable]]:
            try container.encode(dictArray.map { AnyCodable($0) })
        case let dictVal as [String: AnyCodable]:
            try container.encode(dictVal)
        default:
            try container.encodeNil()
        }
    }

    public var stringValue: String? {
        value.base as? String
    }

    public var intValue: Int? {
        if let i = value.base as? Int { return i }
        if let i = value.base as? Int64 { return Int(i) }
        if let i = value.base as? Int32 { return Int(i) }
        return nil
    }

    public var boolValue: Bool? {
        value.base as? Bool
    }

    public var doubleValue: Double? {
        if let d = value.base as? Double { return d }
        if let i = intValue { return Double(i) }
        return nil
    }

    public var arrayValue: [AnyCodable]? {
        if let direct = value.base as? [AnyCodable] {
            return direct
        }
        if let dictArray = value.base as? [[String: AnyCodable]] {
            return dictArray.map { AnyCodable($0) }
        }
        return nil
    }

    public var dictionaryValue: [String: AnyCodable]? {
        value.base as? [String: AnyCodable]
    }
}

public struct AnySendable: @unchecked Sendable, Equatable, Hashable {
    public let base: Any

    public init(_ base: Any) {
        self.base = base
    }

    public static func == (lhs: AnySendable, rhs: AnySendable) -> Bool {
        switch (lhs.base, rhs.base) {
        case (is Void, is Void):
            return true
        case let (l as Bool, r as Bool):
            return l == r
        case let (l as Int64, r as Int64):
            return l == r
        case let (l as Int, r as Int):
            return l == r
        case let (l as Int32, r as Int32):
            return l == r
        case let (l as Double, r as Double):
            return l == r
        case let (l as String, r as String):
            return l == r
        case let (l as [AnyCodable], r as [AnyCodable]):
            return l == r
        case let (l as [String: AnyCodable], r as [String: AnyCodable]):
            return l == r
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch base {
        case is Void:
            hasher.combine(0)
        case let boolVal as Bool:
            hasher.combine(1)
            hasher.combine(boolVal)
        case let intVal as Int64:
            hasher.combine(2)
            hasher.combine(intVal)
        case let intVal as Int:
            hasher.combine(2)
            hasher.combine(intVal)
        case let intVal as Int32:
            hasher.combine(2)
            hasher.combine(intVal)
        case let doubleVal as Double:
            hasher.combine(3)
            hasher.combine(doubleVal)
        case let stringVal as String:
            hasher.combine(4)
            hasher.combine(stringVal)
        case let arrayVal as [AnyCodable]:
            hasher.combine(5)
            hasher.combine(arrayVal)
        case let dictVal as [String: AnyCodable]:
            hasher.combine(6)
            hasher.combine(dictVal)
        default:
            hasher.combine(99)
        }
    }
}
