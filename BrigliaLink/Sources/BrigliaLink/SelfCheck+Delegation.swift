import Foundation

// Two independent links. Only the main pairing bytes and the authenticated
// identities are available to the extra's authority, even after a restart.
private final class DelegationMainView {
    let disk: LabDisk
    var computer: LinkPublicKey
    var target: AssistantIdentity

    init(main: Lab, extra: Lab) throws {
        disk = main.assistant.disk
        computer = main.assistant.secret.publicKey
        target = try AssistantIdentity(id: "desk", generation: "g1", key: extra.assistant.secret.publicKey)
    }

    func membership() throws -> MainMembership {
        guard case .bytes(let bytes) = LabStorage(disk: disk).load(.pairings) else { throw LabDisk.Failed() }
        return try MainMembership(computer: computer, pairings: bytes)
    }
}

private final class DelegationLab {
    let main: Lab
    let extra: Lab
    let association: LinkAssociation
    let view: DelegationMainView
    let enrollment: ControlMessage
    let result: AssistantOperationResult
    var owner: LabAssistant { extra.assistant }
    var phone: LabPhone { extra.phones[0] }

    init(_ name: String, direct: Bool = true) throws {
        let main = Lab("main-" + name, phones: 2, direct: true)
        let extra = Lab("extra-" + name, phones: 2, direct: direct)
        guard main.pair(), let record = main.assistant.machine.devices.first else { throw LabDisk.Failed() }
        self.main = main
        self.extra = extra
        view = try DelegationMainView(main: main, extra: extra)
        let operation = try AssistantOperation(operationID: "enroll", computer: view.computer, target: view.target, revision: 1,
                                               action: .enroll(device: extra.phones[0].key))
        enrollment = try operation.request(id: "attempt", on: main.phones[0].machine)
        result = try AssistantOperationResult(for: operation, code: .applied, revision: 1)
        association = try LinkAssociation(request: enrollment, result: result, main: record)
        restart()
    }

    func restart() {
        owner.machine = AssistantLink(assistant: owner.secret.publicKey, storage: LabStorage(disk: owner.disk)) { [view] in
            guard let current = try? view.membership() else { return nil }
            return DelegationAuthority(main: current, target: view.target)
        }
        owner.intake = LinkIntake()
        let lookups = owner.machine.beginRecovery()
        let results = lookups.map { ($0.receipt, owner.lookup($0.carrierID)) }
        owner.run(owner.machine.finishRecovery(results, now: extra.now, entropy: &extra.entropy), extra)
        extra.settle()
    }

    func offer(for other: LinkAssociation? = nil) throws -> PairingOffer {
        try owner.machine.startDelegatedPairing(other ?? association, relays: LinkRelays.defaults, name: "Desk",
                                                now: extra.now, entropy: &extra.entropy)
    }

    /// The same main phone, or another one, with another device.
    func association(device: LinkPublicKey, main phone: LinkDevice? = nil) throws -> LinkAssociation {
        try LinkAssociation(computer: association.computer, mainPhone: phone?.key ?? association.mainPhone,
                            mainPairing: phone?.pairingGeneration ?? association.mainPairing,
                            target: association.target, device: device)
    }

    func redeem(_ offer: PairingOffer, from index: Int = 0) throws {
        let sender = extra.phones[index]
        sender.run(try sender.machine.pair(with: offer, deviceName: "iPhone", app: "1.0", platform: "sim", now: extra.now), extra)
        extra.settle()
    }

    func request(_ offer: PairingOffer, signer: LinkPublicKey) throws -> LinkIntake.Opened {
        let control = try ControlMessage(.pairRequest, [.text("secret", LinkBase64URL.encode(offer.secret)),
            .text("name", "iPhone"), .text("app", "1.0"), .text("platform", "sim")])
        return LinkIntake.Opened(signer: signer, envelope: LinkEnvelope(body: .control(control), sentAt: extra.now),
                                 stored: true, wrapID: "opened", expiresAt: extra.now.seconds + 60)
    }

