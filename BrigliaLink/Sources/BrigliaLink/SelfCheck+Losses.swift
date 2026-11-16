import Foundation

extension BrigliaLinkSelfCheck {
    /// What the first review of stage S3 found (2026-11-14): one lost
    /// message, or a process dying at one moment, that left an end waiting
    /// for ever or let something happen twice. Each case is here as it was
    /// reproduced, and stays.
    static func checkLosses(_ log: CheckLog) {
        lostHandshake(log)
        adrift(log)
        eraseDuty(log)
        eraseOutlivesPairing(log)
        requestDeadline(log)
        wipeRecords(log)
        wipeAfterFailedSettlement(log)
        partsAcrossRestart(log)
        reorderBuffer(log)
        strictFiles(log)
    }

    // MARK: A lost message of the handshake

    private static func lostHandshake(_ log: CheckLog) {
        let lab = Lab("ls-handshake")
        let phone = lab.phones[0]
        lab.pair()
        lab.advance(10)
        func current() -> AssistantLink.Session? { lab.assistant.machine.sessions[phone.key.hex] }
        // The assistant's answer is lost, once.
        var dropped = 0
        lab.passes = { end, transmission in
            guard end == 0, dropped == 0, Lab.isControl(transmission, .hello, echoing: true) else { return true }
            dropped += 1
            return false
        }
        let answeredBefore = Lab.controls(lab.assistant.transmitted, .hello, echoing: true).count + 1
        lab.session()
        let pending = current()?.challenge
        log.check("LS1 the assistant's answer to a hello is lost: neither end is reconciled",
                  dropped == 1 && !phone.machine.isReconciled && current()?.reconciled == false && pending != nil)
        let number = phone.machine.document.session
        // The number of that session with another challenge is not its hello.
        var stale = lab.assistant.count(.staleReconcile)
        lab.inject(try? ControlMessage(.hello, [.text("n", String(repeating: "ab", count: 16)), .number("s", number)]))
        log.check("LS1b a hello with the number of the current session and another challenge is not answered",
                  Lab.controls(lab.assistant.transmitted, .hello, echoing: true).count == answeredBefore
                      && lab.assistant.count(.staleReconcile) == stale + 1 && LinkText.same(current()?.challenge, pending))
        lab.advance(5)
        let answers = Lab.controls(lab.assistant.transmitted, .hello, echoing: true).suffix(2).compactMap { $0.text("n") }
        log.check("LS2 the phone repeats its hello and the assistant answers it again with the same challenge: both ends are reconciled, in the same session",
                  phone.machine.isReconciled && current()?.reconciled == true && phone.machine.document.session == number
                      && answers.count == 2 && LinkText.same(answers.first, pending) && LinkText.same(answers.last, pending),
                  "phone \(phone.machine.isReconciled) assistant \(String(describing: current()?.reconciled)) answers \(answers.count)")
        // The hello of a session that is reconciled, again.
        let answered = Lab.controls(lab.assistant.transmitted, .hello, echoing: true).count
        stale = lab.assistant.count(.staleReconcile)
        for old in phone.transmitted.filter({ Lab.isControl($0, .hello) }).suffix(1) {
            lab.publish(old, author: phone.secret, from: 1, anyway: true)
        }
        lab.settle()
        log.check("LS3 the hello of a session that is reconciled is not answered again",
                  Lab.controls(lab.assistant.transmitted, .hello, echoing: true).count == answered
                      && lab.assistant.count(.staleReconcile) == stale + 1 && current()?.challenge == nil && current()?.reconciled == true)
        // The phone's sync is lost, once, and something is owed to the phone.
        lab.advance(10)
        dropped = 0
        lab.passes = { end, transmission in
            guard end == 1, dropped == 0, Lab.isControl(transmission, .reconcile) else { return true }
            dropped += 1
            return false
        }
        lab.session()
        lab.carries = { end, _ in end != 0 }
        lab.post("atteso")
        lab.carries = { _, _ in true }
        log.check("LS4 the phone's sync is lost: the phone is reconciled, the assistant is not, and what the phone is owed is not shown",
                  dropped == 1 && phone.machine.isReconciled && current()?.reconciled == false && phone.shown.isEmpty
                      && phone.machine.unconfirmed != nil)
        let repeated = Lab.controls(phone.transmitted, .reconcile).count
        lab.advance(5)
        log.check("LS5 the phone repeats its sync until the assistant's own sync confirms it: the assistant reconciles and transmits what it owes",
                  current()?.reconciled == true && phone.shown.map { $0.text } == ["atteso"] && phone.machine.unconfirmed == nil
                      && Lab.controls(phone.transmitted, .reconcile).count == repeated + 1,
                  "assistant \(String(describing: current()?.reconciled)) shown \(phone.shown.count) syncs \(Lab.controls(phone.transmitted, .reconcile).count - repeated)")
        lab.advance(15)
        lab.advance(60)
        log.check("LS6 once confirmed, the sync is not repeated", Lab.controls(phone.transmitted, .reconcile).count == repeated + 1)
        // The assistant's confirmation is lost, and old ones are replayed.
        lab.advance(10)
        let earlier = lab.assistant.transmitted.filter { Lab.isControl($0, .reconcile) }
        lab.passes = { end, transmission in !(end == 0 && Lab.isControl(transmission, .reconcile)) }
        lab.session()
        let before = phone.count(.staleReconcile)
        for old in earlier { lab.publish(old, author: lab.assistant.secret, from: 0, anyway: true) }
        lab.settle()
        log.check("LS7 a sync of the assistant from an earlier session confirms nothing: it must echo this session's challenge",
                  earlier.count >= 2 && phone.machine.unconfirmed != nil && phone.count(.staleReconcile) == before + earlier.count
                      && current()?.reconciled == true)
        lab.passes = { _, _ in true }
        let acknowledged = lab.assistant.machine.device(0).acknowledged
        let again = lab.assistant.count(.staleReconcile)
        lab.advance(5)
        log.check("LS8 the phone's sync, arriving a second time, is confirmed again and is not a second reconciliation",
                  phone.machine.unconfirmed == nil && lab.assistant.count(.staleReconcile) == again + 1
                      && lab.assistant.machine.device(0).acknowledged == acknowledged && current()?.reconciled == true)
    }

