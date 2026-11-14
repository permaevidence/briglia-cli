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
    }

    private static func restartThroughRelay(_ log: CheckLog) {
        let reference = Lab("restart-relay")
        scenario(reference)
        let problems = verdict(reference, crashed: false)
        log.check("RS5 the same scenario through the fake relay ends clean", problems.isEmpty, problems.joined(separator: "; "))
        var failures: [String] = []
        var runs = 0
        for point in stride(from: 2, through: reference.assistant.disk.points, by: 5) {
            let lab = Lab("restart-relay")
            lab.assistant.disk.crashAt = point
            lab.assistant.disk.crashFault = runs % 2 == 0 ? .after : .before
            scenario(lab)
            runs += 1
            let found = verdict(lab, crashed: true)
            if !found.isEmpty { failures.append("assistant save \(point): " + found.joined(separator: ", ")) }
        }
        for point in stride(from: 2, through: reference.phones[0].disk.points, by: 5) {
            let lab = Lab("restart-relay")
            lab.phones[0].disk.crashAt = point
            lab.phones[0].disk.crashFault = runs % 2 == 0 ? .after : .before
            scenario(lab)
            runs += 1
            let found = verdict(lab, crashed: true)
            if !found.isEmpty { failures.append("phone save \(point): " + found.joined(separator: ", ")) }
        }
        log.check("RS6 and with a process dying at every fifth save of either end, the relay serving the restarted end everything again (\(runs) runs)",
                  failures.isEmpty, failures.prefix(6).joined(separator: " | "))
    }

    /// Pairing, texts both ways, a command, a key, a sign-in address, with
    /// time passing so that everything unanswered is transmitted again.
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
        for _ in 0..<4 { lab.advance(300) }
        lab.session()
        lab.advance(300)
    }

    /// What is wrong with the end state; empty when nothing is.
    private static func verdict(_ lab: Lab, crashed: Bool) -> [String] {
        var problems: [String] = []
        let phone = lab.phones[0]
        let assistant = lab.assistant
        guard assistant.machine.currentPhase == .ready, phone.machine.currentPhase == .paired, let device = assistant.machine.devices.first else {
            return ["not paired and ready at the end"]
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
