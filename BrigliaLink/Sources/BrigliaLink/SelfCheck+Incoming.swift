import Foundation

extension BrigliaLinkSelfCheck {
    /// The phone's numbered items at the assistant (plan §4.7 items 7 to 13).
    static func checkIncoming(_ log: CheckLog) {
        incomingReceipts(log)
        incomingCarrierRule(log)
        incomingRecovery(log)
        incomingOverlap(log)
        incomingEffects(log)
        incomingShapes(log)
        incomingGenerations(log)
        incomingParts(log)
        incomingBound(log)
    }

    private static func item(_ lab: Lab, _ text: String, number: Int64, id: String, generation: Int64 = 0) -> LinkEnvelope {
        LinkEnvelope(body: .chat(text), sentAt: lab.now, messageID: id, number: number, generation: generation)
    }

    private static func ledger(_ lab: Lab) -> String { lab.assistant.disk.text(.receipts) }

    private static func incomingReceipts(_ log: CheckLog) {
        let lab = Lab("ic-receipts")
        let phone = lab.phones[0]
        lab.pair()
        var seenAtHandover = ""
        lab.assistant.watch = { _ in seenAtHandover = ledger(lab) }
        lab.say("uno")
        log.check("IC1 the receipt is saved, as admitted, before the item is handed on",
                  seenAtHandover.contains("\"admitted\":1") && seenAtHandover.contains("\"state\":\"admitted\"") && seenAtHandover.contains("\"carrier\":true"))
        log.check("IC2 once settled, the contiguous prefix is compacted to its number", ledger(lab).contains("\"accepted\":1,\"admitted\":1,\"receipts\":[]"))
        let carrier = lab.assistant.processed.first?.carrierID ?? ""
        log.check("IC3 the carrier id is a UUID derived from the device, the generation and the item id: the same for a resend",
                  carrier.utf8.count == 36 && lab.assistant.history[carrier] == .message
                      && sameBytes(carrier, LinkIdentity.carrierID(device: phone.key.hex, generation: 0, itemID: lab.assistant.processed.first?.itemID ?? ""))
                      && !sameBytes(carrier, LinkIdentity.carrierID(device: phone.key.hex, generation: 1, itemID: lab.assistant.processed.first?.itemID ?? "")))
        // A failed receipt save: nothing is handed on.
        lab.assistant.disk.failNext = [(.receipts, .before)]
        lab.say("sei")
        log.check("IC4 if the receipt cannot be saved the item is not handed on and the phone is told 'not_saved'",
                  lab.assistant.texts.count == 1 && phone.outcomes.last?.state == "not_saved" && phone.machine.unanswered == 1)
        lab.advance(5)
        log.check("IC5 its resend is admitted then, once", lab.assistant.texts == ["uno", "sei"] && phone.machine.unanswered == 0)
        lab.inject(item(lab, "again", number: 1, id: "other"))
        log.check("IC6 a number inside the compacted prefix is answered 'accepted' and nothing runs", lab.assistant.texts == ["uno", "sei"] && lab.assistant.processed.count == 2)
        lab.inject(item(lab, "far ahead", number: 6, id: "six"))
        log.check("IC7 a number beyond the next one waits for the gap: no receipt, nothing handed on",
                  lab.assistant.texts == ["uno", "sei"] && lab.assistant.count(.gap) == 1 && ledger(lab).contains("\"admitted\":2"))
        for (number, id) in [(Int64(4), "four"), (3, "three"), (5, "five")] { lab.inject(item(lab, id, number: number, id: id)) }
        log.check("IC8 when the gap closes, the items that waited are admitted in number order", lab.assistant.texts == ["uno", "sei", "three", "four", "five", "far ahead"])
    }

