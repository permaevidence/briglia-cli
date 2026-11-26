import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

/// An end that is only a key and a relay set: it publishes chat rumors and
/// records the wraps the relays hand it. For the checks of the set itself.
final class TransportPeer: @unchecked Sendable {
    struct Got: Sendable {
        let wrap: String
        let rumor: String
        let text: String
        let relay: Int
    }

    let secret: LinkSecretKey
    let set: RelaySet
    private let clock: PhoneLinkClock
    private let lock = NSLock()
    private var received: [Got] = []
    private var levels: [Int] = []
    private var holding = false
    private var ended = false
    private var pump: Task<Void, Never>?

    init(_ endpoints: [RelayEndpoint], _ loop: EventLoop, _ clock: PhoneLinkClock, timing: RelayTiming = TransportWorld.timing) {
        var entropy = SystemEntropy()
        secret = LinkSecretKey.generate(entropy: &entropy)
        self.clock = clock
        set = RelaySet(endpoints: endpoints, identity: secret, loop: loop, timing: timing, clock: clock)
    }

    var key: LinkPublicKey { secret.publicKey }
    var got: [Got] { lock.lock(); defer { lock.unlock() }; return received }
    var connectivity: [Int] { lock.lock(); defer { lock.unlock() }; return levels }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return ended }
    /// The texts of the distinct rumors received, in order of first arrival.
    var texts: [String] {
        var seen = Set<String>()
        return got.filter { seen.insert($0.rumor).inserted }.map { $0.text }
    }

    /// The consumer stops taking (true) or takes again.
    func hold(_ on: Bool) { lock.lock(); holding = on; lock.unlock() }
    private var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return holding }

    func start() {
        pump = Task {
            while true {
                while self.isHolding { try? await Task.sleep(nanoseconds: 5_000_000) }
                guard let event = await self.set.next() else { break }
                switch event {
                case .connectivity(let up):
                    self.lock.lock()
                    self.levels.append(up)
                    self.lock.unlock()
                case .wrap(let wrap, let relay, _):
                    guard let parcel = try? GiftWrap.unwrap(wrap, recipient: self.secret, now: self.clock.now().seconds, acceptSigner: { _ in true })
                    else { continue }
                    self.lock.lock()
                    self.received.append(Got(wrap: parcel.wrapID, rumor: parcel.rumor.id, text: parcel.rumor.content, relay: relay))
                    self.lock.unlock()
                }
            }
            self.lock.lock()
            self.ended = true
            self.lock.unlock()
        }
        set.start()
    }

    func transmission(_ text: String, to recipient: LinkPublicKey, stored: Bool = true) -> Transmission? {
        guard let rumor = try? DirectMessage.chat(text: text, from: key, to: recipient, createdAt: clock.now().seconds) else { return nil }
        return Transmission(recipient: recipient, rumor: rumor, delivery: stored ? .durable : .ephemeral)
    }

    func send(_ text: String, to recipient: LinkPublicKey, stored: Bool = true) {
        if let transmission = transmission(text, to: recipient, stored: stored) { set.transmit(transmission) }
    }

    func counters() async -> RelaySet.Counters { await set.status().counters }
    func waiting() async -> Int { await set.status().waiting }

    /// Every one of these peers has exactly `count` relays connected.
    static func connected(_ peers: [TransportPeer], _ count: Int) async -> Bool {
        for peer in peers where await peer.set.status().up != count { return false }
        return true
    }
}

extension PhoneTransportSelftest {
    static func publishChecks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        var servers: [FakeRelayServer] = []
        var endpoints: [RelayEndpoint] = []
        for _ in 0..<2 {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { continue }
            servers.append(server)
            endpoints.append(endpoint)
        }
        guard servers.count == 2 else {
            log.check("SETUP-PP0 two fake relay servers start", false)
            return
        }
        func down() async {
            for server in servers {
                await server.pauseListening()
                await server.dropConnections()
            }
        }
        func up() async {
            for server in servers { try? await server.resumeListening() }
        }
        func ids(_ index: Int) async -> [String] { await servers[index].currentStats().publishedIDs }
        let a = TransportPeer(endpoints, group.next(), clock)
        let b = TransportPeer(endpoints, group.next(), clock)
        a.start()
        b.start()
        let connected = await transportEventually { await TransportPeer.connected([a, b], 2) }

