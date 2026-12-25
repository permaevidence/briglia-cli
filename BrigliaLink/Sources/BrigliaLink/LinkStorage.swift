/// The files of the phone link (plan §5.5), by what they hold. The host
/// decides where they live and writes each one atomically.
public enum LinkFile: String, Sendable, CaseIterable {
    /// The assistant's wipe generation, paired devices with their counters
    /// and positions, the open pairing secret (hashed).
    case pairings = "phone-link.json"
    /// The assistant's outgoing log: entries not yet acknowledged.
    case outbox = "phone-outbox.json"
    /// The assistant's receipts of numbered items and records of
    /// unnumbered requests.
    case receipts = "phone-receipts.json"
    /// The phone's side: its pairing, positions and unacknowledged items.
    case app = "app-link.json"
}

public enum LinkStored: Sendable {
    /// There is no such file.
    case absent
    case bytes([UInt8])
    /// The file exists and cannot be read. Never the same as absent.
    case unreadable
}

/// The host's storage. `save` replaces the whole file atomically and
/// returns only when the bytes are durable; it throws when it cannot say
/// that. BrigliaLink itself touches no file.
public protocol LinkStorage {
    func load(_ file: LinkFile) -> LinkStored
    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws
}

/// What became of a numbered item or a request (plan §4.7 item 8). A
/// settled outcome is final.
public enum ItemOutcome: Sendable, Equatable {
    /// It became a message and its turn started.
    case message
    /// It joined the running turn.
    case queued
    /// It is held until history can be read.
    case held
    /// Media without a caption, kept for the message that follows.
    case buffered
    /// A sign-in address, taken by the sign-in.
    case signIn
    case refused(code: String)
    /// A request's result.
    case result(ok: Bool, code: String)
    /// The effect was started and its end is not known; it is not run again.
    case uncertain

    var word: String {
        switch self {
        case .message: return "message"
        case .queued: return "queued"
        case .held: return "held"
        case .buffered: return "buffered"
        case .signIn: return "signin"
        case .refused: return "refused"
        case .result: return "result"
        case .uncertain: return "uncertain"
        }
    }

    var json: LinkJSON {
        switch self {
        case .refused(let code):
            return .object([.text("k", word), .text("code", code)])
        case .result(let ok, let code):
            return .object([.text("k", word), .flag("ok", ok), .text("code", code)])
        default:
            return .object([.text("k", word)])
        }
    }

    init(record: LinkRecord) throws {
        let word = try record.text("k")
        let code = record.maybe("code")?.stringValue
        if let code, !LinkText.isToken(code, maximumBytes: 32) { throw LinkRecord.Failure() }
        if LinkText.same(word, "message") { self = .message }
        else if LinkText.same(word, "queued") { self = .queued }
        else if LinkText.same(word, "held") { self = .held }
        else if LinkText.same(word, "buffered") { self = .buffered }
        else if LinkText.same(word, "signin") { self = .signIn }
        else if LinkText.same(word, "uncertain") { self = .uncertain }
        else if LinkText.same(word, "refused"), let code { self = .refused(code: code) }
        else if LinkText.same(word, "result"), let code, case .bool(let ok)? = record.maybe("ok") { self = .result(ok: ok, code: code) }
        else { throw LinkRecord.Failure() }
    }

    /// The same outcome with a code the wire can carry.
    var sanitized: ItemOutcome {
        switch self {
        case .refused(let code): return .refused(code: LinkText.isToken(code, maximumBytes: 32) ? code : "other")
        case .result(let ok, let code): return .result(ok: ok, code: LinkText.isToken(code, maximumBytes: 32) ? code : "other")
        default: return self
        }
    }
}

/// A closed JSON object being read from a stored file: a member that is
/// not expected, or a value of the wrong type, makes the whole file
/// unreadable.
struct LinkRecord {
    struct Failure: Error {}

    let members: [LinkJSON.Member]

    init(_ value: LinkJSON, _ names: [String]) throws {
        guard let members = value.members, members.allSatisfy({ LinkText.list(names, has: $0.name) }) else { throw Failure() }
        self.members = members
    }

    func maybe(_ name: String) -> LinkJSON? {
        members.first { LinkText.same($0.name, name) }?.value
    }

    func whole(_ name: String) throws -> Int64 {
        guard let value = maybe(name)?.integerValue, value >= 0, value <= LinkNumber.maximum else { throw Failure() }
        return value
    }