    private static func adrift(_ log: CheckLog) {
        let lab = Lab("ls-adrift")
        let phone = lab.phones[0]
        lab.pair()
        lab.advance(10)
        // The assistant starts again and its request for a session is lost.
        lab.passes = { end, transmission in !(end == 0 && Lab.isControl(transmission, .hello, echoing: false)) }
        lab.restartAssistant()
        let asked = Lab.controls(lab.assistant.transmitted, .hello, echoing: false).count
        log.check("LS9 the assistant started again and its request for a session was lost: the phone still believes its old session, and the assistant has only the phone's old hello, which the relay handed it again",
                  phone.machine.isReconciled && lab.assistant.machine.sessions[phone.key.hex]?.reconciled == false
                      && lab.assistant.machine.sessions[phone.key.hex]?.challenge != nil)
        func requests() -> Int { Lab.controls(lab.assistant.transmitted, .hello, echoing: false).count - asked }
        lab.say("zero")
        log.check("LS9b while that hello's answer is fresh the phone is not asked for another session", requests() == 0)
        // The phone is heard again, later: it is asked, and that is lost too.
        lab.advance(5)
        lab.say("uno")
        lab.say("due")
        log.check("LS10 a phone that is heard and has no session is asked for one, at most once in five seconds",
                  requests() == 1 && lab.assistant.texts == ["zero", "uno", "due"], "requests \(requests()) texts \(lab.assistant.texts)")
        // Time passes and the phone says nothing: the request is repeated a few times.
        for seconds in [15, 60, 300, 300, 300, 300] as [Int64] { lab.advance(seconds) }
        let repeated = requests()
        lab.advance(300)
        lab.advance(300)
        log.check("LS10b a phone that is not heard is asked again after 15 s, a minute and five minutes, \(AssistantLink.maximumNudges) times at most since its last hello, and then no more",
                  repeated >= 3 && repeated <= AssistantLink.maximumNudges && requests() == repeated
                      && lab.assistant.machine.sessions[phone.key.hex]?.reconciled == false, "requests \(repeated), then \(requests())")
        // The phone is heard again, and this time the request arrives.
        lab.passes = { _, _ in true }
        lab.say("tre")
        log.check("LS11 a phone that is heard is asked whatever was tried before; the request arrives and the phone opens a session: both ends are reconciled again",
                  requests() == repeated + 1 && lab.assistant.machine.sessions[phone.key.hex]?.reconciled == true
                      && phone.machine.isReconciled, "requests \(requests())")
        // The request is lost once and nothing else is: time alone repairs it.
        let quiet = Lab("ls-adrift-quiet")
        var lost = 0
        quiet.pair()
        quiet.advance(10)
        quiet.passes = { end, transmission in
            guard end == 0, lost == 0, Lab.isControl(transmission, .hello, echoing: false) else { return true }
            lost += 1
            return false
        }
        quiet.restartAssistant()
        quiet.advance(5)
        quiet.advance(15)
        log.check("LS11b the one request for a session after a restart is lost and the phone says nothing: the repeated request brings the session",
                  lost == 1 && quiet.assistant.machine.sessions[quiet.phones[0].key.hex]?.reconciled == true && quiet.phones[0].machine.isReconciled)
    }

    // MARK: A wipe the phone learned of and did not carry out

    private static func eraseDuty(_ log: CheckLog) {
        // The phone's process dies as it saves the new generation.
        for fault in [LabDisk.Fault.after, .before] {
            let lab = Lab("ls-erase-\(fault)")
            let phone = lab.phones[0]
            lab.pair()
            lab.post("vecchio")
            lab.cut(1)
            _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
            lab.post("dopo")
            var acknowledgedAtErase: Int64 = -1
            var shownAtErase = -1
            phone.beforeErase = {
                acknowledgedAtErase = lab.assistant.machine.device(0).wipeAcknowledged
                shownAtErase = phone.shown.count
            }
            // Its saves from here: the session's number, then the
            // generation together with the duty to erase.
            phone.disk.crashAt = phone.disk.points + 2
            phone.disk.crashFault = fault
            lab.offline = []
            lab.plugIn(1)
            lab.settle()
            lab.advance(5)
            lab.advance(15)
            log.check("LS12 the phone dies as it saves the new generation (the save \(fault == .after ? "took" : "did not take") effect): after the restart it erases before anything else",
                      phone.erased == 1 && phone.stored == ["dopo"] && phone.machine.wipeGeneration == 1 && !phone.machine.mustErase
                          && phone.machine.isReconciled,
                      "erased \(phone.erased) stored \(phone.stored) gen \(phone.machine.wipeGeneration) duty \(phone.machine.mustErase)")
            log.check("LS13 the wipe was not acknowledged, and nothing new shown, before the app had erased (\(fault == .after ? "after" : "before"))",
                      acknowledgedAtErase == 0 && shownAtErase == 1 && lab.assistant.machine.device(0).wipeAcknowledged == 1)
        }
        // The app does not get to erasing.
        let lab = Lab("ls-erase-held")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("vecchio")
        phone.holdErase = true
        _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
        lab.settle()
        lab.post("dopo")
        lab.advance(5)
        log.check("LS14 until the app says it has erased, the duty stays: in the file, and at every attempt to open a session",
                  phone.machine.mustErase && phone.disk.text(.app).contains("\"erase\":[\"" + lab.assistant.secret.publicKey.hex + "\"]") && phone.eraseAsked >= 2 && phone.erased == 0,
                  "asked \(phone.eraseAsked)")
        log.check("LS15 meanwhile nothing is shown, the wipe is not acknowledged, and the phone's session is not reconciled",
                  phone.shown.map { $0.text } == ["vecchio"] && lab.assistant.machine.device(0).wipeAcknowledged == 0 && !phone.machine.isReconciled)
        log.refused("LS16 and nothing can be written into a chat that is about to be erased", LinkFailure.notReady) {
            _ = try phone.machine.compose(.chat("troppo presto"), now: lab.now, entropy: &lab.entropy)
        }
        // The app erased, and the note of it cannot be saved.
        phone.holdErase = false
        phone.disk.failNext = [(.app, .before)]
        lab.session()
        log.check("LS17 the app erased and that could not be saved: the duty is still there",
                  phone.erased == 1 && phone.machine.mustErase && !phone.machine.isReconciled)
        lab.session()
        log.check("LS18 the next attempt erases again, which changes nothing, and goes on: the session is reconciled, the wipe acknowledged, and what was written after it shown",
                  phone.erased == 2 && !phone.machine.mustErase && phone.machine.isReconciled
                      && lab.assistant.machine.device(0).wipeAcknowledged == 1 && phone.stored == ["dopo"],
                  "erased \(phone.erased) stored \(phone.stored)")
    }

