import BrigliaLink
import Foundation
import NIOCore
import NIOHTTP1
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Stage S11 of the phone channel (plan §3.4, §7.1, §14.1 row S11, P9):
/// delivery supervision.
///
/// - **The fallback.** A message Briglia sends to the app chat without
///   being asked (a reminder, a finished job, an alert) that no phone has
///   acknowledged after `fallbackSeconds` (10 minutes), or that no relay
///   accepted within `unacceptedSeconds` (2 minutes, judged only by the
///   process and the relay set that published it), is handed **once** to
///   Telegram's own send path, marked `fallbackMark`, if Telegram is
///   paired. A reply to a phone's message never falls back. The phone's
///   copy is still delivered when the phone comes back.
/// - **At most once.** The record of each such message is durable (its
///   class, its deadline, the phones and numbers it went to, and whether
///   the fallback was handed over). The attempt is recorded first (the
///   record says "handed"), then the text is handed to Telegram's send
///   path, which keeps its own retries and parking. A crash in between
///   loses that one fallback; it is never repeated.
/// - **Pings.** When something durable is written for a phone that is not
///   present (no wrap heard for `absentSeconds`, or it said it went to the
///   background), or that has not acknowledged it after
///   `acknowledgeSeconds`, the push endpoint is asked to wake it: at most
///   one ping every `pingSpacingSeconds` per phone (a burst is one ping),
///   only for a phone that registered (`push_register`), and only when a
///   push endpoint is configured (none is in this build: the Worker of
///   plan §7.2 does not exist yet; tests use a fake on loopback).
///
/// The one switch and the constants are here, as the plan says (P9): the
/// fallback is switched off by `fallbackToTelegram = false`, and its delay
/// is `fallbackSeconds`.
enum PhoneDelivery {
    /// The switch of the fallback to Telegram (plan §16.2 P9).
    static let fallbackToTelegram = true
    /// The one delay constant of the fallback.
    static let fallbackSeconds: Int64 = 600
    /// No relay accepted it in this long: it falls back early.
    static let unacceptedSeconds: Int64 = 120
    /// A phone not heard for this long is not present (plan §7.1).
    static let absentSeconds: Int64 = 40
    /// A present phone that has not acknowledged in this long is pinged.
    static let acknowledgeSeconds: Int64 = 5
    /// At most one ping every this many seconds per phone.
    static let pingSpacingSeconds: Int64 = 3
    static let pingTimeoutSeconds: Int64 = 10
    /// A record whose fallback could not be handed (Telegram was not
    /// paired) is kept this long after its deadline, then dropped.
    static let keepUnhandedSeconds: Int64 = 24 * 3600
    static let maximumRecords = 256
    /// A longer text is cut (with a note) in the record and the fallback.
    static let maximumTextBytes = 32_000
    static let fallbackMark = "(your phone app has not picked this up)"
    /// The production push endpoint (plan §7.2, owned by Perma Evidence
    /// SA): the wake-ping Worker (deployed 2026-11-29). A test or a lab
    /// never has one (`PhoneLinkService.Configuration.pushEndpoint`). The
    /// owner may replace it on this computer (`briglia phone push set`,
    /// `pushOverrideFileName`); a phone never can: `push_register` names no
    /// destination (phone polish plan v3 §2).
    static let productionPushEndpoint: String? = "https://briglia-push.permaevidence.workers.dev"

    /// The local override of the push endpoint, in the profile's data
    /// folder: a JSON string, written only by `briglia phone push set`.
    nonisolated static let pushOverrideFileName = "phone-push-endpoint.json"

    /// An address the push endpoint may be: `https://`, a DNS host name
    /// (no IP literal), port 443, no path but `/`, no query, fragment or
    /// user information. BlobHTTP's address checks still apply when it is
    /// dialled.
    nonisolated static func pushEndpoint(_ text: String) -> BlobEndpoint? {
        guard let endpoint = try? BlobEndpoint(url: text), endpoint.usesTLS, endpoint.port == 443, endpoint.path == "/",
              BlobAddress(literal: endpoint.host) == nil, endpoint.host.contains(".") else { return nil }
        return endpoint
    }