    func text(_ name: String) throws -> String {
        guard let value = maybe(name)?.stringValue else { throw Failure() }
        return value
    }

    func key(_ name: String) throws -> String {
        let value = try text(name)
        guard (try? LinkPublicKey(hex: value)) != nil else { throw Failure() }
        return value
    }

    func items(_ name: String) throws -> [LinkJSON] {
        guard let value = maybe(name)?.arrayValue else { throw Failure() }
        return value
    }

    static func document(_ bytes: [UInt8], _ names: [String]) throws -> LinkRecord {
        guard let value = try? LinkJSON.parse(bytes: bytes, maximumBytes: 64_000_000) else { throw Failure() }
        let record = try LinkRecord(value, ["v"] + names)
        guard try record.whole("v") == 1 else { throw Failure() }
        return record
    }

    static func tags(_ value: LinkJSON) throws -> [[String]] {
        guard let rows = value.arrayValue else { throw Failure() }
        return try rows.map { row in
            guard let cells = row.arrayValue, !cells.isEmpty else { throw Failure() }
            return try cells.map { cell in
                guard let text = cell.stringValue else { throw Failure() }
                return text
            }
        }
    }
}

/// One paired phone, as the assistant keeps it.
struct DeviceRecord: Sendable {
    var key: String
    let association: LinkAssociation?
    var name: String
    var pairedAt: Int64
    /// Which pairing this is (plan §4.7 item 1).
    var pairing: Int64
    /// The last number given out in this device's outgoing stream. Never
    /// reused, never reset.
    var counter: Int64
    /// The device has everything up to this number.
    var acknowledged: Int64
    /// Numbers up to this one were dropped unacknowledged by the 30-day rule.
    var floor: Int64
    /// Numbers up to this one were written before the last wipe.
    var cutoff: Int64
    /// The newest wipe generation the device has confirmed.
    var wipeAcknowledged: Int64
    var updatesUI = false

    /// Nothing at or below this number is transmitted to the device again.
    var settledThrough: Int64 { max(acknowledged, max(floor, cutoff)) }

    var json: LinkJSON {
        var fields: [LinkJSON.Member] = [
            .text("key", key), .text("name", name), .number("paired", pairedAt),
            .init("pairing", association?.bound(.integer(pairing)) ?? .integer(pairing)),
            .number("counter", counter), .number("acked", acknowledged), .number("floor", floor),
            .number("cutoff", cutoff), .number("wipeAcked", wipeAcknowledged),
        ]
        if updatesUI { fields.append(.init("caps", .array([.string("updates_ui")]))) }
        return .object(fields)
    }

    init(key: String, name: String, pairedAt: Int64, pairing: Int64, wipeAcknowledged: Int64, association: LinkAssociation? = nil) {
        self.key = key
        self.association = association
        self.name = name
        self.pairedAt = pairedAt
        self.pairing = pairing
        self.counter = 0
        self.acknowledged = 0
        self.floor = 0
        self.cutoff = 0
        self.wipeAcknowledged = wipeAcknowledged
    }

    init(_ value: LinkJSON) throws {
        let record = try LinkRecord(value, ["key", "name", "paired", "pairing", "counter", "acked", "floor", "cutoff", "wipeAcked", "caps"])
        if let caps = record.maybe("caps") {
            guard caps == .array([.string("updates_ui")]) else { throw LinkRecord.Failure() }
            updatesUI = true
        }
        key = try record.key("key")
        name = try record.text("name")
        pairedAt = try record.whole("paired")
        let (epoch, binding) = try LinkAssociation.decodeField(record, "pairing")
        guard let number = epoch.integerValue, AssistantFields.positive(number) else { throw LinkRecord.Failure() }
        if let binding, binding.device.hex != key { throw LinkRecord.Failure() }
        pairing = number
        association = binding
        counter = try record.whole("counter")
        acknowledged = try record.whole("acked")
        floor = try record.whole("floor")
        cutoff = try record.whole("cutoff")
        wipeAcknowledged = try record.whole("wipeAcked")
        guard acknowledged <= counter, floor <= counter, cutoff <= counter else { throw LinkRecord.Failure() }
    }
}

/// A phone that was removed on the computer and is still told so when it
/// is heard (stage S6).
struct RemovedRecord: Sendable, Equatable {
    var key: String
    /// "Remove and erase": the farewell asks the phone to erase its chat
    /// of this assistant.
    var erase: Bool
    /// When it was removed (seconds since 1970). It is told for
    /// `AssistantLink.retentionSeconds` from then.
    var at: Int64

