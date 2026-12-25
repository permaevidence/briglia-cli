/// When something unanswered is transmitted again (plan §4.3): after 5 s,
/// 15 s, 60 s, then every 5 minutes.
enum LinkRetry {
    static func delay(afterAttempt attempt: Int) -> Int64 {
        switch attempt {
        case ...1: return 5
        case 2: return 15
        case 3: return 60
        default: return 300
        }
    }
}

/// An entry of the app chat, complete and in order, for the app to store
/// and show.
public struct ShownEntry: Sendable {
    public let body: LinkEnvelope.Body
    public let messageID: String
    public let role: LinkEnvelope.Role?
    /// The short id of the phone a copied message was typed on.
    public let originDevice: String?
    public let attachedTo: String?
    public let sentAt: LinkTime
    /// The entry's number (its last, for a text that came in parts). The
    /// app stores the entry under it and reports it with `stored`.
    public let number: Int64
    /// A file's `name` and `as` tags (stage S10). The app reports a file
    /// with `stored` only once its bytes are fetched, checked and kept.
    public var fileName: String? = nil
    public var fileClass: LinkEnvelope.FileClass? = nil
}

public enum PhoneEffect: Sendable {
    case transmit(Transmission)
    case show(ShownEntry)
    /// What the assistant said about an item or request of ours: a word of
    /// `ControlWords.settled` or `.unsettled`.
    case outcome(itemID: String, state: String, ok: Bool?, code: String?, text: String?)
    /// Erase the local chat, drafts and cached results of this assistant,
    /// durably, then call `erased`: the assistant was wiped, or the user
    /// forgot it. Until then no session is opened (nothing is shown, a
    /// wipe is not acknowledged). The duty is in the phone's file and
    /// outlives the pairing: the effect comes again at every start and
    /// at every attempt to open a session, whatever happened in between.
    case erase(LinkPublicKey)
    /// Numbers up to this one were dropped undelivered ("some messages
    /// were not delivered").
    case lost(through: Int64)
    case paired
    case unpaired
    /// Unnumbered traffic for the app: `status`, `state`, `state_changed`.
    case notice(ControlMessage)
    case counted(LinkCounter)
    /// (Stage S11, plan §4.5.) The assistant's relay set is now these
    /// addresses: saved in the phone's file, in the save that stored the
    /// `relays` entry that announced it. The host connects to them from
    /// now on.
    case relaysChanged([String])
}

/// The phone's end of the link (the iOS app, the command-line simulator).
/// It keeps one file: the pairing, its positions, the items the
/// assistant has not answered, and a wipe it has learned of and the app
/// has not yet carried out. The chat itself is the app's to store.
public struct PhoneLink {
    public enum Phase: Sendable, Equatable {
        case idle
        case unpaired
        /// A `pair_request` was transmitted and not answered yet.
        case pairing
        case paired
        case paused
    }

    public static let maximumWaiting = 256
    /// Secret-bearing requests waiting for their answer, in memory.
    public static let maximumPendingRequests = 32
    static let helloSpacingSeconds: Int64 = 5

    struct Item: Sendable {
        let generation: Int64
        let number: Int64
        let itemID: String
        let kind: Int
        let content: String
        let tags: [[String]]
        let at: Int64

        var json: LinkJSON {
            .object([
                .number("gen", generation), .number("seq", number), .text("mid", itemID), .number("kind", Int64(kind)),
                .text("content", content), .init("tags", EventBody.json(tags: tags)), .number("at", at),
            ])
        }

        init(generation: Int64, number: Int64, itemID: String, kind: Int, content: String, tags: [[String]], at: Int64) {
            self.generation = generation
            self.number = number
            self.itemID = itemID
            self.kind = kind
            self.content = content
            self.tags = tags
            self.at = at
        }

        init(_ value: LinkJSON) throws {
            let record = try LinkRecord(value, ["gen", "seq", "mid", "kind", "content", "tags", "at"])
            generation = try record.whole("gen")
            number = try record.whole("seq")
            itemID = try record.text("mid")
            kind = Int(try record.whole("kind"))
            content = try record.text("content")
            tags = try LinkRecord.tags(record.maybe("tags") ?? .null)
            at = try record.whole("at")
            guard number >= 1, LinkText.isToken(itemID, maximumBytes: 64) else { throw LinkRecord.Failure() }
            // The item must still be something this build can transmit,
            // and be what its record says it is.
            guard let rumor = try? LinkEnvelope.rumor(
                kind: kind, content: content, sharedTags: tags + [["ack", "0"]], number: number, sentAt: LinkTime(milliseconds: at),
                from: LinkEnvelope.probeKey, to: LinkEnvelope.probeKey),
                let envelope = try? LinkEnvelope(rumor: rumor, recipient: LinkEnvelope.probeKey),
                envelope.generation == generation, LinkText.same(envelope.messageID, itemID) else { throw LinkRecord.Failure() }
            // And something a phone transmits in its numbered stream.
            if case .control(let message) = envelope.body {
                guard message.transport(sentBy: .phone) == .numbered else { throw LinkRecord.Failure() }
            }
        }
    }

    struct Document: Sendable {
        var assistant: String?
        var name = ""
        var relays: [String] = []
        var paired = false
        var pairing: Int64 = 0
        /// The wipe generation this phone has applied.
        var generation: Int64 = 0
        /// Everything up to this number of the assistant's stream is stored.
        var have: Int64 = 0
        /// The next number of our own stream, in `generation`.
        var nextNumber: Int64 = 1
        /// How many sessions were opened: each hello carries the next number.
        var session: Int64 = 0
        /// The assistants whose local chat the app must erase and has
        /// not yet confirmed erasing (their keys). A wipe adds the current
        /// assistant, in the same save as the new generation; a removal
        /// on the computer that says `erase`, and the app's own "forget
        /// and delete the chat" (`forget(erase: true)`), add the assistant
        /// in the save that ends the pairing. A plain removal and a plain
        /// forget add nothing. An entry leaves only through `erased`: not
        /// when the pairing ends, not when another begins.
        var duties: [String] = []
        var items: [Item] = []