        a.send("one", to: b.key)
        let first = await transportEventually { b.got.count == 2 }
        var counters = await a.counters()
        let stored = [await servers[0].withRelay { $0.storedCount } ?? -1, await servers[1].withRelay { $0.storedCount } ?? -1]
        var waitingNow = await a.waiting()
        log.check("PP1 a stored transmission is wrapped once and handed to every connected relay; it counts as published when one answered OK",
                  connected && first && Set(b.got.map { $0.wrap }).count == 1 && Set(b.got.map { $0.relay }) == [0, 1] && b.texts == ["one"]
                    && counters.published == 1 && counters.republished == 0 && stored == [1, 1] && waitingNow == 0,
                  "\(b.got) \(counters) \(stored)")

        // No relay reachable: the publish waits, and goes out when one is.
        await down()
        _ = await transportEventually { await TransportPeer.connected([a, b], 0) }
        a.send("two", to: b.key)
        await transportPause(0.4)
        let waitingDown = await a.waiting()
        counters = await a.counters()
        let publishedDown = counters.published
        await up()
        let second = await transportEventually { b.texts == ["one", "two"] }
        counters = await a.counters()
        waitingNow = await a.waiting()
        log.check("PP2 with no relay reachable a publish waits; it goes out by itself when a relay is back",
                  waitingDown == 1 && publishedDown == 1 && second && counters.published == 2 && waitingNow == 0
                    && b.connectivity.contains(0), "\(waitingDown) \(counters) \(b.texts)")

        // The same with long delays between attempts: the relay's return
        // is what sends the publish, not a timer.
        var patient = TransportWorld.timing
        patient.republishAfter = [.seconds(120)]
        let slow = TransportPeer(endpoints, group.next(), clock, timing: patient)
        slow.start()
        _ = await transportEventually { await TransportPeer.connected([slow], 2) }
        await down()
        _ = await transportEventually { await TransportPeer.connected([slow, b], 0) }
        slow.send("kept for the relay's return", to: b.key)
        await transportPause(0.3)
        await up()
        let prompt = await transportEventually(8) { b.texts.last == "kept for the relay's return" }
        log.check("PP2b a publish that waits goes out as soon as a relay is back, however long its own delay is", prompt, "\(b.texts)")
        await slow.set.stop()

        // A relay that answers nothing: the publish is made again, as a new wrap.
        _ = await transportEventually { await TransportPeer.connected([a, b], 2) }
        var mark = [await ids(0).count, await ids(1).count]
        for server in servers { await server.setFaults { $0.silentAfter = 0 } }
        a.send("three", to: b.key)
        let unanswered = await transportEventually { await a.counters().unanswered >= 1 }
        for server in servers { await server.setFaults { $0.silentAfter = nil } }
        let third = await transportEventually { b.texts.suffix(2) == ["kept for the relay's return", "three"] }
        var made = Array(await ids(0).dropFirst(mark[0]))
        counters = await a.counters()
        let wrapOfThree = b.got.last?.wrap ?? ""
        log.check("PP3 a publish no relay answers is made again after the delay, each time as a new wrap of the same rumor",
                  unanswered && third && made.count >= 2 && Set(made).count == made.count && made.last == wrapOfThree
                    && counters.republished >= 1 && counters.published == 3, "\(made.count) wraps, \(counters)")

        // Refused by every relay: made again.
        _ = await transportEventually { await a.set.status().up == 2 }
        mark = [await ids(0).count, await ids(1).count]
        let refusedBefore = counters.refused
        let silentBefore = counters.unanswered
        for server in servers { await server.setFaults { $0.refuseNext = 1; $0.refuseMessage = "blocked: not today" } }
        a.send("four", to: b.key)
        let fourth = await transportEventually { b.texts.last == "four" }
        made = Array(await ids(0).dropFirst(mark[0]))
        counters = await a.counters()
        log.check("PP4 a publish every relay refuses is made again as a new wrap, after the delay, without waiting for a timeout",
                  fourth && counters.refused == refusedBefore + 2 && made.count == 2 && made[0] != made[1] && counters.published == 4
                    && counters.unanswered == silentBefore,
                  "\(made.count) \(counters)")

