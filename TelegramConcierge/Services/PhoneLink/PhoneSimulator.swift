import BrigliaLink
import Foundation
import NIOCore

/// What the simulator's "app" keeps: its device key, the link's file, and
/// the chat of each assistant. `briglia __phone-sim` keeps them in a
/// directory; the transport selftest keeps them in memory and makes them
/// fail.
protocol PhoneSimStore: AnyObject {
    var linkStorage: any LinkStorage { get }
    func loadKey() -> PhoneSimStored<LinkSecretKey>
    /// Durable when it returns.
    func saveKey(_ key: LinkSecretKey) throws
    /// Stores one entry of an assistant's chat under its number. Storing
    /// a number again changes nothing. Durable when it returns.
    func storeEntry(_ entry: PhoneSimEntry, assistant: String) throws
    func chat(of assistant: String) -> PhoneSimStored<[PhoneSimEntry]>
    /// Erases an assistant's chat. Durable when it returns; erasing what
    /// is not there succeeds.
    func eraseChat(of assistant: String) throws
}

enum PhoneSimStored<Value> {
    case absent
    case value(Value)
    /// It is there and cannot be read. Never the same as absent.
    case unreadable
}

struct PhoneSimEntry: Sendable, Equatable {
    let number: Int64
    let role: String
    let text: String
}