    private static func incomingCarrierRule(_ log: CheckLog) {
        let lab = Lab("ic-carrier")
        let phone = lab.phones[0]
        lab.pair()
        // Plan §4.7 item 9: nothing starts before the carrier is saved.
        lab.assistant.carrierScript = [.notSaved]
        lab.say("uno")
        log.check("IC9 a failed carrier save starts nothing: the receipt stays admitted, the answer is 'not_saved', the accepted number does not move",
                  lab.assistant.texts.isEmpty && phone.outcomes.last?.state == "not_saved" && ledger(lab).contains("\"accepted\":0,\"admitted\":1")
                      && ledger(lab).contains("\"state\":\"admitted\"") && phone.machine.unanswered == 1)
        log.check("IC10 while the receipt is unsettled its carrier may not be removed from the host's stores",
                  lab.assistant.machine.removalGate() == .blocked([lab.assistant.processed.first?.carrierID ?? ""]))
        lab.advance(5)
        log.check("IC11 the resend is looked up, found readably absent with no handler alive, and processed then, once",
                  lab.assistant.lookups == 1 && lab.assistant.texts == ["uno"] && lab.assistant.processed.count == 2 && phone.machine.unanswered == 0)
        log.check("IC12 with the receipt settled the gate is clear", lab.assistant.machine.removalGate() == .clear)
        // An uncertain save whose carrier is in fact stored.
        lab.assistant.carrierScript = [.uncertain]
        lab.assistant.uncertainStores = true
        lab.say("due")
        log.check("IC13 a save whose outcome is unknown is not answered as accepted or refused: 'unresolved', receipt unsettled",
                  phone.outcomes.last?.state == "unresolved" && ledger(lab).contains("\"state\":\"admitted\"") && phone.machine.unanswered == 1)
        lab.advance(5)
        log.check("IC14 its resend is settled from the lookup (the carrier is there) without processing it again",
                  lab.assistant.texts == ["uno", "due"] && lab.assistant.processed.count == 3 && phone.outcomes.last?.state == "message" && phone.machine.unanswered == 0)
        // An unreadable store is never read as absent.
        lab.assistant.carrierScript = [.uncertain]
        lab.assistant.uncertainStores = false
        lab.say("tre")
        lab.assistant.historyUnreadable = true
        lab.advance(5)
        log.check("IC15 while the store cannot be read nothing is inferred: the resend is answered 'unresolved' and not processed",
                  lab.assistant.texts == ["uno", "due"] && lab.assistant.processed.count == 4 && phone.outcomes.last?.state == "unresolved"
                      && lab.assistant.machine.removalGate() != .clear)
        lab.assistant.historyUnreadable = false
        lab.advance(15)
        log.check("IC16 when it can be read again and holds no carrier, the next resend is processed, once",
                  lab.assistant.texts == ["uno", "due", "tre"] && lab.assistant.processed.count == 5 && phone.machine.unanswered == 0)
        // Save fails, the answer is lost, restart, storage repaired, resend.
        lab.assistant.carrierScript = [.notSaved]
        lab.carries = { end, _ in end != 0 }
        lab.say("quattro")
        lab.carries = { _, _ in true }
        lab.restartAssistant()
        lab.advance(5)
        log.check("IC17 'save fails, the answer is lost, restart, storage repaired, resend' ends in exactly one acceptance",
                  lab.assistant.texts == ["uno", "due", "tre", "quattro"] && phone.machine.unanswered == 0 && lab.assistant.history.count == 4)
        // The settle save fails after the carrier was saved.
        lab.assistant.disk.failNext = []
        lab.assistant.watch = { _ in lab.assistant.disk.failNext = [(.receipts, .before)] }
        lab.say("sei")
        lab.assistant.watch = { _ in }
        log.check("IC20 a settle that cannot be saved leaves the stored carrier with an admitted receipt: 'unresolved'",
                  lab.assistant.texts.last == "sei" && phone.outcomes.last?.state == "unresolved" && ledger(lab).contains("\"state\":\"admitted\""))
        lab.advance(5)
        log.check("IC21 and the resend settles it from the lookup: still one acceptance",
                  lab.assistant.texts.filter { $0 == "sei" }.count == 1 && phone.machine.unanswered == 0 && ledger(lab).contains("\"receipts\":[]"))
    }

