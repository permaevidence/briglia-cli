/// Removing a phone on the computer, plain and with "erase", and the
/// phone's own "forget" (stage S6; plan §5.4 and §29). A plain removal
/// leaves the chat on the phone; "Remove and erase" asks the phone to erase
/// it. Either is told again when the removed key is heard, for 30 days
/// from the removal. A phone that forgets the assistant keeps its chat
/// unless the app says otherwise, and is owed nothing.
extension BrigliaLinkSelfCheck {
    static func checkRemoval(_ log: CheckLog) {
        removalPlain(log)
        removalErase(log)
        removalEraseLost(log)
        removalEraseOutlives(log)
        removalPhoneSave(log)
        removalDocument(log)
        removalSamePhoneAgain(log)
        removalPlainLost(log)
        removalEnds(log)
        removalForget(log)
        removalSaveFails(log)
        removalPins(log)
    }

    private static func removed(_ lab: Lab, _ index: Int = 0, erase: Bool) {
        let key = lab.phones[index].key
        _ = try? lab.assistant.run(lab.assistant.machine.unpair(key, erase: erase, now: lab.now), lab)
        lab.settle()
    }

    private static func farewells(_ lab: Lab) -> [ControlMessage] { Lab.controls(lab.assistant.transmitted, .unpaired) }

    private static func removalPlain(_ log: CheckLog) {
        let lab = Lab("re-plain")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("uno")
        removed(lab, erase: false)
        log.check("RE1 a plain removal: one farewell with no field, the phone is unpaired, it is not told to erase and its chat stays",
                  farewells(lab).count == 1 && farewells(lab)[0].encoded() == "{\"t\":\"unpaired\"}" && phone.unpairedCount == 1
                      && phone.machine.currentPhase == .unpaired && phone.eraseAsked == 0 && phone.stored == ["uno"] && !phone.machine.mustErase,
                  "farewells \(farewells(lab).map { $0.encoded() }) erase \(phone.eraseAsked) stored \(phone.stored)")
        let file = lab.assistant.disk.text(.pairings)
        log.check("RE2 a plain removal is recorded with its time and without the erase flag; no erase is owed",
                  file.contains("\"removed\":[{\"key\":\"" + phone.key.hex + "\",\"at\":" + String(lab.now.seconds) + "}]")
                      && !file.contains("\"erase\"") && lab.assistant.machine.erasuresOwed(now: lab.now).isEmpty
                      && lab.assistant.machine.hasRemovedToTell(now: lab.now), file)
        // The removed key is heard again (as if its app never got the
        // farewell and repeats a hello): inside the spacing nothing, after
        // it the same plain farewell, and nothing it sent is read.
        let hello = try? ControlMessage(.hello, [.text("n", "00112233445566778899aabbccddeeff"), .number("s", 9)])
        let processed = lab.assistant.processed.count
        lab.inject(hello, stored: false)
        let inside = farewells(lab).count
        lab.advance(AssistantLink.farewellSpacingSeconds + 1)
        lab.inject(hello, stored: false)
        log.check("RE3 a key that was removed without erase and is heard again is told again, with the same plain farewell, at most once in the spacing; nothing it sent is read",
                  inside == 1 && farewells(lab).count == 2 && farewells(lab)[1].encoded() == "{\"t\":\"unpaired\"}"
                      && lab.assistant.count(.removedHeard) == 2 && lab.assistant.processed.count == processed
                      && lab.assistant.machine.admitsSigner(phone.key, now: lab.now) && phone.eraseAsked == 0,
                  "inside \(inside) farewells \(farewells(lab).map { $0.encoded() }) heard \(lab.assistant.count(.removedHeard))")
    }