    var json: LinkJSON {
        var members: [LinkJSON.Member] = [.text("key", key), .number("at", at)]
        if erase { members.append(.flag("erase", true)) }
        return .object(members)
    }

    init(key: String, erase: Bool, at: Int64) {
        self.key = key
        self.erase = erase
        self.at = at
    }

    init(_ value: LinkJSON) throws {
        let record = try LinkRecord(value, ["key", "at", "erase"])
        key = try record.key("key")
        at = try record.whole("at")
        // Written only when true: one encoding of each record.
        if let flag = record.maybe("erase") {
            guard case .bool(true) = flag else { throw LinkRecord.Failure() }
            erase = true
        } else {
            erase = false
        }
    }
}

struct PairingsDocument: Sendable {
    /// The assistant's wipe generation: it only grows.
    var wipe: Int64 = 0
    /// How many pairings were ever made: the next one's generation.
    var pairings: Int64 = 0
    var devices: [DeviceRecord] = []
    var pending: PendingPairing?
    /// Keys that were unpaired, newest last. A key is one pairing: it is
    /// never paired again, so nothing a relay still holds from its old
    /// pairing can be taken for the new one.
    var retired: [String] = []
    /// The phones that were removed on the computer (stage S6), each a
    /// retired key with the time of its removal and whether it was
    /// "Remove and erase". Such a phone is told again whenever it is heard,
    /// with the farewell of its removal: the one sent at the removal is a
    /// single wrap that a relay may have dropped by the time the phone
    /// comes back. A record ends `AssistantLink.retentionSeconds` after its
    /// removal (it is then no record, whether or not the file still holds
    /// it), and leaves the file with its key (`retired` keeps the newest
    /// 256) or at the next removal after it ended. A phone that left by
    /// itself ("forget") has no record: it is owed nothing. Written only
    /// when not empty, so the file of an assistant that never removed a
    /// phone is byte for byte what it was.
    var removed: [RemovedRecord] = []

    static let maximumRetired = 256

    // Detect a stripped wrapper or a valid-looking identity substituted
    // in isolation. This is a corruption check, never proof of authority.
    private var bindingCheck: LinkJSON? {
        var bindings = devices.compactMap { $0.association?.bound(.integer($0.pairing)) }
        if let pending, let association = pending.association {
            bindings.append(association.bound(.array([.string(pending.digest), .integer(pending.expiresAt)])))
        }
        guard !bindings.isEmpty else { return nil }
        return .string(LinkHex.encode(LinkDigest.sha256(LinkJSON.array(bindings).encodedBytes())))
    }

    func encoded() -> [UInt8] {
        var members: [LinkJSON.Member] = [
            .number("v", 1), .number("wipe", wipe), .number("pairings", pairings),
            .init("devices", .array(devices.map { $0.json })), .init("retired", .array(retired.map { .string($0) })),
        ]
        if !removed.isEmpty { members.append(.init("removed", .array(removed.map { $0.json }))) }
        if let pending {
            let digest = LinkJSON.string(pending.digest)
            members.append(.init("pending", .object([
                .init("digest", pending.association?.bound(digest) ?? digest),
                .number("expires", pending.expiresAt), .number("attempts", Int64(pending.attemptsLeft)),
            ])))
        }
        if let bindingCheck { members.append(.init("bindings", bindingCheck)) }
        return LinkJSON.object(members).encodedBytes()
    }

    init() {}

