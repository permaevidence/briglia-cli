import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// The laboratory of `__phone-transport-selftest` (phone channel stage S4):
// stores in memory that can fail, an assistant's end hosted the way stage
// S5a will host it, and the world the checks run in (fake relay servers on
// loopback sockets, the assistant, simulated phones, one clock).

/// The results of the checks, printed as they come.
final class TransportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var failed = 0
    /// The code of a check after which the run ends at once (for the
    /// deliberate breaks, which wait for one named check only).
    var stopAfter: String?

    func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        lock.lock()
        total += 1
        if !ok { failed += 1 }
        let anyFailed = failed > 0
        lock.unlock()
        let extra = ok ? "" : " — " + detail()
        print("\(ok ? "✔" : "✖") \(name)\(extra)")
        fflush(stdout)
        if let stopAfter, name.hasPrefix(stopAfter + " ") {
            print("\nstopped after \(stopAfter)")
            fflush(stdout)
            exit(anyFailed ? 1 : 0)
        }
    }

    var counts: (total: Int, failed: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (total, failed)
    }
}

/// A switch a check turns off from anywhere: "the set this line belongs
/// to has been ended".
final class TransportFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = true

    var isOn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return on
    }

    func turnOff() {
        lock.lock()
        on = false
        lock.unlock()
    }
}

/// Waits until the condition holds. False: it did not within the time.
func transportEventually(_ seconds: Double = 30, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while true {
        if await condition() { return true }
        if Date() >= deadline { return false }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
}

func transportPause(_ seconds: Double) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}

/// The files of one end, in memory. They outlive a host that "restarts".
final class TransportDisk: @unchecked Sendable {
    enum Fault {
        /// The save fails and the file is unchanged.
        case before
        /// The save fails after it replaced the file.
        case after
    }

    struct Failed: Error {}

    private let lock = NSLock()
    private var files: [LinkFile: [UInt8]] = [:]
    private var unreadable: Set<LinkFile> = []
    private var failNext: [(file: LinkFile, fault: Fault, after: Int, unreadable: Bool)] = []
    private var saves = 0
    private var failed = 0

    func load(_ file: LinkFile) -> LinkStored {
        lock.lock()
        defer { lock.unlock() }
        if unreadable.contains(file) { return .unreadable }
        return files[file].map { .bytes($0) } ?? .absent
    }

    func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        lock.lock()
        defer { lock.unlock() }
        saves += 1
        if let index = failNext.firstIndex(where: { $0.file == file }) {
            if failNext[index].after > 0 {
                failNext[index].after -= 1
                files[file] = bytes
                return
            }
            if failNext[index].fault == .after { files[file] = bytes }
            if failNext[index].unreadable { unreadable.insert(file) }
            failNext.remove(at: index)
            failed += 1
            throw Failed()
        }
        files[file] = bytes
    }

    /// Saves asked for, ever (whatever became of them).
    var saveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return saves
    }

    /// Saves that reported a failure, ever. The owner of the files can
    /// see this where the link above it cannot say it: a save that
    /// reported a failure may have replaced the file.
    var failedSaves: Int {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    /// The next save of the file fails (`skipping`: the one after that
    /// many successful saves of it; `unreadable`: and from that moment
    /// the file cannot be read).
    func fail(_ file: LinkFile, _ fault: Fault, skipping: Int = 0, unreadable: Bool = false) {
        lock.lock()
        failNext.append((file, fault, skipping, unreadable))
        lock.unlock()
    }

    var pendingFaults: Int {
        lock.lock()
        defer { lock.unlock() }
        return failNext.count
    }

    /// The file is there and cannot be read (true), or can again.
    func makeUnreadable(_ file: LinkFile, _ on: Bool) {
        lock.lock()
        if on { unreadable.insert(file) } else { unreadable.remove(file) }
        lock.unlock()
    }

    func text(_ file: LinkFile) -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: files[file] ?? [], as: UTF8.self)
    }
}

struct TransportStorage: LinkStorage {
    let disk: TransportDisk