    /// The second review's case: the duty to erase must outlive the
    /// pairing it arose in.
    private static func eraseOutlivesPairing(_ log: CheckLog) {
        // The phone is removed from the computer while it owes an erase,
        // and dies as it saves that it is no longer paired.
        for fault in [LabDisk.Fault.after, .before] {
            let lab = Lab("ls-erase-unpaired-\(fault)")
            let phone = lab.phones[0]
            lab.pair()
            lab.post("vecchio")
            phone.holdErase = true
            _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
            lab.settle()
            let owed = phone.machine.mustErase && phone.stored == ["vecchio"]
            phone.holdErase = false
            phone.disk.crashAt = phone.disk.points + 1
            phone.disk.crashFault = fault
            lab.assistant.run((try? lab.assistant.machine.unpair(phone.key, now: lab.now)) ?? [], lab)
            lab.settle()
            lab.advance(5)
            log.check("LS55 a phone that owes an erase is unpaired and dies as it saves that (the save \(fault == .after ? "took" : "did not take") effect): after the restart it is unpaired and the old chat is erased all the same",
                      owed && phone.machine.currentPhase == .unpaired && phone.erased >= 1 && phone.stored.isEmpty && !phone.machine.mustErase,
                      "owed \(owed) phase \(phone.machine.currentPhase) erased \(phone.erased) stored \(phone.stored) duty \(phone.machine.mustErase)")
        }
        // "Forget this assistant and delete the chat" (`forget(erase: true)`;
        // since stage S6 a plain forget keeps the chat: group `removal`),
        // and the process dies in the save that ends the pairing.
        let lab = Lab("ls-erase-forget")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("vecchio")
        phone.disk.crashAt = phone.disk.points + 1
        phone.disk.crashFault = .before
        phone.run(phone.machine.forget(erase: true, now: lab.now), lab)
        log.check("LS56 'forget' whose save did not take effect has done nothing: still paired, the chat still there",
                  phone.disk.dead && phone.disk.text(.app).contains("\"paired\":true") && phone.stored == ["vecchio"])
        lab.settle()
        phone.disk.crashAt = phone.disk.points + 1
        phone.disk.crashFault = .after
        phone.run(phone.machine.forget(erase: true, now: lab.now), lab)
        let file = phone.disk.text(.app)
        log.check("LS57 'forget' saves the end of the pairing and the duty to erase that assistant's chat in one write",
                  phone.disk.dead && file.contains("\"paired\":false") && file.contains("\"erase\":[\"" + lab.assistant.secret.publicKey.hex + "\"]")
                      && phone.stored == ["vecchio"], file)
        lab.cut(0)
        lab.settle()
        log.check("LS58 the process died right there: after the restart the app is told to erase, unpaired as it is, and the duty ends when it has",
                  phone.machine.currentPhase == .unpaired && phone.erased == 1 && phone.stored.isEmpty && !phone.machine.mustErase
                      && phone.disk.text(.app).contains("\"erase\":[]"))
        // A new pairing, with a new key as the app makes one each time,
        // while the erase of the old chat is still owed.
        let again = Lab("ls-erase-repair")
        let returning = again.phones[0]
        again.pair()
        again.post("vecchio")
        returning.holdErase = true
        returning.run(returning.machine.forget(erase: true, now: again.now), again)
        again.settle()
        returning.run(returning.newKey(label: "lab-phone-again"), again)
        again.plugIn(1)
        again.pair()
        again.post("nuovo")
        again.advance(5)
        log.check("LS59 a phone pairs again while it still owes an erase: it is paired, and no session is opened and nothing shown until the erase is done",
                  returning.machine.currentPhase == .paired && returning.machine.mustErase && !returning.machine.isReconciled
                      && returning.shown.map { $0.text } == ["vecchio"] && returning.eraseAsked >= 2,
                  "phase \(returning.machine.currentPhase) duty \(returning.machine.mustErase) shown \(returning.shown.map { $0.text })")
        returning.holdErase = false
        again.session()
        again.advance(5)
        log.check("LS60 once the app has erased, the session opens and the new chat starts empty of the old one",
                  returning.erased == 1 && !returning.machine.mustErase && returning.machine.isReconciled && returning.stored == ["nuovo"],
                  "erased \(returning.erased) stored \(returning.stored)")
        // The duties in the file.
        let text = returning.disk.text(.app)
        let key = again.assistant.secret.publicKey.hex
        returning.disk.files[.app] = Array(text.replacingOccurrences(of: "\"erase\":[]", with: "\"erase\":[\"" + key + "\",\"" + key + "\"]").utf8)
        returning.machine.start()
        log.check("LS61 a phone file that names a chat to erase twice, or something that is not a key, is not read",
                  text.contains("\"erase\":[]") && returning.machine.currentPhase == .paused)
        returning.disk.files[.app] = Array(text.replacingOccurrences(of: "\"erase\":[]", with: "\"erase\":[\"non una chiave\"]").utf8)
        returning.machine.start()
        log.check("LS61b nor one that names something that is not a key", returning.machine.currentPhase == .paused)
        returning.disk.files[.app] = Array(text.utf8)
        returning.machine.start()
        uncertainSave(log)
        dutyCapacity(log)
    }

    /// The third review's case: the save that records a wipe and its duty
    /// replaces the file and reports failure, and the process goes on.
    private static func uncertainSave(_ log: CheckLog) {
        let lab = Lab("ls-erase-uncertain")
        let phone = lab.phones[0]
        lab.pair()
        lab.post("vecchio")
        var armed = false
        lab.passes = { end, transmission in
            if end == 0, !armed, Lab.isControl(transmission, .hello, echoing: true),
               let message = try? ControlMessage(content: transmission.rumor.content), message.number("wipe") == 1 {
                armed = true
                phone.disk.failNext = [(.app, .after)]
            }
            return true
        }
        phone.holdErase = true
        _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
        lab.settle()
        log.check("LS65 the save that records a wipe replaces the file and reports failure, and the process goes on: the link reads the file back, so what it knows is what the file says",
                  armed && phone.disk.failNext.isEmpty && phone.disk.text(.app).contains("\"erase\":[\"" + lab.assistant.secret.publicKey.hex + "\"]")
                      && phone.machine.mustErase && phone.machine.wipeGeneration == 1 && !phone.machine.isReconciled,
                  "armed \(armed) duty \(phone.machine.mustErase) generation \(phone.machine.wipeGeneration)")
        phone.holdErase = false
        lab.passes = { _, _ in true }
        lab.assistant.run((try? lab.assistant.machine.unpair(phone.key, now: lab.now)) ?? [], lab)
        lab.settle()
        phone.start(lab)
        for _ in 0..<3 { lab.advance(300) }
        log.check("LS66 the phone is then unpaired: the erase that reached the file is still owed, and is carried out",
                  phone.machine.currentPhase == .unpaired && phone.erased >= 1 && phone.stored.isEmpty && !phone.machine.mustErase
                      && phone.disk.text(.app).contains("\"erase\":[]"),
                  "phase \(phone.machine.currentPhase) erased \(phone.erased) stored \(phone.stored)")
        // The fourth review's case: the same save, and from then on the
        // file cannot be read. A fresh instance is paused with an empty
        // document in memory, and the user taps "forget".
        let blind = Lab("ls-erase-unreadable")
        let lost = blind.phones[0]
        blind.pair()
        blind.post("vecchio")
        lost.holdErase = true
        var struck = false
        blind.passes = { end, transmission in
            if end == 0, !struck, Lab.isControl(transmission, .hello, echoing: true),
               let message = try? ControlMessage(content: transmission.rumor.content), message.number("wipe") == 1 {
                struck = true
                lost.disk.failNext = [(.app, .after)]
                lost.disk.unreadable.insert(.app)
            }
            return true
        }
        _ = try? blind.assistant.run(blind.assistant.machine.wipe(now: blind.now, entropy: &blind.entropy), blind)
        blind.settle()
        blind.passes = { _, _ in true }
        lost.start(blind)
        let paused = lost.machine.currentPhase == .paused && !lost.machine.mustErase
        let before = lost.disk.files[.app]
        lost.run(lost.machine.forget(now: blind.now), blind)
        log.check("LS73 a phone whose file cannot be read is paused and writes nothing, whatever it is asked: 'forget' leaves the file, and the erase it records, as they are",
                  struck && paused && lost.disk.files[.app] == before
                      && lost.disk.text(.app).contains("\"erase\":[\"" + blind.assistant.secret.publicKey.hex + "\"]") && lost.unpairedCount == 0,
                  "struck \(struck) paused \(paused) file kept \(lost.disk.files[.app] == before)")
        lost.disk.unreadable = []
        lost.holdErase = false
        lost.start(blind)
        for _ in 0..<3 { blind.advance(300) }
        log.check("LS74 when the file can be read again the erase is found and carried out",
                  lost.erased == 1 && lost.stored.isEmpty && !lost.machine.mustErase && lost.machine.wipeGeneration == 1,
                  "erased \(lost.erased) stored \(lost.stored) duty \(lost.machine.mustErase)")
        let untouched = PhoneLink(device: lost.key, storage: LabStorage(disk: lost.disk))
        var fresh = untouched
        let kept = lost.disk.files[.app]
        _ = fresh.forget(now: blind.now)
        log.check("LS75 nor does a link that has not read its file yet write anything", fresh.currentPhase == .idle && lost.disk.files[.app] == kept)
        // A save that fails and leaves the file as it was changes nothing.
        let calm = Lab("ls-save-before")
        calm.pair()
        calm.phones[0].disk.failNext = [(.app, .before)]
        let refused = (try? calm.phones[0].machine.compose(.chat("non salvato"), now: calm.now, entropy: &calm.entropy)) == nil
        log.check("LS67 a save that fails and leaves the file as it was changes nothing: the session stays, the text was not taken",
                  refused && calm.phones[0].machine.isReconciled && calm.phones[0].machine.unanswered == 0)
    }

