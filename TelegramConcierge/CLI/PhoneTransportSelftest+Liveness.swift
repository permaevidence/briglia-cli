import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Groups `publish-liveness` and `publish-withdrawal` (stage S4, corrections
// after the first review, findings R3 and R4): every event a relay was
// handed has its own bounded life at that relay, whatever became of the
// publish it was made for; and a publish that ended without being accepted
// (cancelled, replaced, too late) is given up at every relay's session, so
// that the session's retry after NIP-42 authentication cannot transmit it.

extension PhoneTransportSelftest {
    static func relayServers(_ count: Int, _ group: MultiThreadedEventLoopGroup, _ clock: PhoneLinkClock) async -> (servers: [FakeRelayServer], endpoints: [RelayEndpoint]) {
        var servers: [FakeRelayServer] = []
        var endpoints: [RelayEndpoint] = []
        for _ in 0..<count {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { continue }
            servers.append(server)
            endpoints.append(endpoint)
        }
        return (servers, endpoints)
    }

    static func publishLiveness(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        let (servers, endpoints) = await relayServers(2, group, clock)
        guard servers.count == 2 else {
            log.check("SETUP-PP19 two fake relay servers start", false)
            return
        }
        var quick = TransportWorld.timing
        quick.publishTimeout = .milliseconds(700)
        let a = TransportPeer(endpoints, group.next(), clock, timing: quick)
        let b = TransportPeer(endpoints, group.next(), clock, timing: quick)
        a.start()
        b.start()
        _ = await transportEventually { await TransportPeer.connected([a, b], 2) }

        // Progress of a subscription is what the subscription delivers:
        // a relay that never serves it and sends notices is not kept.
        let watcher = TransportPeer([endpoints[1]], group.next(), clock)
        await servers[1].setFaults { $0.deafToRequests = true }
        watcher.start()
        _ = await transportEventually { await watcher.set.status().up == 1 }
        var noticed = false
        for _ in 0..<60 {
            await servers[1].inject(.text(#"["NOTICE","still here"]"#))
            await transportPause(0.1)
            let relay = await watcher.set.status().relays[0]
            if relay.line.lastCause == .subscriptionEnded && relay.line.failures >= 2 { noticed = true; break }
        }
        await servers[1].setFaults { $0.deafToRequests = false }
        let servedThen = await transportEventually {
            let relay = await watcher.set.status().relays[0]
            return relay.up && relay.caughtUp
        }
        log.check("PP18b a relay that never serves the subscription and keeps sending notices is not taken for one that is serving it: its connection is made again",
                  noticed && servedThen, "noticed \(noticed) served \(servedThen)")
        await watcher.set.stop()
        await servers[1].dropConnections()
        _ = await transportEventually { await TransportPeer.connected([a, b], 2) }

        // Relay 1 answers no stored wrap; relay 0 accepts each at once.
        // An ephemeral transmission between the rounds, which relay 1
        // does answer, keeps it from being silent three times in a row:
        // what is seen is the giving up at the deadline, nothing else.
        await servers[1].setFaults { $0.silentAfter = 0 }
        let connectsBefore = await a.set.status().relays[1].line.connects
        var released = true
        for round in 0..<4 {
            a.send("round-\(round)-first", to: b.key)
            a.send("round-\(round)-second", to: b.key)
            let done = await transportEventually(8) {
                let status = await a.set.status()
                return status.counters.published == 2 * (round + 1) && status.counters.relayTimeouts == 2 * (round + 1)
                    && status.relays[1].kept == 0 && status.relays[1].handed == 0
            }
            a.send("between-\(round)", to: b.key, stored: false)
            let answered = await transportEventually(8) {
                let status = await a.set.status()
                return status.relays[0].handed == 0 && status.relays[1].handed == 0
            }
            if !done || !answered { released = false }
        }
        var status = await a.set.status()
        log.check("PP19 a wrap one relay leaves unanswered while the other accepted it is given up there when its time is over: the silent relay's session keeps nothing, on the same connection",
                  released && status.relays[1].line.connects == connectsBefore && status.relays[1].up && status.relays[1].kept == 0
                    && status.counters.published == 8 && status.counters.unanswered == 0 && status.waiting == 0,
                  "released \(released), \(status.relays[1].line.connects) vs \(connectsBefore), kept \(status.relays[1].kept), \(status.counters)")

        // The good relay is lost, the other one answers again: the next
        // publish goes to it at once, with no new connection.
        await servers[0].pauseListening()
        await servers[0].dropConnections()
        _ = await transportEventually { await TransportPeer.connected([a, b], 1) }
        await servers[1].setFaults { $0.silentAfter = nil }
        a.send("after the good relay was lost", to: b.key)
        let carried = await transportEventually(8) {
            let published = await a.counters().published
            return published == 9 && b.texts.last == "after the good relay was lost"
        }
        status = await a.set.status()
        log.check("PP20 and when the other relay is lost, the next publish goes to the one that was silent, on the connection it had",
                  carried && status.relays[1].line.connects == connectsBefore && status.waiting == 0, "\(status.counters) \(status.relays[1].line)")
        try? await servers[0].resumeListening()
        _ = await transportEventually { await TransportPeer.connected([a, b], 2) }

        // A relay that answers no publish at all while the other accepts
        // everything: 300 publishes, more than a session holds.
        await servers[1].setFaults { $0.silentToPublishes = true }
        let silentBefore = await a.set.status().relays[1].line.connects
        var entropy = SystemEntropy()
        let nobody = LinkSecretKey.generate(entropy: &entropy).publicKey
        for index in 0..<300 {
            a.send("bulk-\(index)", to: nobody)
            if index % 50 == 49 { _ = await transportEventually { await a.waiting() == 0 } }
        }
        let all = await transportEventually(60) {
            let status = await a.set.status()
            return status.counters.published == 309 && status.waiting == 0
        }
        let remade = await transportEventually(20) {
            let relay = await a.set.status().relays[1]
            return relay.line.connects > silentBefore && relay.line.failures >= 1
        }
        let emptied = await transportEventually(20) { await a.set.status().relays[1].handed == 0 }
        status = await a.set.status()
        let causes = status.relays[1].line.lastCause
        log.check("PP21 a relay that answers no publish while the other accepts them all is silent all the same: after three in a row its connection is made again, and its session never holds more than it may",
                  all && remade && emptied && causes == .silent && status.relays[1].peakKept <= RelaySession.maximumAwaiting
                    && status.relays[1].kept == 0,
                  "all \(all) remade \(remade) cause \(String(describing: causes)) peak \(status.relays[1].peakKept) kept \(status.relays[1].kept) \(status.counters)")
        await servers[0].pauseListening()
        await servers[0].dropConnections()
        await servers[1].setFaults { $0.silentToPublishes = false }
        a.send("through the relay that was silent", to: b.key)
        let through = await transportEventually(20) { b.texts.last == "through the relay that was silent" }
        status = await a.set.status()
        log.check("PP22 and after 300 publishes it never answered, it takes the next one when the other relay is lost",
                  through && status.counters.published == 310 && status.waiting == 0, "\(status.counters)")

        // Ephemeral transmissions and deletion requests are events a
        // relay was handed, like any other. (Relay 1 only.)
        _ = await transportEventually { await a.set.status().relays[1].up }
        await servers[1].setFaults { $0.silentToPublishes = true }
        var before = await a.set.status()
        for index in 0..<3 { a.send("ephemeral-\(index)", to: b.key, stored: false) }
        let ephemeral = await transportEventually(20) {
            let now = await a.set.status()
            return now.counters.relayTimeouts == before.counters.relayTimeouts + 3 && now.relays[1].line.connects > before.relays[1].line.connects
        }
        status = await a.set.status()
        log.check("PP23 ephemeral transmissions a relay leaves unanswered are given up when their time is over and count as its silence",
                  ephemeral && status.relays[1].line.lastCause == .silent && status.relays[1].kept == 0, "\(status.counters) \(status.relays[1].line)")
        _ = await transportEventually { await a.set.status().relays[1].up }
        before = await a.set.status()
        let ids = Array(await servers[1].currentStats().publishedIDs.suffix(3))
        for (index, id) in ids.enumerated() {
            a.set.requestDeletion(of: [id])
            _ = await transportEventually(8) { await a.counters().deletionsRequested == before.counters.deletionsRequested + index + 1 }
        }
        let deletions = await transportEventually(20) {
            let now = await a.set.status()
            return now.counters.relayTimeouts == before.counters.relayTimeouts + 3 && now.relays[1].line.connects > before.relays[1].line.connects
        }
        status = await a.set.status()
        log.check("PP24 and so are deletion requests", ids.count == 3 && deletions && status.relays[1].line.lastCause == .silent && status.relays[1].kept == 0,
                  "\(ids.count) \(status.counters) \(status.relays[1].line)")
        await a.set.stop()
        await b.set.stop()
        for server in servers { await server.stop() }
    }

    static func publishWithdrawal(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        let (servers, endpoints) = await relayServers(1, group, clock)
        guard let server = servers.first else {
            log.check("SETUP-PP25 a fake relay server starts", false)
            return
        }
        // Long times: nothing here ends because a relay took too long.
        var patient = TransportWorld.timing
        patient.publishTimeout = .seconds(60)
        patient.subscribeTimeout = .seconds(60)
        _ = await server.withRelay { $0.faults.requireAuth = true }
        await server.setFaults { $0.holdAuth = true }
        let a = TransportPeer(endpoints, group.next(), clock, timing: patient)
        let b = TransportPeer(endpoints, group.next(), clock, timing: patient)
        a.start()
        b.start()
        func ids() async -> [String] { await server.currentStats().publishedIDs }
        func times(_ id: String) async -> Int { await ids().filter { $0 == id }.count }
        /// The relay refused what `a` handed it (for authentication) and
        /// `a`'s session keeps `count` events for later.
        func waitingForAuth(_ count: Int) async -> Bool {
            await transportEventually(8) {
                let relay = await a.set.status().relays[0]
                return relay.kept == count && relay.unanswered == 0
            }
        }
        let challenged = await transportEventually {
            let held = await server.heldAuthCount()
            return held == 2
        }

        // Cancelled while the relay has not answered the authentication.
        var mark = await ids().count
        a.send("cancelled while authentication was pending", to: b.key)
        let refused = await waitingForAuth(1)
        let cancelledWrap = await ids().dropFirst(mark).first ?? ""
        a.set.cancel(recipient: b.key)
        let withdrawn = await transportEventually(8) {
            let status = await a.set.status()
            return status.counters.ticketsCancelled == 1 && status.waiting == 0 && status.relays[0].kept == 0
        }
        a.send("the farewell", to: b.key)
        let farewellKept = await waitingForAuth(1)
        await server.setFaults { $0.holdAuth = false }
        await server.releaseAuth()
        let farewell = await transportEventually(8) { b.texts == ["the farewell"] }
        await transportPause(0.4)
        var status = await a.set.status()
        let cancelledTimes = await times(cancelledWrap)
        let served = await b.set.status().relays[0]
        log.check("PP25 a publish refused for authentication and then withdrawn is not transmitted when authentication succeeds; what is transmitted after the withdrawal is, and the subscription is served",
                  challenged && refused && withdrawn && farewellKept && farewell && cancelledWrap.count == 64 && cancelledTimes == 1
                    && !b.texts.contains("cancelled while authentication was pending") && status.relays[0].authenticated && served.caughtUp
                    && status.counters.withdrawnAtRelays == 1 && status.counters.published == 1,
                  "refused \(refused) withdrawn \(withdrawn) farewell \(farewell) times \(cancelledTimes) \(b.texts) \(status.counters)")

        // The same rumor transmitted again while its first wrap waits for
        // authentication: the first wrap is given up.
        await server.setFaults { $0.holdAuth = true }
        await server.dropConnections()
        _ = await transportEventually {
            let held = await server.heldAuthCount()
            let up = await TransportPeer.connected([a, b], 1)
            return held == 2 && up
        }
        mark = await ids().count
        var replaced = false
        if let again = a.transmission("transmitted twice", to: b.key) {
            a.set.transmit(again)
            let first = await waitingForAuth(1)
            a.set.transmit(again)
            let second = await transportEventually(8) {
                let count = await ids().count
                return count == mark + 2
            }
            let one = await waitingForAuth(1)
            replaced = first && second && one
        }
        await server.setFaults { $0.holdAuth = false }
        await server.releaseAuth()
        let twice = await transportEventually(8) { b.texts.last == "transmitted twice" }
        await transportPause(0.4)
        let made = Array(await ids().dropFirst(mark))
        let firstTimes = await times(made.first ?? "")
        let secondTimes = await times(made.count > 1 ? made[1] : "")
        log.check("PP26 a wrap whose publish was replaced while it waited for authentication is not transmitted afterwards: only the new wrap is",
                  replaced && twice && firstTimes == 1 && secondTimes == 2 && b.got.filter { $0.text == "transmitted twice" }.count == 1,
                  "replaced \(replaced) first \(firstTimes) second \(secondTimes) got \(b.got.filter { $0.text == "transmitted twice" }.count)")

        // What a relay holds outside a waiting publish (an ephemeral
        // transmission) is withdrawn with its recipient too.
        await server.setFaults { $0.holdAuth = true }
        await server.dropConnections()
        _ = await transportEventually {
            let held = await server.heldAuthCount()
            let up = await TransportPeer.connected([a, b], 1)
            return held == 2 && up
        }
        a.send("ephemeral, then its recipient was withdrawn", to: b.key, stored: false)
        let keptEphemeral = await waitingForAuth(1)
        a.set.cancel(recipient: b.key)
        let gone = await transportEventually(8) { await a.set.status().relays[0].kept == 0 }
        await server.setFaults { $0.holdAuth = false }
        await server.releaseAuth()
        _ = await transportEventually(8) {
            let one = await a.set.status().relays[0].authenticated
            let other = await b.set.status().relays[0]
            return one && other.authenticated && other.caughtUp
        }
        a.send("after the ephemeral one", to: b.key)
        let next = await transportEventually(8) { b.texts.last == "after the ephemeral one" }
        log.check("PP26b an ephemeral transmission that waits for authentication is withdrawn with its recipient: it is not transmitted afterwards",
                  keptEphemeral && gone && next && !b.texts.contains("ephemeral, then its recipient was withdrawn"),
                  "kept \(keptEphemeral) gone \(gone) next \(next) \(b.texts.suffix(3))")

        // Too late: the wraps of a publish whose relay took too long are
        // given up one by one; authentication then transmits none of them.
        var hasty = patient
        hasty.publishTimeout = .milliseconds(300)
        hasty.republishAfter = [.milliseconds(150)]
        let c = TransportPeer(endpoints, group.next(), clock, timing: hasty)
        await server.setFaults { $0.holdAuth = true }
        c.start()
        _ = await transportEventually {
            let held = await server.heldAuthCount()
            let up = await c.set.status().up
            return held == 1 && up == 1
        }
        mark = await ids().count
        c.send("made again while authentication was pending", to: b.key)
        let late = await transportEventually(8) { await c.counters().relayTimeouts >= 2 }
        await server.setFaults { $0.holdAuth = false }
        await server.releaseAuth()
        let arrived = await transportEventually(8) { b.texts.last == "made again while authentication was pending" }
        _ = await transportEventually(8) { await c.waiting() == 0 }
        await transportPause(0.4)
        let wraps = Array(await ids().dropFirst(mark))
        var early: [Int] = []
        for id in Set(wraps.prefix(2)) { early.append(await times(id)) }
        let delivered = b.got.filter { $0.text == "made again while authentication was pending" }.count
        status = await c.set.status()
        log.check("PP27 wraps given up because the relay took too long are not transmitted when authentication succeeds: the text arrives in one wrap",
                  late && arrived && early.count == 2 && early.allSatisfy { $0 == 1 } && delivered == 1 && status.counters.published == 1,
                  "late \(late) arrived \(arrived) early \(early) delivered \(delivered) \(status.counters)")
        await a.set.stop()
        await b.set.stop()
        await c.set.stop()
        await server.stop()
    }

    // MARK: What the owner asked comes before what a relay says next

    /// An event loop reads its sockets before it runs what was queued for
    /// it. A withdrawal, or the end of the set, that only waited in that
    /// queue could be overtaken by a relay's answer to NIP-42
    /// authentication, after which the session transmits what it kept.
    /// These checks place the two in one step of the loop, in that order
    /// (`deliverForTesting`), which timing alone cannot do.
    static func publishOrdering(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        var patient = TransportWorld.timing
        patient.publishTimeout = .seconds(60)
        patient.subscribeTimeout = .seconds(60)
        for (code, end) in [("PP28", false), ("PP29", true)] {
            let clock = PhoneLinkClock()
            let (servers, endpoints) = await relayServers(1, group, clock)
            guard let server = servers.first else {
                log.check("\(code) a fake relay server starts", false)
                continue
            }
            _ = await server.withRelay { $0.faults.requireAuth = true }
            await server.setFaults { $0.holdAuth = true }
            let a = TransportPeer(endpoints, group.next(), clock, timing: patient)
            let other = TransportPeer(endpoints, group.next(), clock, timing: patient)
            a.start()
            let challenged = await transportEventually { await server.heldAuthCount() == 1 }
            let text = "kept for authentication, then \(end ? "the set was ended" : "withdrawn") in the step in which the relay answered"
            a.send(text, to: other.key)
            let kept = await transportEventually(8) {
                let relay = await a.set.status().relays[0]
                return relay.kept == 1 && relay.unanswered == 0
            }
            let wrap = await server.currentStats().publishedIDs.last ?? ""
            // The relay's answer to the authentication, as the relay would send it.
            let answers = await server.heldAuthEventIDs().map { RelayFrame.ok(eventID: $0, accepted: true, message: "").encoded() }
            let set = a.set
            let recipient = other.key
            await set.deliverForTesting(answers, relay: 0) {
                if end { set.shut() } else { set.cancel(recipient: recipient) }
            }
            await transportPause(0.5)
            let written = await server.currentStats().publishedIDs.filter { $0 == wrap }.count
            let status = await set.status()
            if end {
                log.check("PP29 a set that was ended in the step in which a relay answered the authentication transmits nothing it kept: the end the owner asked comes before the relay's answer",
                          challenged && kept && answers.count == 1 && wrap.count == 64 && written == 1 && status.waiting == 0,
                          "challenged \(challenged) kept \(kept) answers \(answers.count) written \(written) waiting \(status.waiting)")
            } else {
                log.check("PP28 a publish withdrawn in the step in which a relay answered the authentication is not transmitted: the withdrawal the owner asked comes before the relay's answer",
                          challenged && kept && answers.count == 1 && wrap.count == 64 && written == 1 && status.counters.ticketsCancelled == 1
                            && status.relays[0].kept == 0,
                          "challenged \(challenged) kept \(kept) answers \(answers.count) written \(written) \(status.counters)")
            }
            await a.set.stop()
            await server.stop()
        }
    }

    // MARK: What the owner asked and the loop has not taken yet

    /// Third review, R8. What the owner asked of a set waits in a list
    /// until the loop takes it, and what the loop has taken is not written
    /// at once. A withdrawal, or the end of the set, must hold for all of
    /// it: a transmission asked before, and not handed to a line yet, is
    /// not handed over afterwards. The requests are placed in one step of
    /// the loop (`deliverForTesting`), so that they are all in the list
    /// when the loop next looks at it, or at the moment an event is about
    /// to be handed over (`beforeNextHandingForTesting`); what the set
    /// wrote is read from its own counters in the loop's next step
    /// (`status`), not after a sleep.
    static func publishPending(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        var patient = TransportWorld.timing
        patient.publishTimeout = .seconds(60)
        patient.subscribeTimeout = .seconds(60)
        patient.pingInterval = .seconds(120)
        let clock = PhoneLinkClock()
        let (servers, endpoints) = await relayServers(1, group, clock)
        guard let server = servers.first else {
            log.check("SETUP-PP30 a fake relay server starts", false)
            return
        }
        let other = TransportPeer(endpoints, group.next(), clock, timing: patient)
        other.start()
        let recipient = other.key
        let eose = "[\"EOSE\",\"\(RelaySet.subscription)\"]"
        /// A new peer, connected, its subscription served.
        func peer() async -> TransportPeer {
            let peer = TransportPeer(endpoints, group.next(), clock, timing: patient)
            peer.start()
            _ = await transportEventually {
                let relay = await peer.set.status().relays[0]
                return relay.up && relay.caughtUp
            }
            return peer
        }
        func ids() async -> Int { await server.currentStats().publishedIDs.count }
        _ = await transportEventually { await other.set.status().relays[0].caughtUp }

        // An ephemeral transmission, then its recipient is withdrawn.
        var a = await peer()
        var set = a.set
        var before = await set.status()
        var mark = await ids()
        var text = "ephemeral, asked and then its recipient was withdrawn before the loop took it"
        var pending = a.transmission(text, to: recipient, stored: false)
        await set.deliverForTesting([eose], relay: 0) { [set, pending] in
            if let pending { set.transmit(pending) }
            set.cancel(recipient: recipient)
        }
        var after = await set.status()
        await transportPause(0.4)
        var written = await ids() - mark
        log.check("PP30 an ephemeral transmission asked before its recipient was withdrawn, and still in the list when the loop looks, is not handed to the line: nothing is written after the withdrawal returned",
                  pending != nil && before.relays[0].up && after.counters.ephemeralUnsent == before.counters.ephemeralUnsent + 1
                    && after.relays[0].line.framesOut == before.relays[0].line.framesOut
                    && after.relays[0].handed == 0 && written == 0 && !other.texts.contains(text),
                  "unsent \(after.counters.ephemeralUnsent - before.counters.ephemeralUnsent) frames \(after.relays[0].line.framesOut - before.relays[0].line.framesOut) handed \(after.relays[0].handed) written \(written)")

        // The control: what is asked after the withdrawal is new work.
        text = "the farewell, asked after the withdrawal"
        pending = a.transmission(text, to: recipient, stored: false)
        mark = await ids()
        await set.deliverForTesting([eose], relay: 0) { [set, pending] in
            set.cancel(recipient: recipient)
            if let pending { set.transmit(pending) }
        }
        after = await set.status()
        let farewell = await transportEventually(8) { other.texts.contains(text) }
        written = await ids() - mark
        log.check("PP31 what is asked after the withdrawal (a farewell to the same key) is new work: it is published",
                  pending != nil && farewell && written == 1, "farewell \(farewell) written \(written)")

        // A stored transmission, then its recipient is withdrawn: the
        // publish it becomes is withdrawn before its wrap is made.
        text = "stored, asked and then its recipient was withdrawn before the loop took it"
        pending = a.transmission(text, to: recipient)
        before = await set.status()
        mark = await ids()
        await set.deliverForTesting([eose], relay: 0) { [set, pending] in
            if let pending { set.transmit(pending) }
            set.cancel(recipient: recipient)
        }
        after = await set.status()
        await transportPause(0.4)
        written = await ids() - mark
        log.check("PP32 a stored transmission asked before its recipient was withdrawn, both in the list when the loop looks, is withdrawn before a wrap of it is made",
                  pending != nil && after.waiting == 0
                    && after.counters.ticketsCancelled == before.counters.ticketsCancelled + 1
                    && after.relays[0].line.framesOut == before.relays[0].line.framesOut && written == 0 && !other.texts.contains(text),
                  "cancelled \(after.counters.ticketsCancelled - before.counters.ticketsCancelled) waiting \(after.waiting) frames \(after.relays[0].line.framesOut - before.relays[0].line.framesOut) written \(written)")

        // A publish the loop has taken, whose wrap is made in a later
        // step of the loop: sixteen publishes wait for the relay's answer
        // (the most at a time), so the seventeenth waits for its turn.
        // In one step the relay answers one of the sixteen, which puts
        // off the seventeenth's launch to the loop's next step, and then
        // the owner withdraws the seventeenth's recipient. Nothing else
        // waits in the loop's queue before that launch.
        await server.setFaults { $0.silentToPublishes = true }
        var entropy = SystemEntropy()
        let nobody = LinkSecretKey.generate(entropy: &entropy).publicKey
        mark = await ids()
        for index in 0..<RelaySet.maximumInFlight { a.send("waits for the relay's answer \(index)", to: nobody) }
        let flying = await transportEventually(8) {
            let status = await set.status()
            let seen = await ids()
            return status.relays[0].handed == RelaySet.maximumInFlight && seen == mark + RelaySet.maximumInFlight
        }
        text = "stored, taken, and withdrawn before its wrap was made"
        a.send(text, to: recipient)
        let queued = await transportEventually(8) { await set.status().waiting == RelaySet.maximumInFlight + 1 }
        let answered = await server.currentStats().publishedIDs.dropFirst(mark).first ?? ""
        let accepted = RelayFrame.ok(eventID: answered, accepted: true, message: "").encoded()
        before = await set.status()
        mark = await ids()
        await set.deliverForTesting([accepted], relay: 0, after: {}, then: { [set] in
            set.cancel(recipient: recipient)
        })
        after = await set.status()
        await transportPause(0.4)
        written = await ids() - mark
        log.check("PP33 a publish the loop has taken and not yet wrapped is withdrawn before its wrap is made: the launch that was put off applies what the owner asked first",
                  flying && queued && answered.count == 64 && before.relays[0].handed == RelaySet.maximumInFlight
                    && after.counters.published == before.counters.published + 1
                    && after.counters.ticketsCancelled == before.counters.ticketsCancelled + 1 && after.waiting == RelaySet.maximumInFlight - 1
                    && after.relays[0].line.framesOut == before.relays[0].line.framesOut && written == 0 && !other.texts.contains(text),
                  "flying \(flying) queued \(queued) published \(after.counters.published - before.counters.published) cancelled \(after.counters.ticketsCancelled - before.counters.ticketsCancelled) waiting \(after.waiting) frames \(after.relays[0].line.framesOut - before.relays[0].line.framesOut) written \(written)")
        await server.setFaults { $0.silentToPublishes = false }
        await a.set.stop()

        // The same list when the set is ended: an ephemeral transmission,
        // a stored one and a deletion request, then `shut()`.
        a = await peer()
        set = a.set
        before = await set.status()
        mark = await ids()
        let first = a.transmission("ephemeral, asked and then the set was ended", to: recipient, stored: false)
        let second = a.transmission("stored, asked and then the set was ended", to: recipient)
        let wrapID = String(repeating: "c", count: 64)
        await set.deliverForTesting([eose], relay: 0) { [set, first, second] in
            if let first { set.transmit(first) }
            if let second { set.transmit(second) }
            set.requestDeletion(of: [wrapID])
            set.shut()
            // Asked of a set that was ended: not taken.
            if let first { set.transmit(first) }
            set.start()
        }
        after = await set.status()
        await transportPause(0.4)
        written = await ids() - mark
        log.check("PP34 what still waits in the list when the set is ended is void, and a set that was ended takes nothing more: nothing is written after `shut()` returned, nothing is dialled again",
                  first != nil && second != nil && after.waiting == 0
                    && after.counters.ephemeralUnsent == before.counters.ephemeralUnsent && after.counters.deletionsRequested == 0
                    && after.relays[0].line.framesOut == before.relays[0].line.framesOut && !after.relays[0].up
                    && after.relays[0].line.attempts == before.relays[0].line.attempts && written == 0
                    && !other.texts.contains { $0.contains("the set was ended") },
                  "waiting \(after.waiting) frames \(after.relays[0].line.framesOut - before.relays[0].line.framesOut) attempts \(after.relays[0].line.attempts - before.relays[0].line.attempts) written \(written)")

        // The last look: the owner withdraws, or ends the set, while the
        // loop is making the wrap of a transmission it has taken. The
        // seam runs on the loop when the event is made and about to be
        // handed to the line.
        a = await peer()
        set = a.set
        text = "ephemeral, taken, and its recipient withdrawn while its wrap was made"
        pending = a.transmission(text, to: recipient, stored: false)
        before = await set.status()
        mark = await ids()
        set.beforeNextHandingForTesting { [set] in set.cancel(recipient: recipient) }
        if let pending { set.transmit(pending) }
        after = await set.status()
        await transportPause(0.4)
        written = await ids() - mark
        log.check("PP36 a transmission the loop has taken whose recipient is withdrawn while its wrap is made is not handed to the line: the list is looked at once more just before",
                  pending != nil && after.counters.ephemeralUnsent == before.counters.ephemeralUnsent + 1
                    && after.relays[0].line.framesOut == before.relays[0].line.framesOut && after.relays[0].handed == 0 && written == 0
                    && !other.texts.contains(text),
                  "unsent \(after.counters.ephemeralUnsent - before.counters.ephemeralUnsent) frames \(after.relays[0].line.framesOut - before.relays[0].line.framesOut) handed \(after.relays[0].handed) written \(written)")
        text = "stored, taken, and the set ended while its wrap was made"
        pending = a.transmission(text, to: recipient)
        before = await set.status()
        mark = await ids()
        set.beforeNextHandingForTesting { [set] in set.shut() }
        if let pending { set.transmit(pending) }
        // (The wrap of a stored transmission is made in a later step of
        // the loop: the set's own state says when that step has run.)
        let ended = await transportEventually(8) { await !set.status().relays[0].up }
        after = await set.status()
        await transportPause(0.4)
        written = await ids() - mark
        log.check("PP37 and a publish whose wrap is being made when the set is ended is not handed to the line either",
                  pending != nil && ended && after.relays[0].line.framesOut == before.relays[0].line.framesOut && after.waiting == 0
                    && written == 0 && !other.texts.contains(text),
                  "frames \(after.relays[0].line.framesOut - before.relays[0].line.framesOut) waiting \(after.waiting) up \(after.relays[0].up) written \(written)")

        // Whoever sends an answer that must not get lost is told whether
        // a relay took it, and can send it again.
        a = await peer()
        set = a.set
        func taken(_ text: String, _ allowed: Bool, stored: Bool, then end: Bool = false) async -> Bool? {
            guard let answer = a.transmission(text, to: recipient, stored: stored) else { return nil }
            let (handed, done) = AsyncStream<Bool>.makeStream()
            a.set.transmit(answer, permission: PhonePermission(check: { allowed }), handed: { done.yield($0); done.finish() })
            if end { a.set.shut() }
            for await sent in handed { return sent }
            return nil
        }
        // The real answers are stored ones.
        for (stored, kind) in [(true, "stored"), (false, "unstored")] {
            if !stored {
                a = await peer()
                set = a.set
            }
            let busy = await taken("\(kind) answer, its permission busy at the last look", false, stored: stored)
            let waiting = await set.status().waiting
            let again = await taken("\(kind) answer, sent again", true, stored: stored)
            let arrived = await transportEventually(8) { other.texts.contains("\(kind) answer, sent again") }
            let late = await taken("\(kind) answer, its set ended", true, stored: stored, then: true)
            let shut = await taken("\(kind) answer, asked of an ended set", true, stored: stored)
            log.check("PP44 a \(kind) answer is reported as taken once it is on its way, and as not taken when it was stopped: then nothing of it is left, and the next try arrives",
                      busy == false && waiting == 0 && again == true && arrived && late != nil && shut == false
                        && !other.texts.contains { $0.contains("busy at the last look") },
                      "busy \(String(describing: busy)) waiting \(waiting) again \(String(describing: again)) arrived \(arrived) ended \(String(describing: late)) \(String(describing: shut))")
        }

        // A start that was asked and not applied, then the end: nothing is dialled.
        let never = TransportPeer(endpoints, group.next(), clock, timing: patient)
        let connections = await server.currentStats().connections
        let idle = never.set
        await idle.deliverForTesting([], relay: 0) {
            idle.start()
            idle.shut()
        }
        after = await idle.status()
        await transportPause(0.4)
        let dialled = await server.currentStats().connections - connections
        // (`unadmitted`: the line was not even asked to connect. A start
        // that was applied would be stopped by the line's own look.)
        log.check("PP35 a start that still waits to be taken when the set is ended is never applied: no relay is dialled, and no line is asked to",
                  after.relays[0].line.attempts == 0 && after.relays[0].line.unadmitted == 0 && !after.relays[0].up && dialled == 0,
                  "attempts \(after.relays[0].line.attempts) unadmitted \(after.relays[0].line.unadmitted) connections \(dialled)")
        await other.set.stop()
        await server.stop()
    }
}