    func load(_ file: LinkFile) -> LinkStored { disk.load(file) }
    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws { try disk.save(file, bytes) }
}

/// The simulated app's store, in memory, with the failures a real one has.
final class TransportSimStore: PhoneSimStore, @unchecked Sendable {
    struct Failed: Error {}

    let disk = TransportDisk()
    private let lock = NSLock()
    private var key: LinkSecretKey?
    private var chats: [String: [Int64: PhoneSimEntry]] = [:]
    private var storeFailures = 0
    private var eraseFailures = 0
    private var eraseCount = 0
    private var storeCalls = 0
    private var keyUnreadable = false
    private var whenStored: (() -> Void)?

    var linkStorage: any LinkStorage { TransportStorage(disk: disk) }

    func loadKey() -> PhoneSimStored<LinkSecretKey> {
        lock.lock()
        defer { lock.unlock() }
        if keyUnreadable { return .unreadable }
        return key.map { .value($0) } ?? .absent
    }

    func makeKeyUnreadable(_ on: Bool) {
        lock.lock()
        keyUnreadable = on
        lock.unlock()
    }

    func saveKey(_ key: LinkSecretKey) throws {
        lock.lock()
        self.key = key
        lock.unlock()
    }

    func storeEntry(_ entry: PhoneSimEntry, assistant: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storeCalls += 1
        if storeFailures > 0 {
            storeFailures -= 1
            throw Failed()
        }
        if chats[assistant]?[entry.number] == nil { chats[assistant, default: [:]][entry.number] = entry }
        let then = whenStored
        whenStored = nil
        then?()
    }

    /// Runs once, when the next entry has been stored (to make what
    /// follows that very store fail).
    func afterNextStore(_ body: @escaping () -> Void) {
        lock.lock()
        whenStored = body
        lock.unlock()
    }

    func chat(of assistant: String) -> PhoneSimStored<[PhoneSimEntry]> {
        lock.lock()
        defer { lock.unlock() }
        guard let chat = chats[assistant] else { return .absent }
        return .value(chat.values.sorted { $0.number < $1.number })
    }

    func eraseChat(of assistant: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if eraseFailures > 0 {
            eraseFailures -= 1
            throw Failed()
        }
        eraseCount += 1
        chats[assistant] = nil
    }

    func failStores(_ count: Int) {
        lock.lock()
        storeFailures = count
        lock.unlock()
    }

    func failErases(_ count: Int) {
        lock.lock()
        eraseFailures = count
        lock.unlock()
    }

    var erases: Int {
        lock.lock()
        defer { lock.unlock() }
        return eraseCount
    }

    /// The texts of an assistant's chat, in number order.
    func texts(_ assistant: String?) -> [String] {
        guard let assistant, case .value(let entries) = chat(of: assistant) else { return [] }
        return entries.map { $0.text }
    }

    func numbers(_ assistant: String?) -> [Int64] {
        guard let assistant, case .value(let entries) = chat(of: assistant) else { return [] }
        return entries.map { $0.number }
    }
}

/// What the assistant's host keeps outside the link: it outlives a host
/// that "restarts".
final class TransportAssistantStores: @unchecked Sendable {
    let disk = TransportDisk()
    let secret: LinkSecretKey
    private let lock = NSLock()
    private var history: [String: String] = [:]
    private var accepted: [String] = []
    private var runs: [String: Int] = [:]

    init() {
        var entropy = SystemEntropy()
        secret = LinkSecretKey.generate(entropy: &entropy)
    }

    /// Saves a carrier. False: it was there already.
    func saveCarrier(_ id: String, _ text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard history[id] == nil else { return false }
        history[id] = text
        accepted.append(text)
        return true
    }

    func hasCarrier(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return history[id] != nil
    }

    func ran(_ id: String) {
        lock.lock()
        runs[id, default: 0] += 1
        lock.unlock()
    }

    /// The texts accepted, in order.
    var texts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return accepted
    }

    var effectRuns: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return runs
    }
}

