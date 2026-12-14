import Foundation

extension BrigliaLinkSelfCheck {
    /// Generations and reconnect (plan §4.7 items 1 and 2), and unnumbered
    /// traffic (item 14).
    static func checkSessions(_ log: CheckLog) {
        sessionGate(log)
        sessionReplays(log)
        sessionReplaced(log)
        sessionWipe(log)
    }

    /// The control messages of a type among what an end transmitted.
    private static func rumors(_ transmissions: [Transmission], _ type: String, echoing: Bool? = nil) -> [Transmission] {
        transmissions.filter { transmission in
            guard transmission.rumor.kind == LinkEnvelope.controlKind, let message = try? ControlMessage(content: transmission.rumor.content),
                  LinkText.same(message.type.rawValue, type) else { return false }
            return echoing.map { message.has("echo") == $0 } ?? true
        }
    }

    private static func sessionGate(_ log: CheckLog) {
        let lab = Lab("se-gate", relays: 2)
        let phone = lab.phones[0]
        lab.pair()
        log.check("SE1 a pairing ends in a reconciled session on both ends",
                  phone.machine.isReconciled && lab.assistant.machine.sessions[phone.key.hex]?.reconciled == true)
        // The app starts again: nothing is shown until its session is reconciled.
        phone.machine.start()
        lab.post("uno")
        log.check("SE2 a phone whose session is not reconciled shows nothing it receives", phone.shown.isEmpty && !phone.machine.isReconciled)
        lab.session()
        log.check("SE3 once reconciled it shows what waited, once", phone.shown.map { $0.text } == ["uno"])
        // An answer about one of our items is not used before reconciliation either.
        lab.carries = { end, _ in end != 0 }
        lab.say("domanda")
        lab.carries = { _, _ in true }
        phone.machine.start()
        lab.advance(5)
        log.check("SE4 nor an answer about its own item: the item stays until the session says what was accepted", phone.machine.unanswered == 1)
        lab.session()
        log.check("SE5 the session's hello names the accepted number, and the answered item leaves the outbox",
                  phone.machine.unanswered == 0 && phone.outcomes.last?.state == "accepted" && lab.assistant.texts == ["domanda"])
        // A reconnect on one relay inside a live session.
        lab.plugIn(1)
        lab.settle()
        lab.post("due")
        log.check("SE6 a reconnect to the relays inside a live session needs no new reconciliation", phone.machine.isReconciled && phone.shown.map { $0.text } == ["uno", "due"])
        // The assistant starts again and asks for a session.
        lab.advance(10)
        lab.restartAssistant()
        log.check("SE7 after a restart the assistant asks every phone for a session, and the phone opens one",
                  lab.assistant.machine.sessions[phone.key.hex]?.reconciled == true && lab.assistant.machine.sessions[phone.key.hex]?.number == phone.machine.document.session)
        var prompts = 0
        let sessions = phone.machine.document.session
        for _ in 0..<5 {
            if let nudge = lab.assistant.machine.nudge(phone.key.hex, now: lab.now, entropy: &lab.entropy) { lab.assistant.run([nudge], lab) }
            lab.settle()
            prompts += 1
        }
        log.check("SE8 five more requests for a session within five seconds open none at once", prompts == 5 && sessions == phone.machine.document.session)
        lab.advance(5)
        log.check("SE9 and exactly one when the five seconds are over", phone.machine.document.session == sessions + 1 && phone.machine.isReconciled)
    }