    private static func incomingRecovery(_ log: CheckLog) {
        let lab = Lab("ic-recovery")
        let phone = lab.phones[0]
        lab.pair()
        // The carrier is saved and the process dies before the receipt is settled.
        lab.assistant.watch = { _ in
            lab.assistant.disk.crashAt = lab.assistant.disk.points + 2
            lab.assistant.disk.crashFault = .before
        }
        lab.cut(1)
        lab.phones[0].run((try? phone.machine.compose(.chat("uno"), now: lab.now, entropy: &lab.entropy)) ?? [], lab)
        lab.offline = []
        lab.plugIn(1)
        lab.session()
        // Carry the item by hand so the restart is ours to drive.
        lab.assistant.watch = { _ in
            lab.assistant.disk.crashAt = lab.assistant.disk.points + 2
        }
        lab.advance(5)
        log.check("IC22 after a crash between the carrier's save and the receipt's, the restart settles the receipt from the lookup before anything else",
                  lab.assistant.texts == ["uno"] && ledger(lab).contains("\"accepted\":1,\"admitted\":1,\"receipts\":[]"))
        lab.advance(5)
        log.check("IC23 and the phone's resend is answered from it: one acceptance", lab.assistant.texts == ["uno"] && phone.machine.unanswered == 0)
        lab.assistant.watch = { _ in }
        // Step by step: recovery comes before ordinary work.
        lab.assistant.carrierScript = [.uncertain]
        lab.assistant.uncertainStores = true
        lab.say("due")
        var fresh = AssistantLink(assistant: lab.assistant.secret.publicKey, storage: LabStorage(disk: lab.assistant.disk))
        log.check("IC24 before recovery the gate says 'unknown': nothing may be removed", fresh.removalGate() == .unknown)
        let lookups = fresh.beginRecovery()
        log.check("IC25 recovery names the unsettled item's carrier for the host to look up",
                  lookups.count == 1 && lookups.first?.receipt.number == 2 && lab.assistant.history[lookups.first?.carrierID ?? ""] != nil && fresh.currentPhase == .recovering)
        log.refused("IC26 until the lookups are answered nothing is posted", LinkFailure.notReady) {
            _ = try fresh.post(.chat("x"), to: .everyDevice, now: lab.now, entropy: &lab.entropy)
        }
        log.check("IC27 and nothing is taken in or removed", fresh.removalGate() == .unknown && fresh.tick(now: lab.now, entropy: &lab.entropy).isEmpty)
        _ = fresh.finishRecovery(lookups.map { ($0.receipt, .found(.message)) }, now: lab.now, entropy: &lab.entropy)
        log.check("IC28 a carrier that is found settles its receipt as accepted", fresh.currentPhase == .ready && fresh.removalGate() == .clear && ledger(lab).contains("\"accepted\":2"))
        // Absent and unreadable at recovery.
        lab.restartAssistant()
        lab.advance(5)
        lab.assistant.carrierScript = [.notSaved]
        lab.say("tre")
        var absent = AssistantLink(assistant: lab.assistant.secret.publicKey, storage: LabStorage(disk: lab.assistant.disk))
        let absentLookups = absent.beginRecovery()
        _ = absent.finishRecovery(absentLookups.map { ($0.receipt, .absent) }, now: lab.now, entropy: &lab.entropy)
        log.check("IC29 a carrier that is readably absent leaves the receipt admitted: never accepted, waiting for the resend",
                  absentLookups.count == 1 && absent.removalGate() != .clear && ledger(lab).contains("\"accepted\":2,\"admitted\":3"))
        var unreadable = AssistantLink(assistant: lab.assistant.secret.publicKey, storage: LabStorage(disk: lab.assistant.disk))
        let unreadableLookups = unreadable.beginRecovery()
        _ = unreadable.finishRecovery([], now: lab.now, entropy: &lab.entropy)
        log.check("IC30 a lookup that is not answered, or a store that cannot be read, settles nothing",
                  unreadableLookups.count == 1 && unreadable.removalGate() != .clear && ledger(lab).contains("\"accepted\":2,\"admitted\":3"))
        lab.restartAssistant()
        lab.advance(5)
        log.check("IC31 the resend after the restart is processed, once", lab.assistant.texts == ["uno", "due", "tre"] && phone.machine.unanswered == 0)
    }

