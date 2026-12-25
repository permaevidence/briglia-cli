import BrigliaLink

extension PhoneTransportSelftest {
    static func linkPairGrace(_ log: TransportLog) {
        let now = LinkTime(milliseconds: 1_800_000_000_123)
        let due = now.adding(seconds: 5)
        func before(_ time: LinkTime) -> LinkTime { LinkTime(milliseconds: time.milliseconds - 1) }
        do {
            // Hold pair_ok first, then hold the phone's resulting hello.
            let start = now.adding(seconds: -7)
            let lab = try PairGraceLab(at: start)
            let request = try lab.request(lab.offer(at: start), at: now.adding(seconds: -1))
            let ok = try lab.pairOK(lab.toAssistant(request, at: now))
            log.check("PGR01 one ordinary request produces one durable pair_ok",
                      ok.recipient == lab.device.publicKey && lab.phone.currentPhase == .pairing
                        && lab.assistant.lastHeard(lab.device.publicKey) == now && lab.assistant.devices.count == 1)
            log.check("PGR02 no solicitation on the tick between pair_ok and the phone's first hello",
                      lab.tick(now).isEmpty)
            let hello = try lab.firstHello(ok, at: now)
            log.check("PGR03 pair_ok opens session one on the phone",
                      try lab.control(hello).number("s") == 1 && lab.phone.isOpeningSession)
            log.check("PGR04 quiet with the hello in flight through one millisecond before five seconds from handoff",
                      lab.tick(now).isEmpty && lab.tick(before(due)).isEmpty)
            log.check("PGR05 the original challenge and both syncs complete during the interval",
                      try lab.complete(hello, at: before(due)))
            lab.phone.linkDown()
            let reconnect = lab.phone.beginSession(now: before(due), entropy: &lab.entropy)
            guard reconnect.count == 1, case .transmit(let fresh) = reconnect[0] else { throw LinkFailure.transport }
            log.check("PGR06 a live reconnect opens and completes a fresh session immediately",
                      try lab.control(fresh).number("s") == 2 && lab.complete(fresh, at: before(due)))
            let later = now.adding(seconds: 600)
            log.check("PGR07 the established session stays quiet past both retry deadlines",
                      lab.tick(due).isEmpty && lab.tick(later).isEmpty && lab.phone.tick(now: later, entropy: &lab.entropy).isEmpty)

            let quiet = try PairGraceLab(at: now)
            _ = try quiet.pair(at: now)
            log.check("PGR08 the first durable hello without an echo is due at exactly five seconds",
                      quiet.tick(before(due)).isEmpty && quiet.isNudge(quiet.tick(due)))
            var onTime = true
            for offset in [10, 25, 85, 385] as [Int64] {
                let deadline = now.adding(seconds: offset)
                if !quiet.tick(before(deadline)).isEmpty || !quiet.isNudge(quiet.tick(deadline)) { onTime = false }
            }
            log.check("PGR09 all four remaining nudges follow at intervals of 5, 15, 60 and 300 seconds", onTime)
            log.check("PGR10 five actual nudges exhaust quiet recovery",
                      quiet.tick(now.adding(seconds: 685)).isEmpty && quiet.tick(now.adding(seconds: 985)).isEmpty)

            let loss = try PairGraceLab(at: now)
            let original = try loss.request(loss.offer(at: now), at: now)
            let dropped = try loss.pairOK(loss.toAssistant(original, at: now))
            let replay = try loss.toAssistant(original, at: before(due))
            guard replay.count == 1, case .transmit(let again) = replay[0] else { throw LinkFailure.transport }
            log.check("PGR11 a duplicate request immediately repeats pair_ok without another pairing",
                      try loss.control(again) == loss.control(dropped) && loss.assistant.devices.count == 1)
            log.check("PGR12 replay does not postpone the original recovery deadline", loss.isNudge(loss.tick(due)))
            let retry = loss.phone.tick(now: due, entropy: &loss.entropy)
            guard retry.count == 1, case .transmit(let repeated) = retry[0] else { throw LinkFailure.transport }
            let resent = try loss.toAssistant(repeated, at: due)
            guard resent.count == 1, case .transmit(let recovered) = resent[0] else { throw LinkFailure.transport }
            log.check("PGR13 after lost pair_ok replies the phone's own retry completes pairing and sync",
                      try loss.control(repeated) == loss.control(original) && loss.control(recovered) == loss.control(dropped)
                        && loss.complete(loss.firstHello(recovered, at: due), at: due))

            let lostHello = try PairGraceLab(at: now)
            _ = try lostHello.firstHello(lostHello.pair(at: now), at: now)
            let prompt = lostHello.tick(due)
            guard lostHello.isNudge(prompt), case .transmit(let nudge) = prompt[0] else { throw LinkFailure.transport }
            let prompted = try lostHello.toPhone(nudge, at: due)
            guard prompted.count == 1, case .transmit(let replacement) = prompted[0] else { throw LinkFailure.transport }
            log.check("PGR14 a scheduled solicitation replaces a lost hello and the new session completes",
                      try lostHello.control(replacement).number("s") == 2 && lostHello.complete(replacement, at: due))

            try pairGraceLifecycle(log, now: now, due: due)
        } catch {
            log.check("Unexpected pairing setup or delivery failure", false, String(describing: error))
        }
    }

