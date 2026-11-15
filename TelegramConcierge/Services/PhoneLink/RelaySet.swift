import BrigliaLink
import Foundation
import NIOCore

/// What a relay set hands its owner, in order. One consumer.
enum RelaySetEvent: Sendable {
    /// A gift wrap a relay delivered on our subscription. Not verified, not
    /// deduplicated: `LinkIntake` does both.
    case wrap(NostrEvent, relay: Int)
    /// The number of connected relays changed.
    case connectivity(up: Int)
}

/// The queue between the event loop and the owner of a link. The loop
/// pushes; one consumer takes with `next()`. It holds what was pushed until
/// it is taken: the relay set stops reading its sockets when too much
/// waits here, and reads again when the consumer has caught up.
final class RelayInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [RelaySetEvent] = []
    private var waiter: CheckedContinuation<RelaySetEvent?, Never>?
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
    func push(_ event: RelaySetEvent) -> Int {
        lock.lock()
        if finished {
            lock.unlock()
            return 0
        }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: event)
            return 0
        }
        items.append(event)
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
        case event(RelaySetEvent, left: Int)
        case finished
        case parked
    }

    /// Takes what waits, or parks the consumer's continuation.
    private func take(parking continuation: CheckedContinuation<RelaySetEvent?, Never>?) -> Taken {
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
/// the first, and whatever is dropped is transmitted again by the link.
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
        /// Ephemeral transmissions with no relay to take them.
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
        /// Launches so far (with or without a relay to take it): tells a
        /// timeout which launch it belongs to.
        var attempts = 0
        /// Wraps made of it so far.
        var wraps = 0
        /// Relay → the id of the wrap it was handed and has not answered.
        var awaiting: [Int: String] = [:]
        var timer: Scheduled<Void>?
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
    /// Publishes in a row that a relay left without an answer.
    private var silences: [Int] = []
    /// How many connections each relay has had (to tell them apart).
    private var connections: [Int] = []
    private var tickets: [String: Ticket] = [:]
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
            let line = RelayLine(endpoint: endpoint, loop: loop, timing: timing)
            line.whenUp = { [weak self] in self?.lineUp(index) }
            line.whenDown = { [weak self] _ in self?.lineDown(index) }
            line.whenText = { [weak self] bytes in self?.received(bytes, from: index) }
            lines.append(line)
            sessions.append(RelaySession(address: endpoint.text, subscription: RelaySet.subscription, filter: filter))
            caughtUp.append(false)
            silences.append(0)
            connections.append(0)
        }
        inbox.whenTaken = { [weak self] left in
            guard left <= RelaySet.inboxLowWater, let self else { return }
            self.loop.execute { self.resumeReading() }
        }
    }

    // MARK: From anywhere

    func start() {
        loop.execute {
            guard !self.running else { return }
            self.running = true
            for line in self.lines { line.start() }
        }
    }

    /// Ends every connection and the queue. What waited is gone.
    func stop() async {
        try? await loop.submit {
            self.running = false
            for line in self.lines { line.stop() }
            for key in self.order { self.tickets[key]?.timer?.cancel() }
            self.tickets = [:]
            self.order = []
            self.ready = []
            self.deletionTask?.cancel()
            self.deletionTask = nil
            self.deletions = []
        }.get()
        inbox.finish()
    }

    /// Wraps and publishes what a link wants transmitted.
    func transmit(_ transmission: Transmission) {
        loop.execute { self.submit(transmission) }
    }

    /// Nothing more is published to this key (it was unpaired).
    func cancel(recipient: LinkPublicKey) {
        loop.execute {
            for key in self.order where LinkText.same(self.tickets[key]?.transmission.recipient.hex ?? "", recipient.hex) {
                self.retire(key)
                self.counters.ticketsCancelled += 1
            }
            self.launchReady()
        }
    }

    /// Asks the relays to forget wraps this end has processed (NIP-09; plan
    /// §4.4). A request: nothing waits for it and nothing depends on it.
    /// The ids are collected for `deletionDelay` and leave as one event
    /// (at most 100 ids each): fewer events, and a relay that got the
    /// wrap a moment after another one has it by then. The owner also
    /// names a wrap again when a relay delivers it once more.
    func requestDeletion(of wrapIDs: [String]) {
        loop.execute {
            guard self.running else { return }
            for id in wrapIDs where !self.deletions.contains(id) { self.deletions.append(id) }
            if self.deletions.count > RelaySet.maximumDeletions { self.deletions.removeFirst(self.deletions.count - RelaySet.maximumDeletions) }
            guard !self.deletions.isEmpty, self.deletionTask == nil else { return }
            self.deletionTask = self.loop.scheduleTask(in: self.timing.deletionDelay) { [weak self] in self?.flushDeletions() }
        }
    }

    private func flushDeletions() {
        deletionTask = nil
        guard running else { return }
        while !deletions.isEmpty {
            let batch = Array(deletions.prefix(Deletion.maximumEvents))
            deletions.removeFirst(batch.count)
            guard let event = try? Deletion.request(
                eventIDs: batch, ofKind: GiftWrap.durableKind, secret: identity, now: clock.now().seconds, entropy: &entropy)
            else { continue }
            counters.deletionsRequested += 1
            for index in lines.indices where lines[index].isWritable { perform(sessions[index].publish(event), index) }
        }
    }

    func status() async -> Status {
        (try? await loop.submit { self.snapshot() }.get()) ?? Status(relays: [], counters: Counters(), waiting: 0, inboxPeak: 0)
    }

    /// The next thing the relays delivered; nil once the set was stopped.
    func next() async -> RelaySetEvent? {
        await inbox.next()
    }

    // MARK: On the loop

    private func snapshot() -> Status {
        Status(
            relays: lines.indices.map { index in
                RelayStatus(
                    address: lines[index].endpoint.text, up: lines[index].isUp, authenticated: sessions[index].isAuthenticated,
                    caughtUp: caughtUp[index], line: lines[index].health, session: sessions[index].health)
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
        caughtUp[index] = false
        silences[index] = 0
        connections[index] += 1
        watchSubscription(index, connections[index], seen: lines[index].health.framesIn)
        perform(sessions[index].connectionUp(), index)
        announce()
        // Whatever no relay holds goes out now, not when its timer says.
        for key in order where tickets[key]?.awaiting.isEmpty == true { attempt(key) }
    }

    /// A connection whose subscription is not served delivers nothing and
    /// looks alive. Until the relay has said "that was everything stored",
    /// the connection is looked at every `subscribeTimeout`: if not one
    /// frame arrived since the last look, it is made again. A relay that
    /// is still serving a long backlog is left to finish (ending it would
    /// make the relay start over, for ever), and so is one whose frames
    /// wait in the socket while reading is stopped for a slow consumer.
    private func watchSubscription(_ index: Int, _ connection: Int, seen: Int = -1) {
        loop.scheduleTask(in: timing.subscribeTimeout) { [weak self] in
            guard let self, self.running, self.connections[index] == connection, self.lines[index].isUp, !self.caughtUp[index] else { return }
            let frames = self.lines[index].health.framesIn
            if self.readingPaused || frames != seen {
                self.watchSubscription(index, connection, seen: self.readingPaused ? seen : frames)
            } else {
                self.lines[index].drop(.subscriptionEnded)
            }
        }
    }

    private func lineDown(_ index: Int) {
        sessions[index].connectionDown()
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
        guard running else { return }
        perform(sessions[index].received(bytes, secret: identity, now: clock.now(), entropy: &entropy), index)
    }

    private func perform(_ outputs: [RelaySession.Output], _ index: Int) {
        for output in outputs {
            switch output {
            case .transmit(let frame):
                // A frame of the session's protocol that cannot be written
                // would leave the relay and the session apart: the
                // connection ends instead.
                if !lines[index].transmit(frame) { lines[index].drop(.stalled) }
            case .event(let event):
                if inbox.push(.wrap(event, relay: index)) >= RelaySet.inboxHighWater { pauseReading() }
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

    private func submit(_ transmission: Transmission) {
        guard running else { return }
        guard transmission.delivery == .durable else {
            guard let wrap = wrapped(transmission) else { return }
            var handed = false
            for index in lines.indices where lines[index].isWritable {
                perform(sessions[index].publish(wrap), index)
                handed = true
            }
            if !handed { counters.ephemeralUnsent += 1 }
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
        tickets[key] = Ticket(transmission: transmission)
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

    private func retire(_ key: String) {
        tickets[key]?.timer?.cancel()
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
        ticket.attempts += 1
        let number = ticket.attempts
        let takers = lines.indices.filter { lines[$0].isWritable && sessions[$0].unanswered < RelaySession.maximumAwaiting }
        guard !takers.isEmpty else {
            // Nothing was tried: the delay does not grow for it. (A relay
            // that comes back launches the ticket at once anyway.)
            ticket.timer = loop.scheduleTask(in: delay(after: ticket.wraps + 1)) { [weak self] in self?.attempt(key) }
            tickets[key] = ticket
            return
        }
        guard let wrap = wrapped(ticket.transmission) else {
            retire(key)
            return
        }
        ticket.wraps += 1
        if ticket.wraps > 1 { counters.republished += 1 }
        for index in takers { ticket.awaiting[index] = wrap.id }
        ticket.timer = loop.scheduleTask(in: timing.publishTimeout) { [weak self] in self?.unanswered(key, number) }
        tickets[key] = ticket
        counters.peakInFlight = max(counters.peakInFlight, inFlight)
        // The ticket is in place before a frame leaves: an answer that
        // comes back at once finds it.
        for index in takers { perform(sessions[index].publish(wrap), index) }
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
        ticket.awaiting = [:]
        ticket.timer = loop.scheduleTask(in: delay(after: ticket.wraps)) { [weak self] in self?.attempt(key) }
        tickets[key] = ticket
        // Its place among the publishes that wait for an answer is free.
        launchReady()
    }

    private func unanswered(_ key: String, _ number: Int) {
        guard let ticket = tickets[key], ticket.attempts == number else { return }
        counters.unanswered += 1
        // A relay that keeps a connection and answers nothing would fill
        // the session's list of unanswered publishes and then be skipped
        // for ever: its connection is ended and made again instead.
        for index in ticket.awaiting.keys.sorted() {
            silences[index] += 1
            if silences[index] >= RelaySet.silentPublishes { lines[index].drop(.silent) }
        }
        reschedule(key)
    }

    private func settle(_ eventID: String, accepted: Bool, reason: RelayWire.Reason, relay index: Int) {
        silences[index] = 0
        if !accepted {
            counters.refused += 1
            if reason == .rateLimited { lines[index].drop(.rateLimited) }
        }
        guard let key = order.first(where: { tickets[$0]?.awaiting[index].map { LinkText.same($0, eventID) } == true }),
              var ticket = tickets[key] else { return }
        if accepted {
            // `duplicate:` too: the relay holds the wrap.
            counters.published += 1
            retire(key)
            launchReady()
            return
        }
        ticket.awaiting[index] = nil
        tickets[key] = ticket
        if ticket.awaiting.isEmpty { reschedule(key) }
    }
}