    private static func incomingOverlap(_ log: CheckLog) {
        let lab = Lab("ic-overlap")
        let phone = lab.phones[0]
        lab.pair()
        // Item 1 is still being handled when item 2 settles (plan §4.7 item 12).
        lab.assistant.holdCarriers = true
        lab.say("lento")
        lab.assistant.holdCarriers = false
        lab.say("veloce")
        log.check("IC32 item 2 settles while item 1 is still running: the accepted number stays below 1, and both receipts are kept",
                  lab.assistant.texts == ["veloce"] && ledger(lab).contains("\"accepted\":0,\"admitted\":2")
                      && ledger(lab).contains("\"n\":1,") && ledger(lab).contains("\"n\":2,") && ledger(lab).contains("\"state\":\"settled\""))
        lab.session()
        log.check("IC33 a session reports accepted 0, so the phone keeps item 1 and drops nothing it should not", phone.machine.unanswered == 1)
        lab.advance(5)
        log.check("IC34 a resend of item 1 while its handler is alive is answered 'in_progress' and settles nothing",
                  phone.outcomes.last?.state == "in_progress" && lab.assistant.lookups == 0 && ledger(lab).contains("\"accepted\":0"))
        lab.inject(item(lab, "veloce", number: 2, id: phone.outcomes.first { $0.state == "message" }?.itemID ?? ""))
        log.check("IC35 a resend of item 2 is answered from its receipt and not handed on again", lab.assistant.texts == ["veloce"] && lab.assistant.processed.count == 2)
        lab.assistant.held.append(contentsOf: [])
        lab.assistant.release(lab)
        log.check("IC36 when item 1 settles the prefix advances over both", lab.assistant.texts == ["veloce", "lento"] && ledger(lab).contains("\"accepted\":2,\"admitted\":2,\"receipts\":[]"))
        lab.assistant.holdCarriers = true
        lab.inject(item(lab, "first with number 3", number: 3, id: "x3"))
        lab.inject(item(lab, "another text", number: 3, id: "y3"))
        lab.assistant.release(lab)
        log.check("IC37 the same number under another id is a conflict: answered so, not processed",
                  lab.assistant.texts == ["veloce", "lento", "first with number 3"] && lab.assistant.count(.conflict) == 1)
    }

    private static func incomingBound(_ log: CheckLog) {
        let lab = Lab("ic-bound", direct: true)
        lab.pair()
        lab.assistant.holdCarriers = true
        for number in 1...Int64(AssistantLink.maximumOpenReceipts + 3) { lab.inject(item(lab, "t\(number)", number: number, id: "i\(number)")) }
        log.check("IC67 no more than \(AssistantLink.maximumOpenReceipts) receipts are kept ahead of the accepted number: the next item is not admitted",
                  lab.assistant.processed.count == AssistantLink.maximumOpenReceipts
                      && lab.assistant.machine.receipts.devices.first?.admitted == Int64(AssistantLink.maximumOpenReceipts))
        lab.assistant.release(lab)
        lab.inject(item(lab, "next", number: Int64(AssistantLink.maximumOpenReceipts) + 1, id: "i\(AssistantLink.maximumOpenReceipts + 1)"))
        log.check("IC68 when they settle, admission goes on: the refused item's resend, then the two that waited behind it",
                  lab.assistant.texts.count == AssistantLink.maximumOpenReceipts + 3 && lab.assistant.machine.removalGate() == .clear,
                  "texts \(lab.assistant.texts.count) gate \(lab.assistant.machine.removalGate()) held \(lab.assistant.held.count) admitted \(lab.assistant.machine.receipts.devices.first?.admitted ?? -1) accepted \(lab.assistant.machine.receipts.devices.first?.accepted ?? -1)")
    }