    private static func pairGraceLifecycle(_ log: TransportLog, now: LinkTime, due: LinkTime) throws {
        let failed = try PairGraceLab(at: now)
        let request = try failed.request(failed.offer(at: now), at: now)
        failed.disk.fail(.pairings, .before)
        let rejected = try failed.toAssistant(request, at: now)
        log.check("PGR15 a failed pairing save emits nothing and leaves the offer open",
                  rejected.isEmpty && failed.disk.failedSaves == 1 && failed.assistant.devices.isEmpty
                    && failed.assistant.pairingIsOpen(now: now) && failed.tick(now).isEmpty)
        _ = try failed.pairOK(failed.toAssistant(request, at: due))
        log.check("PGR16 the interval starts with the successful retry",
                  failed.tick(due).isEmpty && failed.isNudge(failed.tick(due.adding(seconds: 5))))

        let restart = try PairGraceLab(at: now)
        _ = try restart.pair(at: now)
        var restored = AssistantLink(assistant: restart.host.publicKey, storage: TransportStorage(disk: restart.disk))
        let lookups = restored.beginRecovery()
        let recovery = restored.finishRecovery([], now: now, entropy: &restart.entropy)
        log.check("PGR17 restart immediately solicits the stored pairing",
                  lookups.isEmpty && restart.isNudge(recovery) && restored.lastHeard(restart.device.publicKey) == nil)

        let wipe = try PairGraceLab(at: now)
        _ = try wipe.pair(at: now)
        let wiped = try wipe.assistant.wipe(now: now, entropy: &wipe.entropy)
        guard wiped.count == 2, case .transmit(let notice) = wiped[0] else { throw LinkFailure.transport }
        let message = try wipe.control(notice)
        log.check("PGR18 wipe immediately announces the new generation and requests a session",
                  message.type == .wipe && message.number("gen") == 1 && wipe.isNudge([wiped[1]]))

        let first = try PairGraceLab(at: now)
        _ = try first.pair(at: now)
        let second = try PairGraceLab(at: due, seed: 80)
        let otherRequest = try second.request(first.offer(at: due), at: due)
        let otherOK = try first.pairOK(first.toAssistant(otherRequest, at: due, from: second))
        log.check("PGR19 pairing a second phone leaves the first phone's nudge due and only the first receives it",
                  otherOK.recipient == second.device.publicKey && first.assistant.devices.count == 2
                    && first.isNudge(first.tick(due)))

        let backlog = try PairGraceLab(at: now)
        _ = try backlog.pair(at: now, live: false)
        log.check("PGR20 a backlog pairing stays unheard and keeps its immediate recovery",
                  backlog.assistant.lastHeard(backlog.device.publicKey) == nil && backlog.isNudge(backlog.tick(now)))

        let live = try PairGraceLab(at: now)
        _ = try live.firstHello(live.pair(at: now), at: now)
        let inquiry = try live.phone.request(AssistantDiscovery.directoryRequest(id: "query"), now: now)
        guard inquiry.count == 1, case .transmit(let query) = inquiry[0] else { throw LinkFailure.transport }
        let heard = try live.toAssistant(query, at: now)
        guard case .process? = heard.first else { throw LinkFailure.transport }
        log.check("PGR21 a live inquiry with no session still prompts immediate recovery",
                  live.isNudge(Array(heard.dropFirst())))
        let repeated = try live.toAssistant(query, at: now)
        guard case .process? = repeated.first else { throw LinkFailure.transport }
        log.check("PGR22 a real nudge still spaces out live prompts", repeated.count == 1 && live.isNudge(live.tick(due)))

        let extra = try PairGraceLab(at: due, seed: 120, main: first)
        guard let paired = first.assistant.devices.first(where: { $0.key == first.device.publicKey }) else {
            throw LinkFailure.unknownDevice
        }
        let target = try AssistantIdentity(id: "desk", generation: "g1", key: extra.host.publicKey)
        let binding = try LinkAssociation(computer: first.host.publicKey, mainPhone: paired.key,
                                          mainPairing: paired.pairingGeneration, target: target, device: extra.device.publicKey)
        let grant = try extra.assistant.startDelegatedPairing(binding, relays: ["wss://relay.invalid"], name: "Desk",
                                                             now: due, entropy: &extra.entropy)
        let redemption = try extra.request(grant, at: due)
        _ = try extra.pairOK(extra.toAssistant(redemption, at: due))
        log.check("PGR23 a delegated pairing retains its immediate solicitation",
                  extra.assistant.delegatedAssociations == [binding] && extra.isNudge(extra.tick(due)))
        _ = try first.assistant.unpair(first.device.publicKey, now: due)
        log.check("PGR24 revocation stops delegated recovery and leaves the other phone's retry intact",
                  extra.assistant.devices.isEmpty && extra.tick(due.adding(seconds: 5)).isEmpty
                    && first.isNudge(first.tick(due.adding(seconds: 5)), to: second.device.publicKey))
    }
}