    /// Where pings go in production, and why: the default, the owner's
    /// override, or the default because the override cannot be used (said,
    /// never shown as if chosen). Read (and the override revalidated) each
    /// time a production phone link is configured.
    struct PushChoice: Equatable {
        enum Source: Equatable { case standard, own, unusableOverride(String) }
        var endpoint: BlobEndpoint?
        var source: Source
        var label: String {
            switch source {
            case .standard: return "default"
            case .own: return "set by you"
            case .unusableOverride(let why): return "default; your push setting cannot be used: \(why)"
            }
        }
    }

    nonisolated static func pushChoice(in directory: URL) -> PushChoice {
        let standard = productionPushEndpoint.flatMap(pushEndpoint)
        switch pushOverride(in: directory) {
        case .none: return PushChoice(endpoint: standard, source: .standard)
        case .unusable(let why): return PushChoice(endpoint: standard, source: .unusableOverride(why))
        case .value(let text):
            guard let own = pushEndpoint(text) else {
                return PushChoice(endpoint: standard, source: .unusableOverride("\(text) is not an https address of a host name"))
            }
            return PushChoice(endpoint: own, source: .own)
        }
    }

    enum PushOverride: Equatable { case none, value(String), unusable(String) }

    nonisolated static func pushOverride(in directory: URL) -> PushOverride {
        let url = directory.appendingPathComponent(pushOverrideFileName)
        var information = stat()
        if lstat(url.path, &information) != 0 { return errno == ENOENT ? .none : .unusable("\(pushOverrideFileName) cannot be read") }
        guard (information.st_mode & S_IFMT) == S_IFREG, let data = try? Data(contentsOf: url),
              let text = try? JSONDecoder().decode(String.self, from: data) else {
            return .unusable("\(pushOverrideFileName) is damaged")
        }
        return .value(text)
    }

    nonisolated static func savePushOverride(_ text: String?, in directory: URL) throws {
        let url = directory.appendingPathComponent(pushOverrideFileName)
        guard let text else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try PrivateStorage.writeAtomically(try JSONEncoder().encode(text), to: url, mode: 0o600)
    }

    /// The shape of a registration worth a ping (the Worker's own spelling,
    /// docs/CONTRACT.md): a lower-case hex token of 64 to 200 characters, a
    /// capability `v1.<day>.<mac>` with a day without leading zeros and a
    /// 43-character base64url MAC whose two unused low bits are zero, and
    /// one of the two environments. A shape filter: whether it is genuine
    /// is the Worker's to say.
    nonisolated static func pingable(_ registration: PhonePushRegistration) -> Bool {
        let token = Array(registration.token.utf8)
        guard (64...200).contains(token.count), token.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else { return false }
        guard registration.environment == "production" || registration.environment == "sandbox" else { return false }
        let parts = registration.capability.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v1" else { return false }
        let day = Array(parts[1].utf8), mac = Array(parts[2].utf8)
        guard (1...9).contains(day.count), day.allSatisfy({ (0x30...0x39).contains($0) }), day.count == 1 || day[0] != 0x30 else { return false }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        guard mac.count == 43, let last = mac.last, let lastValue = alphabet.firstIndex(of: last),
              mac.allSatisfy({ alphabet.contains($0) }) else { return false }
        return lastValue & 0b11 == 0
    }

    /// Task-local: the text being handed to the app chat answers a
    /// phone's message (a reply, which never falls back). Set by the
    /// assistant around a reply's send; everything else the channel is
    /// handed through `sendText` is Briglia-initiated.
    @TaskLocal static var answeringPhone = false

    static func fallbackText(_ text: String) -> String { text + "\n\n" + fallbackMark }

    static func bounded(_ text: String) -> String {
        guard text.utf8.count > maximumTextBytes else { return text }
        var cut = text
        while cut.utf8.count > maximumTextBytes - 64 { cut.removeLast() }
        return cut + "\n… (cut: the whole text is in the app chat)"
    }
}

/// The rules a host runs under: the constants in production; a selftest
/// may switch the fallback off.
struct PhoneDeliveryRules: Sendable, Equatable {
    var fallback = PhoneDelivery.fallbackToTelegram
    var fallbackSeconds = PhoneDelivery.fallbackSeconds
    var unacceptedSeconds = PhoneDelivery.unacceptedSeconds
    var absentSeconds = PhoneDelivery.absentSeconds
    var acknowledgeSeconds = PhoneDelivery.acknowledgeSeconds
    var pingSpacingSeconds = PhoneDelivery.pingSpacingSeconds
}