    private static func sessionReplays(_ log: CheckLog) {
        let lab = Lab("se-replays")
        let phone = lab.phones[0]
        lab.pair()
        lab.advance(10)
        lab.session()
        let oldAnswers = rumors(lab.assistant.transmitted, "hello", echoing: true)
        let oldSyncs = rumors(phone.transmitted, "sync")
        log.check("SE10 two sessions were opened: two answers, two syncs", oldAnswers.count == 2 && oldSyncs.count == 2)
        // The phone opens a session and the assistant's fresh answer does not arrive.
        lab.cut(0)
        lab.advance(10)
        lab.session()
        for answer in oldAnswers { lab.publish(answer, author: lab.assistant.secret, from: 0, anyway: true) }
        lab.settle()
        log.check("SE11 an old, validly signed hello cannot stand in for the answer to the current challenge: the phone stays unreconciled",
                  !phone.machine.isReconciled && phone.count(.staleReconcile) == 2)
        lab.post("non mostrato")
        for transmission in lab.assistant.transmitted.suffix(1) { lab.publish(transmission, author: lab.assistant.secret, from: 0, anyway: true) }
        lab.settle()
        log.check("SE12 and nothing is shown meanwhile", phone.shown.isEmpty)
        lab.mend(0)
        log.check("SE13 the real answer reconciles it", phone.machine.isReconciled && phone.shown.map { $0.text } == ["non mostrato"])
        // An old sync replayed to the assistant.
        let before = lab.assistant.count(.staleReconcile)
        for old in oldSyncs { lab.publish(old, author: phone.secret, from: 1) }
        lab.settle()
        log.check("SE14 an old sync replayed by a relay is not a reconciliation", lab.assistant.count(.staleReconcile) == before + 2)
        // The sync of the current session, a second time.
        let current = rumors(phone.transmitted, "sync").suffix(1)
        let again = lab.assistant.count(.staleReconcile)
        for repeated in current { lab.publish(repeated, author: phone.secret, from: 1) }
        lab.settle()
        log.check("SE14 a challenge is used once: the same sync a second time is not a reconciliation", current.count == 1 && lab.assistant.count(.staleReconcile) == again + 1)
        // An old hello of the phone replayed to the assistant.
        let oldHellos = rumors(phone.transmitted, "hello")
        let number = lab.assistant.machine.sessions[phone.key.hex]?.number
        for old in oldHellos.prefix(2) { lab.publish(old, author: phone.secret, from: 1) }
        lab.settle()
        log.check("SE15 an old hello of the phone does not replace its newer session",
                  lab.assistant.machine.sessions[phone.key.hex]?.number == number && lab.assistant.machine.sessions[phone.key.hex]?.reconciled == true)
    }

    private static func sessionReplaced(_ log: CheckLog) {
        let lab = Lab("se-replaced", phones: 2)
        let phone = lab.phones[0]
        lab.pair(0)
        lab.pair(1)
        lab.advance(10)
        // Session A: the phone's sync is held back on its way.
        var held: [NostrEvent] = []
        var holding = false
        lab.carries = { end, wrap in
            if end == 1, holding {
                held.append(wrap)
                return false
            }
            return true
        }
        phone.run(phone.machine.beginSession(now: lab.now, entropy: &lab.entropy), lab)
        holding = true
        lab.settle()
        holding = false
        let first = lab.assistant.machine.sessions[phone.key.hex]?.challenge
        log.check("SE17 the phone answered the first session and its sync is still on its way", held.count >= 1 && first != nil && phone.machine.isReconciled)
        // Session B replaces it.
        lab.advance(10)
        phone.run(phone.machine.beginSession(now: lab.now, entropy: &lab.entropy), lab)
        holding = true
        lab.settle()
        holding = false
        let second = lab.assistant.machine.sessions[phone.key.hex]?.challenge
        let before = lab.assistant.count(.staleReconcile)
        if let late = held.first { lab.publish(late, from: 1, anyway: true) }
        lab.settle()
        log.check("SE18 a replaced session invalidates a sync in progress: the first session's sync, arriving late, reconciles nothing",
                  second != nil && !LinkText.same(first, second) && lab.assistant.count(.staleReconcile) == before + 1
                      && lab.assistant.machine.sessions[phone.key.hex]?.reconciled == false)
        // A challenge is scoped to its device.
        let other = lab.phones[1]
        let stolen = try? ControlMessage(.reconcile, [.text("echo", second ?? ""), .number("have", 0), .number("wipe", 0)])
        lab.inject(stolen, from: 1)
        log.check("SE19 a challenge answers for its own device only: another paired phone cannot use it",
                  lab.assistant.machine.sessions[phone.key.hex]?.reconciled == false && lab.assistant.machine.sessions[other.key.hex]?.challenge == nil)
        for wrap in held.dropFirst() { lab.publish(wrap, from: 1, anyway: true) }
        lab.settle()
        log.check("SE20 the second session's own sync reconciles it, once", lab.assistant.machine.sessions[phone.key.hex]?.reconciled == true)
        // Claims that make no sense.
        lab.advance(10)
        phone.run(phone.machine.beginSession(now: lab.now, entropy: &lab.entropy), lab)
        holding = true
        lab.settle()
        holding = false
        let third = lab.assistant.machine.sessions[phone.key.hex]?.challenge ?? ""
        lab.inject(try? ControlMessage(.reconcile, [.text("echo", third), .number("have", 99), .number("wipe", 0)]), from: 0)
        lab.inject(try? ControlMessage(.reconcile, [.text("echo", third), .number("have", 0), .number("wipe", 7)]), from: 0)
        log.check("SE21 a sync that claims more than was ever numbered, or a wipe generation that is not the current one, is refused",
                  lab.assistant.machine.sessions[phone.key.hex]?.reconciled == false && lab.assistant.machine.device(0).acknowledged == 0)
        let fake = try? ControlMessage(.hello, [
            .text("n", String(repeating: "a", count: 32)), .text("echo", String(repeating: "b", count: 32)), .number("wipe", 0),
            .number("floor", 0), .number("cutoff", 0), .number("high", 0), .number("accepted", 0), .number("pairing", 1),
        ])
        lab.inject(fake, from: 0)
        log.check("SE22 reconciliation data in a hello from a phone is refused: only the assistant reports it", lab.assistant.count(.refusedShape) >= 1)
    }

