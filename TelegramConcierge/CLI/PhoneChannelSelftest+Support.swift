import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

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
    /// How often each sign-in address was run.
    private(set) var signInRuns: [String: Int] = [:]
    var signInHeld = false
    var signInReply: String? = "sign-in taken"

    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Copies an uncertain save left in a file only (id → text).
    private var copies: [String: String] = [:]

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
    private var saved = 0
    private var loaded = 0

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
            })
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

    static func configuration() -> PhoneLinkService.Configuration {
        var configuration = PhoneLinkService.Configuration()
        configuration.timing = RelayTiming.forTests
        configuration.tickMilliseconds = 40
        configuration.endpoint = { try? RelayEndpoint(loopback: $0) }
        return configuration
    }

    init(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) {
        self.log = log
        self.group = group
        // Under the child's own scratch root ($TMPDIR, which the parent
        // removes): a run ended at a named check (`--stop-after`) leaves
        // nothing behind. (`FileManager.temporaryDirectory` is not $TMPDIR
        // on macOS.)
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        directory = scratch.appendingPathComponent("briglia-phone-channel-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        disk = PhoneLinkDisk(directory: directory)
        service = PhoneLinkService(
            disk: disk, keys: keys.store, loop: group.next(), clock: clock, configuration: ChannelWorld.configuration(), carriers: store)
    }

    func startRelays(_ count: Int = 1) async {
        for _ in 0..<count {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil else { continue }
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
        guard let code = service.pairingOffer(relays: addresses, name: "Bree"), (try? await phone.simulator.pair(payload: code)) != nil else {
            return false
        }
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
            disk: disk, keys: keys.store, loop: group.next(), clock: clock, configuration: ChannelWorld.configuration(), carriers: store)
        service.start()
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

    /// The first phone's key as the assistant knows it.
    func device(_ index: Int = 0) async -> LinkPublicKey? {
        guard let hex = await phones[index].simulator.snapshot().device else { return nil }
        return try? LinkPublicKey(hex: hex)
    }

    /// What the phone showed, as texts.
    func shown(_ index: Int = 0) -> [String] { phones[index].reports.shown.map(\.text) }

    /// The phone's repeat schedule comes due (5 s, 15 s, 60 s by the
    /// shared clock).
    func resendDue(_ seconds: Int64 = 6) { clock.advance(seconds: seconds) }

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