/// The assistant's end over real relay connections, hosted the way stage
/// S5a will host it: one owner (this actor), recovery before anything
/// else, carriers saved before their outcome is reported, effects begun
/// before they run, processed wraps deleted from the relays, publishes to
/// an unpaired phone withdrawn.
///
/// **No transport while the files are not known** (the phone host's rule,
/// here for the assistant's three files). `AssistantLink` keeps what it
/// had in memory when a save reports a failure, and the save may have
/// replaced the file: a removal or a wipe that did commit is then missing
/// from the list of devices in memory, and the link cannot say so. The
/// host can: it owns the storage and sees every save that reported a
/// failure. After any call into the link during which one did, and
/// whenever the link is not `ready` (a file cannot be read), this host
/// ends its relay set at once (`RelaySet.shut`: nothing that waited is
/// published, nothing is read, opened or deleted) and recovers the link
/// from its files, receipts first, as at a start; the relays are dialled
/// again only when that recovery ended `ready` with no failed save.
///
/// **The same rule at every entry, and before every piece of application
/// work.** Each entry of the host (`post`, `unpair`, `wipe`,
/// `pairingCode`, the release of held requests, a tick, a wrap from the
/// relays) asks `usable()` first, which looks at the files' state now,
/// not at what an earlier call left written down; work that was kept for
/// later (`held`) is asked for one piece at a time, each after a new
/// look, and the first piece that leaves the files not known ends the
/// rest. What was kept and not run is not replayed from memory after the
/// recovery: the files (the receipts) say what is owed, as for anything
/// else that was interrupted. The work itself is never an argument of the
/// guarded call (`run(finish(item))` would run it before the guard).
///
/// **One set, one pump, one ticker.** Starting again and recovering both
/// end the former relay set before anything is read, and `start` ends the
/// former ticker: a set that was running never goes on beside a link that
/// was made again, or beside files that cannot be read. `start` and the
/// recovery await nothing, so two of them cannot interleave.
///
/// The Booleans `post`, `unpair` and `wipe` return are a convenience of
/// this laboratory: `false` is "not taken **or not known**". A production
/// host must keep the two apart (plan §26 row 23).
actor TransportAssistant {
    struct Snapshot: Sendable {
        var phase: AssistantLink.Phase
        var devices: [LinkDevice]
        var wipeGeneration: Int64
        var relaysUp: Int
        var counted: [String: Int]
        var paired: Int
        var unpaired: Int
        var unknownWraps: Int
    }

    private let stores: TransportAssistantStores
    private let loop: EventLoop
    private let clock: PhoneLinkClock
    private let timing: RelayTiming
    private let tickMilliseconds: Int64

    private var machine: AssistantLink
    private var intake = LinkIntake()
    private var entropy = SystemEntropy()
    private var set: RelaySet?
    private var pump: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var relaysUp = 0
    private var counted: [String: Int] = [:]
    private var paired = 0
    private var unpaired = 0
    /// The phones the host believes paired (the link forgets one at the
    /// moment it is unpaired).
    private var known: [String: LinkPublicKey] = [:]
    /// Requests are held here instead of being run (to end them later).
    private var holdRequests = false
    private var held: [LinkInboundItem] = []
    private var relays: [RelayEndpoint] = []
    /// The saves that had reported a failure when the link was last
    /// recovered from its files.
    private var failuresSeen = 0
    /// The files are not known (see the type's comment): no relay set,
    /// and recovery is tried again at every tick.
    private var dormant = false
    private var recoveries = 0
    private var setsMade = 0
    private var ticks = 0

    init(stores: TransportAssistantStores, loop: EventLoop, clock: PhoneLinkClock, timing: RelayTiming, tickMilliseconds: Int64 = 40) {
        self.stores = stores
        self.loop = loop
        self.clock = clock
        self.timing = timing
        self.tickMilliseconds = tickMilliseconds
        machine = AssistantLink(assistant: stores.secret.publicKey, storage: TransportStorage(disk: stores.disk))
    }

    /// Starts (or starts again): the former relay set and ticker end,
    /// then recovery, then the relays. Nothing is awaited.
    func start(relays: [RelayEndpoint]) {
        ticker?.cancel()
        ticker = nil
        self.relays = relays
        revive()
        let pause = UInt64(max(tickMilliseconds, 10)) * 1_000_000
        ticker = Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: pause)
                // (A ticker that was ended while it slept does not tick.)
                guard !Task.isCancelled else { return }
                await self?.tick()
            }
        }
    }

    /// The relay set this host has, if any, ends now and is let go.
    private func retire() {
        guard let set else { return }
        self.set = nil
        pump = nil
        relaysUp = 0
        set.shut()
    }

    /// Recovers the link from its files; the relays are dialled only when
    /// that ended `ready` and no save reported a failure on the way.
    private func revive() {
        // The former transport first: it never goes on beside a link made
        // again, whatever the recovery finds.
        retire()
        let failures = stores.disk.failedSaves
        machine = AssistantLink(assistant: stores.secret.publicKey, storage: TransportStorage(disk: stores.disk))
        intake = LinkIntake()
        held = []
        known = [:]
        let lookups = machine.beginRecovery()
        let results = lookups.map { ($0.receipt, stores.hasCarrier($0.carrierID) ? LookupResult.found(.message) : LookupResult.absent) }
        let effects = machine.finishRecovery(results, now: clock.now(), entropy: &entropy)
        guard machine.currentPhase == .ready, stores.disk.failedSaves == failures else {
            dormant = true
            return
        }
        dormant = false
        failuresSeen = failures
        recoveries += 1
        setsMade += 1
        let set = RelaySet(endpoints: relays, identity: stores.secret, loop: loop, timing: timing, clock: clock)
        self.set = set
        relaysUp = 0
        pump = Task { [weak self] in
            while let event = await set.next() { await self?.handle(event, from: set) }
        }
        set.start()
        run(effects)
    }

    /// The files are known: the link is `ready` and no save has reported
    /// a failure since it was recovered from them.
    private var filesKnown: Bool {
        machine.currentPhase == .ready && stores.disk.failedSaves == failuresSeen
    }

    /// See the type's comment. Called after every call into the link, and
    /// between the effects of one.
    private func suspendIfUnknown() {
        guard !filesKnown, !dormant || set != nil else { return }
        dormant = true
        intake = LinkIntake()
        retire()
    }

    /// Asked at every entry and before every piece of application work:
    /// the files are known **now**. (When they are not, the set is gone
    /// when this returns.)
    private func usable() -> Bool {
        suspendIfUnknown()
        return !dormant
    }

    /// How many ticks this host has completed.
    func tickCount() -> Int { ticks }

    /// Requests kept for later (`hold`).
    func heldCount() -> Int { held.count }

    /// How often the link was recovered from its files.
    func recoveryCount() -> Int { recoveries }

    /// How many relay sets this host has made (each one dials).
    func relaySetsMade() -> Int { setsMade }

    /// The process ends: what was in memory is gone.
    func stop() async {
        ticker?.cancel()
        ticker = nil
        dormant = false
        guard let set else { return }
        // Let go before the first wait: nothing of the host is touched
        // after it.
        let pump = self.pump
        self.set = nil
        self.pump = nil
        relaysUp = 0
        await set.stop()
        _ = await pump?.value
    }

    /// A pairing code for a phone to scan.
    func pairingCode(relays: [String], name: String = "Bree") -> String? {
        guard usable(), let secret = try? machine.startPairing(now: clock.now(), entropy: &entropy),
              let offer = try? PairingOffer(
                assistant: stores.secret.publicKey, relays: relays, secret: secret, name: name,
                expiresAt: clock.now().seconds + PairingOffer.lifetimeSeconds) else {
            suspendIfUnknown()
            return nil
        }
        return try? offer.payload()
    }

    /// False: not taken, or (when a save reported a failure) not known:
    /// the files say which after the recovery that follows.
    @discardableResult
    func post(_ text: String) -> Bool {
        guard usable(), let effects = try? machine.post(.chat(text), role: .assistant, to: .everyDevice, now: clock.now(), entropy: &entropy) else {
            suspendIfUnknown()
            return false
        }
        run(effects)
        return true
    }

    @discardableResult
    func unpair(_ device: LinkPublicKey) -> Bool {
        guard usable(), let effects = try? machine.unpair(device, now: clock.now()) else {
            suspendIfUnknown()
            return false
        }
        run(effects)
        return true
    }

    @discardableResult
    func wipe() -> Bool {
        guard usable(), let effects = try? machine.wipe(now: clock.now(), entropy: &entropy) else {
            suspendIfUnknown()
            return false
        }
        run(effects)
        return true
    }

    /// Requests are kept instead of being run (true), or what was kept
    /// is run now. One piece at a time, each only while the files are
    /// known: the piece whose save reports a failure ends the rest. What
    /// is left then is not run from memory later either: the recovery
    /// drops it (`revive`), and the files say what is owed.
    func hold(_ on: Bool) {
        holdRequests = on
        guard !on else { return }
        while usable(), !held.isEmpty {
            let item = held.removeFirst()
            let effects = finish(item)
            run(effects)
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            phase: machine.currentPhase, devices: machine.devices, wipeGeneration: machine.wipeGeneration, relaysUp: relaysUp,
            counted: counted, paired: paired, unpaired: unpaired, unknownWraps: intake.unknownWraps)
    }

    func relayStatus() async -> RelaySet.Status? {
        await set?.status()
    }

    func currentSet() -> RelaySet? { set }

    private func handle(_ event: RelaySetEvent, from source: RelaySet) {
        guard let set, set === source, usable() else { return }
        switch event {
        case .connectivity(let up):
            relaysUp = up
        case .wrap(let wrap, _, _):
            let now = clock.now()
            let gate = machine
            switch intake.take(wrap, recipient: stores.secret, now: now, admits: { gate.admitsSigner($0, now: now) }) {
            case .opened(let opened):
                run(machine.receive(opened, now: now, entropy: &entropy))
                // (When a save failed while the wrap was worked on, `run`
                // has ended the set, and this request goes with it.)
                if opened.stored { set.requestDeletion(of: [opened.wrapID]) }
            case .refused(.duplicate):
                if wrap.kind == GiftWrap.durableKind { set.requestDeletion(of: [wrap.id]) }
            case .refused:
                break
            }
        }
    }

    private func tick() {
        ticks += 1
        // The files were not known: recovery is tried again.
        if dormant, ticker != nil {
            revive()
            return
        }
        // A tick that was asleep when the process "ended" does nothing.
        guard set != nil, usable() else { return }
        let effects = machine.tick(now: clock.now(), entropy: &entropy)
        run(effects)
    }

    /// A phone that is no longer paired gets nothing more: what waited
    /// for it is withdrawn, before its farewell is handed over. The link's
    /// list of devices says it, with or without an `.unpaired` effect.
    private func reconcile() {
        guard machine.currentPhase == .ready else { return }
        let now = machine.devices
        for (hex, key) in known where !now.contains(where: { LinkText.same($0.key.hex, hex) }) {
            set?.cancel(recipient: key)
            known[hex] = nil
        }
        for device in now { known[device.key.hex] = device.key }
    }

    private func run(_ effects: [AssistantEffect]) {
        suspendIfUnknown()
        reconcile()
        var queue = effects
        while !queue.isEmpty {
            // A save reported a failure: nothing more of what the link
            // said from its memory is transmitted or run.
            suspendIfUnknown()
            guard !dormant else { return }
            switch queue.removeFirst() {
            case .transmit(let transmission):
                set?.transmit(transmission)
            case .process(let item):
                queue += process(item)
            case .lookup(let lookup):
                let result: LookupResult = stores.hasCarrier(lookup.carrierID) ? .found(.message) : .absent
                queue += machine.lookupResult(lookup.receipt, result, now: clock.now())
            case .notice:
                break
            case .paired:
                paired += 1
            case .unpaired:
                unpaired += 1
            case .counted(let counter):
                counted[counter.rawValue, default: 0] += 1
            }
        }
        suspendIfUnknown()
    }

    private func process(_ item: LinkInboundItem) -> [AssistantEffect] {
        switch item.kind {
        case .chat(let text):
            if Array(text.utf8).starts(with: Array("signin:".utf8)), !item.receipts.isEmpty {
                // A sign-in address: an effect, begun before it runs.
                guard (try? machine.beginEffect(item)) != nil else { return [] }
                stores.ran(item.itemID)
                return machine.finishEffect(item, outcome: .signIn, now: clock.now(), entropy: &entropy)
            }
            return carrier(item, text)
        case .file(let description, _):
            return carrier(item, "file " + description.url)
        case .inlineFile(let description, let data, _):
            return carrier(item, "inline " + description.encryptedSHA256 + " " + String(data.utf8.count))
        case .request(let message):
            if item.requestClass == .inquiry || item.requestClass == .secretInquiry {
                guard let reply = try? ControlMessage(.state, [
                    .init("id", .string(item.itemID)), .init("v", .integer(1)), .init("sections", .object([])),
                ]) else { return [] }
                return (try? machine.unnumbered(reply, to: item.device, now: clock.now())) ?? []
            }
            if holdRequests {
                held.append(item)
                return []
            }
            _ = message
            return finish(item)
        }
    }

    private func carrier(_ item: LinkInboundItem, _ text: String) -> [AssistantEffect] {
        guard let id = item.carrierID else { return [] }
        _ = stores.saveCarrier(id, text)
        return machine.carrierOutcome(item, .saved(.message), now: clock.now())
    }

    private func finish(_ item: LinkInboundItem) -> [AssistantEffect] {
        stores.ran(item.itemID)
        let outcome = ItemOutcome.result(ok: true, code: "done")
        if !item.receipts.isEmpty {
            let reply = try? ControlMessage(.result, [
                .init("id", .string(item.itemID)), .init("ok", .bool(true)), .init("code", .string("done")),
                .init("lines", .array([.string("ran")])),
            ])
            return machine.finishEffect(item, outcome: outcome, reply: reply, now: clock.now(), entropy: &entropy)
        }
        let reply = try? ControlMessage(.providerResult, [
            .init("id", .string(item.itemID)), .init("ok", .bool(true)), .init("code", .string("done")),
            .init("status", .string("applied")),
        ])
        return machine.finishRequest(item, outcome: outcome, reply: reply, now: clock.now(), entropy: &entropy)
    }
}

