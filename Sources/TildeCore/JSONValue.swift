import Foundation

public typealias JSONObject = [String: JSONValue]

/// Typed, Sendable JSON value used at untyped external boundaries (JSON-RPC and JS bridges).
public enum JSONValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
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

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): value
        case .int(let value): Double(value)
        default: nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var doubles: [Double]? {
        guard case .array(let items) = self else { return nil }
        var out: [Double] = []
        out.reserveCapacity(items.count)
        for item in items {
            guard let number = item.doubleValue else { return nil }
            out.append(number)
        }
        return out
    }

    /// Converts to Foundation plist/JSON objects for APIs like `WKWebView.callAsyncJavaScript`.
    public var anyObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): value
        case .array(let value): value.map(\.anyObject)
        case .object(let value): value.mapValues(\.anyObject)
        }
    }

    public static func encodeData<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data()
    }

    public static func encodeData(_ value: JSONObject) -> Data {
        let raw = value.mapValues(\.anyObject)
        return (try? JSONSerialization.data(withJSONObject: raw, options: [.withoutEscapingSlashes])) ?? Data()
    }

    public static func encodeData(_ value: [JSONObject]) -> Data {
        let raw = value.map { $0.mapValues(\.anyObject) }
        return (try? JSONSerialization.data(withJSONObject: raw, options: [.withoutEscapingSlashes])) ?? Data()
    }

    /// Converts a `JSONSerialization` Foundation value into a typed `JSONValue` without throwing.
    public static func fromFoundation(_ raw: Any) -> JSONValue? {
        if raw is NSNull {
            return .null
        }
        if let string = raw as? String {
            return .string(string)
        }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if !CFNumberIsFloatType(number) {
                return .int(number.intValue)
            }
            return .double(number.doubleValue)
        }
        if let array = raw as? [Any] {
            var out: [JSONValue] = []
            out.reserveCapacity(array.count)
            for item in array {
                guard let converted = fromFoundation(item) else { return nil }
                out.append(converted)
            }
            return .array(out)
        }
        if let dict = raw as? [String: Any] {
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = fromFoundation(v) else { return nil }
                out[k] = converted
            }
            return .object(out)
        }
        return nil
    }

    /// Fast single-pass JSON decoding via `JSONSerialization` (avoids per-value `DecodingError` throws).
    public static func decode(_ data: Data) -> JSONValue? {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return fromFoundation(raw)
    }

    public static func decodeObject(_ data: Data) -> JSONObject? {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = raw as? [String: Any]
        else {
            return nil
        }
        var out: JSONObject = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            guard let converted = fromFoundation(v) else { return nil }
            out[k] = converted
        }
        return out
    }

    public static func decodeObjects(_ data: Data) -> [JSONObject]? {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let array = raw as? [[String: Any]]
        else {
            return nil
        }
        var out: [JSONObject] = []
        out.reserveCapacity(array.count)
        for dict in array {
            var obj: JSONObject = [:]
            obj.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = fromFoundation(v) else { return nil }
                obj[k] = converted
            }
            out.append(obj)
        }
        return out
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

/// Incoming JSON-RPC 2.0 request or notification parsed at transport boundaries.
public struct JSONRPCRequest: Sendable {
    public let id: JSONValue?
    public let method: String?
    public let params: JSONObject?

    public init(id: JSONValue?, method: String?, params: JSONObject?) {
        self.id = id
        self.method = method
        self.params = params
    }

    /// Parses one JSON object into a request; returns nil if input is not a JSON object.
    public static func parse(_ data: Data) -> JSONRPCRequest? {
        guard let object = JSONValue.decodeObject(data) else {
            return nil
        }
        return JSONRPCRequest(
            id: object["id"],
            method: object["method"]?.stringValue,
            params: object["params"]?.objectValue
        )
    }
}