    func revoke() throws {
        _ = try main.assistant.machine.unpair(association.mainPhone, erase: true, now: main.now)
    }
}

extension BrigliaLinkSelfCheck {
    static func checkDelegation(_ log: CheckLog) {
        for (scenario, run) in [("pairing", delegatedPairing), ("revocation", delegatedRevocation),
                                ("storage", delegatedStorage), ("legacy", delegatedLegacy),
                                ("interruption", delegatedInterruption)] {
            do {
                try run(log)
            } catch {
                log.check("DL00 completed delegation scenario \(scenario)", false)
            }
        }
    }

    private static func delegatedPairing(_ log: CheckLog) throws {
        let test = try DelegationLab("offer", direct: false)
        let owner = test.owner
        let extra = test.extra
        let binding = test.association
        log.refusedSomehow("DL01a unresolved extra cannot be bound") {
            let unresolved = try AssistantIdentity(id: "desk", generation: "g1", key: nil)
            _ = try LinkAssociation(computer: binding.computer, mainPhone: binding.mainPhone, mainPairing: binding.mainPairing,
                                    target: unresolved, device: binding.device)
        }
        log.refusedSomehow("DL01b a main signing key cannot double as the extra device") {
            _ = try LinkAssociation(computer: binding.computer, mainPhone: binding.mainPhone, mainPairing: binding.mainPairing,
                                    target: binding.target, device: binding.mainPhone)
        }
        let lost = try test.offer()
        let offer = try test.offer()
        test.restart()
        log.check("DL01 only the replacement grant survives restart, bound before publication",
                  owner.machine.canPublish(offer, for: binding, now: extra.now)
                      && !owner.machine.canPublish(lost, for: binding, now: extra.now)
                      && !owner.disk.text(.pairings).contains(LinkBase64URL.encode(offer.secret)))
        try test.redeem(offer, from: 1)
        let wrong = try test.request(offer, signer: extra.phones[1].key)
        owner.run(owner.machine.receive(wrong, now: extra.now, entropy: &extra.entropy), extra)
        log.check("DL02 a different signer cannot use the secret even past intake",
                  !owner.machine.admitsSigner(wrong.signer, now: extra.now) && owner.machine.devices.isEmpty
                      && owner.machine.pairings.pending?.attemptsLeft == PendingPairing.maximumAttempts
                      && owner.transmitted.isEmpty)
        try test.redeem(lost)
        log.check("DL03 lost grant replay costs one try and retains the binding",
                  owner.machine.devices.isEmpty && owner.machine.pairings.pending?.attemptsLeft == 4)
        test.restart()
        extra.passes = { end, sent in end != 0 || !Lab.isControl(sent, .pairOK) }
        let main = test.main
        guard main.pair(1), owner.machine.canPublish(offer, for: binding, now: extra.now) else { throw LabDisk.Failed() }
        let grant = try AssistantEnrollment.grant(for: test.enrollment, result: test.result, offer: offer, now: main.now)
        log.refused("DL03a grant cannot be routed to another paired phone", LinkFailure.transport) {
            _ = try main.assistant.machine.unnumbered(grant, to: main.phones[1].key, now: main.now)
        }
        let sent = try main.assistant.machine.unnumbered(grant, to: binding.mainPhone, now: main.now)
        main.assistant.run(sent, main)
        main.settle()
        guard let notice = main.phones[0].notices.last else { throw LabDisk.Failed() }
        let received = try AssistantEnrollment.offer(in: notice, for: test.enrollment, result: test.result,
                                                     main: binding.computer, pairing: binding.mainPairing, now: main.now)
        try test.redeem(received)
        log.check("DL04 successful save consumes the grant and binds the device even if pair_ok is lost",
                  owner.machine.devices.first?.association == binding && owner.machine.pairings.pending == nil
                      && test.phone.machine.currentPhase == .pairing && owner.paired.count == 1)
        extra.passes = { _, _ in true }
        extra.advance(5)
        log.check("DL05 retry confirms the same pairing once", test.phone.machine.isReconciled
                  && owner.paired.count == 1 && owner.machine.devices.count == 1)
        test.restart()
        extra.session()
        log.check("DL06 both streams resume under the saved association",
                  owner.machine.devices.first?.association == binding && extra.say("hello") && owner.texts == ["hello"]
                      && extra.post("reply") && test.phone.stored == ["reply"])

        let pending = try DelegationLab("pending")
        let original = try pending.offer()
        let opened = try pending.request(original, signer: pending.phone.key)
        try pending.revoke()
        let pendingOwner = pending.owner
        pendingOwner.run(pendingOwner.machine.receive(opened, now: pending.extra.now, entropy: &pending.extra.entropy), pending.extra)
        log.check("DL07 revocation between opening and redemption stops publication and acceptance",
                  !pendingOwner.machine.canPublish(original, for: pending.association, now: pending.extra.now)
                      && pendingOwner.machine.delegatedAssociations.isEmpty && pendingOwner.transmitted.isEmpty)
        log.refusedSomehow("DL08 no new grant after removal") { _ = try pending.offer() }

        let expired = try DelegationLab("expiry")
        let old = try expired.offer()
        expired.extra.advance(PairingOffer.lifetimeSeconds)
        expired.restart()
        expired.owner.incoming(opened: try expired.request(old, signer: expired.phone.key), expired.extra)
        log.check("DL09 expired pending grant is gone", expired.owner.machine.pairings.pending == nil
                  && expired.owner.machine.devices.isEmpty && expired.owner.transmitted.isEmpty)
    }

