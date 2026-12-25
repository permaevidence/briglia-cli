/// The identity of one numbered item a phone sent: the phone (the seal's
/// signer, never a tag), the wipe generation it was numbered under, and its
/// number (plan §4.7 item 7).
public struct ReceiptKey: Hashable, Sendable {
    /// The device's public key, lower-case hex (validated: plain ASCII).
    public let device: String
    public let generation: Int64
    public let number: Int64
}

/// Something to gift-wrap and publish. A resend is always a **new wrap**
/// around the same rumor: a relay that already holds a wrap does not
/// deliver it again, so repeating the same wrap would never reach a
/// receiver whose answer was lost.
public struct Transmission: Sendable {
    public let recipient: LinkPublicKey
    public let rumor: NostrRumor
    public let delivery: GiftWrap.Delivery

    public init(recipient: LinkPublicKey, rumor: NostrRumor, delivery: GiftWrap.Delivery) {
        self.recipient = recipient
        self.rumor = rumor
        self.delivery = delivery
    }
}

/// A paired phone, as the host sees it.
public struct LinkDevice: Sendable {
    public let key: LinkPublicKey
    public let name: String
    public let pairedAt: Int64
    public let pairingGeneration: Int64
    /// The last number given out in its outgoing stream.
    public let counter: Int64
    public let acknowledged: Int64
    public let floor: Int64
    public let cutoff: Int64
    public let wipeAcknowledged: Int64
    var advertisedUpdatesUI = false
    public var updatesUI: Bool { advertisedUpdatesUI }
    /// Present only on an extra link established through main.
    public internal(set) var association: LinkAssociation? = nil
}

/// `InboundItem` under a name a host can always write: the CLI has a type
/// called `InboundItem` of its own, and this module's name cannot be used
/// to tell them apart (the module has a type of its own name).
public typealias LinkInboundItem = InboundItem

/// An input a phone sent, ready for the host.
public struct InboundItem: Sendable {
    public enum Kind: Sendable {
        case chat(String)
        case file(DirectMessage.FileDescription, attachedTo: String?)
        /// Stage S10: a file sent through the relays (the fallback), whole:
        /// its encrypted bytes as the base64 text its parts carried.
        case inlineFile(DirectMessage.FileDescription, base64: String, attachedTo: String?)
        case request(ControlMessage)
    }

    public let device: LinkPublicKey
    public let kind: Kind
    /// The item's id; for a request, its request id.
    public let itemID: String
    public let sentAt: LinkTime
    /// The receipts this item settles: one, or one per part of a split
    /// text. Empty for an unnumbered request.
    public let receipts: [ReceiptKey]
    /// For a chat text or a file: the id its carrier must have (a UUID,
    /// derived from device, generation and item id, so it is the same on
    /// every resend; plan §4.7 item 9).
    public let carrierID: String?
    /// For a request: its class.
    public let requestClass: RequestClass?
    /// For a file (stage S10): the `name` and `as` tags, as sent.
    public var fileName: String? = nil
    public var fileClass: LinkEnvelope.FileClass? = nil
}

/// The host is asked whether the carrier of an unsettled item is in its
/// stores.
public struct CarrierLookup: Sendable {
    public let receipt: ReceiptKey
    public let itemID: String
    public let carrierID: String
}

public enum LookupResult: Sendable, Equatable {
    /// The carrier is stored: the item was accepted, with this outcome.
    case found(ItemOutcome)
    /// Every store that could hold it was read and none does.
    case absent
    /// A store could not be read: nothing is inferred.
    case unreadable
}

/// What the host's attempt to save an item's carrier came to (the outcomes
/// of the shared inbound core).
public enum CarrierOutcome: Sendable, Equatable {
    case saved(ItemOutcome)
    /// A needed write failed and the carrier is verifiably in no store.
    case notSaved
    /// A needed write failed and the carrier may be in a store.
    case uncertain
}

/// Whether the host may remove carriers from its stores (archiving,
/// pruning, queue consumption, Mind import, a wipe; plan §4.7 item 10).
public enum RemovalGate: Sendable, Equatable {
    case clear
    /// These carrier ids belong to unsettled receipts and must stay.
    case blocked([String])
    /// The ledger is not loaded or cannot be read: nothing may be removed.
    case unknown
}