/// What a simulated phone reported, for the checks.
final class TransportReports: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [PhoneSimulator.Report] = []
    private var observer: ((PhoneSimulator.Report) -> Void)?

    func add(_ report: PhoneSimulator.Report) {
        lock.lock()
        all.append(report)
        let observer = observer
        lock.unlock()
        observer?(report)
    }

    /// Selftests: `body` runs for every report from now on, on the
    /// simulator's own path, at the moment the report is made (RU6–RU8 take
    /// "the host still keeps A" there, when the phone adopts B, instead of
    /// after a later tick that may already have dropped A).
    func observe(_ body: @escaping (PhoneSimulator.Report) -> Void) {
        lock.lock()
        observer = body
        lock.unlock()
    }

    var reports: [PhoneSimulator.Report] {
        lock.lock()
        defer { lock.unlock() }
        return all
    }

    /// The states reported for our items and requests, in order.
    var outcomes: [String] {
        reports.compactMap {
            if case .outcome(_, let state, _, _, _) = $0 { return state }
            return nil
        }
    }

    var shown: [PhoneSimEntry] {
        reports.compactMap {
            if case .shown(let entry) = $0 { return entry }
            return nil
        }
    }

    var problems: [String] {
        reports.compactMap {
            if case .problem(let what) = $0 { return what }
            return nil
        }
    }

    func count(_ matches: (PhoneSimulator.Report) -> Bool) -> Int {
        reports.filter(matches).count
    }
}