        /// A new pairing is refused while this many erases are owed, so
        /// the list can never outgrow what its reader takes.
        static let maximumDuties = 16

        func encoded() -> [UInt8] {
            var members: [LinkJSON.Member] = [.number("v", 1)]
            if let assistant { members.append(.text("assistant", assistant)) }
            members += [
                .text("name", name), .init("relays", .array(relays.map { .string($0) })), .flag("paired", paired),
                .number("pairing", pairing), .number("gen", generation), .number("have", have), .number("next", nextNumber),
                .number("session", session), .init("erase", .array(duties.map { .string($0) })),
                .init("items", .array(items.map { $0.json })),
            ]
            return LinkJSON.object(members).encodedBytes()
        }

        init() {}

        init(bytes: [UInt8]) throws {
            let record = try LinkRecord.document(bytes, ["assistant", "name", "relays", "paired", "pairing", "gen", "have", "next", "session", "erase", "items"])
            assistant = record.maybe("assistant") == nil ? nil : try record.key("assistant")
            name = try record.text("name")
            relays = try record.items("relays").map { value in
                guard let text = value.stringValue else { throw LinkRecord.Failure() }
                return text
            }
            guard case .bool(let paired)? = record.maybe("paired") else { throw LinkRecord.Failure() }
            self.paired = paired
            pairing = try record.whole("pairing")
            generation = try record.whole("gen")
            have = try record.whole("have")
            nextNumber = try record.whole("next")
            session = try record.whole("session")
            duties = try record.items("erase").map { value in
                guard let key = value.stringValue, (try? LinkPublicKey(hex: key)) != nil else { throw LinkRecord.Failure() }
                return key
            }
            guard duties.count <= Document.maximumDuties, Set(duties.map { Array($0.utf8) }).count == duties.count else {
                throw LinkRecord.Failure()
            }
            items = try record.items("items").map { try Item($0) }
            // Items are of the current generation, below the next number,
            // and in number order (so no number is there twice).
            guard nextNumber >= 1, items.allSatisfy({ $0.generation == generation && $0.number < nextNumber }),
                  zip(items, items.dropFirst()).allSatisfy({ $0.number < $1.number }),
                  !paired || assistant != nil, duties.isEmpty || items.isEmpty else { throw LinkRecord.Failure() }
        }
    }

    public let device: LinkPublicKey
    var storage: any LinkStorage
    var phase: Phase = .idle
    var document = Document()

    // Memory only.
    /// Our challenge of the session being opened; nil once answered.
    var challenge: String?
    var reconciled = false
    /// Our challenge of the session that was reconciled: the assistant's
    /// `sync` must echo it.
    var answered: String?
    /// Our `sync` until the assistant's confirms it: the assistant's
    /// challenge it echoes, how often it went out, and when last.
    var unconfirmed: (echo: String, count: Int, at: LinkTime)?
    var helloAt: LinkTime?
    var helloAttempts = 0
    /// When a hello that answered nothing last made us open a session,
    /// and whether one is waiting for its turn.
    var promptedAt: LinkTime?
    var promptDeferred = false
    /// The pairing secret, until `pair_ok`: never stored.
    var pairRequest: ControlMessage?
    var pairAt: LinkTime?
    var pairAttempts = 0
    /// Entries that arrived ahead of the next number, or before the
    /// session was reconciled.
    var waiting: [Int64: LinkEnvelope] = [:]
    /// The highest number handed to the app or consumed.
    var delivered: Int64 = 0
    var assembler = ChunkAssembler()
    /// (Stage S11.) A `relays` entry that was handed to the app and is not
    /// stored yet, by its number: adopted in the save that stores it.
    /// Memory: after a restart the catch-up brings the entry again.
    var announcedRelays: [Int64: [String]] = [:]
    var attempts: [Int64: (count: Int, at: LinkTime)] = [:]
    /// Unnumbered mutations, by request id: in memory only, because they
    /// carry a secret (plan §3.9). `issuedAt` is the time every copy of
    /// the request carries: the assistant runs none of them a lifetime
    /// after it, and we stop repeating it then.
    var pendingRequests: [String: (message: ControlMessage, issuedAt: LinkTime, count: Int, at: LinkTime)] = [:]

    public init(device: LinkPublicKey, storage: any LinkStorage) {
        self.device = device
        self.storage = storage
    }

    public var currentPhase: Phase { phase }
    public var isReconciled: Bool { reconciled }
    /// A session is being opened: our `hello` is out (and repeated by
    /// `tick`) and the assistant has not answered it yet. A paired link
    /// that is neither reconciled nor opening a session has no session at
    /// all; the host opens one (`beginSession`) when a relay is reachable.
    /// `tick` alone does not: after a failed save the link starts again
    /// from its file and waits for the host.
    public var isOpeningSession: Bool { challenge != nil }
    /// The app must erase the chats of `chatsToErase` and call `erased`
    /// for each.
    public var mustErase: Bool { !document.duties.isEmpty }
    public var chatsToErase: [LinkPublicKey] { document.duties.compactMap { try? LinkPublicKey(hex: $0) } }

