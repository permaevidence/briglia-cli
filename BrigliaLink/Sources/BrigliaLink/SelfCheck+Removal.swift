/// Removing a phone on the computer, plain and with "erase" (stage S6;
/// plan §5.4 and §29). A plain removal is what it was: one farewell, best
/// effort, and the chat stays on the phone. "Remove and erase" owes the
/// phone an erase of its chat for as long as its key is remembered.
extension BrigliaLinkSelfCheck {
    static func checkRemoval(_ log: CheckLog) {
        removalPlain(log)
        removalErase(log)
        removalEraseLost(log)
        removalEraseOutlives(log)
        removalPhoneSave(log)
        removalDocument(log)
        removalSamePhoneAgain(log)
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
        log.check("RE2 a plain removal writes no erase list: the pairings file has the members it always had",
                  !lab.assistant.disk.text(.pairings).contains("\"erase\"") && lab.assistant.machine.erasuresOwed.isEmpty)
        // The removed key is heard again (its app never got the farewell
        // and repeats a hello): an unknown sender, no answer.
        let before = lab.assistant.transmitted.count
        lab.inject(try? ControlMessage(.hello, [.text("n", "00112233445566778899aabbccddeeff"), .number("s", 9)]), stored: false)
        let gate = lab.assistant.machine
        log.check("RE3 a key that was removed without erase and is heard again is an unknown sender: its wrap is not opened and nothing is transmitted to it",
                  lab.assistant.transmitted.count == before && lab.assistant.count(.removedHeard) == 0
                      && !gate.admitsSigner(phone.key, now: lab.now),
                  "transmitted \(lab.assistant.transmitted.count - before) heard \(lab.assistant.count(.removedHeard))")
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
                      && lab.assistant.machine.erasuresOwed.map { $0.hex } == [phone.key.hex]
                      && lab.assistant.disk.text(.pairings).contains("\"erase\":[\"" + phone.key.hex + "\"]"))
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
                  lab.assistant.machine.erasuresOwed.map { $0.hex } == [phone.key.hex] && other.machine.currentPhase == .paired)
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
        let other = String(repeating: "cd", count: 32)
        func loads(_ text: String) -> Bool { (try? PairingsDocument(bytes: Array(text.utf8))) != nil }
        let head = "{\"v\":1,\"wipe\":0,\"pairings\":1,\"devices\":[],\"retired\":[\"" + key + "\"]"
        log.check("RE13 a pairings file written before this stage (no erase list) loads, and one with a retired key in the list loads",
                  loads(head + "}") && loads(head + ",\"erase\":[\"" + key + "\"]}"))
        log.check("RE14 an erase list that is empty, names a key twice, or names a key that is not retired is refused",
                  !loads(head + ",\"erase\":[]}") && !loads(head + ",\"erase\":[\"" + key + "\",\"" + key + "\"]}")
                      && !loads(head + ",\"erase\":[\"" + other + "\"]}"))
        var document = PairingsDocument()
        document.retired = [key]
        document.erasing = [key]
        let again = try? PairingsDocument(bytes: document.encoded())
        log.check("RE15 the erase list is read back as it was written", again?.erasing == [key] && again?.retired == [key])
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
