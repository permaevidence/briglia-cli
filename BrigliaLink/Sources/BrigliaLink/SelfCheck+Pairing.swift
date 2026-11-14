import Foundation

extension BrigliaLinkSelfCheck {
    /// The pairing code, the pairing secret, and pairing itself (plan §5.1, §5.2).
    static func checkPairing(_ log: CheckLog) {
        pairingPayload(log)
        pairingPayloadRefusals(log)
        pairingSecret(log)
        pairingFlow(log)
        pairingFromZero(log)
    }

    private static func pairingPayload(_ log: CheckLog) {
        let assistant = CheckKeys.secret("pairing-assistant").publicKey
        let secret = [UInt8](0..<16)
        guard let offer = try? PairingOffer(assistant: assistant, relays: LinkRelays.defaults, secret: secret, name: "Bree", expiresAt: 1_800_000_600),
              let payload = try? offer.payload() else {
            log.check("PA1 a pairing code is built", false)
            return
        }
        let expected = "briglia://pair?v=1&a=" + LinkBase64URL.encode(assistant.coordinate) + "&r=0,1,2,3&s=AAECAwQFBgcICQoLDA0ODw&n=Bree&e=1800000600"
        log.check("PA1 the pairing code is the address plan §5.1 describes, the default relays by index", sameBytes(payload, expected))
        log.check("PA2 with the default relays it is well under a version-10 QR code", payload.utf8.count <= 120)
        let back = try? PairingOffer(payload: payload)
        log.check("PA3 the phone reads it back: the key, the relays, the secret, the name, the expiry",
                  back?.assistant == assistant && back?.relays == offer.relays && back?.secret == secret && back?.name == "Bree"
                      && back?.expiresAt == 1_800_000_600 && back?.relays.first == "wss://relay.primal.net:443/")
        let custom = try? PairingOffer(assistant: assistant, relays: ["wss://relay.primal.net", "wss://My.Relay.example:7447/inbox"], secret: secret, name: "Bree di Matteo ✨", expiresAt: 1)
        let customPayload = try? custom?.payload()
        log.check("PA4 a relay of the user's own is spelled out, canonical and percent-encoded; so is the name",
                  customPayload?.contains("&r=0,wss%3A%2F%2Fmy.relay.example%3A7447%2Finbox&") == true
                      && customPayload?.contains("&n=Bree%20di%20Matteo%20%E2%9C%A8&") == true)
        let customBack = customPayload.flatMap { try? PairingOffer(payload: $0) }
        log.check("PA5 and reads back", customBack?.relays == ["wss://relay.primal.net:443/", "wss://my.relay.example:7447/inbox"] && sameBytes(customBack?.name, "Bree di Matteo ✨"))
        log.refused("PA6 a code longer than a version-10 QR code holds is not built", PairingOffer.Failure.tooLong) {
            let many = (0..<6).map { "wss://a-rather-long-relay-name-number-\($0).example" }
            _ = try PairingOffer(assistant: assistant, relays: many, secret: secret, name: "Bree", expiresAt: 1).payload()
        }
        let builds: [(String, () throws -> PairingOffer, String)] = [
            ("a secret of 15 bytes", { try PairingOffer(assistant: assistant, relays: LinkRelays.defaults, secret: Array(secret.dropLast()), name: "B", expiresAt: 1) }, "s"),
            ("no relay", { try PairingOffer(assistant: assistant, relays: [], secret: secret, name: "B", expiresAt: 1) }, "r"),
            ("nine relays", { try PairingOffer(assistant: assistant, relays: (0..<9).map { "wss://r\($0).example" }, secret: secret, name: "B", expiresAt: 1) }, "r"),
            ("the same relay twice", { try PairingOffer(assistant: assistant, relays: ["wss://relay.example", "WSS://relay.example:443/"], secret: secret, name: "B", expiresAt: 1) }, "r"),
            ("a relay that is not a relay address", { try PairingOffer(assistant: assistant, relays: ["https://relay.example"], secret: secret, name: "B", expiresAt: 1) }, "r"),
            ("a name of 49 bytes", { try PairingOffer(assistant: assistant, relays: LinkRelays.defaults, secret: secret, name: String(repeating: "n", count: 49), expiresAt: 1) }, "n"),
            ("a negative expiry", { try PairingOffer(assistant: assistant, relays: LinkRelays.defaults, secret: secret, name: "B", expiresAt: -1) }, "e"),
        ]
        for (index, (what, build, parameter)) in builds.enumerated() {
            log.refused("PA7 an offer with \(what) is refused (case \(index + 1))", PairingOffer.Failure.parameter(parameter)) { _ = try build() }
        }
        log.check("PA8 the known relays are eight valid addresses, the first four the default set",
                  LinkRelays.known.count == 8 && LinkRelays.defaults.count == 4 && LinkRelays.known.allSatisfy { RelayAuth.canonicalRelay($0) != nil }
                      && sameBytes(LinkRelays.known[0], "wss://relay.primal.net") && sameBytes(LinkRelays.known[7], "wss://auth.nostr1.com"))
    }