// MARK: The files

/// The host's own files of stage S11, in the profile's data folder, mode
/// 0600, written atomically and durably. They are not the link's files: a
/// failure here never makes the link's files "not known".
final class PhoneSideFiles: @unchecked Sendable {
    static let deliveryFileName = "phone-delivery.json"
    static let pushFileName = "phone-push.json"
    static let relayStateFileName = "phone-relay-state.json"
    static let all = [deliveryFileName, pushFileName, relayStateFileName]

    let directory: URL
    private let lock = NSLock()
    private var failed = 0
    private var faults: [String: Int] = [:]
    private var skips: [String: Int] = [:]
    private var unreadable: Set<String> = []

    init(directory: URL) { self.directory = directory }

    private func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    var failedSaves: Int { lock.withLock { failed } }

    func read(_ name: String) -> PhoneLinkStored<[UInt8]> {
        if lock.withLock({ unreadable.contains(name) }) { return .unreadable }
        var information = stat()
        if lstat(url(name).path, &information) != 0 { return errno == ENOENT ? .absent : .unreadable }
        guard let data = try? Data(contentsOf: url(name)) else { return .unreadable }
        return .value(Array(data))
    }

    func write(_ name: String, _ bytes: [UInt8]) throws {
        let injected: Bool = lock.withLock {
            if let skip = skips[name] {
                if skip <= 1 { skips[name] = nil } else { skips[name] = skip - 1 }
                return false
            }
            guard let left = faults[name] else { return false }
            if left <= 1 { faults[name] = nil } else { faults[name] = left - 1 }
            return true
        }
        do {
            if injected { throw PhoneLinkDisk.Injected() }
            _ = try PrivateStorage.writeAtomicallyPhased(Data(bytes), to: url(name), mode: 0o600)
        } catch {
            lock.withLock { failed += 1 }
            throw error
        }
    }

    func remove(_ name: String) throws {
        if unlink(url(name).path) != 0, errno != ENOENT { throw PhoneLinkDisk.Injected() }
        try PrivateStorage.fsyncDirectory(directory.path)
    }

    /// Selftests only: the next `count` saves of `name` fail (the file is
    /// unchanged), after `skip` saves that succeed (Codex S11 round 2: the
    /// second save of a relay change, its rollback).
    func failSavesForTesting(of name: String, count: Int = 1, skip: Int = 0) {
        lock.withLock {
            faults[name] = count
            skips[name] = skip > 0 ? skip : nil
        }
    }
    func setUnreadableForTesting(_ name: String, _ on: Bool) {
        lock.withLock { if on { unreadable.insert(name) } else { unreadable.remove(name) } }
    }

    func load<T: Decodable>(_ type: T.Type, _ name: String, empty: T) -> T? {
        switch read(name) {
        case .absent: return empty
        case .unreadable: return nil
        case .value(let bytes): return try? JSONDecoder().decode(T.self, from: Data(bytes))
        }
    }

    func save<T: Encodable>(_ value: T, _ name: String) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return false }
        return (try? write(name, Array(data))) != nil
    }
}

/// One phone an entry was written for, and its number there.
struct PhoneRecipient: Codable, Equatable, Sendable {
    var key: String
    var pairing: Int64
    var number: Int64
}

/// A Briglia-initiated message under supervision.
struct PhoneDeliveryRecord: Codable, Equatable, Sendable {
    /// Always "initiated": a reply is never recorded (it never falls back).
    var kind: String
    var mid: String
    /// When it was written (milliseconds).
    var at: Int64
    /// When it falls back if no phone acknowledged it (seconds).
    var deadline: Int64
    var text: String
    var phones: [PhoneRecipient]
    /// The link's wipe generation it was written under: a record of before
    /// a wipe never falls back after it (its text was the user's data).
    var wipe: Int64
    /// The fallback was handed over (the commit point of the attempt).
    var handed: Bool
}

struct PhoneDeliveryDocument: Codable, Equatable {
    var v = 1
    var records: [PhoneDeliveryRecord] = []
}

