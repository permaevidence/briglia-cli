import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// (0.2.80) What makes a paired phone count as a way to reach Briglia for a
// guarded removal (`unpair_checked` and `setup-api telegram-remove` with
// `keep_a_way`): a restart would recover its pairing from the saved link
// files, and the phone link writer has evidence that the phone knows the
// assistant key those files are read under. Also the reset epoch, part of
// every pairing id. All three live in the profile's data folder beside the
// link's own files, mode 0600; older versions ignore them.

/// The phone link's reset epoch: a random 128-bit value (32 lowercase hex
/// characters) written before a phone link reset changes anything else. A
/// fresh value needs no read-modify-write, so an earlier value that cannot
/// be read cannot make two resets share one.
enum PhoneLinkEpoch {
    static let fileName = "phone-link-epoch.json"
    /// No reset yet.
    static let none = "0"
    /// The file cannot be read or decoded: no written value equals this,
    /// so ids stay consistent while it lasts and change once it reads.
    static let unreadableMarker = "unreadable"

    private struct Document: Codable { var v: Int; var epoch: String }

    static func url(_ directory: URL) -> URL { directory.appendingPathComponent(fileName) }

    static func valid(_ value: String) -> Bool {
        value.count == 32 && value.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Selftests only: runs after every read (an epoch that changes between
    /// two reads of one operation).
    nonisolated(unsafe) static var afterReadForTesting: (() -> Void)?

    /// The epoch as stored: `0` when absent, the marker when unreadable.
    static func read(directory: URL = StoragePaths.dataRoot) -> String {
        defer { afterReadForTesting?() }
        switch HostFiles.read(url(directory)) {
        case .absent: return none
        case .notKnown: return unreadableMarker
        case .value(let data):
            guard let document = try? JSONDecoder().decode(Document.self, from: data), document.v == 1, valid(document.epoch) else {
                return unreadableMarker
            }
            return document.epoch
        }
    }

    enum WriteOutcome: Equatable {
        /// Replaced, and the replacement is durable.
        case written
        /// Nothing was replaced: the old value (or none) is what reads.
        case notWritten
        /// The new value is visible; its durability is not confirmed.
        case notDurable
    }

    /// A fresh random epoch, written with the phased atomic writer.
    static func writeFresh(directory: URL = StoragePaths.dataRoot) -> WriteOutcome {
        UpgradeAuthority.publication.lock()
        defer { UpgradeAuthority.publication.unlock() }
        let held: ProfileFileLock?
        do { held = try PhoneMainMembership.writer(directory) } catch { return .notWritten }
        defer { held?.release() }
        var generator = SystemRandomNumberGenerator()
        let value = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
        guard let data = try? JSONEncoder().encode(Document(v: 1, epoch: value)) else { return .notWritten }
        do {
            _ = try PrivateStorage.writeAtomicallyPhased(data, to: url(directory), mode: 0o600)
            return .written
        } catch is PrivateStorage.ReplacedButNotDurable {
            return .notDurable
        } catch {
            return .notWritten
        }
    }
}

/// The pairings the phone link writer has seen complete a session: the
/// phone's `sync` answered the current session's challenge (seen as the
/// link answering with its own `sync`), through a relay of the saved list.
/// A phone opens a session only once it has saved its paired state, and the
/// challenge is fresh per session, so a pairing completed only on the
/// computer, a repeated pairing request or a relay's stored backlog never
/// counts. Each entry records the digest of the saved relay list it was
/// seen through; the guard counts it only while that list is unchanged. A
/// pairing id includes the assistant key, so an entry made under one key
/// never confirms the phone under another. Only the running writer adds
/// entries; the record is never filled from the files alone.
enum PhoneLinkConfirmations {
    static let fileName = "phone-link-confirmed.json"
    /// A pairing id; the digest of the saved relay list, the relay state's
    /// version (raised with every change of the list while phones are
    /// paired) and its identity (a random value given when the relay state
    /// is first written, so a lost file never brings an old version back)
    /// the session was seen under.
    struct Entry: Codable, Equatable { var id: String; var relays: String; var version: Int64; var state: String }
    /// A pairing whose incoming numbering lost its continuity: recovery
    /// found the pairings without their receipts document and wrote an
    /// empty one. It never counts again in that wipe generation (a wipe
    /// restarts the numbering). Recorded by `deviceID`: the device's
    /// pairing whatever assistant key or reset epoch it is read under, so
    /// a restore that briefly carried another key, or an interrupted reset,
    /// cannot detach the loss from it.
    struct Lost: Codable, Equatable { var device: String; var wipe: Int64 }
    struct Record: Equatable {
        var entries: [Entry] = []
        var lost: [Lost] = []
    }
    private struct Document: Codable { var v: Int; var entries: [Entry]; var lost: [Lost]? }

    static func url(_ directory: URL) -> URL { directory.appendingPathComponent(fileName) }

    /// A device's pairing, independent of the assistant key and the reset
    /// epoch: SHA-256 of `briglia-phone-device-v1 NUL <phone key hex> NUL
    /// <pairing generation> NUL <pairing time>`, the first 32 hex
    /// characters. What a continuity loss is recorded for.
    static func deviceID(key: LinkPublicKey, generation: Int64, pairedAt: Int64) -> String {
        let encoded = ["briglia-phone-device-v1", key.hex.lowercased(), String(generation), String(pairedAt)].joined(separator: "\u{0}")
        return String(SHA256.hash(data: Data(encoded.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    static func deviceID(_ device: LinkDevice) -> String {
        deviceID(key: device.key, generation: device.pairingGeneration, pairedAt: device.pairedAt)
    }

    /// The digest of a saved relay list: its canonical addresses, sorted,
    /// one per line (SHA-256, the first 32 hex characters).
    static func relayDigest(_ addresses: [String], canonical: (String) -> String) -> String {
        let text = addresses.map(canonical).sorted().joined(separator: "\n")
        return String(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    /// The relay state as the service reads it. Usable: absent (the
    /// service starts one), or a version-1 document; its identity nil when
    /// none is given yet or the one there is not well formed (the service
    /// gives a new one at the next session either way). Unusable: it cannot
    /// be read, or it is a document the service does not use (another
    /// version): no session can establish a configuration then.
    enum RelayStateReading: Equatable { case usable(id: String?, version: Int64), unusable }

    static func relayStateReading(directory: URL = StoragePaths.dataRoot) -> RelayStateReading {
        guard let state = PhoneSideFiles(directory: directory).load(PhoneRelayStateDocument.self, PhoneSideFiles.relayStateFileName,
                                                                     empty: PhoneRelayStateDocument()), state.v == 1 else { return .unusable }
        return .usable(id: state.id.flatMap { ConversationManager.validPairingID($0) ? $0 : nil }, version: state.version)
    }

    /// The relay state's identity and version; nil when it is unusable or
    /// has no well-formed identity yet (then nothing recorded counts).
    static func relayState(directory: URL = StoragePaths.dataRoot) -> (id: String, version: Int64)? {
        guard case .usable(let id?, let version) = relayStateReading(directory: directory) else { return nil }
        return (id, version)
    }

    /// The production canonical form (the service's endpoint conversion).
    static func productionCanonical(_ text: String) -> String { PhoneLinkService.Configuration().endpoint(text)?.text ?? text }

    /// Absent: nothing confirmed yet. Not known: the record cannot be read
    /// or decoded (nothing counts then either).
    static func read(directory: URL = StoragePaths.dataRoot) -> HostStored<Record> {
        switch HostFiles.read(url(directory)) {
        case .absent: return .absent
        case .notKnown: return .notKnown
        case .value(let data):
            guard let document = try? JSONDecoder().decode(Document.self, from: data), document.v == 1,
                  document.entries.allSatisfy({ ConversationManager.validPairingID($0.id) && ConversationManager.validPairingID($0.relays)
                      && ConversationManager.validPairingID($0.state) }),
                  (document.lost ?? []).allSatisfy({ ConversationManager.validPairingID($0.device) }),
                  Set(document.entries.map(\.id)).count == document.entries.count else { return .notKnown }
            return .value(Record(entries: document.entries, lost: document.lost ?? []))
        }
    }

    enum WriteOutcome: Equatable { case written, notWritten, notDurable }

    /// Phased, and never through the link's own storage: a failure here is
    /// not one of the link's failed saves.
    static func write(_ record: Record, directory: URL = StoragePaths.dataRoot) -> WriteOutcome {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let document = Document(v: 1, entries: record.entries.sorted { $0.id < $1.id }, lost: record.lost.isEmpty ? nil : record.lost)
        guard let data = try? encoder.encode(document) else { return .notWritten }
        do {
            _ = try PrivateStorage.writeAtomicallyPhased(data, to: url(directory), mode: 0o600)
            return .written
        } catch is PrivateStorage.ReplacedButNotDurable {
            return .notDurable
        } catch {
            return .notWritten
        }
    }

    /// Removed with the pairings in a phone link reset. Absent is success.
    static func remove(directory: URL = StoragePaths.dataRoot) throws {
        if unlink(url(directory).path) != 0, errno != ENOENT {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// (0.2.80, C.0) The continuity losses the running phone link writer has
/// found in this process, with their wipe generation, whether or not their
/// record could be written: a guard decided in this process (the running
/// owner's) excludes them as well as the recorded ones. One running link
/// per data folder; a reset forgets them (the pairings go).
enum PhoneLinkLosses {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: [String: Int64]] = [:]

    private static func key(_ directory: URL) -> String { directory.standardizedFileURL.path }

    static func note(_ devices: [String], wipe: Int64, directory: URL) {
        lock.lock(); defer { lock.unlock() }
        var map = known[key(directory)] ?? [:]
        for device in devices { map[device] = wipe }
        known[key(directory)] = map
    }

    /// The device pairings (`PhoneLinkConfirmations.deviceID`) lost in wipe
    /// generation `wipe`.
    static func lost(directory: URL, wipe: Int64) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set((known[key(directory)] ?? [:]).filter { $0.value == wipe }.keys)
    }

    static func forget(directory: URL) {
        lock.lock(); defer { lock.unlock() }
        known[key(directory)] = nil
    }
}

/// The link's own recovery over the saved files, read-only: loads come from
/// disk and whatever recovery would save is kept in memory only. What a
/// restart repairs with a successful save (normalization; settling a
/// `.started` receipt as uncertain) is simulated, not refused, so an
/// ordinary request in flight on a running link does not make it fail; a
/// document recovery would pause on does. Every link save is an atomic
/// replacement, so a running link's save is read whole, before or after.
enum PhoneLinkRecovery {
    struct SimulatedFiles: LinkStorage {
        let directory: URL
        var written: [LinkFile: [UInt8]] = [:]
        var observer: PhoneAuthorityScope? = nil

        func load(_ file: LinkFile) -> LinkStored {
            if let bytes = written[file] { return .bytes(bytes) }
            if file == .pairings, let observer {
                do {
                    let bytes = try PhonePrivateFile.read(directory.appendingPathComponent(file.rawValue)).map { Array($0) }
                    observer.observed(bytes)
                    guard let bytes else { return .absent }
                    return .bytes(bytes)
                } catch { return .unreadable }
            }
            switch HostFiles.read(directory.appendingPathComponent(file.rawValue)) {
            case .absent: return .absent
            case .notKnown: return .unreadable
            case .value(let data): return .bytes(Array(data))
            }
        }

        mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws { written[file] = bytes }
    }

    /// What a restart would start with: the paired phones and, for each,
    /// whether the recovered outbox still holds every number it is owed
    /// (above its settled position, the highest of its acknowledgement,
    /// floor and wipe cutoff, up to its counter). Nil when recovery would
    /// pause on a document. Carried through `finishRecovery` to `.ready`
    /// (every carrier lookup answered "unreadable", as the file-only wipe
    /// does), with what it writes kept in memory. (The pairing documents do
    /// not depend on the assistant key they are read under.)
    struct Recovered {
        var devices: [LinkDevice]
        var covered: Set<String>
        /// Phones (key hex, lowercased) still owed a relay announcement.
        var relaysOwed: Set<String>
        var wipe: Int64
    }

    /// The phones (key hex, lowercased) an outbox still owes a relay
    /// announcement: a `relays` entry numbered above the phone's settled
    /// position. Such a phone may still move to another list. No outbox
    /// (nil): none. Nil when the document cannot be read through (not
    /// JSON, an entry or a recipient without its fields, a control entry
    /// whose message does not parse): then it is not known.
    static func owedRelayAnnouncements(outbox bytes: [UInt8]?, devices: [LinkDevice]) -> Set<String>? {
        guard let bytes else { return [] }
        guard let document = (try? JSONSerialization.jsonObject(with: Data(bytes))) as? [String: Any],
              let entries = document["entries"] as? [[String: Any]] else { return nil }
        var owed: Set<String> = []
        for entry in entries {
            guard let kind = (entry["kind"] as? NSNumber)?.intValue else { return nil }
            guard kind == LinkEnvelope.controlKind else { continue }
            guard let content = entry["content"] as? String, let message = try? ControlMessage(content: content) else { return nil }
            guard message.type == .relays else { continue }
            guard let recipients = entry["to"] as? [[String: Any]] else { return nil }
            for to in recipients {
                guard let key = (to["key"] as? String)?.lowercased(), let pairing = (to["pairing"] as? NSNumber)?.int64Value,
                      let seq = (to["seq"] as? NSNumber)?.int64Value else { return nil }
                guard let device = devices.first(where: { $0.key.hex.lowercased() == key && $0.pairingGeneration == pairing }) else { continue }
                if seq > max(device.acknowledged, device.floor, device.cutoff) { owed.insert(key) }
            }
        }
        return owed
    }

    static func recover(assistant: LinkPublicKey, directory: URL = StoragePaths.dataRoot) -> Recovered? {
        let scope = PhoneAuthorityScope(source: PhoneExtraMembership.live(directory: directory), key: assistant)
        scope.begin()
        defer { scope.end() }
        let files = SimulatedFiles(directory: directory, observer: scope.source == nil ? nil : scope)
        var link = AssistantLink(assistant: assistant, storage: files,
                                 authority: { scope.view()?.authority })
        let lookups = link.beginRecovery()
        if case .paused = link.currentPhase { return nil }
        var entropy = SystemEntropy()
        _ = link.finishRecovery(lookups.map { ($0.receipt, LookupResult.unreadable) }, now: PhoneLinkClock().now(), entropy: &entropy)
        guard link.currentPhase == .ready else { return nil }
        // The outbox as recovery left it: the numbers it holds per pairing.
        var held: [String: Set<Int64>] = [:]
        var outboxBytes: [UInt8]?
        if case .bytes(let bytes)? = (link.currentStorage as? SimulatedFiles)?.load(.outbox) { outboxBytes = bytes }
        if let bytes = outboxBytes, let document = (try? JSONSerialization.jsonObject(with: Data(bytes))) as? [String: Any] {
            for entry in document["entries"] as? [[String: Any]] ?? [] {
                for to in entry["to"] as? [[String: Any]] ?? [] {
                    guard let key = to["key"] as? String, let pairing = (to["pairing"] as? NSNumber)?.int64Value,
                          let seq = (to["seq"] as? NSNumber)?.int64Value else { continue }
                    held[key.lowercased() + "/" + String(pairing), default: []].insert(seq)
                }
            }
        }
        var covered: Set<String> = []
        for device in link.devices {
            let settled = max(device.acknowledged, device.floor, device.cutoff)
            let have = held[device.key.hex.lowercased() + "/" + String(device.pairingGeneration)] ?? []
            if device.counter <= settled || (settled + 1...device.counter).allSatisfy({ have.contains($0) }) {
                covered.insert(device.key.hex.lowercased())
            }
        }
        guard let owed = owedRelayAnnouncements(outbox: outboxBytes, devices: link.devices) else { return nil }
        return Recovered(devices: link.devices, covered: covered, relaysOwed: owed, wipe: link.wipeGeneration)
    }

    static func recoverableDevices(assistant: LinkPublicKey, directory: URL = StoragePaths.dataRoot) -> [LinkDevice]? {
        recover(assistant: assistant, directory: directory)?.devices
    }

    /// What can be seen of the replacements a real start needs: the folder
    /// writable and traversable, each link file absent or a regular file
    /// (the production writer refuses a directory, a link at a harness
    /// path, a socket or a device). It cannot foresee every later failure.
    static func replaceable(directory: URL = StoragePaths.dataRoot) -> Bool {
        guard access(directory.path, W_OK | X_OK) == 0 else { return false }
        // The durability barrier opens the folder for reading.
        let folder = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard folder >= 0 else { return false }
        close(folder)
        for file in LinkFile.allCases {
            var info = stat()
            if lstat(directory.appendingPathComponent(file.rawValue).path, &info) != 0 {
                if errno == ENOENT { continue }
                return false
            }
            if (info.st_mode & S_IFMT) != S_IFREG { return false }
        }
        return true
    }

    /// What C.0 counts under the phone link key `keyHex` (decoded exactly,
    /// as the key store decodes it), with the saved relay list `relays`:
    /// the pairing ids a restart would recover; of these, the ones with a
    /// detectable gap in the saved state (no receipts document, a number
    /// still owed missing from the outbox, a continuity loss recorded or
    /// known to this process for the current wipe generation), which do not
    /// count and which no session can confirm; and those without a gap that
    /// the writer saw complete a session under that same saved list and
    /// relay configuration, with no relay announcement owed now. The rest
    /// (`awaiting`) can still be confirmed by a session. Nil (not known,
    /// nothing counts): the key is malformed, recovery would pause, a
    /// needed replacement is visibly impossible, the reset epoch, the relay
    /// state or the record cannot be read. `epoch`: the value the caller's
    /// own pairing ids were computed with (read here when nil). A
    /// consistent-looking rollback of several files together cannot be
    /// detected.
    struct Countable: Equatable {
        var recovered: Set<String>
        var confirmed: Set<String>
        var gaps: Set<String>
        var awaiting: Set<String> { recovered.subtracting(confirmed).subtracting(gaps) }
    }

    static func countable(keyHex: String, relays: [String], canonical: (String) -> String = PhoneLinkConfirmations.productionCanonical,
                          directory: URL = StoragePaths.dataRoot, epoch given: String? = nil) -> Countable? {
        guard let secret = try? LinkSecretKey(hex: keyHex) else { return nil }
        let assistant = secret.publicKey
        guard replaceable(directory: directory), let state = recover(assistant: assistant, directory: directory) else { return nil }
        let epoch = given ?? PhoneLinkEpoch.read(directory: directory)
        guard epoch != PhoneLinkEpoch.unreadableMarker else { return nil }
        func id(_ device: LinkDevice) -> String {
            ConversationManager.pairingID(assistant: assistant.hex, phone: device.key, generation: device.pairingGeneration,
                                          pairedAt: device.pairedAt, resetEpoch: epoch)
        }
        let recovered = Set(state.devices.map(id))
        let digest = PhoneLinkConfirmations.relayDigest(relays, canonical: canonical)
        // The relay state as the service reads it, whether or not anything
        // was recorded yet: one it cannot use means no session can confirm a
        // phone now (not known, rather than "awaiting a session").
        guard case .usable(let relayID, let relayVersion) = PhoneLinkConfirmations.relayStateReading(directory: directory) else { return nil }
        let evidence: Set<String>, lost: Set<String>
        switch PhoneLinkConfirmations.read(directory: directory) {
        case .absent: evidence = []; lost = []
        case .value(let record):
            // Evidence counts only under the relay state it was seen under:
            // its identity and version, readable now.
            evidence = Set(record.entries.filter { relayID != nil && $0.state == relayID && $0.relays == digest && $0.version == relayVersion }.map(\.id))
            lost = Set(record.lost.filter { $0.wipe == state.wipe }.map(\.device))
        case .notKnown: return nil
        }
        let knownLost = PhoneLinkLosses.lost(directory: directory, wipe: state.wipe)
        // The production recovery writes the receipts document before any
        // session: none means a partial restore (every pairing's incoming
        // numbering lost its continuity, whether or not it has evidence).
        var receiptsPresent = true
        if case .absent = HostFiles.read(directory.appendingPathComponent(LinkFile.receipts.rawValue)) { receiptsPresent = false }
        var confirmed: Set<String> = [], gaps: Set<String> = []
        for device in state.devices {
            let key = device.key.hex.lowercased(), pairing = id(device), deviceKey = PhoneLinkConfirmations.deviceID(device)
            if !receiptsPresent || !state.covered.contains(key) || lost.contains(deviceKey) || knownLost.contains(deviceKey) { gaps.insert(pairing) }
            else if evidence.contains(pairing), !state.relaysOwed.contains(key) { confirmed.insert(pairing) }
        }
        return Countable(recovered: recovered, confirmed: confirmed, gaps: gaps)
    }
}