    /// A plain removal whose farewell was lost: the phone learns it when
    /// it is next heard, and keeps its chat.
    private static func removalPlainLost(_ log: CheckLog) {
        let lab = Lab("re-plain-lost")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("uno")
        lab.cut(1)
        var dropped = 0
        lab.passes = { end, transmission in
            guard end == 0, Lab.isControl(transmission, .unpaired), dropped < 1 else { return true }
            dropped += 1
            return false
        }
        removed(lab, erase: false)
        lab.mend(1)
        let still = phone.machine.currentPhase == .paired
        lab.advance(AssistantLink.farewellSpacingSeconds + 1)
        lab.session()
        log.check("RE19 a plain removal whose farewell was lost: the phone that is heard later is told, is unpaired, and keeps its chat (no erase is asked)",
                  dropped == 1 && still && farewells(lab).count == 2 && phone.machine.currentPhase == .unpaired && phone.unpairedCount == 1
                      && phone.eraseAsked == 0 && phone.stored == ["uno"] && !phone.machine.mustErase,
                  "dropped \(dropped) still \(still) farewells \(farewells(lab).count) phase \(phone.machine.currentPhase) stored \(phone.stored)")
    }

    /// A record ends 30 days after the removal, and leaves the file at the
    /// next removal; the oldest retired key takes its record with it.
    private static func removalEnds(_ log: CheckLog) {
        let lab = Lab("re-ends", phones: 2)
        let phone = lab.phones[0]
        lab.pair(0)
        lab.pair(1, name: "iPad")
        lab.cut(1)
        var dropped = 0
        lab.passes = { end, transmission in
            guard end == 0, Lab.isControl(transmission, .unpaired) else { return true }
            dropped += 1
            return false
        }
        removed(lab, 0, erase: true)
        let hello = try? ControlMessage(.hello, [.text("n", "00112233445566778899aabbccddeeff"), .number("s", 9)])
        lab.advance(AssistantLink.retentionSeconds - 10)
        lab.inject(hello, stored: false)
        let late = farewells(lab).count
        let owedLate = lab.assistant.machine.erasuresOwed(now: lab.now).count
        lab.advance(11)
        let heard = lab.assistant.count(.removedHeard)
        lab.inject(hello, stored: false)
        log.check("RE20 thirty days after the removal the record has ended: ten seconds before, the key is still told; after, it is an unknown sender, its wrap is not opened, and no erase is owed",
                  late == 2 && owedLate == 1 && farewells(lab).count == 2 && lab.assistant.count(.removedHeard) == heard
                      && !lab.assistant.machine.admitsSigner(phone.key, now: lab.now)
                      && lab.assistant.machine.erasuresOwed(now: lab.now).isEmpty && !lab.assistant.machine.hasRemovedToTell(now: lab.now)
                      && !lab.assistant.machine.knows(phone.key, now: lab.now),
                  "late \(late) owed \(owedLate) farewells \(farewells(lab).count) heard \(lab.assistant.count(.removedHeard) - heard)")
        let before = lab.assistant.disk.text(.pairings)
        removed(lab, 1, erase: false)
        let after = lab.assistant.disk.text(.pairings)
        log.check("RE21 a record that ended stays in the file until the next removal, which drops it: no save is made for it alone",
                  before.contains("\"key\":\"" + phone.key.hex + "\",\"at\"") && !after.contains("\"key\":\"" + phone.key.hex + "\",\"at\"")
                      && after.contains("\"removed\":[{\"key\":\"" + lab.phones[1].key.hex + "\""), after)
        // The retired list keeps the newest 256 keys: the record of a key
        // that leaves it leaves with it.
        let full = Lab("re-ends-256")
        full.pair()
        var seeded = full.assistant.machine.pairings
        let old = (0..<PairingsDocument.maximumRetired).map { index in String(repeating: "0", count: 60) + String(format: "%04x", index + 1) }
        seeded.retired = old
        seeded.removed = [RemovedRecord(key: old[0], erase: true, at: full.now.seconds), RemovedRecord(key: old[1], erase: true, at: full.now.seconds)]
        full.assistant.machine.pairings = seeded
        removed(full, erase: true)
        let kept = full.assistant.machine.pairings
        log.check("RE22 the 257th removal: the oldest retired key leaves the list and its record goes with it; the others stay",
                  kept.retired.count == PairingsDocument.maximumRetired && !LinkText.list(kept.retired, has: old[0])
                      && kept.removed.map { $0.key } == [old[1], full.phones[0].key.hex]
                      && (try? PairingsDocument(bytes: kept.encoded())) != nil,
                  "retired \(kept.retired.count) removed \(kept.removed.map { String($0.key.suffix(4)) })")
        // The spacing is counted on the host's clock; one that went back
        // does not hold a farewell off.
        let back = Lab("re-ends-clock")
        back.pair()
        back.cut(1)
        back.passes = { end, transmission in !(end == 0 && Lab.isControl(transmission, .unpaired)) }
        removed(back, erase: true)
        back.now = LinkTime(seconds: back.now.seconds - 3_600)
        back.inject(hello, stored: false)
        log.check("RE23 the clock went back an hour after the removal: the removed key that is heard is told at once, not an hour later",
                  farewells(back).count == 2, "farewells \(farewells(back).count)")
    }