/// A phone's push registration (plan §7.1), for the phone's current
/// pairing only.
struct PhonePushRegistration: Codable, Equatable, Sendable, CustomStringConvertible {
    var key: String
    var pairing: Int64
    var token: String
    var capability: String
    var environment: String
    var at: Int64
    var notificationRoute: String? = nil

    var description: String { "PhonePushRegistration(redacted)" }

    static func validRoute(_ value: String?) -> String? {
        guard let value, value.utf8.count == 32, LinkHex.decode(value) != nil else { return nil }
        return value
    }
}

extension PhonePushRegistration {
    /// A damaged optional hint must not disable otherwise usable phones.
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        key = try fields.decode(String.self, forKey: .key)
        pairing = try fields.decode(Int64.self, forKey: .pairing)
        token = try fields.decode(String.self, forKey: .token)
        capability = try fields.decode(String.self, forKey: .capability)
        environment = try fields.decode(String.self, forKey: .environment)
        at = try fields.decode(Int64.self, forKey: .at)
        notificationRoute = Self.validRoute(try? fields.decode(String.self, forKey: .notificationRoute))
    }
}

struct PhonePushDocument: Codable, Equatable {
    var v = 1
    var phones: [PhonePushRegistration] = []

    static func registrations(in files: PhoneSideFiles) -> [PhonePushRegistration]? {
        switch files.read(PhoneSideFiles.pushFileName) {
        case .absent: return []
        case .unreadable: return nil
        case .value(let bytes):
            // JSONDecoder alone can silently pick one of two duplicate keys.
            guard (try? LinkJSON.parse(bytes: bytes, maximumBytes: bytes.count)) != nil,
                  let document = try? JSONDecoder().decode(Self.self, from: Data(bytes)),
                  document.v == 1 else { return nil }
            return document.phones
        }
    }
}

/// An address the relay connections keep although it is not in the relay
/// list any more (plan §4.5; Codex S6: "keep the relay addresses owed to
/// removed phones").
struct PhoneKeptRelay: Codable, Equatable, Sendable {
    /// `announced`: the paired phones were told a new set; kept until the
    /// newest announcement was acknowledged by each of them (or the phone
    /// is no longer paired under that pairing). `farewell`: a phone that
    /// was removed and is still told so was told this address; kept while
    /// a removed phone is still told. Either way at most `until`.
    var reason: String
    var address: String
    var until: Int64
}

/// A new relay set announced to the paired phones (plan §4.5): the
/// numbered `relays {version, set}` entry `mid`, written on the old set.
/// `phones` is nil until the entry is known to be in the outgoing log;
/// then the number each phone must acknowledge.
struct PhoneRelayAnnouncement: Codable, Equatable, Sendable {
    var mid: String
    var version: Int64
    var set: [String]
    var phones: [PhoneRecipient]?
}

struct PhoneRelayStateDocument: Codable, Equatable {
    var v = 1
    /// The list was chosen with `briglia phone relays add/remove` (a new
    /// code with no phone paired names it, not the default set).
    var custom = false
    /// The version of the last set announced (`relays {version, set}`).
    var version: Int64 = 1
    var kept: [PhoneKeptRelay] = []
    /// The newest announcement not acknowledged by every phone yet.
    var announcement: PhoneRelayAnnouncement?
    /// (0.2.80) A random identity, given when the document is first
    /// written for a phone's evidence (`PhoneLinkConfirmations`): a lost
    /// file comes back without it, so its version cannot pass for an old
    /// one. Older versions ignore it.
    var id: String?
}

// MARK: The supervisor

/// The supervisor's memory and its durable records. Owned by the host
/// (`PhoneLinkService`), on the main actor, and given everything it looks
/// at: it reads no link file and transmits nothing.
@MainActor
final class PhoneDeliverySupervisor {
    let files: PhoneSideFiles
    var rules: PhoneDeliveryRules

    /// Nil: the file cannot be read (nothing is supervised, nothing falls
    /// back, nothing is dropped; counted).
    private(set) var records: [PhoneDeliveryRecord]? = []
    private(set) var push: [PhonePushRegistration]? = []
    private(set) var relayState: PhoneRelayStateDocument? = PhoneRelayStateDocument()

