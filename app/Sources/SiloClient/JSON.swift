import Foundation

/// Any JSON value, kept whole: for the fields of a record line this build does not name, so no
/// recorded fact or report is lost on its way to the screen.
public enum JSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let u = try? c.decode(UInt64.self) {
            self = .uint(u)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .uint(let u): try c.encode(u)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var uint64Value: UInt64? {
        switch self {
        case .uint(let u): u
        case .int(let i): i >= 0 ? UInt64(i) : nil
        default: nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case .int(let i): i
        case .uint(let u): u <= UInt64(Int64.max) ? Int64(u) : nil
        default: nil
        }
    }
}

/// The JSON forms of `libsilo_client`'s answers: snake_case keys, `"v"` first.
enum SiloJSON {
    /// Every answer of this build's form carries `"v": 3`, the protocol's version. Record lines
    /// carry the record's own version instead (`RecordLine.formatVersion`).
    static let version = 3

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    private struct Probe: Decodable {
        let v: Int
    }

    /// The deepest nesting of arrays and objects any answer or record line is read with. The
    /// engine's forms nest a few levels; anything deeper is refused before it is parsed, since
    /// parsing is recursive and a deep enough text would overflow a thread's stack.
    static let maxDepth = 64

    /// Refuses JSON nested deeper than `maxDepth`, in one pass that keeps no stack of its own.
    /// It reads UTF-8 only: a 0 byte anywhere, or a first byte that is not ASCII, is refused,
    /// since `JSONDecoder` would read such bytes as UTF-16 or UTF-32, whose quotes and brackets
    /// this pass does not see.
    static func checkDepth(_ data: Data) throws(SiloError) {
        if let first = data.first, first >= 0x80 { throw .decodingFailed("JSON is not UTF-8") }
        if data.contains(0) { throw .decodingFailed("JSON is not UTF-8") }
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
                if depth > maxDepth { throw .decodingFailed("JSON nesting too deep") }
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
            default: break
            }
        }
    }

    /// Decodes an answer after checking its `"v"`. Any failure is `decodingFailed` or
    /// `unsupportedVersion`, never a crash.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws(SiloError) -> T {
        try checkDepth(data)
        let d = decoder()
        let probe: Probe
        do {
            probe = try d.decode(Probe.self, from: data)
        } catch {
            throw .decodingFailed("\(T.self): \(describe(error))")
        }
        guard probe.v == version else { throw .unsupportedVersion(probe.v) }
        do {
            return try d.decode(T.self, from: data)
        } catch {
            throw .decodingFailed("\(T.self): \(describe(error))")
        }
    }

    /// `{"v":3,"rows":[...]}`.
    static func rows<Row: Decodable>(_ type: Row.Type, from data: Data) throws(SiloError) -> [Row] {
        try decode(Rows<Row>.self, from: data).rows
    }

    private struct Rows<Row: Decodable>: Decodable {
        let rows: [Row]
    }

    /// Where a decoding failed, without the values it read: the path of keys, each key that is
    /// not a plain name of this build's forms shown as `?`, so no text the engine or a program
    /// inside a computer wrote is repeated.
    static func describe(_ error: any Error) -> String {
        guard let e = error as? DecodingError else { return "not JSON" }
        func path(_ c: DecodingError.Context) -> String {
            c.codingPath.map { key in
                if let i = key.intValue { return String(i) }
                let k = key.stringValue
                let plain = k.count <= 32 && k.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5f }
                return plain ? k : "?"
            }.joined(separator: ".")
        }
        switch e {
        case .typeMismatch(_, let c): return "type mismatch at \(path(c))"
        case .valueNotFound(_, let c): return "missing value at \(path(c))"
        case .keyNotFound(let k, let c): return "missing key \(k.stringValue) at \(path(c))"
        case .dataCorrupted(let c): return "invalid at \(path(c))"
        @unknown default: return "invalid"
        }
    }
}

/// The history a state and its events belong to: 128 bits, written as 32 lowercase hex digits.
public struct HistoryId: Hashable, Sendable, CustomStringConvertible {
    public let hi: UInt64
    public let lo: UInt64

    public init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    /// Reads the 32 hex digits the engine writes; nil for anything else.
    public init?(hex: String) {
        let utf8 = Array(hex.utf8)
        guard utf8.count == 32, utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }),
              let hi = UInt64(String(decoding: utf8[0..<16], as: UTF8.self), radix: 16),
              let lo = UInt64(String(decoding: utf8[16..<32], as: UTF8.self), radix: 16)
        else { return nil }
        self.init(hi: hi, lo: lo)
    }

    /// As the engine writes it in `Projection.history`.
    public var hex: String { Self.hex(hi: hi, lo: lo) }

    public static func hex(hi: UInt64, lo: UInt64) -> String {
        String(format: "%016llx%016llx", hi, lo)
    }

    public var description: String { hex }
}
