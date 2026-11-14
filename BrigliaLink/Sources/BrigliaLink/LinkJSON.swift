/// A small, strict JSON value for the wire: events, and later the control
/// messages. Written here instead of using Foundation's `JSONSerialization`
/// because the event id is a hash over exact bytes and the two platforms'
/// Foundation differ in escaping and number bridging, and because a strict
/// reader is wanted on input that arrives from relays:
///
/// - numbers are integers only (no fraction, no exponent, within Int64);
/// - an object may not repeat a key;
/// - nesting and total size are bounded;
/// - strings must be valid Unicode (no lone surrogate escapes, no raw
///   control characters);
/// - nothing may follow the value.
///
/// Object members keep their order.
public indirect enum LinkJSON: Sendable, Equatable {
    /// Equal when their compact encodings are the same bytes (so member
    /// order counts, and text is compared exactly; see `LinkText`).
    public static func == (one: LinkJSON, other: LinkJSON) -> Bool {
        one.encodedBytes() == other.encodedBytes()
    }

    case null
    case bool(Bool)
    case integer(Int64)
    case string(String)
    case array([LinkJSON])
    case object([Member])

    public struct Member: Sendable, Equatable {
        public let name: String
        public let value: LinkJSON

        public static func == (one: Member, other: Member) -> Bool {
            LinkText.same(one.name, other.name) && one.value == other.value
        }

        public init(_ name: String, _ value: LinkJSON) {
            self.name = name
            self.value = value
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case tooLarge
        case tooDeep
        case invalidUTF8
        case unexpectedEnd
        case unexpectedCharacter
        case invalidNumber
        case invalidString
        case duplicateName
        case trailingCharacters
    }

    public static let maximumDepth = 16

    // MARK: Reading values

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var integerValue: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }

    public var arrayValue: [LinkJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var members: [Member]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public func member(_ name: String) -> LinkJSON? {
        members?.first { LinkText.same($0.name, name) }?.value
    }

    // MARK: Encoding

    /// Compact text: no whitespace, members in order, strings escaped as
    /// NIP-01 prescribes for the id (`\n \" \\ \r \t \b \f`), other control
    /// characters below U+0020 as `\u00xx`, everything else verbatim.
    public func encoded() -> String {
        var out: [UInt8] = []
        encode(into: &out)
        return String(decoding: out, as: UTF8.self)
    }

    func encodedBytes() -> [UInt8] {
        var out: [UInt8] = []
        encode(into: &out)
        return out
    }

    func encode(into out: inout [UInt8]) {
        switch self {
        case .null:
            out.append(contentsOf: Array("null".utf8))
        case .bool(let value):
            out.append(contentsOf: Array((value ? "true" : "false").utf8))
        case .integer(let value):
            out.append(contentsOf: Array(String(value).utf8))
        case .string(let value):
            LinkJSON.encode(string: value, into: &out)
        case .array(let values):
            out.append(0x5b)
            for (index, value) in values.enumerated() {
                if index > 0 { out.append(0x2c) }
                value.encode(into: &out)
            }
            out.append(0x5d)
        case .object(let members):
            out.append(0x7b)
            for (index, member) in members.enumerated() {
                if index > 0 { out.append(0x2c) }
                LinkJSON.encode(string: member.name, into: &out)
                out.append(0x3a)
                member.value.encode(into: &out)
            }
            out.append(0x7d)
        }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func encode(string: String, into out: inout [UInt8]) {
        out.append(0x22)
        for byte in string.utf8 {
            switch byte {
            case 0x22: out.append(0x5c); out.append(0x22)
            case 0x5c: out.append(0x5c); out.append(0x5c)
            case 0x0a: out.append(0x5c); out.append(0x6e)
            case 0x0d: out.append(0x5c); out.append(0x72)
            case 0x09: out.append(0x5c); out.append(0x74)
            case 0x08: out.append(0x5c); out.append(0x62)
            case 0x0c: out.append(0x5c); out.append(0x66)
            case 0x00...0x1f:
                out.append(contentsOf: [0x5c, 0x75, 0x30, 0x30, hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0f)]])
            default: out.append(byte)
            }
        }
        out.append(0x22)
    }

    // MARK: Parsing

    public static func parse(_ text: String, maximumBytes: Int) throws -> LinkJSON {
        try parse(bytes: Array(text.utf8), maximumBytes: maximumBytes)
    }

    public static func parse(bytes: [UInt8], maximumBytes: Int) throws -> LinkJSON {
        guard bytes.count <= maximumBytes else { throw Failure.tooLarge }
        guard Array(String(decoding: bytes, as: UTF8.self).utf8) == bytes else { throw Failure.invalidUTF8 }
        var parser = Parser(bytes: bytes)
        parser.skipWhitespace()
        let value = try parser.value(depth: 0)
        parser.skipWhitespace()
        guard parser.position == bytes.count else { throw Failure.trailingCharacters }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var position = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func skipWhitespace() {
            while position < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[position]) { position += 1 }
        }

        func peek() throws -> UInt8 {
            guard position < bytes.count else { throw Failure.unexpectedEnd }
            return bytes[position]
        }

        mutating func expect(_ literal: String) throws {
            for byte in literal.utf8 {
                guard try peek() == byte else { throw Failure.unexpectedCharacter }
                position += 1
            }
        }

        mutating func value(depth: Int) throws -> LinkJSON {
            guard depth <= LinkJSON.maximumDepth else { throw Failure.tooDeep }
            switch try peek() {
            case 0x7b: return try object(depth: depth)
            case 0x5b: return try array(depth: depth)
            case 0x22: return .string(try string())
            case 0x74: try expect("true"); return .bool(true)
            case 0x66: try expect("false"); return .bool(false)
            case 0x6e: try expect("null"); return .null
            case 0x2d, 0x30...0x39: return .integer(try integer())
            default: throw Failure.unexpectedCharacter
            }
        }

        mutating func object(depth: Int) throws -> LinkJSON {
            position += 1
            var members: [Member] = []
            var names = Set<[UInt8]>()
            skipWhitespace()
            if try peek() == 0x7d { position += 1; return .object(members) }
            while true {
                skipWhitespace()
                guard try peek() == 0x22 else { throw Failure.unexpectedCharacter }
                let name = try string()
                guard names.insert(Array(name.utf8)).inserted else { throw Failure.duplicateName }
                skipWhitespace()
                guard try peek() == 0x3a else { throw Failure.unexpectedCharacter }
                position += 1
                skipWhitespace()
                members.append(Member(name, try value(depth: depth + 1)))
                skipWhitespace()
                let next = try peek()
                position += 1
                if next == 0x7d { return .object(members) }
                guard next == 0x2c else { throw Failure.unexpectedCharacter }
            }
        }

        mutating func array(depth: Int) throws -> LinkJSON {
            position += 1
            var values: [LinkJSON] = []
            skipWhitespace()
            if try peek() == 0x5d { position += 1; return .array(values) }
            while true {
                skipWhitespace()
                values.append(try value(depth: depth + 1))
                skipWhitespace()
                let next = try peek()
                position += 1
                if next == 0x5d { return .array(values) }
                guard next == 0x2c else { throw Failure.unexpectedCharacter }
            }
        }

        mutating func integer() throws -> Int64 {
            let start = position
            if bytes[position] == 0x2d { position += 1 }
            let digitsStart = position
            while position < bytes.count, (0x30...0x39).contains(bytes[position]) { position += 1 }
            let digits = position - digitsStart
            guard digits >= 1 else { throw Failure.invalidNumber }
            // No leading zero (JSON), no fraction and no exponent (this protocol).
            if digits > 1, bytes[digitsStart] == 0x30 { throw Failure.invalidNumber }
            if position < bytes.count, [0x2e, 0x65, 0x45].contains(bytes[position]) { throw Failure.invalidNumber }
            guard let value = Int64(String(decoding: bytes[start..<position], as: UTF8.self)) else {
                throw Failure.invalidNumber
            }
            return value
        }

        mutating func hexUnit() throws -> UInt32 {
            guard position + 4 <= bytes.count else { throw Failure.unexpectedEnd }
            var unit: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[position]
                let digit: UInt32
                switch byte {
                case 0x30...0x39: digit = UInt32(byte - 0x30)
                case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
                case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
                default: throw Failure.invalidString
                }
                unit = unit << 4 | digit
                position += 1
            }
            return unit
        }

        mutating func string() throws -> String {
            position += 1
            var out: [UInt8] = []
            while true {
                let byte = try peek()
                position += 1
                if byte == 0x22 { break }
                if byte < 0x20 { throw Failure.invalidString }
                guard byte == 0x5c else { out.append(byte); continue }
                let escape = try peek()
                position += 1
                switch escape {
                case 0x22: out.append(0x22)
                case 0x5c: out.append(0x5c)
                case 0x2f: out.append(0x2f)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0c)
                case 0x6e: out.append(0x0a)
                case 0x72: out.append(0x0d)
                case 0x74: out.append(0x09)
                case 0x75:
                    var scalarValue = try hexUnit()
                    if (0xd800...0xdbff).contains(scalarValue) {
                        guard position + 2 <= bytes.count, bytes[position] == 0x5c, bytes[position + 1] == 0x75 else {
                            throw Failure.invalidString
                        }
                        position += 2
                        let low = try hexUnit()
                        guard (0xdc00...0xdfff).contains(low) else { throw Failure.invalidString }
                        scalarValue = 0x10000 + (scalarValue - 0xd800) << 10 + (low - 0xdc00)
                    }
                    guard let scalar = Unicode.Scalar(scalarValue) else { throw Failure.invalidString }
                    out.append(contentsOf: Array(String(Character(scalar)).utf8))
                default: throw Failure.invalidString
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }
}