        // One relay says rate-limited: it is rested; the other one carries the publish.
        await servers[0].setFaults { $0.refuseNext = 1; $0.refuseMessage = "rate-limited: slow down" }
        a.send("five", to: b.key)
        let fifth = await transportEventually { b.texts.last == "five" }
        let rested = await transportEventually { await a.set.status().relays[0].line.rests == 1 }
        var status = await a.set.status()
        let restMilliseconds = TransportWorld.timing.restFor.nanoseconds / 1_000_000
        log.check("PP5 a relay that answers rate-limited is left alone for the rest time; the other relay carries the publish",
                  fifth && rested && status.relays[0].line.lastCause == .rateLimited && !status.relays[0].up
                    && (status.relays[0].line.waitingMilliseconds ?? 0) >= restMilliseconds && status.relays[1].up && status.counters.published == 5,
                  "\(status.relays[0].line) \(status.counters)")
        let rejoined = await transportEventually { await a.set.status().up == 2 }
        log.check("PP6 and it is connected again afterwards", rejoined)

        // The connections go while a publish waits for its answer.
        mark = [await ids(0).count, await ids(1).count]
        let unansweredBefore = await a.counters().unanswered
        for server in servers { await server.setFaults { $0.silentAfter = 0 } }
        a.send("six", to: b.key)
        _ = await transportEventually {
            let one = await ids(0).count, other = await ids(1).count
            return one > mark[0] && other > mark[1]
        }
        for server in servers { await server.setFaults { $0.silentAfter = nil } }
        for server in servers { await server.dropConnections() }
        let sixth = await transportEventually { b.texts.last == "six" }
        // The first wrap went to both relays; the second to whichever
        // relay was back first (one acceptance is enough).
        made = Array(await ids(0).dropFirst(mark[0])) + Array(await ids(1).dropFirst(mark[1]))
        counters = await a.counters()
        log.check("PP7 a publish whose connections went before any answer is made again when a relay is back, without waiting for a timeout",
                  sixth && Set(made).count == 2 && made.count >= 3 && counters.unanswered == unansweredBefore && counters.published == 6,
                  "\(made.count) \(Set(made).count) \(counters)")

        // The same rumor twice: one ticket. Too many: the oldest give way.
        await down()
        _ = await transportEventually { await a.set.status().up == 0 }
        let replacedBefore = await a.counters().ticketsReplaced
        if let again = a.transmission("seven", to: b.key) {
            a.set.transmit(again)
            a.set.transmit(again)
        }
        await transportPause(0.1)
        counters = await a.counters()
        waitingNow = await a.waiting()
        log.check("PP8 the same rumor transmitted again replaces its ticket: one waits", waitingNow == 1
                    && counters.ticketsReplaced == replacedBefore + 1, "\(counters)")
        for index in 0..<300 { a.send("bulk-\(index)", to: b.key) }
        _ = await transportEventually { await a.counters().ticketsDropped == 45 }
        counters = await a.counters()
        let heldTickets = await a.waiting()
        log.check("PP9 at most 256 publishes wait; the oldest give way and are counted",
                  heldTickets == RelaySet.maximumTickets && counters.ticketsDropped == 45, "\(heldTickets) \(counters)")
        a.send("gone", to: b.key, stored: false)
        await transportPause(0.1)
        counters = await a.counters()
        waitingNow = await a.waiting()
        log.check("PP10 an ephemeral transmission with no relay to take it is dropped and counted, not kept",
                  counters.ephemeralUnsent == 1 && waitingNow == RelaySet.maximumTickets)
        var entropy = SystemEntropy()
        let stranger = LinkSecretKey.generate(entropy: &entropy).publicKey
        a.send("for another", to: stranger)
        a.set.cancel(recipient: b.key)
        await transportPause(0.1)
        counters = await a.counters()
        waitingNow = await a.waiting()
        // The publish for the other key took the place of one more of b's.
        log.check("PP11 withdrawing a recipient removes its waiting publishes and nobody else's",
                  waitingNow == 1 && counters.ticketsCancelled == RelaySet.maximumTickets - 1 && counters.ticketsDropped == 46,
                  "\(waitingNow) \(counters)")
        let publishedBefore = counters.published
        await up()
        let flushed = await transportEventually {
            let status = await a.set.status()
            return status.counters.published == publishedBefore + 1 && status.waiting == 0
        }
        await transportPause(0.3)
        log.check("PP12 what was withdrawn, dropped or ephemeral never goes out later; what waited does",
                  flushed && b.texts.last == "six" && !b.texts.contains("gone") && !b.texts.contains("seven"), "\(b.texts.suffix(3))")

