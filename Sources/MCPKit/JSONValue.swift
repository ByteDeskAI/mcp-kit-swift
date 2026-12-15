public import Foundation

/// Strictly typed recursive JSON value avoiding untyped `Any` escapes.
public enum JSONValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: JSONObject? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// Convert any `Encodable` value into a `JSONValue`.
    public static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        if let existing = value as? JSONValue {
            return existing
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Decode a strongly typed `Decodable` value from this `JSONValue`.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        if type == JSONValue.self, let cast = self as? T {
            return cast
        }
        let encoder = JSONEncoder()
        let data = try encoder.encode(self)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Encode to deterministic UTF-8 JSON bytes with sorted keys.
    public func canonicalJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Encode to a deterministic JSON string with sorted keys.
    public func canonicalJSONString() throws -> String {
        let data = try canonicalJSONData()
        guard let text = String(data: data, encoding: .utf8) else {
            throw KitError(code: .internalError, message: "Failed to encode UTF-8 JSON string")
        }
        return text
    }
}

public typealias JSONObject = [String: JSONValue]

public extension JSONObject {
    /// Encode a JSON object dictionary into deterministic UTF-8 JSON bytes.
    func canonicalJSONData() throws -> Data {
        try JSONValue.object(self).canonicalJSONData()
    }

    /// Encode a JSON object dictionary into a deterministic JSON string.
    func canonicalJSONString() throws -> String {
        try JSONValue.object(self).canonicalJSONString()
    }
}