    init(bytes: [UInt8]) throws {
        let record = try LinkRecord.document(bytes, ["wipe", "pairings", "devices", "retired", "removed", "pending", "bindings"])
        retired = try record.items("retired").map { value in
            guard let key = value.stringValue, LinkHex.isLowerHex(key, count: 64) else { throw LinkRecord.Failure() }
            return key
        }
        if record.maybe("removed") != nil {
            // Each is a retired key, once; an empty list is never written.
            for value in try record.items("removed") {
                let entry = try RemovedRecord(value)
                guard LinkText.list(retired, has: entry.key), !removed.contains(where: { LinkText.same($0.key, entry.key) }) else {
                    throw LinkRecord.Failure()
                }
                removed.append(entry)
            }
            guard !removed.isEmpty else { throw LinkRecord.Failure() }
        }
        wipe = try record.whole("wipe")
        pairings = try record.whole("pairings")
        devices = try record.items("devices").map { try DeviceRecord($0) }
        guard retired.count <= Self.maximumRetired, Set(retired).count == retired.count,
              devices.count <= AssistantLink.maximumDevices else { throw LinkRecord.Failure() }
        var keys = Set(retired)
        var epochs = Set<Int64>()
        for device in devices {
            guard keys.insert(device.key).inserted, epochs.insert(device.pairing).inserted,
                  device.pairing <= pairings, device.wipeAcknowledged <= wipe else {
                throw LinkRecord.Failure()
            }
        }
        if let value = record.maybe("pending") {
            let inner = try LinkRecord(value, ["digest", "expires", "attempts"])
            let expires = try inner.whole("expires")
            let (stored, binding) = try LinkAssociation.decodeField(inner, "digest")
            let attempts = try inner.whole("attempts")
            guard let digest = stored.stringValue, LinkHex.isLowerHex(digest, count: 64),
                  (1...Int64(PendingPairing.maximumAttempts)).contains(attempts), expires > 0 else { throw LinkRecord.Failure() }
            pending = PendingPairing(digest: digest, expiresAt: expires, attemptsLeft: Int(attempts), association: binding)
        }
        guard consistentAssociations, record.maybe("bindings") == bindingCheck else { throw LinkRecord.Failure() }
    }

    /// One extra per file, one link per main pairing. A pending replacement
    /// may supersede an earlier offer, never an existing or retired device
    /// key. The same main phone may ask again with a new key: its earlier
    /// device stays until that one pairs, and then makes room for it.
    var consistentAssociations: Bool {
        var associations = devices.compactMap(\.association)
        if let offered = pending?.association {
            guard index(of: offered.device.hex) == nil, !retired.contains(offered.device.hex) else { return false }
            if let earlier = associations.firstIndex(where: {
                $0.mainPhone == offered.mainPhone && $0.computer == offered.computer && $0.target == offered.target
            }) { associations.remove(at: earlier) }
            associations.append(offered)
        }
        guard let first = associations.first else { return true }
        var phones = Set<LinkPublicKey>()
        var epochs = Set<Int64>()
        for association in associations {
            guard association.computer == first.computer, association.target == first.target,
                  phones.insert(association.mainPhone).inserted, epochs.insert(association.mainPairing).inserted else { return false }
        }
        return true
    }

    func index(of key: String) -> Int? {
        devices.firstIndex { LinkText.same($0.key, key) }
    }

    /// The device a main phone has on this extra.
    func device(of mainPhone: LinkPublicKey) -> DeviceRecord? {
        devices.first { $0.association?.mainPhone == mainPhone }
    }
}

/// One entry of the outgoing log: what is transmitted, and the immutable
/// set of devices it is for with the number it has for each (plan §4.7
/// item 4). Devices paired later are never added.
struct OutboxEntry: Sendable {
    struct Recipient: Sendable {
        let key: String
        /// Which pairing of that key: a key that is paired again later is
        /// another device and is owed nothing of this entry.
        let pairing: Int64
        let number: Int64
    }

    /// A message id, or `<message id>.<part>` for a part of a split text.
    static let maximumIDBytes = 80

    let id: String
    /// When it was written, milliseconds: the rumor's time on every resend.
    let at: Int64
    let kind: Int
    let content: String
    /// Every tag except `p` and `seq`.
    let tags: [[String]]
    /// Fixed when the entry is written: `let` once it has left `post`.
    var recipients: [Recipient]

    var json: LinkJSON {
        .object([
            .text("id", id), .number("at", at), .number("kind", Int64(kind)), .text("content", content),
            .init("tags", EventBody.json(tags: tags)),
            .init("to", .array(recipients.map {
                .object([.text("key", $0.key), .number("pairing", $0.pairing), .number("seq", $0.number)])
            })),
        ])
    }

    init(id: String, at: Int64, kind: Int, content: String, tags: [[String]], recipients: [Recipient]) {
        self.id = id
        self.at = at
        self.kind = kind
        self.content = content
        self.tags = tags
        self.recipients = recipients
    }

