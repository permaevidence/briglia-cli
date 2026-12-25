/// BrigliaLink checks itself against published vectors and a second
/// implementation. The checks live in the library, not in the host, so the
/// CLI and the iOS app run exactly the same ones; the host only hands over
/// the bytes of the vector files (BrigliaLink does no I/O) and shows the
/// result. Every check has a short code at the start of its name; a
/// deliberate break of the code under test must fail a check with a known
/// code (scripts/phonelink_break_test.py).
public enum BrigliaLinkSelfCheck {
    public struct Check: Sendable {
        public let name: String
        public let ok: Bool
        public let detail: String
    }

    /// The groups, in the order they are meant to run.
    public static let groups = [
        "pins", "primitives", "bip340", "nip44", "json", "events", "messages", "giftwrap", "limits", "examples",
        "cross",
        // Stage S3: the protocol.
        "wire", "envelope", "control", "chunks", "pairing", "intake", "outgoing", "incoming", "sessions",
        "unnumbered", "losses", "relay", "restart",
        // Stage S6: removal with and without erase.
        "removal",
        // Stage S10: files.
        "files",
        // Stage S11: a relay set announced by the assistant; presence only
        // from live deliveries.
        "relays", "presence",
        "directory", "operations", "picker",
        "delegation",
    ]

    /// The vector files the host must supply, by file name.
    public static var vectorFileNames: [String] { pinnedFiles.map { $0.0 } }

    /// Runs one group. `files` maps a vector file name to its bytes. A file
    /// whose SHA-256 is not the pinned one is not used: the group reports
    /// that as its failure. The host passes every file of its vector
    /// directory (bytes for the names in `vectorFileNames`, the bare name
    /// for anything else): the `pins` group refuses a file that is not
    /// pinned. A host that cannot list the directory must report that as a
    /// failure of its own; the library cannot see it.
    public static func run(group: String, files: [String: [UInt8]]) -> [Check] {
        let log = CheckLog(files: files)
        switch group {
        case "pins": checkPins(log)
        case "primitives": checkPrimitives(log)
        case "bip340": checkBIP340(log)
        case "nip44": checkNIP44(log)
        case "json": checkJSON(log)
        case "events": checkEvents(log)
        case "messages": checkMessages(log)
        case "giftwrap": checkGiftWrap(log)
        case "limits": checkLimits(log)
        case "examples": checkExamples(log)
        case "cross": checkCross(log)
        case "wire": checkWire(log)
        case "envelope": checkEnvelope(log)
        case "control": checkControl(log)
        case "chunks": checkChunks(log)
        case "pairing": checkPairing(log)
        case "intake": checkIntake(log)
        case "outgoing": checkOutgoing(log)
        case "incoming": checkIncoming(log)
        case "sessions": checkSessions(log)
        case "unnumbered": checkUnnumbered(log)
        case "losses": checkLosses(log)
        case "relay": checkRelay(log)
        case "restart": checkRestart(log)
        case "removal": checkRemoval(log)
        case "files": checkFiles(log)
        case "relays": checkRelays(log)
        case "presence": checkPresence(log)
        case "directory": checkDirectory(log)
        case "operations": checkOperations(log)
        case "picker": checkPicker(log)
        case "delegation": checkDelegation(log)
        default: log.check("?? unknown group \(group)", false)
        }
        return log.checks
    }
}

/// Collects the checks of one group.
final class CheckLog {
    var checks: [BrigliaLinkSelfCheck.Check] = []
    let files: [String: [UInt8]]

    init(files: [String: [UInt8]]) { self.files = files }

    func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        checks.append(.init(name: name, ok: ok, detail: ok ? "" : detail()))
    }

    /// `body` must throw exactly `expected`.
    func refused<E: Error & Equatable>(_ name: String, _ expected: E, _ body: () throws -> Void) {
        do {
            try body()
            check(name, false, "was accepted; expected \(expected)")
        } catch let failure as E {
            check(name, failure == expected, "threw \(failure); expected \(expected)")
        } catch {
            check(name, false, "threw \(error); expected \(expected)")
        }
    }

    /// `body` must throw (the official invalid vectors say no more than that).
    func refusedSomehow(_ name: String, _ body: () throws -> Void) {
        do {
            try body()
            check(name, false, "was accepted")
        } catch {
            check(name, true)
        }
    }

    /// `body` must not throw.
    func accepted(_ name: String, _ body: () throws -> Bool) {
        do {
            check(name, try body(), "returned false")
        } catch {
            check(name, false, "threw \(error)")
        }
    }

    /// The pinned bytes of a vector file, or nil after recording why not.
    func pinned(_ fileName: String, code: String) -> [UInt8]? {
        guard let bytes = files[fileName] else {
            check("\(code) vector file \(fileName) was supplied", false, "missing")
            return nil
        }
        let expected = BrigliaLinkSelfCheck.pinnedFiles.first { $0.0 == fileName }?.1
        guard LinkHex.encode(LinkDigest.sha256(bytes)) == expected else {
            check("\(code) vector file \(fileName) has the pinned SHA-256", false, "checksum differs")
            return nil
        }
        return bytes
    }

    func pinnedJSON(_ fileName: String, code: String) -> LinkJSON? {
        guard let bytes = pinned(fileName, code: code) else { return nil }
        guard let value = try? LinkJSON.parse(bytes: bytes, maximumBytes: 4_000_000) else {
            check("\(code) vector file \(fileName) is JSON", false, "does not parse")
            return nil
        }
        return value
    }
}

/// Byte-exact comparison for the checks that claim "byte for byte": `==` on
/// `String` would call canonically equivalent text equal (see `LinkText`).
func sameBytes(_ one: String?, _ other: String?) -> Bool {
    guard let one, let other else { return false }
    return LinkText.same(one, other)
}

/// Entropy that replays recorded bytes, so a second implementation's
/// message can be rebuilt byte for byte. Running out is remembered, and
/// then zeros are returned so the comparison fails instead of trapping.
struct ReplayEntropy: LinkEntropySource {
    private let bytes: [UInt8]
    private var position = 0
    private var ranOut = false

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var fullyConsumed: Bool { !ranOut && position == bytes.count }

    mutating func nextBytes(_ count: Int) -> [UInt8] {
        guard position + count <= bytes.count else {
            ranOut = true
            return [UInt8](repeating: 0, count: count)
        }
        defer { position += count }
        return Array(bytes[position..<position + count])
    }
}

extension LinkJSON {
    /// Self-check convenience: a member's text, hex bytes or number.
    func text(_ name: String) -> String { member(name)?.stringValue ?? "" }
    func hexBytes(_ name: String) -> [UInt8] { LinkHex.decodeAnyCase(text(name)) ?? [] }
    func number(_ name: String) -> Int64 { member(name)?.integerValue ?? -1 }
    func list(_ name: String) -> [LinkJSON] { member(name)?.arrayValue ?? [] }
}

/// Fixed keys for the self-check: derived from labels, not secrets.
enum CheckKeys {
    static func secret(_ label: String) -> LinkSecretKey {
        var entropy = ScriptedEntropy(seed: "briglia-link-selfcheck-key/" + label)
        return LinkSecretKey.generate(entropy: &entropy)
    }
}
