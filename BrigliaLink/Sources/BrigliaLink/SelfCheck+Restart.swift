import Foundation

extension BrigliaLinkSelfCheck {
    /// Restart at every persistence point (plan §14.1 row S3): one scenario
    /// is run again and again, and each time the process of one end dies
    /// at another save, once just before the save took effect and once
    /// just after. Whatever the point, the ends must finish in a state
    /// where nothing was accepted, run or shown twice, no number was
    /// reused or skipped, and nothing waits for ever.
    ///
    /// The sweep over every point runs the two state machines against each
    /// other without gift wraps and relays (their files and the hosts'
    /// stores are the same); a second, coarser sweep goes through the fake
    /// relay, where a restarted end is also served everything again.
    static func checkRestart(_ log: CheckLog) {
        let reference = Lab("restart", direct: true)
        scenario(reference)
        let assistantPoints = reference.assistant.disk.points
        let phonePoints = reference.phones[0].disk.points
        let problems = verdict(reference, crashed: false)
        log.check("RS1 the scenario without a crash ends clean: every text accepted once, every request run once, every entry shown once",
                  problems.isEmpty && reference.assistant.texts == ["uno", "due"] && reference.assistant.effectRuns.count == 3
                      && reference.phones[0].stored.count == 4, problems.joined(separator: "; "))
        log.check("RS2 it passes through all three of the assistant's files and the host's own stores",
                  Set(reference.assistant.disk.order) == [.pairings, .outbox, .receipts] && assistantPoints >= 25 && phonePoints >= 12)
        var failures: [String] = []
        var runs = 0
        for point in 1...assistantPoints {
            for fault in [LabDisk.Fault.before, .after] {
                let lab = Lab("restart", direct: true)
                lab.assistant.disk.crashAt = point
                lab.assistant.disk.crashFault = fault
                scenario(lab)
                runs += 1
                let found = verdict(lab, crashed: true)
                if !found.isEmpty { failures.append("assistant save \(point) \(fault): " + found.joined(separator: ", ")) }
            }
        }
        log.check("RS3 the assistant's process dying at each of its \(assistantPoints) saves, before or after the save took effect (\(runs) runs)",
                  failures.isEmpty, failures.prefix(6).joined(separator: " | "))
        failures = []
        runs = 0
        for point in 1...phonePoints {
            for fault in [LabDisk.Fault.before, .after] {
                let lab = Lab("restart", direct: true)
                lab.phones[0].disk.crashAt = point
                lab.phones[0].disk.crashFault = fault
                scenario(lab)
                runs += 1
                let found = verdict(lab, crashed: true)
                if !found.isEmpty { failures.append("phone save \(point) \(fault): " + found.joined(separator: ", ")) }
            }
        }
        log.check("RS4 the phone's process dying at each of its \(phonePoints) saves, before or after the save took effect (\(runs) runs)",
                  failures.isEmpty, failures.prefix(6).joined(separator: " | "))
        restartThroughRelay(log)
        restartAcrossWipe(log)
    }

    /// The same sweep over a scenario with a wipe in the middle.
    private static func restartAcrossWipe(_ log: CheckLog) {
        let reference = Lab("restart-wipe", direct: true)
        wipeScenario(reference)
        let problems = wipeVerdict(reference, crashed: false)
        let assistantPoints = reference.assistant.disk.points
        let phonePoints = reference.phones[0].disk.points
        log.check("RS7 a scenario with a wipe in the middle ends clean without a crash: the old chat erased, the wipe acknowledged, what came after it delivered",
                  problems.isEmpty && reference.phones[0].stored.first == "dopo" && reference.assistant.texts == ["prima", "nuova"],
                  problems.joined(separator: "; "))
        var failures: [String] = []
        var runs = 0
        for point in 1...assistantPoints {
            for fault in [LabDisk.Fault.before, .after] {
                let lab = Lab("restart-wipe", direct: true)
                lab.assistant.disk.crashAt = point
                lab.assistant.disk.crashFault = fault
                wipeScenario(lab)
                runs += 1
                let found = wipeVerdict(lab, crashed: true)
                if !found.isEmpty { failures.append("assistant save \(point) \(fault): " + found.joined(separator: ", ")) }
            }
        }
        log.check("RS8 with the assistant's process dying at each of its \(assistantPoints) saves, before or after the save took effect (\(runs) runs)",
                  failures.isEmpty, failures.prefix(6).joined(separator: " | "))
        failures = []
        runs = 0
        for point in 1...phonePoints {
            for fault in [LabDisk.Fault.before, .after] {
                let lab = Lab("restart-wipe", direct: true)
                lab.phones[0].disk.crashAt = point
                lab.phones[0].disk.crashFault = fault
                wipeScenario(lab)
                runs += 1
                let found = wipeVerdict(lab, crashed: true)
                if !found.isEmpty { failures.append("phone save \(point) \(fault): " + found.joined(separator: ", ")) }
            }
        }
        log.check("RS9 and with the phone's process dying at each of its \(phonePoints) saves, the app's own erasing among them (\(runs) runs)",
                  failures.isEmpty, failures.prefix(6).joined(separator: " | "))
    }