    struct Counts: Equatable, Sendable {
        var supervised = 0
        var unsupervised = 0
        var pickedUp = 0
        var handed = 0
        var notHanded = 0
        var expired = 0
        var droppedHanded = 0
        /// The record file read again after its records were not known.
        var reloads = 0
        var early = 0
        var pings = 0
        var pingFailures = 0
        var pingsCoalesced = 0
        var pingsNoToken = 0
        var pingsNoEndpoint = 0
        var registrations = 0
        var registrationsRefused = 0
        /// Registrations saved (answered `ok`) whose shape no ping is sent
        /// for (`PhoneDelivery.pingable`): each counted once, not per look.
        var registrationsUnpingable = 0
    }
    private(set) var counts = Counts()
    /// The registrations already counted as not pingable (memory only).
    private var unpingable: Set<String> = []

    // Memory only.
    /// For the 2-minute rule: the rumors a record's entry was published
    /// as, and the relay set that published them.
    private var fresh: [String: (rumors: [String], set: Int)] = [:]
    private var asked: Set<String> = []
    private var early: Set<String> = []
    private var seen: [String: Int64] = [:]
    /// (Codex S11 round 1, R4) Per present phone, the 5-second deadlines
    /// of the entries it has not acknowledged, oldest first: each covers
    /// the entries up to `number`. A later entry never moves an earlier
    /// deadline. Bounded: when full, a later entry joins the newest slot
    /// (whose deadline is earlier than its own), so an overflow pings
    /// earlier, never later.
    private var checkAt: [String: [(at: LinkTime, number: Int64)]] = [:]
    nonisolated static let maximumDeadlines = 16
    private var due: Set<String> = []
    private var lastPing: [String: LinkTime] = [:]
    private var presenceState: [String: String] = [:]
    var lastPingOK: Bool?

    init(files: PhoneSideFiles, rules: PhoneDeliveryRules) {
        self.files = files
        self.rules = rules
    }

    /// At every recovery of the link: the files are read again, and what
    /// the memory said about pings is let go (the baseline is taken again
    /// at the first look, so what is still owed after a restart is pinged
    /// for). A record that says "handed" is dropped and never handed
    /// again.
    func load() {
        records = readRecords()
        push = PhonePushDocument.registrations(in: files)
        let state = files.load(PhoneRelayStateDocument.self, PhoneSideFiles.relayStateFileName, empty: PhoneRelayStateDocument())
        relayState = (state?.v == 1) ? state : nil
        fresh = [:]
        asked = []
        early = []
        seen = [:]
        checkAt = [:]
        due = []
    }

    // MARK: Records

    /// The record file as the supervisor may use it: a record that says
    /// "handed" is dropped (and the file saved without it); nil when the
    /// file cannot be read or is not one this build knows.
    private func readRecords() -> [PhoneDeliveryRecord]? {
        guard var document = files.load(PhoneDeliveryDocument.self, PhoneSideFiles.deliveryFileName, empty: PhoneDeliveryDocument()),
              document.v == 1 else { return nil }
        let handed = document.records.filter(\.handed).count
        if handed > 0 {
            counts.droppedHanded += handed
            document.records.removeAll(where: \.handed)
            _ = files.save(document, PhoneSideFiles.deliveryFileName)
        }
        return document.records
    }

    /// Each look, while the records are not known (a save that removed
    /// them failed, or the file could not be read): the file is read
    /// again. Records of an earlier wipe generation that are read back
    /// are dropped by `review`; a file that still cannot be read stays
    /// unknown and is never overwritten.
    func reloadRecordsIfUnknown() {
        guard records == nil, let read = readRecords() else { return }
        records = read
        counts.reloads += 1
    }

    /// A Briglia-initiated text was written for these phones (the commit of
    /// its entry is done): its record is saved. A save that fails leaves
    /// the text unsupervised (counted): the phone's copy is unaffected.
    func supervise(mid: String, text: String, at: LinkTime, phones: [PhoneRecipient], wipe: Int64, rumors: [String], set: Int) {
        guard !phones.isEmpty else { return }
        guard var list = records else {
            counts.unsupervised += 1
            return
        }
        list.append(PhoneDeliveryRecord(
            kind: "initiated", mid: mid, at: at.milliseconds, deadline: at.seconds + rules.fallbackSeconds,
            text: PhoneDelivery.bounded(text), phones: phones, wipe: wipe, handed: false))
        if list.count > PhoneDelivery.maximumRecords {
            list.removeFirst(list.count - PhoneDelivery.maximumRecords)
            counts.expired += 1
        }
        guard files.save(PhoneDeliveryDocument(records: list), PhoneSideFiles.deliveryFileName) else {
            counts.unsupervised += 1
            return
        }
        records = list
        counts.supervised += 1
        if set > 0 { fresh[mid] = (rumors, set) }
    }