    private static func incomingEffects(_ log: CheckLog) {
        let lab = Lab("ic-effects")
        let phone = lab.phones[0]
        lab.pair()
        var seenAtHandover = ""
        lab.assistant.watch = { _ in seenAtHandover = ledger(lab) }
        lab.ask(Lab.command("c1"))
        lab.assistant.watch = { _ in }
        log.check("IC38 a request's receipt says 'started' before its effect runs, and has no carrier",
                  seenAtHandover.contains("\"mid\":\"c1\",\"carrier\":false,\"state\":\"started\""))
        log.check("IC39 it runs once; its result reaches the phone in the numbered stream and its receipt is settled as a result",
                  lab.assistant.effectRuns["c1"] == 1 && phone.states(of: "c1") == ["result"] && phone.shown.count == 1
                      && phone.shown.first?.text.contains("\"t\":\"result\",\"id\":\"c1\",\"ok\":true") == true)
        // In progress. A text before it is held too, so the prefix cannot
        // move and the receipts stay readable.
        lab.assistant.holdCarriers = true
        lab.say("held before")
        lab.assistant.holdRequests = true
        lab.ask(Lab.command("c2"))
        lab.advance(5)
        log.check("IC40 a resend during a long-running command is answered 'in_progress' and does not settle it",
                  phone.states(of: "c2") == ["in_progress"] && lab.assistant.effectRuns["c2"] == nil && ledger(lab).contains("\"mid\":\"c2\",\"carrier\":false,\"state\":\"started\""))
        // The process dies while the command runs.
        lab.assistant.holdCarriers = false
        lab.assistant.holdRequests = false
        lab.assistant.historyUnreadable = true
        lab.cut(0)
        lab.restartAssistant()
        log.check("IC41 a receipt found at a restart with only 'started' is settled 'uncertain' before anything else arrives",
                  ledger(lab).contains("\"mid\":\"c2\",\"carrier\":false,\"state\":\"settled\",\"outcome\":{\"k\":\"uncertain\"}"))
        lab.mend(0)
        lab.advance(15)
        log.check("IC42 and its resend is answered 'uncertain': the effect is not run again",
                  phone.states(of: "c2").last == "uncertain" && lab.assistant.effectRuns["c2"] == nil && phone.machine.unanswered == 1,
                  "states \(phone.states(of: "c2")) un \(phone.machine.unanswered)")
        lab.assistant.historyUnreadable = false
        lab.advance(60)
        log.check("IC42 the text before it, whose carrier was never saved, is processed once when the store can be read",
                  lab.assistant.texts == ["held before"] && phone.machine.unanswered == 0, "states \(phone.states(of: "c2")) runs \(lab.assistant.effectRuns) texts \(lab.assistant.texts) un \(phone.machine.unanswered)")
        // The reply was saved and the receipt was not.
        lab.assistant.watch = { _ in lab.assistant.disk.failNext = [(.receipts, .before)] }
        lab.ask(Lab.command("c3"))
        lab.assistant.watch = { _ in }
        log.check("IC43 when the reply is saved and the receipt's settling is not, the effect ran once and the receipt still says started",
                  lab.assistant.effectRuns["c3"] == 1 && ledger(lab).contains("\"mid\":\"c3\",\"carrier\":false,\"state\":\"started\""),
                  "runs \(lab.assistant.effectRuns) ledger \(ledger(lab).suffix(300))")
        lab.advance(5)
        log.check("IC44 the resend is settled from the saved reply, not as uncertain, and nothing runs again",
                  phone.states(of: "c3").last == "result" && lab.assistant.effectRuns["c3"] == 1)
        lab.assistant.holdCarriers = true
        lab.say("held again")
        lab.assistant.watch = { item in
            if case .request = item.kind { lab.assistant.disk.failNext = [(.receipts, .before)] }
        }
        lab.ask(Lab.command("c4"))
        lab.assistant.watch = { _ in }
        lab.assistant.holdCarriers = false
        lab.assistant.historyUnreadable = true
        lab.restartAssistant()
        log.check("IC45 the same across a restart: recovery settles the receipt from the saved reply, although the phone had acknowledged the reply",
                  ledger(lab).contains("\"mid\":\"c4\",\"carrier\":false,\"state\":\"settled\",\"outcome\":{\"k\":\"result\",\"ok\":true,\"code\":\"done\"}")
                      && lab.assistant.effectRuns["c4"] == 1)
        lab.assistant.historyUnreadable = false
        lab.advance(60)
        log.check("IC45 and nothing of it runs again", lab.assistant.effectRuns["c4"] == 1 && phone.machine.unanswered == 0 && lab.assistant.texts == ["held before", "held again"])
        // A sign-in address typed as text.
        let runsBefore = lab.assistant.effectRuns.count
        let historyBefore = lab.assistant.history.count
        lab.say("signin:http://localhost:1455/auth/callback?code=synthetic")
        log.check("IC46 a text the host takes as a sign-in address becomes an effect: settled 'signin', run once, no carrier, not a message",
                  lab.assistant.effectRuns.count == runsBefore + 1 && phone.outcomes.last?.state == "signin" && lab.assistant.texts == ["held before", "held again"]
                      && lab.assistant.history.count == historyBefore && lab.assistant.machine.removalGate() == .clear)
    }