    private static func sessionWipe(_ log: CheckLog) {
        let lab = Lab("se-wipe")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("prima")
        lab.say("domanda prima")
        // The phone is away, with something unsent, while the assistant is wiped.
        lab.cut(1)
        lab.post("scritto prima del wipe, mai consegnato")
        phone.run((try? phone.machine.compose(.chat("in coda"), now: lab.now, entropy: &lab.entropy)) ?? [], lab)
        _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
        lab.post("dopo")
        log.check("SE23 a wipe keeps the pairing and the counters, and empties the log of what was written before",
                  lab.assistant.machine.devices.count == 1 && lab.assistant.machine.device(0).counter == 3 && lab.assistant.machine.device(0).cutoff == 2
                      && lab.assistant.machine.outbox.entries.count == 1)
        // The relay still holds the old wrap: the phone gets it back with everything else.
        lab.offline = []
        lab.plugIn(1)
        lab.settle()
        lab.advance(5)
        log.check("SE24 the returning phone learns of the wipe in the challenge-bound hello before anything is shown: it erases, and shows only what was written after",
                  phone.erased == 1 && phone.machine.wipeGeneration == 1 && phone.shown.map { $0.text } == ["prima", "dopo"]
                      && phone.shown.last?.number == 3 && phone.stored == ["dopo"])
        log.check("SE25 what it had queued under the old generation is gone; nothing of it reached the assistant",
                  phone.machine.unanswered == 0 && lab.assistant.texts == ["domanda prima"] && lab.assistant.count(.staleGeneration) == 0)
        log.check("SE26 the assistant has the phone's acknowledgement of the wipe", lab.assistant.machine.device(0).wipeAcknowledged == 1)
        // A wipe notice alone erases nothing.
        lab.cut(0)
        let notice = (try? ControlMessage(.wipe, [.number("gen", 9)])).flatMap { lab.assistant.machine.transmission($0, to: phone.key.hex, now: lab.now) }
        if case .transmit(let transmission)? = notice { lab.publish(transmission, author: lab.assistant.secret, from: 0, anyway: true) }
        lab.settle()
        // (A session the assistant prompts is opened at most once in five seconds.)
        lab.advance(5)
        log.check("SE27 a wipe notice by itself erases nothing: it makes the phone open a session, and only the session's answer is believed",
                  phone.erased == 1 && phone.machine.wipeGeneration == 1 && !phone.machine.isReconciled)
        lab.mend(0)
        log.check("SE28 the session then says the generation is still 1", phone.machine.isReconciled && phone.erased == 1 && phone.machine.wipeGeneration == 1)
        // The pairing file says it all with the transport down.
        let offline = Lab("se-wipe-offline")
        offline.pair()
        offline.cut(0)
        offline.cut(1)
        offline.post("mai consegnato")
        _ = try? offline.assistant.run(offline.assistant.machine.wipe(now: offline.now, entropy: &offline.entropy), offline)
        log.check("SE29 a wipe is file work only: it completes with every relay unreachable",
                  offline.assistant.machine.wipeGeneration == 1 && offline.assistant.machine.outbox.entries.isEmpty && offline.assistant.disk.text(.outbox).contains("\"entries\":[]"))
    }