    /// Whether a phone of the record took the entry (acknowledged it, or
    /// let it go by the 30-day rule or a wipe: then it is not owed).
    static func pickedUp(_ record: PhoneDeliveryRecord, _ devices: [LinkDevice]) -> Bool {
        record.phones.contains { recipient in
            guard let device = devices.first(where: { LinkText.same($0.key.hex, recipient.key) && $0.pairingGeneration == recipient.pairing })
            else { return false }
            return device.acknowledged >= recipient.number
        }
    }

    /// The records whose 2-minute look is due: published in this process by
    /// the relay set that is the host's now, not yet picked up.
    func unacceptedLooks(now: LinkTime, set: Int) -> [(mid: String, rumors: [String])] {
        guard let records else { return [] }
        var out: [(String, [String])] = []
        for record in records where !record.handed && !asked.contains(record.mid) {
            guard let published = fresh[record.mid] else { continue }
            guard record.at / 1000 + rules.unacceptedSeconds <= now.seconds else { continue }
            asked.insert(record.mid)
            guard published.set == set else { continue }
            out.append((record.mid, published.rumors))
        }
        return out
    }

    /// Selftests: the rumors the 2-minute rule looks for, by record.
    var freshRumorsForTesting: [[String]] { (records ?? []).compactMap { fresh[$0.mid]?.rumors } }

    /// No relay accepted it in time: it falls back at the next look.
    func markUnaccepted(_ mid: String) {
        guard records?.contains(where: { $0.mid == mid }) == true else { return }
        early.insert(mid)
        counts.early += 1
    }

    /// One look at the records. `telegram`: a fallback can be handed now;
    /// `hand` hands one (after its attempt is saved).
    func review(now: LinkTime, devices: [LinkDevice], wipe: Int64, telegram: Bool, hand: (String) -> Void) {
        guard var list = records, !list.isEmpty else { return }
        var changed = false
        var index = 0
        while index < list.count {
            let record = list[index]
            if record.wipe != wipe {
                // Written before a wipe (or a reset): never handed.
                list.remove(at: index)
                counts.expired += 1
                changed = true
                continue
            }
            if Self.pickedUp(record, devices) {
                list.remove(at: index)
                counts.pickedUp += 1
                changed = true
                continue
            }
            let due = now.seconds >= record.deadline || early.contains(record.mid)
            guard due else {
                index += 1
                continue
            }
            if !rules.fallback || now.seconds >= record.deadline + PhoneDelivery.keepUnhandedSeconds {
                list.remove(at: index)
                counts.expired += 1
                changed = true
                continue
            }
            guard telegram else {
                // Telegram is not paired (or not registered yet, at a
                // start): kept, and looked at again.
                index += 1
                continue
            }
            // The attempt first, then the hand-over: a crash in between
            // loses this one fallback and never repeats it.
            var attempt = list
            attempt[index].handed = true
            guard files.save(PhoneDeliveryDocument(records: attempt), PhoneSideFiles.deliveryFileName) else {
                counts.notHanded += 1
                index += 1
                continue
            }
            hand(PhoneDelivery.fallbackText(record.text))
            counts.handed += 1
            attempt.remove(at: index)
            list = attempt
            early.remove(record.mid)
            fresh[record.mid] = nil
            changed = true
        }
        if changed {
            // Best effort. What stays in the file is decided again at the
            // next load: a handed record is dropped there and never handed
            // again; a picked-up or expired one is found so again.
            _ = files.save(PhoneDeliveryDocument(records: list), PhoneSideFiles.deliveryFileName)
            records = list
        }
    }

