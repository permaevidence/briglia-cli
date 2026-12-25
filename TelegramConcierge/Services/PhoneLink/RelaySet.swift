import BrigliaLink
import Foundation
import NIOCore

/// What a relay set hands its owner, in order. One consumer.
enum RelaySetEvent: Sendable {
    /// A gift wrap a relay delivered on our subscription. Not verified, not
    /// deduplicated: `LinkIntake` does both. `live` (stage S11): the relay
    /// had already said "that was everything stored" (`EOSE`) on this
    /// connection when it delivered the wrap, so the wrap was published
    /// while we listened. Before that marker a wrap is backlog: what the
    /// relay kept from earlier (after a restart or a reconnection it serves
    /// everything stored again), whenever it was sent. Only a live wrap
    /// says that its phone is there now. A relay that never sends the
    /// marker never makes a phone present.
    case wrap(NostrEvent, relay: Int, live: Bool = true)
    /// The number of connected relays changed.
    case connectivity(up: Int)
}

/// The queue between the event loop and the owner of a link. The loop
/// pushes; one consumer takes with `next()`. It holds what was pushed until
/// it is taken: the relay set stops reading its sockets when too much
/// waits here, and reads again when the consumer has caught up.
///
/// Changes of connectivity that nobody has taken are kept as their result,
/// not as their history: of a run of them with no wrap in between, at most
/// two wait, "every connection was gone" (`up: 0`, if that happened in the
/// run) and the count there is now. However often the connections come and
/// go while the consumer is busy, the queue does not grow for it, and the
/// consumer still learns that every connection was gone (what arrives
/// after that waits for a new session).
final class RelayInbox: @unchecked Sendable {
    private let lock = NSLock()
    struct Received: Sendable {
        let event: RelaySetEvent
        let route: PhoneRequestValidity?
    }

    private var items: [Received] = []
    private var waiter: CheckedContinuation<Received?, Never>?
    private var finished = false
    private var most = 0

    /// Called (off the lock) with what is left after an element was taken.
    var whenTaken: @Sendable (Int) -> Void = { _ in }

    /// The most elements that ever waited.
    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return most
    }

    /// Returns how many wait now.
    @discardableResult
    func push(_ event: RelaySetEvent, route: PhoneRequestValidity? = nil) -> Int {
        let received = Received(event: event, route: route)
        lock.lock()
        if finished {
            lock.unlock()
            return 0
        }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: received)
            return 0
        }
        if case .connectivity(let up) = event {
            // The run of connectivity changes at the end of the queue.
            var wasDown = false
            while case .connectivity(let earlier)? = items.last?.event {
                if earlier == 0 { wasDown = true }
                items.removeLast()
            }
            if up > 0, wasDown { items.append(Received(event: .connectivity(up: 0), route: nil)) }
        }
        items.append(received)
        most = max(most, items.count)
        let count = items.count
        lock.unlock()
        return count
    }

    func finish() {
        lock.lock()
        finished = true
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: nil)
    }

    private enum Taken {
        case event(Received, left: Int)
        case finished
        case parked
    }

    /// Takes what waits, or parks the consumer's continuation.
    private func take(parking continuation: CheckedContinuation<Received?, Never>?) -> Taken {
        lock.lock()
        defer { lock.unlock() }
        if !items.isEmpty {
            let event = items.removeFirst()
            return .event(event, left: items.count)
        }
        if finished { return .finished }
        waiter = continuation
        return .parked
    }

    /// The next event, or nil when the set was stopped.
    func next() async -> RelaySetEvent? {
        await nextReceived()?.event
    }

    func nextReceived() async -> Received? {
        switch take(parking: nil) {
        case .event(let event, let left):
            whenTaken(left)
            return event
        case .finished:
            return nil
        case .parked:
            break
        }
        return await withCheckedContinuation { continuation in
            switch take(parking: continuation) {
            case .event(let event, let left):
                whenTaken(left)
                continuation.resume(returning: event)
            case .finished:
                continuation.resume(returning: nil)
            case .parked:
                break
            }
        }
    }
}

/// One end's connections to its relays (phone channel stage S4, plan §4.4,
/// §4.5, §9.2, §9.3): a `RelayLine` and a `RelaySession` per relay, the
/// publishes that no relay has accepted yet, and the queue of what the
/// relays delivered. It is used by the assistant's end (stage S5a) and by
/// the phone simulator alike.
///
/// **What it promises.** A stored transmission is wrapped and handed to
/// every connected relay. It counts as published when one relay answered
/// `OK`; until then it is kept and made again, **each time as a new wrap of
/// the same rumor** (plan §25 row 3), when the relays' answers are all
/// refusals, when no answer came in time, when the connections that
/// carried it went down, and when a relay comes back. An ephemeral
/// transmission is handed over once or not at all.
///
/// **What it does not promise.** Delivery. Relays lose what they accepted;
/// the link's own numbering, acknowledgements and resends are what make an
/// exchange complete. That is also why everything kept here may be bounded
/// and is lost with the process: at most `maximumTickets` publishes wait
/// (the oldest gives way), a second transmission of the same rumor replaces
/// the first. What the link numbers and stores it transmits again by
/// itself; a farewell or a request that is not stored is not.
///
/// **Who may transmit an event again.** A ticket, as a new wrap; and, the
/// one exception, a relay's session, which transmits the same event once
/// more on the same connection after the relay asked for authentication
/// (NIP-42) and accepted it. The session does that only for an event the
/// set still wants at that relay: every event handed to a relay is written
/// down per relay
/// (`handed`) until that relay answered it, `publishTimeout` passed, its
/// connection ended, or the event was withdrawn; in each of the last three
/// cases the relay's session is told to give the event up
/// (`RelaySession.abandon`), so that nothing a session keeps for a retry
/// after NIP-42 authentication outlives what the set still wants
/// published, and no relay's session fills with events another relay has
/// long accepted.
///
/// The state lives on one event loop. The methods may be called from
/// anywhere.
final class RelaySet: @unchecked Sendable {
    static let maximumTickets = 256
    /// Publishes that wait for a relay's answer at the same time.
    static let maximumInFlight = 16
    /// Reading stops when this many wraps wait for the owner…
    static let inboxHighWater = 64
    /// …and starts again when no more than this many do.
    static let inboxLowWater = 16
    static let subscription = "bl"
    /// Wrap ids that wait to be named in a deletion request.
    static let maximumDeletions = 1_000
    /// Publishes in a row a relay may leave unanswered before its
    /// connection is made again.
    static let silentPublishes = 3

