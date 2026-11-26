/// Stage S11: the library's own notion of a phone being there
/// (`lastHeard`, which decides the resends to a present phone) moves only
/// on a live delivery. What a relay serves from its store again after a
/// restart or a reconnection (backlog) is handled as before (sessions,
/// numbering, answers) but does not make the phone heard.
extension BrigliaLinkSelfCheck {
    static func checkPresence(_ log: CheckLog) {
        let lab = Lab("presence", phones: 2)
        guard lab.pair(0) else {
            log.check("LH0p a phone paired", false)
            return
        }
        let phone = lab.assistant.machine.device(0).key
        let paired = lab.assistant.machine.lastHeard(phone) != nil
        // The assistant starts again; the phone's hello and reconcile reach
        // it as backlog only.
        lab.assistant.start(lab)
        lab.assistant.backlog = true
        lab.advance(60)
        lab.phones[0].start(lab)
        lab.settle()
        let reconciled = lab.phones[0].machine.isReconciled
        let fromBacklog = lab.assistant.machine.lastHeard(phone)
        log.check("LH1 after a restart, a session the phone opens through backlog only is answered as before (the phone is reconciled) but the phone is not heard: lastHeard stays empty",
                  paired && reconciled && fromBacklog == nil, "paired \(paired) reconciled \(reconciled) lastHeard \(String(describing: fromBacklog))")
        // A text through backlog is taken, and still does not make it heard.
        let texts = lab.assistant.texts.count
        let said = lab.say("LH2 through backlog")
        lab.settle()
        log.check("LH2 a text served as backlog is taken (once), and the phone is still not heard",
                  said && lab.assistant.texts.count == texts + 1 && lab.assistant.machine.lastHeard(phone) == nil,
                  "said \(said) texts \(texts)→\(lab.assistant.texts.count) lastHeard \(String(describing: lab.assistant.machine.lastHeard(phone)))")
        // Live again: the next frame makes it heard, at that moment.
        lab.assistant.backlog = false
        let liveSaid = lab.say("LH3 live")
        lab.settle()
        log.check("LH3 the next frame delivered live makes the phone heard at that moment",
                  liveSaid && lab.assistant.machine.lastHeard(phone) == lab.now, "lastHeard \(String(describing: lab.assistant.machine.lastHeard(phone))) now \(lab.now)")
        // A pairing that reaches the assistant as backlog only pairs, and
        // does not make the new phone heard.
        lab.assistant.backlog = true
        let second = lab.pair(1, name: "iPad")
        let secondKey = lab.assistant.machine.device(1).key
        log.check("LH4 a phone paired through backlog only (its pairing request served from a relay's store) is paired but not heard",
                  second && lab.assistant.machine.devices.count == 2 && lab.assistant.machine.lastHeard(secondKey) == nil,
                  "paired \(second) devices \(lab.assistant.machine.devices.count) lastHeard \(String(describing: lab.assistant.machine.lastHeard(secondKey)))")
        lab.assistant.backlog = false
    }
}
