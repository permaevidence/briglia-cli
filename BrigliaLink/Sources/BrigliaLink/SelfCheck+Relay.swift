import Foundation

extension BrigliaLinkSelfCheck {
    /// Both ends through fake relays that lose, repeat, reorder and replay
    /// (plan §14.1 row S3, §15.1).
    static func checkRelay(_ log: CheckLog) {
        relayBasics(log)
        relayLoss(log)
        relayDuplicates(log)
        relayReorder(log)
        relayReplay(log)
        relayForgets(log)
        relayAuth(log)
    }

    private static func relayBasics(_ log: CheckLog) {
        let lab = Lab("basics")
        let phone = lab.phones[0]
        log.check("FR1 a phone pairs through the relay and its first session is reconciled", lab.pair()
            && lab.assistant.machine.devices.count == 1 && phone.pairedCount == 1 && lab.assistant.paired.count == 1)
        log.check("FR2 a text from the phone is accepted once and answered",
                  lab.say("ciao") && lab.assistant.texts == ["ciao"] && phone.machine.unanswered == 0
                      && phone.outcomes.map { $0.state } == ["message"])
        log.check("FR3 a text from the assistant is shown once, stored and acknowledged",
                  lab.post("eccomi") && phone.stored == ["eccomi"] && phone.shown.count == 1
                      && lab.assistant.machine.device(0).acknowledged == 1 && lab.assistant.machine.outbox.entries.isEmpty)
        log.check("FR4 every wrap on the relay is addressed by p tag only and carries an expiration",
                  lab.relays[0].storedEvents.allSatisfy { $0.kind == 1059 && (try? Expiration.value(in: $0.tags)) != nil })
    }

    private static func relayLoss(_ log: CheckLog) {
        let lab = Lab("loss")
        let phone = lab.phones[0]
        lab.pair()
        lab.relays[0].faults.loseNext = 1
        lab.say("uno")
        log.check("FR5 a wrap the relay acknowledged and lost is not delivered", lab.assistant.texts.isEmpty && phone.machine.unanswered == 1)
        lab.advance(5)
        log.check("FR6 the phone's resend after 5 s delivers it, once", lab.assistant.texts == ["uno"] && phone.machine.unanswered == 0)
        lab.relays[0].faults.ignoreNext = 1
        lab.say("due")
        lab.advance(4)
        log.check("FR7 a wrap the relay ignored is not resent before its time", lab.assistant.texts == ["uno"])
        lab.advance(1)
        log.check("FR8 and is delivered by the resend", lab.assistant.texts == ["uno", "due"])
        // The assistant's answer is lost: the phone resends, and the
        // answer is repeated from the receipt without a second acceptance.
        lab.carries = { end, _ in end != 0 }
        lab.say("tre")
        log.check("FR9 with the assistant's answer lost the item stays in the phone's outbox", phone.machine.unanswered == 1 && lab.assistant.texts.count == 3)
        lab.carries = { _, _ in true }
        lab.advance(5)
        log.check("FR10 the resend is answered from the receipt: accepted once, the outbox empties",
                  lab.assistant.texts == ["uno", "due", "tre"] && phone.machine.unanswered == 0)
        // An entry of the assistant is lost: the present phone gets it again after 20 s.
        lab.relays[0].faults.loseNext = 1
        lab.post("risposta")
        log.check("FR11 an entry the relay lost is not shown", phone.stored.isEmpty)
        lab.advance(19)
        log.check("FR12 nor resent before 20 s", phone.stored.isEmpty)
        lab.advance(1)
        log.check("FR13 it is transmitted again after 20 s to the present phone, and shown once",
                  phone.stored == ["risposta"] && phone.shown.count == 1)
    }

    private static func relayDuplicates(_ log: CheckLog) {
        let lab = Lab("duplicates", relays: 3)
        for index in lab.relays.indices { lab.relays[index].faults.duplicate = true }
        let phone = lab.phones[0]
        lab.pair()
        lab.say("a")
        lab.say("b")
        lab.post("c")
        lab.post("d")
        log.check("FR14 three relays that each deliver twice: every text is accepted once, in order", lab.assistant.texts == ["a", "b"])
        log.check("FR15 and every entry is shown once, in order", phone.shown.map { $0.text } == ["c", "d"] && phone.stored == ["c", "d"])
        log.check("FR16 the copies were dropped at the door by wrap id", lab.assistant.processed.count == 2)
    }

