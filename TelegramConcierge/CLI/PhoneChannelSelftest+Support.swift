import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// The laboratory of `__phone-channel-selftest` (phone channel stage S5a):
// the production host `PhoneLinkService` over real files in a scratch
// directory and real loopback relay connections, with a simulated phone
// and, for the compositions, a small store in the place of the inbound
// core (it can wait, fail and be uncertain on demand).

/// The assistant's stores as the host sees them, in memory.
@MainActor
final class ChannelCarrierStore: PhoneLinkCarriers {
    enum Mode { case save, notSaved, uncertain }

    /// Carrier id → text, and the texts in the order they were stored.
    private(set) var carriers: [String: String] = [:]
    private(set) var order: [String] = []
    /// How often the core was handed each text.
    private(set) var saveCalls: [String: Int] = [:]
    /// What the next saves come to (then: saved).
    var next: [Mode] = []
    /// The core does not return until `release()`.
    var held = false
    var lookupUnreadable = false
    private(set) var lookups = 0
    /// The carrier ids the host asked for, in order.
    private(set) var lookupIDs: [String] = []
    /// How often each sign-in address was run.
    private(set) var signInRuns: [String: Int] = [:]
    var signInHeld = false
    var signInReply: String? = "sign-in taken"

    /// Routing (S5b): whether the store takes texts now, and what the
    /// host told it.
    var phoneIntakeIsOpen = true
    private(set) var pairedNotes = 0
    private(set) var audienceChanges = 0

    /// The phones the host said were paired, in order (stage S6).
    private(set) var pairedDevices: [LinkDevice] = []
    /// Whether the assistant takes pairings now (stage S6: false while
    /// its memory is being replaced or an update has paused it).
    var phonePairingIsAdmitted = true

    func phoneWasPaired(_ device: LinkDevice) {
        pairedNotes += 1
        pairedDevices.append(device)
    }

    /// Stage S11: Telegram as the fallback sees it, and what was handed.
    var telegramPaired = true
    private(set) var fallbacks: [String] = []
    var phoneFallbackIsPossible: Bool { telegramPaired }
    func handPhoneFallback(_ text: String) { fallbacks.append(text) }
    func phoneAudienceChanged() { audienceChanges += 1 }

    var holdInquiry = false
    var enrollment: (@MainActor (ControlMessage, PhoneRequestContext) async -> Void)?
    var operationHandler: (@MainActor (PhoneOperationRequest) async throws -> PhoneOperationReceipt)?
    private(set) var operations = 0
    private(set) var legacyRequests = 0
    private(set) var providerRequests = 0
    var earlyResult: PhoneRequestResult?