    struct Counters: Sendable {
        /// Stored transmissions a relay accepted.
        var published = 0
        /// Wraps made for a transmission after its first.
        var republished = 0
        /// Tickets that gave way because too many waited.
        var ticketsDropped = 0
        var ticketsReplaced = 0
        var ticketsCancelled = 0
        /// Publishes a relay refused (`OK false`).
        var refused = 0
        /// Publishes with no answer in time.
        var unanswered = 0
        /// Events a relay left unanswered for `publishTimeout` (counted per
        /// relay, also when another relay accepted the same event).
        var relayTimeouts = 0
        /// Events a relay's session was told to give up because they were
        /// withdrawn (cancelled, replaced, given way).
        var withdrawnAtRelays = 0
        /// Ephemeral transmissions that were handed to no relay: none
        /// could take them, or their recipient was withdrawn (or the set
        /// ended) before they reached a line.
        var ephemeralUnsent = 0
        var deletionsRequested = 0
        var unwrappable = 0
        var readingPauses = 0
        /// The most publishes that ever waited for an answer at once.
        var peakInFlight = 0
    }

    struct RelayStatus: Sendable {
        let address: String
        let up: Bool
        let authenticated: Bool
        let caughtUp: Bool
        let line: RelayLine.Health
        let session: RelaySession.Health
        /// Events the relay was handed and has not answered.
        let handed: Int
        /// Events its session keeps (unanswered, or waiting for
        /// authentication).
        let kept: Int
        /// Of those, the ones transmitted and not answered.
        let unanswered: Int
        /// The most its session ever kept.
        let peakKept: Int
        /// (Stage S11) When this relay last accepted a stored publish
        /// (milliseconds since 1970, the set's clock); nil when it has not
        /// in this set's life.
        var lastAccepted: Int64? = nil
    }

    struct Status: Sendable {
        let relays: [RelayStatus]
        let counters: Counters
        /// Publishes no relay has accepted yet.
        let waiting: Int
        let inboxPeak: Int
        var up: Int { relays.filter { $0.up }.count }
    }

    private struct Ticket {
        let transmission: Transmission
        let permission: PhonePermission?
        /// Told once how the first try went (`transmit`).
        var handed: Taken?
        /// Wraps made of it so far.
        var wraps = 0
        /// Relay → the id of the wrap it was handed and has not answered.
        var awaiting: [Int: String] = [:]
        /// The wait before its next wrap.
        var timer: Scheduled<Void>?
    }

    /// An event one relay was handed and has not answered.
    private struct Handed {
        /// Tells a deadline which handing-over it belongs to.
        let serial: Int
        let deadline: Scheduled<Void>
        /// The ticket it was made for; none for an ephemeral transmission
        /// and for a deletion request.
        let ticket: String?
        /// Whom it is for; none for a deletion request.
        let recipient: String?
        let permission: PhonePermission?
    }

    let loop: EventLoop
    private let identity: LinkSecretKey
    private let timing: RelayTiming
    private let clock: PhoneLinkClock
    private let inbox = RelayInbox()

    // Loop-confined.
    private var lines: [RelayLine] = []
    private var sessions: [RelaySession] = []
    private var caughtUp: [Bool] = []
    /// Events in a row that a relay left without an answer.
    private var silences: [Int] = []
    /// Per relay: event id → what it was handed and has not answered. At
    /// most `RelaySession.maximumAwaiting` each (the session takes no more).
    private var handed: [[String: Handed]] = []
    private var handedSerial = 0
    private var peakKept: [Int] = []
    /// Per relay: the events its subscription has delivered on this
    /// connection (what the subscription watch calls progress).
    private var delivered: [Int] = []
    /// How many connections each relay has had (to tell them apart).
    private var connections: [Int] = []
    private var liveRoutes: [Int: PhoneRequestValidity] = [:]
    private var tickets: [String: Ticket] = [:]
    /// (Stage S11) The rumors a relay accepted, newest last (bounded), and
    /// when each relay last accepted a stored publish.
    private var acceptedRumors: [String] = []
    private var acceptedSet: Set<String> = []
    private var lastAccepted: [Int: Int64] = [:]
    static let maximumAcceptedRumors = 4_096
    /// Ticket keys, oldest first.
    private var order: [String] = []
    /// Tickets that want to be published, in the order they asked.
    private var ready: [String] = []
    /// A launch is scheduled for the next turn of the loop.
    private var launching = false
    private var counters = Counters()
    private var entropy = SystemEntropy()
    private var running = false
    private var readingPaused = false
    /// Test seam (`beforeNextHandingForTesting`).
    private var beforeHanding: (@Sendable () -> Void)?
    private var deletions: [String] = []
    private var deletionTask: Scheduled<Void>?
    private var lastUp = 0