    private static func relayReorder(_ log: CheckLog) {
        let lab = Lab("reorder")
        let phone = lab.phones[0]
        lab.pair()
        lab.cut(1)
        for text in ["1", "2", "3", "4", "5"] { lab.post(text) }
        lab.relays[0].faults.reverse = true
        lab.mend(1)
        lab.session()
        log.check("FR17 five entries served newest first are shown in number order, once each",
                  phone.shown.map { $0.text } == ["1", "2", "3", "4", "5"] && phone.shown.map { $0.number } == [1, 2, 3, 4, 5])
        lab.cut(0)
        for text in ["a", "b", "c", "d"] { lab.say(text) }
        lab.mend(0)
        log.check("FR18 four items served newest first are admitted in number order, once each", lab.assistant.texts == ["a", "b", "c", "d"])
        log.check("FR19 items that arrived ahead of a gap waited for it", lab.assistant.count(.gap) >= 1)
    }

    private static func relayReplay(_ log: CheckLog) {
        let lab = Lab("replay")
        let phone = lab.phones[0]
        lab.pair()
        lab.say("uno")
        lab.ask(Lab.command("c1"))
        lab.post("due")
        let texts = lab.assistant.texts
        let runs = lab.assistant.effectRuns
        let shown = phone.shown.count
        // New ends of memory: the door no longer knows any wrap id.
        lab.assistant.intake = LinkIntake()
        phone.intake = LinkIntake()
        for delivery in lab.relays[0].replayEverything() { lab.route(delivery, relay: 0) }
        lab.settle()
        log.check("FR20 a relay that replays every wrap it ever stored makes nothing happen twice at the assistant",
                  lab.assistant.texts == texts && lab.assistant.effectRuns == runs && runs["c1"] == 1)
        log.check("FR21 nor on the phone", phone.shown.count == shown && phone.stored.count == shown)
        log.check("FR22 the replayed items were answered again from their receipts", phone.machine.unanswered == 0)
    }

    private static func relayForgets(_ log: CheckLog) {
        let lab = Lab("forgets")
        let phone = lab.phones[0]
        lab.pair()
        lab.cut(1)
        for text in ["x", "y", "z"] { lab.post(text) }
        lab.relays[0].forgetEverything()
        lab.mend(1)
        log.check("FR23 a relay that forgot three entries has nothing for the returning phone", phone.stored.isEmpty)
        lab.session()
        log.check("FR24 the phone's sync brings them from the outgoing log, in order", phone.stored == ["x", "y", "z"])
        log.check("FR25 and the log empties when they are acknowledged", lab.assistant.machine.outbox.entries.isEmpty)
    }

    private static func relayAuth(_ log: CheckLog) {
        let lab = Lab("auth", start: false)
        lab.relays[0].faults.requireAuth = true
        lab.assistant.start(lab)
        lab.plugIn(0)
        lab.plugIn(1)
        lab.settle()
        let phone = lab.phones[0]
        log.check("FR26 through a relay that demands NIP-42 authentication the phone pairs", lab.pair())
        log.check("FR27 and texts travel both ways", lab.say("ciao") && lab.post("eccomi") && lab.assistant.texts == ["ciao"] && phone.stored == ["eccomi"])
        // A stranger asks for the phone's wraps.
        let stranger = CheckKeys.secret("lab-stranger")
        var entropy = ScriptedEntropy(seed: "lab-stranger")
        let attached = lab.relays[0].attach()
        var session = RelaySession(
            address: lab.relays[0].address, subscription: "spy",
            filter: RelayFilter(kinds: [1059], recipients: [phone.key.hex]))
        var frames = attached.frames
        var served = 0
        var ended = false
        var outputs = session.connectionUp()
        var rounds = 0
        while rounds < 20, !(outputs.isEmpty && frames.isEmpty) {
            rounds += 1
            for output in outputs {
                switch output {
                case .transmit(let frame):
                    frames += lab.relays[0].received(Array(frame.utf8), from: attached.client, now: lab.now).map { $0.frame }
                case .event: served += 1
                case .subscriptionEnded: ended = true
                default: break
                }
            }
            outputs = frames.isEmpty ? [] : session.received(Array(frames.removeFirst().utf8), secret: stranger, now: lab.now, entropy: &entropy)
        }
        log.check("FR28 a stranger who authenticates is still not served another key's wraps", served == 0 && ended && session.isAuthenticated)
    }
}