    /// The phone's own "forget": a disconnect. The chat stays unless the
    /// app asks for the erase; an erase that is already owed stays owed.
    private static func removalForget(_ log: CheckLog) {
        let lab = Lab("re-forget")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("uno")
        let saves = phone.disk.points
        phone.run(phone.machine.forget(now: lab.now), lab)
        lab.settle()
        let file = phone.disk.text(.app)
        log.check("RE24 'forget' by itself is a disconnect: one save ends the pairing, no erase is owed or asked, and the chat stays on the phone",
                  phone.machine.currentPhase == .unpaired && phone.unpairedCount == 1 && phone.disk.points == saves + 1
                      && file.contains("\"paired\":false") && file.contains("\"erase\":[]") && !phone.machine.mustErase
                      && phone.eraseAsked == 0 && phone.erased == 0 && phone.stored == ["uno"],
                  "phase \(phone.machine.currentPhase) saves \(phone.disk.points - saves) asked \(phone.eraseAsked) stored \(phone.stored) \(file)")
        let pairings = lab.assistant.disk.text(.pairings)
        let hello = try? ControlMessage(.hello, [.text("n", "00112233445566778899aabbccddeeff"), .number("s", 9)])
        let sent = lab.assistant.transmitted.count
        lab.advance(AssistantLink.farewellSpacingSeconds + 1)
        lab.inject(hello, stored: false)
        log.check("RE25 a phone that left by itself is owed nothing: no record is written for it, and its key heard again is an unknown sender whose wrap is not opened",
                  lab.assistant.machine.devices.isEmpty && !pairings.contains("\"removed\"") && !lab.assistant.machine.hasRemovedToTell(now: lab.now)
                      && !lab.assistant.machine.admitsSigner(phone.key, now: lab.now) && lab.assistant.transmitted.count == sent
                      && lab.assistant.count(.removedHeard) == 0,
                  "devices \(lab.assistant.machine.devices.count) sent \(lab.assistant.transmitted.count - sent) \(pairings)")
        log.check("RE30 the key of a phone that left by itself is never paired again, also with the right secret: the retired list refuses it, and the secret is not spent",
                  !lab.pair() && lab.assistant.machine.devices.isEmpty && lab.assistant.count(.pairClosed) == 1
                      && lab.assistant.machine.pairingIsOpen(now: lab.now) && phone.machine.currentPhase != .paired,
                  "devices \(lab.assistant.machine.devices.count) closed \(lab.assistant.count(.pairClosed))")
        // The app's explicit "forget and delete the chat".
        let wiped = Lab("re-forget-erase")
        let second = wiped.phones[0]
        wiped.pair()
        wiped.post("uno")
        second.run(second.machine.forget(erase: true, now: wiped.now), wiped)
        wiped.settle()
        log.check("RE26 'forget' with erase (the app's own 'forget and delete the chat'): the pairing ends and the chat is erased once",
                  second.machine.currentPhase == .unpaired && second.erased == 1 && second.stored.isEmpty && !second.machine.mustErase,
                  "phase \(second.machine.currentPhase) erased \(second.erased) stored \(second.stored)")
        // An erase the computer ordered, which the app has not carried out
        // yet, and then a plain forget: the erase is still owed.
        let owed = Lab("re-forget-owed")
        let third = owed.phones[0]
        owed.pair()
        owed.post("uno")
        third.holdErase = true
        removed(owed, erase: true)
        let held = third.machine.mustErase && third.machine.currentPhase == .unpaired && third.erased == 0
        third.run(third.machine.forget(now: owed.now), owed)
        owed.settle()
        let after = third.machine.mustErase && third.disk.text(.app).contains("\"erase\":[\"" + owed.assistant.secret.publicKey.hex + "\"]")
        third.holdErase = false
        third.run(third.machine.start(), owed)
        owed.settle()
        log.check("RE27 an erase the computer ordered is not cancelled by a plain 'forget': it is still owed after it, and is carried out",
                  held && after && third.erased == 1 && third.stored.isEmpty && !third.machine.mustErase,
                  "held \(held) after \(after) erased \(third.erased) stored \(third.stored)")
    }