        // Ephemeral with relays: handed over once, stored nowhere.
        _ = await transportEventually { await TransportPeer.connected([a, b], 2) }
        let storedBefore = [await servers[0].withRelay { $0.storedCount } ?? -1, await servers[1].withRelay { $0.storedCount } ?? -1]
        a.send("nine", to: b.key, stored: false)
        let ninth = await transportEventually { b.texts.last == "nine" }
        await transportPause(0.2)
        let storedAfter = [await servers[0].withRelay { $0.storedCount } ?? -1, await servers[1].withRelay { $0.storedCount } ?? -1]
        waitingNow = await a.waiting()
        log.check("PP13 an ephemeral transmission is handed to the connected relays once and kept by nobody",
                  ninth && storedAfter == storedBefore && waitingNow == 0 && b.got.filter { $0.text == "nine" }.count == 2)

        // A relay that keeps the connection and answers no publish.
        await servers[1].pauseListening()
        await servers[1].dropConnections()
        _ = await transportEventually { await a.set.status().up == 1 }
        let connectsBefore = await a.set.status().relays[0].line.connects
        await servers[0].setFaults { $0.silentAfter = 0 }
        a.send("ten", to: b.key)
        let silent = await transportEventually(40) { await a.set.status().relays[0].line.lastCause == .silent }
        await servers[0].setFaults { $0.silentAfter = nil }
        let tenth = await transportEventually { b.texts.last == "ten" }
        status = await a.set.status()
        log.check("PP14 a relay that leaves three publishes in a row unanswered has its connection made again",
                  silent && tenth && status.relays[0].line.connects > connectsBefore, "\(status.relays[0].line)")
        try? await servers[1].resumeListening()
        _ = await transportEventually { await TransportPeer.connected([a, b], 2) }

        // NIP-42.
        for server in servers {
            _ = await server.withRelay { $0.faults.requireAuth = true }
            await server.dropConnections()
        }
        let authenticated = await transportEventually {
            let one = await a.set.status()
            let other = await b.set.status()
            return one.relays.allSatisfy { $0.up && $0.authenticated } && other.relays.allSatisfy { $0.up && $0.authenticated && $0.caughtUp }
        }
        a.send("twelve", to: b.key)
        let twelfth = await transportEventually { b.texts.last == "twelve" }
        let authA = await a.set.status().relays.map { "\($0.up)/\($0.authenticated)/\($0.caughtUp)/\(String(describing: $0.line.lastCause))/\($0.line.connects)" }
        let authB = await b.set.status().relays.map { "\($0.up)/\($0.authenticated)/\($0.caughtUp)/\(String(describing: $0.line.lastCause))/\($0.line.connects)" }
        log.check("PP15 a relay that demands NIP-42 gets the answer; the subscription and the publish are served after it",
                  authenticated && twelfth, "\(authA) \(authB)")
        for server in servers { _ = await server.withRelay { $0.faults.requireAuth = false } }