    /// `/deleteuserdata`: the texts under supervision are the user's data;
    /// none of them falls back after the wipe. When the file cannot be
    /// saved empty, the records are not known in memory (nothing is
    /// handed) until the next look reads the file again
    /// (`reloadRecordsIfUnknown`): what it still holds is of the earlier
    /// wipe generation and is dropped by `review`.
    @discardableResult
    func forgetRecords() -> Bool {
        fresh = [:]
        early = []
        asked = []
        let ok = files.save(PhoneDeliveryDocument(), PhoneSideFiles.deliveryFileName)
        records = ok ? [] : nil
        return ok
    }

    // MARK: Push registration and presence

    func register(device: LinkDevice, token: String, capability: String, environment: String,
                  notificationRoute: String? = nil, now: LinkTime) -> Bool {
        guard var list = push, PhonePushRegistration.validRoute(notificationRoute) == notificationRoute else {
            counts.registrationsRefused += 1
            return false
        }
        list.removeAll { LinkText.same($0.key, device.key.hex) }
        list.append(PhonePushRegistration(
            key: device.key.hex, pairing: device.pairingGeneration, token: token, capability: capability, environment: environment,
            at: now.seconds, notificationRoute: notificationRoute))
        guard files.save(PhonePushDocument(phones: list), PhoneSideFiles.pushFileName) else {
            // A directory barrier can fail after replacement. Never keep
            // sending the previous registration when the file has moved on.
            push = PhonePushDocument.registrations(in: files)
            counts.registrationsRefused += 1
            return false
        }
        push = list
        counts.registrations += 1
        return true
    }

    func registration(for device: LinkDevice) -> PhonePushRegistration? {
        guard let matches = push?.filter({ LinkText.same($0.key, device.key.hex) && $0.pairing == device.pairingGeneration }),
              matches.count == 1 else { return nil }
        return matches.first
    }

    /// Registrations of phones no longer paired under that pairing go.
    func dropUnpaired(_ devices: [LinkDevice], preserving: Set<String> = []) {
        guard let list = push else { return }
        let kept = list.filter { registration in
            preserving.contains(registration.key) || devices.contains { LinkText.same($0.key.hex, registration.key) && $0.pairingGeneration == registration.pairing }
        }
        if kept.count != list.count, files.save(PhonePushDocument(phones: kept), PhoneSideFiles.pushFileName) { push = kept }
        for key in Array(seen.keys) where !devices.contains(where: { LinkText.same($0.key.hex, key) }) {
            seen[key] = nil
            checkAt[key] = nil
            due.remove(key)
            presenceState[key] = nil
        }
    }

    func notePresence(_ device: LinkPublicKey, state: String) {
        presenceState[device.hex] = state
    }

    /// The app said that it is in front, and not since that it left.
    func isOpen(_ device: LinkPublicKey) -> Bool { presenceState[device.hex] == "active" }

    func isPresent(_ device: LinkDevice, heard: LinkTime?, now: LinkTime) -> Bool {
        if let state = presenceState[device.key.hex], state == "background" || state == "away" { return false }
        guard let heard else { return false }
        return heard.adding(seconds: rules.absentSeconds) >= now
    }

    /// Which phones to ping now (plan §7.1). `heard`: when each phone was
    /// last heard in this run. `endpoint`: a push endpoint is configured.
    func pings(now: LinkTime, devices: [LinkDevice], heard: [String: LinkTime], endpoint: Bool) -> [PhonePushRegistration] {
        var out: [PhonePushRegistration] = []
        for device in devices {
            let key = device.key.hex
            let settled = max(device.acknowledged, device.floor, device.cutoff)
            guard device.counter > settled else {
                due.remove(key)
                checkAt[key] = nil
                seen[key] = device.counter
                continue
            }
            // The first look after a start: everything still owed is new.
            let before = seen[key] ?? settled
            if device.counter > before {
                seen[key] = device.counter
                if isPresent(device, heard: heard[key], now: now) {
                    checkAt[key] = Self.addDeadline(checkAt[key] ?? [], number: device.counter, at: now.adding(seconds: rules.acknowledgeSeconds))
                } else {
                    due.insert(key)
                }
            }
            if let deadlines = checkAt[key] {
                let looked = Self.lookDeadlines(deadlines, settled: settled, now: now)
                checkAt[key] = looked.left.isEmpty ? nil : looked.left
                if looked.due { due.insert(key) }
            }
            guard due.contains(key) else { continue }
            if let last = lastPing[key], last.adding(seconds: rules.pingSpacingSeconds) > now {
                counts.pingsCoalesced += 1
                continue
            }
            due.remove(key)
            guard let registration = registration(for: device) else {
                counts.pingsNoToken += 1
                continue
            }
            guard PhoneDelivery.pingable(registration) else {
                let identity = registration.key + "|" + String(registration.pairing) + "|" + registration.token + "|" + registration.capability
                if unpingable.insert(identity).inserted { counts.registrationsUnpingable += 1 }
                continue
            }
            guard endpoint else {
                counts.pingsNoEndpoint += 1
                continue
            }
            lastPing[key] = now
            counts.pings += 1
            out.append(registration)
        }
        return out
    }