/// A simulated phone with its store and what it reported.
struct TransportPhone {
    let store: TransportSimStore
    let reports: TransportReports
    var simulator: PhoneSimulator
}

/// Everything a check runs in.
final class TransportWorld {
    let log: TransportLog
    let group: MultiThreadedEventLoopGroup
    let clock = PhoneLinkClock()
    var servers: [FakeRelayServer] = []
    var addresses: [String] = []
    let stores = TransportAssistantStores()
    var assistant: TransportAssistant
    var phones: [TransportPhone] = []
    /// The timings of this world's relay connections.
    let timing: RelayTiming

    static var timing: RelayTiming { RelayTiming.forTests }

    init(log: TransportLog, group: MultiThreadedEventLoopGroup, timing: RelayTiming = TransportWorld.timing) {
        self.log = log
        self.group = group
        self.timing = timing
        assistant = TransportAssistant(stores: stores, loop: group.next(), clock: clock, timing: timing)
    }

    var endpoints: [RelayEndpoint] { addresses.compactMap { try? RelayEndpoint(loopback: $0) } }

    /// Starts `relays` fake relay servers and the assistant.
    func start(relays: Int = 2) async {
        for _ in 0..<relays {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil else {
                // (R5: an infrastructure failure, never a detection.)
                log.check("SETUP-RELAY a fake relay server of the world started", false)
                continue
            }
            servers.append(server)
            addresses.append(await server.address())
        }
        await assistant.start(relays: endpoints)
    }