    private static func incomingShapes(_ log: CheckLog) {
        let lab = Lab("ic-shapes")
        lab.pair()
        let key = try? ControlMessage(.keyAdd, [.text("id", "k1"), .text("provider", "openrouter"), .text("key", "sk-or-synthetic")])
        let before = ledger(lab)
        if let key { lab.inject(LinkEnvelope(body: .control(key), sentAt: lab.now, messageID: "k1", number: 1, generation: 0)) }
        log.check("IC47 a request that carries a secret is refused in the numbered stream: no receipt, not handed on",
                  lab.assistant.processed.isEmpty && lab.assistant.count(.refusedShape) == 1 && ledger(lab) == before)
        lab.inject(LinkEnvelope(body: .chat("no number"), sentAt: lab.now))
        log.check("IC48 a text without a number is refused", lab.assistant.processed.isEmpty && lab.assistant.count(.refusedShape) == 2)
        lab.inject(LinkEnvelope(body: .chat("no generation"), sentAt: lab.now, messageID: "m", number: 1))
        log.check("IC49 a numbered item that does not name its generation is refused", lab.assistant.processed.isEmpty && lab.assistant.count(.refusedShape) == 3)
        lab.inject(item(lab, "ephemeral", number: 1, id: "e1"), stored: false)
        log.check("IC50 a numbered item in an ephemeral wrap is refused", lab.assistant.processed.isEmpty && lab.assistant.count(.refusedShape) == 4)
        lab.inject(Lab.command("c9"))
        log.check("IC51 a numbered request type without a number is refused", lab.assistant.processed.isEmpty && lab.assistant.count(.refusedShape) == 5)
        if let result = try? ControlMessage(.result, [.text("id", "r"), .flag("ok", true), .text("code", "done"), .init("lines", .array([]))]) {
            lab.inject(LinkEnvelope(body: .control(result), sentAt: lab.now, messageID: "r1", number: 1, generation: 0))
        }
        log.check("IC52 a type only the assistant transmits is refused from a phone", lab.assistant.processed.isEmpty && lab.assistant.count(.refusedShape) == 6)
        lab.say("bene")
        log.check("IC53 after all that the first real item is number 1", lab.assistant.texts == ["bene"] && ledger(lab).contains("\"accepted\":1,\"admitted\":1"))
    }