    func runPhoneOperation(_ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt {
        operations += 1
        if let operationHandler { return try await operationHandler(request) }
        if case .enroll = request.operation.action, let enrollment {
            let context = request.context
            let control = try request.operation.request(id: context.requestID, pairing: context.pairingGeneration)
            await enrollment(control, context)
            // This probe observes the coordinator directly and returns no
            // public proof to the carrier.
            throw PhoneEnrollmentCoordinator.Failure.uncertain
        }
        return try request.unavailable()
    }

    func runPhoneProviderRequest(_ request: ControlMessage, context: PhoneRequestContext) async -> PhoneProviderResult {
        providerRequests += 1
        return .refused(PhoneLinkService.unsupportedCode)
    }

    func runPhoneRequest(_ request: ControlMessage, context: PhoneRequestContext,
                         deliver: @escaping @MainActor (PhoneRequestResult) -> Void) async -> PhoneRequestResult {
        legacyRequests += 1
        if let earlyResult { deliver(earlyResult) }
        if request.has("operation") { await enrollment?(request, context) }
        return PhoneRequestResult(ok: false, code: PhoneLinkService.unsupportedCode, lines: [])
    }

    private(set) var inquiry: PhoneRequestContext?
    var stateReply: ((ControlMessage) -> ControlMessage?)?
    func phoneState(_ request: ControlMessage, context: PhoneRequestContext) async -> ControlMessage? {
        if holdInquiry {
            inquiry = context
            await withCheckedContinuation { waiters.append($0) }
        }
        if let stateReply { return stateReply(request) }
        return nil
    }

    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Copies an uncertain save left in a file only (id → text).
    private var copies: [String: String] = [:]

    // Observe the authenticated dispatch before forwarding exactly as the
    // default PhoneLinkCarriers implementation does.
    var observeText: ((_ itemID: String, _ device: String) -> Void)?
    func savePhoneCarrierReportingFirst(id: String, text: String, itemID: String,
                                        device: String) async -> (outcome: CarrierOutcome, first: Bool) {
        observeText?(itemID, device)
        return await savePhoneCarrierReportingFirst(id: id, text: text)
    }

    /// Stage S6: a save is a first acceptance when the store did not hold
    /// the carrier before it.
    func savePhoneCarrierReportingFirst(id: String, text: String) async -> (outcome: CarrierOutcome, first: Bool) {
        let had = carriers[id] != nil
        let outcome = await savePhoneCarrier(id: id, text: text)
        if case .saved(.message) = outcome { return (outcome, !had) }
        return (outcome, false)
    }

    func savePhoneCarrier(id: String, text: String) async -> CarrierOutcome {
        saveCalls[text, default: 0] += 1
        let mode = next.isEmpty ? Mode.save : next.removeFirst()
        if held { await withCheckedContinuation { waiters.append($0) } }
        switch mode {
        case .notSaved:
            return .notSaved
        case .uncertain:
            copies[id] = text
            return .uncertain
        case .save:
            if carriers[id] == nil {
                carriers[id] = text
                order.append(text)
            }
            return .saved(.message)
        }
    }

    func lookupPhoneCarrier(id: String) -> LookupResult {
        lookups += 1
        lookupIDs.append(id)
        if lookupUnreadable { return .unreadable }
        if carriers[id] != nil { return .found(.message) }
        if copies[id] != nil { return .unreadable }
        return .absent
    }

    func isPhoneSignInAddress(_ text: String) -> Bool {
        Array(text.utf8).starts(with: Array("signin:".utf8))
    }

    func takePhoneSignIn(_ text: String) async -> String? {
        signInRuns[text, default: 0] += 1
        if signInHeld { await withCheckedContinuation { waiters.append($0) } }
        return signInReply
    }

    /// Whatever waits in the core returns now.
    func release() {
        held = false
        signInHeld = false
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }

    func holdOperation() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    /// What became of the copies an uncertain save left: a write from
    /// memory dropped them, or a restart loaded them.
    func resolveCopies(loaded: Bool) {
        if loaded {
            for (id, text) in copies where carriers[id] == nil {
                carriers[id] = text
                order.append(text)
            }
        }
        copies = [:]
    }

    var ids: [String] { Array(carriers.keys) }
}

/// The secret store's place for the phone key, in memory.
final class ChannelKeyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var key: LinkSecretKey?
    private var hidden = false
    private var failing = false
    /// The next save stores the key and then reports a failure.
    private var failingAfter = false
    private var saved = 0
    private var loaded = 0
    private var removed = 0

    var store: PhoneLinkKeyStore {
        PhoneLinkKeyStore(
            load: { [self] in
                lock.lock()
                defer { lock.unlock() }
                loaded += 1
                if hidden { return .unreadable }
                return key.map { .value($0) } ?? .absent
            },
            save: { [self] new in
                lock.lock()
                defer { lock.unlock() }
                if failing { throw PhoneLinkDisk.Injected() }
                saved += 1
                key = new
                if failingAfter {
                    failingAfter = false
                    throw PhoneLinkDisk.Injected()
                }
            },
            remove: { [self] in
                lock.lock()
                defer { lock.unlock() }
                if failing { throw PhoneLinkDisk.Injected() }
                removed += 1
                key = nil
            })
    }

    /// How often the key was removed (stage S6, the reset).
    var removals: Int {
        lock.lock()
        defer { lock.unlock() }
        return removed
    }

