import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The value types a pin identity is made of (strings, integers, arrays,
/// objects). No floats: their spelling is not portable.
indirect enum PackJSONValue: Equatable, Sendable {
    case string(String)
    case int(Int64)
    case bool(Bool)
    case null
    case array([PackJSONValue])
    case object([String: PackJSONValue])
}

/// Canonical JSON (plan §4.1 "Pin identity": UTF-8, sorted keys, no
/// whitespace). The spelling is byte-for-byte that of Python's
/// `json.dumps(v, sort_keys=True, separators=(",", ":"), ensure_ascii=False)`,
/// so `scripts/toolchain_pins.py` (M1c) computes the same digests; the
/// selftest pins a vector computed by Python.
enum PackCanonicalJSON {
    static func encode(_ v: PackJSONValue) -> String {
        var out = ""
        write(v, into: &out)
        return out
    }

    static func sha256Hex(_ v: PackJSONValue) -> String {
        SHA256.hash(data: Data(encode(v).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func write(_ v: PackJSONValue, into out: inout String) {
        switch v {
        case .string(let s): writeString(s, into: &out)
        case .int(let i): out += String(i)
        case .bool(let b): out += b ? "true" : "false"
        case .null: out += "null"
        case .array(let a):
            out += "["
            for (i, e) in a.enumerated() {
                if i > 0 { out += "," }
                write(e, into: &out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            // Python sorts str keys by code point.
            let keys = o.keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) { $0.value < $1.value } }
            for (i, k) in keys.enumerated() {
                if i > 0 { out += "," }
                writeString(k, into: &out)
                out += ":"
                write(o[k]!, into: &out)
            }
            out += "}"
        }
    }

    private static func writeString(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        out += "\""
    }
}