    // MARK: Unnumbered traffic

    static func checkUnnumbered(_ log: CheckLog) {
        updateCapability(log)
        unnumberedEphemeral(log)
        unnumberedMutations(log)
        unnumberedSecrets(log)
    }

    private static func updateCapability(_ log: CheckLog) {
        let lab = Lab("update-capability", phones: 3)
        func inquiry(_ id: String, _ caps: [String]?) -> ControlMessage? {
            var fields: [LinkJSON.Member] = [.text("id", id), .init("sections", .array([.string("status")]))]
            if let caps { fields.append(.init("caps", .array(caps.map { .string($0) }))) }
            return try? ControlMessage(.stateGet, fields)
        }
        log.check("updates: pair two old phones", lab.pair() && lab.pair(1, name: "Other"))
        log.check("updates: no caps, unknown caps", lab.ask(inquiry("old", nil))
                  && lab.ask(inquiry("future", ["future_ui"])) && lab.assistant.machine.devices.allSatisfy { !$0.updatesUI })
        log.check("updates: list limit and token byte limit", inquiry("many", Array(repeating: "a", count: 9)) == nil
                  && inquiry("long", [String(repeating: "x", count: 33)]) == nil)
        let enabled = lab.ask(inquiry("ui", ["future_ui", "updates_ui"]))
        lab.restartAssistant()
        log.check("updates: durable only for the advertising pairing", enabled
                  && lab.assistant.machine.device(0).updatesUI && !lab.assistant.machine.device(1).updatesUI)
        _ = try? lab.assistant.machine.unpair(lab.phones[0].key, now: lab.now)
        lab.restartAssistant()
        log.check("updates: a new pairing of the same name starts old", lab.pair(2)
                  && lab.assistant.machine.devices.count == 2 && lab.assistant.machine.devices.allSatisfy { !$0.updatesUI })
    }

    private static func unnumberedEphemeral(_ log: CheckLog) {
        let lab = Lab("un-ephemeral")
        let phone = lab.phones[0]
        lab.pair()
        // Every ephemeral wrap is lost.
        lab.carries = { _, wrap in wrap.kind != GiftWrap.ephemeralKind }
        lab.post("uno")
        lab.post("due")
        log.check("UN1 with every ephemeral wrap lost the entries are still shown, in order", phone.shown.map { $0.number } == [1, 2] && lab.assistant.machine.device(0).acknowledged == 0)
        lab.say("grazie")
        log.check("UN2 and the next stored thing the phone transmits carries its acknowledgement: nothing waits on an ephemeral",
                  lab.assistant.machine.device(0).acknowledged == 2 && lab.assistant.machine.outbox.entries.isEmpty && lab.assistant.texts == ["grazie"])
        lab.carries = { _, _ in true }
        lab.inject(try? ControlMessage(.presence, [.text("state", "active")]), stored: false)
        log.check("UN3 presence is handed to the host and changes nothing stored", lab.assistant.notices.count == 1 && lab.assistant.notices.first?.type == .presence)
        lab.inject(try? ControlMessage(.presence, [.text("state", "active")]), stored: true)
        log.check("UN4 an ephemeral type in a stored wrap is refused", lab.assistant.notices.count == 1 && lab.assistant.count(.refusedShape) == 1)
        lab.inject(try? ControlMessage(.status, [.text("state", "idle")]), stored: false)
        log.check("UN5 a type only the assistant transmits is refused from a phone", lab.assistant.notices.count == 1 && lab.assistant.count(.refusedShape) == 2)
        let ledger = lab.assistant.disk.text(.receipts)
        lab.ask(try? ControlMessage(.stateGet, [.text("id", "g1"), .init("sections", .array([.string("status")]))]))
        log.check("UN6 an inquiry is answered and leaves no record and no receipt",
                  phone.notices.last?.type == .state && phone.notices.last?.requestID == "g1" && lab.assistant.disk.text(.receipts) == ledger)
        if let status = try? ControlMessage(.status, [.text("state", "working"), .text("text", "Leggo i file")]) {
            lab.assistant.run((try? lab.assistant.machine.unnumbered(status, to: phone.key, now: lab.now)) ?? [], lab)
            lab.settle()
        }
        log.check("UN7 status from the assistant is an ephemeral wrap, handed to the app, not numbered",
                  phone.notices.last?.type == .status && lab.published.last?.wrap.kind == GiftWrap.ephemeralKind && lab.assistant.machine.device(0).counter == 2)
    }