    /// The removal's own save fails: nothing is recorded that the file
    /// does not say, and what the file says is told after a restart.
    private static func removalSaveFails(_ log: CheckLog) {
        let hello = try? ControlMessage(.hello, [.text("n", "00112233445566778899aabbccddeeff"), .number("s", 9)])
        for fault in [LabDisk.Fault.before, .after] {
            let lab = Lab("re-save-\(fault)")
            let phone = lab.phones[0]
            lab.pair()
            lab.cut(1)
            lab.assistant.disk.failNext = [(.pairings, fault)]
            let threw = (try? lab.assistant.machine.unpair(phone.key, erase: true, now: lab.now)) == nil
            let nothingSent = farewells(lab).isEmpty
            lab.restartAssistant()
            lab.advance(AssistantLink.farewellSpacingSeconds + 1)
            lab.inject(hello, stored: false)
            let took = fault == .after
            log.check("RE31 the save of a removal reports a failure (the file \(took ? "was replaced" : "is as it was")): the removal is refused and no farewell is made from memory; after a restart the file decides: \(took ? "the phone is removed, its record is there, and it is told when it is heard" : "the phone is still paired and nothing is recorded")",
                      threw && nothingSent && lab.assistant.machine.devices.count == (took ? 0 : 1)
                          && lab.assistant.machine.erasuresOwed(now: lab.now).count == (took ? 1 : 0)
                          && (took ? !farewells(lab).isEmpty && farewells(lab).allSatisfy { $0.flag("erase") == true } : farewells(lab).isEmpty)
                          && (took ? lab.assistant.count(.removedHeard) >= 1 : lab.assistant.count(.removedHeard) == 0),
                      "threw \(threw) sent \(!nothingSent) devices \(lab.assistant.machine.devices.count) owed \(lab.assistant.machine.erasuresOwed(now: lab.now).count) farewells \(farewells(lab).count)")
        }
    }

