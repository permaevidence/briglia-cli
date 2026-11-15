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
/// - **Erasing first.** What the link says must be erased (`.erase`, also
///   from `start` and from `beginSession`, paired or not) is erased
///   durably before `erased` is called.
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

    /// The app starts: the key, the link's file, what must be erased, the
    /// connections.
    func start() async {
        var hasKey = false
        switch store.loadKey() {
        case .value(let stored):
            key = stored
            hasKey = true
        case .absent:
            break
        case .unreadable:
            report(.problem("the device key cannot be read"))
            return
        }
        machine = PhoneLink(device: key.publicKey, storage: store.linkStorage)
        intake = LinkIntake()
        let owed = machine.start()
        if machine.currentPhase == .paused { report(.problem("the link's file cannot be read")) }
        run(owed)
        if machine.currentPhase == .paired, !hasKey {
            // The pairing is in the link's file and its key is gone: no
            // session could ever be reconciled with another key.
            report(.problem("the phone is paired and its device key is missing"))
        } else if machine.currentPhase == .paired {
            do {
                try plug(machine.relays)
            } catch {
                report(.problem("a relay of the pairing cannot be dialled: \(error)"))
            }
        }
        if ticker == nil {
            let pause = UInt64(max(configuration.tickMilliseconds, 10)) * 1_000_000
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pause)
                    await self?.tick()
                }
            }
        }
    }

    func stop() async {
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
        machine = PhoneLink(device: fresh.publicKey, storage: store.linkStorage)
        intake = LinkIntake()
        run(machine.start())
        let effects = try machine.pair(
            with: offer, deviceName: configuration.deviceName, app: configuration.app, platform: configuration.platform, now: clock.now())
        connect(endpoints)
        run(effects)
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
                drive()
                throw error
            }
            report(.problem("the save reported a failure and the text is queued"))
        }
        drive()
        return machine.unanswered
    }

    func request(_ message: ControlMessage) throws {
        run(try machine.request(message, now: clock.now()))
        drive()
    }

    /// "Forget this assistant".
    func forget() {
        run(machine.forget(now: clock.now()))
        drive()
    }

    /// The app came to the foreground: a new session.
    func openSession() {
        lastSessionAt = nil
        if machine.currentPhase == .paired, relaysUp > 0 { begin() }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            phase: machine.currentPhase, reconciled: machine.isReconciled, opening: machine.isOpeningSession, mustErase: machine.mustErase,
            storedThrough: machine.storedThrough, unanswered: machine.unanswered, relaysUp: relaysUp, sessions: sessions,
            counted: counted, device: key.publicKey.hex, assistant: machine.assistant?.hex)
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
        drive()
    }

    private func tick() {
        let now = clock.now()
        run(machine.tick(now: now, entropy: &entropy))
        drive()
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

    /// The session rule (see the type's comment).
    private func drive() {
        guard set != nil, relaysUp > 0, machine.currentPhase == .paired, !machine.isReconciled, !machine.isOpeningSession else { return }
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
        if let assistant = machine.assistant { paired = assistant }
        if effects.contains(where: { if case .unpaired = $0 { return true }; return false }), let former = paired {
            set?.cancel(recipient: former)
            paired = nil
        }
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
                do {
                    try store.eraseChat(of: assistant.hex)
                } catch {
                    // Still owed: named again at the next attempt to open
                    // a session.
                    report(.problem("a chat could not be erased"))
                    continue
                }
                report(.erased(assistant.hex))
                queue += machine.erased(assistant, now: clock.now(), entropy: &entropy)
            case .lost(let through):
                report(.lost(through: through))
            case .paired:
                report(.paired)
            case .unpaired:
                report(.unpaired)
                // The farewell, if there is one, gets a moment to leave.
                closeAt = clock.now().adding(seconds: 10)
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
