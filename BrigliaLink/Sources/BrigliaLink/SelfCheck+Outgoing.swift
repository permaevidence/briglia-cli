import Foundation

extension BrigliaLinkSelfCheck {
    /// The assistant's outgoing streams (plan §4.7 items 3 to 6) and its files.
    static func checkOutgoing(_ log: CheckLog) {
        outgoingNumbers(log)
        outgoingCounters(log)
        outgoingAcknowledgements(log)
        outgoingRemoval(log)
        outgoingRetention(log)
        outgoingFiles(log)
    }

    private static func ackUpto(_ number: Int64) -> ControlMessage? {
        try? ControlMessage(.ack, [.number("upto", number)])
    }

    private static func outgoingNumbers(_ log: CheckLog) {
        let lab = Lab("og-numbers", phones: 2)
        let machine = { lab.assistant.machine }
        log.check("OG1 with no phone paired nothing is written: no entry, no save",
                  lab.post("nobody") && machine().outbox.entries.isEmpty && lab.assistant.disk.files[.outbox] == nil)
        lab.pair(0)
        lab.cut(1)
        lab.cut(2)
        lab.post("uno")
        lab.post("due")
        lab.mend(2)
        lab.pair(1)
        lab.assistant.disk.order = []
        lab.post("tre")
        let a = lab.phones[0].key.hex
        let b = lab.phones[1].key.hex
        let last = machine().outbox.entries.last
        log.check("OG2 an entry records, when it is written, the devices it is for and each one's own number",
                  last?.recipients.count == 2 && last?.recipients.first { $0.key == a }?.number == 3 && last?.recipients.first { $0.key == b }?.number == 1)
        log.check("OG3 that is in the saved outbox, and the outbox is saved before the counters",
                  lab.assistant.disk.text(.outbox).contains("\"to\":[{\"key\":\"\(a)\",\"pairing\":1,\"seq\":3},{\"key\":\"\(b)\",\"pairing\":2,\"seq\":1}]")
                      && lab.assistant.disk.order.prefix(2) == [.outbox, .pairings])
        log.check("OG4 the earlier entries name the first phone only: a phone paired later is never added",
                  machine().outbox.entries.prefix(2).allSatisfy { $0.recipients.count == 1 && $0.recipients.first?.key == a })
        // A result for one phone leaves no hole for the other.
        lab.ask(Lab.command("c1"), from: 1)
        lab.post("quattro")
        lab.mend(1)
        lab.session(0)
        log.check("OG5 a request's result is for the phone that asked only", lab.phones[1].shown.count == 3 && lab.phones[0].shown.allSatisfy { !$0.text.contains("\"result\"") },
                  "B \(lab.phones[1].shown.map { "\($0.number):\($0.text.prefix(30))" }) A \(lab.phones[0].shown.map { "\($0.number):\($0.text.prefix(30))" }) runs \(lab.assistant.effectRuns) counted \(lab.assistant.counted) B-out \(lab.phones[1].outcomes) B-un \(lab.phones[1].machine.unanswered) Bphase \(lab.phones[1].machine.currentPhase) rec \(lab.phones[1].machine.isReconciled)")
        log.check("OG6 and both phones see unbroken numbers: 1 to 4 on the first, 1 to 3 on the second",
                  lab.phones[0].shown.map { $0.number } == [1, 2, 3, 4] && lab.phones[1].shown.map { $0.number } == [1, 2, 3])
        log.refused("OG7 a control message of another transport cannot be put in the numbered stream", LinkFailure.transport) {
            let status = try ControlMessage(.status, [.text("state", "idle")])
            _ = try lab.assistant.machine.post(.control(status), to: .everyDevice, now: lab.now, entropy: &lab.entropy)
        }
        log.refused("OG8 a control message that does not fit one wrap is refused, not split", LinkFailure.tooLarge) {
            let lines = LinkJSON.array((0..<12).map { _ in .string(String(repeating: "x", count: 4_000)) })
            let result = try ControlMessage(.result, [.text("id", "big"), .flag("ok", true), .text("code", "done"), .init("lines", lines)])
            _ = try lab.assistant.machine.post(.control(result), to: .everyDevice, now: lab.now, entropy: &lab.entropy)
        }
        log.refused("OG9 an entry for a device that is not paired is refused", LinkFailure.unknownDevice) {
            _ = try lab.assistant.machine.post(.chat("x"), to: .only(CheckKeys.secret("og-nobody").publicKey), now: lab.now, entropy: &lab.entropy)
        }
    }