    func put(_ new: LinkSecretKey) {
        lock.lock()
        key = new
        lock.unlock()
    }

    func setUnreadable(_ on: Bool) {
        lock.lock()
        hidden = on
        lock.unlock()
    }

    func setFailing(_ on: Bool) {
        lock.lock()
        failing = on
        lock.unlock()
    }

    func failNextSaveAfterStoring() {
        lock.lock()
        failingAfter = true
        lock.unlock()
    }

    var current: LinkSecretKey? {
        lock.lock()
        defer { lock.unlock() }
        return key
    }

    var counts: (saves: Int, loads: Int, has: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (saved, loaded, key != nil)
    }
}

/// Everything a host check runs in.
@MainActor
final class ChannelWorld {
    let log: TransportLog
    let group: MultiThreadedEventLoopGroup
    let clock = PhoneLinkClock()
    var servers: [FakeRelayServer] = []
    var addresses: [String] = []
    let directory: URL
    let disk: PhoneLinkDisk
    let keys = ChannelKeyBox()
    let store = ChannelCarrierStore()
    var service: PhoneLinkService
    var phones: [TransportPhone] = []
    let tick: Int64
    /// Stage S11: how this world's host is configured beyond the defaults
    /// (a push endpoint, the fallback's rules), at every start.
    var adjust: (inout PhoneLinkService.Configuration) -> Void = { _ in }

    static func configuration(tick: Int64 = 40) -> PhoneLinkService.Configuration {
        var configuration = PhoneLinkService.Configuration()
        configuration.timing = RelayTiming.forTests
        configuration.tickMilliseconds = tick
        configuration.endpoint = { try? RelayEndpoint(loopback: $0) }
        return configuration
    }

    /// `tick`: the host's own tick. A check that composes something with
    /// "before the next tick" gives a long one and asks for ticks itself
    /// (`tickForTesting`).
    init(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, tick: Int64 = 40, ownerRoot: URL? = nil) {
        self.log = log
        self.group = group
        self.tick = tick
        // Under the child's own scratch root ($TMPDIR, which the parent
        // removes): a run ended at a named check (`--stop-after`) leaves
        // nothing behind. (`FileManager.temporaryDirectory` is not $TMPDIR
        // on macOS.)
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        directory = ownerRoot ?? scratch.appendingPathComponent("briglia-phone-channel-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        disk = PhoneLinkDisk(directory: directory)
        service = PhoneLinkService(
            disk: disk, keys: keys.store, loop: group.next(), clock: clock, configuration: ChannelWorld.configuration(tick: tick), carriers: store)
    }

    func startRelays(_ count: Int = 1) async {
        for _ in 0..<count {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil else {
                // (R5: an infrastructure failure, never a detection.)
                log.check("SETUP-RELAY a fake relay server of the world started", false)
                continue
            }
            servers.append(server)
            addresses.append(await server.address())
        }
    }

    func makePhone(store: TransportSimStore = TransportSimStore()) -> TransportPhone {
        let reports = TransportReports()
        var configuration = PhoneSimulator.Configuration()
        configuration.tickMilliseconds = 40
        configuration.sessionSpacing = 0
        configuration.timing = RelayTiming.forTests
        configuration.eraseRetryMilliseconds = [60, 120, 240]
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: clock, configuration: configuration) { reports.add($0) }
        return TransportPhone(store: store, reports: reports, simulator: simulator)
    }

    /// A new phone, paired with the assistant the way the product pairs.
    @discardableResult
    func pairPhone() async -> Bool {
        let phone = makePhone()
        phones.append(phone)
        await phone.simulator.start()
        guard case .success(let code) = service.pairingOffer(relays: addresses, name: "Bree"),
              (try? await phone.simulator.pair(payload: code)) != nil else { return false }
        return await transportEventually { await phone.simulator.snapshot().reconciled }
    }

    /// Relays, the host started, one phone paired.
    func startPaired() async -> Bool {
        await startRelays()
        service.start()
        return await pairPhone()
    }

