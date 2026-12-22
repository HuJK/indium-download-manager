import DMCore
import Foundation

/// A JSON value. This is what crosses the Swift/JS bridge and what `JSRuntimeHost.evaluate` returns.
public enum JSHostValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSHostValue])
    case object([String: JSHostValue])

    public subscript(key: String) -> JSHostValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var doubleValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    public var intValue: Int? {
        guard case .number(let n) = self, n.isFinite, n.rounded() == n,
              n >= Double(Int.min), n <= Double(Int.max) else { return nil }
        return Int(n)
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSHostValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSHostValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var isNull: Bool { self == .null }

    /// Converts Foundation JSON-ish values (JSONSerialization output, Swift literals, DMCore's JSONValue).
    /// Returns nil for values that have no JSON representation.
    public init?(any value: Any?) {
        guard let value else { self = .null; return }
        switch value {
        case let v as JSHostValue: self = v
        case let v as DMCore.JSONValue:
            guard let converted = JSHostValue(any: v.any) else { return nil }
            self = converted
        case is NSNull: self = .null
        case let v as String: self = .string(v)
        case let v as NSNumber:
            // NSNumber bridges both Bool and numbers; CFBoolean is the only way to tell them apart.
            #if canImport(Darwin)
            if CFGetTypeID(v) == CFBooleanGetTypeID() { self = .bool(v.boolValue) } else { self = .number(v.doubleValue) }
            #else
            // Linux Foundation has no CFBoolean API, but booleans are the same two singletons.
            if v === NSNumber(value: true) || v === NSNumber(value: false) {
                self = .bool(v.boolValue)
            } else {
                self = .number(v.doubleValue)
            }
            #endif
        case let v as [Any?]:
            var out: [JSHostValue] = []
            for item in v {
                guard let j = JSHostValue(any: item) else { return nil }
                out.append(j)
            }
            self = .array(out)
        case let v as [String: Any?]:
            var out: [String: JSHostValue] = [:]
            for (k, item) in v {
                guard let j = JSHostValue(any: item) else { return nil }
                out[k] = j
            }
            self = .object(out)
        default:
            return nil
        }
    }

    public static func parse(_ text: String) throws -> JSHostValue {
        try parse(Data(text.utf8))
    }

    public static func parse(_ data: Data) throws -> JSHostValue {
        try JSONDecoder().decode(JSHostValue.self, from: data)
    }

    /// Compact JSON text.
    public var jsonString: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        // Encoding a JSHostValue cannot fail: non-finite numbers are mapped to null below.
        let data = (try? encoder.encode(self)) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes this value into a Decodable type.
    public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(jsonString.utf8))
    }
}

extension JSHostValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSHostValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSHostValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if !n.isFinite {
                try c.encodeNil()
            } else if n.rounded() == n, abs(n) < 9.0e15 {
                try c.encode(Int64(n))
            } else {
                try c.encode(n)
            }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

extension JSHostValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSHostValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSHostValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    public init(nilLiteral: ()) { self = .null }
}