    private static func outgoingCounters(_ log: CheckLog) {
        let lab = Lab("og-counters")
        let machine = { lab.assistant.machine }
        lab.pair()
        lab.post("uno")
        lab.post("due")
        log.check("OG10 when everything is acknowledged the log is empty and the counter stays", machine().outbox.entries.isEmpty && machine().device(0).counter == 2)
        lab.post("tre")
        log.check("OG11 the next entry continues the numbers: an empty log does not reset them", lab.phones[0].shown.map { $0.number } == [1, 2, 3])
        lab.advance(1)
        log.check("OG11 nothing is remembered in memory about entries that left the log", lab.assistant.machine.lastTransmitted.isEmpty)
        lab.restartAssistant()
        lab.post("quattro")
        log.check("OG12 nor does a restart with an empty log", machine().device(0).counter == 4 && lab.phones[0].shown.last?.number == 4)
        // The counters' save fails after the entry was saved.
        lab.cut(1)
        lab.assistant.disk.failNext = [(.pairings, .before)]
        lab.post("cinque")
        log.check("OG13 if the counters cannot be saved after the entry was, the counter is still ahead in memory",
                  machine().device(0).counter == 5 && lab.assistant.disk.text(.pairings).contains("\"counter\":4"))
        lab.post("sei")
        log.check("OG14 so the next number is not a reuse", machine().outbox.entries.compactMap { $0.recipients.first?.number } == [5, 6])
        lab.assistant.disk.failNext = [(.pairings, .before)]
        lab.post("sette")
        lab.restartAssistant()
        log.check("OG15 after a crash at that point the restart takes the counter from the outbox",
                  machine().device(0).counter == 7 && lab.assistant.disk.text(.pairings).contains("\"counter\":7"))
        lab.mend(1)
        lab.session()
        log.check("OG16 and the phone gets 5, 6 and 7 once each", lab.phones[0].shown.map { $0.number } == [1, 2, 3, 4, 5, 6, 7])
        _ = try? lab.assistant.run(lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy), lab)
        lab.settle()
        lab.post("otto")
        log.check("OG17 a wipe does not reset the counter: the cutoff is 7 and the next entry is number 8",
                  machine().device(0).cutoff == 7 && machine().device(0).counter == 8 && lab.phones[0].shown.last?.number == 8)
        if let key = try? LinkPublicKey(hex: machine().device(0).key.hex) {
            _ = try? lab.assistant.run(lab.assistant.machine.unpair(key, now: lab.now), lab)
            lab.settle()
        }
        log.check("OG18 unpairing removes the device and tells the phone", machine().devices.isEmpty && lab.phones[0].unpairedCount == 1 && lab.phones[0].machine.currentPhase == .unpaired)
        // (Stage S6: a key that was removed on the computer is told so
        // again when it is heard, before its request is looked at; the
        // retired list's own guard is RE30, with a key that left by itself.)
        log.check("OG19 a key that was unpaired is never paired again, also with the right secret: a key is one pairing",
                  !lab.pair() && machine().devices.isEmpty && lab.assistant.count(.removedHeard) >= 1 && lab.assistant.count(.pairClosed) == 0
                      && machine().pairingIsOpen(now: lab.now) && lab.assistant.disk.text(.pairings).contains("\"retired\":[\"" + lab.phones[0].key.hex))
        let replacement = lab.addPhone(label: "og-counters-new-phone")
        lab.pair(1)
        lab.post("di nuovo")
        log.check("OG19 a new key is a new device: it starts at number 1 with the next pairing generation, and sees nothing older",
                  machine().device(0).pairingGeneration == 2 && machine().device(0).counter == 1 && replacement.shown.map { $0.number } == [1])
    }

    private static func outgoingAcknowledgements(_ log: CheckLog) {
        let lab = Lab("og-acks", phones: 3)
        let machine = { lab.assistant.machine }
        lab.pair(0)
        lab.pair(1)
        // The phones take nothing in: their acknowledgements are scripted below.
        lab.cut(1)
        lab.cut(2)
        for text in ["uno", "due", "tre"] { lab.post(text) }
        lab.offline = [3]
        lab.inject(ackUpto(99), from: 0, stored: false)
        log.check("OG20 an acknowledgement beyond the device's counter is refused", machine().device(0).acknowledged == 0 && lab.assistant.count(.ackBeyondCounter) == 1)
        lab.inject(ackUpto(2), from: 1, stored: false)
        log.check("OG21 an acknowledgement counts for the stream of the phone that signed it and no other",
                  machine().device(1).acknowledged == 2 && machine().device(0).acknowledged == 0)
        // The second phone claims to be the first in a tag.
        lab.inject(LinkEnvelope(
            body: .chat("as the first"), sentAt: lab.now, messageID: "forged", number: 1, generation: 0, role: .assistant,
            originDevice: LinkEnvelope.shortID(of: lab.phones[0].key), acknowledges: 3), from: 1)
        log.check("OG22 the acknowledgement tag on an item counts for its signer too, whatever its dev tag says",
                  machine().device(1).acknowledged == 3 && machine().device(0).acknowledged == 0)
        log.check("OG23 and the item is the signer's: dev and role tags are not consulted (plan §4.7 item 13)",
                  lab.assistant.processed.last?.device == lab.phones[1].key && lab.assistant.texts == ["as the first"])
        lab.offline = []
        lab.inject(ackUpto(1), from: 2, stored: false)
        log.check("OG24 an acknowledgement in a seal by a key that is not paired is dropped at the door", machine().device(0).acknowledged == 0 && lab.assistant.intake.unknownWraps == 1)
        lab.inject(ackUpto(2), from: 0, stored: true)
        log.check("OG25 a cumulative acknowledgement in a stored wrap is not the way it travels: refused", machine().device(0).acknowledged == 0 && lab.assistant.count(.refusedShape) == 1)
        lab.inject(ackUpto(2), from: 0, stored: false)
        lab.inject(ackUpto(1), from: 0, stored: false)
        log.check("OG26 a later, lower acknowledgement changes nothing", machine().device(0).acknowledged == 2)
    }

    private static func outgoingRemoval(_ log: CheckLog) {
        let lab = Lab("og-removal", phones: 2)
        let machine = { lab.assistant.machine }
        lab.pair(0)
        lab.pair(1)
        lab.cut(2)
        lab.assistant.disk.order = []
        lab.post("per tutti e due")
        log.check("OG27 an entry acknowledged by one of its two phones stays", machine().device(0).acknowledged == 1 && machine().outbox.entries.count == 1)
        log.check("OG28 the acknowledged position is saved before anything is removed", lab.assistant.disk.order == [.outbox, .pairings, .pairings])
        lab.advance(25)
        log.check("OG29 it is not transmitted again to the phone that has it", lab.phones[0].count(.duplicate) == 0)
        lab.assistant.disk.failNext = [(.outbox, .before)]
        lab.mend(2)
        lab.session(1)
        log.check("OG30 when the last phone acknowledges and the removal cannot be saved, memory has let go and the file still holds the entry",
                  machine().device(1).acknowledged == 1 && machine().outbox.entries.isEmpty && lab.assistant.disk.text(.outbox).contains("per tutti e due"))
        lab.restartAssistant()
        log.check("OG31 a restart on that file removes it: a crash during removal leaves the old log or the new one, never a resend",
                  machine().outbox.entries.isEmpty && !lab.assistant.disk.text(.outbox).contains("per tutti e due")
                      && lab.phones[0].shown.count == 1 && lab.phones[1].shown.count == 1)
        // Unpairing ends a phone's obligations and nobody else's.
        lab.cut(1)
        lab.cut(2)
        lab.post("ancora per tutti e due")
        _ = try? lab.assistant.run(lab.assistant.machine.unpair(lab.phones[0].key, now: lab.now), lab)
        log.check("OG32 an entry shared with an unpaired phone stays for the other", machine().outbox.entries.count == 1 && machine().devices.count == 1)
        _ = try? lab.assistant.run(lab.assistant.machine.unpair(lab.phones[1].key, now: lab.now), lab)
        log.check("OG33 and goes when nobody is owed it", machine().outbox.entries.isEmpty)
    }

    private static func outgoingRetention(_ log: CheckLog) {
        let lab = Lab("og-retention")
        let machine = { lab.assistant.machine }
        let phone = lab.phones[0]
        lab.pair()
        lab.post("visto")
        lab.cut(1)
        lab.post("vecchio 1")
        lab.post("vecchio 2")
        lab.advance(AssistantLink.retentionSeconds - 10)
        lab.post("recente")
        lab.assistant.disk.order = []
        lab.advance(9)
        log.check("OG34 one second before thirty days the unacknowledged entries are still there", machine().outbox.entries.count == 3 && machine().device(0).floor == 0)
        lab.advance(1)
        log.check("OG35 at thirty days they are dropped and the device's floor is their highest number",
                  machine().outbox.entries.count == 1 && machine().device(0).floor == 3 && lab.assistant.disk.text(.pairings).contains("\"floor\":3"))
        log.check("OG36 the floor is saved before the entries are removed", lab.assistant.disk.order.prefix(2) == [.pairings, .outbox])
        // The relay still holds the old wraps? Not after 30 days (they expired); the phone learns from the floor.
        lab.mend(1)
        lab.session()
        log.check("OG37 the returning phone is told the floor, moves past the gap and says so; it does not wait for the numbers",
                  phone.lost == [3] && phone.shown.map { $0.number } == [1, 4] && phone.shown.last?.text == "recente" && phone.machine.storedThrough == 4)
        // Floor saved, removal not: the entries are never transmitted again.
        lab.cut(1)
        lab.post("da perdere")
        lab.assistant.disk.failNext = [(.outbox, .before)]
        lab.advance(AssistantLink.retentionSeconds)
        log.check("OG38 with the floor saved and the removal failed, the entry is still in the file", machine().device(0).floor == 5 && lab.assistant.disk.text(.outbox).contains("da perdere"))
        lab.restartAssistant()
        lab.mend(1)
        lab.session()
        log.check("OG39 after a restart it is gone and was not sent again", machine().outbox.entries.isEmpty && !phone.shown.contains { $0.text == "da perdere" } && phone.lost == [3, 5])
    }

    private static func outgoingFiles(_ log: CheckLog) {
        for file in [LinkFile.pairings, .outbox, .receipts] {
            let lab = Lab("og-files-\(file.rawValue)")
            lab.pair()
            lab.cut(0)
            lab.say("in arrivo")
            lab.post("in attesa")
            let before = lab.assistant.disk.files
            lab.assistant.disk.unreadable = [file]
            lab.restartAssistant()
            log.check("OG40 a \(file.rawValue) that cannot be read is not taken for empty: the link pauses and names the file",
                      lab.assistant.machine.currentPhase == .paused(file) && lab.assistant.machine.removalGate() == .unknown)
            log.refused("OG41 paused, it writes nothing (\(file.rawValue))", LinkFailure.notReady) {
                _ = try lab.assistant.machine.post(.chat("x"), to: .everyDevice, now: lab.now, entropy: &lab.entropy)
            }
            lab.mend(0)
            log.check("OG42 and takes nothing in (\(file.rawValue)): the files are as they were",
                      lab.assistant.texts.isEmpty && lab.assistant.count(.notReady) >= 1
                          && LinkFile.allCases.allSatisfy { lab.assistant.disk.files[$0] == before[$0] })
            lab.assistant.disk.unreadable = []
            let foreign = String(decoding: before[file] ?? [], as: UTF8.self).replacingOccurrences(of: "{\"v\":1,", with: "{\"v\":1,\"surprise\":true,")
            lab.assistant.disk.files[file] = Array(foreign.utf8)
            lab.restartAssistant()
            log.check("OG43 a \(file.rawValue) that is this build's file plus one member it does not write pauses the link too",
                      foreign.contains("surprise") && lab.assistant.machine.currentPhase == .paused(file))
            lab.assistant.disk.files[file] = before[file]
            lab.restartAssistant()
            lab.advance(5)
            log.check("OG44 with the file back, the link is ready and the waiting item is accepted (\(file.rawValue))",
                      lab.assistant.machine.currentPhase == .ready && lab.assistant.texts == ["in arrivo"] && lab.phones[0].stored == ["in attesa"],
                      "phase \(lab.assistant.machine.currentPhase) texts \(lab.assistant.texts) shown \(lab.phones[0].shown.map { $0.text }) outbox \(lab.assistant.machine.outbox.entries.count) dev \(lab.assistant.machine.devices.map { "\($0.counter)/\($0.acknowledged)" }) sess \(lab.assistant.machine.sessions.values.map { "\($0.reconciled) \($0.number)" }) phone rec \(lab.phones[0].machine.isReconciled) pcount \(lab.phones[0].counted) have \(lab.phones[0].machine.storedThrough)")
        }
        let versions = Lab("og-version")
        versions.assistant.disk.files[.pairings] = Array("{\"v\":2,\"wipe\":0,\"pairings\":0,\"devices\":[],\"retired\":[]}".utf8)
        versions.restartAssistant()
        log.check("OG45 a file of another version is not read", versions.assistant.machine.currentPhase == .paused(.pairings))
        versions.assistant.disk.files[.pairings] = Array("{\"v\":1,\"wipe\":0,\"pairings\":0,\"devices\":[],\"retired\":[]}".utf8)
        versions.restartAssistant()
        log.check("OG45 the same file as version 1 is", versions.assistant.machine.currentPhase == .ready)
    }
}