    /// The assistant process ends and starts again over the same files.
    func restart() async {
        await service.stop()
        service = PhoneLinkService(
            disk: disk, keys: keys.store, loop: group.next(), clock: clock, configuration: configured(), carriers: store)
        service.start()
    }

    /// Stage S11: this world's configuration (`adjust` applied).
    func configured() -> PhoneLinkService.Configuration {
        var configuration = ChannelWorld.configuration(tick: tick)
        adjust(&configuration)
        return configuration
    }

    /// Stage S11: a world whose host is made with `adjust` from the start.
    convenience init(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, tick: Int64 = 40,
                     adjust: @escaping (inout PhoneLinkService.Configuration) -> Void) {
        self.init(log, group, tick: tick)
        self.adjust = adjust
        service = PhoneLinkService(
            disk: disk, keys: keys.store, loop: group.next(), clock: clock, configuration: configured(), carriers: store)
    }

    func relaysDown() async {
        for server in servers {
            await server.pauseListening()
            await server.dropConnections()
        }
    }

    func relaysUp() async {
        for server in servers { try? await server.resumeListening() }
    }

    func accepted() async -> Int {
        var total = 0
        for server in servers { total += await server.currentStats().accepted }
        return total
    }

    /// How many events the relays were given to publish, by anyone.
    func published() async -> Int {
        var total = 0
        for server in servers { total += await server.currentStats().publishedIDs.count }
        return total
    }

    /// The events the relays were given to publish, by anyone (each
    /// relay's newest 512, in the order it read them).
    func publishedEvents() async -> [NostrEvent] {
        var all: [NostrEvent] = []
        for server in servers { all += await server.publishedEvents() }
        return all
    }