    /// Texts and a key before a wipe, the wipe, texts and a key after it.
    /// No session is opened by hand: the ends must find each other.
    private static func wipeScenario(_ lab: Lab) {
        let phone = lab.phones[0]
        var tries = 0
        while phone.machine.currentPhase != .paired, tries < 6 {
            tries += 1
            if phone.machine.currentPhase == .unpaired || !lab.assistant.machine.pairingIsOpen(now: lab.now) { lab.pair() }
            lab.advance(5)
        }
        lab.say("prima")
        lab.post("vecchio")
        lab.ask(Lab.keyAdd("k0", key: "sk-or-synthetic"))
        lab.advance(5)
        // The wipe, until it is committed (it refuses while a handler runs
        // and fails when the process dies under it).
        tries = 0
        while lab.assistant.machine.wipeGeneration == 0, tries < 6 {
            tries += 1
            if let effects = try? lab.assistant.machine.wipe(now: lab.now, entropy: &lab.entropy) { lab.assistant.run(effects, lab) }
            lab.settle()
            lab.advance(5)
        }
        lab.post("dopo")
        lab.advance(5)
        lab.say("nuova")
        lab.ask(Lab.keyAdd("k1", key: "sk-or-synthetic"))
        for seconds in [5, 15, 60, 300, 300, 300] as [Int64] { lab.advance(seconds) }
    }

    private static func wipeVerdict(_ lab: Lab, crashed: Bool) -> [String] {
        var problems: [String] = []
        let phone = lab.phones[0]
        let assistant = lab.assistant
        guard assistant.machine.currentPhase == .ready, phone.machine.currentPhase == .paired, let device = assistant.machine.devices.first else {
            return ["not paired and ready at the end"]
        }
        // The wipe happened, was carried out by the app, and was acknowledged.
        if assistant.machine.wipeGeneration != 1 || phone.machine.wipeGeneration != 1 || device.wipeAcknowledged != 1 {
            problems.append("generations: assistant \(assistant.machine.wipeGeneration), phone \(phone.machine.wipeGeneration), acknowledged \(device.wipeAcknowledged)")
        }
        if phone.machine.mustErase || phone.erased < 1 { problems.append("the app erased \(phone.erased) times, duty \(phone.machine.mustErase)") }
        if phone.stored.contains("vecchio") { problems.append("the old chat is still on the phone") }
        // The ends found each other without help.
        if !phone.machine.isReconciled || assistant.machine.sessions[phone.key.hex]?.reconciled != true {
            problems.append("not reconciled at the end")
        }
        // Nothing of the old generation is left in the receipts.
        if assistant.machine.receipts.requests.contains(where: { $0.generation != 1 }) { problems.append("a request record of the old generation") }
        if assistant.machine.receipts.devices.contains(where: { $0.generation != 1 }) { problems.append("a ledger of the old generation") }
        // Nothing twice, nothing waiting.
        for (id, runs) in assistant.effectRuns where runs > 1 { problems.append("effect \(id) ran \(runs) times") }
        if assistant.texts.count != Set(assistant.texts).count { problems.append("a text accepted twice") }
        if !crashed, assistant.texts != ["prima", "nuova"] { problems.append("texts \(assistant.texts)") }
        if !crashed, assistant.effectRuns["k0"] != 1 || assistant.effectRuns["k1"] != 1 { problems.append("effects \(assistant.effectRuns)") }
        problems += leftovers(phone)
        if phone.machine.unanswered != 0 { problems.append("\(phone.machine.unanswered) item(s) of the phone unanswered") }
        if !assistant.machine.outbox.entries.isEmpty { problems.append("\(assistant.machine.outbox.entries.count) entr(ies) never acknowledged") }
        if assistant.machine.removalGate() != .clear { problems.append("a receipt is still unsettled") }
        let ledger = assistant.machine.receipts.devices.first
        if (ledger?.accepted ?? 0) != phone.machine.document.nextNumber - 1 || !(ledger?.receipts.isEmpty ?? true) {
            problems.append("accepted \(ledger?.accepted ?? -1) of \(phone.machine.document.nextNumber - 1) numbers")
        }
        // The phone holds exactly what was numbered after the wipe, once, in order.
        let numbers = phone.chat.keys.sorted()
        let expected = device.cutoff < device.counter ? Array((device.cutoff + 1)...device.counter) : []
        if numbers != expected || device.acknowledged != device.counter {
            problems.append("the phone stored \(numbers), cutoff \(device.cutoff), counter \(device.counter), acknowledged \(device.acknowledged)")
        }
        if phone.stored.filter({ $0 == "dopo" }).count > 1 { problems.append("an entry stored twice") }
        if !crashed, phone.stored.first != "dopo" { problems.append("stored \(phone.stored.prefix(2))") }
        return problems
    }