    /// The bytes: a plain farewell is what it was before this stage.
    private static func removalPins(_ log: CheckLog) {
        let plain = try? ControlMessage(.unpaired)
        let erase = try? ControlMessage(.unpaired, [.flag("erase", true)])
        log.check("RE28 pinned: a plain farewell is the 16 bytes it was before this stage and travels as before (a stored wrap from the assistant, outside the numbered stream; never from a phone)",
                  plain.map { Array($0.encoded().utf8) } == [123, 34, 116, 34, 58, 34, 117, 110, 112, 97, 105, 114, 101, 100, 34, 125]
                      && plain?.transport(sentBy: .assistant) == .durable && plain?.transport(sentBy: .phone) == nil
                      && (try? ControlMessage(content: "{\"t\":\"unpaired\"}"))?.type == .unpaired,
                  "\(plain?.encoded() ?? "nil")")
        log.check("RE28b the farewell with erase adds the one member and travels the same way",
                  erase?.encoded() == "{\"t\":\"unpaired\",\"erase\":true}" && erase?.transport(sentBy: .assistant) == .durable,
                  "\(erase?.encoded() ?? "nil")")
        let off = try? ControlMessage(content: "{\"t\":\"unpaired\",\"erase\":false}")
        log.check("RE29 a farewell that says erase false (the assistant never writes it) is read, and is a plain removal; any other member, or erase that is not a flag, is refused",
                  off != nil && off?.flag("erase") == false
                      && (try? ControlMessage(content: "{\"t\":\"unpaired\",\"erase\":1}")) == nil
                      && (try? ControlMessage(content: "{\"t\":\"unpaired\",\"wipe\":true}")) == nil
                      && (try? ControlMessage(content: "{\"t\":\"unpair\",\"erase\":true}")) == nil)
    }

    private static func removalErase(_ log: CheckLog) {
        let lab = Lab("re-erase", phones: 2)
        let phone = lab.phones[0]
        lab.pair(0)
        lab.pair(1, name: "iPad")
        lab.post("uno")
        removed(lab, 0, erase: true)
        log.check("RE4 remove and erase: the farewell says erase, the phone is unpaired and erases its chat once",
                  farewells(lab).count == 1 && farewells(lab)[0].flag("erase") == true && phone.unpairedCount == 1 && phone.erased == 1
                      && phone.stored.isEmpty && phone.machine.currentPhase == .unpaired && !phone.machine.mustErase,
                  "farewells \(farewells(lab).map { $0.encoded() }) erased \(phone.erased) stored \(phone.stored)")
        log.check("RE5 the other phone keeps its pairing and its chat, and the erase is recorded for the removed key only",
                  lab.phones[1].erased == 0 && lab.phones[1].stored == ["uno"] && lab.phones[1].machine.currentPhase == .paired
                      && lab.assistant.machine.devices.count == 1
                      && lab.assistant.machine.erasuresOwed(now: lab.now).map { $0.hex } == [phone.key.hex]
                      && lab.assistant.disk.text(.pairings).contains(
                          "\"removed\":[{\"key\":\"" + phone.key.hex + "\",\"at\":" + String(lab.now.seconds) + ",\"erase\":true}]"),
                  lab.assistant.disk.text(.pairings))
    }

    /// The farewell is lost (the phone was away longer than a relay keeps
    /// a wrap): the phone is told again when it is heard.
    private static func removalEraseLost(_ log: CheckLog) {
        let lab = Lab("re-lost")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("uno")
        lab.cut(1)
        var dropped = 0
        lab.passes = { end, transmission in
            guard end == 0, Lab.isControl(transmission, .unpaired), dropped < 2 else { return true }
            dropped += 1
            return false
        }
        removed(lab, erase: true)
        lab.mend(1)
        log.check("RE6 the farewell was lost: the phone still believes it is paired and has erased nothing",
                  dropped == 1 && phone.machine.currentPhase == .paired && phone.erased == 0 && phone.stored == ["uno"])
        // It opens a session inside the spacing: heard, counted, not told again yet.
        lab.session()
        log.check("RE7 heard inside the spacing: counted, and no second farewell is made",
                  lab.assistant.count(.removedHeard) >= 1 && farewells(lab).count == 1 && phone.erased == 0,
                  "heard \(lab.assistant.count(.removedHeard)) farewells \(farewells(lab).count)")
        // After the spacing it is told again; that one is lost too.
        lab.advance(AssistantLink.farewellSpacingSeconds + 1)
        lab.session()
        log.check("RE8 heard after the spacing: told again (and that farewell is lost as well)",
                  farewells(lab).count == 2 && dropped == 2 && phone.erased == 0, "farewells \(farewells(lab).count) dropped \(dropped)")
        let processed = lab.assistant.processed.count
        lab.advance(AssistantLink.farewellSpacingSeconds + 1)
        lab.say("letto da nessuno")
        log.check("RE9 told a third time, the phone is unpaired and erases; nothing the removed key sent was read or answered as a phone's",
                  farewells(lab).count == 3 && phone.erased == 1 && phone.stored.isEmpty && phone.machine.currentPhase == .unpaired
                      && lab.assistant.processed.count == processed && lab.assistant.texts.isEmpty,
                  "farewells \(farewells(lab).count) erased \(phone.erased) phase \(phone.machine.currentPhase) processed \(lab.assistant.processed.count - processed)")
    }