    private static func incomingGenerations(_ log: CheckLog) {
        let lab = Lab("ic-generations")
        let phone = lab.phones[0]
        lab.pair()
        lab.say("uno")
        lab.say("due")
        lab.assistant.holdCarriers = true
        lab.say("held")
        log.refused("IC54 a wipe refuses while a handler is alive", LinkFailure.busy) {
            _ = try lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy)
        }
        lab.assistant.release(lab)
        // The phone is away, with something queued, while the assistant is wiped.
        lab.cut(1)
        phone.run((try? phone.machine.compose(.chat("queued under generation 0"), now: lab.now, entropy: &lab.entropy)) ?? [], lab)
        lab.assistant.disk.order = []
        _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
        log.check("IC55 a wipe raises the generation and saves it, with the cutoffs, before anything is deleted",
                  lab.assistant.machine.wipeGeneration == 1 && lab.assistant.disk.order.first == .pairings
                      && lab.assistant.disk.text(.pairings).contains("\"wipe\":1") && ledger(lab).contains("\"gen\":1,\"accepted\":0,\"admitted\":0,\"receipts\":[]"))
        lab.inject(item(lab, "old generation", number: 4, id: "o4", generation: 0))
        log.check("IC56 an item numbered under the old generation is refused as stale: no receipt, never relabelled",
                  lab.assistant.texts.count == 3 && lab.assistant.count(.staleGeneration) == 1 && ledger(lab).contains("\"admitted\":0"))
        lab.inject(item(lab, "from the future", number: 1, id: "f1", generation: 2))
        log.check("IC57 so is one that names a generation that does not exist yet", lab.assistant.texts.count == 3 && lab.assistant.count(.staleGeneration) == 2)
        lab.mend(1)
        lab.session()
        log.check("IC58 the phone learns of the wipe in its session, erases, and throws away what it had queued under the old generation",
                  phone.erased == 1 && phone.machine.wipeGeneration == 1 && phone.machine.unanswered == 0)
        lab.say("primo dopo")
        log.check("IC59 its first item after the wipe is number 1 of the new generation: no gap",
                  lab.assistant.texts.last == "primo dopo" && ledger(lab).contains("\"gen\":1,\"accepted\":1,\"admitted\":1"))
        // Several wipes while the phone is away.
        lab.cut(1)
        for _ in 0..<3 { _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab) }
        lab.mend(1)
        lab.session()
        lab.say("dopo tre")
        log.check("IC60 a phone that returns several wipes later starts at number 1 of the latest generation",
                  phone.machine.wipeGeneration == 4 && phone.erased == 2 && lab.assistant.texts.last == "dopo tre"
                      && ledger(lab).contains("\"gen\":4,\"accepted\":1,\"admitted\":1") && lab.assistant.machine.device(0).wipeAcknowledged == 4)
        // A delayed acknowledgement of an earlier wipe.
        let stale = try? ControlMessage(.reconcile, [.text("echo", String(repeating: "0", count: 32)), .number("have", 0), .number("wipe", 2)])
        lab.inject(stale)
        log.check("IC61 a delayed sync that acknowledges an earlier wipe is harmless: nothing changes",
                  lab.assistant.machine.device(0).wipeAcknowledged == 4 && lab.assistant.count(.staleReconcile) >= 1)
    }

    private static func incomingParts(_ log: CheckLog) {
        let lab = Lab("ic-parts")
        let phone = lab.phones[0]
        lab.pair()
        let long = String(repeating: "Parte di un testo lungo. ", count: 1_300)
        // The process dies after the first part was admitted.
        var parts = 0
        lab.assistant.watch = { _ in }
        lab.carries = { end, _ in
            if end == 1 { parts += 1 }
            return true
        }
        lab.cut(0)
        lab.say(long)
        let sent = parts
        lab.carries = { _, _ in true }
        lab.mend(0)
        log.check("IC62 a text in \(sent) parts is one item with \(sent) receipts, settled together",
                  sent >= 2 && lab.assistant.texts.count == 1 && lab.assistant.processed.last?.receipts.count == sent
                      && ledger(lab).contains("\"accepted\":\(sent),\"admitted\":\(sent),\"receipts\":[]"))
        // A crash in the middle of a group.
        lab.cut(0)
        lab.say(long + " bis")
        lab.assistant.disk.crashAt = lab.assistant.disk.points + 2
        lab.mend(0)
        log.check("IC63 a crash after the first part of a group was admitted leaves no half text", lab.assistant.texts.allSatisfy { $0.utf8.count >= long.utf8.count })
        lab.advance(5)
        lab.advance(15)
        log.check("IC64 the parts are resent, looked up, and the whole text is accepted once",
                  lab.assistant.texts.count == 2 && sameBytes(lab.assistant.texts.last, long + " bis") && phone.machine.unanswered == 0,
                  "texts \(lab.assistant.texts.count) unanswered \(phone.machine.unanswered) lookups \(lab.assistant.lookups)")
        // A part that does not continue its group.
        let next = Int64(2 * sent) + 1
        lab.inject(LinkEnvelope(body: .chat("b"), sentAt: lab.now, messageID: "g1", number: next, generation: 0, part: .init(index: 2, count: 2, group: "g1")))
        let refusal = Lab.controls(lab.assistant.transmitted, .ack).last
        log.check("IC65 a part that opens no group is refused for good, and the phone is told why",
                  sameBytes(refusal?.text("mid"), "g1") && sameBytes(refusal?.text("state"), "refused") && sameBytes(refusal?.text("code"), "parts")
                      && refusal?.number("seq") == next && ledger(lab).contains("\"accepted\":\(next)") && lab.assistant.texts.count == 2)
        lab.inject(LinkEnvelope(body: .chat("a"), sentAt: lab.now, messageID: "g2", number: next + 1, generation: 0, part: .init(index: 1, count: 2, group: "g2")))
        lab.inject(item(lab, "in between", number: next + 2, id: "plain"))
        log.check("IC66 an ordinary item in the middle of a group ends the group: its part is refused, the item is accepted",
                  lab.assistant.texts.last == "in between" && ledger(lab).contains("\"accepted\":\(next + 2)"))
    }
}