// Hold individual transmissions between the two links so a tick can land
// anywhere in the handshake. Each delivery, including a retry, gets a new wrap.
private final class PairGraceLab {
    struct Entropy: LinkEntropySource {
        var byte: UInt8

        mutating func nextBytes(_ count: Int) -> [UInt8] {
            byte &+= 1
            return Array(repeating: byte, count: count)
        }
    }

    var entropy: Entropy
    let disk = TransportDisk()
    let host: LinkSecretKey
    let device: LinkSecretKey
    var assistant: AssistantLink
    var phone: PhoneLink
    var assistantIntake = LinkIntake()
    var phoneIntake = LinkIntake()

    init(at now: LinkTime, seed: UInt8 = 0, main: PairGraceLab? = nil) throws {
        var source = Entropy(byte: seed)
        let host = LinkSecretKey.generate(entropy: &source)
        let device = LinkSecretKey.generate(entropy: &source)
        self.host = host
        self.device = device
        entropy = source
        phone = PhoneLink(device: device.publicKey, storage: TransportStorage(disk: TransportDisk()))
        let storage = TransportStorage(disk: disk)
        if let main {
            let target = try AssistantIdentity(id: "desk", generation: "g1", key: host.publicKey)
            assistant = AssistantLink(assistant: host.publicKey, storage: storage) {
                guard case .bytes(let bytes) = main.disk.load(.pairings),
                      let membership = try? MainMembership(computer: main.host.publicKey, pairings: bytes) else { return nil }
                return DelegationAuthority(main: membership, target: target)
            }
        } else {
            assistant = AssistantLink(assistant: host.publicKey, storage: storage)
        }
        phone.start()
        guard assistant.beginRecovery().isEmpty, assistant.finishRecovery([], now: now, entropy: &entropy).isEmpty,
              assistant.currentPhase == .ready, phone.currentPhase == .unpaired else { throw LinkFailure.notReady }
    }

    func offer(at now: LinkTime) throws -> PairingOffer {
        let secret = try assistant.startPairing(now: now, entropy: &entropy)
        return try PairingOffer(assistant: host.publicKey, relays: ["wss://relay.invalid"], secret: secret,
                                name: "Test", expiresAt: now.seconds + PairingOffer.lifetimeSeconds)
    }

