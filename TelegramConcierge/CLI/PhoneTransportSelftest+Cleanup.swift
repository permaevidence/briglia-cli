import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Groups `link-cleanup`, `link-recovery` and `link-auth` (stage S4,
// corrections after the first review, findings R1, R2 and R4 on the two
// hosts, and what was found beside them): an owed erase is done by the
// phone's host by itself, paired or not, connected or not; the end of a
// pairing is acted on from the link's state, also when the save that ended
// it reported a failure and the operation returned no effects; storage
// that cannot be read is read again; and what a host withdrew is not
// transmitted when a relay's authentication ends.

extension PhoneTransportSelftest {
    private static func unpairedReports(_ phone: TransportPhone) -> Int {
        phone.reports.count { if case .unpaired = $0 { return true }; return false }
    }

    /// Pairs the world's phone (again) and waits for its first session.
    private static func pairAgain(_ world: TransportWorld, _ phone: TransportPhone) async -> Bool {
        guard let code = await world.assistant.pairingCode(relays: world.addresses), (try? await phone.simulator.pair(payload: code)) != nil else {
            return false
        }
        return await transportEventually { await phone.simulator.snapshot().reconciled }
    }

    // MARK: R1, an owed erase

    static func linkCleanup(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone() else {
            log.check("PK28 pairing", false)
            await world.stop()
            return
        }
        var phone = world.phones[0]
        await world.assistant.post("old chat")
        _ = await transportEventually { await said(phone) == ["old chat"] }
        var assistant = await phone.simulator.snapshot().assistant

        // The erase fails at "forget".
        var erasesBefore = phone.store.erases
        phone.store.failErases(1)
        let forgotten = await phone.simulator.forget() == .ended
        var snapshot = await phone.simulator.snapshot()
        let owed = snapshot.phase == .unpaired && snapshot.mustErase && phone.store.texts(assistant) == ["old chat"]
            && phone.reports.problems.filter { $0.contains("erased") }.count == 1
        let erased = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            return !snapshot.mustErase && phone.store.texts(assistant).isEmpty
        }
        log.check("PK28 an erase that failed at \"forget\" is done by the host by itself: unpaired, with no session and no other action, the chat goes",
                  forgotten && owed && erased && phone.store.erases == erasesBefore + 1, "owed \(owed) erased \(erased) \(snapshot) erases \(phone.store.erases - erasesBefore)")
        _ = await transportEventually { await phone.simulator.relayStatus() == nil }

        // A duty kept across a restart; the erase fails at the start; no relay.
        let again = await pairAgain(world, phone)
        await world.assistant.post("second chat")
        _ = await transportEventually { await said(phone) == ["second chat"] }
        assistant = await phone.simulator.snapshot().assistant
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        phone.store.failErases(1_000_000)
        await phone.simulator.forget()
        await phone.simulator.stop()
        erasesBefore = phone.store.erases
        phone.store.failErases(1)
        await world.restartPhone()
        phone = world.phones[0]
        snapshot = await phone.simulator.snapshot()
        let kept = snapshot.phase == .unpaired && snapshot.mustErase && phone.store.texts(assistant) == ["second chat"]
        let later = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            return !snapshot.mustErase && phone.store.texts(assistant).isEmpty
        }
        let offline = await phone.simulator.relayStatus() == nil
        log.check("PK29 a duty kept across a restart, whose erase fails at the start, is done all the same: unpaired, with no relay, no session, no action of the user",
                  again && kept && later && offline && phone.store.erases == erasesBefore + 1, "kept \(kept) later \(later) \(snapshot)")
        await world.relaysUp()

        // Paired, a wipe's erase owed, and the relays go.
        let third = await pairAgain(world, phone)
        await world.assistant.post("third chat")
        _ = await transportEventually { await said(phone) == ["third chat"] }
        assistant = await phone.simulator.snapshot().assistant
        phone.store.failErases(1_000_000)
        erasesBefore = phone.store.erases
        await world.assistant.wipe()
        let duty = await transportEventually(8) { await phone.simulator.snapshot().mustErase }
        await world.relaysDown()
        let down = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        // The link itself names the erase again when it opens a session,
        // and a session it was asked for too soon is opened five seconds
        // later, from a tick. Those five seconds pass now, and then a
        // whole tick that began after them, while the erase still fails:
        // the link's put-off session has been spent, and from here on
        // only the host's own driver can do the erase.
        world.clock.advance(seconds: 6)
        let ticks = await phone.simulator.snapshot().ticks
        let spent = await transportEventually(8) { await phone.simulator.snapshot().ticks >= ticks + 1 }
        let stillOwed = await phone.simulator.snapshot().mustErase
        phone.store.failErases(0)
        let withoutRelay = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            return !snapshot.mustErase && phone.store.texts(assistant).isEmpty && snapshot.relaysUp == 0 && snapshot.phase == .paired
        }
        log.check("PK30 a paired phone that owes an erase and has no relay erases all the same, without waiting for a session",
                  third && duty && down && spent && stillOwed && withoutRelay && phone.store.erases == erasesBefore + 1,
                  "duty \(duty) down \(down) tick \(spent) still owed \(stillOwed) erased \(withoutRelay)")
        await world.relaysUp()
        let acknowledged = await transportEventually {
            let devices = await world.assistant.snapshot().devices
            let snapshot = await phone.simulator.snapshot()
            return snapshot.reconciled && devices.contains { $0.key.hex == snapshot.device && $0.wipeAcknowledged == 1 }
        }
        log.check("PK30b and the wipe is acknowledged when the relays are back", acknowledged)

        // The schedule: after a failure nothing is tried before its time.
        // (This phone waits an hour; the clock is then moved.)
        let slow = world.makePhone(eraseRetry: [3_600_000])
        world.phones.append(slow)
        await slow.simulator.start()
        let joined = await pairAgain(world, slow)
        await world.assistant.post("for the patient phone")
        _ = await transportEventually { await said(slow) == ["for the patient phone"] }
        let patientAssistant = await slow.simulator.snapshot().assistant
        let slowErases = slow.store.erases
        slow.store.failErases(1)
        await slow.simulator.forget()
        await transportPause(0.6)
        snapshot = await slow.simulator.snapshot()
        let notYet = snapshot.mustErase && snapshot.eraseFailures == 1 && slow.store.erases == slowErases
            && slow.store.texts(patientAssistant) == ["for the patient phone"]
            && slow.reports.problems.filter { $0.contains("erased") }.count == 1
        world.clock.advance(seconds: 3_600)
        let inTime = await transportEventually(8) {
            let snapshot = await slow.simulator.snapshot()
            return !snapshot.mustErase && slow.store.texts(patientAssistant).isEmpty && snapshot.eraseFailures == 0
        }
        log.check("PK30c after a failed erase nothing is tried before its time on the schedule; when the time has come, it is",
                  joined && notYet && inTime && slow.store.erases == slowErases + 1, "not yet \(notYet) in time \(inTime) \(snapshot)")
        await world.stop()
    }

    // MARK: R2, a pairing that ended without an effect

    static func linkForgetFailures(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone() else {
            log.check("PK31 pairing", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        await world.assistant.post("old chat")
        _ = await transportEventually { await said(phone) == ["old chat"] }
        var assistant = await phone.simulator.snapshot().assistant

        // "Forget" whose save replaced the file and then reported failure,
        // with no relay and a text waiting.
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        _ = try? await phone.simulator.say("typed before forget")
        let waitingBefore = await phone.simulator.relayStatus()?.waiting ?? 0
        let textsBefore = world.stores.texts
        var reportsBefore = unpairedReports(phone)
        phone.store.disk.fail(.app, .after)
        let ended = await phone.simulator.forget() == .ended
        var snapshot = await phone.simulator.snapshot()
        let cleaned = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            let status = await phone.simulator.relayStatus()
            return !snapshot.mustErase && phone.store.texts(assistant).isEmpty && (status == nil || status?.waiting == 0)
        }
        let closed = await transportEventually(8) { await phone.simulator.relayStatus() == nil }
        log.check("PK31 a \"forget\" whose save replaced the file and reported a failure has ended the pairing all the same: what waited is withdrawn, the chat is erased, the connections close, the app is told once",
                  ended && waitingBefore >= 1 && snapshot.phase == .unpaired && cleaned && closed && phone.store.disk.pendingFaults == 0
                    && unpairedReports(phone) == reportsBefore + 1,
                  "ended \(ended) waiting \(waitingBefore) cleaned \(cleaned) closed \(closed) reports \(unpairedReports(phone) - reportsBefore) \(snapshot)")
        await world.relaysUp()
        await transportPause(1.0)
        // No farewell could be made (the link had forgotten the assistant
        // when the host learnt of it): the assistant still lists the phone.
        let listed = await world.assistant.snapshot().devices.count
        log.check("PK31b the text typed before it never reaches the assistant, also when the relays are back",
                  world.stores.texts == textsBefore && !world.stores.texts.contains("typed before forget") && listed == 1,
                  "\(world.stores.texts.suffix(2)) devices \(listed)")

        // The same with a save that failed before it changed the file.
        let again = await pairAgain(world, phone)
        await world.assistant.post("kept chat")
        _ = await transportEventually { await said(phone) == ["kept chat"] }
        assistant = await phone.simulator.snapshot().assistant
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        _ = try? await phone.simulator.say("typed before a forget that failed")
        reportsBefore = unpairedReports(phone)
        let erasesBefore = phone.store.erases
        phone.store.disk.fail(.app, .before)
        let refused = await phone.simulator.forget() == .unchanged
        await transportPause(0.3)
        snapshot = await phone.simulator.snapshot()
        let waitingAfter = await phone.simulator.relayStatus()?.waiting ?? 0
        let untouched = snapshot.phase == .paired && waitingAfter >= 1 && phone.store.texts(assistant) == ["kept chat"]
            && phone.store.erases == erasesBefore && unpairedReports(phone) == reportsBefore && !snapshot.mustErase
        await world.relaysUp()
        let delivered = await transportEventually { world.stores.texts.last == "typed before a forget that failed" }
        log.check("PK32 a \"forget\" whose save failed before it changed the file leaves everything as it was: still paired, nothing withdrawn or erased, the app told that it failed, the text delivered",
                  again && refused && untouched && delivered && phone.reports.problems.contains { $0.contains("forgotten") },
                  "refused \(refused) untouched \(untouched) delivered \(delivered) \(snapshot)")

        // Removed on the computer; the phone's save of it replaced the
        // file and reported a failure.
        _ = await transportEventually { await phone.simulator.snapshot().reconciled }
        reportsBefore = unpairedReports(phone)
        phone.store.disk.fail(.app, .after)
        if let device = snapshot.device, let key = try? LinkPublicKey(hex: device) { await world.assistant.unpair(key) }
        let removed = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            let status = await phone.simulator.relayStatus()
            return snapshot.phase == .unpaired && status == nil
        }
        snapshot = await phone.simulator.snapshot()
        let leftWaiting = await phone.simulator.relayStatus()?.waiting
        // (A removal on the computer leaves the chat to the app: plan §25 row 22.)
        log.check("PK33 a removal on the computer whose save on the phone replaced the file and reported a failure: the app is told once and the connections close, as when the save succeeds",
                  removed && phone.store.disk.pendingFaults == 0 && unpairedReports(phone) == reportsBefore + 1 && !snapshot.mustErase
                    && phone.store.texts(assistant) == ["kept chat"],
                  "removed \(removed) reports \(unpairedReports(phone) - reportsBefore) \(snapshot) \(phone.store.texts(assistant)) waiting \(String(describing: leftWaiting)) faults \(phone.store.disk.pendingFaults)")
        await world.stop()
    }

    // MARK: Beside the findings: a request queued after all, storage read again

    static func linkRecovery(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone() else {
            log.check("PK34 pairing", false)
            await world.stop()
            return
        }
        var phone = world.phones[0]

        // A numbered request whose save replaced the file and reported failure.
        phone.store.disk.fail(.app, .after)
        var thrown = false
        if let command = control(.command, "c-after", [.init("line", .string("/prune"))]) {
            do { try await phone.simulator.request(command) } catch { thrown = true }
        }
        let ran = await transportEventually { world.stores.effectRuns["c-after"] == 1 }
        await transportPause(0.3)
        log.check("PK34 a numbered request whose save replaced the file and reported a failure is queued after all: the app is told so, not that it was refused, and it runs once",
                  !thrown && ran && world.stores.effectRuns["c-after"] == 1 && phone.reports.problems.contains { $0.contains("request is queued") },
                  "thrown \(thrown) runs \(String(describing: world.stores.effectRuns["c-after"])) \(phone.reports.problems)")

        // The link's file cannot be read under a live process, then can.
        _ = await transportEventually { await phone.simulator.snapshot().reconciled }
        phone.store.disk.fail(.app, .before)
        phone.store.disk.makeUnreadable(.app, true)
        await world.assistant.post("posted while the file could not be read")
        let paused = await transportEventually(8) { await phone.simulator.snapshot().phase == .paused }
        await transportPause(0.4)
        let stillPaused = await phone.simulator.snapshot().phase == .paused
        phone.store.disk.makeUnreadable(.app, false)
        let resumed = await transportEventually {
            let texts = await said(phone)
            let stream = await world.stream()
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled && texts == ["posted while the file could not be read"]
                && stream.acknowledged == stream.counter
        }
        log.check("PK35 a link file that cannot be read pauses the link; the host reads it again by itself, and when it can be read the link goes on: a session, the entry, its acknowledgement",
                  paused && stillPaused && resumed && phone.reports.problems.filter { $0.contains("file cannot be read") }.count == 1,
                  "paused \(paused) resumed \(resumed) \(phone.reports.problems)")

        // The same at the start of the app, with an erase owed.
        let assistant = await phone.simulator.snapshot().assistant
        phone.store.failErases(1_000_000)
        await phone.simulator.forget()
        await phone.simulator.stop()
        phone.store.failErases(0)
        phone.store.disk.makeUnreadable(.app, true)
        let erasesBefore = phone.store.erases
        await world.restartPhone()
        phone = world.phones[0]
        await transportPause(0.5)
        var snapshot = await phone.simulator.snapshot()
        let waited = snapshot.phase == .paused && phone.store.erases == erasesBefore
            && phone.store.texts(assistant).contains("posted while the file could not be read")
        phone.store.disk.makeUnreadable(.app, false)
        let done = await transportEventually(8) {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .unpaired && !snapshot.mustErase && phone.store.texts(assistant).isEmpty
        }
        log.check("PK36 a link file that cannot be read at the start concludes nothing and erases nothing; read again by the host, what it owes is done",
                  waited && done && phone.store.erases == erasesBefore + 1,
                  "waited \(waited) done \(done) erases \(phone.store.erases - erasesBefore) \(snapshot) \(phone.reports.problems)")

        // The device key cannot be read at the start, then can.
        let again = await pairAgain(world, phone)
        await phone.simulator.stop()
        phone.store.makeKeyUnreadable(true)
        await world.restartPhone()
        phone = world.phones[0]
        await transportPause(0.4)
        snapshot = await phone.simulator.snapshot()
        let idle = snapshot.phase == .idle && phone.reports.problems.filter { $0.contains("key cannot be read") }.count == 1
        let nothingOpen = await phone.simulator.relayStatus() == nil
        phone.store.makeKeyUnreadable(false)
        let back = await transportEventually {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled
        }
        await world.assistant.post("after the key was read")
        let shown = await transportEventually { await said(phone) == ["after the key was read"] }
        log.check("PK37 a device key that cannot be read at the start starts nothing with another key; read again by the host, the phone is paired as before and its session opens",
                  again && idle && nothingOpen && back && shown, "idle \(idle) back \(back) \(snapshot)")
        await world.stop()
    }

    // MARK: R4 on the two hosts

    static func linkAuth(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // Long times: nothing here ends because a relay took too long.
        var patient = TransportWorld.timing
        patient.publishTimeout = .seconds(60)
        patient.subscribeTimeout = .seconds(60)

        /// A world with one relay, a paired phone, and then a relay that
        /// asks for authentication and does not answer it yet.
        func world() async -> TransportWorld? {
            let world = TransportWorld(log: log, group: group, timing: patient)
            await world.start(relays: 1)
            guard world.servers.count == 1, await world.pairPhone() else {
                await world.stop()
                return nil
            }
            let server = world.servers[0]
            _ = await server.withRelay { $0.faults.requireAuth = true; $0.faults.keepDeleted = true }
            await server.setFaults { $0.holdAuth = true }
            await server.dropConnections()
            let challenged = await transportEventually {
                let held = await server.heldAuthCount()
                let phone = await world.phones[0].simulator.snapshot().relaysUp
                let assistant = await world.assistant.snapshot().relaysUp
                return held == 2 && phone == 1 && assistant == 1
            }
            guard challenged else {
                await world.stop()
                return nil
            }
            return world
        }
        func release(_ world: TransportWorld) async {
            await world.servers[0].setFaults { $0.holdAuth = false }
            await world.servers[0].releaseAuth()
        }
        /// The host's relay refused everything it was handed, for authentication.
        func refusedAll(_ status: RelaySet.Status?, atLeast count: Int) -> Bool {
            guard let relay = status?.relays.first else { return false }
            return relay.kept >= count && relay.unanswered == 0
        }
        /// The relay has read a durable wrap that opens, with the
        /// recipient's key, to this text (it refused it: it wants the
        /// authentication it is holding back). Without this, "the session
        /// keeps something and everything was answered" can be true of a
        /// deletion request alone, before the text's own wrap was made:
        /// the withdrawal then finds nothing at the relay to withdraw (PK39
        /// failed so, beside a build, in about one run of twenty).
        func relayRead(_ text: String, for secret: LinkSecretKey?, in world: TransportWorld) async -> Bool {
            guard let secret else { return false }
            let now = world.clock.now().seconds
            return await world.servers[0].publishedEvents().contains { event in
                event.kind == GiftWrap.durableKind
                    && (try? GiftWrap.unwrap(event, recipient: secret, now: now, acceptSigner: { _ in true }))?.rumor.content.contains(text) == true
            }
        }

        // The phone forgets the assistant while its text waits for the
        // relay's authentication.
        guard let first = await world() else {
            log.check("PK38 a world whose relay holds the authentication", false)
            return
        }
        let phone = first.phones[0]
        let typed = "typed, then forgotten while the relay was authenticating"
        _ = try? await phone.simulator.say(typed)
        let keptText = await transportEventually(8) {
            guard await relayRead(typed, for: first.stores.secret, in: first) else { return false }
            return refusedAll(await phone.simulator.relayStatus(), atLeast: 1)
        }
        let textsBefore = first.stores.texts
        await phone.simulator.forget()
        let withdrawn = await transportEventually(8) {
            let status = await phone.simulator.relayStatus()
            // Only the farewell is left as a waiting publish. (The
            // session may also keep a deletion request, which is nobody's.)
            return status?.waiting == 1 && (status?.counters.ticketsCancelled ?? 0) >= 1 && (status?.counters.withdrawnAtRelays ?? 0) >= 1
        }
        await release(first)
        let told = await transportEventually { await first.assistant.snapshot().devices.isEmpty }
        await transportPause(0.5)
        let phoneStatus = await phone.simulator.relayStatus()
        log.check("PK38 the phone forgets the assistant while its text waits for a relay's authentication: when the relay authenticates, the farewell is published and the text is not",
                  keptText && withdrawn && told && first.stores.texts == textsBefore
                    && !first.stores.texts.contains("typed, then forgotten while the relay was authenticating"),
                  "kept \(keptText) withdrawn \(withdrawn) told \(told) \(first.stores.texts.suffix(2)) \(String(describing: phoneStatus?.counters))")
        await first.stop()

        // The assistant removes the phone while its post waits for the
        // relay's authentication.
        guard let second = await world() else {
            log.check("PK39 a second world whose relay holds the authentication", false)
            return
        }
        let other = second.phones[0]
        let text = "posted, then the phone was removed while the relay was authenticating"
        var secret: LinkSecretKey?
        if case .value(let stored) = other.store.loadKey() { secret = stored }
        await second.assistant.post(text)
        let keptPost = await transportEventually(8) {
            guard await relayRead(text, for: secret, in: second) else { return false }
            return refusedAll(await second.assistant.relayStatus(), atLeast: 1)
        }
        let device = await other.simulator.snapshot().device ?? ""
        func diag(_ s: RelaySet.Status?) -> String {
            guard let s, let r = s.relays.first else { return "nil" }
            return "waiting \(s.waiting) cancelled \(s.counters.ticketsCancelled) withdrawn \(s.counters.withdrawnAtRelays) kept \(r.kept) unanswered \(r.unanswered) handed \(r.handed)"
        }
        if let key = try? LinkPublicKey(hex: device) { await second.assistant.unpair(key) }
        let cancelled = await transportEventually(8) {
            let status = await second.assistant.relayStatus()
            return status?.waiting == 1 && (status?.counters.ticketsCancelled ?? 0) >= 1 && (status?.counters.withdrawnAtRelays ?? 0) >= 1
        }
        let diagAfter = diag(await second.assistant.relayStatus())
        await release(second)
        let removed = await transportEventually { await other.simulator.snapshot().phase == .unpaired }
        await transportPause(0.5)
        // Everything the relay stored for the phone's key (it was told to
        // keep what it is asked to delete), opened with the phone's key.
        let stored = await second.servers[0].withRelay { relay in
            relay.storedEvents.filter { event in event.kind == GiftWrap.durableKind && event.tags.contains { $0.count > 1 && $0[0] == "p" && $0[1] == device } }
        } ?? []
        var contents: [String] = []
        if let secret {
            for wrap in stored {
                if let opened = try? GiftWrap.unwrap(wrap, recipient: secret, now: second.clock.now().seconds, acceptSigner: { _ in true }) {
                    contents.append(opened.rumor.content)
                }
            }
        }
        log.check("PK39 the assistant removes a phone while a post for it waits for a relay's authentication: when the relay authenticates, the farewell is published and the post is not",
                  keptPost && cancelled && removed && secret != nil && !stored.isEmpty && contents.count == stored.count
                    && !contents.contains { $0.contains(text) },
                  "kept \(keptPost) cancelled \(cancelled) removed \(removed) stored \(stored.count) opened \(contents.count) published \(contents.contains { $0.contains(text) }); the set after the removal: \(diagAfter)")
        await second.stop()
    }
}