    private static func unnumberedMutations(_ log: CheckLog) {
        let lab = Lab("un-mutations")
        let phone = lab.phones[0]
        lab.pair()
        var seenAtHandover = ""
        lab.assistant.watch = { _ in seenAtHandover = lab.assistant.disk.text(.receipts) }
        let first = lab.now
        lab.ask(Lab.keyAdd("k1", key: "sk-or-synthetic-a"))
        lab.assistant.watch = { _ in }
        log.check("UN8 an unnumbered mutation is recorded as started, by its request id, before it runs",
                  seenAtHandover.contains("\"id\":\"k1\",\"type\":\"key_add\"") && seenAtHandover.contains("\"state\":\"started\""))
        log.check("UN9 it runs once, its record is settled, and the phone has the answer and the result",
                  lab.assistant.effectRuns["k1"] == 1 && lab.assistant.disk.text(.receipts).contains("\"state\":\"settled\",\"outcome\":{\"k\":\"result\",\"ok\":true,\"code\":\"done\"}")
                      && phone.states(of: "k1") == ["result"] && phone.shown.last?.text.contains("\"t\":\"provider_result\",\"id\":\"k1\"") == true)
        log.check("UN10 it took no number: the phone's stream has no gap for it", lab.say("uno") && lab.assistant.disk.text(.receipts).contains("\"accepted\":1,\"admitted\":1"))
        // The answer is lost: the phone transmits the request again.
        lab.carries = { end, _ in end != 0 }
        lab.ask(Lab.keyAdd("k2", key: "sk-or-synthetic-b"))
        lab.carries = { _, _ in true }
        lab.advance(5)
        log.check("UN11 a resend with a recorded outcome is answered from the record: the effect ran once", lab.assistant.effectRuns["k2"] == 1 && phone.states(of: "k2") == ["result"])
        // In progress.
        lab.assistant.holdRequests = true
        lab.ask(Lab.keyAdd("k3", key: "sk-or-synthetic-c"))
        lab.advance(5)
        log.check("UN12 a resend while the handler is alive is answered 'in_progress' and settles nothing",
                  phone.states(of: "k3") == ["in_progress"] && lab.assistant.effectRuns["k3"] == nil)
        // The process dies while it runs.
        lab.assistant.holdRequests = false
        lab.restartAssistant()
        lab.advance(15)
        log.check("UN13 a record found with only 'started' after a restart is 'uncertain': the request is not run again",
                  phone.states(of: "k3").last == "uncertain" && lab.assistant.effectRuns["k3"] == nil)
        // The id of k1, issued at the same moment, as another type.
        if let other = try? ControlMessage(.keyReplace, [
            .text("id", "k1"), .text("provider", "openrouter"), .text("key", "sk-or-synthetic-d"), .init("expect", .object([.text("revision", "r")])),
        ]) {
            lab.inject(LinkEnvelope(body: .control(other), sentAt: first, generation: 0))
        }
        log.check("UN14 the same request id under another type is a conflict, not a run", lab.assistant.count(.conflict) == 1 && lab.assistant.effectRuns.count == 2)
        // The record lives until the request's deadline, and no longer
        // (what a late copy then meets is in the "losses" group).
        lab.advance(LinkLimits.durableLifetimeSeconds - 120)
        log.check("UN15 a record is kept until its request's deadline, seven days after the phone issued it", lab.assistant.disk.text(.receipts).contains("\"id\":\"k2\""))
        let stale = lab.published.filter { $0.end == 1 }.map { $0.wrap }
        lab.advance(300)
        log.check("UN16 and dropped after it", !lab.assistant.disk.text(.receipts).contains("\"id\":\"k2\""))
        // A relay hands the old copies over again (a relay that honours
        // expirations would not; the door must not depend on that).
        lab.assistant.intake = LinkIntake()
        for wrap in stale { lab.assistant.incoming(wrap, lab) }
        lab.settle()
        log.check("UN17 a copy replayed after that is refused at the door as expired: nothing runs again",
                  lab.assistant.effectRuns["k2"] == 1 && lab.assistant.effectRuns["k1"] == 1 && lab.assistant.intake.unknownWraps >= stale.filter { $0.kind == 1059 }.count)
        // A wipe takes the records with it: a stored copy of a request
        // issued before it must still not run.
        let wiped = Lab("un-wiped")
        wiped.pair()
        wiped.ask(Lab.keyAdd("old", key: "sk-or-synthetic"))
        let copies = wiped.published.filter { $0.end == 1 }.map { $0.wrap }
        _ = try? wiped.assistant.run(wiped.assistant.machine.wipe(now: wiped.now, entropy: &wiped.entropy), wiped)
        wiped.settle()
        wiped.assistant.intake = LinkIntake()
        for wrap in copies { wiped.assistant.incoming(wrap, wiped) }
        wiped.settle()
        log.check("UN24 a request issued under an earlier generation is refused as stale when a relay replays it after a wipe: it is not run again",
                  wiped.assistant.effectRuns["old"] == 1 && wiped.assistant.count(.staleGeneration) == 1 && wiped.assistant.machine.receipts.requests.isEmpty,
                  "runs \(wiped.assistant.effectRuns) stale \(wiped.assistant.count(.staleGeneration)) records \(wiped.assistant.machine.receipts.requests.count) counted \(wiped.assistant.counted)")
        wiped.ask(Lab.keyAdd("new", key: "sk-or-synthetic"))
        log.check("UN25 a request issued under the new generation runs", wiped.assistant.effectRuns["new"] == 1 && wiped.phones[0].states(of: "new") == ["result"])
    }