    private static func restartThroughRelay(_ log: CheckLog) {
        let reference = Lab("restart-relay")
        scenario(reference)
        let problems = verdict(reference, crashed: false)
        log.check("RS5 the same scenario through the fake relay ends clean", problems.isEmpty, problems.joined(separator: "; "))
        var failures: [String] = []
        var runs = 0
        for point in stride(from: 2, through: reference.assistant.disk.points, by: 5) {
            for fault in [LabDisk.Fault.before, .after] {
                let lab = Lab("restart-relay")
                lab.assistant.disk.crashAt = point
                lab.assistant.disk.crashFault = fault
                scenario(lab)
                runs += 1
                let found = verdict(lab, crashed: true)
                if !found.isEmpty { failures.append("assistant save \(point) \(fault): " + found.joined(separator: ", ")) }
            }
        }
        for point in stride(from: 2, through: reference.phones[0].disk.points, by: 5) {
            for fault in [LabDisk.Fault.before, .after] {
                let lab = Lab("restart-relay")
                lab.phones[0].disk.crashAt = point
                lab.phones[0].disk.crashFault = fault
                scenario(lab)
                runs += 1
                let found = verdict(lab, crashed: true)
                if !found.isEmpty { failures.append("phone save \(point) \(fault): " + found.joined(separator: ", ")) }
            }
        }
        log.check("RS6 and with a process dying at every fifth save of either end, before and after the save took effect, the relay serving the restarted end everything again (\(runs) runs)",
                  failures.isEmpty, failures.prefix(6).joined(separator: " | "))
    }

    /// Pairing, texts both ways, a command, a key, a sign-in address, with
    /// time passing so that everything unanswered is transmitted again.
    /// (A wipe is in the second scenario, below.)
    private static func scenario(_ lab: Lab) {
        let phone = lab.phones[0]
        var tries = 0
        while phone.machine.currentPhase != .paired, tries < 6 {
            tries += 1
            if phone.machine.currentPhase == .unpaired || !lab.assistant.machine.pairingIsOpen(now: lab.now) { lab.pair() }
            lab.advance(5)
        }
        lab.say("uno")
        lab.ask(Lab.command("c1"))
        lab.post("risposta")
        lab.ask(Lab.keyAdd("k1", key: "sk-or-synthetic"))
        lab.say("signin:http://localhost:1455/cb?code=synthetic")
        lab.say("due")
        lab.post("fine")
        // No session is opened by hand at the end: whatever a crash
        // interrupted, the ends must find each other again by themselves.
        for seconds in [5, 15, 60, 300, 300, 300, 300] as [Int64] { lab.advance(seconds) }
    }