    /// (Codex S11 round 1, R4) A new entry's deadline joins the queue; it
    /// never moves an earlier one. Full: the entry joins the newest slot,
    /// whose deadline is earlier than its own (an overflow pings earlier).
    nonisolated static func addDeadline(_ deadlines: [(at: LinkTime, number: Int64)], number: Int64, at: LinkTime,
                                        capacity: Int = maximumDeadlines) -> [(at: LinkTime, number: Int64)] {
        var out = deadlines
        if out.count < capacity {
            out.append((at, number))
        } else if !out.isEmpty {
            out[out.count - 1].number = max(out[out.count - 1].number, number)
        }
        return out
    }

    /// (R4) One look: what the phone acknowledged needs no deadline any
    /// more; the oldest deadline that passed makes the phone due.
    nonisolated static func lookDeadlines(_ deadlines: [(at: LinkTime, number: Int64)], settled: Int64, now: LinkTime)
        -> (left: [(at: LinkTime, number: Int64)], due: Bool) {
        var left = deadlines.filter { $0.number > settled }
        guard let first = left.first, now >= first.at else { return (left, false) }
        left.removeFirst()
        return (left, true)
    }

    func notePing(ok: Bool) {
        lastPingOK = ok
        if !ok { counts.pingFailures += 1 }
    }

    // MARK: The relay state

    func saveRelayState(_ next: PhoneRelayStateDocument) -> Bool {
        guard files.save(next, PhoneSideFiles.relayStateFileName) else { return false }
        relayState = next
        return true
    }

    /// `briglia phone reset`: the three files go with the pairings.
    func removeAll() -> Bool {
        var ok = true
        for name in PhoneSideFiles.all where (try? files.remove(name)) == nil { ok = false }
        records = ok ? [] : nil
        push = ok ? [] : nil
        relayState = ok ? PhoneRelayStateDocument() : nil
        fresh = [:]
        early = []
        asked = []
        seen = [:]
        checkAt = [:]
        due = []
        lastPing = [:]
        presenceState = [:]
        return ok
    }
}

// MARK: The ping

/// One ping to the push endpoint (plan §7.1/§7.2): `POST <endpoint>/ping`
/// with the phone's token, capability and environment, over the same HTTP
/// exchange (and the same network guard) as the file hosts. No message
/// content, no assistant name, no pairing id. A ping is a hint: a failed
/// one is counted and not repeated.
enum PhonePush {
    static func body(_ registration: PhonePushRegistration) -> [UInt8] {
        let fields = ["token": registration.token, "capability": registration.capability, "environment": registration.environment]
        return Array((try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data())
    }

    static func pingEndpoint(_ endpoint: BlobEndpoint) -> BlobEndpoint {
        let base = endpoint.path.split(separator: "?").first.map(String.init) ?? "/"
        return endpoint.with(path: base.hasSuffix("/") ? base + "ping" : base + "/ping")
    }

    static func ping(_ registration: PhonePushRegistration, endpoint: BlobEndpoint, group: EventLoopGroup,
                     permission: PhonePermission?, current: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        do {
            var headers = [("Content-Type", "application/json")]
            if let route = PhonePushRegistration.validRoute(registration.notificationRoute) {
                headers.append(("Briglia-Route", route))
            }
            let response = try await BlobHTTP.exchange(
                .POST, pingEndpoint(endpoint), headers: headers, body: body(registration),
                maximumBody: 4_096, timeoutSeconds: PhoneDelivery.pingTimeoutSeconds, group: group,
                permission: permission, currentPing: current)
            return (200..<300).contains(response.status)
        } catch {
            return false
        }
    }
}