    private static func delegatedRevocation(_ log: CheckLog) throws {
        let test = try DelegationLab("revoked")
        let extra = test.extra
        let owner = test.owner
        let device = test.phone.key
        let offer = try test.offer()
        try test.redeem(offer)
        let retry = try test.request(offer, signer: device)
        guard let paired = owner.machine.devices.first, extra.post("visible") else { throw LabDisk.Failed() }
        func authorized() -> Bool { owner.machine.isAuthorized(device, pairing: paired.pairingGeneration) }
        log.check("DL10 current main and extra authorize the captured local epoch", authorized()
                  && !owner.machine.isAuthorized(device, pairing: paired.pairingGeneration + 1))
        let original = test.association
        test.view.computer = CheckKeys.secret("another-main").publicKey
        log.check("DL11 same signer and epoch on a different computer confer nothing", !authorized())
        test.view.computer = original.computer
        test.view.target = try AssistantIdentity(id: original.target.id, generation: "g2", key: owner.secret.publicKey)
        log.check("DL12 same profile id and key, different generation", !authorized())
        test.view.target = try AssistantIdentity(id: "other", generation: original.target.generation, key: owner.secret.publicKey)
        log.check("DL13 different profile id", !authorized())
        test.view.target = original.target
        let disk = test.main.assistant.disk
        let saved = disk.files[.pairings]
        var superseded = test.main.assistant.machine.pairings
        superseded.pairings += 1
        superseded.devices[0].pairing = superseded.pairings
        disk.files[.pairings] = superseded.encoded()
        log.check("DL14 same signer and timestamp with a superseding pairing epoch", !authorized())
        disk.files[.pairings] = saved
        disk.unreadable = [.pairings]
        let sent = owner.transmitted.count
        owner.run(owner.machine.receive(retry, now: extra.now, entropy: &extra.entropy), extra)
        extra.say("wait")
        extra.advance(20)
        log.check("DL15 unreadable main denies even a paired retry and live input",
                  !authorized() && owner.transmitted.count == sent && owner.processed.isEmpty)
        disk.unreadable = []
        extra.advance(60)
        log.check("DL16 the original link can retry when membership is readable again",
                  authorized() && owner.texts == ["wait"])

        extra.cut(1)
        guard extra.post("queued"), !owner.machine.outbox.entries.isEmpty else { throw LabDisk.Failed() }
        let before = owner.transmitted.count
        try test.revoke()
        let snapshot = try test.view.membership()
        log.check("DL17 removal is readable without a running main engine",
                  snapshot.active[original.mainPhone] == nil && snapshot.retired.contains(original.mainPhone)
                      && snapshot.removed[original.mainPhone]?.erase == true)
        test.restart()
        extra.mend(1)
        extra.session()
        extra.advance(20)
        owner.run(owner.machine.receive(retry, now: extra.now, entropy: &extra.entropy), extra)
        extra.say("blocked")
        extra.post("blocked")
        log.check("DL18 revocation while offline blocks recovery, queued bodies, retries, input and broadcast",
                  !authorized() && owner.machine.devices.isEmpty && owner.machine.delegatedAssociations == [original]
                      && owner.transmitted.count == before && owner.texts == ["wait"] && test.phone.stored == ["visible"]
                      && owner.machine.outbox.entries.map(\.content) == ["queued"] && owner.machine.owed(to: device.hex).isEmpty)
        log.refused("DL19 no targeted post", LinkFailure.unknownDevice) {
            _ = try owner.machine.post(.chat("blocked"), to: .only(device), now: extra.now, entropy: &extra.entropy)
        }
        log.refused("DL20 no unnumbered delivery", LinkFailure.unknownDevice) {
            let state = try ControlMessage(.state, [.text("id", "state"), .number("v", 1), .init("sections", .object([]))])
            _ = try owner.machine.unnumbered(state, to: device, now: extra.now)
        }
        owner.run(try owner.machine.unpair(device, erase: snapshot.removed[original.mainPhone]?.erase == true, now: extra.now), extra)
        extra.settle()
        log.check("DL21 explicit removal still delivers the erase farewell and retires the queue",
                  test.phone.erased == 1 && test.phone.stored.isEmpty && owner.machine.outbox.entries.isEmpty
                      && owner.machine.erasuresOwed(now: extra.now) == [device])

        let delayed = try DelegationLab("lookup")
        try delayed.redeem(delayed.offer())
        let host = delayed.owner
        let lab = delayed.extra
        host.holdCarriers = true
        lab.say("interrupted")
        guard let item = host.held.first, let key = item.receipts.first else { throw LabDisk.Failed() }
        let body = LinkEnvelope(body: .chat("interrupted"), sentAt: lab.now, messageID: item.itemID,
                                number: key.number, generation: key.generation)
        let opened = LinkIntake.Opened(signer: item.device, envelope: body, stored: true, wrapID: "retry", expiresAt: nil)
        _ = host.machine.beginRecovery()
        _ = host.machine.finishRecovery([], now: lab.now, entropy: &lab.entropy)
        let effects = host.machine.receive(opened, now: lab.now, entropy: &lab.entropy)
        try delayed.revoke()
        let asked = effects.contains { effect in
            if case .lookup = effect { return true }
            return false
        }
        log.check("DL22 revocation during a carrier lookup suppresses delayed handoff",
                  asked && host.machine.lookupResult(key, .absent, now: lab.now).isEmpty && host.machine.beginRecovery().isEmpty)
    }