    private static func pairingPayloadRefusals(_ log: CheckLog) {
        let assistant = CheckKeys.secret("pairing-assistant").publicKey
        let a = LinkBase64URL.encode(assistant.coordinate)
        let s = "AAECAwQFBgcICQoLDA0ODw"
        let good = "briglia://pair?v=1&a=\(a)&r=0,1&s=\(s)&n=Bree&e=1800000600"
        log.check("PA9 the reference code of the refusal cases is itself accepted", (try? PairingOffer(payload: good)) != nil)
        let cases: [(String, String, PairingOffer.Failure)] = [
            ("another scheme", good.replacingOccurrences(of: "briglia://", with: "https://"), .scheme),
            ("an upper-case scheme", good.replacingOccurrences(of: "briglia://pair", with: "BRIGLIA://pair"), .scheme),
            ("version 2", good.replacingOccurrences(of: "v=1", with: "v=2"), .version),
            ("the parameters in another order", "briglia://pair?a=\(a)&v=1&r=0,1&s=\(s)&n=Bree&e=1800000600", .parameter("v")),
            ("a parameter missing", "briglia://pair?v=1&a=\(a)&r=0,1&s=\(s)&n=Bree", .parameter("count")),
            ("a parameter too many", good + "&x=1", .parameter("count")),
            ("a parameter twice", "briglia://pair?v=1&a=\(a)&a=\(a)&r=0,1&s=\(s)&e=1800000600", .parameter("r")),
            ("a key that is not on the curve", "briglia://pair?v=1&a=" + LinkBase64URL.encode([UInt8](repeating: 0xff, count: 32)) + "&r=0,1&s=\(s)&n=Bree&e=1800000600", .parameter("a")),
            ("a key in standard base64", "briglia://pair?v=1&a=" + a.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=&r=0,1&s=\(s)&n=Bree&e=1800000600", .parameter("a")),
            ("a relay index that does not exist", good.replacingOccurrences(of: "r=0,1", with: "r=0,8"), .parameter("r")),
            ("a relay index with a leading zero", good.replacingOccurrences(of: "r=0,1", with: "r=00,1"), .parameter("r")),
            ("an empty relay item", good.replacingOccurrences(of: "r=0,1", with: "r=0,,1"), .parameter("r")),
            ("a known relay spelled out", good.replacingOccurrences(of: "r=0,1", with: "r=wss%3A%2F%2Frelay.primal.net%3A443%2F,1"), .parameter("canonical")),
            ("a relay that is not canonical", good.replacingOccurrences(of: "r=0,1", with: "r=wss%3A%2F%2Fmy.relay.example"), .parameter("canonical")),
            ("a relay percent-encoded in lower case", good.replacingOccurrences(of: "r=0,1", with: "r=wss%3a%2f%2fmy.relay.example%3a443%2f"), .parameter("r")),
            ("a secret of the wrong length", good.replacingOccurrences(of: s, with: "AAECAwQFBgcICQoLDA0O"), .parameter("s")),
            ("a secret with unused bits set", good.replacingOccurrences(of: s, with: "AAECAwQFBgcICQoLDA0ODx"), .parameter("s")),
            ("a name with a raw space", good.replacingOccurrences(of: "n=Bree", with: "n=Bree x"), .parameter("n")),
            ("a name encoded where it need not be", good.replacingOccurrences(of: "n=Bree", with: "n=%42ree"), .parameter("n")),
            ("a name that is not UTF-8", good.replacingOccurrences(of: "n=Bree", with: "n=%FF"), .parameter("n")),
            ("an expiry with a leading zero", good.replacingOccurrences(of: "e=1800000600", with: "e=01800000600"), .parameter("e")),
            ("an expiry that is not a number", good.replacingOccurrences(of: "e=1800000600", with: "e=soon"), .parameter("e")),
        ]
        for (index, (what, text, failure)) in cases.enumerated() {
            log.refused("PA10 a pairing code with \(what) is refused (case \(index + 1))", failure) { _ = try PairingOffer(payload: text) }
        }
        log.refused("PA11 a code of more bytes than a QR code holds is refused before it is read", PairingOffer.Failure.tooLong) {
            _ = try PairingOffer(payload: good + String(repeating: "x", count: 200))
        }
    }

    private static func pairingSecret(_ log: CheckLog) {
        var entropy = ScriptedEntropy(seed: "pairing-secret")
        let now = LinkTime(seconds: 1_800_000_000)
        let issued = PendingPairing.issue(now: now, entropy: &entropy)
        let other = PendingPairing.issue(now: now, entropy: &entropy)
        log.check("PA12 a pairing secret is 128 random bits, stored as its SHA-256, valid ten minutes, with five tries",
                  issued.secret.count == 16 && issued.secret != other.secret && sameBytes(issued.pending.digest, LinkHex.encode(LinkDigest.sha256(issued.secret)))
                      && issued.pending.expiresAt == 1_800_000_600 && issued.pending.attemptsLeft == 5)
        log.check("PA13 the right secret matches", issued.pending.verdict(on: issued.secret, now: now) == .match)
        var flipped = issued.secret
        flipped[15] ^= 1
        var first = issued.secret
        first[0] ^= 0x80
        log.check("PA14 a secret that differs in one bit, at either end, is wrong",
                  issued.pending.verdict(on: flipped, now: now) == .wrong && issued.pending.verdict(on: first, now: now) == .wrong)
        log.check("PA15 a secret of another length is wrong", issued.pending.verdict(on: Array(issued.secret.dropLast()), now: now) == .wrong
            && issued.pending.verdict(on: issued.secret + [0], now: now) == .wrong && issued.pending.verdict(on: [], now: now) == .wrong)
        log.check("PA16 one second before the end it still works; at ten minutes it has expired",
                  issued.pending.verdict(on: issued.secret, now: now.adding(seconds: 599)) == .match
                      && issued.pending.verdict(on: issued.secret, now: now.adding(seconds: 600)) == .expired && !issued.pending.isOpen(now: now.adding(seconds: 600)))
        var spent = issued.pending
        spent.attemptsLeft = 0
        log.check("PA17 with no tries left even the right secret is refused", spent.verdict(on: issued.secret, now: now) == .exhausted && !spent.isOpen(now: now))
    }

    private static func pairRequest(_ lab: Lab, _ phone: LabPhone, secret: [UInt8], name: String = "intruder") {
        guard let message = try? ControlMessage(.pairRequest, [
            .text("secret", LinkBase64URL.encode(secret)), .text("name", name), .text("app", "1.0"), .text("platform", "sim"),
        ]), let rumor = try? LinkEnvelope(body: .control(message), sentAt: lab.now).rumor(from: phone.key, to: lab.assistant.secret.publicKey) else { return }
        lab.publish(Transmission(recipient: lab.assistant.secret.publicKey, rumor: rumor, delivery: .durable), author: phone.secret, from: lab.endpoint(of: phone))
        lab.settle()
    }

    private static func pairingFlow(_ log: CheckLog) {
        let lab = Lab("pairing", phones: 3)
        let machine = { lab.assistant.machine }
        pairRequest(lab, lab.phones[0], secret: [UInt8](repeating: 7, count: 16))
        log.check("PA18 with no pairing open a pair_request from an unknown key is dropped unread", machine().devices.isEmpty && lab.assistant.intake.unknownWraps == 1)
        guard let secret = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy) else {
            log.check("PA19 a pairing is opened", false)
            return
        }
        log.check("PA19 an open pairing stores the secret's hash and never the secret",
                  lab.assistant.disk.text(.pairings).contains(LinkHex.encode(LinkDigest.sha256(secret)))
                      && !lab.assistant.disk.text(.pairings).contains(LinkBase64URL.encode(secret)) && !lab.assistant.disk.text(.pairings).contains(LinkHex.encode(secret)))
        // An unknown key is read for a pair_request only.
        if let rumor = try? LinkEnvelope(body: .chat("let me in"), sentAt: lab.now, messageID: "m", number: 1, generation: 0)
            .rumor(from: lab.phones[1].key, to: lab.assistant.secret.publicKey) {
            lab.publish(Transmission(recipient: lab.assistant.secret.publicKey, rumor: rumor, delivery: .durable), author: lab.phones[1].secret, from: 2)
            lab.settle()
        }
        log.check("PA20 while a pairing is open, anything but a pair_request from an unknown key is dropped",
                  lab.assistant.processed.isEmpty && lab.assistant.count(.unknownSender) == 1 && machine().devices.isEmpty)
        var wrong = secret
        wrong[3] ^= 0x10
        pairRequest(lab, lab.phones[1], secret: wrong)
        log.check("PA21 a wrong secret pairs nothing and costs a try", machine().devices.isEmpty && lab.assistant.count(.pairWrong) == 1 && machine().pairings.pending?.attemptsLeft == 4)
        pairRequest(lab, lab.phones[0], secret: secret, name: "iPhone di Matteo")
        log.check("PA22 the right secret pairs the phone: a device with its name, its counter at zero, pairing generation 1",
                  machine().devices.count == 1 && machine().devices.first?.key == lab.phones[0].key && sameBytes(machine().devices.first?.name, "iPhone di Matteo")
                      && machine().devices.first?.counter == 0 && machine().devices.first?.pairingGeneration == 1 && lab.assistant.paired.count == 1)
        log.check("PA23 the secret is single use: it is gone from the file", machine().pairings.pending == nil && !lab.assistant.disk.text(.pairings).contains("pending"))
        pairRequest(lab, lab.phones[1], secret: secret)
        log.check("PA24 a second phone with the same secret is not paired (two phones racing: the first wins)", machine().devices.count == 1)
        // The attempt limit.
        guard let second = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy) else { return }
        for _ in 0..<5 { pairRequest(lab, lab.phones[2], secret: wrong) }
        log.check("PA25 after five wrong tries the pairing is closed", machine().pairings.pending == nil && lab.assistant.count(.pairWrong) == 6)
        pairRequest(lab, lab.phones[2], secret: second)
        log.check("PA26 and then the right secret no longer pairs", machine().devices.count == 1)
        // Expiry.
        guard let third = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy) else { return }
        lab.now = lab.now.adding(seconds: 600)
        pairRequest(lab, lab.phones[2], secret: third)
        log.check("PA27 after ten minutes the secret no longer pairs", machine().devices.count == 1 && !machine().pairingIsOpen(now: lab.now))
        // A new secret replaces an open one.
        guard let fourth = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy),
              let fifth = try? lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy) else { return }
        pairRequest(lab, lab.phones[2], secret: fourth)
        log.check("PA28 opening a pairing again ends the secret before it", machine().devices.count == 1)
        pairRequest(lab, lab.phones[2], secret: fifth)
        log.check("PA29 the newest secret pairs, with the next pairing generation", machine().devices.count == 2 && machine().devices.last?.pairingGeneration == 2)
    }

    private static func pairingFromZero(_ log: CheckLog) {
        let lab = Lab("zero", phones: 2)
        lab.pair(0)
        for text in ["uno", "due", "tre"] { lab.post(text) }
        lab.cut(1)
        lab.post("quattro (the first phone is away)")
        lab.pair(1, name: "second")
        let second = lab.phones[1]
        log.check("PA30 a phone paired later starts from zero: nothing written before its pairing is shown to it",
                  second.shown.isEmpty && lab.assistant.machine.device(1).counter == 0)
        // Not through sync with a low or forged position either.
        lab.session(1)
        log.check("PA31 its sync with position 0 brings nothing older", second.shown.isEmpty)
        log.check("PA32 the entry still owed to the first phone names only the first phone",
                  lab.assistant.machine.outbox.entries.count == 1
                      && lab.assistant.machine.outbox.entries.allSatisfy { $0.recipients.count == 1 && LinkText.same($0.recipients.first?.key, lab.phones[0].key.hex) })
        lab.assistant.start(lab)
        lab.plugIn(0)
        lab.settle()
        lab.session(1)
        log.check("PA33 nor after a restart of the assistant", second.shown.isEmpty)
        lab.post("cinque")
        log.check("PA34 what is written after its pairing is its number 1", second.shown.map { $0.number } == [1] && second.shown.first?.text == "cinque")
        lab.mend(1)
        lab.session(0)
        log.check("PA35 the first phone has its own unbroken numbers 1 to 5",
                  lab.phones[0].shown.map { $0.number } == [1, 2, 3, 4, 5] && lab.phones[0].shown.last?.text == "cinque")
        // A message typed on one phone is copied to the others, with where it came from.
        _ = try? lab.assistant.run(lab.assistant.machine.post(
            .chat("typed on the first"), role: .user, typedOn: lab.phones[0].key, to: .allBut(lab.phones[0].key), now: lab.now, entropy: &lab.entropy), lab)
        lab.settle()
        log.check("PA36 a copy of what one phone typed goes to the other phones only, marked user and with the phone's short id",
                  second.shown.last?.text == "typed on the first" && second.shown.last?.role == .user
                      && sameBytes(second.shown.last?.origin, LinkEnvelope.shortID(of: lab.phones[0].key)) && lab.phones[0].shown.count == 5)
    }
}