    init(_ value: LinkJSON) throws {
        let record = try LinkRecord(value, ["id", "at", "kind", "content", "tags", "to"])
        id = try record.text("id")
        guard LinkText.isToken(id, maximumBytes: OutboxEntry.maximumIDBytes) else { throw LinkRecord.Failure() }
        at = try record.whole("at")
        kind = Int(try record.whole("kind"))
        content = try record.text("content")
        tags = try LinkRecord.tags(record.maybe("tags") ?? .null)
        recipients = try record.items("to").map { item in
            let inner = try LinkRecord(item, ["key", "pairing", "seq"])
            let number = try inner.whole("seq")
            guard number >= 1 else { throw LinkRecord.Failure() }
            return Recipient(key: try inner.key("key"), pairing: try inner.whole("pairing"), number: number)
        }
        // A pairing of a device is in the set once.
        for (offset, recipient) in recipients.enumerated() {
            guard !recipients[..<offset].contains(where: { LinkText.same($0.key, recipient.key) && $0.pairing == recipient.pairing }) else {
                throw LinkRecord.Failure()
            }
        }
        // The entry must still be something this build can transmit.
        guard let rumor = try? LinkEnvelope.rumor(
            kind: kind, content: content, sharedTags: tags, number: 1, sentAt: LinkTime(milliseconds: at),
            from: LinkEnvelope.probeKey, to: LinkEnvelope.probeKey),
            (try? LinkEnvelope(rumor: rumor, recipient: LinkEnvelope.probeKey)) != nil else { throw LinkRecord.Failure() }
    }

    /// Whether an entry id is the message `messageID` or one of its parts.
    static func belongs(_ id: String, to messageID: String) -> Bool {
        LinkText.same(id, messageID) || id.utf8.starts(with: Array((messageID + ".").utf8))
    }

    /// The entry's number for this pairing of this device, if it is for it.
    func number(for device: DeviceRecord) -> Int64? {
        recipients.first { LinkText.same($0.key, device.key) && $0.pairing == device.pairing }?.number
    }
}

struct OutboxDocument: Sendable {
    var entries: [OutboxEntry] = []

    func encoded() -> [UInt8] {
        LinkJSON.object([.number("v", 1), .init("entries", .array(entries.map { $0.json }))]).encodedBytes()
    }

    init() {}

    init(bytes: [UInt8]) throws {
        let record = try LinkRecord.document(bytes, ["entries"])
        entries = try record.items("entries").map { try OutboxEntry($0) }
        // An id names one entry, and a number of a device's stream names
        // one entry: two entries that claim the same one cannot both be
        // transmitted.
        var ids: [[UInt8]] = []
        var slots: [[UInt8]] = []
        for entry in entries {
            ids.append(Array(entry.id.utf8))
            for recipient in entry.recipients {
                slots.append(Array("\(recipient.key)/\(recipient.pairing)/\(recipient.number)".utf8))
            }
        }
        guard Set(ids).count == ids.count, Set(slots).count == slots.count else { throw LinkRecord.Failure() }
    }
}

/// The receipt of one numbered item (plan §4.7 items 8 and 9).
struct Receipt: Sendable {
    enum State: Sendable, Equatable {
        /// Recorded; its carrier is not known to be saved.
        case admitted
        /// An effect without a carrier was begun.
        case started
        case settled(ItemOutcome)
    }

    let number: Int64
    /// The item's id (`mid`): the same on every resend.
    let itemID: String
    var state: State
    /// True when the evidence is a stored message or media-buffer entry;
    /// false for an effect (a request, an intercepted sign-in address).
    var hasCarrier: Bool
    /// For a part of a split text: which part of how many. The parts of
    /// a text have consecutive numbers and one item id, so the receipts
    /// alone say which numbers make a group, whatever is in memory.
    var part: Int?
    var partCount: Int?

    var json: LinkJSON {
        var members: [LinkJSON.Member] = [.number("n", number), .text("mid", itemID), .flag("carrier", hasCarrier)]
        if let part, let partCount {
            members.append(.number("part", Int64(part)))
            members.append(.number("of", Int64(partCount)))
        }
        switch state {
        case .admitted: members.append(.text("state", "admitted"))
        case .started: members.append(.text("state", "started"))
        case .settled(let outcome):
            members.append(.text("state", "settled"))
            members.append(.init("outcome", outcome.json))
        }
        return .object(members)
    }

    init(number: Int64, itemID: String, state: State, hasCarrier: Bool, part: Int? = nil, partCount: Int? = nil) {
        self.number = number
        self.itemID = itemID
        self.state = state
        self.hasCarrier = hasCarrier
        self.part = part
        self.partCount = partCount
    }

