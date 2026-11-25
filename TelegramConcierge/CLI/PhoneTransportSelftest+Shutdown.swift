import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Group `publish-shutdown` (stage S4, fourth review, finding R12): what a
// line does by itself holds to the moment its set was ended, like what the
// owner had asked of the set.
//
// A line dials again from its own timer, and sends its upgrade request
// when a dial arrives; neither passes through the set's list of requests.
// An event loop collects the work that is ready (what was queued for it,
// and the timers that are due) into a batch and then runs the batch: a
// timer that is already in the batch runs before anything queued after
// the batch was collected. So when the owner ends the set from another
// thread while the loop is inside such a batch, the end waits in the queue
// and the line's timer runs first.
//
// These checks make exactly that order, on a real event loop that nothing
// else uses: the loop is held inside one of its callbacks while a timer
// comes due, a second callback is queued behind it (so that the next batch
// is that callback and then the timer), and while the loop is inside the
// second callback the owner calls `shut()` from this thread, which
// returns. Then the loop goes on: the timer, and only after it the end.

/// Holds an event loop inside one of its callbacks until it is released.
final class TransportLoopHold: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let letGo = DispatchSemaphore(value: 0)

    /// Queues the callback. The loop is inside it when `held()` returns.
    init(_ loop: EventLoop) {
        loop.execute {
            self.entered.signal()
            self.letGo.wait()
        }
    }

    func held() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.entered.wait()
                continuation.resume()
            }
        }
    }

    func release() {
        letGo.signal()
    }
}

extension PhoneTransportSelftest {
    enum BatchArrangement {
        /// The owner ended the set while its loop was inside the batch
        /// that already held the timer.
        case made
        /// The loop could not be held before the timer's earliest time
        /// (this machine was too slow just now): nothing was ended.
        case late
        /// The timer was never seen waiting.
        case never
    }

