/// Removing a phone on the computer, plain and with "erase", and the
/// phone's own "forget" (stage S6; plan §5.4 and §29). A plain removal
/// leaves the chat on the phone; "Remove and erase" asks the phone to erase
/// it. Either is told again when the removed key is heard, for 30 days
/// from the removal. A phone that forgets the assistant keeps its chat
/// unless the app says otherwise, and is owed nothing. A farewell ends
/// whatever the phone's file holds for the assistant: a pairing, or a
/// request to be paired whose answer never arrived (the assistant commits
/// a pairing before the phone has its `pair_ok`).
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
        removalWhilePairing(log)
        removalWhilePairingFails(log)
        removalAfterUnansweredPairing(log)
        removalForgetWhilePairing(log)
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
            // (The call is made directly and it throws: it returns nothing
            // that could be transmitted. What the assistant transmits is
            // looked at only after the restart, below.)
            let threw = (try? lab.assistant.machine.unpair(phone.key, erase: true, now: lab.now)) == nil
            lab.restartAssistant()
            lab.advance(AssistantLink.farewellSpacingSeconds + 1)
            lab.inject(hello, stored: false)
            let took = fault == .after
            log.check("RE31 the save of a removal reports a failure (the file \(took ? "was replaced" : "is as it was")): the removal is refused (the call throws and hands back nothing to transmit); after a restart the file decides: \(took ? "the phone is removed, its record is there, and it is told when it is heard" : "the phone is still paired, nothing is recorded, and no farewell is ever made")",
                      threw && lab.assistant.machine.devices.count == (took ? 0 : 1)
                          && lab.assistant.machine.erasuresOwed(now: lab.now).count == (took ? 1 : 0)
                          && (took ? !farewells(lab).isEmpty && farewells(lab).allSatisfy { $0.flag("erase") == true } : farewells(lab).isEmpty)
                          && (took ? lab.assistant.count(.removedHeard) >= 1 : lab.assistant.count(.removedHeard) == 0),
                      "threw \(threw) devices \(lab.assistant.machine.devices.count) owed \(lab.assistant.machine.erasuresOwed(now: lab.now).count) farewells \(farewells(lab).count)")
        }
    }

    // MARK: A removal while the phone still waits for its `pair_ok`

    /// A phone that was paired before, kept its chat (a plain removal),
    /// and asks to be paired again with a new key. The assistant takes
    /// the request; every `pair_ok` is lost on its way. Returns whether
    /// that is the state: the assistant has the phone, the phone waits.
    private static func pairedOnTheComputerOnly(_ lab: Lab, label: String) -> Bool {
        let phone = lab.phones[0]
        lab.pair()
        lab.post("della prima volta")
        removed(lab, erase: false)
        _ = phone.newKey(label: label)
        lab.plugIn(1)
        lab.passes = { end, transmission in !(end == 0 && Lab.isControl(transmission, .pairOK)) }
        let paired = lab.pair()
        return !paired && phone.machine.currentPhase == .pairing && lab.assistant.machine.devices.count == 1
            && LinkText.same(lab.assistant.machine.device(0).key.hex, phone.key.hex) && phone.stored == ["della prima volta"]
    }

    private static func removalWhilePairing(_ log: CheckLog) {
        for erase in [true, false] {
            let lab = Lab("re-pending-\(erase)")
            let phone = lab.phones[0]
            let waits = pairedOnTheComputerOnly(lab, label: "re-pending-\(erase)-second-key")
            let ended = phone.unpairedCount
            removed(lab, erase: erase)
            let took = phone.machine.currentPhase == .unpaired && phone.unpairedCount == ended + 1 && phone.machine.assistant == nil
            if erase {
                log.check("RE32 the answer to a pairing request was lost (the computer has the phone, the phone still waits) and the phone is removed with erase: it takes the farewell, the request ends, and it erases the chat it kept from an earlier pairing with this assistant, once",
                          waits && took && phone.erased == 1 && phone.eraseAsked == 1 && phone.stored.isEmpty && !phone.machine.mustErase
                              && farewells(lab).last?.flag("erase") == true,
                          "waits \(waits) phase \(phone.machine.currentPhase) unpaired \(phone.unpairedCount - ended) erased \(phone.erased) stored \(phone.stored)")
            } else {
                log.check("RE33 the same with a plain removal: the phone takes the farewell, the request ends, nothing is erased and the chat of the earlier pairing stays",
                          waits && took && phone.erased == 0 && phone.eraseAsked == 0 && phone.stored == ["della prima volta"]
                              && !phone.machine.mustErase,
                          "waits \(waits) phase \(phone.machine.currentPhase) unpaired \(phone.unpairedCount - ended) erased \(phone.erased) stored \(phone.stored)")
            }
            // The farewell again (a relay hands a stored wrap over twice),
            // and a `pair_ok` that arrives after all: the phone's file names
            // no assistant any more, so neither is opened. And the phone
            // does not ask again: its request went with the farewell.
            let sent = phone.transmitted.count
            let before = (phone.unpairedCount, phone.eraseAsked, phone.pairedCount)
            lab.passes = { _, _ in true }
            lab.assistant.run([lab.assistant.machine.farewell(to: phone.key.hex, erase: erase, now: lab.now)].compactMap { $0 }, lab)
            let late = try? ControlMessage(.pairOK, [.number("pairing", 2), .number("wipe", 0)])
            lab.assistant.run([late.flatMap { lab.assistant.machine.transmission($0, to: phone.key.hex, now: lab.now) }].compactMap { $0 }, lab)
            lab.settle()
            lab.advance(400)
            log.check("RE34 after it (\(erase ? "erase" : "plain")): the farewell delivered again and a `pair_ok` that arrives late change nothing (the chat is not erased twice, the phone is not paired), and the phone does not repeat its request",
                      phone.machine.currentPhase == .unpaired && (phone.unpairedCount, phone.eraseAsked, phone.pairedCount) == before
                          && phone.transmitted.count == sent && phone.erased == (erase ? 1 : 0),
                      "phase \(phone.machine.currentPhase) unpaired \(phone.unpairedCount) asked \(phone.eraseAsked) paired \(phone.pairedCount) sent \(phone.transmitted.count - sent)")
        }
        // The first farewell is lost as well: the phone repeats its
        // request, the assistant hears a removed key and tells it again.
        let lab = Lab("re-pending-lost")
        let phone = lab.phones[0]
        let waits = pairedOnTheComputerOnly(lab, label: "re-pending-lost-second-key")
        var dropped = 0
        lab.passes = { end, transmission in
            guard end == 0 else { return true }
            if Lab.isControl(transmission, .pairOK) { return false }
            guard Lab.isControl(transmission, .unpaired), dropped < 1 else { return true }
            dropped += 1
            return false
        }
        let told = farewells(lab).count
        removed(lab, erase: true)
        let still = phone.machine.currentPhase == .pairing && phone.erased == 0
        lab.advance(AssistantLink.farewellSpacingSeconds + 1)
        log.check("RE35 the first farewell is lost too: the phone's own repeat of its request is heard as a removed key, it is told again (never paired, no `pair_ok`), and then it erases",
                  waits && dropped == 1 && still && farewells(lab).count == told + 2 && lab.assistant.count(.removedHeard) >= 1
                      && lab.assistant.machine.devices.isEmpty && phone.machine.currentPhase == .unpaired && phone.erased == 1
                      && phone.stored.isEmpty && phone.pairedCount == 1,
                  "waits \(waits) dropped \(dropped) still \(still) farewells \(farewells(lab).count - told) phase \(phone.machine.currentPhase) erased \(phone.erased)")
        // What is not the farewell is still not read while the phone waits.
        let other = Lab("re-pending-other")
        let third = other.phones[0]
        let ready = pairedOnTheComputerOnly(other, label: "re-pending-other-second-key")
        let hello = try? ControlMessage(.hello, [.text("n", "00112233445566778899aabbccddeeff"), .number("s", 1)])
        let refused = third.count(.notReconciled)
        other.assistant.run([hello.flatMap { other.assistant.machine.transmission($0, to: third.key.hex, now: other.now) }].compactMap { $0 }, other)
        other.settle()
        log.check("RE36 while the phone waits for its `pair_ok`, nothing but the farewell and the `pair_ok` is read: a hello of the assistant is refused as before and the phone goes on waiting",
                  ready && third.count(.notReconciled) == refused + 1 && third.machine.currentPhase == .pairing && third.unpairedCount == 1)
    }

    /// The phone's own save fails, or the phone dies, as it takes the
    /// farewell while it waits for its `pair_ok`.
    private static func removalWhilePairingFails(_ log: CheckLog) {
        for fault in [LabDisk.Fault.before, .after] {
            // The save reports a failure; the app goes on running.
            let lab = Lab("re-pending-save-\(fault)")
            let phone = lab.phones[0]
            let waits = pairedOnTheComputerOnly(lab, label: "re-pending-save-\(fault)-second-key")
            phone.disk.failNext = [(.app, fault)]
            removed(lab, erase: true)
            let took = fault == .after
            // (The file was replaced: the link started again from it and
            // holds the duty; nothing was handed to the app yet. The file
            // is as it was: the phone still waits, and its secret is there.)
            let between = took
                ? phone.machine.currentPhase == .unpaired && phone.machine.mustErase && phone.erased == 0
                : phone.machine.currentPhase == .pairing && !phone.machine.mustErase && phone.erased == 0
            if took { phone.run(phone.machine.beginSession(now: lab.now, entropy: &lab.entropy), lab) }
            lab.advance(AssistantLink.farewellSpacingSeconds + 1)
            log.check("RE37 the phone's save of that farewell reports a failure (the file \(took ? "was replaced: the duty is in it and is named at the next attempt to open a session" : "is as it was: the phone goes on waiting, and is told again at its next repeat")): in the end the pairing request is over and the chat is erased, once",
                      waits && between && phone.machine.currentPhase == .unpaired && phone.erased == 1 && phone.stored.isEmpty
                          && !phone.machine.mustErase,
                      "waits \(waits) between \(between) phase \(phone.machine.currentPhase) erased \(phone.erased) stored \(phone.stored)")
            // The app dies at that save and starts again.
            let crash = Lab("re-pending-crash-\(fault)")
            let dying = crash.phones[0]
            let ready = pairedOnTheComputerOnly(crash, label: "re-pending-crash-\(fault)-second-key")
            dying.disk.crashAt = dying.disk.points + 1
            dying.disk.crashFault = fault
            removed(crash, erase: true)
            crash.advance(AssistantLink.farewellSpacingSeconds + 1)
            log.check("RE38 the app dies as it saves that farewell (the save \(took ? "took effect: the duty is in the file" : "did not take effect: after the restart the file names the assistant and no pairing, the secret is gone, and the relay hands the stored farewell over again")): after its restart the chat is erased, once, and the file names no assistant",
                      ready && dying.machine.currentPhase == .unpaired && dying.erased == 1 && dying.stored.isEmpty && !dying.machine.mustErase
                          && dying.machine.assistant == nil,
                      "ready \(ready) phase \(dying.machine.currentPhase) erased \(dying.erased) stored \(dying.stored) assistant \(dying.machine.assistant?.hex ?? "none")")
        }
    }

    /// The app ended while its request to be paired was unanswered: after
    /// its restart the file names the assistant and no pairing, and the
    /// secret is gone (it is never stored). The assistant had taken the
    /// request, and removes the phone afterwards.
    private static func removalAfterUnansweredPairing(_ log: CheckLog) {
        for erase in [true, false] {
            let lab = Lab("re-leftover-\(erase)")
            let phone = lab.phones[0]
            let waits = pairedOnTheComputerOnly(lab, label: "re-leftover-\(erase)-second-key")
            phone.start(lab)
            lab.plugIn(1)
            lab.settle()
            let sent = phone.transmitted.count
            lab.advance(400)
            let leftover = phone.machine.currentPhase == .unpaired && LinkText.same(phone.machine.assistant?.hex, lab.assistant.secret.publicKey.hex)
                && phone.machine.pairRequest == nil && phone.transmitted.count == sent && phone.pairedCount == 1
            // A `pair_ok` that a relay still held is not the farewell: it
            // is not taken (an unanswered pairing does not survive the app).
            let late = try? ControlMessage(.pairOK, [.number("pairing", 2), .number("wipe", 0)])
            lab.passes = { _, _ in true }
            let unknown = phone.count(.unknownSender)
            lab.assistant.run([late.flatMap { lab.assistant.machine.transmission($0, to: phone.key.hex, now: lab.now) }].compactMap { $0 }, lab)
            lab.settle()
            let notPaired = phone.machine.currentPhase == .unpaired && phone.count(.unknownSender) == unknown + 1 && phone.pairedCount == 1
            let ended = phone.unpairedCount
            removed(lab, erase: erase)
            log.check("RE39 the app was restarted while its pairing request was unanswered (the secret is gone and is not restored; the phone asks for nothing and a late `pair_ok` is not taken), then the computer removes the phone \(erase ? "with erase: the farewell is taken and the chat of the earlier pairing is erased, once" : "plainly: the farewell is taken and the chat of the earlier pairing stays"); the file names no assistant afterwards",
                      waits && leftover && notPaired && phone.machine.currentPhase == .unpaired && phone.unpairedCount == ended + 1
                          && phone.machine.assistant == nil && phone.erased == (erase ? 1 : 0)
                          && phone.stored == (erase ? [] : ["della prima volta"]) && !phone.machine.mustErase,
                      "waits \(waits) leftover \(leftover) notPaired \(notPaired) unpaired \(phone.unpairedCount - ended) erased \(phone.erased) stored \(phone.stored)")
        }
        // Only the assistant the file names, and only its farewell in a
        // stored wrap: the same message outside one is not taken.
        let lab = Lab("re-leftover-shape")
        let phone = lab.phones[0]
        let waits = pairedOnTheComputerOnly(lab, label: "re-leftover-shape-second-key")
        phone.start(lab)
        lab.plugIn(1)
        lab.settle()
        let unknown = phone.count(.unknownSender)
        if let message = try? ControlMessage(.unpaired, [.flag("erase", true)]),
           let rumor = try? LinkEnvelope(body: .control(message), sentAt: lab.now).rumor(from: lab.assistant.secret.publicKey, to: phone.key) {
            lab.publish(Transmission(recipient: phone.key, rumor: rumor, delivery: .ephemeral), author: lab.assistant.secret, from: 0, anyway: true)
            lab.settle()
        }
        log.check("RE40 a farewell that does not travel as a farewell does (outside a stored wrap) is not taken by a phone whose file names the assistant and no pairing: nothing is erased",
                  waits && phone.count(.unknownSender) == unknown + 1 && phone.erased == 0 && phone.stored == ["della prima volta"]
                      && phone.machine.assistant != nil,
                  "unknown \(phone.count(.unknownSender) - unknown) erased \(phone.erased)")
    }

    /// The phone's own forget while its request to be paired is unanswered.
    private static func removalForgetWhilePairing(_ log: CheckLog) {
        for restarted in [false, true] {
            let lab = Lab("re-pending-forget-\(restarted)")
            let phone = lab.phones[0]
            let waits = pairedOnTheComputerOnly(lab, label: "re-pending-forget-\(restarted)-second-key")
            if restarted {
                phone.start(lab)
                lab.plugIn(1)
                lab.settle()
            }
            phone.run(phone.machine.forget(erase: true, now: lab.now), lab)
            lab.settle()
            log.check("RE41 'forget' with erase while the request to be paired is unanswered\(restarted ? ", after a restart of the app" : ""): the duty to erase the chat of that assistant is in the save that ends the request, and the chat the phone kept from an earlier pairing is erased, once",
                      waits && phone.machine.currentPhase == .unpaired && phone.machine.assistant == nil && phone.erased == 1
                          && phone.stored.isEmpty && !phone.machine.mustErase,
                      "waits \(waits) phase \(phone.machine.currentPhase) erased \(phone.erased) stored \(phone.stored)")
        }
        let lab = Lab("re-pending-forget-plain")
        let phone = lab.phones[0]
        let waits = pairedOnTheComputerOnly(lab, label: "re-pending-forget-plain-second-key")
        let sent = phone.transmitted.count
        phone.run(phone.machine.forget(now: lab.now), lab)
        lab.settle()
        lab.advance(400)
        log.check("RE42 a plain 'forget' while the request is unanswered: the request ends, the chat stays, nothing is erased; the assistant is told nothing (stated: the computer goes on listing a phone that left, until it is removed there)",
                  waits && phone.machine.currentPhase == .unpaired && phone.erased == 0 && phone.stored == ["della prima volta"]
                      && phone.transmitted.count == sent && lab.assistant.machine.devices.count == 1,
                  "waits \(waits) phase \(phone.machine.currentPhase) sent \(phone.transmitted.count - sent) devices \(lab.assistant.machine.devices.count)")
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
        // The phone is away when the user types: the items wait. One is a
        // short text, the other is long enough to travel in parts: each
        // part is an item of its own in the file, under the text's one id.
        lab.cut(1)
        lab.say("non ancora risposto")
        lab.say(String(repeating: "lungo abbastanza da viaggiare in parti. ", count: 3_000))
        let waiting = phone.machine.unansweredItemIDs
        let parts = phone.machine.unanswered
        lab.mend(1)
        lab.session()
        log.check("RE16 the app can ask which of its items the assistant has not answered: each text that waits, once, by its id (a text that travels in parts is several items under one id, and is named once); none once they are answered",
                  waiting.count == 2 && Set(waiting).count == 2 && parts > 2 && phone.machine.unanswered == 0
                      && phone.machine.unansweredItemIDs.isEmpty && waiting.allSatisfy { !phone.states(of: $0).isEmpty },
                  "waiting \(waiting) items \(parts) unanswered \(phone.machine.unanswered) states \(waiting.map { phone.states(of: $0) })")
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
