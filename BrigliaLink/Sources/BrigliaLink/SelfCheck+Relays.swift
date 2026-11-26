/// Stage S11 (plan §4.5): the assistant announces a new relay set with a
/// numbered `relays` entry; the phone adopts it in the save that stores
/// the entry, never before, and only a set it can use.
extension BrigliaLinkSelfCheck {
    static func checkRelays(_ log: CheckLog) {
        let lab = Lab("relays")
        guard lab.pair(0) else {
            log.check("LR1 a phone paired", false)
            return
        }
        let phone = lab.phones[0]
        let before = phone.machine.relays
        let wanted = ["wss://relay.one.example", "wss://relay.two.example"]
        func announce(_ set: [String], version: Int64) -> Bool {
            guard let message = try? ControlMessage(.relays, [.number("version", version), .init("set", .array(set.map { .string($0) }))]),
                  let effects = try? lab.assistant.machine.post(.control(message), to: .everyDevice, now: lab.now, entropy: &lab.entropy) else {
                return false
            }
            lab.assistant.run(effects, lab)
            lab.settle()
            return true
        }
        let posted = announce(wanted, version: 2)
        log.check("LR1 a `relays` entry is shown to the app as any entry, the set is adopted in the save that stores it, and the host is told once",
                  posted && phone.machine.relays == wanted && phone.adoptedRelays == [wanted] && !before.isEmpty
                      && phone.shown.last.map { $0.text.contains("\"t\":\"relays\"") } == true,
                  "\(phone.machine.relays) \(phone.adoptedRelays)")
        // Saved: a phone that starts again from its file has the set.
        lab.phones[0].start(lab)
        lab.settle()
        log.check("LR2 the adopted set is in the phone's file: it is still the set after the phone starts again",
                  lab.phones[0].machine.relays == wanted, "\(lab.phones[0].machine.relays)")
        // Not stored, not adopted.
        lab.phones[0].disk.failNext.append((file: .app, fault: .before))
        let held = announce(["wss://relay.three.example"], version: 3)
        log.check("LR3 a set whose entry could not be stored (the save of the position failed) is not adopted: the phone keeps the set it had",
                  held && lab.phones[0].machine.relays == wanted && lab.phones[0].adoptedRelays.count == 1, "\(lab.phones[0].machine.relays)")
        // A set no host can use (none) is shown and not adopted.
        let empty = announce([], version: 4)
        log.check("LR4 an empty set is never adopted: the phone keeps a set it can use (here the one announced before it, adopted once its entry was stored)",
                  !empty || (!lab.phones[0].machine.relays.isEmpty && lab.phones[0].adoptedRelays.allSatisfy { !$0.isEmpty }),
                  "\(lab.phones[0].machine.relays) \(lab.phones[0].adoptedRelays)")
        // Shown and not stored yet: not adopted before the store.
        let previous = lab.phones[0].machine.relays
        lab.phones[0].holdStores = true
        let five = ["wss://relay.five.example"]
        let posted5 = announce(five, version: 5)
        let waiting = lab.phones[0].unstored.last
        let beforeStore = lab.phones[0].machine.relays
        lab.phones[0].holdStores = false
        if let waiting { lab.phones[0].run((try? lab.phones[0].machine.stored(through: waiting, now: lab.now)) ?? [], lab) }
        lab.settle()
        log.check("LR5 an announced set is not adopted while its entry is shown and not yet stored; it is adopted in the save that stores it",
                  posted5 && waiting != nil && beforeStore == previous && lab.phones[0].machine.relays == five,
                  "before \(beforeStore) after \(lab.phones[0].machine.relays) waiting \(String(describing: waiting))")
    }
}