    func makePhone(
        spacing: Int64 = 0, store: TransportSimStore = TransportSimStore(), eraseRetry: [Int64] = [60, 120, 240], tick: Int64 = 40
    ) -> TransportPhone {
        let reports = TransportReports()
        var configuration = PhoneSimulator.Configuration()
        configuration.tickMilliseconds = tick
        configuration.sessionSpacing = spacing
        configuration.timing = timing
        configuration.eraseRetryMilliseconds = eraseRetry
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: clock, configuration: configuration) { reports.add($0) }
        return TransportPhone(store: store, reports: reports, simulator: simulator)
    }

    /// A new phone, paired with the assistant the way the product pairs.
    @discardableResult
    func pairPhone(spacing: Int64 = 0) async -> Bool {
        let phone = makePhone(spacing: spacing)
        phones.append(phone)
        await phone.simulator.start()
        guard let code = await assistant.pairingCode(relays: addresses), (try? await phone.simulator.pair(payload: code)) != nil else {
            return false
        }
        return await transportEventually { await phone.simulator.snapshot().reconciled }
    }

    /// The assistant process ends and starts again over the same files.
    func restartAssistant() async {
        await assistant.stop()
        assistant = TransportAssistant(stores: stores, loop: group.next(), clock: clock, timing: timing)
        await assistant.start(relays: endpoints)
    }

    /// The app of a phone is killed and started again over the same store.
    func restartPhone(_ index: Int = 0, spacing: Int64 = 0) async {
        await phones[index].simulator.stop()
        let fresh = makePhone(spacing: spacing, store: phones[index].store)
        phones[index] = fresh
        await fresh.simulator.start()
    }

    /// The relays become unreachable: no new connection, the open ones end.
    func relaysDown() async {
        for server in servers {
            await server.pauseListening()
            await server.dropConnections()
        }
    }

    func relaysUp() async {
        for server in servers { try? await server.resumeListening() }
    }

    func stored() async -> Int {
        var total = 0
        for server in servers { total += await server.withRelay { $0.storedCount } ?? 0 }
        return total
    }

    func stop() async {
        for phone in phones { await phone.simulator.stop() }
        await assistant.stop()
        for server in servers { await server.stop() }
    }

    /// The assistant's view of the first phone's stream: (counter, acknowledged).
    func stream(_ index: Int = 0) async -> (counter: Int64, acknowledged: Int64) {
        let snapshot = await assistant.snapshot()
        let key = await phones[index].simulator.snapshot().device
        guard let device = snapshot.devices.first(where: { $0.key.hex == key }) else { return (-1, -1) }
        return (device.counter, device.acknowledged)
    }
}