    private static func unnumberedSecrets(_ log: CheckLog) {
        let lab = Lab("un-secrets")
        let phone = lab.phones[0]
        lab.pair()
        let canary = "sk-or-CANARY-b61f02e9"
        lab.ask(Lab.keyAdd("k1", key: canary))
        lab.assistant.holdRequests = true
        lab.ask(Lab.keyAdd("k2", key: canary + "-two"))
        lab.ask(try? ControlMessage(.signIn, [
            .text("id", "w1"), .text("action", "finish"), .text("address", "http://localhost:1455/cb?code=" + canary),
            .init("expect", .object([.text("attempt", "a-1")])),
        ]))
        lab.advance(5)
        var seen = lab.assistant.processed.contains { item in
            if case .request(let message) = item.kind { return message.text("key") == canary }
            return false
        }
        log.check("UN18 the host is handed the key (it must check and save it)", seen)
        seen = LinkFile.allCases.contains { lab.assistant.disk.text($0).contains("CANARY") } || phone.disk.text(.app).contains("CANARY")
        log.check("UN19 no file of the phone link holds the key or the sign-in address: not the receipts, not the outbox, not the phone's file", !seen)
        log.check("UN20 a request that carries a secret is never in the phone's stored outbox", phone.machine.unanswered == 0 && phone.machine.pendingRequests.count == 2)
        let wraps = lab.published.map { $0.wrap.encoded() }.joined()
        log.check("UN21 and on the relays it is ciphertext", !wraps.contains("CANARY") && !lab.relays[0].storedEvents.contains { $0.encoded().contains("CANARY") })
        log.refused("UN23 the phone keeps no more than \(PhoneLink.maximumPendingRequests) such requests waiting", LinkFailure.busy) {
            for index in 0...PhoneLink.maximumPendingRequests {
                guard let message = Lab.keyAdd("p-\(index)", key: "sk-or-synthetic") else { continue }
                _ = try phone.machine.request(message, now: lab.now)
            }
        }
        // Too many records.
        let many = Lab("un-many", direct: true)
        many.pair()
        var refused = 0
        for index in 0..<(AssistantLink.maximumRequestRecords + 2) {
            many.ask(Lab.keyAdd("many-\(index)", key: "sk-or-synthetic"))
            if many.phones[0].states(of: "many-\(index)") == ["not_saved"] { refused += 1 }
        }
        log.check("UN22 no more than \(AssistantLink.maximumRequestRecords) request records are kept per phone: the next requests are not run and are told 'not_saved'",
                  refused == 2 && many.assistant.machine.receipts.requests.count == AssistantLink.maximumRequestRecords
                      && many.assistant.effectRuns.count == AssistantLink.maximumRequestRecords)
    }
}