    /// Ends `set` from this thread while its loop is inside a batch that
    /// already holds a timer of the set (or of one of its lines) that came
    /// due. `waiting` says, when asked on a free loop, that the timer is
    /// scheduled; the timer is due no earlier than `least` and no later
    /// than `most` seconds after it was scheduled. Nothing else may use
    /// the set's loop meanwhile.
    static func endInsideBatch(_ set: RelaySet, least: Double, most: Double, _ waiting: () async -> Bool) async -> BatchArrangement {
        // Before `earliest` the timer was not scheduled; at `latest` it was.
        var earliest = Date()
        var seen = false
        let patience = Date().addingTimeInterval(10)
        while Date() < patience {
            let asked = Date()
            if await waiting() {
                seen = true
                break
            }
            earliest = asked
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        guard seen else { return .never }
        let latest = Date()
        let first = TransportLoopHold(set.loop)
        await first.held()
        // The loop is held: was it before the timer could have run?
        guard Date().timeIntervalSince(earliest) < least * 0.9 else {
            first.release()
            return .late
        }
        // The timer comes due while the loop is held.
        let wait = latest.addingTimeInterval(most + 0.1).timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        // The loop's next batch: this callback, then the timer.
        let second = TransportLoopHold(set.loop)
        first.release()
        await second.held()
        // The owner, on this thread, while the loop is inside that batch.
        set.shut()
        second.release()
        return .made
    }

    static func publishShutdown(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // A loop of its own: nothing but the set under test queues work on
        // it, so the batches are what the check makes them.
        let own = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let loop = own.next()
        let clock = PhoneLinkClock()
        var entropy = SystemEntropy()

        // R12: a line's retry timer. The relay's port is closed: the first
        // dial fails at once and the line waits to dial again.
        var slow = TransportWorld.timing
        slow.backoffBase = .milliseconds(800)
        slow.backoffCap = .milliseconds(800)
        var made = BatchArrangement.never
        var after: RelaySet.Status?
        for _ in 0..<3 where made != .made {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { break }
            await server.pauseListening()
            let set = RelaySet(endpoints: [endpoint], identity: LinkSecretKey.generate(entropy: &entropy), loop: loop, timing: slow, clock: clock)
            set.start()
            // (One failure, then between half and the whole of 800 ms.)
            made = await endInsideBatch(set, least: 0.4, most: 0.8) {
                let line = await set.status().relays[0].line
                return line.attempts == 1 && line.failures == 1 && line.waitingMilliseconds != nil
            }
            after = await set.status()
            await set.stop()
            await server.stop()
        }
        let line = after?.relays[0].line ?? RelayLine.Health()
        log.check("PP38 a line's retry that was due, and already in the loop's batch when the owner ended the set from another thread, dials nothing: the line asks the set before it dials, and ends",
                  made == .made && line.attempts == 1 && line.failures == 1 && line.unadmitted == 1 && line.waitingMilliseconds == nil
                    && after?.relays[0].up == false,
                  "arranged \(made) attempts \(line.attempts) failures \(line.failures) unadmitted \(line.unadmitted) waiting \(String(describing: line.waitingMilliseconds))")

        // A dial that is on its way when the set is ended. The loop is
        // let run one step at a time, and held after each, until the
        // relay has accepted the socket: the dial has left, and the loop
        // has not looked at its sockets since (it only does when nothing
        // is queued for it, and the next hold always is). Then the owner
        // ends the set, and the loop goes on and finds its dial arrived.
        var patient = TransportWorld.timing
        patient.publishTimeout = .seconds(60)
        patient.subscribeTimeout = .seconds(60)
        patient.pingInterval = .seconds(120)
        patient.connectTimeout = .seconds(60)
        if let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
           let endpoint = try? RelayEndpoint(loopback: await server.address()) {
            let set = RelaySet(endpoints: [endpoint], identity: LinkSecretKey.generate(entropy: &entropy), loop: loop, timing: patient, clock: clock)
            let before = TransportLoopHold(loop)
            await before.held()
            set.start()
            var during = TransportLoopHold(loop)
            before.release()
            await during.held()
            var arrived = false
            for _ in 0..<1_000 {
                arrived = await server.currentStats().accepted == 1
                if arrived { break }
                // (The address is resolved off the loop, and the dial
                // leaves in the step that takes the result.)
                try? await Task.sleep(nanoseconds: 5_000_000)
                let next = TransportLoopHold(loop)
                during.release()
                await next.held()
                during = next
            }
            set.shut()
            during.release()
            let ended = await transportEventually(8) { await server.currentStats().left == 1 }
            let stats = await server.currentStats()
            let status = await set.status()
            let health = status.relays[0].line
            // (A control over a real socket: the socket had been asked
            // for when the set was ended. Here the end is applied before
            // the loop looks at its sockets, and the dial that arrives
            // belongs to an attempt the line has given up. The other
            // order, the dial arriving before the end is applied, is
            // PR16 in `frames`; a socket not yet asked for is PP43.)
            log.check("PP39 a dial that was on its way when the set was ended says nothing when it arrives: the relay accepts a socket, hears not one byte (no upgrade request), and the socket is closed",
                      arrived && ended && stats.accepted == 1 && stats.heard == 0 && stats.connections == 0 && health.attempts == 1
                        && health.connects == 0 && !status.relays[0].up,
                      "arrived \(arrived) ended \(ended) accepted \(stats.accepted) heard \(stats.heard) upgraded \(stats.connections) attempts \(health.attempts) connects \(health.connects) unadmitted \(health.unadmitted)")
            await set.stop()
            await server.stop()
        } else {
            log.check("SETUP-PP39 a fake relay server starts", false)
        }

        // A dial whose address is being resolved when the set is ended.
        // `connect` has run (the loop is held in the step right after
        // it); the address comes back from another thread, behind the
        // hold; the owner ends the set; the loop goes on and is about to
        // open the socket.
        if let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
           let endpoint = try? RelayEndpoint(loopback: await server.address()) {
            let set = RelaySet(endpoints: [endpoint], identity: LinkSecretKey.generate(entropy: &entropy), loop: loop, timing: patient, clock: clock)
            let before = TransportLoopHold(loop)
            await before.held()
            set.start()
            let during = TransportLoopHold(loop)
            before.release()
            await during.held()
            set.shut()
            during.release()
            // (The line counts the socket it did not open.)
            let turnedBack = await transportEventually(8) { await set.status().relays[0].line.unadmitted == 1 }
            await transportPause(0.3)
            let stats = await server.currentStats()
            let health = await set.status().relays[0].line
            log.check("PP43 a dial whose address was being resolved when the set was ended makes no connection attempt that reaches the relay: the line asks again where the connection is asked for, and the relay sees nothing",
                      turnedBack && stats.accepted == 0 && health.attempts == 1 && health.connects == 0 && health.unadmitted == 1,
                      "turned back \(turnedBack) accepted \(stats.accepted) attempts \(health.attempts) connects \(health.connects) unadmitted \(health.unadmitted)")
            await set.stop()
            await server.stop()
        } else {
            log.check("SETUP-PP43 a fake relay server starts", false)
        }

        // The control for the set's own timers, in the same arrangement:
        // each of them applies what the owner asked before it does
        // anything (`settle`). Here the deadline of a publish the relay
        // does not answer comes due in the batch in which the set is
        // ended: it is not counted against the relay.
        var deadline = patient
        deadline.publishTimeout = .milliseconds(1_500)
        deadline.republishAfter = [.seconds(60)]
        made = .never
        after = nil
        var handedBefore = 0
        for _ in 0..<3 where made != .made {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { break }
            await server.setFaults { $0.silentToPublishes = true }
            // (No consumer: nothing but the set queues work on its loop.)
            let peer = TransportPeer([endpoint], loop, clock, timing: deadline)
            let set = peer.set
            set.start()
            _ = await transportEventually(8) {
                let relay = await set.status().relays[0]
                return relay.up && relay.caughtUp
            }
            peer.send("handed to a relay that does not answer", to: LinkSecretKey.generate(entropy: &entropy).publicKey)
            made = await endInsideBatch(set, least: 1.5, most: 1.5) {
                let relay = await set.status().relays[0]
                handedBefore = relay.handed
                return relay.handed == 1
            }
            after = await set.status()
            await set.stop()
            await server.stop()
        }
        log.check("PP40 a timer of the set itself in the same place (a publish's deadline, due in the batch in which the owner ended the set) does nothing: the end is applied first, and the relay is not counted silent",
                  made == .made && handedBefore == 1 && after?.counters.relayTimeouts == 0 && after?.counters.unanswered == 0
                    && after?.relays[0].handed == 0 && after?.waiting == 0 && after?.relays[0].up == false,
                  "arranged \(made) handed before \(handedBefore) timeouts \(String(describing: after?.counters.relayTimeouts)) handed \(String(describing: after?.relays[0].handed)) waiting \(String(describing: after?.waiting))")

        // The watch on a subscription the relay does not serve, in the
        // same place: the connection is not given up for it.
        var watch = patient
        watch.subscribeTimeout = .milliseconds(1_500)
        made = .never
        after = nil
        for _ in 0..<3 where made != .made {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { break }
            await server.setFaults { $0.deafToRequests = true }
            let set = RelaySet(endpoints: [endpoint], identity: LinkSecretKey.generate(entropy: &entropy), loop: loop, timing: watch, clock: clock)
            set.start()
            // (The watch starts when the connection comes up.)
            made = await endInsideBatch(set, least: 1.5, most: 1.5) {
                let relay = await set.status().relays[0]
                return relay.up && !relay.caughtUp
            }
            after = await set.status()
            await set.stop()
            await server.stop()
        }
        var health = after?.relays[0].line ?? RelayLine.Health()
        log.check("PP41 the watch on an unserved subscription, due in the batch in which the owner ended the set, does nothing: the connection is not given up as unserved",
                  made == .made && health.connects == 1 && health.failures == 0 && health.lastCause == nil && after?.relays[0].up == false,
                  "arranged \(made) connects \(health.connects) failures \(health.failures) cause \(String(describing: health.lastCause))")

        // The timer of collected deletion requests, in the same place: no
        // deletion request is made.
        var collecting = patient
        collecting.deletionDelay = .milliseconds(1_500)
        made = .never
        after = nil
        for _ in 0..<3 where made != .made {
            guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
                  let endpoint = try? RelayEndpoint(loopback: await server.address()) else { break }
            let set = RelaySet(endpoints: [endpoint], identity: LinkSecretKey.generate(entropy: &entropy), loop: loop, timing: collecting, clock: clock)
            set.start()
            _ = await transportEventually(8) {
                let relay = await set.status().relays[0]
                return relay.up && relay.caughtUp
            }
            set.requestDeletion(of: [String(repeating: "d", count: 64)])
            // (`status` applies what was asked: the timer runs from then.)
            made = await endInsideBatch(set, least: 1.5, most: 1.5) {
                _ = await set.status()
                return true
            }
            after = await set.status()
            await set.stop()
            await server.stop()
        }
        health = after?.relays[0].line ?? RelayLine.Health()
        log.check("PP42 the timer of the collected deletion requests, due in the batch in which the owner ended the set, does nothing: no deletion request is made",
                  made == .made && after?.counters.deletionsRequested == 0 && after?.relays[0].handed == 0 && after?.relays[0].up == false,
                  "arranged \(made) deletions \(String(describing: after?.counters.deletionsRequested)) handed \(String(describing: after?.relays[0].handed))")
        try? await own.shutdownGracefully()
    }
}