/// A phone end hosted by the CLI (phone channel stage S4): `PhoneLink`, a
/// `RelaySet` to the relays its pairing names, and a stand-in for the app
/// (a chat store). It is the simulator behind `briglia __phone-sim`, and
/// it does what the iOS app's host must do:
///
/// - **One owner.** Everything that touches the link runs on this actor,
///   one step at a time; the relays' deliveries are taken in order.
/// - **Sessions.** A paired link that is neither reconciled nor opening a
///   session, with a relay reachable, gets `beginSession` (at most once
///   per `sessionSpacing`): at the start, when the connections come back,
///   and when the link started again from its file after a failed save.
///   When every connection is gone the link is told (`linkDown`).
/// - **Erasing first, and by itself.** What the link says must be erased
///   (`.erase`, also from `start` and from `beginSession`, paired or not)
///   is erased durably before `erased` is called. Erasing is local work:
///   whenever the link owes an erase (`mustErase`), whatever the phase
///   and with or without a relay, it is tried, and tried again after a
///   failure on a bounded schedule (`eraseRetryMilliseconds`), until it
///   is done. No session is needed for it and none is opened before it.
/// - **The link's state, not only its effects.** A save that reports a
///   failure may have reached the file; the link then starts again from
///   the file and the operation returns no effects. So after every
///   operation the host compares what it believes with what the link
///   says (`reconcile`): a pairing that ended is withdrawn from the relays
///   and reported whether or not an `.unpaired` effect was seen, and a
///   pairing that was confirmed is reported whether or not `.paired` was.
/// - **Storage that cannot be read is tried again.** A key or a link file
///   that cannot be read concludes nothing ("unreadable" is never "not
///   paired"); the host reads again on the same schedule.
/// - **No pairing known, no transport.** While the key or the link's file
///   cannot be read (`indeterminate`: at the start, or after a save that
///   reported a failure and could not be read back) the host does not know
///   whether there is a pairing, and what the link holds in memory is the
///   document from before. It then concludes neither that the pairing
///   ended nor that it still stands: **it has no relay connections at
///   all** (`suspend`). Nothing that waited is published, no relay is
///   dialled, no session transmits anything after a relay's
///   authentication, nothing is read from a relay, opened or asked to be
///   deleted, nothing is stored or erased, no session is opened, and what
///   the link said before (the rest of its effects) is void. When the file
///   can be read again the pairing is reconciled first (`reconcile`), and
///   only a pairing that still stands gets connections again: new ones,
///   over which the link's new session transmits again what its file
///   holds. What is lost with the old connections is what the link does
///   not keep in its file: a farewell, a request that carries a secret, an
///   inquiry (plan §26 rows 3 and 21).
/// - **Refused, taken, or not known yet.** An operation of the user whose
///   save reported a failure and could not be read back is neither
///   refused nor taken: it is `undetermined`, said so, and what became of
///   it is reported once, when the file can be read (`.determined`). At
///   most one operation can be in that state: while the file cannot be
///   read every further one is refused before it writes (`unreadable`).
/// - **Nothing from a document it may not use.** While the device key
///   cannot be read the host holds no started link at all (`boot` puts an
///   unstarted one in its place: phase `idle`), so nothing the link held
///   in memory before can be acted on by any entry; while the link's file
///   cannot be read the link itself is `paused`. Every operation that
///   erases, saves or transmits checks `indeterminate` before its first
///   effect, and none of them has a suspension point between that check
///   and its last effect (`pair`, `start`, `say`, `request`, `forget`,
///   `openSession` and `tick` do not await anything).
/// - **Starting again is a start.** `start` on a host that is running
///   ends the relay set it had before it reads anything: the link is
///   made again from its file, and only a pairing found there gets
///   connections, new ones. What the former set still held (a pairing
///   request without an answer, a farewell) does not go on by itself
///   beside a link that no longer knows of it.
/// - **Stored, then acknowledged.** An entry is stored before `stored`
///   moves the position; a failed store starts the link again from its
///   file, so the entry comes again.
/// - **A key per pairing** (plan §25 row 10), saved before the pairing
///   request leaves, **and an empty chat per pairing** (plan §5.2).
actor PhoneSimulator {
    struct Configuration: Sendable {
        var deviceName = "Simulator"
        var app = "briglia-sim"
        var platform = "sim"
        var tickMilliseconds: Int64 = 1_000
        /// At most one session opened by the host in this many seconds.
        var sessionSpacing: Int64 = 5
        var timing = RelayTiming()
        /// `wss://` relays are dialled (never in a test).
        var allowLive = false
        /// After a failed erase, or storage that could not be read, the
        /// next try waits this long: one entry per failure in a row, the
        /// last one for ever.
        var eraseRetryMilliseconds: [Int64] = [1_000, 5_000, 15_000, 60_000]
    }

    enum Failure: Error, Equatable {
        /// The pairing code names a relay the simulator may not dial.
        case liveRelay(String)
        case relay(String)
        case notReady
        /// The device key cannot be read or saved.
        case key
        /// The chat of an earlier pairing could not be erased.
        case chat
        /// The link's file (or the device key) could not be read when the
        /// operation was asked. This call wrote nothing and transmitted
        /// nothing: it is refused, and may be asked again later. (What the
        /// pairing is, the host does not know either.)
        case unreadable
        /// The save reported a failure and the file could not be read
        /// back: whether the operation was taken is **not known yet**.
        /// This is not a refusal. The caller must not ask again in order
        /// to retry (a text would be there twice; a request must keep its
        /// id): the host reads the file again and reports what became of
        /// the operation (`Report.determined`), once. If the app ends
        /// before that, the link's state at the next start is the answer.
        case undetermined
    }

    /// An operation of the user whose outcome was not known when it
    /// returned.
    enum Operation: Sendable, Equatable {
        case text(String)
        /// A numbered request, by its id.
        case request(id: String)
        case forget
    }

    /// What "forget this assistant" came to.
    enum Forgetting: Sendable, Equatable {
        /// The pairing has ended (also when the save reported a failure
        /// after it had replaced the file, and the file said so).
        case ended
        /// Confirmed: the file is as it was, and so is the pairing.
        case unchanged
        /// The save reported a failure and the file could not be read
        /// back: ended or not is not known yet. Reported later
        /// (`.determined(.forget, taken:)`).
        case undetermined
        /// The link's file could not be read when it was asked: this call
        /// wrote nothing.
        case unreadable
    }

    enum Report: Sendable {
        case paired
        case unpaired
        case shown(PhoneSimEntry)
        case outcome(itemID: String, state: String, ok: Bool?, code: String?, text: String?)
        case erased(String)
        case lost(through: Int64)
        case notice(String)
        case connectivity(up: Int)
        case session(Int)
        case problem(String)
        /// What became of an operation that had returned `undetermined`:
        /// taken (the text or the request is queued; the pairing has
        /// ended) or not (nothing of it is in the file).
        case determined(Operation, taken: Bool)
        /// (Stage S11) The relay set the link adopted.
        case relays([String])
    }

    struct Snapshot: Sendable {
        var phase: PhoneLink.Phase
        var reconciled: Bool
        var opening: Bool
        var mustErase: Bool
        var storedThrough: Int64
        var unanswered: Int
        var relaysUp: Int
        /// Sessions this host opened.
        var sessions: Int
        var counted: [String: Int]
        var device: String?
        var assistant: String?
        /// Erases that failed in a row.
        var eraseFailures = 0
        /// The key or the link's file cannot be read: every other field
        /// of the link here is what memory held before, not what is so.
        var indeterminate = false
        /// The operation whose outcome is not known yet.
        var undetermined: Operation?
        /// Ticks this host has completed.
        var ticks = 0
    }

    private let store: any PhoneSimStore
    private let loop: EventLoop
    private let clock: PhoneLinkClock
    private let configuration: Configuration
    private let report: @Sendable (Report) -> Void

    private var key: LinkSecretKey
    private var machine: PhoneLink
    private var intake = LinkIntake()
    private var entropy = SystemEntropy()
    private var set: RelaySet?
    private var pump: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var relaysUp = 0
    private var sessions = 0
    private var lastSessionAt: LinkTime?
    /// The assistant of the pairing, while there is one (the link forgets
    /// it at the moment the pairing ends).
    private var paired: LinkPublicKey?
    private var counted: [String: Int] = [:]
    /// The pairing ended: the connections close when nothing waits, or
    /// at this time.
    private var closeAt: LinkTime?
    /// `.paired` was reported for the pairing there is.
    private var announced = false
    private var hasKey = false
    /// The device key was read (it was there, or there is none).
    private var keyRead = false
    private var eraseFailures = 0
    private var eraseNotBefore: LinkTime?
    private var readFailures = 0
    private var readNotBefore: LinkTime?
    /// The app was stopped: a tick that was asleep then, and wakes
    /// afterwards, does nothing.
    private var stopped = false
    private var ticks = 0
    /// The one operation whose save reported a failure while the file
    /// could not be read back, and how many items were unanswered before
    /// it. No save happens while the file cannot be read, so when it can
    /// be read again the count tells whether the operation was taken.
    private var pending: (operation: Operation, unansweredBefore: Int)?

    init(
        store: any PhoneSimStore, loop: EventLoop, clock: PhoneLinkClock, configuration: Configuration = Configuration(),
        report: @escaping @Sendable (Report) -> Void = { _ in }
    ) {
        self.store = store
        self.loop = loop
        self.clock = clock
        self.configuration = configuration
        self.report = report
        // Replaced by the stored key at `start`, or by a new one at `pair`.
        var entropy = SystemEntropy()
        key = LinkSecretKey.generate(entropy: &entropy)
        machine = PhoneLink(device: key.publicKey, storage: store.linkStorage)
    }

    // MARK: The app's life

    /// The app starts: the key, the link's file, the connections, what
    /// must be erased. On a host that is running this is a start all the
    /// same: the relay set it had ends first (see the type's comment).
    /// Nothing is awaited here: two starts cannot interleave.
    func start() {
        retire()
        if ticker == nil {
            let pause = UInt64(max(configuration.tickMilliseconds, 10)) * 1_000_000
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pause)
                    await self?.tick()
                }
            }
        }
        stopped = false
        boot()
    }

    /// Reads the device key, then the link's file. A key that cannot be
    /// read concludes nothing; it is read again from `tick`.
    private func boot() {
        switch store.loadKey() {
        case .value(let stored):
            key = stored
            hasKey = true
        case .absent:
            hasKey = false
        case .unreadable:
            keyRead = false
            // Whatever link was in memory is not used while its key
            // cannot be read: an unstarted one (`idle`) refuses every
            // call by itself. The file is read when the key is.
            machine = PhoneLink(device: key.publicKey, storage: store.linkStorage)
            intake = LinkIntake()
            if readFailures == 0 { report(.problem("the device key cannot be read")) }
            postponeReading()
            return
        }
        keyRead = true
        machine = PhoneLink(device: key.publicKey, storage: store.linkStorage)
        intake = LinkIntake()
        paired = nil
        load()
    }

    /// Reads the link's file (again). One that cannot be read pauses the
    /// link; it is read again from `tick`.
    private func load() {
        let owed = machine.start()
        guard machine.currentPhase != .paused else {
            // (The caller ends a relay set that was running: `upkeep`
            // after `recover`, or `start`.)
            if readFailures == 0 { report(.problem("the link's file cannot be read")) }
            postponeReading()
            return
        }
        readFailures = 0
        readNotBefore = nil
        // The file says what became of the operation that was not known.
        if let pending {
            self.pending = nil
            let taken: Bool
            switch pending.operation {
            case .text, .request: taken = machine.unanswered > pending.unansweredBefore
            case .forget: taken = machine.currentPhase == .unpaired
            }
            report(.determined(pending.operation, taken: taken))
        }
        if !machine.mustErase {
            // (An erase whose record could not be saved, and was.)
            eraseFailures = 0
            eraseNotBefore = nil
        }
        // A pairing found in the file is not news.
        if paired == nil { announced = machine.currentPhase == .paired }
        // Relays are dialled (again) only for a pairing the file has. One
        // that ended while it could not be read gets no connection:
        // `run` reconciles it first, with nothing left to withdraw.
        if machine.currentPhase == .paired, !hasKey {
            // The pairing is in the link's file and its key is gone: no
            // session could ever be reconciled with another key.
            report(.problem("the phone is paired and its device key is missing"))
        } else if machine.currentPhase == .paired, set == nil {
            do {
                try plug(machine.relays)
            } catch {
                report(.problem("a relay of the pairing cannot be dialled: \(error)"))
            }
        }
        run(owed)
        upkeep()
    }

    private func wait(afterFailures failures: Int) -> Int64 {
        let steps = configuration.eraseRetryMilliseconds
        return steps.isEmpty ? 1_000 : steps[min(max(failures, 1) - 1, steps.count - 1)]
    }

    private func postponeReading() {
        readFailures += 1
        readNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: readFailures))
    }

    private func postponeErasing() {
        eraseFailures += 1
        eraseNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: eraseFailures))
    }

    /// The key or the link's file could not be read: it is read again.
    private func recover(force: Bool = false) {
        guard !keyRead || machine.currentPhase == .paused else { return }
        if !force, let readNotBefore, readNotBefore > clock.now() { return }
        if keyRead { load() } else { boot() }
    }

    func stop() async {
        stopped = true
        ticker?.cancel()
        ticker = nil
        await unplug()
    }

    /// The pairing code was scanned. Refused with `Failure.unreadable`,
    /// before anything is erased, saved or dialled, while the key or the
    /// link's file cannot be read: the file may hold a pairing, and the
    /// key in the store may be that pairing's. Nothing is awaited between
    /// that check and the last effect.
    func pair(payload: String, reservedForTesting: LinkSecretKey? = nil) throws {
        let offer: PairingOffer
        do {
            offer = try PairingOffer(payload: payload)
        } catch {
            throw Failure.relay("not a pairing code")
        }
        let endpoints = try offer.relays.map { try endpoint($0) }
        guard !indeterminate else {
            upkeep()
            throw Failure.unreadable
        }
        guard machine.currentPhase == .unpaired || machine.currentPhase == .pairing else { throw Failure.notReady }
        // A new pairing starts an empty chat (plan §5.2): whatever an
        // earlier pairing with this assistant left is erased first. Its
        // numbers would otherwise be taken for the new pairing's.
        do {
            try store.eraseChat(of: offer.assistant.hex)
        } catch {
            throw Failure.chat
        }
        // A key is one pairing: a new one, saved before anything leaves.
        let fresh = reservedForTesting ?? LinkSecretKey.generate(entropy: &entropy)
        do {
            try store.saveKey(fresh)
        } catch {
            throw Failure.key
        }
        retire()
        key = fresh
        hasKey = true
        keyRead = true
        machine = PhoneLink(device: fresh.publicKey, storage: store.linkStorage)
        intake = LinkIntake()
        // The connections of whatever was there before are gone, and with
        // them everything that waited: nothing is left to withdraw.
        paired = nil
        announced = false
        run(machine.start())
        let effects: [PhoneEffect]
        do {
            effects = try machine.pair(
                with: offer, deviceName: configuration.deviceName, app: configuration.app, platform: configuration.platform, now: clock.now())
        } catch {
            // Not paired, whatever the file holds now: a pairing request
            // leaves only after its save succeeded, and an unanswered
            // pairing does not outlive the link's start from its file.
            upkeep()
            throw error
        }
        connect(endpoints)
        run(effects)
        upkeep()
    }

    /// The user typed a text. Three outcomes:
    /// - it returns: the text is queued. (A save that reported a failure
    ///   may still have reached the file; when the file, read back, says
    ///   so, the text is queued after all, which is said as a problem.)
    /// - it throws `Failure.undetermined`: the save reported a failure and
    ///   the file could not be read back. **Not a refusal**: see there.
    /// - it throws anything else: the text was not taken, and the file
    ///   says so (`Failure.unreadable`: the file could not be read to
    ///   begin with, and nothing was written).
    @discardableResult
    func say(_ text: String) throws -> Int {
        let retryClock = clock
        try submit(.text(text)) { machine, now, entropy in
            try machine.compose(.chat(text), now: now, entropy: &entropy, retryClock: { retryClock.now() })
        }
        return machine.unanswered
    }

    /// Stage S10: a text with an id chosen by the app (its files name it
    /// in `of` before it is written). The same outcomes as `say`.
    @discardableResult
    func say(_ text: String, itemID: String) throws -> Int {
        let retryClock = clock
        try submit(.text(text)) { machine, now, entropy in
            try machine.compose(.chat(text), now: now, entropy: &entropy, itemID: itemID, retryClock: { retryClock.now() })
        }
        return machine.unanswered
    }

    /// Stage S10: a file of the app. Sealed with a fresh key, uploaded to
    /// the first two of `hosts` that take it (or, with `inline`, or when
    /// none does and it is small enough, sent through the relays), then
    /// composed. Returns the item id. Throws `FileFailure.noHost` when no
    /// host took it and it is too large for the relays.
    enum FileFailure: Error, Equatable { case noHost }

    @discardableResult
    func sendFile(
        _ bytes: [UInt8], mimeType: String, name: String? = nil, fileClass: LinkEnvelope.FileClass? = nil,
        attachedTo: String? = nil, hosts: [String], client: BlossomClient?, inline: Bool = false,
        description adjust: ((DirectMessage.FileDescription) -> DirectMessage.FileDescription)? = nil
    ) async throws -> String {
        var source = SystemEntropy()
        let sealed = try BlobCipher.seal(bytes, entropy: &source)
        var urls: [String] = []
        if !inline, let client {
            for host in hosts where urls.count < 2 {
                let key = LinkSecretKey.generate(entropy: &source)
                uploadKeys[sealed.storedSHA256 + " " + host] = key
                if case .success(let url) = await client.upload(sealed.stored, sha256Hex: sealed.storedSHA256, to: host, secret: key, now: clock.now().seconds) {
                    urls.append(url)
                }
            }
        }
        var description: DirectMessage.FileDescription
        let body: LinkEnvelope.Body
        if let first = urls.first {
            description = BlobCipher.description(of: sealed, url: first, fallbackURLs: Array(urls.dropFirst()), mimeType: mimeType)
            if let adjust { description = adjust(description) }
            body = .file(description)
        } else {
            guard sealed.stored.count <= BlossomClient.maximumInlineBytes else { throw FileFailure.noHost }
            description = BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: mimeType)
            if let adjust { description = adjust(description) }
            body = .inlineFile(description, BlobCipher.base64(sealed.stored))
        }
        let itemID = LinkHex.encode(source.nextBytes(8))
        let retryClock = clock
        try submit(.text("file " + itemID)) { machine, now, entropy in
            try machine.compose(body, attachedTo: attachedTo, now: now, entropy: &entropy, itemID: itemID,
                                fileName: name, fileClass: fileClass, retryClock: { retryClock.now() })
        }
        return itemID
    }

    /// Stage S10: the per-upload keys this "app" used (hash and host).
    private var uploadKeys: [String: LinkSecretKey] = [:]
    func uploadKey(sha: String, host: String) -> LinkSecretKey? { uploadKeys[sha + " " + host] }

    /// Stage S10: the files the assistant sent, as shown (description,
    /// name, class, inline data), in order.
    private(set) var filesShown: [(number: Int64, body: LinkEnvelope.Body, name: String?, fileClass: LinkEnvelope.FileClass?)] = []
    func shownFiles() -> [(number: Int64, body: LinkEnvelope.Body, name: String?, fileClass: LinkEnvelope.FileClass?)] { filesShown }
    /// Stage S10 (a copy of another phone's file, plan §5.2): each shown
    /// file's role and the short id of the phone it came from, by number.
    private(set) var fileMarks: [Int64: (role: LinkEnvelope.Role?, origin: String?)] = [:]

    /// A request of the app, with the same three outcomes as a text. A
    /// request that is not numbered (an inquiry, a request that carries a
    /// secret) is never saved, so it is never `undetermined`.
    /// (Stage S11) The app tells its assistant whether it is in front
    /// (`active`), in the background or away: ephemeral, never stored.
    func presence(_ state: String) throws {
        run(try machine.presence(state, now: clock.now()))
    }

    func request(_ message: ControlMessage) throws {
        try submit(.request(id: message.requestID ?? "")) { machine, now, _ in try machine.request(message, now: now) }
    }

    private func submit(
        _ operation: Operation, _ body: (inout PhoneLink, LinkTime, inout SystemEntropy) throws -> [PhoneEffect]
    ) throws {
        guard !indeterminate else {
            upkeep()
            throw Failure.unreadable
        }
        let before = machine.unanswered
        do {
            run(try body(&machine, clock.now(), &entropy))
        } catch {
            if indeterminate {
                // The link was readable when the operation began and is
                // not now: its own save reported the failure, and nothing
                // says whether the file took it. Memory still shows the
                // document from before, which proves nothing.
                pending = (operation, before)
                upkeep()
                throw Failure.undetermined
            }
            guard machine.unanswered > before else {
                upkeep()
                throw error
            }
            switch operation {
            case .text: report(.problem("the save reported a failure and the text is queued"))
            default: report(.problem("the save reported a failure and the request is queued"))
            }
        }
        upkeep()
    }

    /// "Forget this assistant". `ended` also when the save reported a
    /// failure after it had replaced the file: the pairing has ended then,
    /// and what follows from that (withdrawing what waited, erasing the
    /// chat, closing the connections) is done from the link's state. No
    /// farewell can be sent in that case: the link had already forgotten
    /// the assistant. `undetermined` when the save reported a failure and
    /// the file cannot be read back: the host then has no connections
    /// until it can (nothing that waited for the assistant is published
    /// meanwhile), and reports which it was.
    @discardableResult
    func forget() -> Forgetting {
        guard !indeterminate else {
            upkeep()
            return .unreadable
        }
        // (The simulator is "forget and delete the chat": its chat store is
        // keyed by number and does not outlive a pairing. An app keeps the
        // chat with the plain form.)
        let effects = machine.forget(erase: true, now: clock.now())
        // What the save came to, before anything that follows it (the
        // erase of the chat has a save of its own).
        let phase = machine.currentPhase
        if phase == .paused { pending = (.forget, machine.unanswered) }
        run(effects)
        upkeep()
        switch phase {
        case .unpaired:
            return .ended
        case .paused:
            report(.problem("it is not known yet whether the assistant was forgotten"))
            return .undetermined
        default:
            report(.problem("the assistant could not be forgotten"))
            return .unchanged
        }
    }

    /// The app came to the foreground: whatever waited for its time is
    /// tried now, and a new session is opened.
    func openSession() {
        lastSessionAt = nil
        eraseNotBefore = nil
        recover(force: true)
        if machine.currentPhase == .paired, relaysUp > 0 { begin() }
        upkeep()
    }

    func snapshot() -> Snapshot {
        Snapshot(
            phase: machine.currentPhase, reconciled: machine.isReconciled, opening: machine.isOpeningSession, mustErase: machine.mustErase,
            storedThrough: machine.storedThrough, unanswered: machine.unanswered, relaysUp: relaysUp, sessions: sessions,
            counted: counted, device: key.publicKey.hex, assistant: machine.assistant?.hex, eraseFailures: eraseFailures,
            indeterminate: indeterminate, undetermined: pending?.operation, ticks: ticks)
    }

    func relayStatus() async -> RelaySet.Status? {
        await set?.status()
    }

    /// Test seam: the relay set, to cut a connection.
    func currentSet() -> RelaySet? { set }

    // MARK: Relays

    private func endpoint(_ address: String) throws -> RelayEndpoint {
        if let loopback = try? RelayEndpoint(loopback: address) { return loopback }
        guard let production = try? RelayEndpoint(address: address) else { throw Failure.relay(address) }
        guard configuration.allowLive else { throw Failure.liveRelay(address) }
        return production
    }

    private func plug(_ addresses: [String]) throws {
        connect(try addresses.map { try endpoint($0) })
    }

    private func connect(_ endpoints: [RelayEndpoint]) {
        let set = RelaySet(endpoints: endpoints, identity: key, loop: loop, timing: configuration.timing, clock: clock)
        self.set = set
        relaysUp = 0
        closeAt = nil
        pump = Task { [weak self] in
            while let event = await set.next() {
                await self?.handle(event, from: set)
            }
        }
        set.start()
    }

    /// Ends the relay set and waits for it. Everything of the host is
    /// let go before the first wait: whatever runs on the actor meanwhile
    /// (a start, a pairing) finds no set, and what it makes is its own.
    private func unplug() async {
        guard let set else { return }
        let pump = self.pump
        self.set = nil
        self.pump = nil
        relaysUp = 0
        closeAt = nil
        await set.stop()
        _ = await pump?.value
    }

    /// The same without waiting (the set is ended when this returns:
    /// `RelaySet.shut`), for the operations that must not be suspended.
    private func retire() {
        guard let set else { return }
        self.set = nil
        pump = nil
        relaysUp = 0
        closeAt = nil
        set.shut()
    }

    private func handle(_ event: RelaySetEvent, from source: RelaySet) {
        // What an earlier pairing's connections still deliver is not ours.
        // (There is no set while the file cannot be read: every entry
        // point that can find it unreadable ends in `suspend`.)
        guard let set, set === source else { return }
        switch event {
        case .connectivity(let up):
            let before = relaysUp
            relaysUp = up
            report(.connectivity(up: up))
            // Every connection is gone: what arrives after the next one
            // waits for a new session. (Changes nobody took are handed
            // over as their result, and a loss of every connection is
            // always part of it: `RelayInbox`.)
            if up == 0, before > 0 { machine.linkDown() }
        case .wrap(let wrap, _, _):
            let now = clock.now()
            let gate = machine
            switch intake.take(wrap, recipient: key, now: now, admits: { gate.admitsSigner($0) }) {
            case .opened(let opened):
                run(machine.receive(opened, now: now, entropy: &entropy))
                // Processed (and stored, where there was something to
                // store): the relays are asked to forget it. (When the
                // link stopped knowing its file while it worked on the
                // wrap, the wrap is not dealt with: `upkeep` below ends
                // the set, this request with it, and forgets that the
                // wrap was seen.)
                if opened.stored { set.requestDeletion(of: [opened.wrapID]) }
            case .refused(.duplicate):
                // A relay still has a wrap that was dealt with (it may
                // have got it after the request to forget it).
                if wrap.kind == GiftWrap.durableKind { set.requestDeletion(of: [wrap.id]) }
            case .refused:
                break
            }
        }
        upkeep()
    }

    private func tick() {
        guard !stopped else { return }
        recover()
        let now = clock.now()
        run(machine.tick(now: now, entropy: &entropy))
        upkeep()
        if let closeAt, let set {
            Task { [weak self] in
                let waiting = await set.status().waiting
                await self?.closeIfDone(set, waiting: waiting, deadline: closeAt)
            }
        }
        ticks += 1
    }

    private func closeIfDone(_ candidate: RelaySet, waiting: Int, deadline: LinkTime) async {
        guard let set, set === candidate, closeAt != nil, machine.currentPhase != .paired, machine.currentPhase != .pairing,
              waiting == 0 || clock.now() >= deadline else { return }
        await unplug()
    }

    /// After every operation: what the link's state asks of the host,
    /// whether or not an effect said so.
    private func upkeep() {
        suspend()
        reconcile()
        serviceErasures()
        drive()
        // The record of an erase, or the number of the session just
        // opened, could not be written and read back: the set ends in
        // this step, not at the next one.
        suspend()
    }

    /// The key or the link's file cannot be read: whether there is a
    /// pairing is not known, and what the link holds in memory is the
    /// document from before the last save.
    private var indeterminate: Bool {
        !keyRead || machine.currentPhase == .paused || machine.currentPhase == .idle
    }

    /// No pairing known, no transport (see the type's comment). The relay
    /// set is ended at once and let go: its tickets, what its relays'
    /// sessions kept for a retry, its deletion requests and whatever it
    /// had read and not handed over yet go with it. Wraps seen so far are
    /// forgotten too: one that was being worked on when the file stopped
    /// being readable was not dealt with, and must not be taken for a
    /// duplicate (and asked to be deleted) when a relay delivers it again.
    private func suspend() {
        guard indeterminate else { return }
        intake = LinkIntake()
        guard let set else { return }
        self.set = nil
        relaysUp = 0
        closeAt = nil
        set.shut()
        report(.connectivity(up: 0))
    }

    /// The pairing, as the link's state has it now, against what the host
    /// believed. An operation whose save reported a failure after it had
    /// replaced the file returns no effects, and the link has started
    /// again from the file: the end of a pairing (forgotten here, or
    /// removed on the computer) is then seen only here. What still waited
    /// to be published to that assistant is withdrawn, also from the
    /// relays' sessions; the connections close when nothing waits. A link
    /// whose file cannot be read says nothing about the pairing, and
    /// nothing is concluded.
    private func reconcile() {
        let phase = machine.currentPhase
        guard !indeterminate else { return }
        let current = phase == .paired || phase == .pairing ? machine.assistant : nil
        if let former = paired, current.map({ LinkText.same($0.hex, former.hex) }) != true {
            set?.cancel(recipient: former)
            paired = nil
            announced = false
            report(.unpaired)
            // The farewell, if there is one, gets a moment to leave.
            if set != nil { closeAt = clock.now().adding(seconds: 10) }
        }
        if let current { paired = current }
        if phase == .paired, !announced {
            announced = true
            report(.paired)
        }
    }

    /// Erasing that is owed is local work: it needs no pairing, no relay
    /// and no session. It is tried whenever it is owed and its time has
    /// come, in every phase in which the link's file is readable.
    private func serviceErasures() {
        // Not from a document that may not be the file's any more.
        guard !indeterminate, machine.mustErase else { return }
        if let eraseNotBefore, eraseNotBefore > clock.now() { return }
        run(machine.chatsToErase.map { PhoneEffect.erase($0) })
    }

    /// The session rule (see the type's comment).
    private func drive() {
        guard set != nil, relaysUp > 0, machine.currentPhase == .paired, !machine.mustErase, !machine.isReconciled,
              !machine.isOpeningSession else { return }
        let now = clock.now()
        if let lastSessionAt, lastSessionAt.adding(seconds: configuration.sessionSpacing) > now { return }
        begin()
    }

    private func begin() {
        lastSessionAt = clock.now()
        let effects = machine.beginSession(now: clock.now(), entropy: &entropy)
        if machine.isOpeningSession {
            sessions += 1
            report(.session(sessions))
        }
        run(effects)
    }

    // MARK: Effects

    private func run(_ effects: [PhoneEffect]) {
        // The pairing ended (forgotten here, or removed on the computer):
        // what still waited to be published to that assistant is withdrawn
        // before the farewell, if there is one, is handed over. A text
        // typed before "forget" does not reach the assistant after it.
        // The link's state says it, with or without an `.unpaired` effect.
        reconcile()
        var queue = effects
        while !queue.isEmpty {
            // The link's file stopped being readable (a save of this very
            // run reported a failure, and so did the reading back): what
            // the link said before is void. Nothing of it is transmitted,
            // stored, erased or reported; the file, when it can be read,
            // says what is owed.
            guard !indeterminate else {
                suspend()
                return
            }
            switch queue.removeFirst() {
            case .transmit(let transmission):
                set?.transmit(transmission)
            case .show(let entry):
                guard let assistant = machine.assistant?.hex else { continue }
                let stored = PhoneSimEntry(number: entry.number, role: entry.role?.rawValue ?? "", text: PhoneSimulator.text(of: entry.body))
                do {
                    try store.storeEntry(stored, assistant: assistant)
                } catch {
                    // Not stored, so not acknowledged. The link has moved
                    // past the entry in memory: it starts again from its
                    // file, and the session that follows brings the entry
                    // again.
                    report(.problem("an entry could not be stored"))
                    queue = machine.start()
                    continue
                }
                report(.shown(stored))
                switch entry.body {
                case .file, .inlineFile:
                    filesShown.append((entry.number, entry.body, entry.fileName, entry.fileClass))
                    fileMarks[entry.number] = (entry.role, entry.originDevice)
                default: break
                }
                // A failed save here was handled inside the link (it read
                // its file again); the session rule does the rest.
                queue += (try? machine.stored(through: entry.number, now: clock.now())) ?? []
            case .outcome(let itemID, let state, let ok, let code, let text):
                report(.outcome(itemID: itemID, state: state, ok: ok, code: code, text: text))
            case .erase(let assistant):
                // One schedule for all erasing: after a failure nothing
                // is tried before its time (`serviceErasures` does then).
                if let eraseNotBefore, eraseNotBefore > clock.now() { continue }
                do {
                    try store.eraseChat(of: assistant.hex)
                } catch {
                    // Still owed, and tried again by this host, paired or
                    // not, connected or not.
                    report(.problem("a chat could not be erased"))
                    postponeErasing()
                    continue
                }
                report(.erased(assistant.hex))
                queue += machine.erased(assistant, now: clock.now(), entropy: &entropy)
                if machine.chatsToErase.contains(where: { LinkText.same($0.hex, assistant.hex) }) {
                    // The chat is gone and the link could not write that
                    // down: the duty stays, and is done again later.
                    postponeErasing()
                } else {
                    eraseFailures = 0
                    eraseNotBefore = nil
                }
            case .lost(let through):
                report(.lost(through: through))
            case .paired, .unpaired:
                // Reported from the link's state (`reconcile`), which
                // also sees what a failed save left without an effect.
                reconcile()
            case .notice(let message):
                // Private enrollment controls must never become simulator
                // diagnostics. The loopback check inspects the sealed event.
                if message.has("grant") { continue }
                report(.notice(message.encoded()))
            case .counted(let counter):
                counted[counter.rawValue, default: 0] += 1
            case .relaysChanged(let addresses):
                // (Stage S11) The assistant's new relay set is in the
                // link's file: the connections follow it now.
                report(.relays(addresses))
                // New connections are a new session (its `sync` carries the
                // acknowledgement, which the old connections may not have
                // delivered before they ended).
                machine.linkDown()
                retire()
                do {
                    try plug(addresses)
                } catch {
                    report(.problem("a relay of the new set cannot be dialled"))
                }
            }
        }
    }

    static func text(of body: LinkEnvelope.Body) -> String {
        switch body {
        case .chat(let text): return text
        case .file(let description): return "file " + description.url
        case .inlineFile(let description, let data): return "inline " + description.encryptedSHA256 + " " + String(data.utf8.count)
        case .control(let message): return message.encoded()
        }
    }
}