/// Things counted for `doctor`; none is answered to its sender.
public enum LinkCounter: String, Sendable {
    case notReady, unknownSender, refusedShape, staleGeneration, gap, conflict, staleReconcile, ackBeyondCounter
    case pairWrong, pairClosed, notReconciled, duplicate, expired
    /// A key that was removed on the computer was heard while its record
    /// lasts (stage S6).
    case removedHeard
}

public enum AssistantEffect: Sendable {
    case transmit(Transmission)
    /// Hand this input to the inbound core (a text, a file) or to the
    /// request handler.
    case process(InboundItem)
    case lookup(CarrierLookup)
    /// Unnumbered, unrecorded traffic from a phone (presence).
    case notice(LinkPublicKey, ControlMessage)
    case paired(LinkDevice)
    case unpaired(LinkPublicKey)
    case counted(LinkCounter)
}

public enum LinkFailure: Error, Equatable, Sendable {
    /// Recovery has not finished, or a file cannot be read.
    case notReady
    case storage(LinkFile)
    case unknownDevice
    case tooManyDevices
    /// The body cannot travel this way (a control type of another transport).
    case transport
    /// It does not fit one gift wrap and cannot be split.
    case tooLarge
    case envelope(LinkEnvelope.Failure)
    case chunks(LinkChunks.Failure)
    /// Handlers are still running (a wipe must wait for them).
    case busy
    case unknownReceipt
    case numbersExhausted
}

/// Who an outgoing entry is for.
public enum LinkAudience: Sendable {
    case everyDevice
    case only(LinkPublicKey)
    /// Every phone but this one (a copy of what was typed on it).
    case allBut(LinkPublicKey)
    /// Exactly these phones, each of them paired now (stage S10: the copy
    /// of a phone's file, for the phones that were paired when it arrived).
    /// A phone that is not paired refuses the whole post (nothing written);
    /// none at all writes nothing.
    case devices([LinkPublicKey])
}

