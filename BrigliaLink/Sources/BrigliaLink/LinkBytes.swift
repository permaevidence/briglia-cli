import Foundation

/// Lower-case hexadecimal, the wire form of ids, keys and signatures (NIP-01).
public enum LinkHex {
    private static let digits: [UInt8] = Array("0123456789abcdef".utf8)

    public static func encode(_ bytes: some Sequence<UInt8>) -> String {
        var out: [UInt8] = []
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Strict: an even number of characters, `0-9a-f` only. Upper case is
    /// refused, because the event id is computed over the lower-case text.
    public static func decode(_ text: String) -> [UInt8]? {
        decode(text, upperCaseToo: false)
    }

    /// The published vector files (BIP-340) use upper case.
    static func decodeAnyCase(_ text: String) -> [UInt8]? {
        decode(text, upperCaseToo: true)
    }

    private static func decode(_ text: String, upperCaseToo: Bool) -> [UInt8]? {
        let characters = Array(text.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(characters.count / 2)
        var index = 0
        while index < characters.count {
            guard let high = nibble(characters[index], upperCaseToo: upperCaseToo),
                  let low = nibble(characters[index + 1], upperCaseToo: upperCaseToo) else { return nil }
            out.append(high << 4 | low)
            index += 2
        }
        return out
    }

    private static func nibble(_ character: UInt8, upperCaseToo: Bool) -> UInt8? {
        switch character {
        case 0x30...0x39: return character - 0x30
        case 0x61...0x66: return character - 0x61 + 10
        case 0x41...0x46: return upperCaseToo ? character - 0x41 + 10 : nil
        default: return nil
        }
    }

    /// True for exactly `count` lower-case hex characters.
    static func isLowerHex(_ text: String, count: Int) -> Bool {
        let characters = text.utf8
        guard characters.count == count else { return false }
        return characters.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

/// Where BrigliaLink gets random bytes. The host passes `SystemEntropy`;
/// the self-check uses a scripted source so its output can be compared
/// byte for byte with a second implementation.
public protocol LinkEntropySource {
    mutating func nextBytes(_ count: Int) -> [UInt8]
}

/// The operating system's generator. It cannot return too few bytes: the
/// standard library stops the process when the system generator fails, so
/// there is no weak fallback to fall into.
public struct SystemEntropy: LinkEntropySource {
    private var generator = SystemRandomNumberGenerator()

    public init() {}

    public mutating func nextBytes(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for _ in 0..<count { out.append(UInt8.random(in: UInt8.min...UInt8.max, using: &generator)) }
        return out
    }
}

/// A fixed, reproducible byte sequence (SHA-256 of seed and counter). Only
/// for the self-check and its fixtures; never reachable from the public API.
struct ScriptedEntropy: LinkEntropySource {
    private let seed: [UInt8]
    private var counter: UInt32 = 0
    private var pending: [UInt8] = []

    init(seed: String) { self.seed = Array(seed.utf8) }

    mutating func nextBytes(_ count: Int) -> [UInt8] {
        while pending.count < count {
            let block = LinkDigest.sha256(seed + LinkWire.bigEndian(counter))
            counter &+= 1
            pending.append(contentsOf: block)
        }
        let out = Array(pending.prefix(count))
        pending.removeFirst(count)
        return out
    }
}

enum LinkWire {
    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    static func bigEndian(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(value & 0xff)]
    }

    /// A uniform integer in `0...upper` by rejection (no modulo bias).
    static func uniform(upTo upper: UInt64, entropy: inout some LinkEntropySource) -> UInt64 {
        guard upper > 0 else { return 0 }
        let span = upper &+ 1
        if span == 0 { return word(&entropy) }
        let limit = UInt64.max - UInt64.max % span
        while true {
            let candidate = word(&entropy)
            if candidate < limit { return candidate % span }
        }
    }

    private static func word(_ entropy: inout some LinkEntropySource) -> UInt64 {
        entropy.nextBytes(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}

/// Protocol text is compared **by its bytes**. Swift's `==` on `String` is
/// Unicode canonical equivalence: it calls `"K"` and U+212A KELVIN SIGN, or
/// `";"` and U+037E, equal, and a precomposed letter equal to its decomposed
/// form. Names, tags, keys and challenges on the wire are byte strings, and
/// the event id is a hash over bytes, so nothing here may use `==` on text
/// that came from outside.
public enum LinkText {
    public static func same(_ one: String, _ other: String) -> Bool {
        one.utf8.elementsEqual(other.utf8)
    }

    static func list(_ names: [String], has name: String) -> Bool {
        names.contains { same($0, name) }
    }

    /// The tags whose first element is exactly `name`.
    static func tags(_ tags: [[String]], named name: String) -> [[String]] {
        tags.filter { tag in tag.first.map { same($0, name) } ?? false }
    }

    /// The second element of every tag named `name` that has one. A tag
    /// without a value is skipped: a reader that must refuse such a tag uses
    /// `singleValue` or `allValues`.
    static func values(_ tags: [[String]], named name: String) -> [String] {
        LinkText.tags(tags, named: name).filter { $0.count >= 2 }.map { $0[1] }
    }

    enum Occurrence: Equatable {
        case absent
        /// Exactly one tag with that name, and it has a value.
        case one(String)
        /// Repeated, or present without a value.
        case malformed
    }

    /// How the tag named `name` occurs. A second tag of that name is never
    /// overlooked, with or without a value.
    static func singleValue(_ tags: [[String]], named name: String) -> Occurrence {
        let found = LinkText.tags(tags, named: name)
        if found.isEmpty { return .absent }
        guard found.count == 1, found[0].count >= 2 else { return .malformed }
        return .one(found[0][1])
    }

    /// The values of all tags named `name`; nil if one of them has no value.
    static func allValues(_ tags: [[String]], named name: String) -> [String]? {
        let found = LinkText.tags(tags, named: name)
        guard found.allSatisfy({ $0.count >= 2 }) else { return nil }
        return found.map { $0[1] }
    }

    static func same(_ one: String?, _ other: String?) -> Bool {
        switch (one, other) {
        case (nil, nil): return true
        case (let one?, let other?): return same(one, other)
        default: return false
        }
    }

    static func same(_ one: [String], _ other: [String]) -> Bool {
        one.count == other.count && zip(one, other).allSatisfy { same($0, $1) }
    }
}

extension LinkText {
    /// A plain decimal number as this protocol writes it in tags and
    /// addresses: digits only, no sign, no leading zero (except `0`), at
    /// most 16 digits, inside `range`. Anything else is nil: `007` and `7`
    /// are different bytes and only one of them is the number 7.
    static func decimal(_ text: String, _ low: Int64, _ high: Int64) -> Int64? {
        let digits = Array(text.utf8)
        guard !digits.isEmpty, digits.count <= 16, digits.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        if digits.count > 1, digits[0] == 0x30 { return nil }
        guard let value = Int64(text), value >= low, value <= high else { return nil }
        return value
    }

    /// 1...`maximumBytes` bytes of `A-Z a-z 0-9 _ . -`: ids and names this
    /// protocol makes itself.
    static func isToken(_ text: String, maximumBytes: Int) -> Bool {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { return false }
        return bytes.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
                || byte == 0x5f || byte == 0x2e || byte == 0x2d
        }
    }

    /// 1...`maximumBytes` bytes of printable ASCII without the space.
    static func isLabel(_ text: String, maximumBytes: Int) -> Bool {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { return false }
        return bytes.allSatisfy { (0x21...0x7e).contains($0) }
    }
}

/// 2^53 - 1: the largest whole number every JSON implementation carries
/// exactly. The bound of every counter, number and time of this protocol.
enum LinkNumber {
    static let maximum: Int64 = 9_007_199_254_740_991
}

/// The host's clock reading, in milliseconds since 1970. BrigliaLink has no
/// clock of its own.
public struct LinkTime: Sendable, Equatable, Comparable {
    public let milliseconds: Int64

    public init(milliseconds: Int64) {
        self.milliseconds = min(max(milliseconds, 0), LinkNumber.maximum)
    }

    public init(seconds: Int64) {
        self.init(milliseconds: seconds > LinkNumber.maximum / 1000 ? LinkNumber.maximum : seconds * 1000)
    }

    public var seconds: Int64 { milliseconds / 1000 }

    public static func < (one: LinkTime, other: LinkTime) -> Bool { one.milliseconds < other.milliseconds }

    public func adding(seconds: Int64) -> LinkTime {
        let (span, tooLong) = seconds.multipliedReportingOverflow(by: 1000)
        let (sum, overflow) = milliseconds.addingReportingOverflow(span)
        return LinkTime(milliseconds: tooLong || overflow ? LinkNumber.maximum : sum)
    }
}

/// Base64url without padding (RFC 4648 §5), strict: only the 64 characters,
/// no padding, and the text must be the canonical encoding of the bytes it
/// decodes to (unused bits zero).
public enum LinkBase64URL {
    private static let alphabet: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    public static func encode(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let one = UInt32(bytes[index])
            let two = index + 1 < bytes.count ? UInt32(bytes[index + 1]) : 0
            let three = index + 2 < bytes.count ? UInt32(bytes[index + 2]) : 0
            let group = one << 16 | two << 8 | three
            out.append(alphabet[Int(group >> 18 & 63)])
            out.append(alphabet[Int(group >> 12 & 63)])
            if index + 1 < bytes.count { out.append(alphabet[Int(group >> 6 & 63)]) }
            if index + 2 < bytes.count { out.append(alphabet[Int(group & 63)]) }
            index += 3
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func decode(_ text: String) -> [UInt8]? {
        let characters = Array(text.utf8)
        guard characters.count % 4 != 1 else { return nil }
        var out: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for character in characters {
            guard let value = alphabet.firstIndex(of: character) else { return nil }
            buffer = buffer << 6 | UInt32(value)
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(buffer >> UInt32(bits) & 0xff))
            }
        }
        guard LinkText.same(encode(out), text) else { return nil }
        return out
    }
}