    init(endpoints: [RelayEndpoint], identity: LinkSecretKey, loop: EventLoop, timing: RelayTiming = RelayTiming(), clock: PhoneLinkClock) {
        self.loop = loop
        self.identity = identity
        self.timing = timing
        self.clock = clock
        let filter = RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [identity.publicKey.hex])
        for (index, endpoint) in endpoints.enumerated() {
            // What a line does by itself (a new dial, its own frames) it
            // does only while this set has not been ended: it reads
            // `isOpen` at that moment (see `RelayLine`).
            let line = RelayLine(endpoint: endpoint, loop: loop, timing: timing, admits: { [weak self] in self?.isOpen ?? false })
            line.whenUp = { [weak self] in self?.lineUp(index) }
            line.whenDown = { [weak self] _ in self?.lineDown(index) }
            line.whenText = { [weak self] bytes in self?.received(bytes, from: index) }
            lines.append(line)
            sessions.append(RelaySession(address: endpoint.text, subscription: RelaySet.subscription, filter: filter))
            caughtUp.append(false)
            silences.append(0)
            connections.append(0)
            handed.append([:])
            peakKept.append(0)
            delivered.append(0)
        }
        inbox.whenTaken = { [weak self] left in
            guard left <= RelaySet.inboxLowWater, let self else { return }
            self.loop.execute { self.resumeReading() }
        }
    }

    // MARK: From anywhere

    /// What the owner asks of the set, in the order it asked. The loop
    /// applies it (`settle`) **before anything else it does**: not only in
    /// its own turn in the loop's queue, but first thing whenever a
    /// relay's frame is read, a connection comes or goes, or a timer
    /// fires. An event loop reads its sockets before it runs what was
    /// queued for it, so a withdrawal or an end that only waited in that
    /// queue could be overtaken by a relay's answer that arrived after it
    /// was asked (the answer to NIP-42 authentication, after which a
    /// session transmits what it kept): what the owner withdrew, or the
    /// work of a set it had ended, would still leave. With this, whatever
    /// the owner asked before a frame is handled has taken effect when
    /// the frame is handled.
    ///
    /// **A withdrawal and an end also hold for what was asked before them
    /// and has not been handed to a line yet**, wherever it waits: in this
    /// list, as a ticket, or as an event the loop is making. Two looks do
    /// it, both at the list as it is at that moment:
    /// - *when a request is taken from the list:* once the owner has ended
    ///   the set (`closed`), nothing but the end is applied. A start that
    ///   was not applied is never applied (nothing is dialled), and what
    ///   is asked of an ended set is not taken.
    /// - *immediately before an event is handed to a line* (`hand`, the
    ///   one place through which a transmission, a ticket's wrap and a
    ///   deletion request reach a line): an event of a set that was
    ///   ended, and an event for a recipient whose withdrawal waits in
    ///   the list, is not handed over (`stillWanted`).
    /// The requests are taken one at a time and in order, so a withdrawal
    /// asked after a transmission is still in the list when that
    /// transmission's event reaches the line, and a transmission asked
    /// after a withdrawal (a farewell to the same key) finds the
    /// withdrawal applied and gone: it is new work.
    ///
    /// **What a line does by itself holds to the same moment.** A line
    /// dials again, sends its upgrade request, pings and answers pings
    /// without a request of the owner, from its own timers and socket
    /// callbacks; none of that passes through this list. Each of those
    /// entries reads `isOpen` immediately before it acts (`RelayLine`'s
    /// `admitted`), so a reconnection whose timer the loop had already
    /// collected into its batch when the owner ended the set, and a dial
    /// that arrives afterwards, do nothing.
    ///
    /// What remains outside the promise is what the loop is in the middle
    /// of at the very moment the owner calls from another thread: the
    /// hand-over of an event that had passed its last look (its frame is
    /// written), the frames a relay's session answers with inside the one
    /// frame being handled (its retransmissions after NIP-42), and a dial
    /// that had begun (it may arrive; nothing is sent on it). A request
    /// that was only taken from the list, a publish whose wrap is being
    /// made, and a timer the loop has collected and not begun are not
    /// "in the middle of": they are covered.
    private enum Ask {
        case start
        case transmit(Transmission, PhonePermission?, Taken?)
        case cancel(LinkPublicKey)
        case delete([String])
        case end
    }

    private let asksLock = NSLock()
    // Under `asksLock`.
    private var asks: [Ask] = []
    /// The owner ended the set.
    private var closed = false

    private func ask(_ request: Ask) {
        asksLock.lock()
        asks.append(request)
        asksLock.unlock()
        loop.execute { self.settle() }
    }

    /// The next request to apply. Once the owner has ended the set, that
    /// is the end and nothing else.
    private func nextAsk() -> Ask? {
        asksLock.lock()
        defer { asksLock.unlock() }
        while !asks.isEmpty {
            let request = asks.removeFirst()
            guard closed else { return request }
            if case .end = request { return request }
            if case .transmit(_, _, let handed) = request { handed?(false) }
        }
        return nil
    }

    /// The owner has not ended the set. Read from anywhere, as it is at
    /// that moment: `shut` sets it before it returns. The set's lines ask
    /// it before they act by themselves.
    private var isOpen: Bool {
        asksLock.lock()
        defer { asksLock.unlock() }
        return !closed
    }

    /// The last look (see `Ask`): the owner has not ended the set, and no
    /// withdrawal of this recipient waits to be applied.
    private func stillWanted(_ recipient: String?) -> Bool {
        asksLock.lock()
        defer { asksLock.unlock() }
        if closed { return false }
        guard let recipient else { return true }
        return !asks.contains { request in
            guard case .cancel(let key) = request else { return false }
            return LinkText.same(key.hex, recipient)
        }
    }

    /// Test seam, called by nothing else: runs once, on the loop, when the
    /// next event has been made and is about to be handed to a line. A
    /// check uses it to place an owner's request at that point.
    func beforeNextHandingForTesting(_ body: @escaping @Sendable () -> Void) {
        loop.execute { self.beforeHanding = body }
    }

    /// On the loop: applies what the owner asked so far, in order, one
    /// request at a time.
    private func settle() {
        while let request = nextAsk() {
            switch request {
            case .start:
                guard !running else { continue }
                running = true
                for line in lines { line.start() }
            case .transmit(let transmission, let permission, let handed): submit(transmission, permission: permission, handed: handed)
            case .cancel(let recipient): withdraw(recipient: recipient)
            case .delete(let wrapIDs): collectDeletions(wrapIDs)
            case .end: end()
            }
        }
    }

    func start() {
        ask(.start)
    }

    /// Ends the set for an owner that cannot wait. From the moment it
    /// returns the set does nothing more for its owner. Two things make
    /// that so: the end is applied before the loop handles anything else
    /// of the set's (a relay's frame, a connection that comes or goes, one
    /// of the set's timers: each applies the owner's requests first), and
    /// each line asks, immediately before anything it does by itself,
    /// whether the set was ended (`isOpen`). What the owner had asked
    /// before and was not handed to a line yet is void (see `Ask`). So no
    /// ticket is tried again, no relay is dialled (not for a start that
    /// waited, not by a line's retry timer that was due), no session
    /// transmits an event after authentication, no deletion is requested,
    /// no line writes a frame of its own, and nothing that is read after
    /// it is handled. (What was read before and not taken yet is still in
    /// the queue: an owner that ended its set does not act on it. Both
    /// hosts drop what a set that is no longer theirs delivers.) An owner
    /// that no longer knows whether its pairing stands (its file cannot
    /// be read) ends its set this way. The exceptions are named at `Ask`.
    func shut() {
        asksLock.lock()
        closed = true
        asksLock.unlock()
        ask(.end)
        inbox.finish()
    }

    /// The same, and waits until the loop has applied the end (the
    /// connections are closing). What waited is gone.
    func stop() async {
        shut()
        try? await loop.submit { self.settle() }.get()
    }

    private func end() {
        running = false
        for route in liveRoutes.values { route.revoke() }
        liveRoutes.removeAll()
        for line in lines { line.stop() }
        for key in order {
            tickets[key]?.timer?.cancel()
            tickets[key]?.handed?(false)
        }
        for index in handed.indices {
            for entry in handed[index].values { entry.deadline.cancel() }
            handed[index] = [:]
        }
        tickets = [:]
        order = []
        ready = []
        deletionTask?.cancel()
        deletionTask = nil
        deletions = []
    }

    /// Wraps and publishes what a link wants transmitted.
    /// `handed` is called once, on any thread: whether it is on its way.
    /// The permission is looked at once more just before it leaves, and a
    /// file that is busy then means no. What was not taken is not kept
    /// either: the owner can send it again without a second copy. A stored
    /// one that only waits for a relay to come back is on its way.
    func transmit(_ transmission: Transmission, permission: PhonePermission? = nil, handed: Taken? = nil) {
        ask(.transmit(transmission, permission, handed))
    }
    typealias Taken = @Sendable (Bool) -> Void

    /// One live pass only. Do not retain an enrollment in asks, tickets,
    /// or the session's post-authentication retry table. A disconnected
    /// phone has to request a new offer.
    func transmitGrant(_ transmission: Transmission, route: PhoneRequestValidity, permission: PhonePermission) async -> Bool {
        guard transmission.delivery == .ephemeral, route.isValid else { return false }
        final class Completion: @unchecked Sendable {
            private let lock = NSLock()
            private var waiting: CheckedContinuation<Bool, Never>?
            init(_ waiting: CheckedContinuation<Bool, Never>) { self.waiting = waiting }
            func finish(_ result: Bool) {
                let taken = lock.withLock {
                    defer { waiting = nil }
                    return waiting
                }
                taken?.resume(returning: result)
            }
        }
        return await withCheckedContinuation { continuation in
            let done = Completion(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { done.finish(false) }
            loop.execute { [self] in
                let recipient = transmission.recipient.hex
                guard running, let index = liveRoutes.first(where: { $0.value === route })?.key,
                      caughtUp[index], lines[index].isWritable, stillWanted(recipient), permission.allows(),
                      let event = wrapped(transmission) else { done.finish(false); return }
                if let seam = beforeHanding {
                    beforeHanding = nil
                    seam()
                }
                guard stillWanted(recipient), route.isValid, permission.allows() else { done.finish(false); return }
                let outputs = sessions[index].publish(event)
                _ = sessions[index].abandon(event.id)
                guard outputs.count == 1, case .transmit(let frame) = outputs[0],
                      let parsed = try? ClientFrame(frame: Array(frame.utf8)),
                      case .publish(let actual) = parsed, actual.id == event.id,
                      permission.allows(), route.isValid, stillWanted(recipient) else { done.finish(false); return }
                done.finish(lines[index].transmit(frame))
            }
        }
    }

    /// Nothing that was made for this key is published any more (it was
    /// unpaired): its waiting publishes end, and no relay's session goes
    /// on with an event for it, whether the event belonged to a waiting
    /// publish, to one another relay had already accepted, or to an
    /// ephemeral transmission. What is transmitted to the key after this
    /// call (a farewell) is new work and is published.
    func cancel(recipient: LinkPublicKey) {
        ask(.cancel(recipient))
    }

    private func withdraw(recipient: LinkPublicKey) {
        for key in order where LinkText.same(tickets[key]?.transmission.recipient.hex ?? "", recipient.hex) {
            retire(key)
            counters.ticketsCancelled += 1
        }
        for index in handed.indices {
            for (eventID, entry) in handed[index] where entry.recipient.map({ LinkText.same($0, recipient.hex) }) == true {
                withdraw(eventID, relay: index)
            }
        }
        launchReady()
    }

    /// Asks the relays to forget wraps this end has processed (NIP-09; plan
    /// §4.4). A request: nothing waits for it and nothing depends on it.
    /// The ids are collected for `deletionDelay` and leave as one event
    /// (at most 100 ids each): fewer events, and a relay that got the
    /// wrap a moment after another one has it by then. The owner also
    /// names a wrap again when a relay delivers it once more.
    func requestDeletion(of wrapIDs: [String]) {
        ask(.delete(wrapIDs))
    }

    private func collectDeletions(_ wrapIDs: [String]) {
        guard running else { return }
        for id in wrapIDs where !deletions.contains(id) { deletions.append(id) }
        if deletions.count > RelaySet.maximumDeletions { deletions.removeFirst(deletions.count - RelaySet.maximumDeletions) }
        guard !deletions.isEmpty, deletionTask == nil else { return }
        deletionTask = loop.scheduleTask(in: timing.deletionDelay) { [weak self] in self?.flushDeletions() }
    }

    private func flushDeletions() {
        settle()
        deletionTask = nil
        guard running else { return }
        while !deletions.isEmpty {
            let batch = Array(deletions.prefix(Deletion.maximumEvents))
            deletions.removeFirst(batch.count)
            guard let event = try? Deletion.request(
                eventIDs: batch, ofKind: GiftWrap.durableKind, secret: identity, now: clock.now().seconds, entropy: &entropy)
            else { continue }
            counters.deletionsRequested += 1
            for index in lines.indices where lines[index].isWritable { hand(event, to: index, ticket: nil, recipient: nil) }
        }
    }

    /// (Stage S11) Whether a relay of this set accepted one of these
    /// rumors (a stored publish to one of the phones it was for).
    func anyAccepted(_ rumorIDs: [String]) async -> Bool {
        (try? await loop.submit { rumorIDs.contains { self.acceptedSet.contains($0) } }.get()) ?? false
    }

    /// Selftests: the accepted rumors this set remembers.
    func acceptedRumorsForTesting() async -> [String] {
        (try? await loop.submit { self.acceptedRumors }.get()) ?? []
    }

    private func noteAccepted(_ rumorID: String?, relay index: Int) {
        lastAccepted[index] = clock.now().milliseconds
        guard let rumorID, !acceptedSet.contains(rumorID) else { return }
        acceptedRumors.append(rumorID)
        acceptedSet.insert(rumorID)
        if acceptedRumors.count > RelaySet.maximumAcceptedRumors {
            acceptedSet.remove(acceptedRumors.removeFirst())
        }
    }

    func status() async -> Status {
        (try? await loop.submit {
            self.settle()
            return self.snapshot()
        }.get()) ?? Status(relays: [], counters: Counters(), waiting: 0, inboxPeak: 0)
    }

    /// Test seam, called by nothing else: on the loop, in one step,
    /// `before` runs, then `frames` are handled as if relay `index` had
    /// just sent them, then `then` runs. A check uses it to place an
    /// owner's requests between two things the loop does, which timing
    /// alone cannot do.
    func deliverForTesting(
        _ frames: [String], relay index: Int, after before: @escaping @Sendable () -> Void, then: @escaping @Sendable () -> Void = {}
    ) async {
        try? await loop.submit {
            before()
            for frame in frames { self.received(Array(frame.utf8), from: index) }
            then()
        }.get()
    }

    /// The next thing the relays delivered; nil once the set was stopped.
    func next() async -> RelaySetEvent? {
        await inbox.next()
    }

    func nextReceived() async -> RelayInbox.Received? {
        await inbox.nextReceived()
    }

    // MARK: On the loop

    private func snapshot() -> Status {
        Status(
            relays: lines.indices.map { index in
                RelayStatus(
                    address: lines[index].endpoint.text, up: lines[index].isUp, authenticated: sessions[index].isAuthenticated,
                    caughtUp: caughtUp[index], line: lines[index].health, session: sessions[index].health,
                    handed: handed[index].count, kept: sessions[index].kept, unanswered: sessions[index].unanswered,
                    peakKept: peakKept[index], lastAccepted: lastAccepted[index])
            },
            counters: counters, waiting: tickets.count, inboxPeak: inbox.peak)
    }

    private func announce() {
        let up = lines.filter { $0.isUp }.count
        guard up != lastUp else { return }
        lastUp = up
        inbox.push(.connectivity(up: up))
    }

    private func lineUp(_ index: Int) {
        settle()
        guard running else { return }
        caughtUp[index] = false
        silences[index] = 0
        connections[index] += 1
        liveRoutes.updateValue(PhoneRequestValidity(), forKey: index)?.revoke()
        forgetHanded(index)
        delivered[index] = 0
        watchSubscription(index, connections[index], seen: 0)
        perform(sessions[index].connectionUp(), index)
        announce()
        // Whatever no relay holds goes out now, not when its timer says.
        for key in order where tickets[key]?.awaiting.isEmpty == true { attempt(key) }
    }

    /// A connection whose subscription is not served delivers nothing and
    /// looks alive. Until the relay has said "that was everything stored",
    /// the connection is looked at every `subscribeTimeout`: if the
    /// subscription delivered not one event since the last look, it is
    /// made again. A relay that is still serving a long backlog is left to
    /// finish (ending it would make the relay start over, for ever), and
    /// so is one whose frames wait in the socket while reading is stopped
    /// for a slow consumer. Only events of the subscription count: a relay
    /// that sends notices, or answers to publishes, and never serves the
    /// subscription is not kept for them.
    private func watchSubscription(_ index: Int, _ connection: Int, seen: Int) {
        loop.scheduleTask(in: timing.subscribeTimeout) { [weak self] in
            self?.settle()
            guard let self, self.running, self.connections[index] == connection, self.lines[index].isUp, !self.caughtUp[index] else { return }
            let events = self.delivered[index]
            if self.readingPaused || events != seen {
                self.watchSubscription(index, connection, seen: self.readingPaused ? seen : events)
            } else {
                self.lines[index].drop(.subscriptionEnded)
            }
        }
    }

    /// The connection ended (or a new one begins): nothing the relay was
    /// handed on it is expected any more.
    private func forgetHanded(_ index: Int) {
        for entry in handed[index].values { entry.deadline.cancel() }
        handed[index] = [:]
    }

    private func lineDown(_ index: Int) {
        liveRoutes.removeValue(forKey: index)?.revoke()
        settle()
        sessions[index].connectionDown()
        forgetHanded(index)
        caughtUp[index] = false
        announce()
        for key in order {
            guard var ticket = tickets[key], ticket.awaiting[index] != nil else { continue }
            ticket.awaiting[index] = nil
            tickets[key] = ticket
            if ticket.awaiting.isEmpty { reschedule(key) }
        }
    }

    private func received(_ bytes: [UInt8], from index: Int) {
        // What the owner asked before this frame was read comes first.
        settle()
        guard running else { return }
        perform(sessions[index].received(bytes, secret: identity, now: clock.now(), entropy: &entropy), index)
    }

    private func perform(_ outputs: [RelaySession.Output], _ index: Int) {
        for output in outputs {
            switch output {
            case .transmit(let frame):
                // Includes retransmission by the session after authentication.
                // Resolve the original pairing again at the last handoff.
                if handed[index].values.contains(where: { $0.permission != nil }) {
                    guard let parsed = try? ClientFrame(frame: Array(frame.utf8)) else {
                        lines[index].drop(.stalled)
                        continue
                    }
                    if case .publish(let event) = parsed {
                        guard let pending = handed[index][event.id] else { continue }
                        var wanted = false
                        if let permission = pending.permission {
                            _ = permission.handoff { wanted = self.stillWanted(pending.recipient) }
                        } else {
                            wanted = stillWanted(pending.recipient)
                        }
                        guard wanted else {
                            withdraw(event.id, relay: index)
                            if let key = pending.ticket { released(key, event.id, relay: index, silent: false) }
                            continue
                        }
                    }
                }
                // A frame of the session's protocol that cannot be written
                // would leave the relay and the session apart: the
                // connection ends instead.
                if !lines[index].transmit(frame) { lines[index].drop(.stalled) }
            case .event(let event):
                delivered[index] += 1
                if inbox.push(.wrap(event, relay: index, live: caughtUp[index]), route: liveRoutes[index]) >= RelaySet.inboxHighWater {
                    pauseReading()
                }
            case .published(let eventID, let accepted, let reason):
                settle(eventID, accepted: accepted, reason: reason, relay: index)
            case .caughtUp:
                caughtUp[index] = true
            case .subscriptionEnded(let reason):
                // Without its subscription the connection delivers nothing.
                lines[index].drop(reason == .rateLimited ? .rateLimited : .subscriptionEnded)
            case .refused:
                break
            }
        }
    }

    private func pauseReading() {
        guard !readingPaused else { return }
        readingPaused = true
        counters.readingPauses += 1
        for line in lines { line.setReading(false) }
    }

    private func resumeReading() {
        guard readingPaused else { return }
        readingPaused = false
        for line in lines { line.setReading(true) }
    }

    // MARK: Publishes

    private static func key(of transmission: Transmission) -> String {
        transmission.rumor.id + ":" + transmission.recipient.hex
    }

    private func submit(_ transmission: Transmission, permission: PhonePermission?, handed: Taken? = nil) {
        guard running else {
            handed?(false)
            return
        }
        guard transmission.delivery == .durable else {
            var taken = false
            defer { handed?(taken) }
            guard let wrap = wrapped(transmission) else { return }
            for index in lines.indices where lines[index].isWritable {
                if hand(wrap, to: index, ticket: nil, recipient: transmission.recipient.hex, permission: permission) { taken = true }
            }
            if !taken { counters.ephemeralUnsent += 1 }
            return
        }
        let key = RelaySet.key(of: transmission)
        if tickets[key] != nil {
            // The link transmits the rumor again: one ticket, a new wrap.
            retire(key)
            counters.ticketsReplaced += 1
        }
        if order.count >= RelaySet.maximumTickets, let oldest = order.first {
            retire(oldest)
            counters.ticketsDropped += 1
        }
        tickets[key] = Ticket(transmission: transmission, permission: permission, handed: handed)
        order.append(key)
        attempt(key)
    }

    private func wrapped(_ transmission: Transmission) -> NostrEvent? {
        guard let wrap = try? GiftWrap.wrap(
            transmission.rumor, author: identity, recipient: transmission.recipient, delivery: transmission.delivery,
            now: clock.now().seconds, entropy: &entropy) else {
            counters.unwrappable += 1
            return nil
        }
        return wrap
    }

    /// Hands an event to one relay and gives the relay `publishTimeout`
    /// to answer it. False: the relay's session did not take it (its
    /// connection is down, or it keeps too many events already), or the
    /// owner has withdrawn its recipient or ended the set meanwhile.
    @discardableResult
    private func hand(_ event: NostrEvent, to index: Int, ticket: String?, recipient: String?,
                      permission: PhonePermission? = nil) -> Bool {
        if let seam = beforeHanding {
            beforeHanding = nil
            seam()
        }
        // The last look: withdrawn or ended while the event was made.
        guard stillWanted(recipient) else { return false }
        var outputs: [RelaySession.Output] = []
        if let permission {
            guard permission.handoff({ outputs = self.sessions[index].publish(event) }) else { return false }
        } else {
            outputs = sessions[index].publish(event)
        }
        guard !outputs.isEmpty else { return false }
        handedSerial += 1
        let serial = handedSerial
        let eventID = event.id
        handed[index][eventID]?.deadline.cancel()
        handed[index][eventID] = Handed(
            serial: serial,
            deadline: loop.scheduleTask(in: timing.publishTimeout) { [weak self] in self?.expired(eventID, index, serial) },
            ticket: ticket, recipient: recipient, permission: permission)
        peakKept[index] = max(peakKept[index], sessions[index].kept)
        perform(outputs, index)
        // `perform` looks at the permission too, and gives up what it stops.
        return handed[index][eventID]?.serial == serial
    }

    /// The relay is no longer expected to answer this event, and its
    /// session does not transmit it again (after authentication).
    private func withdraw(_ eventID: String, relay index: Int) {
        handed[index].removeValue(forKey: eventID)?.deadline.cancel()
        if sessions[index].abandon(eventID) { counters.withdrawnAtRelays += 1 }
    }

    /// A relay left an event unanswered for `publishTimeout`: the event is
    /// given up at that relay (its session keeps nothing of it), and the
    /// relay has been silent once more. This happens whether or not the
    /// event still belongs to a waiting publish: a relay that answers
    /// nothing while another one accepts everything is silent all the
    /// same, and must not be left with a session full of events nobody
    /// waits for. A relay that keeps a connection and answers nothing has
    /// its connection ended and made again.
    private func expired(_ eventID: String, _ index: Int, _ serial: Int) {
        settle()
        guard running, let entry = handed[index][eventID], entry.serial == serial else { return }
        handed[index][eventID] = nil
        sessions[index].abandon(eventID)
        counters.relayTimeouts += 1
        silences[index] += 1
        if let key = entry.ticket { released(key, eventID, relay: index, silent: true) }
        if silences[index] >= RelaySet.silentPublishes { lines[index].drop(.silent) }
    }

    /// A relay no longer holds a waiting publish's wrap (it refused it,
    /// it did not answer in time, it did not take it). When no relay holds
    /// it, the publish is made again after its delay.
    private func released(_ key: String, _ eventID: String, relay index: Int, silent: Bool) {
        guard var ticket = tickets[key], let held = ticket.awaiting[index], LinkText.same(held, eventID) else { return }
        ticket.awaiting[index] = nil
        tickets[key] = ticket
        guard ticket.awaiting.isEmpty else { return }
        if silent { counters.unanswered += 1 }
        reschedule(key)
    }

    /// Ends a ticket. `withdrawn` (cancelled, replaced, given way): no
    /// relay goes on with its wrap. A ticket that ends because a relay
    /// accepted its wrap leaves the other relays to answer theirs, each
    /// within its own time.
    private func retire(_ key: String, withdrawn: Bool = true) {
        if let ticket = tickets[key] {
            ticket.timer?.cancel()
            ticket.handed?(false)
            if withdrawn {
                for (index, wrapID) in ticket.awaiting { withdraw(wrapID, relay: index) }
            }
        }
        tickets[key] = nil
        order.removeAll { $0 == key }
        ready.removeAll { $0 == key }
    }

    /// The ticket wants to be published now. At most `maximumInFlight`
    /// publishes wait for their answer at a time: the others take their
    /// turn in the order they asked, so a burst of transmissions is
    /// wrapped and written a few at a time and each answer is read while
    /// its timeout still means something.
    private func attempt(_ key: String) {
        guard running, tickets[key] != nil else { return }
        if !ready.contains(key) { ready.append(key) }
        launchReady()
    }

    private var inFlight: Int {
        tickets.values.filter { !$0.awaiting.isEmpty }.count
    }

    /// Launches what is ready, **one ticket per turn of the loop**: making
    /// a wrap takes time, and between two of them the loop reads what the
    /// relays answered, so an answer is never kept waiting behind a burst
    /// of wraps until its timeout has passed.
    private func launchReady() {
        guard !launching, !ready.isEmpty, inFlight < RelaySet.maximumInFlight else { return }
        launching = true
        loop.execute {
            self.launching = false
            self.settle()
            guard self.running, !self.ready.isEmpty, self.inFlight < RelaySet.maximumInFlight else { return }
            self.launch(self.ready.removeFirst())
            self.launchReady()
        }
    }

    /// Makes a wrap of the ticket's rumor and hands it to every relay that
    /// can take it. With no such relay nothing is made: the ticket waits.
    private func launch(_ key: String) {
        guard running, var ticket = tickets[key], ticket.awaiting.isEmpty else { return }
        ticket.timer?.cancel()
        ticket.timer = nil
        let takers = lines.indices.filter { lines[$0].isWritable && sessions[$0].kept < RelaySession.maximumAwaiting }
        guard !takers.isEmpty else {
            // Nothing was tried: the delay does not grow for it. (A relay
            // that comes back launches the ticket at once anyway.)
            ticket.timer = loop.scheduleTask(in: delay(after: ticket.wraps + 1)) { [weak self] in
                self?.settle()
                self?.attempt(key)
            }
            let handed = ticket.handed
            ticket.handed = nil
            tickets[key] = ticket
            handed?(true)
            return
        }
        guard let wrap = wrapped(ticket.transmission) else {
            retire(key)
            return
        }
        ticket.wraps += 1
        if ticket.wraps > 1 { counters.republished += 1 }
        for index in takers { ticket.awaiting[index] = wrap.id }
        tickets[key] = ticket
        counters.peakInFlight = max(counters.peakInFlight, inFlight)
        // The ticket is in place before a frame leaves: an answer that
        // comes back at once finds it. Each relay has `publishTimeout`
        // to answer (`hand`); the publish is made again when none holds
        // its wrap any more.
        let recipient = ticket.transmission.recipient.hex
        var taken = false
        for index in takers {
            if hand(wrap, to: index, ticket: key, recipient: recipient, permission: ticket.permission) {
                taken = true
            } else {
                released(key, wrap.id, relay: index, silent: false)
            }
        }
        guard let handed = tickets[key]?.handed else { return }
        if taken {
            tickets[key]?.handed = nil
            handed(true)
        } else {
            retire(key)
        }
    }

    /// The wait before the wrap after the `wraps`-th one.
    private func delay(after wraps: Int) -> TimeAmount {
        let steps = timing.republishAfter
        return steps.isEmpty ? .seconds(5) : steps[min(max(wraps, 1) - 1, steps.count - 1)]
    }

    /// Nobody holds the ticket's wrap: it is made again after the delay.
    private func reschedule(_ key: String) {
        guard var ticket = tickets[key] else { return }
        ticket.timer?.cancel()
        for (index, wrapID) in ticket.awaiting { withdraw(wrapID, relay: index) }
        ticket.awaiting = [:]
        ticket.timer = loop.scheduleTask(in: delay(after: ticket.wraps)) { [weak self] in
            self?.settle()
            self?.attempt(key)
        }
        tickets[key] = ticket
        // Its place among the publishes that wait for an answer is free.
        launchReady()
    }

    /// A relay answered an event it was handed.
    private func settle(_ eventID: String, accepted: Bool, reason: RelayWire.Reason, relay index: Int) {
        silences[index] = 0
        let entry = handed[index].removeValue(forKey: eventID)
        entry?.deadline.cancel()
        if !accepted {
            counters.refused += 1
            if reason == .rateLimited { lines[index].drop(.rateLimited) }
        }
        guard let key = entry?.ticket, let held = tickets[key]?.awaiting[index], LinkText.same(held, eventID) else { return }
        if accepted {
            // `duplicate:` too: the relay holds the wrap.
            counters.published += 1
            noteAccepted(tickets[key]?.transmission.rumor.id, relay: index)
            retire(key, withdrawn: false)
            launchReady()
            return
        }
        released(key, eventID, relay: index, silent: false)
    }
}
