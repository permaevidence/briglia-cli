import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Group `link`: both ends of the link through fake relay servers on
// loopback sockets. The assistant's end is hosted by `TransportAssistant`,
// the phone's by `PhoneSimulator` (the code behind `briglia __phone-sim`).

extension PhoneTransportSelftest {
    static func long(_ label: String, bytes: Int) -> String {
        var text = label + " "
        var index = 0
        while text.utf8.count < bytes {
            text += "riga \(index) — però \"così\" 你好; "
            index += 1
        }
        return text
    }

    static func control(_ type: ControlType, _ id: String, _ members: [LinkJSON.Member]) -> ControlMessage? {
        try? ControlMessage(type, [.init("id", .string(id))] + members)
    }

    static func linkChecks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await linkExchange(log, group)
        await linkOutages(log, group)
        await linkParts(log, group)
        await linkLifecycle(log, group)
        await linkFailures(log, group)
        await linkCleanup(log, group)
        await linkForgetFailures(log, group)
        await linkRecovery(log, group)
        await linkAuth(log, group)
        await linkUncertainForget(log, group)
        await linkUncertainAuth(log, group)
        await linkOutcomes(log, group)
        await linkSiblingWrap(log, group)
        await linkSiblingEntries(log, group)
        await linkSiblingPairing(log, group)
        await linkSiblingUnanswered(log, group)
        await linkSiblingErase(log, group)
        await linkSiblingRestart(log, group)
        await linkSiblingUpkeep(log, group)
        await linkAssistantUncertain(log, group)
        await linkEntries(log, group)
        await linkAssistantEntries(log, group)
    }

    /// The assistant's chat texts in a phone's store.
    static func said(_ phone: TransportPhone) async -> [String] {
        let assistant = await phone.simulator.snapshot().assistant
        guard let assistant, case .value(let entries) = phone.store.chat(of: assistant) else { return [] }
        return entries.filter { $0.role == "assistant" }.map { $0.text }
    }

    // MARK: Pairing and an exchange

    static func linkExchange(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        let paired = await world.pairPhone()
        guard paired else {
            log.check("PK1 a phone pairs with the assistant through the relays, over sockets", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        var assistant = await world.assistant.snapshot()
        var snapshot = await phone.simulator.snapshot()
        log.check("PK1 a phone pairs with the assistant through the relays, over sockets, and its first session is reconciled",
                  assistant.devices.count == 1 && assistant.paired == 1 && snapshot.phase == .paired && snapshot.reconciled
                    && snapshot.relaysUp == 2 && phone.reports.count({ if case .paired = $0 { return true }; return false }) == 1,
                  "\(assistant) \(snapshot)")

        _ = try? await phone.simulator.say("hello from the phone")
        let accepted = await transportEventually {
            let unanswered = await phone.simulator.snapshot().unanswered
            return world.stores.texts == ["hello from the phone"] && unanswered == 0
        }
        log.check("PK2 a text typed on the phone reaches the assistant once and is answered", accepted && phone.reports.outcomes == ["message"],
                  "\(world.stores.texts) \(phone.reports.outcomes)")

        await world.assistant.post("hello from the assistant")
        let shown = await transportEventually {
            let stream = await world.stream()
            let texts = await said(phone)
            return texts == ["hello from the assistant"] && stream.counter == 1 && stream.acknowledged == 1
        }
        log.check("PK3 a text of the assistant is shown on the phone once, stored, and acknowledged to the assistant", shown)

        let up = long("phone", bytes: 70_000)
        let down = long("assistant", bytes: 70_000)
        _ = try? await phone.simulator.say(up)
        await world.assistant.post(down)
        let longBoth = await transportEventually(60) {
            let texts = await said(phone)
            let unanswered = await phone.simulator.snapshot().unanswered
            let stream = await world.stream()
            return world.stores.texts.count == 2 && texts.count == 2 && unanswered == 0 && stream.counter == stream.acknowledged
        }
        let gotUp = world.stores.texts.last.map { Array($0.utf8) == Array(up.utf8) } ?? false
        let gotDown = (await said(phone)).last.map { Array($0.utf8) == Array(down.utf8) } ?? false
        let stream = await world.stream()
        log.check("PK4 a text too long for one wrap travels in parts, both ways, and arrives once, byte for byte",
                  longBoth && gotUp && gotDown && stream.counter > 2 && stream.counter == stream.acknowledged, "\(stream)")

        if let command = control(.command, "c1", [.init("line", .string("/prune"))]) { try? await phone.simulator.request(command) }
        let ran = await transportEventually {
            let unanswered = await phone.simulator.snapshot().unanswered
            return world.stores.effectRuns["c1"] == 1 && unanswered == 0 && phone.reports.outcomes.contains("result")
        }
        let resultShown = phone.reports.shown.contains { $0.text.contains("\"id\":\"c1\"") && $0.text.contains("\"t\":\"result\"") }
        log.check("PK5 a numbered request runs once; its result comes back in the phone's stream", ran && resultShown,
                  "\(world.stores.effectRuns) \(phone.reports.outcomes)")

        let canary = "sk-or-v1-1234567890abcdef"
        if let request = control(.keyAdd, "k1", [.init("provider", .string("openrouter")), .init("key", .string(canary))]) {
            try? await phone.simulator.request(request)
        }
        let keyed = await transportEventually {
            world.stores.effectRuns["k1"] == 1 && phone.reports.shown.contains { $0.text.contains("\"id\":\"k1\"") }
        }
        let files = [world.stores.disk.text(.pairings), world.stores.disk.text(.outbox), world.stores.disk.text(.receipts), phone.store.disk.text(.app)]
        log.check("PK6 a request that carries a secret runs once; the secret is in no file of either link",
                  keyed && files.allSatisfy { !$0.contains(canary) } && files.allSatisfy { !$0.isEmpty }, "\(world.stores.effectRuns)")

        let emptied = await transportEventually { await world.stored() == 0 }
        let leftover = await world.stored()
        log.check("PK7 every stored wrap was deleted from the relays by the end that processed it", emptied, "\(leftover) left")

        // One relay gets a wrap after the other one, and after the
        // request to forget it.
        await world.servers[1].setFaults { $0.holdStored = true }
        await world.assistant.post("late on one relay")
        let early = await transportEventually {
            let texts = await said(phone)
            let first = await world.servers[0].withRelay { $0.storedCount }
            return texts.last == "late on one relay" && first == 0
        }
        await world.servers[1].setFaults { $0.holdStored = false }
        await world.servers[1].releaseHeld()
        let late = await world.servers[1].withRelay { $0.storedCount } ?? 0
        let cleaned = await transportEventually { await world.stored() == 0 }
        let lateCopies = (await said(phone)).filter { $0 == "late on one relay" }.count
        log.check("PK7b a wrap that reaches one relay after it was dealt with is delivered again, taken for the duplicate it is, and deleted there too",
                  early && late >= 1 && cleaned && lateCopies == 1, "\(late) \(lateCopies)")

        assistant = await world.assistant.snapshot()
        snapshot = await phone.simulator.snapshot()
        let numbers = phone.store.numbers(snapshot.assistant)
        let status = await phone.simulator.relayStatus()
        // Five entries: three texts (the long one under its last number)
        // and the two results.
        log.check("PK8 after the exchange: every entry of the phone's stream stored once and in order, no session but the first, no connection lost",
                  numbers.count == 5 && zip(numbers, numbers.dropFirst()).allSatisfy { $0 < $1 } && numbers.last == snapshot.storedThrough
                    && snapshot.sessions == 0
                    && phone.reports.problems.isEmpty && status?.relays.allSatisfy { $0.line.failures == 0 } == true
                    && assistant.counted["conflict"] == nil, "\(numbers.count) \(snapshot) \(assistant.counted)")
        await world.stop()
    }

    // MARK: Relays that go away, lose things, and ends that restart

    static func linkOutages(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone() else {
            log.check("PK9 the phone pairs and its first session is reconciled", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        let sessionsAtStart = await phone.simulator.snapshot().sessions

        // One relay of two goes: the session lives.
        await world.servers[0].pauseListening()
        await world.servers[0].dropConnections()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 1 }
        _ = try? await phone.simulator.say("with one relay")
        await world.assistant.post("answer with one relay")
        let oneRelay = await transportEventually {
            let texts = await said(phone)
            return world.stores.texts == ["with one relay"] && texts == ["answer with one relay"]
        }
        var snapshot = await phone.simulator.snapshot()
        log.check("PK9 with one relay of two gone the exchange goes on in the same session",
                  oneRelay && snapshot.reconciled && snapshot.sessions == sessionsAtStart, "\(snapshot)")
        try? await world.servers[0].resumeListening()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 2 }
        snapshot = await phone.simulator.snapshot()
        log.check("PK10 a relay that comes back inside a live session needs no new session", snapshot.reconciled && snapshot.sessions == sessionsAtStart)

        // Every relay goes: the link is told; a new session when one is back.
        await world.relaysDown()
        let noticed = await transportEventually {
            let snapshot = await phone.simulator.snapshot()
            return snapshot.relaysUp == 0 && !snapshot.reconciled
        }
        _ = try? await phone.simulator.say("typed while offline")
        await world.assistant.post("posted while offline")
        await transportPause(0.3)
        let nothingYet = world.stores.texts.count == 1
        await world.relaysUp()
        let caughtUp = await transportEventually {
            let texts = await said(phone)
            let snapshot = await phone.simulator.snapshot()
            return world.stores.texts == ["with one relay", "typed while offline"] && texts == ["answer with one relay", "posted while offline"]
                && snapshot.reconciled && snapshot.unanswered == 0
        }
        snapshot = await phone.simulator.snapshot()
        log.check("PK11 with every relay gone the phone's link is told; when a relay is back a new session is opened and what waited on both sides arrives once",
                  noticed && nothingYet && caughtUp && snapshot.sessions == sessionsAtStart + 1, "\(snapshot) \(world.stores.texts)")

        // The relays answer OK and lose the wrap: the link's own resend.
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 2 }
        for server in world.servers { _ = await server.withRelay { $0.faults.loseNext = 1_000 } }
        _ = try? await phone.simulator.say("lost by the relays")
        await transportPause(0.5)
        let published = await phone.simulator.relayStatus()?.waiting == 0
        let lostSoFar = !world.stores.texts.contains("lost by the relays")
        for server in world.servers { _ = await server.withRelay { $0.faults.loseNext = 0 } }
        world.clock.advance(seconds: 6)
        let resent = await transportEventually {
            let unanswered = await phone.simulator.snapshot().unanswered
            return world.stores.texts.last == "lost by the relays" && unanswered == 0
        }
        log.check("PK12 a wrap the relays accepted and lost is not the transport's to notice: the link transmits the item again after its delay, and it arrives once",
                  published && lostSoFar && resent && world.stores.texts.filter { $0 == "lost by the relays" }.count == 1, "\(world.stores.texts)")

        // The assistant restarts while its publishes wait for a relay.
        await world.relaysDown()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 0 }
        for text in ["a1", "a2", "a3"] { await world.assistant.post(text) }
        await transportPause(0.2)
        let waitingBefore = await world.assistant.relayStatus()?.waiting ?? 0
        await world.restartAssistant()
        let waitingAfter = await world.assistant.relayStatus()?.waiting ?? -1
        await world.relaysUp()
        let afterRestart = await transportEventually {
            let texts = await said(phone)
            let stream = await world.stream()
            return Array(texts.suffix(3)) == ["a1", "a2", "a3"] && stream.counter == stream.acknowledged
        }
        let texts = await said(phone)
        log.check("PK13 an assistant that restarts loses the publishes that waited in memory, not the entries: the session after the restart brings them, once, in order",
                  waitingBefore >= 3 && waitingAfter <= 2 && afterRestart && texts.filter { ["a1", "a2", "a3"].contains($0) }.count == 3,
                  "\(waitingBefore) \(waitingAfter) \(texts.suffix(4))")

        // The app is killed with unanswered items and started again.
        await world.relaysDown()
        _ = await transportEventually { await phone.simulator.snapshot().relaysUp == 0 }
        _ = try? await phone.simulator.say("typed offline 1")
        _ = try? await phone.simulator.say("typed offline 2")
        await world.restartPhone()
        let reloaded = await world.phones[0].simulator.snapshot()
        await world.relaysUp()
        let delivered = await transportEventually {
            let unanswered = await world.phones[0].simulator.snapshot().unanswered
            return Array(world.stores.texts.suffix(2)) == ["typed offline 1", "typed offline 2"] && unanswered == 0
        }
        await transportPause(0.4)
        log.check("PK14 an app that is killed keeps its unanswered items; started again, it opens a session and they arrive once, in order",
                  reloaded.phase == .paired && reloaded.unanswered == 2 && delivered
                    && world.stores.texts.filter { $0.hasPrefix("typed offline") }.count == 2, "\(reloaded) \(world.stores.texts.suffix(3))")

        // Frames a relay should not send, in the middle of an exchange.
        _ = await transportEventually { await world.phones[0].simulator.snapshot().reconciled }
        for server in world.servers {
            await server.inject(.text("not json at all"))
            await server.inject(.text(#"["EVENT","bl",{"id":"00"}]"#))
            await server.inject(.textOfSize(RelayWire.maximumFrameBytes + 1))
        }
        _ = try? await world.phones[0].simulator.say("after the noise")
        await world.assistant.post("answer after the noise")
        let survived = await transportEventually {
            let texts = await said(world.phones[0])
            return world.stores.texts.last == "after the noise" && texts.last == "answer after the noise"
        }
        let status = await world.phones[0].simulator.relayStatus()
        log.check("PK15 frames that are not the protocol's, and one that is too large, cost a connection at most: the exchange goes on, once",
                  survived && (status?.relays.map { $0.session.refusedFrames }.reduce(0, +) ?? 0) >= 2
                    && world.stores.texts.filter { $0 == "after the noise" }.count == 1, "\(String(describing: status?.relays.map { $0.line }))")
        await world.stop()
    }

    // MARK: Parts across a restart

    static func linkParts(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        // One relay: nothing arrives twice, so nothing is cleaned up by
        // the way of a duplicate.
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 1)
        guard await world.pairPhone() else {
            log.check("PK16 pairing", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        let text = long("three parts", bytes: 70_000)
        // Each relay passes two more stored wraps and then drops what
        // comes, without an answer: the assistant gets the first two parts
        // only. (Nothing else is on its way: the pairing has settled.)
        _ = await transportEventually {
            let one = await phone.simulator.relayStatus()?.waiting
            let other = await world.assistant.relayStatus()?.waiting
            return one == 0 && other == 0
        }
        await transportPause(0.4)
        for server in world.servers { await server.setFaults { $0.silentAfter = 2 } }
        _ = try? await phone.simulator.say(text)
        await transportPause(0.6)
        let partial = world.stores.texts.isEmpty
        let admitted = world.stores.disk.text(.receipts).components(separatedBy: "\"part\"").count - 1
        await world.restartAssistant()
        for server in world.servers { await server.setFaults { $0.silentAfter = nil } }
        // The relays serve what they stored again (the first parts), the
        // phone's unanswered publishes go out again as new wraps, and
        // after its delay the link transmits every part again.
        for server in world.servers { await server.replayEverything() }
        world.clock.advance(seconds: 6)
        let whole = await transportEventually(60) {
            let unanswered = await phone.simulator.snapshot().unanswered
            return world.stores.texts.count == 1 && unanswered == 0
        }
        world.clock.advance(seconds: 16)
        await transportPause(0.6)
        let same = world.stores.texts.first.map { Array($0.utf8) == Array(text.utf8) } ?? false
        log.check("PK16 a text in parts across an assistant restart, with replayed and new copies of its parts mixed: accepted once, whole",
                  partial && admitted == 2 && whole && same && world.stores.texts.count == 1, "admitted parts \(admitted), texts \(world.stores.texts.count)")
        await world.assistant.post("still in order")
        let after = await transportEventually { await said(phone) == ["still in order"] }
        log.check("PK17 and the streams go on afterwards", after)
        let emptied = await transportEventually { await world.stored() == 0 }
        let left = await world.stored()
        log.check("PK17b with a single relay too, every stored wrap is deleted by the end that processed it (also those a restarted assistant was served again)",
                  emptied, "\(left) left")
        await world.stop()
    }

    // MARK: Unpairing, a wipe, forgetting

    static func linkLifecycle(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone() else {
            log.check("PK18 pairing", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        await world.assistant.post("before")
        _ = await transportEventually { await said(phone) == ["before"] }
        let firstKey = await phone.simulator.snapshot().device ?? ""

        // Unpaired on the computer while publishes for the phone wait.
        await world.relaysDown()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 0 }
        await world.assistant.post("never 1")
        await world.assistant.post("never 2")
        await transportPause(0.2)
        let waitingBefore = await world.assistant.relayStatus()?.waiting ?? 0
        if let key = try? LinkPublicKey(hex: firstKey) { await world.assistant.unpair(key) }
        await transportPause(0.2)
        var status = await world.assistant.relayStatus()
        await world.relaysUp()
        let unpaired = await transportEventually { await phone.simulator.snapshot().phase == .unpaired }
        await transportPause(0.4)
        var texts = await said(phone)
        var assistant = await world.assistant.snapshot()
        log.check("PK18 unpairing withdraws what waited for the phone; only the farewell is published, and the phone learns it was removed",
                  waitingBefore >= 2 && status?.waiting == 1 && (status?.counters.ticketsCancelled ?? 0) >= 2 && unpaired
                    && assistant.devices.isEmpty && assistant.unpaired == 1 && !texts.contains("never 1") && !texts.contains("never 2"),
                  "\(waitingBefore) \(String(describing: status?.counters)) \(texts)")
        let closed = await transportEventually { await phone.simulator.relayStatus() == nil }
        log.check("PK19 an unpaired phone closes its relay connections", closed)

        // Pairing again: a new key, an empty chat, numbers from 1.
        var repaired = false
        if let code = await world.assistant.pairingCode(relays: world.addresses), (try? await phone.simulator.pair(payload: code)) != nil {
            repaired = await transportEventually { await phone.simulator.snapshot().reconciled }
        }
        let secondKey = await phone.simulator.snapshot().device ?? ""
        let emptyChat = (await said(phone)).isEmpty
        await world.assistant.post("after pairing again")
        let fresh = await transportEventually { await said(phone) == ["after pairing again"] }
        let numbers = phone.store.numbers(await phone.simulator.snapshot().assistant)
        log.check("PK20 pairing again uses a new key and starts an empty chat: nothing of the earlier pairing, numbers from 1",
                  repaired && secondKey != firstKey && secondKey.count == 64 && emptyChat && fresh && numbers == [1], "\(numbers)")

        // A wipe while the app is closed.
        _ = try? await phone.simulator.say("to be wiped")
        _ = await transportEventually { world.stores.texts.last == "to be wiped" }
        await phone.simulator.stop()
        let erasesBefore = phone.store.erases
        await world.assistant.wipe()
        await world.assistant.post("posted after the wipe")
        await world.restartPhone()
        let wiped = await transportEventually {
            let assistant = await world.assistant.snapshot()
            let snapshot = await world.phones[0].simulator.snapshot()
            let texts = await said(world.phones[0])
            return assistant.devices.first?.wipeAcknowledged == 1 && snapshot.reconciled && texts == ["posted after the wipe"]
        }
        assistant = await world.assistant.snapshot()
        log.check("PK21 a phone that returns after a wipe erases its chat before anything of the new generation is shown, then acknowledges the wipe",
                  wiped && world.phones[0].store.erases == erasesBefore + 1 && assistant.wipeGeneration == 1
                    && world.phones[0].reports.shown.map { $0.text } == ["posted after the wipe"], "\(assistant) \(world.phones[0].reports.shown)")

        // A wipe while a publish of the old generation still waits for a relay.
        await world.relaysDown()
        _ = await transportEventually { await world.assistant.snapshot().relaysUp == 0 }
        await world.assistant.post("posted before the second wipe")
        await transportPause(0.2)
        let stale = await world.assistant.relayStatus()?.waiting ?? 0
        await world.assistant.wipe()
        await world.assistant.post("posted after the second wipe")
        await world.relaysUp()
        let again = await transportEventually {
            let assistant = await world.assistant.snapshot()
            let texts = await said(world.phones[0])
            return assistant.devices.first?.wipeAcknowledged == 2 && texts == ["posted after the second wipe"]
        }
        await transportPause(0.5)
        let shownAfter = world.phones[0].reports.shown.map { $0.text }
        log.check("PK21b an entry of the old generation that was still waiting to be published when the wipe came is published late and never shown",
                  stale >= 1 && again && !shownAfter.contains("posted before the second wipe")
                    && shownAfter.filter { $0 == "posted after the second wipe" }.count == 1, "\(stale) \(shownAfter)")

        // A wipe whose erasing fails at first.
        let live = world.phones[0]
        live.store.failErases(2)
        await world.assistant.wipe()
        let second = await transportEventually {
            let assistant = await world.assistant.snapshot()
            let snapshot = await live.simulator.snapshot()
            return assistant.devices.first?.wipeAcknowledged == 3 && snapshot.reconciled && !snapshot.mustErase
        }
        let failures = live.reports.problems.filter { $0.contains("erased") }.count
        texts = await said(live)
        log.check("PK22 erasing that fails stays owed: it is tried again, and the wipe is acknowledged only after the chat is gone",
                  second && failures == 2 && texts.isEmpty && live.store.erases == erasesBefore + 3, "\(failures) \(texts) \(live.store.erases)")

        // "Forget this assistant" with no relay reachable.
        await world.assistant.post("last words")
        _ = await transportEventually { await said(live) == ["last words"] }
        await world.relaysDown()
        _ = await transportEventually { await live.simulator.snapshot().relaysUp == 0 }
        _ = try? await live.simulator.say("typed, then forgotten")
        let textsBefore = world.stores.texts.count
        await live.simulator.forget()
        let forgotten = await live.simulator.snapshot()
        let chatGone = (await said(live)).isEmpty && live.store.erases == erasesBefore + 4
        assistant = await world.assistant.snapshot()
        let stillPaired = assistant.devices.count == 1
        await world.relaysUp()
        let told = await transportEventually { await world.assistant.snapshot().devices.isEmpty }
        let unplugged = await transportEventually { await live.simulator.relayStatus() == nil }
        status = await world.assistant.relayStatus()
        await transportPause(0.4)
        log.check("PK23 forgetting ends the pairing and erases the chat at once; the farewell waits for a relay and reaches the assistant; then the connections close",
                  forgotten.phase == .unpaired && chatGone && stillPaired && told && unplugged, "\(forgotten) \(assistant.devices.count)")
        log.check("PK23b a text that was typed and not yet published when the assistant was forgotten is withdrawn: it never reaches the assistant",
                  world.stores.texts.count == textsBefore && !world.stores.texts.contains("typed, then forgotten"), "\(world.stores.texts.suffix(2))")
        await world.stop()
    }

    // MARK: Stores that fail under a live process

    static func linkFailures(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = TransportWorld(log: log, group: group)
        await world.start(relays: 2)
        guard await world.pairPhone() else {
            log.check("PK24 pairing", false)
            await world.stop()
            return
        }
        let phone = world.phones[0]
        var sessions = await phone.simulator.snapshot().sessions

        // The app cannot store an entry.
        phone.store.failStores(1)
        await world.assistant.post("stored at the second try")
        let stored = await transportEventually {
            let texts = await said(phone)
            let stream = await world.stream()
            return texts == ["stored at the second try"] && stream.acknowledged == stream.counter
        }
        var snapshot = await phone.simulator.snapshot()
        log.check("PK24 an entry the app could not store is not acknowledged: the link starts again from its file, a new session brings the entry, and it is stored once",
                  stored && snapshot.sessions == sessions + 1 && snapshot.reconciled
                    && phone.reports.problems.filter { $0.contains("stored") }.count == 1, "\(snapshot) \(phone.reports.problems)")
        sessions = snapshot.sessions

        // The link's own file: a save that replaced the file and reported failure.
        phone.store.disk.fail(.app, .after)
        await world.assistant.post("acknowledged after a failed save")
        let recovered = await transportEventually {
            let texts = await said(phone)
            let stream = await world.stream()
            let snapshot = await phone.simulator.snapshot()
            return texts.last == "acknowledged after a failed save" && stream.acknowledged == stream.counter && snapshot.reconciled
        }
        snapshot = await phone.simulator.snapshot()
        let both = await said(phone)
        log.check("PK25 after a save of the link's file that failed, the link has started again from the file and has no session: the host opens one",
                  recovered && phone.store.disk.pendingFaults == 0 && snapshot.sessions == sessions + 1
                    && both == ["stored at the second try", "acknowledged after a failed save"], "\(snapshot)")
        sessions = snapshot.sessions

        // The same while the phone's own item waits.
        phone.store.disk.fail(.app, .before)
        let refused = (try? await phone.simulator.say("not saved, not sent")) == nil
        _ = try? await phone.simulator.say("saved and sent")
        let onlySaved = await transportEventually {
            let unanswered = await phone.simulator.snapshot().unanswered
            return world.stores.texts == ["saved and sent"] && unanswered == 0
        }
        log.check("PK26 a text whose save failed is refused to the app and never transmitted; the next one goes through", refused && onlySaved,
                  "\(world.stores.texts)")

        // A save that replaced the file and reported failure, for a text.
        phone.store.disk.fail(.app, .after)
        let queuedAfterAll = (try? await phone.simulator.say("queued although the save failed")) != nil
        let told = phone.reports.problems.contains { $0.contains("queued") }
        let once = await transportEventually {
            let snapshot = await phone.simulator.snapshot()
            return world.stores.texts == ["saved and sent", "queued although the save failed"] && snapshot.unanswered == 0 && snapshot.reconciled
        }
        await transportPause(0.3)
        log.check("PK26b a text whose save failed after it replaced the file is queued after all: the app is told so, and the text is delivered once",
                  queuedAfterAll && told && once && world.stores.texts.count == 2, "\(world.stores.texts) \(phone.reports.problems)")

        // Quick losses of every connection: sessions do not pile up.
        let spaced = world.makePhone(spacing: 3)
        world.phones.append(spaced)
        await spaced.simulator.start()
        var joined = false
        if let code = await world.assistant.pairingCode(relays: world.addresses), (try? await spaced.simulator.pair(payload: code)) != nil {
            joined = await transportEventually { await spaced.simulator.snapshot().reconciled }
        }
        let before = await spaced.simulator.snapshot().sessions
        var losses = 0
        for _ in 0..<5 {
            await world.relaysDown()
            if await transportEventually(5, { await spaced.simulator.snapshot().relaysUp == 0 }) { losses += 1 }
            await world.relaysUp()
            _ = await transportEventually(5) { await spaced.simulator.snapshot().relaysUp == 2 }
        }
        let settled = await transportEventually { await spaced.simulator.snapshot().reconciled }
        let after = await spaced.simulator.snapshot().sessions
        // Every loss ended the session. One session is opened at the first
        // return, the next ones only when the spacing (3 s) has passed.
        log.check("PK27 five losses of every connection in a row open at most one session per spacing, and the link ends reconciled",
                  joined && losses == 5 && settled && after >= before + 1 && after <= before + 3, "\(losses) losses, \(before) → \(after)")
        await world.stop()
    }
}