    func eraseEffects() -> [PhoneEffect] { chatsToErase.map { .erase($0) } }
    public var assistant: LinkPublicKey? { document.assistant.flatMap { try? LinkPublicKey(hex: $0) } }
    public var relays: [String] { document.relays }
    public var assistantName: String { document.name }
    public var wipeGeneration: Int64 { document.generation }
    /// Everything up to this number of the assistant's stream is stored.
    public var storedThrough: Int64 { document.have }
    /// How many of our items the assistant has not answered.
    public var unanswered: Int { document.items.count }
    /// The ids of those items, in number order (a split text's id once):
    /// what an app shows as "not delivered yet" after a restart.
    public var unansweredItemIDs: [String] {
        var ids: [String] = []
        for item in document.items where !LinkText.list(ids, has: item.itemID) { ids.append(item.itemID) }
        return ids
    }
    public var currentStorage: any LinkStorage { storage }

    /// The gate for `GiftWrap.unwrap`: only the assistant this phone is
    /// paired (or pairing) with.
    public func admitsSigner(_ key: LinkPublicKey) -> Bool {
        LinkText.same(document.assistant, key.hex)
    }

    /// Saves, then adopts. A save that reports failure may still have
    /// replaced the file (the storage promises durability on success and
    /// nothing on failure): memory must never stay behind the file, or
    /// the next save would write over something that was committed, an
    /// owed erase for one. So the file is read back. Unchanged: nothing
    /// happened. Otherwise the link starts again from what the file
    /// says (the session ends; what is owed is named at the next
    /// attempt to open one); a file that cannot be read pauses it.
    ///
    /// Nothing is ever saved before the file was read, or while it cannot
    /// be read (`idle`, `paused`): what memory holds then is not what the
    /// file holds, and a save would write over it. This is the one gate
    /// for every writer of this type.
    mutating func save(_ next: Document) -> Bool {
        guard phase != .idle, phase != .paused else { return false }
        do {
            try storage.save(.app, next.encoded())
            document = next
            return true
        } catch {
            if case .bytes(let bytes) = storage.load(.app), bytes == document.encoded() { return false }
            if case .absent = storage.load(.app), !document.paired, document.assistant == nil, document.duties.isEmpty { return false }
            start()
            return false
        }
    }

    /// Loads the file. One that cannot be read pauses the link; it is
    /// never taken for "not paired". Returns the erasing the app still
    /// owes, paired or not.
    @discardableResult
    public mutating func start() -> [PhoneEffect] {
        challenge = nil
        reconciled = false
        answered = nil
        unconfirmed = nil
        helloAt = nil
        helloAttempts = 0
        promptedAt = nil
        promptDeferred = false
        pairRequest = nil
        waiting = [:]
        announcedRelays = [:]
        assembler.reset()
        attempts = [:]
        pendingRequests = [:]
        switch storage.load(.app) {
        case .absent:
            document = Document()
            phase = .unpaired
        case .unreadable:
            phase = .paused
        case .bytes(let bytes):
            guard let loaded = try? Document(bytes: bytes) else {
                phase = .paused
                return []
            }
            document = loaded
            // An unanswered pairing does not survive the app: its secret
            // was never stored.
            phase = loaded.paired ? .paired : .unpaired
        }
        delivered = document.have
        return phase == .paused ? [] : eraseEffects()
    }

    // MARK: Building what is transmitted

    /// `issuedAt`: the time a request was first transmitted, which every
    /// later copy of it repeats.
    func transmission(
        _ message: ControlMessage, now: LinkTime, issuedAt: LinkTime? = nil, acknowledging: Bool = false
    ) -> PhoneEffect? {
        // A mutation outside the numbered stream names the generation it
        // is issued under, as a numbered item does.
        guard let assistant, let transport = message.transport(sentBy: .phone), transport != .numbered,
              let rumor = try? LinkEnvelope(
                body: .control(message), sentAt: issuedAt ?? now,
                generation: message.requestClass == .secretMutation ? document.generation : nil,
                acknowledges: acknowledging && transport == .durable ? document.have : nil
              ).rumor(from: device, to: assistant) else { return nil }
        return .transmit(Transmission(recipient: assistant, rumor: rumor, delivery: transport == .durable ? .durable : .ephemeral))
    }

    func transmit(_ item: Item) -> PhoneEffect? {
        guard let assistant else { return nil }
        // The cumulative acknowledgement rides on every stored thing we transmit.
        let tags = item.tags + [["ack", String(document.have)]]
        guard let rumor = try? LinkEnvelope.rumor(
            kind: item.kind, content: item.content, sharedTags: tags, number: item.number,
            sentAt: LinkTime(milliseconds: item.at), from: device, to: assistant) else { return nil }
        return .transmit(Transmission(recipient: assistant, rumor: rumor, delivery: .durable))
    }

    // MARK: Pairing

    /// The app scanned a pairing code: remember the assistant and ask to
    /// be paired. The secret is kept in memory until the answer.
    public mutating func pair(
        with offer: PairingOffer, deviceName: String, app: String, platform: String, now: LinkTime
    ) throws -> [PhoneEffect] {
        guard phase == .unpaired || phase == .pairing else { throw LinkFailure.notReady }
        // Every pairing can add one erase to what is owed.
        guard document.duties.count < Document.maximumDuties else { throw LinkFailure.busy }
        guard offer.expiresAt > now.seconds else { throw LinkFailure.transport }
        let request: ControlMessage
        do {
            request = try ControlMessage(.pairRequest, [
                .text("secret", LinkBase64URL.encode(offer.secret)), .text("name", deviceName), .text("app", app),
                .text("platform", platform),
            ])
        } catch let failure as ControlFailure {
            throw LinkFailure.envelope(.control(failure))
        }
        var next = Document()
        next.assistant = offer.assistant.hex
        next.name = offer.name
        next.relays = offer.relays
        // Erasing that is still owed stays owed, and comes first: no
        // session of the new pairing is opened before it is done.
        next.duties = document.duties
        guard save(next) else { throw LinkFailure.storage(.app) }
        phase = .pairing
        pairRequest = request
        pairAt = now
        pairAttempts = 1
        delivered = 0
        announcedRelays = [:]
        return [transmission(request, now: now)].compactMap { $0 } + eraseEffects()
    }