    func request(_ offer: PairingOffer, at now: LinkTime) throws -> Transmission {
        let effects = try phone.pair(with: offer, deviceName: "Phone", app: "briglia-sim", platform: "sim", now: now)
        guard effects.count == 1, case .transmit(let send) = effects[0], send.recipient == offer.assistant,
              try control(send).type == .pairRequest else { throw LinkFailure.transport }
        return send
    }

    func toAssistant(_ send: Transmission, at now: LinkTime, live: Bool = true, from peer: PairGraceLab? = nil) throws -> [AssistantEffect] {
        let wrap = try GiftWrap.wrap(send.rumor, author: peer?.device ?? device, recipient: send.recipient,
                                     delivery: send.delivery, now: now.seconds, entropy: &entropy)
        guard case .opened(let opened) = assistantIntake.take(wrap, recipient: host, now: now, admits: {
            assistant.admitsSigner($0, now: now)
        }) else { throw LinkFailure.transport }
        return assistant.receive(opened, now: now, live: live, entropy: &entropy)
    }

    func toPhone(_ send: Transmission, at now: LinkTime) throws -> [PhoneEffect] {
        let wrap = try GiftWrap.wrap(send.rumor, author: host, recipient: send.recipient,
                                     delivery: send.delivery, now: now.seconds, entropy: &entropy)
        guard case .opened(let opened) = phoneIntake.take(wrap, recipient: device, now: now, admits: phone.admitsSigner)
        else { throw LinkFailure.transport }
        return phone.receive(opened, now: now, entropy: &entropy)
    }

    func control(_ send: Transmission) throws -> ControlMessage {
        let envelope = try LinkEnvelope(rumor: send.rumor, recipient: send.recipient)
        guard send.delivery == .durable, envelope.number == nil, case .control(let message) = envelope.body
        else { throw LinkFailure.transport }
        return message
    }

    func pair(at now: LinkTime, live: Bool = true) throws -> Transmission {
        let send = try request(offer(at: now), at: now)
        return try pairOK(toAssistant(send, at: now, live: live))
    }

    func pairOK(_ effects: [AssistantEffect]) throws -> Transmission {
        guard effects.count == 2, case .paired(let record) = effects[0], case .transmit(let send) = effects[1],
              send.recipient == record.key else { throw LinkFailure.transport }
        let ok = try control(send)
        guard ok.type == .pairOK, ok.number("pairing") == record.pairingGeneration,
              ok.number("wipe") == assistant.wipeGeneration else { throw LinkFailure.transport }
        return send
    }

    func firstHello(_ ok: Transmission, at now: LinkTime) throws -> Transmission {
        let effects = try toPhone(ok, at: now)
        guard effects.count == 2, case .paired = effects[0], case .transmit(let send) = effects[1],
              try control(send).type == .hello else { throw LinkFailure.transport }
        return send
    }

    func tick(_ now: LinkTime) -> [AssistantEffect] {
        assistant.tick(now: now, entropy: &entropy)
    }

    func isNudge(_ effects: [AssistantEffect], to recipient: LinkPublicKey? = nil) -> Bool {
        guard effects.count == 1, case .transmit(let send) = effects[0], send.recipient == (recipient ?? device.publicKey),
              send.rumor.pubkey == host.publicKey.hex, let hello = try? control(send) else { return false }
        return hello.type == .hello && hello.has("n") && !hello.has("echo") && !hello.has("s")
    }

    func complete(_ hello: Transmission, at now: LinkTime) throws -> Bool {
        let request = try control(hello)
        let answer = try toAssistant(hello, at: now)
        guard request.type == .hello, let challenge = request.text("n"),
              answer.count == 1, case .transmit(let reply) = answer[0] else { return false }
        let response = try control(reply)
        let sync = try toPhone(reply, at: now)
        guard response.type == .hello, response.text("echo") == challenge, let other = response.text("n"),
              sync.count == 1, case .transmit(let closing) = sync[0] else { return false }
        let echo = try control(closing)
        let confirmation = try toAssistant(closing, at: now)
        guard echo.type == .reconcile, echo.text("echo") == other,
              confirmation.count == 1, case .transmit(let confirmed) = confirmation[0] else { return false }
        let final = try control(confirmed)
        let received = try toPhone(confirmed, at: now)
        return final.type == .reconcile && final.text("echo") == challenge && received.isEmpty
            && phone.isReconciled && !phone.isOpeningSession
    }
}