    private static func dutyCapacity(_ log: CheckLog) {
        let lab = Lab("ls-erase-capacity")
        let phone = lab.phones[0]
        let keys = (0..<PhoneLink.Document.maximumDuties).map { "\"" + CheckKeys.secret("ls-duty-\($0)").publicKey.hex + "\"" }
        let empty = "{\"v\":1,\"name\":\"\",\"relays\":[],\"paired\":false,\"pairing\":0,\"gen\":0,\"have\":0,\"next\":1,\"session\":0,\"erase\":[],\"items\":[]}"
        func offer() -> PairingOffer? {
            guard let secret = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy) else { return nil }
            return try? PairingOffer(
                assistant: lab.assistant.secret.publicKey, relays: lab.relays.map { $0.address }, secret: secret, name: "Bree",
                expiresAt: lab.now.seconds + PairingOffer.lifetimeSeconds)
        }
        phone.disk.files[.app] = Array(empty.replacingOccurrences(of: "\"erase\":[]", with: "\"erase\":[" + keys.joined(separator: ",") + "]").utf8)
        let owed = phone.machine.start().count
        log.check("LS68 a phone that owes \(PhoneLink.Document.maximumDuties) erases reads its file and names them all",
                  phone.machine.currentPhase == .unpaired && owed == PhoneLink.Document.maximumDuties)
        log.refused("LS69 and takes no new pairing until some are done: the list cannot outgrow what its reader takes", LinkFailure.busy) {
            guard let offer = offer() else { return }
            _ = try phone.machine.pair(with: offer, deviceName: "iPhone", app: "1.0", platform: "sim", now: lab.now)
        }
        phone.disk.files[.app] = Array(empty.replacingOccurrences(of: "\"erase\":[]", with: "\"erase\":[" + keys.dropLast().joined(separator: ",") + "]").utf8)
        phone.machine.start()
        log.accepted("LS70 with one fewer it pairs") {
            guard let offer = offer() else { return false }
            _ = try phone.machine.pair(with: offer, deviceName: "iPhone", app: "1.0", platform: "sim", now: lab.now)
            return phone.machine.currentPhase == .pairing && phone.machine.chatsToErase.count == PhoneLink.Document.maximumDuties - 1
        }
    }

    // MARK: A copy of an unnumbered mutation that arrives late

    private static func requestDeadline(_ log: CheckLog) {
        let lab = Lab("ls-deadline")
        let phone = lab.phones[0]
        lab.pair()
        func issueTimes(_ transmissions: [Transmission]) -> [Int64] {
            transmissions.compactMap { (try? LinkEnvelope(rumor: $0.rumor, recipient: lab.assistant.secret.publicKey))?.sentAt.milliseconds }
        }
        // The request runs, its answer is lost, and the phone's next copy
        // is held back on its way.
        lab.carries = { end, _ in end != 0 }
        lab.ask(Lab.keyAdd("k1", key: "sk-or-synthetic-a"))
        let issued = lab.now
        var held: [NostrEvent] = []
        lab.carries = { end, wrap in
            if end == 1 { held.append(wrap) }
            return false
        }
        lab.advance(5)
        lab.carries = { _, _ in true }
        let copies = phone.transmitted.filter { Lab.isControl($0, .keyAdd) }
        log.check("LS19 a request ran once and its answer was lost; the phone's next copy, made five seconds later, is still on its way",
                  lab.assistant.effectRuns["k1"] == 1 && held.count == 1 && copies.count == 2 && phone.states(of: "k1").isEmpty)
        log.check("LS20 every copy of a request carries the time it was first issued",
                  issueTimes(copies) == [issued.milliseconds, issued.milliseconds])
        // The phone goes away: no further copy is made.
        lab.cut(1)
        lab.advance(AssistantLink.requestLifetimeSeconds - 5 - 60)
        log.check("LS21 the record of a request is kept until the request's deadline", lab.assistant.disk.text(.receipts).contains("\"id\":\"k1\""))
        lab.advance(61)
        log.check("LS22 and dropped after it", !lab.assistant.disk.text(.receipts).contains("\"id\":\"k1\""))
        // One second after the deadline the held copy arrives. Its wrap
        // was made five seconds after the request and is valid for four
        // seconds more.
        for wrap in held { lab.publish(wrap, from: 1, anyway: true) }
        lab.settle()
        log.check("LS23 the held copy arrives after that, in a wrap that has not expired: it is answered 'expired' and nothing runs again",
                  lab.assistant.effectRuns["k1"] == 1 && lab.assistant.count(.expired) == 1 && lab.assistant.machine.receipts.requests.isEmpty
                      && lab.assistant.intake.unknownWraps == 0,
                  "runs \(lab.assistant.effectRuns) expired \(lab.assistant.count(.expired)) refused at the door \(lab.assistant.intake.unknownWraps)")
        log.check("LS24 the phone gave the request up at its deadline and told the app",
                  phone.states(of: "k1") == ["expired"] && phone.machine.pendingRequests.isEmpty)
        // A request whose first copy arrives after its deadline.
        lab.mend(1)
        lab.session()
        lab.cut(0)
        lab.ask(Lab.keyAdd("k2", key: "sk-or-synthetic-b"))
        lab.advance(AssistantLink.requestLifetimeSeconds - 10)
        lab.advance(11)
        lab.mend(0)
        log.check("LS25 a request that first arrives after its deadline is not run: the phone gave it up, and could not learn what became of it later",
                  lab.assistant.effectRuns["k2"] == nil && lab.assistant.count(.expired) >= 2 && phone.states(of: "k2").first == "expired"
                      && !lab.assistant.disk.text(.receipts).contains("\"id\":\"k2\""),
                  "runs \(lab.assistant.effectRuns) expired \(lab.assistant.count(.expired)) states \(phone.states(of: "k2"))")
        // A request dated further ahead than a lifetime.
        let expired = lab.assistant.count(.expired)
        if let message = Lab.keyAdd("k3", key: "sk-or-synthetic-c") {
            lab.inject(LinkEnvelope(
                body: .control(message), sentAt: lab.now.adding(seconds: AssistantLink.requestLifetimeSeconds + 60),
                generation: lab.assistant.machine.wipeGeneration))
        }
        log.check("LS26 a request dated more than a lifetime ahead is not run: its record would outlive the bound",
                  lab.assistant.effectRuns["k3"] == nil && lab.assistant.count(.expired) == expired + 1
                      && !lab.assistant.disk.text(.receipts).contains("\"id\":\"k3\""))
        // The same id under another issue time.
        lab.ask(Lab.keyAdd("k4", key: "sk-or-synthetic-d"))
        let record = lab.assistant.disk.text(.receipts)
        let conflicts = lab.assistant.count(.conflict)
        if let message = Lab.keyAdd("k4", key: "sk-or-synthetic-d") {
            lab.inject(LinkEnvelope(
                body: .control(message), sentAt: lab.now.adding(seconds: 30), generation: lab.assistant.machine.wipeGeneration))
        }
        log.check("LS27 the id of a recorded request under another issue time is a conflict, not a run and not a longer life for the record",
                  lab.assistant.effectRuns["k4"] == 1 && lab.assistant.count(.conflict) == conflicts + 1
                      && record.contains("\"id\":\"k4\"") && lab.assistant.disk.text(.receipts) == record)
        // A copy of a recorded request changes nothing: there is no
        // lifetime to extend, so no save that could fail.
        lab.assistant.disk.failNext = [(.receipts, .before)]
        let answers = Lab.controls(lab.assistant.transmitted, .ack).count
        for copy in phone.transmitted.filter({ Lab.isControl($0, .keyAdd) }).suffix(1) {
            lab.publish(copy, author: phone.secret, from: 1, anyway: true)
        }
        lab.settle()
        log.check("LS28 a later copy of a recorded request is answered from the record and saves nothing: a disk that fails cannot shorten or stretch the record's life",
                  lab.assistant.disk.failNext.count == 1 && lab.assistant.disk.text(.receipts) == record && lab.assistant.effectRuns["k4"] == 1
                      && Lab.controls(lab.assistant.transmitted, .ack).count == answers + 1
                      && sameBytes(Lab.controls(lab.assistant.transmitted, .ack).last?.text("mid"), "k4")
                      && sameBytes(Lab.controls(lab.assistant.transmitted, .ack).last?.text("state"), "result"))
        lab.assistant.disk.failNext = []
        // The computer's clock is set back after a record was dropped.
        lab.carries = { end, _ in end != 0 }
        lab.ask(Lab.keyAdd("k5", key: "sk-or-synthetic-e"))
        lab.carries = { _, _ in true }
        let then = lab.now
        let late = phone.transmitted.filter { Lab.isControl($0, .keyAdd) }.suffix(1)
        lab.cut(1)
        lab.advance(AssistantLink.requestLifetimeSeconds + 1)
        let dropped = !lab.assistant.disk.text(.receipts).contains("\"id\":\"k5\"")
            && lab.assistant.disk.text(.receipts).contains("\"through\":\(then.seconds + AssistantLink.requestLifetimeSeconds)}")
        lab.now = then.adding(seconds: 60)
        let refusals = lab.assistant.count(.expired)
        for copy in late { lab.publish(copy, author: phone.secret, from: 1, anyway: true) }
        lab.settle()
        log.check("LS47 a record was dropped at its deadline and the computer's clock is then set back a week: a copy of the request is still not run, because how far the phone's records were dropped is saved with the dropping",
                  dropped && lab.assistant.effectRuns["k5"] == 1 && lab.assistant.count(.expired) == refusals + 1,
                  "dropped \(dropped) runs \(lab.assistant.effectRuns["k5"] ?? 0) refusals \(lab.assistant.count(.expired) - refusals)")
        lab.mend(1)
        lab.session()
        lab.ask(Lab.keyAdd("k6", key: "sk-or-synthetic-f"))
        log.check("LS48 with the clock still wrong, a request issued after the dropped ones runs: the mark compares requests of one phone with each other, not with a clock",
                  lab.assistant.effectRuns["k6"] == 1 && phone.states(of: "k6") == ["result"],
                  "runs \(lab.assistant.effectRuns["k6"] ?? 0) states \(phone.states(of: "k6"))")
        // The marks in the file.
        let text = lab.assistant.disk.text(.receipts)
        var doubled = text
        if let start = text.range(of: "\"dropped\":["), text.hasSuffix("]}") {
            let marks = String(text[start.upperBound...].dropLast(2))
            doubled = String(text[..<start.upperBound]) + marks + "," + marks + "]}"
        }
        lab.assistant.disk.files[.receipts] = Array(doubled.utf8)
        lab.restartAssistant()
        log.check("LS49 a receipts file with two marks for one phone is not read", doubled != text && lab.assistant.machine.currentPhase == .paused(.receipts))
        lab.assistant.disk.files[.receipts] = Array(text.utf8)
        lab.restartAssistant()
        lab.assistant.run((try? lab.assistant.machine.unpair(phone.key, now: lab.now)) ?? [], lab)
        log.check("LS50 a mark goes with its phone when the phone is unpaired (its key is never paired again)",
                  lab.assistant.machine.currentPhase == .ready && text.contains("\"dropped\":[{")
                      && lab.assistant.disk.text(.receipts).contains("\"dropped\":[]"), lab.assistant.disk.text(.receipts))
    }

    // MARK: The process dies right after a wipe's commit

    private static func wipeRecords(_ log: CheckLog) {
        let lab = Lab("ls-wipe-records")
        let phone = lab.phones[0]
        lab.pair()
        lab.ask(Lab.keyAdd("old", key: "sk-or-synthetic"))
        let had = lab.assistant.disk.text(.receipts).contains("\"id\":\"old\",\"type\":\"key_add\",\"gen\":0")
        lab.assistant.disk.crashAt = lab.assistant.disk.points + 1
        lab.assistant.disk.crashFault = .after
        _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
        let between = lab.assistant.disk.dead && lab.assistant.disk.text(.pairings).contains("\"wipe\":1")
            && lab.assistant.disk.text(.receipts).contains("\"id\":\"old\"")
        lab.settle()
        log.check("LS29 the process dies right after a wipe's commit: the pairings file says generation 1 and the receipts file still holds the old request record",
                  had && between)
        log.check("LS30 the next start finishes the wipe from the commit alone: no request record of the old generation is left, in memory or in the file",
                  lab.assistant.machine.wipeGeneration == 1 && lab.assistant.machine.receipts.requests.isEmpty
                      && !lab.assistant.disk.text(.receipts).contains("\"id\":\"old\""))
        lab.advance(5)
        lab.ask(Lab.keyAdd("new", key: "sk-or-synthetic"))
        let text = lab.assistant.disk.text(.receipts)
        log.check("LS31 a request record names the generation it was made under",
                  phone.machine.wipeGeneration == 1 && text.contains("\"id\":\"new\",\"type\":\"key_add\",\"gen\":1") && lab.assistant.effectRuns["new"] == 1,
                  "phone generation \(phone.machine.wipeGeneration) runs \(lab.assistant.effectRuns)")
        func phase(_ changed: String) -> AssistantLink.Phase {
            lab.assistant.disk.files[.receipts] = Array(changed.utf8)
            lab.restartAssistant()
            return lab.assistant.machine.currentPhase
        }
        let ahead = text.replacingOccurrences(of: "\"gen\":1,\"deadline\"", with: "\"gen\":5,\"deadline\"")
        log.check("LS32 a request record ahead of the wipe generation cannot be this build's: the link pauses",
                  ahead != text && phase(ahead) == .paused(.receipts))
        var doubled = text
        if let start = text.range(of: "\"requests\":["), let end = text.range(of: "],\"dropped\"") {
            let records = String(text[start.upperBound..<end.lowerBound])
            doubled = String(text[..<start.upperBound]) + records + "," + records + String(text[end.lowerBound...])
        }
        log.check("LS33 nor can a file with two records for one request id", doubled != text && phase(doubled) == .paused(.receipts))
        let other = text.replacingOccurrences(of: "\"id\":\"new\",\"type\":\"key_add\"", with: "\"id\":\"new\",\"type\":\"hello\"")
        log.check("LS33b nor one with a record of a type that never has a record", other != text && phase(other) == .paused(.receipts))
        log.check("LS34 the file as it was is read", phase(text) == .ready)
    }

    /// The second review's case: a settlement that could not be saved
    /// leaves a request record "started", which keeps its reply in the
    /// outgoing log; a wipe must take both.
    private static func wipeAfterFailedSettlement(_ log: CheckLog) {
        for crash in [false, true] {
            let lab = Lab("ls-wipe-reply-\(crash)")
            lab.pair()
            lab.assistant.holdRequests = true
            lab.ask(Lab.keyAdd("k1", key: "sk-or-synthetic"))
            // The reply is saved; the record's settlement is not.
            lab.assistant.disk.failNext = [(.receipts, .before)]
            lab.assistant.release(lab)
            lab.settle()
            let pinned = lab.assistant.disk.failNext.isEmpty && lab.assistant.disk.text(.receipts).contains("\"id\":\"k1\"")
                && lab.assistant.disk.text(.receipts).contains("\"state\":\"started\"")
                && lab.assistant.machine.device(0).acknowledged == lab.assistant.machine.device(0).counter
                && lab.assistant.disk.text(.outbox).contains("provider_result")
            lab.cut(1)
            if crash {
                lab.assistant.disk.crashAt = lab.assistant.disk.points + 1
                lab.assistant.disk.crashFault = .after
            }
            _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
            lab.settle()
            let name = crash ? "LS63 the same with the process dying right after the wipe's commit: the next start leaves both files clean, with the phone still away"
                : "LS62 a reply kept as the evidence of a request whose settlement could not be saved goes with a wipe, like the request record: the log is empty before the phone returns"
            log.check(name,
                      pinned && lab.assistant.machine.wipeGeneration == 1 && lab.assistant.machine.receipts.requests.isEmpty
                          && lab.assistant.machine.outbox.entries.isEmpty && !lab.assistant.disk.text(.outbox).contains("provider_result")
                          && !lab.assistant.disk.text(.receipts).contains("\"id\":\"k1\""),
                      "pinned \(pinned) outbox \(lab.assistant.machine.outbox.entries.count) requests \(lab.assistant.machine.receipts.requests.count)")
            var pairings = lab.assistant.machine.pairings
            var outbox = lab.assistant.machine.outbox
            var receipts = lab.assistant.machine.receipts
            let changed = AssistantLink.normalize(&pairings, &outbox, &receipts)
            log.check("LS64 the repair rule leaves that state alone: one pass reached it (\(crash ? "after the crash" : "no crash"))",
                      !changed.pairings && !changed.outbox && !changed.receipts)
        }
    }

    // MARK: A restart between the parts of a text

    private static func partsAcrossRestart(_ log: CheckLog) {
        // Without relays: a relay would hand the assistant its stored
        // wraps again after the restart, in their first order.
        let lab = Lab("ls-parts", direct: true)
        let phone = lab.phones[0]
        lab.pair()
        let long = String(repeating: "Parte di un testo lungo. ", count: 1_300)
        func ledger() -> String { lab.assistant.disk.text(.receipts) }
        func number(_ transmission: Transmission) -> Int64? {
            (try? LinkEnvelope(rumor: transmission.rumor, recipient: lab.assistant.secret.publicKey))?.number
        }
        // Only the first part arrives.
        lab.passes = { end, transmission in end != 1 || number(transmission) == nil || number(transmission) == 1 }
        lab.say(long)
        let parts = phone.machine.unanswered
        log.check("LS35 the first of \(parts) parts of a text is admitted and waits for the rest",
                  parts == 2 && ledger().contains("\"accepted\":0,\"admitted\":1") && lab.assistant.texts.isEmpty)
        // The assistant starts again; then the second part arrives, and
        // the first is not transmitted again yet.
        lab.passes = { end, transmission in end != 1 || number(transmission) != 1 }
        lab.restartAssistant()
        log.check("LS36 the assistant starts again and the second part arrives before the first is transmitted again: it is admitted and waits, and nothing is refused",
                  ledger().contains("\"accepted\":0,\"admitted\":2") && !ledger().contains("refused")
                      && !phone.outcomes.contains { $0.state == "refused" } && lab.assistant.texts.isEmpty,
                  ledger())
        lab.passes = { _, _ in true }
        lab.advance(5)
        lab.advance(15)
        log.check("LS37 the parts are transmitted again and the text is put together in order: accepted once and whole, every receipt settled, nothing blocking removal",
                  lab.assistant.texts.count == 1 && sameBytes(lab.assistant.texts.first, long) && phone.machine.unanswered == 0
                      && lab.assistant.machine.removalGate() == .clear && ledger().contains("\"accepted\":2,\"admitted\":2,\"receipts\":[]"),
                  "texts \(lab.assistant.texts.count) unanswered \(phone.machine.unanswered) \(ledger().prefix(300))")
        // A group that is being rebuilt, and a part that comes back as
        // something else than the part that was admitted.
        func part(_ index: Int, of count: Int, number: Int64) -> LinkEnvelope {
            LinkEnvelope(
                body: .chat("p\(index)"), sentAt: lab.now, messageID: "g1", number: number, generation: 0,
                part: .init(index: index, count: count, group: "g1"))
        }
        lab.inject(part(1, of: 3, number: 3))
        lab.inject(part(2, of: 3, number: 4))
        lab.restartAssistant()
        lab.inject(part(1, of: 3, number: 3))
        log.check("LS38 two of three parts admitted, a restart, and the first part again: the group is being rebuilt",
                  ledger().contains("\"accepted\":2,\"admitted\":4") && lab.assistant.machine.removalGate() != .clear)
        let conflicts = lab.assistant.count(.conflict)
        let waiting = ledger()
        lab.inject(part(3, of: 3, number: 4))
        log.check("LS39 a number that comes back as another part than the one that was admitted is a conflict: its text is not used and the receipts are as they were",
                  lab.assistant.count(.conflict) == conflicts + 1 && ledger() == waiting && lab.assistant.texts.count == 1)
        // The third part arrives for the first time, then the second again: out of order.
        lab.inject(part(3, of: 3, number: 5))
        log.check("LS39a the last part arrives before the one in the middle is back: all three are admitted and wait",
                  ledger().contains("\"accepted\":2,\"admitted\":5") && !ledger().contains("refused") && lab.assistant.texts.count == 1)
        lab.inject(part(2, of: 3, number: 4))
        log.check("LS39a the part in the middle is transmitted again: the text is put together by number, whatever the order of arrival, and accepted once",
                  lab.assistant.texts.count == 2 && sameBytes(lab.assistant.texts.last, "p1p2p3")
                      && ledger().contains("\"accepted\":5,\"admitted\":5,\"receipts\":[]") && lab.assistant.machine.removalGate() == .clear,
                  ledger())
        // A receipts file that says something no group can be.
        let good = ledger()
        lab.inject(part(1, of: 2, number: 6))
        let started = ledger()
        lab.assistant.disk.files[.receipts] = Array(started.replacingOccurrences(of: "\"part\":1,\"of\":2", with: "\"part\":3,\"of\":2").utf8)
        lab.restartAssistant()
        log.check("LS39g a receipt that says 'part 3 of 2' is not read", started != good && started.contains("\"part\":1,\"of\":2")
                      && lab.assistant.machine.currentPhase == .paused(.receipts))
        lab.assistant.disk.files[.receipts] = Array(started.utf8)
        lab.restartAssistant()
        // No restart: the parts before it are admitted and their handler
        // is alive. A part that does not follow them is the phone's error.
        let slow = Lab("ls-parts-live", direct: true)
        slow.pair()
        slow.assistant.holdCarriers = true
        slow.say(long)
        let group = slow.phones[0].machine.document.items.first?.itemID ?? ""
        slow.inject(LinkEnvelope(
            body: .chat("di troppo"), sentAt: slow.now, messageID: group, number: 3, generation: 0,
            part: .init(index: 2, count: 2, group: group)))
        let receipts = slow.assistant.disk.text(.receipts)
        log.check("LS39b a part that follows nothing while the text before it is being handled is refused at once: waiting is only for a group a restart cut",
                  receipts.contains("\"admitted\":3") && receipts.contains("\"n\":3,\"mid\":\"" + group + "\",\"carrier\":true,\"part\":2,\"of\":2,\"state\":\"settled\"")
                      && receipts.contains("\"code\":\"parts\"") && slow.assistant.texts.isEmpty, receipts)
        slow.assistant.release(slow)
        slow.settle()
        log.check("LS39c and the text before it is accepted whole when its handler ends",
                  slow.assistant.texts.count == 1 && sameBytes(slow.assistant.texts.first, long)
                      && slow.assistant.disk.text(.receipts).contains("\"accepted\":3,\"admitted\":3,\"receipts\":[]"))
        threeParts(log)
        tooLong(log)
        partsAsEffect(log)
    }

    /// The third review's case: a text in parts that the host takes as
    /// an effect (the laboratory's host does for a text that begins
    /// "signin:").
    private static func partsAsEffect(_ log: CheckLog) {
        let text = "signin:" + String(repeating: "x", count: 60_000)
        let lab = Lab("ls-parts-effect", direct: true)
        let phone = lab.phones[0]
        lab.pair()
        lab.say(text)
        let done = lab.assistant.disk.text(.receipts)
        log.check("LS71 a text in three parts that the host takes as an effect is one effect: it runs once and its three receipts are settled together",
                  lab.assistant.processed.last?.receipts.count == 3 && lab.assistant.effectRuns.count == 1
                      && lab.assistant.effectRuns.values.allSatisfy { $0 == 1 } && lab.assistant.texts.isEmpty
                      && done.contains("\"accepted\":3,\"admitted\":3,\"receipts\":[]") && phone.machine.unanswered == 0
                      && phone.outcomes.suffix(3).allSatisfy { $0.state == "signin" }, String(done.prefix(300)))
        // The process dies right after the receipts were marked as begun.
        let crashed = Lab("ls-parts-effect-crash", direct: true)
        crashed.pair()
        var between = ""
        crashed.assistant.watch = { item in
            guard item.receipts.count == 3 else { return }
            crashed.assistant.disk.crashAt = crashed.assistant.disk.points + 1
            crashed.assistant.disk.crashFault = .after
        }
        crashed.say(text)
        between = crashed.assistant.disk.text(.receipts)
        for seconds in [5, 15, 60] as [Int64] { crashed.advance(seconds) }
        let after = crashed.assistant.disk.text(.receipts)
        log.check("LS72 the process dies right after the three receipts were marked as begun: the next start reads the file, runs nothing again, and settles all three as begun and not finished (the phone is told 'uncertain', or 'accepted' once they are behind the accepted number); none is refused as a part",
                  crashed.assistant.machine.currentPhase == .ready && crashed.assistant.effectRuns.isEmpty && crashed.assistant.texts.isEmpty
                      && after.contains("\"accepted\":3,\"admitted\":3,\"receipts\":[]") && !between.contains("refused") && !after.contains("refused")
                      && crashed.phones[0].machine.unanswered == 0 && crashed.phones[0].outcomes.suffix(3).allSatisfy { $0.state == "uncertain" || $0.state == "accepted" }
                      && crashed.assistant.machine.removalGate() == .clear,
                  "phase \(crashed.assistant.machine.currentPhase) runs \(crashed.assistant.effectRuns) \(String(after.prefix(300)))")
    }

    /// The second review's case: a text in three parts composed by the
    /// phone; two admitted, a restart, then the first again and the third
    /// for the first time, before the second is back.
    private static func threeParts(_ log: CheckLog) {
        let lab = Lab("ls-parts-three", direct: true)
        let phone = lab.phones[0]
        lab.pair()
        let long = String(repeating: "Parte di un testo lungo. ", count: 2_600)
        func ledger() -> String { lab.assistant.disk.text(.receipts) }
        func number(_ transmission: Transmission) -> Int64? {
            (try? LinkEnvelope(rumor: transmission.rumor, recipient: lab.assistant.secret.publicKey))?.number
        }
        lab.passes = { end, transmission in end != 1 || (number(transmission) ?? 0) <= 2 }
        lab.say(long)
        let sent = phone.transmitted.filter { number($0) != nil }
        log.check("LS51 a text in three parts: two are admitted, the third is still on its way",
                  phone.machine.unanswered == 3 && sent.count == 3 && ledger().contains("\"accepted\":0,\"admitted\":2"))
        // The assistant starts again; no numbered item is transmitted by itself for now.
        lab.passes = { end, transmission in end != 1 || number(transmission) == nil }
        lab.restartAssistant()
        for transmission in sent where number(transmission) == 1 || number(transmission) == 3 {
            lab.publish(transmission, author: phone.secret, from: 1, anyway: true)
        }
        lab.settle()
        log.check("LS52 after the restart the first part arrives again and then the third for the first time: three receipts wait, none is refused, none is settled",
                  ledger().contains("\"accepted\":0,\"admitted\":3") && !ledger().contains("settled") && lab.assistant.texts.isEmpty
                      && !phone.outcomes.contains { $0.state == "refused" }, ledger())
        lab.passes = { _, _ in true }
        for seconds in [5, 15, 60] as [Int64] { lab.advance(seconds) }
        log.check("LS53 the second part comes back with the phone's resends: the text is accepted once and whole, every receipt is settled, nothing blocks removal",
                  lab.assistant.texts.count == 1 && sameBytes(lab.assistant.texts.first, long) && phone.machine.unanswered == 0
                      && lab.assistant.machine.removalGate() == .clear && ledger().contains("\"accepted\":3,\"admitted\":3,\"receipts\":[]"),
                  "texts \(lab.assistant.texts.count) unanswered \(phone.machine.unanswered) \(ledger().prefix(400))")
    }

    /// A group whose parts are each small enough and together too long.
    private static func tooLong(_ log: CheckLog) {
        let lab = Lab("ls-parts-long", direct: true)
        lab.pair()
        let piece = String(repeating: "x", count: 17_000)
        let count = LinkEnvelope.maximumParts
        for index in 1...count {
            lab.inject(LinkEnvelope(
                body: .chat(piece), sentAt: lab.now, messageID: "big", number: Int64(index), generation: 0,
                part: .init(index: index, count: count, group: "big")))
        }
        log.check("LS54 \(count) parts of 17,000 bytes are more than a megabyte together: the group is refused whole, nothing is accepted, nothing waits",
                  lab.assistant.texts.isEmpty && lab.assistant.processed.isEmpty && lab.assistant.machine.removalGate() == .clear
                      && lab.assistant.disk.text(.receipts).contains("\"accepted\":\(count),\"admitted\":\(count),\"receipts\":[]")
                      && (lab.assistant.machine.pieces.values.first?.isEmpty ?? true),
                  String(lab.assistant.disk.text(.receipts).prefix(300)))
    }

    // MARK: The phone's buffer for entries that arrive early

    private static func reorderBuffer(_ log: CheckLog) {
        let lab = Lab("ls-reorder", direct: true)
        let phone = lab.phones[0]
        lab.pair()
        let count = PhoneLink.maximumWaiting + 1
        var held: [Transmission] = []
        lab.passes = { end, transmission in
            guard end == 0 else { return true }
            held.append(transmission)
            return false
        }
        for index in 1...count { lab.post("n\(index)") }
        lab.passes = { _, _ in true }
        for transmission in held.reversed() { lab.publish(transmission, author: lab.assistant.secret, from: 0, anyway: true) }
        lab.settle()
        log.check("LS40 \(count) entries arrive last first: the buffer holds \(PhoneLink.maximumWaiting), and the first in order still finds a place",
                  held.count == count && phone.shown.map { $0.number } == Array(1...Int64(count - 1)) && phone.machine.waiting.isEmpty,
                  "shown \(phone.shown.count) waiting \(phone.machine.waiting.count)")
        lab.advance(AssistantLink.resendSeconds)
        log.check("LS41 the entry that made room is transmitted again: every entry shown once, in order, and acknowledged",
                  phone.shown.map { $0.number } == Array(1...Int64(count)) && lab.assistant.machine.device(0).acknowledged == Int64(count)
                      && lab.assistant.machine.outbox.entries.isEmpty)
    }

    // MARK: Files that say two things at once

    private static func strictFiles(_ log: CheckLog) {
        // The phone's file.
        let lab = Lab("ls-files")
        let phone = lab.phones[0]
        lab.pair()
        lab.cut(0)
        lab.say("uno")
        lab.say("due")
        let good = phone.disk.text(.app)
        let second = phone.machine.document.items.last?.itemID ?? ""
        func phonePhase(_ text: String) -> PhoneLink.Phase {
            phone.disk.files[.app] = Array(text.utf8)
            phone.machine.start()
            return phone.machine.currentPhase
        }
        let twice = good.replacingOccurrences(of: "\"seq\":2", with: "\"seq\":1")
        log.check("LS42 the phone's file with a number twice among its waiting items is not read", twice != good && phonePhase(twice) == .paused)
        let renamed = good.replacingOccurrences(of: "\"seq\":2,\"mid\":\"" + second + "\"", with: "\"seq\":2,\"mid\":\"altro\"")
        log.check("LS43 nor with an item whose tags name another id than its record: an item must be what it would be transmitted as",
                  renamed != good && phonePhase(renamed) == .paused)
        // An item that is a request which never travels in the numbered stream.
        var secret = good
        if let message = Lab.keyAdd("k9", key: "sk-or-synthetic"),
           let tags = try? LinkEnvelope(body: .control(message), sentAt: lab.now, messageID: "k9", generation: 0).sharedTags() {
            let item = LinkJSON.object([
                .number("gen", 0), .number("seq", 3), .text("mid", "k9"), .number("kind", Int64(LinkEnvelope.controlKind)),
                .text("content", message.encoded()), .init("tags", EventBody.json(tags: tags)), .number("at", lab.now.milliseconds),
            ]).encoded()
            secret = good.replacingOccurrences(of: "\"next\":3", with: "\"next\":4").replacingOccurrences(of: "}]}", with: "}," + item + "]}")
        }
        log.check("LS43b nor with a waiting item that is a request the phone never numbers (one that carries a key)",
                  secret != good && secret.contains("\"mid\":\"k9\"") && phonePhase(secret) == .paused)
        log.check("LS44 the file as it was is read", phonePhase(good) == .paired && phone.machine.unanswered == 2)
        // The assistant's outgoing log.
        let two = Lab("ls-files-outbox", phones: 2)
        two.pair(0)
        two.pair(1)
        // One entry for the first phone alone, delivered: from here the
        // two phones' numbers differ.
        two.post("solo", to: .only(two.phones[0].key))
        two.cut(1)
        two.cut(2)
        two.post("uno")
        let single = two.assistant.disk.text(.outbox)
        two.post("due")
        let outbox = two.assistant.disk.text(.outbox)
        let ids = two.assistant.machine.outbox.entries.map { $0.id }
        let keys = two.assistant.machine.devices.map { $0.key.hex }
        func phase(_ text: String) -> AssistantLink.Phase {
            two.assistant.disk.files[.outbox] = Array(text.utf8)
            two.restartAssistant()
            return two.assistant.machine.currentPhase
        }
        guard ids.count == 2, keys.count == 2, single.contains("\"seq\":2"), !single.contains("\"seq\":3") else {
            log.check("LS45 two entries for two phones are in the log, the first phone one number ahead", false)
            return
        }
        // (In the second case the two numbers of the entry differ and no
        // other entry holds either, so only the entry's own set is wrong.)
        let cases: [(String, String, String)] = [
            ("a", "the same number twice in one phone's stream", outbox.replacingOccurrences(of: "\"seq\":2", with: "\"seq\":1")),
            ("b", "a phone twice in an entry's set",
             single.replacingOccurrences(of: "\"key\":\"" + keys[1] + "\",\"pairing\":2", with: "\"key\":\"" + keys[0] + "\",\"pairing\":1")),
            ("c", "two entries with one id", outbox.replacingOccurrences(of: "\"id\":\"" + ids[1] + "\"", with: "\"id\":\"" + ids[0] + "\"")),
            ("d", "an entry whose id is not an id", outbox.replacingOccurrences(of: "\"id\":\"" + ids[0] + "\"", with: "\"id\":\"non un id\"")),
        ]
        for (letter, what, text) in cases {
            log.check("LS45\(letter) an outgoing log with \(what) is not read", text != outbox && text != single && phase(text) == .paused(.outbox))
        }
        log.check("LS46 the log as it was is read", phase(outbox) == .ready && two.assistant.machine.outbox.entries.count == 2)
    }
}