    /// What the phone still holds in memory that should be gone at the
    /// end: a request waiting for its answer, a `sync` waiting to be
    /// confirmed, an entry waiting for an earlier one.
    private static func leftovers(_ phone: LabPhone) -> [String] {
        var problems: [String] = []
        if !phone.machine.pendingRequests.isEmpty { problems.append("\(phone.machine.pendingRequests.count) request(s) still waiting on the phone") }
        if phone.machine.unconfirmed != nil { problems.append("the phone's sync was never confirmed") }
        if !phone.machine.waiting.isEmpty { problems.append("\(phone.machine.waiting.count) entr(ies) waiting out of order on the phone") }
        return problems
    }

    /// What is wrong with the end state; empty when nothing is.
    private static func verdict(_ lab: Lab, crashed: Bool) -> [String] {
        var problems: [String] = []
        let phone = lab.phones[0]
        let assistant = lab.assistant
        guard assistant.machine.currentPhase == .ready, phone.machine.currentPhase == .paired, let device = assistant.machine.devices.first else {
            return ["not paired and ready at the end"]
        }
        // The ends found each other without help.
        if !phone.machine.isReconciled || assistant.machine.sessions[phone.key.hex]?.reconciled != true {
            problems.append("not reconciled at the end")
        }
        // Nothing accepted or run twice.
        for text in ["uno", "due"] {
            let count = assistant.texts.filter { $0 == text }.count
            if count > 1 { problems.append("'\(text)' accepted \(count) times") }
            // The phone had saved it (its number exists), so it must have arrived.
            if count == 0, !crashed { problems.append("'\(text)' not accepted") }
        }
        if assistant.texts.count != Set(assistant.texts).count { problems.append("a text accepted twice") }
        for (id, runs) in assistant.effectRuns where runs > 1 { problems.append("effect \(id) ran \(runs) times") }
        // Nothing waits for ever.
        problems += leftovers(phone)
        if phone.machine.unanswered != 0 { problems.append("\(phone.machine.unanswered) item(s) of the phone unanswered") }
        if !assistant.machine.outbox.entries.isEmpty { problems.append("\(assistant.machine.outbox.entries.count) entr(ies) never acknowledged") }
        if assistant.machine.removalGate() != .clear { problems.append("a receipt is still unsettled") }
        // The phone's stream at the assistant: every number it gave out is settled, none skipped.
        let ledger = assistant.machine.receipts.devices.first
        if (ledger?.accepted ?? 0) != phone.machine.document.nextNumber - 1 || !(ledger?.receipts.isEmpty ?? true) {
            problems.append("accepted \(ledger?.accepted ?? -1) of \(phone.machine.document.nextNumber - 1) numbers")
        }
        // Every text the phone's file ever held was accepted exactly once.
        let accepted = Set(assistant.texts)
        if !crashed, accepted != ["uno", "due"] { problems.append("texts \(assistant.texts)") }
        // The assistant's stream on the phone: unbroken numbers, each stored once, in order.
        let numbers = phone.chat.keys.sorted()
        if numbers != Array(1...max(1, Int64(numbers.count))).prefix(numbers.count).map({ $0 }) { problems.append("the phone stored numbers \(numbers)") }
        if Int64(numbers.count) != device.counter || device.acknowledged != device.counter {
            problems.append("stored \(numbers.count), counter \(device.counter), acknowledged \(device.acknowledged)")
        }
        let order = phone.stored.filter { $0 == "risposta" || $0 == "fine" }
        if order.count == 2, order != ["risposta", "fine"] { problems.append("entries out of order") }
        if phone.stored.filter({ $0 == "risposta" }).count > 1 || phone.stored.filter({ $0 == "fine" }).count > 1 { problems.append("an entry stored twice") }
        // A request that ran has its answer; one that is uncertain did not run twice.
        for id in ["c1", "k1"] {
            let final = phone.states(of: id).last ?? "none"
            if !["result", "uncertain", "accepted"].contains(final), !(crashed && final == "none") { problems.append("request \(id) ended as \(final)") }
        }
        return problems
    }
}