enum LinkIdentity {
    /// The id of the carrier of a phone's item: a UUID computed from the
    /// device, the generation and the item id, so every resend of the item
    /// names the same stored message.
    static func carrierID(device: String, generation: Int64, itemID: String) -> String {
        let seed = Array("briglia-link/carrier/1\n\(device)\n\(generation)\n\(itemID)".utf8)
        var bytes = Array(LinkDigest.sha256(seed).prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        let hex = Array(LinkHex.encode(bytes).uppercased().utf8)
        var out: [UInt8] = []
        for (index, character) in hex.enumerated() {
            if [8, 12, 16, 20].contains(index) { out.append(0x2d) }
            out.append(character)
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// The assistant's end of the phone link: the one owner of all phone-link
/// state of a profile (plan §4.7). It computes; the host stores the files
/// (`LinkStorage`), wraps and publishes what it is told to transmit, and
/// runs the inputs it is handed.
///
/// Every change is saved before it is adopted in memory and before
/// anything is transmitted or handed on. Changes that touch two files name
/// their commit point:
///
/// - a new outgoing entry: the outbox (the entry with its devices and
///   their numbers), then the device counters. A crash in between is
///   repaired from the outbox: a counter is never below a number in it;
/// - an acknowledgement, the 30-day rule: the device's position or floor,
///   then the removal from the outbox. A crash in between leaves entries
///   that are never transmitted again and are removed at the next start;
/// - a wipe: the wipe generation and the cutoffs, then the outbox and the
///   receipts. A crash in between is finished at the next start;
/// - an unpairing: the device record, then its entries and receipts.
///
/// One thing is adopted in memory even when its save fails: a wrong
/// pairing secret costs one of the five tries whether or not the file
/// could be written, so a disk that fails cannot be used to try without
/// limit. (A restart then reads the file, which may still allow the try.)
///
/// A file that cannot be read is never taken for empty: the link pauses.
public struct AssistantLink {
    public enum Phase: Sendable, Equatable {
        /// Nothing loaded yet.
        case idle
        /// Loaded; the host has been asked to look carriers up.
        case recovering
        case ready
        /// This file cannot be read or is not what this build wrote.
        case paused(LinkFile)
    }

    public static let maximumDevices = 16
    public static let maximumRequestRecords = 128
    public static let maximumEarlyItems = 32
    /// Receipts kept above the accepted number: items admitted while an
    /// earlier one is still unsettled. Beyond it nothing more is admitted
    /// until the prefix moves.
    public static let maximumOpenReceipts = 256
    /// An unacknowledged entry is dropped after this long (plan §4.4).
    public static let retentionSeconds: Int64 = 30 * 24 * 3600
    /// A present phone is sent an unacknowledged entry again after this long.
    public static let resendSeconds: Int64 = 20
    /// A phone counts as present this long after it was last heard.
    public static let presenceSeconds: Int64 = 120
    /// How long an unnumbered mutation may be run after the phone issued
    /// it, and how far ahead of our clock its issue time may be. Every
    /// copy of a request carries the same issue time inside its seal, so
    /// this is one deadline for all of them, whenever a relay delivers
    /// them: its record is kept until then and no copy is run after.
    public static let requestLifetimeSeconds: Int64 = LinkLimits.durableLifetimeSeconds
    /// A phone that is heard while it has no session with us is asked for
    /// one at most this often.
    static let nudgeSpacingSeconds: Int64 = 5
    /// A phone that is not heard is asked this many times after its last
    /// hello (at the start or the wipe, then after 5 s, 15 s, 60 s and 5
    /// minutes): a request that was lost is repeated, a phone that is off
    /// is not written to for ever.
    static let maximumNudges = 5
    /// A hello we answered counts as a session being opened for this
    /// long when the phone says something else, and for this long when it
    /// says nothing (it repeats a hello that got no answer after 5 s and
    /// 15 s by itself).
    static let handshakeGraceSeconds: (heard: Int64, quiet: Int64) = (5, 20)
    /// A phone that was removed on the computer and is heard again is told
    /// so at most this often.
    static let farewellSpacingSeconds: Int64 = 30

    public let assistant: LinkPublicKey
    private let authority: (() -> DelegationAuthority?)?
    var storage: any LinkStorage
    var phase: Phase = .idle

    var pairings = PairingsDocument()
    var outbox = OutboxDocument()
    var receipts = ReceiptsDocument()

    // Memory only: gone with the process, as a handler is.
    struct Session {
        /// The challenge a `sync` must echo; nil once it was used.
        var challenge: String?
        var reconciled = false
        var lastHeard: LinkTime?
        /// The number of the newest session the phone opened with us: an
        /// older hello (a relay's replay) never replaces a newer session.
        var number: Int64 = 0
        /// The phone's challenge of that session. Its hello is answered
        /// again, with the same challenge of ours, while the session is
        /// not reconciled; our `sync` echoes it once it is.
        var theirs: String?
        /// Our challenge once the phone's `sync` used it: the same `sync`
        /// arriving again (ours was lost) is confirmed again and changes
        /// nothing.
        var used: String?
        /// When its hello was last answered.
        var answeredAt: LinkTime?
        /// When the phone was last asked to open a session, and how often
        /// since it last had one.
        var nudgedAt: LinkTime?
        var nudges = 0
    }
    var sessions: [String: Session] = [:]
    /// Receipts whose handler is alive in this process.
    var live: Set<ReceiptKey> = []
    var liveRequests: Set<String> = []
    /// The texts of parts that are admitted and wait for the rest of
    /// their group, by device and number. Which numbers make a group is
    /// in the receipts; only the texts are here, and after a restart the
    /// phone's resends bring them back, in whatever order.
    var pieces: [String: [Int64: String]] = [:]
    /// Items that arrived ahead of a gap, by device and number.
    var early: [String: [Int64: LinkIntake.Opened]] = [:]
    /// Resent items waiting for the host's lookup.
    var awaitingLookup: [ReceiptKey: LinkIntake.Opened] = [:]
    var lastTransmitted: [String: LinkTime] = [:]
    /// When a removed phone was last told so (memory: a restart allows one
    /// more farewell).
    var farewells: [String: LinkTime] = [:]

    public init(assistant: LinkPublicKey, storage: any LinkStorage) {
        self.assistant = assistant
        self.storage = storage
        self.authority = nil
    }

    /// Opt in to delegated links. Supply current, independently verified
    /// membership and profile identity on every call, nil on any uncertainty.
    /// Hold the host's coordination lock across each operation. Recheck
    /// before executing deferred work or publishing retained transmissions.
    /// The two-argument initializer denies all delegated traffic.
    public init(assistant: LinkPublicKey, storage: any LinkStorage, authority: @escaping () -> DelegationAuthority?) {
        self.assistant = assistant
        self.storage = storage
        self.authority = authority
    }

    func permits(_ association: LinkAssociation?) -> Bool {
        guard let association else { return true }
        guard phase == .ready || phase == .recovering, association.target.key == assistant,
              let current = authority?() else { return false }
        return current.allows(association)
    }

    func authorizedIndex(of device: String) -> Int? {
        guard let index = pairings.index(of: device), permits(pairings.devices[index].association) else { return nil }
        return index
    }

    /// Recheck a captured local pairing before using an effect outside
    /// the operation that produced it. Removal farewells use unpair instead.
    public func isAuthorized(_ device: LinkPublicKey, pairing: Int64) -> Bool {
        guard phase == .ready, let index = authorizedIndex(of: device.hex) else { return false }
        return pairings.devices[index].pairing == pairing
    }

    /// Includes blocked links so the host can apply confirmed removals
    /// through unpair(_:erase:now:). These records grant no authority.
    public var delegatedAssociations: [LinkAssociation] { pairings.devices.compactMap(\.association) }
    /// The same links as phones, for a host that keeps back what is theirs
    /// while nobody can say whether they are still allowed.
    public var delegatedDevices: [LinkDevice] { Self.devices(in: pairings.devices.filter { $0.association != nil }) }

    public var currentPhase: Phase { phase }
    /// (Stage S11) When a paired phone was last heard in this run from a
    /// live delivery (nil: not since the start, or only its relays' backlog
    /// was served). Read by checks and diagnostics.
    public func lastHeard(_ device: LinkPublicKey) -> LinkTime? {
        authorizedIndex(of: device.hex) == nil ? nil : sessions[device.hex]?.lastHeard
    }
    public var wipeGeneration: Int64 { pairings.wipe }
    /// The storage, for a host that keeps it by value.
    public var currentStorage: any LinkStorage { storage }

    /// A read-only identity check must not recover or settle in-flight
    /// requests. Validate just the document that owns pairing and wipe.
    /// Without a live authority only standalone devices are eligible.
    public static func storedPairings(_ bytes: [UInt8]) throws -> (wipe: Int64, devices: [LinkDevice]) {
        let document = try PairingsDocument(bytes: bytes)
        return (document.wipe, devices(in: document.devices.filter { $0.association == nil }))
    }

    #if SWIFT_PACKAGE
    /// The phones in the same document that came through the first
    /// assistant. The document alone gives them no right.
    package static func storedDelegations(_ bytes: [UInt8]) throws -> [LinkDevice] {
        devices(in: try PairingsDocument(bytes: bytes).devices.filter { $0.association != nil })
    }

    /// Recheck one retained extra pairing without opening or recovering a link.
    /// The host must verify its owner binding and hold the current authority's
    /// locks through the handoff. The local document alone grants no access.
    package static func matchesDelegatedPairing(
        _ bytes: [UInt8], authority: DelegationAuthority, assistant: LinkPublicKey,
        association: LinkAssociation, device: LinkPublicKey, pairing: Int64, wipe: Int64
    ) -> Bool {
        guard association.target.key == assistant, association.device == device, authority.allows(association),
              let document = try? PairingsDocument(bytes: bytes), document.wipe == wipe,
              let index = document.index(of: device.hex) else { return false }
        let record = document.devices[index]
        return record.pairing == pairing && record.association == association
    }
    #endif

    public var devices: [LinkDevice] { Self.devices(in: pairings.devices.filter { permits($0.association) }) }

    private static func devices(in records: [DeviceRecord]) -> [LinkDevice] {
        records.compactMap { record in
            guard let key = try? LinkPublicKey(hex: record.key) else { return nil }
            return LinkDevice(
                key: key, name: record.name, pairedAt: record.pairedAt, pairingGeneration: record.pairing,
                counter: record.counter, acknowledged: record.acknowledged, floor: record.floor, cutoff: record.cutoff,
                wipeAcknowledged: record.wipeAcknowledged, advertisedUpdatesUI: record.updatesUI, association: record.association)
        }
    }

    /// The gate for `GiftWrap.unwrap`. Only a standalone offer may admit
    /// arbitrary signers. A paired signer always needs its own authority,
    /// even while a standalone offer is open.
    public func admitsSigner(_ key: LinkPublicKey, now: LinkTime) -> Bool {
        guard isCandidate(key, now: now) else { return false }
        if let index = pairings.index(of: key.hex) { return permits(pairings.devices[index].association) }
        if let association = pairings.pending?.association, removal(of: key.hex, now: now) == nil {
            return association.device == key && permits(association)
        }
        return true
    }

    private func isCandidate(_ key: LinkPublicKey, now: LinkTime) -> Bool {
        pairings.index(of: key.hex) != nil || removal(of: key.hex, now: now) != nil
            || (phase == .ready && (pairings.pending?.isOpen(now: now) ?? false))
    }

    /// The record of a phone that was removed on the computer, while it
    /// lasts (stage S6): `retentionSeconds` from the removal, by the clock
    /// the host hands in. Its key is still opened, for one thing only: to
    /// tell it again. (A record whose time is ahead of the clock has not
    /// ended.)
    func removal(of key: String, now: LinkTime) -> RemovedRecord? {
        guard let record = pairings.removed.first(where: { LinkText.same($0.key, key) }),
              record.at + AssistantLink.retentionSeconds > now.seconds else { return nil }
        return record
    }

    /// A key this link has something for: a paired phone, or a removed
    /// one while its record lasts. (Any other key is read only while a
    /// pairing is open, for a `pair_request`: a host that is not taking
    /// pairings right now asks this before it opens a wrap.)
    public func knows(_ key: LinkPublicKey, now: LinkTime) -> Bool {
        guard hasRecord(key, now: now) else { return false }
        guard let index = pairings.index(of: key.hex) else { return true } // removal
        return permits(pairings.devices[index].association)
    }

    private func hasRecord(_ key: LinkPublicKey, now: LinkTime) -> Bool {
        pairings.index(of: key.hex) != nil || removal(of: key.hex, now: now) != nil
    }

    /// The removed phones that are still told to erase their chat when
    /// they are heard (for `doctor` and the menu).
    public func erasuresOwed(now: LinkTime) -> [LinkPublicKey] {
        pairings.removed.filter { $0.erase && removal(of: $0.key, now: now) != nil }.compactMap { try? LinkPublicKey(hex: $0.key) }
    }

    /// Whether a removed phone is still told so when it is heard: with no
    /// phone paired and no pairing open it is the one reason left to
    /// listen.
    public func hasRemovedToTell(now: LinkTime) -> Bool {
        pairings.removed.contains { removal(of: $0.key, now: now) != nil }
    }

    // MARK: Saving

    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) -> Bool {
        do {
            try storage.save(file, bytes)
            return true
        } catch {
            return false
        }
    }

    /// What the three files must agree on, whatever point a crash left
    /// them at. Returns which of them changed.
    static func normalize(
        _ pairings: inout PairingsDocument, _ outbox: inout OutboxDocument, _ receipts: inout ReceiptsDocument
    ) -> (pairings: Bool, outbox: Bool, receipts: Bool) {
        var changed = (pairings: false, outbox: false, receipts: false)
        // A counter is never below a number the outbox holds (an entry was
        // saved and the counters were not).
        for index in pairings.devices.indices {
            let device = pairings.devices[index]
            let highest = outbox.entries.compactMap { $0.number(for: device) }.max() ?? 0
            if highest > pairings.devices[index].counter {
                pairings.devices[index].counter = highest
                changed.pairings = true
            }
        }
        // First the receipts: they belong to a paired device and to the
        // current wipe generation. A request record goes with its device,
        // and with a wipe: the record names the generation it was made
        // under, so the wipe's commit (the generation in the pairings
        // file) is all it takes. This comes before the outgoing log is
        // looked at, because a receipt that is dropped here must not keep
        // a reply there: one pass must reach the state a second pass
        // would leave alone.
        func paired(_ key: String, _ pairing: Int64) -> Bool {
            pairings.index(of: key).map { pairings.devices[$0].pairing == pairing } ?? false
        }
        func dropObsoleteReceipts() {
            let before = (receipts.devices.count, receipts.requests.count, receipts.marks.count)
            receipts.devices.removeAll { !paired($0.key, $0.pairing) }
            receipts.requests.removeAll { !paired($0.key, $0.pairing) || $0.generation < pairings.wipe }
            receipts.marks.removeAll { !paired($0.key, $0.pairing) }
            if before != (receipts.devices.count, receipts.requests.count, receipts.marks.count) { changed.receipts = true }
            for index in receipts.devices.indices where receipts.devices[index].generation < pairings.wipe {
                receipts.devices[index] = DeviceLedger(
                    key: receipts.devices[index].key, pairing: receipts.devices[index].pairing, generation: pairings.wipe)
                changed.receipts = true
            }
        }
        dropObsoleteReceipts()
        // An entry stays while it is owed to someone: a device of its set
        // that is still paired and has not been given, or lost, its number.
        // Its set of devices and their numbers is never changed. A reply
        // also stays while the receipt of its request is not settled: it
        // is that receipt's evidence (plan §4.7 item 10).
        var begun: [(key: String, id: String)] = []
        for ledger in receipts.devices {
            for receipt in ledger.receipts where receipt.state == .started { begun.append((ledger.key, receipt.itemID)) }
        }
        for request in receipts.requests where request.state == .started { begun.append((request.key, request.id)) }
        let entries = outbox.entries.filter { entry in
            if pairings.devices.contains(where: { (entry.number(for: $0) ?? 0) > $0.settledThrough }) { return true }
            guard !begun.isEmpty, entry.kind == LinkEnvelope.controlKind, let reply = try? ControlMessage(content: entry.content),
                  reply.type == .result || reply.type == .providerResult, let id = reply.requestID else { return false }
            return begun.contains { pending in
                LinkText.same(pending.id, id) && pairings.devices.contains { LinkText.same($0.key, pending.key) && entry.number(for: $0) != nil }
            }
        }
        if entries.count != outbox.entries.count {
            outbox.entries = entries
            changed.outbox = true
        }
        return changed
    }

    /// After a commit: what follows from it in the other files (entries
    /// nobody is owed any more, receipts of a removed device or an older
    /// generation) is dropped in memory and saved. A failed save here is
    /// not an error: that file is only behind, in the way a restart
    /// repairs with the same rule.
    mutating func settleFiles() {
        let changed = AssistantLink.normalize(&pairings, &outbox, &receipts)
        if changed.pairings { _ = save(.pairings, pairings.encoded()) }
        if changed.outbox { _ = save(.outbox, outbox.encoded()) }
        if changed.receipts { _ = save(.receipts, receipts.encoded()) }
    }

    // MARK: Start

    /// Loads the three files and repairs what a crash left half done, then
    /// names every unsettled item whose carrier the host must look up.
    /// Nothing else works before `finishRecovery` (plan §4.7 item 11).
    public mutating func beginRecovery() -> [CarrierLookup] {
        phase = .idle
        sessions = [:]
        live = []
        liveRequests = []
        pieces = [:]
        early = [:]
        awaitingLookup = [:]
        lastTransmitted = [:]
        farewells = [:]
        do {
            let loaded = try AssistantLink.loaded(storage.load(.pairings), PairingsDocument()) { try PairingsDocument(bytes: $0) }
            guard loaded.devices.allSatisfy({ $0.association == nil || $0.association?.target.key == assistant }),
                  loaded.pending?.association == nil || loaded.pending?.association?.target.key == assistant else {
                throw LinkRecord.Failure()
            }
            pairings = loaded
        } catch {
            pairings = PairingsDocument()
            phase = .paused(.pairings)
            return []
        }
        do {
            outbox = try AssistantLink.loaded(storage.load(.outbox), OutboxDocument()) { try OutboxDocument(bytes: $0) }
        } catch {
            phase = .paused(.outbox)
            return []
        }
        do {
            receipts = try AssistantLink.loaded(storage.load(.receipts), ReceiptsDocument()) { try ReceiptsDocument(bytes: $0) }
        } catch {
            phase = .paused(.receipts)
            return []
        }
        // A ledger or a request record ahead of the wipe generation cannot
        // come from this code.
        guard receipts.devices.allSatisfy({ $0.generation <= pairings.wipe }),
              receipts.requests.allSatisfy({ $0.generation <= pairings.wipe }) else {
            phase = .paused(.receipts)
            return []
        }
        let changed = AssistantLink.normalize(&pairings, &outbox, &receipts)
        if changed.pairings, !save(.pairings, pairings.encoded()) { phase = .paused(.pairings); return [] }
        if changed.outbox, !save(.outbox, outbox.encoded()) { phase = .paused(.outbox); return [] }
        // An effect that was begun and has no handler any more is never
        // run again: its outcome is its reply if that was saved, else
        // `uncertain`.
        var next = receipts
        var touched = changed.receipts
        for ledger in next.devices.indices {
            for index in next.devices[ledger].receipts.indices where next.devices[ledger].receipts[index].state == .started {
                let receipt = next.devices[ledger].receipts[index]
                next.devices[ledger].receipts[index].state = .settled(
                    replyOutcome(device: next.devices[ledger].key, requestID: receipt.itemID) ?? .uncertain)
                touched = true
            }
            next.devices[ledger].advance()
        }
        for index in next.requests.indices where next.requests[index].state == .started {
            next.requests[index].state = .settled(
                replyOutcome(device: next.requests[index].key, requestID: next.requests[index].id) ?? .uncertain)
            touched = true
        }
        if touched {
            guard save(.receipts, next.encoded()) else { phase = .paused(.receipts); return [] }
        }
        receipts = next
        phase = .recovering
        return receipts.devices.flatMap { ledger in
            guard authorizedIndex(of: ledger.key) != nil else { return [CarrierLookup]() }
            return ledger.receipts.filter { $0.state == .admitted && $0.hasCarrier }.map { receipt in
                CarrierLookup(
                    receipt: ReceiptKey(device: ledger.key, generation: ledger.generation, number: receipt.number),
                    itemID: receipt.itemID,
                    carrierID: LinkIdentity.carrierID(device: ledger.key, generation: ledger.generation, itemID: receipt.itemID))
            }
        }
    }

    private static func loaded<D>(_ stored: LinkStored, _ empty: D, _ decode: ([UInt8]) throws -> D) throws -> D {
        switch stored {
        case .absent: return empty
        case .bytes(let bytes): return try decode(bytes)
        case .unreadable: throw LinkRecord.Failure()
        }
    }

    /// The outcome a saved reply proves: the outbox holds a `result` or
    /// `provider_result` for this device with this request id.
    func replyOutcome(device: String, requestID: String) -> ItemOutcome? {
        guard let index = pairings.index(of: device) else { return nil }
        for entry in outbox.entries where entry.kind == LinkEnvelope.controlKind && entry.number(for: pairings.devices[index]) != nil {
            guard let message = try? ControlMessage(content: entry.content),
                  message.type == .result || message.type == .providerResult,
                  LinkText.same(message.requestID, requestID),
                  let ok = message.flag("ok"), let code = message.text("code") else { continue }
            return .result(ok: ok, code: code)
        }
        return nil
    }

    /// The host's answers to the lookups of `beginRecovery`. A lookup that
    /// is not answered counts as unreadable. Afterwards ordinary work may
    /// start; every phone is asked to open a session.
    public mutating func finishRecovery(
        _ results: [(ReceiptKey, LookupResult)], now: LinkTime, entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        guard phase == .recovering else { return [.counted(.notReady)] }
        var next = receipts
        for (key, result) in results {
            guard authorizedIndex(of: key.device) != nil else { continue }
            guard case .found(let outcome) = result, let ledger = next.index(of: key.device),
                  next.devices[ledger].generation == key.generation, let index = next.devices[ledger].index(of: key.number),
                  next.devices[ledger].receipts[index].state == .admitted else { continue }
            next.devices[ledger].receipts[index].state = .settled(outcome.sanitized)
        }
        for ledger in next.devices.indices { next.devices[ledger].advance() }
        guard save(.receipts, next.encoded()) else {
            phase = .paused(.receipts)
            return [.counted(.notReady)]
        }
        receipts = next
        phase = .ready
        return pairings.devices.compactMap { device in
            guard permits(device.association) else { return nil }
            sessions[device.key, default: Session()].nudgedAt = now
            sessions[device.key]?.nudges = 1
            return nudge(device.key, now: now, entropy: &entropy)
        }
    }

    /// Whether carriers may be removed from the host's stores.
    /// Stage S10: whether the outgoing log still holds the message
    /// `messageID` (or a part of it) for some device: a file the host
    /// uploaded is deleted from its hosts once this is false. Nil until
    /// recovery has finished: then nothing is known.
    public func owes(messageID: String) -> Bool? {
        guard phase == .ready else { return nil }
        return outbox.entries.contains { OutboxEntry.belongs($0.id, to: messageID) }
    }

    /// The paired phones that still owe an entry of `messageID` (or of a
    /// part of it); nil when not known. (Stage S10, Codex round 1 note 7:
    /// a file is uploaded again after the sweep only for a phone that still
    /// owes it.)
    public func owers(of messageID: String) -> [LinkPublicKey]? {
        guard phase == .ready else { return nil }
        return devices.filter { device in owed(to: device.key.hex).contains { OutboxEntry.belongs($0.id, to: messageID) } }.map(\.key)
    }

    public func removalGate() -> RemovalGate {
        guard phase == .ready else { return .unknown }
        var ids: [String] = []
        for ledger in receipts.devices {
            for receipt in ledger.receipts where receipt.state == .admitted && receipt.hasCarrier {
                let id = LinkIdentity.carrierID(device: ledger.key, generation: ledger.generation, itemID: receipt.itemID)
                if !LinkText.list(ids, has: id) { ids.append(id) }
            }
        }
        return ids.isEmpty ? .clear : .blocked(ids)
    }

    // MARK: Building what is transmitted

    func transmission(_ message: ControlMessage, to device: String, now: LinkTime) -> AssistantEffect? {
        guard message.type == .unpaired || authorizedIndex(of: device) != nil,
              let transport = message.transport(sentBy: .assistant), transport != .numbered,
              let recipient = try? LinkPublicKey(hex: device),
              let rumor = try? LinkEnvelope(body: .control(message), sentAt: now).rumor(from: assistant, to: recipient)
        else { return nil }
        return .transmit(Transmission(recipient: recipient, rumor: rumor, delivery: transport == .durable ? .durable : .ephemeral))
    }

    /// An unnumbered message from the host to one phone: `state`,
    /// `status`, `state_changed`. Nothing is stored; a lost one is lost.
    public func unnumbered(_ message: ControlMessage, to device: LinkPublicKey, now: LinkTime) throws -> [AssistantEffect] {
        guard phase == .ready else { throw LinkFailure.notReady }
        guard let index = authorizedIndex(of: device.hex) else { throw LinkFailure.unknownDevice }
        if message.has("grant") {
            let (result, epoch, _, offer) = try AssistantEnrollment.parse(message)
            guard result.computer == assistant, pairings.devices[index].association == nil,
                  pairings.devices[index].pairing == epoch, offer.expiresAt > now.seconds,
                  offer.expiresAt <= now.seconds + PairingOffer.lifetimeSeconds else { throw LinkFailure.transport }
        }
        guard let effect = transmission(message, to: device.hex, now: now) else { throw LinkFailure.transport }
        return [effect]
    }

    /// The answer about one item or request: an `ack` outside the
    /// numbered stream. `number` is nil for an unnumbered request.
    func answer(
        _ device: String, itemID: String, generation: Int64?, number: Int64?, state: String, outcome: ItemOutcome? = nil,
        now: LinkTime
    ) -> [AssistantEffect] {
        var fields: [LinkJSON.Member] = [.text("mid", itemID)]
        if let generation, let number {
            fields.append(.number("gen", generation))
            fields.append(.number("seq", number))
        }
        fields.append(.text("state", state))
        switch outcome?.sanitized {
        case .refused(let code)?:
            fields.append(.text("code", code))
        case .result(let ok, let code)?:
            fields.append(.flag("ok", ok))
            fields.append(.text("code", code))
        default:
            break
        }
        guard let message = try? ControlMessage(.ack, fields), let effect = transmission(message, to: device, now: now) else {
            return [.counted(.refusedShape)]
        }
        return [effect]
    }

    func answer(_ key: ReceiptKey, itemID: String, state: String, outcome: ItemOutcome? = nil, now: LinkTime) -> [AssistantEffect] {
        answer(key.device, itemID: itemID, generation: key.generation, number: key.number, state: state, outcome: outcome, now: now)
    }

    func settledAnswer(_ key: ReceiptKey, itemID: String, _ outcome: ItemOutcome, now: LinkTime) -> [AssistantEffect] {
        answer(key, itemID: itemID, state: outcome.word, outcome: outcome, now: now)
    }

    /// A `hello` that answers nothing: it asks the phone to open a session.
    func nudge(_ device: String, now: LinkTime, entropy: inout some LinkEntropySource) -> AssistantEffect? {
        guard let message = try? ControlMessage(.hello, [.text("n", LinkHex.encode(entropy.nextBytes(16)))]) else { return nil }
        return transmission(message, to: device, now: now)
    }
}