        // The relay ends our subscription.
        let subscriptionConnects = await b.set.status().relays.map { $0.line.connects }
        for server in servers { await server.inject(.text(#"["CLOSED","bl","error: shutting down"]"#)) }
        let resubscribed = await transportEventually {
            let now = await b.set.status()
            return zip(now.relays, subscriptionConnects).allSatisfy { $0.up && $0.line.connects == $1 + 1 && $0.line.lastCause == .subscriptionEnded }
        }
        _ = await transportEventually { await a.set.status().up == 2 }
        a.send("thirteen", to: b.key)
        let thirteenth = await transportEventually { b.texts.last == "thirteen" }
        log.check("PP16 a subscription the relay ended is asked again on a new connection", resubscribed && thirteenth)

        // A relay that takes the subscription request and never serves it.
        let failuresBefore = await b.set.status().relays[0].line.failures
        await servers[0].setFaults { $0.deafToRequests = true }
        await servers[0].dropConnections()
        // One failure is the dropped connection; the next ones are
        // connections that were never served.
        let unserved = await transportEventually {
            let relay = await b.set.status().relays[0]
            return relay.line.lastCause == .subscriptionEnded && relay.line.failures >= failuresBefore + 2
        }
        await servers[0].setFaults { $0.deafToRequests = false }
        let served = await transportEventually {
            let one = await a.set.status()
            let other = await b.set.status()
            return one.relays.allSatisfy { $0.up && $0.caughtUp } && other.relays.allSatisfy { $0.up && $0.caughtUp }
        }
        log.check("PP16b a connection whose subscription is not served in time is made again, until it is", unserved && served)

        // A relay that serves a long backlog slowly is left to finish.
        let late = TransportPeer(endpoints, group.next(), clock)
        for index in 0..<30 { a.send("backlog-\(index)", to: late.key) }
        _ = await transportEventually { await a.waiting() == 0 }
        for server in servers { await server.setFaults { $0.dripMilliseconds = 100 } }
        late.start()
        // About three seconds per relay: more than two looks at the subscription.
        let backlog = await transportEventually(40) {
            let status = await late.set.status()
            return late.got.count == 60 && status.relays.allSatisfy { $0.up && $0.caughtUp }
        }
        let lateStatus = await late.set.status()
        for server in servers { await server.setFaults { $0.dripMilliseconds = nil } }
        log.check("PP16c a subscription that is still being served, slowly, is not ended: the backlog arrives once per relay, on the first connection",
                  backlog && late.texts.count == 30 && lateStatus.relays.allSatisfy { $0.line.failures == 0 && $0.line.connects == 1 },
                  "\(late.got.count) \(lateStatus.relays.map { $0.line.failures })")
        await late.set.stop()

        // Deletion.
        func storedFor(_ key: LinkPublicKey) async -> Int {
            var total = 0
            for server in servers {
                total += await server.withRelay { relay in
                    relay.storedEvents.filter { event in event.kind == GiftWrap.durableKind && event.tags.contains { $0.count > 1 && $0[0] == "p" && $0[1] == key.hex } }.count
                } ?? 0
            }
            return total
        }
        let heldForB = await storedFor(b.key)
        b.set.requestDeletion(of: Array(Set(b.got.map { $0.wrap })).sorted())
        let deleted = await transportEventually { await storedFor(b.key) == 0 }
        let heldForStranger = await storedFor(stranger)
        let deletions = await b.counters().deletionsRequested
        log.check("PP17 a recipient's deletion request removes its processed wraps from the relays, and only its own",
                  heldForB > 0 && deleted && heldForStranger >= 1 && deletions == 1, "\(heldForB) \(heldForStranger) \(deletions)")

        // Stop.
        await a.set.stop()
        let ended = await transportEventually { a.finished }
        a.send("after the end", to: b.key)
        await transportPause(0.3)
        status = await a.set.status()
        log.check("PP18 a stopped set ends its consumer, holds no connection and publishes nothing",
                  ended && status.up == 0 && status.waiting == 0 && !b.texts.contains("after the end"))
        await b.set.stop()
        for server in servers { await server.stop() }
    }

    static func flowChecks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        var servers: [FakeRelayServer] = []
        var endpoints: [RelayEndpoint] = []
        for _ in 0..<2 {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { continue }
            servers.append(server)
            endpoints.append(endpoint)
        }
        guard servers.count == 2 else {
            log.check("SETUP-PF0 two fake relay servers start", false)
            return
        }
        let a = TransportPeer(endpoints, group.next(), clock)
        let b = TransportPeer(endpoints, group.next(), clock)
        a.start()
        _ = await transportEventually { await a.set.status().up == 2 }

        // Many publishes at once, and relays that answer none: only so
        // many wait for an answer at a time; the others have not been
        // wrapped or written yet.
        for server in servers { await server.setFaults { $0.silentAfter = 0 } }
        var entropy = SystemEntropy()
        let nobody = LinkSecretKey.generate(entropy: &entropy).publicKey
        for index in 0..<40 { a.send("burst-\(index)", to: nobody) }
        let windowFull = await transportEventually { await a.counters().peakInFlight == RelaySet.maximumInFlight }
        await transportPause(0.3)
        let sent = [await servers[0].currentStats().publishedIDs.count, await servers[1].currentStats().publishedIDs.count]
        for server in servers { await server.setFaults { $0.silentAfter = nil } }
        let drained = await transportEventually(60) {
            let status = await a.set.status()
            return status.waiting == 0 && status.counters.published == 40
        }
        let peak = await a.counters().peakInFlight
        log.check("PF0 however many publishes are ready, at most 16 wait for their answer at a time; the others take their turn, and all go out",
                  windowFull && peak == RelaySet.maximumInFlight && sent.allSatisfy { $0 <= RelaySet.maximumInFlight } && drained,
                  "peak \(peak), sent while silent \(sent)")
        _ = await transportEventually { await a.set.status().up == 2 }

        // 400 wraps wait on each relay for an end whose consumer is slow.
        let count = 400
        for index in 0..<count {
            a.send("flow-\(index)", to: b.key)
            // Not more at once than the set holds.
            if index % 100 == 99 { _ = await transportEventually { await a.waiting() == 0 } }
        }
        // (The 40 of the burst are stored too, for a key nobody listens on.)
        let allStored = await transportEventually(60) {
            let one = await servers[0].withRelay { $0.storedCount }, other = await servers[1].withRelay { $0.storedCount }
            return (one ?? 0) >= count && (other ?? 0) >= count
        }
        b.hold(true)
        b.start()
        let paused = await transportEventually { await b.set.status().counters.readingPauses >= 1 }
        await transportPause(1.0)
        let heldStatus = await b.set.status()
        let takenWhileHeld = b.got.count
        // What can wait: the high-water mark, plus what one read of each
        // socket (RelayLine.readBytes) still brought after reading stopped.
        let bound = RelaySet.inboxHighWater + 2 * (RelayLine.readBytes / 600)
        log.check("PF1 with a consumer that does not take, reading stops: what waits is bounded, far below what the relays hold",
                  allStored && paused && takenWhileHeld <= 1 && heldStatus.inboxPeak >= RelaySet.inboxHighWater && heldStatus.inboxPeak <= bound
                    && heldStatus.relays.allSatisfy { $0.up }, "peak \(heldStatus.inboxPeak) bound \(bound) taken \(takenWhileHeld)")
        b.hold(false)
        let everything = await transportEventually(60) { b.texts.count == count && b.got.count == 2 * count }
        let finalStatus = await b.set.status()
        let perRelay = (0..<2).map { relay in b.got.filter { $0.relay == relay }.map { $0.text } }
        let expected = (0..<count).map { "flow-\($0)" }
        log.check("PF2 when the consumer takes again everything arrives: nothing lost, each relay's wraps in the relay's order, no connection lost",
                  everything && perRelay[0] == expected && perRelay[1] == expected && finalStatus.inboxPeak <= bound
                    && finalStatus.relays.allSatisfy { $0.line.failures == 0 }, "\(b.texts.count) \(b.got.count) peak \(finalStatus.inboxPeak)")

        // One relay stops reading: the other one carries the publishes.
        await servers[0].setFaults { $0.stopReading = true }
        _ = await transportEventually { await a.set.status().waiting == 0 }
        let publishedBefore = await a.counters().published
        let otherBefore = await a.set.status().relays[1].line.failures
        let large = String(repeating: "L", count: 4_000)
        for index in 0..<60 { a.send("large-\(index) " + large, to: b.key) }
        let carried = await transportEventually(90) { await a.counters().published == publishedBefore + 60 }
        let aStatus = await a.set.status()
        let arrived = await transportEventually(60) { b.texts.filter { $0.hasPrefix("large-") }.count == 60 }
        log.check("PF3 a relay that stops reading does not hold the publishes up: the other relay accepts them all and keeps its connection",
                  carried && arrived && aStatus.waiting == 0 && aStatus.relays[1].line.failures == otherBefore,
                  "\(carried) \(arrived) \(aStatus.counters) \(aStatus.relays[1].line)")
        await servers[0].setFaults { $0.stopReading = false }
        await a.set.stop()
        await b.set.stop()
        for server in servers { await server.stop() }
    }

    static func tlsChecks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        let roots = Array(PhoneTransportTLSFixtures.authority.utf8)
        let name = "wss://" + PhoneTransportTLSFixtures.serverName
        func server(_ certificate: String, _ key: String) async -> (server: FakeRelayServer, port: Int)? {
            guard let server = try? FakeRelayServer(
                loop: group.next(), clock: clock, tls: (Array(certificate.utf8), Array(key.utf8)), advertised: name),
                  let port = try? await server.start() else { return nil }
            return (server, port)
        }
        /// Tries for a while. Returns (came up, the cause of the failures).
        func attempt(_ endpoint: RelayEndpoint?) async -> (up: Bool, cause: RelayLine.Cause?, failures: Int) {
            guard let endpoint else { return (false, nil, -1) }
            let probe = TransportLineProbe(endpoint, group.next())
            probe.start()
            _ = await transportEventually(8) { await probe.health().failures >= 2 || probe.ups >= 1 }
            var exchanged = false
            if probe.ups >= 1 {
                _ = await probe.transmit(request)
                exchanged = await transportEventually { probe.texts.contains(#"["EOSE","bl"]"#) }
            }
            let health = await probe.health()
            await probe.stop()
            return (exchanged, health.lastCause, health.failures)
        }
        guard let good = await server(PhoneTransportTLSFixtures.goodCertificate, PhoneTransportTLSFixtures.goodKey),
              let other = await server(PhoneTransportTLSFixtures.otherNameCertificate, PhoneTransportTLSFixtures.otherNameKey),
              let expired = await server(PhoneTransportTLSFixtures.expiredCertificate, PhoneTransportTLSFixtures.expiredKey),
              let plain = try? FakeRelayServer(loop: group.next(), clock: clock), let plainPort = try? await plain.start() else {
            log.check("SETUP-PL0 the TLS servers start", false)
            return
        }
        var result = await attempt(try? RelayEndpoint(testing: name, dialPort: good.port, roots: roots))
        log.check("PL1 wss with a certificate for the name, from a trusted authority: handshake, upgrade and frames work",
                  result.up && result.failures == 0, "\(result)")
        result = await attempt(try? RelayEndpoint(testing: name, dialPort: other.port, roots: roots))
        log.check("PL2 a certificate from the same authority for another name is refused: host-name verification is on",
                  !result.up && result.cause == .tls && result.failures >= 2, "\(result)")
        result = await attempt(try? RelayEndpoint(testing: "wss://elsewhere.briglia.test", dialPort: good.port, roots: roots))
        log.check("PL3 the good certificate is refused when the address names another host", !result.up && result.cause == .tls, "\(result)")
        result = await attempt(try? RelayEndpoint(testing: name, dialPort: expired.port, roots: roots))
        log.check("PL4 an expired certificate is refused", !result.up && result.cause == .tls && result.failures >= 2, "\(result)")
        result = await attempt(try? RelayEndpoint(testing: name, dialPort: good.port, roots: nil))
        log.check("PL5 with the system trust store (the production setting) a certificate of an unknown authority is refused",
                  !result.up && result.cause == .tls && result.failures >= 2, "\(result)")
        result = await attempt(try? RelayEndpoint(testing: name, dialPort: plainPort, roots: roots))
        log.check("PL6 a wss address whose peer does not speak TLS is never up", !result.up && result.failures >= 2, "\(result)")
        result = await attempt(try? RelayEndpoint(loopback: "ws://127.0.0.1:\(good.port)"))
        log.check("PL7 a ws connection to a TLS server is never up", !result.up && result.failures >= 2, "\(result)")
        let stats = await good.server.currentStats()
        log.check("PL8 only the verified connection reached the relay behind the TLS server", stats.connections == 1, "\(stats)")
        for server in [good.server, other.server, expired.server, plain] { await server.stop() }
    }
}