    init(_ value: LinkJSON) throws {
        let record = try LinkRecord(value, ["n", "mid", "carrier", "part", "of", "state", "outcome"])
        if record.maybe("part") != nil || record.maybe("of") != nil {
            let index = try record.whole("part")
            let count = try record.whole("of")
            guard index >= 1, count >= 2, index <= count, count <= Int64(LinkEnvelope.maximumParts) else { throw LinkRecord.Failure() }
            part = Int(index)
            partCount = Int(count)
        } else {
            part = nil
            partCount = nil
        }
        number = try record.whole("n")
        itemID = try record.text("mid")
        guard number >= 1, LinkText.isToken(itemID, maximumBytes: 64), case .bool(let carrier)? = record.maybe("carrier") else {
            throw LinkRecord.Failure()
        }
        hasCarrier = carrier
        state = try Receipt.state(record)
        // Only a text is split, and a text has a carrier.
        guard part == nil || carrier else { throw LinkRecord.Failure() }
    }

    static func state(_ record: LinkRecord) throws -> State {
        let word = try record.text("state")
        if LinkText.same(word, "admitted"), record.maybe("outcome") == nil { return .admitted }
        if LinkText.same(word, "started"), record.maybe("outcome") == nil { return .started }
        guard LinkText.same(word, "settled"), let outcome = record.maybe("outcome") else { throw LinkRecord.Failure() }
        return .settled(try ItemOutcome(record: try LinkRecord(outcome, ["k", "ok", "code"])))
    }
}

/// One phone's incoming stream in one wipe generation (plan §4.7 items 7
/// and 12).
struct DeviceLedger: Sendable {
    let key: String
    /// The pairing the ledger belongs to: a key paired again starts anew.
    let pairing: Int64
    var generation: Int64
    /// The highest contiguous settled number. Its receipts are compacted
    /// to this number alone.
    var accepted: Int64 = 0
    /// The highest admitted number: admission runs ahead of settling.
    var admitted: Int64 = 0
    /// One receipt for every number in `accepted+1 ... admitted`.
    var receipts: [Receipt] = []

    var json: LinkJSON {
        .object([
            .text("key", key), .number("pairing", pairing), .number("gen", generation), .number("accepted", accepted),
            .number("admitted", admitted),
            .init("receipts", .array(receipts.map { $0.json })),
        ])
    }

    init(key: String, pairing: Int64, generation: Int64) {
        self.key = key
        self.pairing = pairing
        self.generation = generation
    }

    init(_ value: LinkJSON) throws {
        let record = try LinkRecord(value, ["key", "pairing", "gen", "accepted", "admitted", "receipts"])
        key = try record.key("key")
        pairing = try record.whole("pairing")
        generation = try record.whole("gen")
        accepted = try record.whole("accepted")
        admitted = try record.whole("admitted")
        receipts = try record.items("receipts").map { try Receipt($0) }
        guard accepted <= admitted, receipts.count == Int(admitted - accepted) else { throw LinkRecord.Failure() }
        for (offset, receipt) in receipts.enumerated() where receipt.number != accepted + 1 + Int64(offset) {
            throw LinkRecord.Failure()
        }
    }

    func index(of number: Int64) -> Int? {
        guard number > accepted, number <= admitted else { return nil }
        return receipts.firstIndex { $0.number == number }
    }

    /// Moves `accepted` over every settled receipt at the front and drops
    /// those receipts (plan §4.7 item 12).
    mutating func advance() {
        var settled = 0
        for receipt in receipts {
            guard case .settled = receipt.state else { break }
            settled += 1
        }
        accepted += Int64(settled)
        receipts.removeFirst(settled)
    }
}

/// The record of an unnumbered mutation, by request id (plan §4.7 item
/// 14). It holds the id, the type and the outcome: never a field of the
/// request, so never a secret.
struct RequestRecord: Sendable {
    let key: String
    let pairing: Int64
    let id: String
    let type: String
    var state: Receipt.State
    /// The wipe generation the request was run under: a wipe drops the
    /// records of every older generation (plan §11.5), whichever of its
    /// files a crash left behind.
    let generation: Int64
    /// The request's deadline, in seconds: the time the phone issued it
    /// (the same in every copy, inside the seal) plus the request
    /// lifetime. From then on no copy is run, so from then on the record
    /// is not needed. It never changes.
    let deadline: Int64