    private static func delegatedStorage(_ log: CheckLog) throws {
        let test = try DelegationLab("storage")
        let owner = test.owner
        let disk = owner.disk
        let extra = test.extra
        let offer = try test.offer()
        let pending = disk.text(.pairings)
        extra.restartAssistant()
        log.check("DL23a a pending delegation never becomes an open scan without an authority",
                  !owner.machine.pairingIsOpen(now: extra.now) && !owner.machine.admitsSigner(test.phone.key, now: extra.now))
        test.restart()
        try test.redeem(offer)
        let paired = disk.text(.pairings)
        guard owner.machine.devices.first?.association == test.association else { throw LabDisk.Failed() }
        for text in [pending, paired] {
            let bytes = Array(text.utf8)
            let decoded = try PairingsDocument(bytes: bytes)
            log.check("DL23 delegated file round trips byte for byte", decoded.encoded() == bytes)
            let root = try LinkJSON.parse(bytes: bytes, maximumBytes: 16_384)
            guard let wrapper = root.member("pending")?.member("digest") ?? root.list("devices").first?.member("pairing"),
                  let scalar = wrapper.member("value") else { throw LabDisk.Failed() }
            let stripped = text.replacingOccurrences(of: wrapper.encoded(), with: scalar.encoded())
            log.refusedSomehow("DL23b replacing a bound record with its legacy scalar fails closed") {
                _ = try PairingsDocument(bytes: Array(stripped.utf8))
            }
            log.refusedSomehow("DL24 older closed reader rejects delegated storage") {
                _ = try LinkRecord.document(bytes, ["wipe", "pairings", "devices", "retired", "removed", "pending"])
            }
            log.refusedSomehow("DL25 delegated file cannot serve as main membership") {
                _ = try MainMembership(computer: test.view.computer, pairings: bytes)
            }
            for (field, replacement) in [
                ("\"association\":", "\"unknown\":"),
                ("\"mainPhone\":", "\"mainPhone\":null,\"other\":"),
                ("\"mainPairing\":1", "\"mainPairing\":0"),
                ("\"generation\":\"g1\"", "\"generation\":\"g2\""),
                ("\"device\":\"\(test.phone.key.hex)\"", "\"device\":\"\(extra.phones[1].key.hex)\""),
                ("\"target\":", "\"target\":{},\"target\":"),
                ("\"bindings\":", "\"missing\":"),
            ] {
                let broken = text.replacingOccurrences(of: field, with: replacement)
                disk.files[.pairings] = Array(broken.utf8)
                let before = disk.files
                test.restart()
                log.check("DL26 malformed or conflicting identity pauses recovery without a rewrite",
                          broken != text && owner.machine.currentPhase == .paused(.pairings) && disk.files == before)
            }
            disk.files[.pairings] = bytes
            var other = AssistantLink(assistant: test.view.computer, storage: LabStorage(disk: disk))
            _ = other.beginRecovery()
            log.check("DL27 another assistant cannot load this association", other.currentPhase == .paused(.pairings))
        }
        disk.unreadable = [.pairings]
        test.restart()
        log.check("DL28 unreadable association storage pauses the link", owner.machine.currentPhase == .paused(.pairings))
        disk.unreadable = []
        let before = owner.transmitted.count
        extra.restartAssistant()
        extra.session()
        extra.advance(20)
        let stored = try AssistantLink.storedPairings(Array(paired.utf8))
        log.check("DL29 no authority means no delegated access, including legacy read-only callers",
                  stored.devices.isEmpty && owner.machine.devices.isEmpty && owner.transmitted.count == before
                      && owner.machine.delegatedAssociations == [test.association])
        log.refusedSomehow("DL30 no issuing without authority") { _ = try test.offer() }
        test.restart()
        log.check("DL31 validated recovery restores the association", owner.machine.devices.first?.association == test.association)
        extra.cut(1)
        disk.failNext = [(.pairings, .before)]
        guard extra.post("recover") else { throw LabDisk.Failed() }
        test.restart()
        let repaired = try PairingsDocument(bytes: disk.files[.pairings] ?? [])
        log.check("DL31a counter repair retains the association", repaired.devices.first?.counter == 1
                  && repaired.devices.first?.association == test.association)
        extra.mend(1)
        extra.session()
        log.check("DL31b only authorized reconciliation delivers the recovered body", test.phone.stored == ["recover"])

        for fault in [LabDisk.Fault.before, .after] {
            let failed = try DelegationLab("atomic-\(fault)")
            let grant = try failed.offer()
            let host = failed.owner
            host.disk.failNext = [(.pairings, fault)]
            try failed.redeem(grant)
            log.check("DL32 no pair_ok on uncertain redemption", host.transmitted.isEmpty && host.paired.isEmpty)
            failed.restart()
            let consumed = host.machine.pairings.pending == nil
            log.check("DL33 disk has exactly one bound pending offer or one bound device",
                      consumed == (fault == .after)
                          && (consumed ? host.machine.devices.first?.association : host.machine.pairings.pending?.association)
                              == failed.association)
            failed.extra.advance(5)
            log.check("DL34 retry after either failure reaches the same bound session",
                      failed.phone.machine.isReconciled && host.machine.delegatedAssociations == [failed.association])
        }
    }