    /// The duty outlives a restart of the assistant and another pairing;
    /// the removed key is never paired again.
    private static func removalEraseOutlives(_ log: CheckLog) {
        let lab = Lab("re-outlives")
        let phone = lab.phones[0]
        lab.pair()
        lab.cut(1)
        var dropped = 0
        lab.passes = { end, transmission in
            guard end == 0, Lab.isControl(transmission, .unpaired), dropped < 1 else { return true }
            dropped += 1
            return false
        }
        removed(lab, erase: true)
        lab.restartAssistant()
        let other = lab.addPhone(label: "re-outlives-other")
        lab.pair(1, name: "iPad")
        log.check("RE10 after a restart of the assistant and another pairing the erase is still owed to the removed key",
                  lab.assistant.machine.erasuresOwed(now: lab.now).map { $0.hex } == [phone.key.hex] && other.machine.currentPhase == .paired)
        // The removed phone tries the open secret of a new pairing: it is
        // told to erase, not paired.
        guard let secret = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy) else {
            log.check("RE11 a pairing can be opened", false)
            return
        }
        lab.mend(1)
        lab.inject(try? ControlMessage(.pairRequest, [
            .text("secret", LinkBase64URL.encode(secret)), .text("name", "again"), .text("app", "1.0"), .text("platform", "sim"),
        ]))
        log.check("RE11 the removed key offers the open secret of a later pairing: it is not paired, the secret is not spent, and it is told to erase",
                  lab.assistant.machine.devices.count == 1 && lab.assistant.machine.pairingIsOpen(now: lab.now) && phone.erased == 1
                      && phone.machine.currentPhase == .unpaired,
                  "devices \(lab.assistant.machine.devices.count) erased \(phone.erased) phase \(phone.machine.currentPhase)")
    }

    /// The phone dies as it saves the end of the pairing with the duty.
    private static func removalPhoneSave(_ log: CheckLog) {
        for fault in [LabDisk.Fault.after, .before] {
            let lab = Lab("re-phone-save-\(fault)")
            let phone = lab.phones[0]
            lab.pair()
            lab.post("uno")
            phone.disk.crashAt = phone.disk.points + 1
            phone.disk.crashFault = fault
            removed(lab, erase: true)
            lab.advance(AssistantLink.farewellSpacingSeconds + 1)
            lab.advance(AssistantLink.farewellSpacingSeconds + 1)
            log.check("RE12 the phone dies as it saves the removal with the duty (the save \(fault == .after ? "took" : "did not take") effect): after its restart the chat is erased and the pairing is over",
                      phone.erased == 1 && phone.stored.isEmpty && phone.machine.currentPhase == .unpaired && !phone.machine.mustErase,
                      "erased \(phone.erased) stored \(phone.stored) phase \(phone.machine.currentPhase) duty \(phone.machine.mustErase)")
        }
    }

    /// What the reader of the pairings file takes for an erase list.
    private static func removalDocument(_ log: CheckLog) {
        let key = String(repeating: "ab", count: 32)
        // (A record's key is read as a key: a second one that is a point
        // of the curve, the generator's x.)
        let other = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        func loads(_ text: String) -> Bool { (try? PairingsDocument(bytes: Array(text.utf8))) != nil }
        let head = "{\"v\":1,\"wipe\":0,\"pairings\":1,\"devices\":[],\"retired\":[\"" + key + "\"]"
        func record(_ key: String, _ rest: String = "") -> String { "{\"key\":\"" + key + "\",\"at\":1800000000" + rest + "}" }
        log.check("RE13 a pairings file written before this stage (no list of removed phones) loads, and one with a record of a retired key loads, with and without erase",
                  loads(head + "}") && loads(head + ",\"removed\":[" + record(key) + "]}")
                      && loads(head + ",\"removed\":[" + record(key, ",\"erase\":true") + "]}"))
        log.check("RE14 a list of removed phones that is empty, names a key twice, names a key that is not retired, has no time, says erase false, or has a member it does not know is refused; so is the list of bare keys an unreleased build of this stage wrote",
                  !loads(head + ",\"removed\":[]}") && !loads(head + ",\"removed\":[" + record(key) + "," + record(key) + "]}")
                      && !loads(head + ",\"removed\":[" + record(other) + "]}")
                      && !loads(head + ",\"removed\":[{\"key\":\"" + key + "\"}]}")
                      && !loads(head + ",\"removed\":[" + record(key, ",\"erase\":false") + "]}")
                      && !loads(head + ",\"removed\":[" + record(key, ",\"told\":1") + "]}")
                      && !loads(head + ",\"erase\":[\"" + key + "\"]}"))
        var document = PairingsDocument()
        document.retired = [key, other]
        document.removed = [RemovedRecord(key: key, erase: true, at: 1_800_000_000), RemovedRecord(key: other, erase: false, at: 1_800_000_100)]
        let again = try? PairingsDocument(bytes: document.encoded())
        log.check("RE15 the list of removed phones is read back as it was written", again?.removed == document.removed && again?.retired == [key, other],
                  String(decoding: document.encoded(), as: UTF8.self))
    }

    /// The same phone is paired again with the same assistant after a
    /// plain removal: the assistant's key is the one it knew, its own
    /// chat store was never touched, and the new pairing starts at 1.
    private static func removalSamePhoneAgain(_ log: CheckLog) {
        let lab = Lab("re-again")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("uno")
        let assistantBefore = phone.machine.assistant?.hex
        // The phone is away when the user types: the item waits.
        lab.cut(1)
        lab.say("non ancora risposto")
        let waiting = phone.machine.unansweredItemIDs
        lab.mend(1)
        lab.session()
        log.check("RE16 the app can ask which of its items the assistant has not answered: the one that waits, once, by its id; none once it is answered",
                  waiting.count == 1 && phone.machine.unanswered == 0 && phone.machine.unansweredItemIDs.isEmpty
                      && !phone.states(of: waiting.first ?? "").isEmpty,
                  "waiting \(waiting) unanswered \(phone.machine.unanswered) states \(phone.states(of: waiting.first ?? ""))")
        removed(lab, erase: false)
        _ = phone.newKey(label: "re-again-second-key")
        lab.plugIn(1)
        let paired = lab.pair()
        lab.post("due")
        log.check("RE17 the same phone, a new key, the same assistant: paired, the assistant's key is the one the phone knew, nothing was erased, and the new stream starts at 1",
                  paired && phone.machine.assistant?.hex == assistantBefore && assistantBefore == lab.assistant.secret.publicKey.hex
                      && phone.erased == 0 && phone.shown.last?.number == 1 && phone.shown.last?.text == "due"
                      && lab.assistant.machine.devices.count == 1 && lab.assistant.machine.devices[0].counter == 1,
                  "paired \(paired) erased \(phone.erased) last \(String(describing: phone.shown.last))")
        log.check("RE18 nothing written for the removed pairing reaches the new one: the outgoing log holds the one entry made since",
                  lab.assistant.machine.outbox.entries.count <= 1 && phone.shown.filter { $0.text == "uno" }.count == 1)
    }
}