    /// Whether a stored gift wrap (kind 1059) for the assistant whose
    /// message is the chat text `text` reached a relay, and `phone`'s relay
    /// set has no publish left that waits for a relay's acceptance (so the
    /// relay took it). `published() > before` says less: any publish counts
    /// there, on arrival and accepted or not, also the phone's delayed
    /// deletion request (kind 5) for wraps it had processed.
    func relayTook(_ text: String, from phone: TransportPhone) async -> Bool {
        guard let assistant = keys.current else { return false }
        let now = clock.now().seconds
        let carried = await publishedEvents().contains { event in
            guard event.kind == GiftWrap.durableKind,
                  let opened = try? GiftWrap.unwrap(event, recipient: assistant, now: now, acceptSigner: { _ in true }),
                  let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: assistant.publicKey),
                  case .chat(let said) = envelope.body else { return false }
            return said == text
        }
        guard carried else { return false }
        return await phone.simulator.relayStatus()?.waiting == 0
    }

    /// The first phone's key as the assistant knows it.
    func device(_ index: Int = 0) async -> LinkPublicKey? {
        guard let hex = await phones[index].simulator.snapshot().device else { return nil }
        return try? LinkPublicKey(hex: hex)
    }

    /// The wrong-epoch enrollment probe also exercises the coordinator.
    /// First require an actual transport refusal without dispatch, then
    /// give that probe an unregistered, revoked context in the test only.
    func observeRejectedEnrollment(_ message: ControlMessage, device: LinkDevice, before: Int) async throws {
        guard let id = message.requestID, message.number("pairing") != device.pairingGeneration,
              let probe = store.enrollment, await transportEventually(10, {
                  self.phones[0].reports.reports.contains {
                      guard case .outcome(let item, let state, _, let code, _) = $0 else { return false }
                      return item == id && state == "refused" && code == "invalid"
                  }
              }), store.operations == before else { throw PhonePrivateFile.Unknown() }
        let validity = PhoneRequestValidity()
        validity.revoke()
        await probe(message, PhoneRequestContext(device: device.key, requestID: id, pairingGeneration: device.pairingGeneration,
                                                 wipeGeneration: service.snapshot().wipeGeneration, validity: validity))
    }

    /// What the phone showed, as texts.
    func shown(_ index: Int = 0) -> [String] { phones[index].reports.shown.map(\.text) }

    /// The phone's repeat schedule comes due (5 s, 15 s, 60 s by the
    /// shared clock).
    func resendDue(_ seconds: Int64 = 6) { clock.advance(seconds: seconds) }

    /// A numbered item as the phone at `index` would transmit it, wrapped
    /// by hand with that phone's key: a check hands it to the host through
    /// a relay set of its choice, in the order of its choice (a simulated
    /// phone numbers and orders its own).
    func handMade(_ body: LinkEnvelope.Body, number: Int64, id: String, phone index: Int = 0) -> NostrEvent? {
        guard case .value(let device) = phones[index].store.loadKey(), let assistant = keys.current?.publicKey else { return nil }
        var entropy = SystemEntropy()
        let envelope = LinkEnvelope(
            body: body, sentAt: clock.now(), messageID: id, number: number, generation: service.snapshot().wipeGeneration)
        guard let rumor = try? envelope.rumor(from: device.publicKey, to: assistant) else { return nil }
        return try? GiftWrap.wrap(rumor, author: device, recipient: assistant, delivery: .durable, now: clock.now().seconds, entropy: &entropy)
    }

    /// The state of the receipt of item `id` as the receipts file holds it
    /// now (`admitted`, `started`, `settled`), read from the file itself.
    func receiptState(_ id: String) -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(LinkFile.receipts.rawValue)),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func find(_ value: Any) -> String? {
            if let record = value as? [String: Any] {
                if record["mid"] as? String == id, let state = record["state"] as? String { return state }
                for inner in record.values { if let found = find(inner) { return found } }
            } else if let list = value as? [Any] {
                for inner in list { if let found = find(inner) { return found } }
            }
            return nil
        }
        return find(json)
    }

    /// The number and the id of the first receipt the receipts file holds
    /// now (a receipt that is not yet inside the accepted prefix).
    func firstReceipt() -> (number: Int64, id: String)? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(LinkFile.receipts.rawValue)),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func find(_ value: Any) -> (Int64, String)? {
            if let record = value as? [String: Any] {
                if let id = record["mid"] as? String, let number = record["n"] as? NSNumber { return (number.int64Value, id) }
                for inner in record.values { if let found = find(inner) { return found } }
            } else if let list = value as? [Any] {
                for inner in list { if let found = find(inner) { return found } }
            }
            return nil
        }
        return find(json).map { (number: $0.0, id: $0.1) }
    }

    /// Whether the outgoing log's file holds a text.
    func outboxHolds(_ text: String) -> Bool {
        guard let data = fileBytes(LinkFile.outbox.rawValue) else { return false }
        return String(decoding: data, as: UTF8.self).contains(text)
    }

    /// The accepted number (the settled prefix) of the first ledger in
    /// the receipts file. A receipt inside the prefix is compacted away.
    func acceptedInFile() -> Int? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(LinkFile.receipts.rawValue)),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func find(_ value: Any) -> Int? {
            if let record = value as? [String: Any] {
                if let accepted = record["accepted"] as? Int { return accepted }
                for inner in record.values { if let found = find(inner) { return found } }
            } else if let list = value as? [Any] {
                for inner in list { if let found = find(inner) { return found } }
            }
            return nil
        }
        return find(json)
    }

    func fileBytes(_ name: String) -> Data? { try? Data(contentsOf: directory.appendingPathComponent(name)) }

    func filesInDirectory() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    func stop() async {
        store.release()
        for phone in phones { await phone.simulator.stop() }
        await service.stop()
        for server in servers { await server.stop() }
        try? FileManager.default.removeItem(at: directory)
    }
}

extension ProfileFileLock {
    /// For checks about readers. `probe` shares the lock, so it sees only an
    /// owner who holds it alone. This one asks for it alone: a reader counts
    /// as `live` too, and `dead` means that nobody holds it.
    static func probeAnyHolder(_ url: URL) -> Probe {
        let fd = open(url.path, O_RDWR | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? .dead : .unknown }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return .dead }
        return errno == EWOULDBLOCK ? .live : .unknown
    }
}