    private static func delegatedLegacy(_ log: CheckLog) throws {
        let test = try DelegationLab("legacy")
        let main = test.main
        let extra = test.extra
        let owner = test.owner
        _ = try test.offer()
        guard extra.pair(1) else { throw LabDisk.Failed() }
        for (lab, phone) in [(main, main.phones[0]), (extra, extra.phones[1])] {
            let expected = "{\"v\":1,\"wipe\":0,\"pairings\":1,\"devices\":[{\"key\":\"\(phone.key.hex)\","
                + "\"name\":\"iPhone\",\"paired\":\(lab.now.seconds),\"pairing\":1,\"counter\":0,\"acked\":0,"
                + "\"floor\":0,\"cutoff\":0,\"wipeAcked\":0}],\"retired\":[]}"
            log.check("DL35 ordinary main and extra scans retain their exact bytes",
                      lab.assistant.disk.text(.pairings) == expected && lab.assistant.machine.delegatedAssociations.isEmpty)
            let secret = try lab.assistant.machine.startPairing(now: lab.now, entropy: &lab.entropy)
            let digest = LinkHex.encode(LinkDigest.sha256(secret))
            let expectedPending = String(expected.dropLast()) + ",\"pending\":{\"digest\":\"\(digest)\","
                + "\"expires\":\(lab.now.seconds + 600),\"attempts\":5}}"
            log.check("DL36 ordinary pending pairing retains its exact bytes", lab.assistant.disk.text(.pairings) == expectedPending)
        }
        let snapshot = try test.view.membership()
        log.check("DL37 main membership reads through a pending offer", snapshot.active == [main.phones[0].key: 1])
        var invalid = main.assistant.machine.pairings
        invalid.retired = [main.phones[0].key.hex]
        log.refusedSomehow("DL38 active and retired at once is invalid") {
            _ = try MainMembership(computer: test.view.computer, pairings: invalid.encoded())
        }
        try test.redeem(test.offer())
        try test.revoke()
        test.restart()
        extra.session(1)
        log.check("DL39 only the standalone extra remains eligible in a mixed file",
                  owner.machine.devices.map(\.key) == [extra.phones[1].key] && extra.say("legacy", from: 1)
                      && owner.texts == ["legacy"] && extra.post("independent") && extra.phones[1].stored == ["independent"]
                      && test.phone.stored.isEmpty && owner.machine.delegatedAssociations == [test.association])
    }

