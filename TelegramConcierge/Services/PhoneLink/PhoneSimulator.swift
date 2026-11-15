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
    /// must be erased.
    func start() async {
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
            if readFailures == 0 { report(.problem("the link's file cannot be read")) }
            postponeReading()
            return
        }
        readFailures = 0
        readNotBefore = nil
        // A pairing found in the file is not news.
        if paired == nil { announced = machine.currentPhase == .paired }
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

    /// The pairing code was scanned.
    func pair(payload: String) async throws {
        let offer: PairingOffer
        do {
            offer = try PairingOffer(payload: payload)
        } catch {
            throw Failure.relay("not a pairing code")
        }
        let endpoints = try offer.relays.map { try endpoint($0) }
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
        let fresh = LinkSecretKey.generate(entropy: &entropy)
        do {
            try store.saveKey(fresh)
        } catch {
            throw Failure.key
        }
        await unplug()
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
            upkeep()
            throw error
        }
        connect(endpoints)
        run(effects)
        upkeep()
    }

    /// The user typed a text. It throws when the text was not taken. A
    /// save that reported a failure may still have reached the file: the
    /// text is then queued after all (the link has read its file again),
    /// which is said as a problem, not as a refusal.
    @discardableResult
    func say(_ text: String) throws -> Int {
        let before = machine.unanswered
        do {
            run(try machine.compose(.chat(text), now: clock.now(), entropy: &entropy))
        } catch {
            guard machine.unanswered > before else {
                upkeep()
                throw error
            }
            report(.problem("the save reported a failure and the text is queued"))
        }
        upkeep()
        return machine.unanswered
    }

    /// A request of the app. It throws when the request was not taken.
    /// As for a text, a numbered request whose save reported a failure
    /// may be queued after all: that is said as a problem, not thrown, so
    /// that the app does not take for refused what the assistant will run.
    func request(_ message: ControlMessage) throws {
        let before = machine.unanswered
        do {
            run(try machine.request(message, now: clock.now()))
        } catch {
            guard machine.unanswered > before else {
                upkeep()
                throw error
            }
            report(.problem("the save reported a failure and the request is queued"))
        }
        upkeep()
    }

    /// "Forget this assistant". False: the pairing is as it was (the save
    /// failed before it changed the file, or the file cannot be read).
    /// True also when the save reported a failure after it had replaced
    /// the file: the pairing has ended then, and what follows from that
    /// (withdrawing what waited, erasing the chat, closing the
    /// connections) is done from the link's state. No farewell can be
    /// sent in that case: the link had already forgotten the assistant.
    @discardableResult
    func forget() -> Bool {
        run(machine.forget(now: clock.now()))
        upkeep()
        guard machine.currentPhase == .unpaired else {
            report(.problem("the assistant could not be forgotten"))
            return false
        }
        return true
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
            counted: counted, device: key.publicKey.hex, assistant: machine.assistant?.hex, eraseFailures: eraseFailures)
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

    private func unplug() async {
        guard let set else { return }
        self.set = nil
        relaysUp = 0
        closeAt = nil
        await set.stop()
        _ = await pump?.value
        pump = nil
    }

    private func handle(_ event: RelaySetEvent, from source: RelaySet) {
        // What an earlier pairing's connections still deliver is not ours.
        guard let set, set === source else { return }
        switch event {
        case .connectivity(let up):
            let before = relaysUp
            relaysUp = up
            report(.connectivity(up: up))
            // Every connection is gone: what arrives after the next one
            // waits for a new session.
            if up == 0, before > 0 { machine.linkDown() }
        case .wrap(let wrap, _):
            let now = clock.now()
            let gate = machine
            switch intake.take(wrap, recipient: key, now: now, admits: { gate.admitsSigner($0) }) {
            case .opened(let opened):
                run(machine.receive(opened, now: now, entropy: &entropy))
                // Processed (and stored, where there was something to
                // store): the relays are asked to forget it.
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
    }

    private func closeIfDone(_ candidate: RelaySet, waiting: Int, deadline: LinkTime) async {
        guard let set, set === candidate, closeAt != nil, machine.currentPhase != .paired, machine.currentPhase != .pairing,
              waiting == 0 || clock.now() >= deadline else { return }
        await unplug()
    }

    /// After every operation: what the link's state asks of the host,
    /// whether or not an effect said so.
    private func upkeep() {
        reconcile()
        serviceErasures()
        drive()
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
        guard phase != .idle, phase != .paused else { return }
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
        let phase = machine.currentPhase
        guard phase != .idle, phase != .paused, machine.mustErase else { return }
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
                report(.notice(message.encoded()))
            case .counted(let counter):
                counted[counter.rawValue, default: 0] += 1
            }
        }
    }

    static func text(of body: LinkEnvelope.Body) -> String {
        switch body {
        case .chat(let text): return text
        case .file(let description): return "file " + description.url
        case .control(let message): return message.encoded()
        }
    }
}