    /// "Forget this assistant": tells it, and ends the pairing. It is a
    /// disconnect: by itself it erases nothing, and the chat stays on the
    /// phone (stage S6; the same phone paired again with the same
    /// assistant continues below it). `erase: true` is the app's explicit
    /// "forget and delete the chat": the duty to erase it is saved in the
    /// same write that ends the pairing, so a crash right after cannot
    /// leave the chat behind. That holds for a request to be paired too
    /// (answered or not): the phone may hold a chat of an earlier pairing
    /// with the assistant the file names. Either way an erase that is
    /// already owed (a wipe, a "Remove and erase" that arrived) stays
    /// owed: a forget never cancels it.
    ///
    /// The assistant is told only by a phone that knows it is paired. One
    /// that still waits for its `pair_ok` says nothing: its request may
    /// yet be on its way, and would pair the key after any farewell.
    public mutating func forget(erase: Bool = false, now: LinkTime) -> [PhoneEffect] {
        let farewell = phase == .paired ? (try? ControlMessage(.unpair)).flatMap { transmission($0, now: now) } : nil
        var next = Document()
        next.duties = document.duties
        if erase, let chat = document.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }
        guard save(next) else { return [] }
        return [farewell, .unpaired].compactMap { $0 } + start()
    }

    // MARK: Sessions

    /// Opens a session: a fresh challenge the assistant's `hello` must
    /// echo. Until it does, nothing from the assistant is shown or used
    /// (plan §4.7 item 2). A session that was open ends here.
    public mutating func beginSession(now: LinkTime, entropy: inout some LinkEntropySource) -> [PhoneEffect] {
        // Erasing that is owed comes first, paired or not.
        if phase != .idle, phase != .paused, !document.duties.isEmpty { return eraseEffects() }
        guard phase == .paired, document.session < LinkNumber.maximum else { return [] }
        // The session's number is saved first: it must never be given twice.
        var next = document
        next.session += 1
        guard save(next) else { return [] }
        let fresh = LinkHex.encode(entropy.nextBytes(16))
        challenge = fresh
        reconciled = false
        answered = nil
        unconfirmed = nil
        helloAt = now
        helloAttempts = 1
        return helloEffects(now: now)
    }

    /// Every relay connection is gone. Whatever arrives after the next
    /// connection is held until a new session is reconciled: the assistant
    /// may have been wiped meanwhile. (A reconnect to one relay while
    /// another connection lived needs nothing.)
    public mutating func linkDown() {
        challenge = nil
        reconciled = false
        answered = nil
        unconfirmed = nil
    }

    /// The app has erased the chat of `chat`, durably (the answer to
    /// `.erase`). When nothing more is owed and the phone is paired, a
    /// session is opened: after a wipe, the one whose `sync` acknowledges
    /// it.
    public mutating func erased(_ chat: LinkPublicKey, now: LinkTime, entropy: inout some LinkEntropySource) -> [PhoneEffect] {
        guard phase != .paused, phase != .idle, LinkText.list(document.duties, has: chat.hex) else { return [] }
        var next = document
        next.duties.removeAll { LinkText.same($0, chat.hex) }
        guard save(next) else { return [] }
        guard next.duties.isEmpty, phase == .paired else { return [] }
        return beginSession(now: now, entropy: &entropy)
    }

    /// Our `sync`, with what is stored now.
    func closing(echo: String, now: LinkTime) -> PhoneEffect? {
        guard let message = try? ControlMessage(.reconcile, [
            .text("echo", echo), .number("have", document.have), .number("wipe", document.generation),
        ]) else { return nil }
        return transmission(message, now: now)
    }

    /// The assistant gave a reason to open a session: it asked for one,
    /// it announced a wipe, it called an item of ours stale. At most one
    /// session is opened this way in five seconds, so that nothing the
    /// assistant says, or a relay repeats, can keep the two ends busy with
    /// each other; a reason that comes too soon is honoured when the five
    /// seconds are over.
    mutating func prompted(now: LinkTime, entropy: inout some LinkEntropySource) -> [PhoneEffect] {
        if let promptedAt, promptedAt.adding(seconds: PhoneLink.helloSpacingSeconds) > now {
            promptDeferred = true
            return []
        }
        promptedAt = now
        return beginSession(now: now, entropy: &entropy)
    }

    func helloEffects(now: LinkTime) -> [PhoneEffect] {
        guard let challenge, let message = try? ControlMessage(.hello, [.text("n", challenge), .number("s", document.session)]) else {
            return []
        }
        return [transmission(message, now: now)].compactMap { $0 }
    }

    /// The assistant's `hello`. One that echoes our current challenge is
    /// fresh. If it tells of a wipe, that is all it does: the new
    /// generation is saved together with the duty to erase, the app is
    /// told to erase, and the session ends there; `erased` opens the next
    /// one. Otherwise what it says is applied (the numbers that no longer
    /// exist, what the assistant has accepted from us), and `sync` answers
    /// the assistant's challenge, again and again until the assistant's
    /// own `sync` confirms it. Any other hello (an old one a relay
    /// replayed, or the assistant asking for a session) only makes us open
    /// a new session.
    mutating func hello(_ message: ControlMessage, now: LinkTime, entropy: inout some LinkEntropySource) -> [PhoneEffect] {
        guard let echo = message.text("echo"), let mine = challenge, LinkText.same(echo, mine),
              let theirs = message.text("n"), let wipe = message.number("wipe"), let floor = message.number("floor"),
              let cutoff = message.number("cutoff"), let high = message.number("high"),
              let accepted = message.number("accepted") else {
            // An answer to a challenge that is not ours any more: nothing.
            guard !message.has("echo") else { return [.counted(.staleReconcile)] }
            // The assistant asks for a session (it started again, or was wiped).
            return prompted(now: now, entropy: &entropy)
        }
        // Fresh, and still not to be believed if it makes no sense: a
        // generation or a counter that went backwards, or more of our
        // numbers accepted than we ever gave out.
        guard wipe >= document.generation, floor <= high, cutoff <= high, document.have <= high,
              accepted < (wipe > document.generation ? 1 : document.nextNumber) else { return [.counted(.refusedShape)] }
        var next = document
        var effects: [PhoneEffect] = []
        if wipe > next.generation {
            // One commit: the generation and the duty to erase. A crash
            // after it finds the duty in the file; nothing of the new
            // generation is shown, and the wipe is not acknowledged,
            // before the app has confirmed.
            next.generation = wipe
            next.items = []
            next.nextNumber = 1
            if let chat = next.assistant, !LinkText.list(next.duties, has: chat) { next.duties.append(chat) }
            guard save(next) else { return [] }
            challenge = nil
            reconciled = false
            answered = nil
            unconfirmed = nil
            helloAttempts = 0
            attempts = [:]
            pendingRequests = [:]
            waiting = [:]
            announcedRelays = [:]
            assembler.reset()
            return eraseEffects()
        }
        let gone = max(floor, cutoff)
        if gone > next.have {
            if floor > next.have, floor > cutoff { effects.append(.lost(through: floor)) }
            next.have = gone
        }
        // What the assistant has accepted needs no resend.
        let done = next.items.filter { $0.number <= accepted }
        next.items.removeAll { $0.number <= accepted }
        guard save(next) else { return [] }
        answered = mine
        challenge = nil
        reconciled = true
        helloAttempts = 0
        if delivered < next.have {
            delivered = next.have
            assembler.reset()
        }
        waiting = waiting.filter { $0.key > delivered }
        for item in done {
            attempts[item.number] = nil
            effects.append(.outcome(itemID: item.itemID, state: "accepted", ok: nil, code: nil, text: nil))
        }
        unconfirmed = (echo: theirs, count: 1, at: now)
        if let effect = closing(echo: theirs, now: now) { effects.append(effect) }
        // Everything still unanswered goes out again, as new wraps.
        for item in document.items {
            attempts[item.number] = (count: 1, at: now)
            if let effect = transmit(item) { effects.append(effect) }
        }
        return effects + drain()
    }

    // MARK: Receiving

    public mutating func receive(
        _ opened: LinkIntake.Opened, now: LinkTime, entropy: inout some LinkEntropySource
    ) -> [PhoneEffect] {
        if phase == .unpaired {
            // The file still names an assistant and no pairing: a request
            // to be paired that was not answered before the app ended (its
            // secret was never stored, and is not restored). The assistant
            // may have taken that request all the same, and have removed
            // this phone since. Its farewell is the one thing read here.
            guard document.assistant != nil, admitsSigner(opened.signer), let message = farewell(in: opened) else {
                return [.counted(.unknownSender)]
            }
            return ended(by: message)
        }
        // Only the assistant, whatever a tag says.
        guard phase == .paired || phase == .pairing, admitsSigner(opened.signer) else { return [.counted(.unknownSender)] }
        let envelope = opened.envelope
        if case .control(let message) = envelope.body, envelope.number == nil {
            guard let transport = message.transport(sentBy: .assistant), transport != .numbered,
                  (transport == .durable) == opened.stored else { return [.counted(.refusedShape)] }
            if message.type == .pairOK { return pairOK(message, now: now, entropy: &entropy) }
            // The farewell is taken while the phone still waits for its
            // `pair_ok` too: the assistant commits a pairing before the
            // phone has the answer, so it can remove a phone that does not
            // know yet that it was paired (the answer was lost).
            if message.type == .unpaired { return ended(by: message) }
            guard phase == .paired else { return [.counted(.notReconciled)] }
            if message.type == .hello { return hello(message, now: now, entropy: &entropy) }
            if message.type == .wipe {
                // Not believed by itself: a session tells the truth.
                guard (message.number("gen") ?? 0) > document.generation else { return [] }
                return prompted(now: now, entropy: &entropy)
            }
            guard reconciled else { return [.counted(.notReconciled)] }
            if message.type == .reconcile { return confirmed(message) }
            if message.type == .ack { return answerReceived(message, now: now, entropy: &entropy) }
            return [.notice(message)]
        }
        // A numbered entry of the app chat, in a stored wrap.
        guard phase == .paired, opened.stored, let number = envelope.number, envelope.generation == nil,
              envelope.acknowledges == nil else { return [.counted(.refusedShape)] }
        if case .control(let message) = envelope.body, message.transport(sentBy: .assistant) != .numbered {
            return [.counted(.refusedShape)]
        }
        guard number > delivered else {
            // Seen before: the acknowledgement is repeated.
            return reconciled ? acknowledgement(now: now) + [.counted(.duplicate)] : [.counted(.duplicate)]
        }
        if waiting[number] == nil {
            // Full: the entry farthest ahead makes room for a nearer one,
            // so the next number in order always finds a place.
            if waiting.count >= PhoneLink.maximumWaiting, let farthest = waiting.keys.max() {
                guard number < farthest else { return drain() }
                waiting[farthest] = nil
            }
            waiting[number] = envelope
        }
        return drain()
    }

    /// The assistant's farewell, if that is what was opened: `unpaired`
    /// outside the numbered stream, in a stored wrap.
    private func farewell(in opened: LinkIntake.Opened) -> ControlMessage? {
        guard case .control(let message) = opened.envelope.body, opened.envelope.number == nil, message.type == .unpaired,
              message.transport(sentBy: .assistant) == .durable, opened.stored else { return nil }
        return message
    }

    /// The farewell of the assistant the file names ends whatever the file
    /// holds for it: a pairing, or a request to be paired, answered or
    /// not. Erasing that is owed stays owed. With `erase` (the computer's
    /// "Remove and erase") the chat of this assistant goes too: the duty
    /// is in the save that ends the pairing, as for the app's own "forget
    /// and delete the chat". Without it the chat stays on the phone.
    private mutating func ended(by message: ControlMessage) -> [PhoneEffect] {
        var next = Document()
        next.duties = document.duties
        if message.flag("erase") == true, let chat = document.assistant, !LinkText.list(next.duties, has: chat) {
            next.duties.append(chat)
        }
        guard save(next) else { return [] }
        return [.unpaired] + start()
    }

    /// The assistant's `sync`: it echoes our challenge of the session
    /// that is reconciled, so our own `sync` arrived and need not be
    /// repeated. It also says what the assistant has accepted from us.
    private mutating func confirmed(_ message: ControlMessage) -> [PhoneEffect] {
        guard let echo = message.text("echo"), LinkText.same(echo, answered), message.number("wipe") == document.generation,
              let accepted = message.number("have"), accepted < document.nextNumber else { return [.counted(.staleReconcile)] }
        unconfirmed = nil
        let done = document.items.filter { $0.number <= accepted }
        guard !done.isEmpty else { return [] }
        var next = document
        next.items.removeAll { $0.number <= accepted }
        guard save(next) else { return [] }
        return done.map { item in
            attempts[item.number] = nil
            return .outcome(itemID: item.itemID, state: "accepted", ok: nil, code: nil, text: nil)
        }
    }

    private mutating func pairOK(_ message: ControlMessage, now: LinkTime, entropy: inout some LinkEntropySource) -> [PhoneEffect] {
        guard phase == .pairing, let pairing = message.number("pairing"), let wipe = message.number("wipe") else { return [] }
        var next = document
        next.paired = true
        next.pairing = pairing
        // Provisional: the first session's hello is what is believed.
        next.generation = wipe
        guard save(next) else { return [] }
        phase = .paired
        pairRequest = nil
        return [.paired] + beginSession(now: now, entropy: &entropy)
    }

    /// Hands the app every complete entry that is next in order. Nothing
    /// is handed over before the session is reconciled.
    mutating func drain() -> [PhoneEffect] {
        guard reconciled else { return [] }
        var effects: [PhoneEffect] = []
        while let envelope = waiting[delivered + 1] {
            let number = delivered + 1
            waiting[number] = nil
            delivered = number
            guard let messageID = envelope.messageID else { continue }
            func entry(_ body: LinkEnvelope.Body) -> PhoneEffect {
                var shown = ShownEntry(
                    body: body, messageID: messageID, role: envelope.role, originDevice: envelope.originDevice,
                    attachedTo: envelope.attachedTo, sentAt: envelope.sentAt, number: number)
                shown.fileName = envelope.fileName
                shown.fileClass = envelope.fileClass
                return .show(shown)
            }
            if case .chat(let text) = envelope.body, let part = envelope.part {
                if case .complete(let whole, _) = assembler.take(part, text: text, number: number) {
                    effects.append(entry(.chat(whole)))
                }
                continue
            }
            if case .inlineFile(let description, let data) = envelope.body, let part = envelope.part {
                // (Stage S10) A group is of one kind: a text's part does not
                // continue a file's group, nor the other way round.
                if case .complete(let whole, _) = assembler.take(part, text: data, number: number, file: true) {
                    effects.append(entry(.inlineFile(description, whole)))
                }
                continue
            }
            assembler.reset()
            // (Stage S11.) A relay set the assistant announces: shown as
            // any entry (the app stores it, and shows nothing for it), and
            // adopted when it is stored. A set that is not one this link
            // can use (none, more than the schema allows, an address that
            // is not one) is shown and not adopted.
            if case .control(let message) = envelope.body, message.type == .relays,
               let set = message.value("set")?.arrayValue?.compactMap({ $0.stringValue }),
               !set.isEmpty, set.count <= 8, set.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }) {
                announcedRelays[number] = set
            }
            effects.append(entry(envelope.body))
        }
        return effects
    }

    /// The app has stored everything up to `number`: the position is
    /// saved, then acknowledged. Only numbers of entries that were shown.
    public mutating func stored(through number: Int64, now: LinkTime) throws -> [PhoneEffect] {
        guard phase == .paired, number <= delivered else { throw LinkFailure.unknownReceipt }
        guard number > document.have else { return [] }
        var next = document
        next.have = number
        // (Stage S11.) The newest relay set announced up to this number is
        // adopted in the same save.
        let adopted = announcedRelays.filter { $0.key <= number }.max { $0.key < $1.key }?.value
        if let adopted { next.relays = adopted }
        guard save(next) else { throw LinkFailure.storage(.app) }
        announcedRelays = announcedRelays.filter { $0.key > number }
        return acknowledgement(now: now) + (adopted.map { [PhoneEffect.relaysChanged($0)] } ?? [])
    }

    /// (Stage S11, plan §7.1.) Whether the app is in front, in the
    /// background or away: an ephemeral `presence`, never stored, never
    /// counted as use. Nothing is sent while the link has no session.
    public func presence(_ state: String, now: LinkTime) throws -> [PhoneEffect] {
        guard phase == .paired, reconciled else { throw LinkFailure.notReady }
        let message = try ControlMessage(.presence, [.text("state", state)])
        guard let effect = transmission(message, now: now) else { throw LinkFailure.transport }
        return [effect]
    }

    func acknowledgement(now: LinkTime) -> [PhoneEffect] {
        guard let message = try? ControlMessage(.ack, [.number("upto", document.have)]) else { return [] }
        return [transmission(message, now: now)].compactMap { $0 }
    }

    // MARK: Sending

    /// A text or a file from the user: numbered in the current
    /// generation, saved, then transmitted, and transmitted again until
    /// the assistant answers.
    ///
    /// Stage S10: a file carries its name and class; an inline file is
    /// split like a text. `itemID`, when given, is the item's id (a file
    /// is uploaded before it is composed, and a text's files name the
    /// text's id in `of` before the text is written): a token of at most
    /// 64 bytes.
    public mutating func compose(
        _ body: LinkEnvelope.Body, attachedTo: String? = nil, now: LinkTime, entropy: inout some LinkEntropySource,
        itemID chosen: String? = nil, fileName: String? = nil, fileClass: LinkEnvelope.FileClass? = nil
    ) throws -> [PhoneEffect] {
        try compose(body, attachedTo: attachedTo, now: now, entropy: &entropy, itemID: chosen,
                    fileName: fileName, fileClass: fileClass, retryClock: nil)
    }

    /// For multipart sends, read the same clock that supplied `now` once
    /// when the transmissions are ready. Only the first retry interval
    /// starts then. The message and all its parts keep the original time.
    public mutating func compose(
        _ body: LinkEnvelope.Body, attachedTo: String? = nil, now: LinkTime, entropy: inout some LinkEntropySource,
        itemID chosen: String? = nil, fileName: String? = nil, fileClass: LinkEnvelope.FileClass? = nil,
        retryClock: (() -> LinkTime)?
    ) throws -> [PhoneEffect] {
        if case .control = body { throw LinkFailure.transport }
        if let chosen {
            guard LinkText.isToken(chosen, maximumBytes: 64), !document.items.contains(where: { LinkText.same($0.itemID, chosen) }) else {
                throw LinkFailure.transport
            }
        }
        return try enqueue(
            body, itemID: chosen ?? LinkHex.encode(entropy.nextBytes(8)), attachedTo: attachedTo, now: now,
            fileName: fileName, fileClass: fileClass, retryClock: retryClock)
    }

    /// A typed request. A mutation without a secret is numbered and kept
    /// until answered; one that carries a secret is transmitted outside
    /// the numbered stream and never stored; an inquiry is transmitted once.
    public mutating func request(_ message: ControlMessage, now: LinkTime) throws -> [PhoneEffect] {
        guard phase == .paired, let transport = message.transport(sentBy: .phone) else { throw LinkFailure.transport }
        guard document.duties.isEmpty else { throw LinkFailure.notReady }
        if transport == .numbered {
            guard let requestID = message.requestID else { throw LinkFailure.transport }
            return try enqueue(.control(message), itemID: requestID, attachedTo: nil, now: now)
        }
        if message.requestClass == .secretMutation, let requestID = message.requestID {
            // An id is one request with one issue time: asking again with
            // the same id is a resend of the one that is waiting.
            if let pending = pendingRequests[requestID] {
                guard let effect = transmission(pending.message, now: now, issuedAt: pending.issuedAt, acknowledging: true) else {
                    throw LinkFailure.transport
                }
                return [effect]
            }
            guard pendingRequests.count < PhoneLink.maximumPendingRequests else { throw LinkFailure.busy }
            guard let effect = transmission(message, now: now, issuedAt: now, acknowledging: true) else { throw LinkFailure.transport }
            pendingRequests[requestID] = (message: message, issuedAt: now, count: 1, at: now)
            return [effect]
        }
        guard let effect = transmission(message, now: now, acknowledging: true) else { throw LinkFailure.transport }
        return [effect]
    }

    private mutating func enqueue(
        _ body: LinkEnvelope.Body, itemID: String, attachedTo: String?, now: LinkTime,
        fileName: String? = nil, fileClass: LinkEnvelope.FileClass? = nil, retryClock: (() -> LinkTime)? = nil
    ) throws -> [PhoneEffect] {
        // Nothing is written while erasing is owed: the erase would take
        // it with the old chat.
        guard phase == .paired, document.duties.isEmpty else { throw LinkFailure.notReady }
        var envelope = LinkEnvelope(
            body: body, sentAt: now, messageID: itemID, generation: document.generation, attachedTo: attachedTo,
            fileName: fileName, fileClass: fileClass)
        var next = document
        var added: [Item] = []
        do {
            var pieces: [String?] = [nil]
            var splittable: String?
            switch body {
            case .chat(let text): splittable = text
            case .inlineFile(_, let data): splittable = data
            case .file, .control: splittable = nil
            }
            if let text = splittable {
                // Measured with the acknowledgement tag every transmission adds, at its widest.
                var measured = envelope
                measured.acknowledges = LinkNumber.maximum
                pieces = try LinkMeasure.pieces(of: text, envelope: measured)
            }
            for (offset, piece) in pieces.enumerated() {
                if let piece {
                    switch body {
                    case .inlineFile(let description, _): envelope.body = .inlineFile(description, piece)
                    default: envelope.body = .chat(piece)
                    }
                    envelope.part = pieces.count > 1 ? LinkEnvelope.Part(index: offset + 1, count: pieces.count, group: itemID) : nil
                }
                let tags = try envelope.sharedTags()
                guard LinkMeasure.fits(kind: envelope.kind, content: envelope.content, sharedTags: tags + [["ack", String(LinkNumber.maximum)]]) else {
                    throw LinkFailure.tooLarge
                }
                guard next.nextNumber < LinkNumber.maximum else { throw LinkFailure.numbersExhausted }
                added.append(Item(
                    generation: next.generation, number: next.nextNumber, itemID: itemID, kind: envelope.kind,
                    content: envelope.content, tags: tags, at: now.milliseconds))
                next.nextNumber += 1
            }
        } catch let failure as LinkEnvelope.Failure {
            throw LinkFailure.envelope(failure)
        } catch let failure as LinkChunks.Failure {
            throw LinkFailure.chunks(failure)
        }
        next.items += added
        guard save(next) else { throw LinkFailure.storage(.app) }
        let effects = added.compactMap { transmit($0) }
        var firstAttempt = now
        if added.count > 1, effects.count == added.count, let retryClock {
            firstAttempt = max(now, retryClock())
        }
        for item in added {
            attempts[item.number] = (count: 1, at: firstAttempt)
        }
        return effects
    }

    /// The assistant's answer about one of our items or requests.
    private mutating func answerReceived(
        _ message: ControlMessage, now: LinkTime, entropy: inout some LinkEntropySource
    ) -> [PhoneEffect] {
        guard let itemID = message.text("mid"), let state = message.text("state") else { return [] }
        let final = LinkText.list(ControlWords.settled, has: state) || LinkText.same(state, "accepted")
        let report = PhoneEffect.outcome(
            itemID: itemID, state: state, ok: message.flag("ok"), code: message.text("code"), text: message.text("text"))
        guard let generation = message.number("gen"), let number = message.number("seq") else {
            // About an unnumbered request.
            guard pendingRequests[itemID] != nil else { return [] }
            if LinkText.same(state, "stale") {
                // Issued under a generation the assistant has left: the
                // session tells which one it is in now.
                pendingRequests[itemID] = nil
                return [report] + prompted(now: now, entropy: &entropy)
            }
            if final || LinkText.same(state, "conflict") || LinkText.same(state, "expired") { pendingRequests[itemID] = nil }
            return [report]
        }
        if LinkText.same(state, "stale") {
            // The assistant is in a newer generation than we know.
            guard generation == document.generation else { return [] }
            return prompted(now: now, entropy: &entropy)
        }
        guard generation == document.generation,
              document.items.contains(where: { $0.number == number && LinkText.same($0.itemID, itemID) }) else { return [] }
        guard final else { return [report] }
        var next = document
        next.items.removeAll { $0.number == number }
        guard save(next) else { return [] }
        attempts[number] = nil
        return [report]
    }

    /// Time passes: whatever is unanswered and due is transmitted again,
    /// each time as a new wrap.
    public mutating func tick(now: LinkTime, entropy: inout some LinkEntropySource) -> [PhoneEffect] {
        var effects: [PhoneEffect] = []
        if phase == .pairing, let pairRequest, let pairAt,
           pairAt.adding(seconds: LinkRetry.delay(afterAttempt: pairAttempts)) <= now {
            self.pairAt = now
            pairAttempts += 1
            if let effect = transmission(pairRequest, now: now) { effects.append(effect) }
        }
        guard phase == .paired else { return effects }
        if promptDeferred, let promptedAt, promptedAt.adding(seconds: PhoneLink.helloSpacingSeconds) <= now {
            promptDeferred = false
            self.promptedAt = now
            return effects + beginSession(now: now, entropy: &entropy) + tickItems(now: now)
        }
        return effects + tickItems(now: now)
    }

    private mutating func tickItems(now: LinkTime) -> [PhoneEffect] {
        var effects: [PhoneEffect] = []
        if challenge != nil, let helloAt, helloAt.adding(seconds: LinkRetry.delay(afterAttempt: helloAttempts)) <= now {
            self.helloAt = now
            helloAttempts += 1
            effects += helloEffects(now: now)
        }
        // Our `sync` goes out again until the assistant confirms it: one
        // that was lost would leave the assistant without a session.
        if reconciled, let pending = unconfirmed, pending.at.adding(seconds: LinkRetry.delay(afterAttempt: pending.count)) <= now {
            unconfirmed = (echo: pending.echo, count: pending.count + 1, at: now)
            if let effect = closing(echo: pending.echo, now: now) { effects.append(effect) }
        }
        for item in document.items {
            let attempt = attempts[item.number] ?? (count: 0, at: LinkTime(milliseconds: 0))
            guard attempt.count == 0 || attempt.at.adding(seconds: LinkRetry.delay(afterAttempt: attempt.count)) <= now else { continue }
            attempts[item.number] = (count: attempt.count + 1, at: now)
            if let effect = transmit(item) { effects.append(effect) }
        }
        for (requestID, pending) in pendingRequests.sorted(by: { $0.key < $1.key }) {
            // At its deadline by our clock we stop repeating it and tell
            // the app. That cancels nothing: a copy still on its way runs
            // if it arrives before the assistant's clock passes the
            // deadline, and a handler that is running ends when it ends.
            // The app reads `state` again to learn what became of it.
            guard pending.issuedAt.adding(seconds: AssistantLink.requestLifetimeSeconds) > now else {
                pendingRequests[requestID] = nil
                effects.append(.outcome(itemID: requestID, state: "expired", ok: nil, code: nil, text: nil))
                continue
            }
            guard pending.at.adding(seconds: LinkRetry.delay(afterAttempt: pending.count)) <= now else { continue }
            pendingRequests[requestID] = (message: pending.message, issuedAt: pending.issuedAt, count: pending.count + 1, at: now)
            if let effect = transmission(pending.message, now: now, issuedAt: pending.issuedAt, acknowledging: true) {
                effects.append(effect)
            }
        }
        return effects
    }
}