    /// The computer took the phone's device, but its answer never arrived
    /// and the app was closed. The same phone asks again with a new device.
    private static func delegatedInterruption(_ log: CheckLog) throws {
        func interrupted(_ name: String) throws -> (DelegationLab, LinkAssociation, PairingOffer) {
            let test = try DelegationLab(name)
            let first = try test.offer()
            test.extra.passes = { end, sent in end != 0 || !Lab.isControl(sent, .pairOK) }
            try test.redeem(first)
            test.extra.cut(1)
            test.extra.passes = { _, _ in true }
            guard test.owner.machine.delegatedAssociations == [test.association],
                  test.phone.machine.currentPhase == .pairing else { throw LabDisk.Failed() }
            return (test, try test.association(device: test.extra.phones[1].key), first)
        }

        let (test, again, first) = try interrupted("interrupted")
        let owner = test.owner
        let extra = test.extra
        // A second main phone has its own, working link to the same extra.
        guard test.main.pair(1),
              let second = test.main.assistant.machine.devices.first(where: { $0.key == test.main.phones[1].key }) else {
            throw LabDisk.Failed()
        }
        let neighbour = extra.addPhone(label: "lab-neighbour")
        let other = try test.association(device: neighbour.key, main: second)
        try test.redeem(test.offer(for: other), from: 2)
        guard neighbour.machine.isReconciled else { throw LabDisk.Failed() }
        let offer = try test.offer(for: again)
        test.restart()
        extra.session(2)
        log.check("DL40 after a lost answer the same phone gets a new offer, and nothing changes before it is used",
                  owner.machine.canPublish(offer, for: again, now: extra.now)
                      && owner.machine.delegatedAssociations == [test.association, other])
        let copied = try test.request(offer, signer: CheckKeys.secret("copied-request").publicKey)
        owner.run(owner.machine.receive(copied, now: extra.now, entropy: &extra.entropy), extra)
        log.check("DL41 a copied request from another key replaces no device",
                  owner.machine.delegatedAssociations == [test.association, other]
                      && owner.machine.canPublish(offer, for: again, now: extra.now))
        try test.redeem(offer, from: 1)
        log.check("DL42 the new device takes the place of the unanswered one",
                  extra.phones[1].machine.isReconciled && owner.machine.pairings.pending == nil
                      && owner.machine.delegatedAssociations == [other, again])
        let old = try test.request(first, signer: test.phone.key)
        owner.run(owner.machine.receive(old, now: extra.now, entropy: &extra.entropy), extra)
        log.check("DL43 an old request of the replaced device stays out",
                  !owner.machine.admitsSigner(test.phone.key, now: extra.now)
                      && owner.machine.delegatedAssociations == [other, again])
        log.check("DL44 the other phone's link works on, and both phones have one chat",
                  extra.say("still here", from: 2) && owner.texts == ["still here"] && extra.post("to both")
                      && neighbour.stored == ["to both"] && extra.phones[1].stored == ["to both"])

        // Heard from in this run, by its text, or by what it confirmed.
        for use in ["a session", "a text", "a receipt"] {
            let kept = try DelegationLab("kept-" + use)
            try kept.redeem(kept.offer())
            guard use == "a session" || (use == "a text" ? kept.extra.say("used") : kept.extra.post("used")) else { throw LabDisk.Failed() }
            kept.extra.cut(1)
            if use != "a session" { kept.restart() }
            let before = kept.owner.disk.text(.pairings)
            let next = try kept.association(device: kept.extra.phones[1].key)
            log.refused("DL45 a device that was heard from keeps its link (\(use))", LinkFailure.notReady) {
                _ = try kept.offer(for: next)
            }
            log.check("DL46 the refusal writes nothing (\(use))", kept.owner.disk.text(.pairings) == before)
        }

        let (gone, late, _) = try interrupted("gone")
        let unused = try gone.offer(for: late)
        try gone.revoke()
        try gone.redeem(unused, from: 1)
        log.check("DL47 a phone removed in between replaces nothing and gets no link",
                  gone.owner.machine.devices.isEmpty && gone.owner.machine.delegatedAssociations == [gone.association]
                      && !gone.extra.phones[1].machine.isReconciled)
        log.refused("DL48 a removed phone gets no further offer", LinkFailure.notReady) { _ = try gone.offer(for: late) }

        // The old device leaves in one save and the new one enters in the next.
        for save in 1...2 {
            for fault in [LabDisk.Fault.before, .after] {
                let (crashed, next, _) = try interrupted("crash-\(save)-\(fault)")
                let grant = try crashed.offer(for: next)
                crashed.owner.disk.crashFault = fault
                crashed.owner.disk.crashAt = crashed.owner.disk.points + save
                try crashed.redeem(grant, from: 1)
                crashed.restart()
                crashed.extra.advance(5)
                log.check("DL49 stopped at either save, the phone's retry ends in exactly one link",
                          crashed.extra.phones[1].machine.isReconciled && crashed.owner.machine.delegatedAssociations == [next])
            }
        }
    }
}