    var json: LinkJSON {
        var members: [LinkJSON.Member] = [
            .text("key", key), .number("pairing", pairing), .text("id", id), .text("type", type), .number("gen", generation),
            .number("deadline", deadline),
        ]
        if case .settled(let outcome) = state {
            members.append(.text("state", "settled"))
            members.append(.init("outcome", outcome.json))
        } else {
            members.append(.text("state", "started"))
        }
        return .object(members)
    }

    init(key: String, pairing: Int64, id: String, type: String, state: Receipt.State, generation: Int64, deadline: Int64) {
        self.key = key
        self.pairing = pairing
        self.id = id
        self.type = type
        self.state = state
        self.generation = generation
        self.deadline = deadline
    }

    init(_ value: LinkJSON) throws {
        let record = try LinkRecord(value, ["key", "pairing", "id", "type", "gen", "deadline", "state", "outcome"])
        key = try record.key("key")
        pairing = try record.whole("pairing")
        id = try record.text("id")
        type = try record.text("type")
        generation = try record.whole("gen")
        deadline = try record.whole("deadline")
        state = try Receipt.state(record)
        // A record is of a request that can be one outside the numbered
        // stream, and was at least begun.
        guard LinkText.isToken(id, maximumBytes: 64), let known = ControlType.named(type), ControlType.recorded.contains(known),
              state != .admitted else {
            throw LinkRecord.Failure()
        }
    }
}

/// How far a phone's request records have been dropped: the latest
/// deadline among them. A request of that phone whose deadline is not
/// later may have had a record that is gone, so it is never run; one that
/// was issued after every request already forgotten has a later deadline.
/// No clock is involved. Saved in the same write as the dropping.
struct RequestMark: Sendable {
    let key: String
    let pairing: Int64
    var through: Int64

    var json: LinkJSON {
        .object([.text("key", key), .number("pairing", pairing), .number("through", through)])
    }
}

struct ReceiptsDocument: Sendable {
    var devices: [DeviceLedger] = []
    var requests: [RequestRecord] = []
    var marks: [RequestMark] = []

    func encoded() -> [UInt8] {
        LinkJSON.object([
            .number("v", 1), .init("devices", .array(devices.map { $0.json })),
            .init("requests", .array(requests.map { $0.json })), .init("dropped", .array(marks.map { $0.json })),
        ]).encodedBytes()
    }

    /// The mark of this pairing of this device; 0 when nothing was dropped.
    func droppedThrough(_ key: String, _ pairing: Int64) -> Int64 {
        marks.first { LinkText.same($0.key, key) && $0.pairing == pairing }?.through ?? 0
    }

    mutating func raiseMark(_ key: String, _ pairing: Int64, to deadline: Int64) {
        if let index = marks.firstIndex(where: { LinkText.same($0.key, key) && $0.pairing == pairing }) {
            marks[index].through = max(marks[index].through, deadline)
        } else {
            marks.append(RequestMark(key: key, pairing: pairing, through: deadline))
        }
    }

    init() {}

    init(bytes: [UInt8]) throws {
        let record = try LinkRecord.document(bytes, ["devices", "requests", "dropped"])
        devices = try record.items("devices").map { try DeviceLedger($0) }
        requests = try record.items("requests").map { try RequestRecord($0) }
        marks = try record.items("dropped").map { item in
            let inner = try LinkRecord(item, ["key", "pairing", "through"])
            return RequestMark(key: try inner.key("key"), pairing: try inner.whole("pairing"), through: try inner.whole("through"))
        }
        for (offset, mark) in marks.enumerated() {
            guard !marks[..<offset].contains(where: { LinkText.same($0.key, mark.key) && $0.pairing == mark.pairing }) else {
                throw LinkRecord.Failure()
            }
        }
        var keys: [String] = []
        for ledger in devices {
            guard !LinkText.list(keys, has: ledger.key) else { throw LinkRecord.Failure() }
            keys.append(ledger.key)
        }
        // One record for a request id of a device.
        for (offset, request) in requests.enumerated() {
            guard !requests[..<offset].contains(where: { LinkText.same($0.key, request.key) && LinkText.same($0.id, request.id) }) else {
                throw LinkRecord.Failure()
            }
        }
    }

    func index(of key: String) -> Int? {
        devices.firstIndex { LinkText.same($0.key, key) }
    }

    func request(_ key: String, _ id: String) -> Int? {
        requests.firstIndex { LinkText.same($0.key, key) && LinkText.same($0.id, id) }
    }
}
