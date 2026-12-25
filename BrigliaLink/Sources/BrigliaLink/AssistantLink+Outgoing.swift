/// What the assistant transmits, pairing, sessions and the lifecycle
/// operations (plan §4.7 items 1 to 6, §5.1, §11.5).
extension AssistantLink {
    // MARK: Pairing

    /// Opens a pairing: a new one-time secret, valid ten minutes. The
    /// secret is returned for the QR code and only its hash is stored. An
    /// earlier open secret stops working.
    public mutating func startPairing(now: LinkTime, entropy: inout some LinkEntropySource) throws -> [UInt8] {
        guard phase == .ready else { throw LinkFailure.notReady }
        guard pairings.devices.count < AssistantLink.maximumDevices else { throw LinkFailure.tooManyDevices }
        let issued = PendingPairing.issue(now: now, entropy: &entropy)
        var next = pairings
        next.pending = issued.pending
        guard savePairingTransition(next) else { throw LinkFailure.storage(.pairings) }
        pairings = next
        return issued.secret
    }

    /// Replaces the open offer, including a lost grant. Only the bound
    /// device can redeem it. Deliver via the ephemeral enrollment grant
    /// after checking canPublish under the same coordination as main.
    public mutating func startDelegatedPairing(
        _ association: LinkAssociation, relays: [String], name: String, now: LinkTime, entropy: inout some LinkEntropySource
    ) throws -> PairingOffer {
        guard phase == .ready, permits(association) else { throw LinkFailure.notReady }
        guard pairings.devices.count < AssistantLink.maximumDevices else { throw LinkFailure.tooManyDevices }
        guard pairings.pairings < LinkNumber.maximum else { throw LinkFailure.numbersExhausted }
        // A phone asks again when our answer to its last request got lost.
        // A device that was heard from since then keeps its link.
        if let earlier = pairings.device(of: association.mainPhone),
           (sessions[earlier.key]?.number ?? 0) > 0 || earlier.acknowledged > 0 || receipts.index(of: earlier.key) != nil {
            throw LinkFailure.notReady
        }
        let issued = PendingPairing.issue(for: association, now: now, entropy: &entropy)
        let offer = try PairingOffer(assistant: assistant, relays: relays, secret: issued.secret, name: name,
                                     expiresAt: issued.pending.expiresAt)
        _ = try offer.payload()
        var next = pairings
        next.pending = issued.pending
        guard next.consistentAssociations, permits(association) else { throw LinkFailure.notReady }
        guard savePairingTransition(next) else { throw LinkFailure.storage(.pairings) }
        pairings = next
        return offer
    }

    /// Recheck the full binding, current rights and the still-open offer
    /// immediately before sending it to the authenticated main phone.
    public func canPublish(_ offer: PairingOffer, for association: LinkAssociation, now: LinkTime) -> Bool {
        guard phase == .ready, let pending = pairings.pending, pending.association == association,
              offer.assistant == assistant, offer.expiresAt == pending.expiresAt, pending.isOpen(now: now),
              pending.verdict(on: offer.secret, now: now) == .match else { return false }
        return permits(association)
    }

    // A failed atomic replacement may already be durable. Never overwrite
    // an uncertain delegated transition with an older in-memory pairing.
    private mutating func savePairingTransition(_ next: PairingsDocument) -> Bool {
        guard save(.pairings, next.encoded()) else {
            if pairings.pending?.association != nil || next.pending?.association != nil
                || !delegatedAssociations.isEmpty {
                phase = .paused(.pairings)
            }
            return false
        }
        return true
    }

    public mutating func cancelPairing() {
        guard phase == .ready, pairings.pending != nil else { return }
        var next = pairings
        next.pending = nil
        if savePairingTransition(next) { pairings = next }
    }

    public func pairingIsOpen(now: LinkTime) -> Bool {
        guard phase == .ready, let pending = pairings.pending else { return false }
        return pending.isOpen(now: now) && permits(pending.association)
    }

    /// A wrap from a key that is not paired. It is read for one thing
    /// only: a `pair_request` with the open secret.
    mutating func pairingAttempt(_ opened: LinkIntake.Opened, now: LinkTime, live: Bool = true) -> [AssistantEffect] {
        guard let pending = pairings.pending, pending.isOpen(now: now) else { return [.counted(.unknownSender)] }
        if let association = pending.association {
            guard association.device == opened.signer, permits(association) else { return [.counted(.pairClosed)] }
        }
        let envelope = opened.envelope
        guard opened.stored, case .control(let message) = envelope.body, message.type == .pairRequest,
              envelope.number == nil, envelope.messageID == nil, envelope.generation == nil,
              let candidate = LinkBase64URL.decode(message.text("secret") ?? ""), let name = message.text("name")
        else { return [.counted(.unknownSender)] }
        // A key is one pairing: the app makes a new one each time.
        guard !LinkText.list(pairings.retired, has: opened.signer.hex) else { return [.counted(.pairClosed)] }
        var next = pairings
        switch pending.verdict(on: candidate, now: now) {
        case .match:
            guard next.pairings < LinkNumber.maximum else { return [.counted(.pairClosed)] }
            // The device this same phone tried before never got our answer.
            // Stopped between the two saves, the offer is still open.
            if let phone = pending.association?.mainPhone, let earlier = next.device(of: phone),
               let key = try? LinkPublicKey(hex: earlier.key) {
                guard (try? unpairDevice(key, erase: false, remembered: false, now: now)) != nil else { return [] }
                next = pairings
            }
            guard next.devices.count < AssistantLink.maximumDevices else { return [.counted(.pairClosed)] }
            next.pending = nil
            next.pairings += 1
            // The device starts from zero: its counter is 0 and nothing
            // written before this moment has a number for it.
            next.devices.append(DeviceRecord(
                key: opened.signer.hex, name: name, pairedAt: now.seconds, pairing: next.pairings,
                wipeAcknowledged: next.wipe, association: pending.association))
            guard next.consistentAssociations, permits(pending.association), savePairingTransition(next) else { return [] }
            pairings = next
            settleFiles()
            sessions[opened.signer.hex] = Session(challenge: nil, reconciled: false, lastHeard: live ? now : nil, number: 0)
            let effects: [AssistantEffect] = devices.filter { LinkText.same($0.key.hex, opened.signer.hex) }.map { .paired($0) }
            let reply = pairedAgain(opened.signer.hex, now: now)
            // A live, ordinary pair_ok already asks the phone to open a session.
            // Start the quiet retry interval without spending a recovery nudge.
            if live, pending.association == nil, !reply.isEmpty {
                sessions[opened.signer.hex]?.nudgedAt = now
            }
            return effects + reply
        case .wrong:
            next.pending?.attemptsLeft -= 1
            if (next.pending?.attemptsLeft ?? 0) <= 0 { next.pending = nil }
            // Counted in memory even when the save fails.
            _ = save(.pairings, next.encoded())
            pairings = next
            return [.counted(.pairWrong)]
        case .expired, .exhausted:
            next.pending = nil
            if savePairingTransition(next) { pairings = next }
            return [.counted(.pairClosed)]
        }
    }

    /// `pair_ok` for a paired device. The phone opens its first session
    /// when it gets it.
    func pairedAgain(_ device: String, now: LinkTime) -> [AssistantEffect] {
        guard let index = authorizedIndex(of: device),
              let message = try? ControlMessage(.pairOK, [
                .number("pairing", pairings.devices[index].pairing), .number("wipe", pairings.wipe),
              ]) else { return [] }
        return [transmission(message, to: device, now: now)].compactMap { $0 }
    }

    /// The farewell to a removed phone: `unpaired`, with `erase` when its
    /// chat is to go with the pairing.
    func farewell(to device: String, erase: Bool, now: LinkTime) -> AssistantEffect? {
        (try? ControlMessage(.unpaired, erase ? [.flag("erase", true)] : [])).flatMap { transmission($0, to: device, now: now) }
    }

    /// Removes a phone on the computer. Its obligations end; entries it
    /// shared with other phones stay for them. `erase` (stage S6, "Remove
    /// and erase", for a lost phone): the farewell asks the phone to erase
    /// its chat of this assistant; without it the chat stays on the phone.
    /// Either way the phone is told now and again whenever its key is
    /// heard during the next `retentionSeconds` (`removedHeard`).
    public mutating func unpair(_ device: LinkPublicKey, erase: Bool = false, now: LinkTime) throws -> [AssistantEffect] {
        try unpairDevice(device, erase: erase, remembered: true, now: now)
    }

    /// `remembered`: false for a phone that left by itself (its `unpair`):
    /// no record is kept and it is never told again.
    mutating func unpairDevice(_ device: LinkPublicKey, erase: Bool, remembered: Bool, now: LinkTime) throws -> [AssistantEffect] {
        guard phase == .ready else { throw LinkFailure.notReady }
        guard let index = pairings.index(of: device.hex) else { throw LinkFailure.unknownDevice }
        let farewell = self.farewell(to: device.hex, erase: erase, now: now)
        var next = pairings
        next.devices.remove(at: index)
        next.retired.append(device.hex)
        if next.retired.count > PairingsDocument.maximumRetired { next.retired.removeFirst(next.retired.count - PairingsDocument.maximumRetired) }
        if remembered { next.removed.append(RemovedRecord(key: device.hex, erase: erase, at: now.seconds)) }
        // (A record is of a retired key, and ends with its time: the ones
        // that ended leave the file here, in a save that happens anyway.)
        next.removed.removeAll { !LinkText.list(next.retired, has: $0.key) || $0.at + AssistantLink.retentionSeconds <= now.seconds }
        guard savePairingTransition(next) else { throw LinkFailure.storage(.pairings) }
        pairings = next
        sessions[device.hex] = nil
        pieces[device.hex] = nil
        early[device.hex] = nil
        live = live.filter { !LinkText.same($0.device, device.hex) }
        liveRequests = liveRequests.filter { !Array($0.utf8).starts(with: Array((device.hex + "/").utf8)) }
        awaitingLookup = awaitingLookup.filter { !LinkText.same($0.key.device, device.hex) }
        if remembered { farewells[device.hex] = now }
        settleFiles()
        return [farewell, .unpaired(device)].compactMap { $0 }
    }

    /// A wrap from a key that was removed on the computer, while its
    /// record lasts: the phone is alive and may not have got its farewell
    /// (a relay keeps a wrap for days, a phone can be away for longer). It
    /// is told again, with the farewell of its removal (`erase` or not),
    /// at most once in `farewellSpacingSeconds`, and nothing it sent is
    /// read. The spacing is memory and is counted on the clock the host
    /// hands in; a clock that went back does not hold a farewell off.
    mutating func removedHeard(_ record: RemovedRecord, now: LinkTime) -> [AssistantEffect] {
        if let last = farewells[record.key], last <= now, last.adding(seconds: AssistantLink.farewellSpacingSeconds) > now {
            return [.counted(.removedHeard)]
        }
        farewells[record.key] = now
        return [farewell(to: record.key, erase: record.erase, now: now), .counted(.removedHeard)].compactMap { $0 }
    }

    // MARK: Sessions (plan §4.7 item 2)

    /// A phone opens a session: it sent its fresh challenge. The answer
    /// echoes it and carries what the phone must reconcile with, and a
    /// fresh challenge of our own that only this session's `sync` may
    /// echo. An earlier session of the device ends here.
    mutating func hello(
        _ message: ControlMessage, from device: String, now: LinkTime, live: Bool = true, entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        guard let theirs = message.text("n"), let number = message.number("s"), let index = authorizedIndex(of: device) else {
            return [.counted(.refusedShape)]
        }
        // Sessions are numbered by the phone: only a newer one replaces
        // the current one, in whatever order relays deliver. The hello of
        // the current one, again (the phone did not get our answer), is
        // answered again with the same challenge while the session is not
        // reconciled: an answer that was lost must not strand it.
        let current = sessions[device]
        let mine: String
        if number > (current?.number ?? 0) {
            mine = LinkHex.encode(entropy.nextBytes(16))
            // (Stage S11.) A hello served from a relay's store starts the
            // session without making the phone heard.
            sessions[device] = Session(challenge: mine, reconciled: false, lastHeard: live ? now : current?.lastHeard, number: number, theirs: theirs)
            sessions[device]?.answeredAt = now
        } else if number == current?.number, LinkText.same(current?.theirs, theirs), let pending = current?.challenge {
            mine = pending
            sessions[device]?.answeredAt = now
        } else {
            return [.counted(.staleReconcile)]
        }
        let record = pairings.devices[index]
        let accepted = receipts.index(of: device).map { receipts.devices[$0].accepted } ?? 0
        guard let answer = try? ControlMessage(.hello, [
            .text("n", mine), .text("echo", theirs), .number("wipe", pairings.wipe), .number("floor", record.floor),
            .number("cutoff", record.cutoff), .number("high", record.counter), .number("accepted", accepted),
            .number("pairing", record.pairing),
        ]), let effect = transmission(answer, to: device, now: now) else { return [.counted(.refusedShape)] }
        return [effect]
    }

    /// The phone's `sync`: it counts only when it echoes the challenge of
    /// the device's current session, once. Then what it says it has is an
    /// acknowledgement, and everything after it is transmitted again.
    mutating func reconcile(_ message: ControlMessage, from device: String, now: LinkTime) -> [AssistantEffect] {
        guard let echo = message.text("echo"), let have = message.number("have"), let wipe = message.number("wipe"),
              let index = authorizedIndex(of: device) else { return [.counted(.staleReconcile)] }
        guard let challenge = sessions[device]?.challenge, LinkText.same(echo, challenge) else {
            // The `sync` that reconciled the current session, again: the
            // phone did not get our confirmation. It is confirmed again
            // and nothing else happens: the challenge was used once.
            if sessions[device]?.reconciled == true, LinkText.same(sessions[device]?.used, echo), wipe == pairings.wipe {
                return [.counted(.staleReconcile)] + confirmation(to: device, now: now)
            }
            return [.counted(.staleReconcile)]
        }
        // It answered our hello, which named the wipe generation: it must
        // have applied it. And it cannot have more than was ever numbered.
        guard wipe == pairings.wipe, have <= pairings.devices[index].counter else { return [.counted(.staleReconcile)] }
        var next = pairings
        next.devices[index].acknowledged = max(next.devices[index].acknowledged, have)
        next.devices[index].wipeAcknowledged = wipe
        guard save(.pairings, next.encoded()) else { return [] }
        pairings = next
        sessions[device]?.challenge = nil
        sessions[device]?.used = challenge
        sessions[device]?.reconciled = true
        settleFiles()
        return confirmation(to: device, now: now) + owed(to: device).map { entry in
            lastTransmitted[entry.id + "/" + device] = now
            return transmit(entry, to: device)
        }.compactMap { $0 }
    }

    /// Our `sync`: it closes the handshake. It echoes the phone's
    /// challenge of this session, so no other session's can stand in for
    /// it, and tells the phone to stop repeating its own.
    func confirmation(to device: String, now: LinkTime) -> [AssistantEffect] {
        guard let theirs = sessions[device]?.theirs,
              let message = try? ControlMessage(.reconcile, [
                .text("echo", theirs), .number("have", receipts.index(of: device).map { receipts.devices[$0].accepted } ?? 0),
                .number("wipe", pairings.wipe),
              ]) else { return [] }
        return [transmission(message, to: device, now: now)].compactMap { $0 }
    }

    /// Something arrived from a paired phone that has no session with us
    /// and is not opening one: we started again, or were wiped, and what
    /// asked it for a session was lost; or the hello we last answered is
    /// one the phone is done with (after a restart a relay hands us the
    /// phone's stored hello again, and the phone does not answer our
    /// answer to it a second time). It is asked for a session, at most
    /// once in five seconds.
    ///
    /// `heard` is false when only time has passed: then the request is
    /// repeated on the retry schedule, a bounded number of times.
    mutating func nudgeIfAdrift(
        _ device: String, heard: Bool = true, now: LinkTime, entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        guard authorizedIndex(of: device) != nil else { return [] }
        let session = sessions[device] ?? Session()
        guard !session.reconciled else { return [] }
        let grace = heard ? AssistantLink.handshakeGraceSeconds.heard : AssistantLink.handshakeGraceSeconds.quiet
        if session.challenge != nil, let answered = session.answeredAt, answered.adding(seconds: grace) > now { return [] }
        if heard {
            // Only an actual nudge spaces out responses to live traffic.
            if session.nudges > 0, let asked = session.nudgedAt, asked.adding(seconds: AssistantLink.nudgeSpacingSeconds) > now { return [] }
        } else {
            guard session.nudges < AssistantLink.maximumNudges else { return [] }
            if let asked = session.nudgedAt, asked.adding(seconds: LinkRetry.delay(afterAttempt: session.nudges)) > now { return [] }
        }
        sessions[device, default: Session()].nudgedAt = now
        sessions[device]?.nudges += 1
        return [nudge(device, now: now, entropy: &entropy)].compactMap { $0 }
    }

    // MARK: Acknowledgements (plan §4.7 item 5)

    /// A cumulative acknowledgement from the device at `index`: found in a
    /// seal that device signed, for its own numbering, and never beyond
    /// its counter.
    mutating func acknowledge(at index: Int, upto: Int64) -> [AssistantEffect] {
        let record = pairings.devices[index]
        guard upto <= record.counter else { return [.counted(.ackBeyondCounter)] }
        guard upto > record.acknowledged else { return [] }
        var next = pairings
        next.devices[index].acknowledged = upto
        guard save(.pairings, next.encoded()) else { return [] }
        pairings = next
        settleFiles()
        return []
    }

    // MARK: The outgoing log (plan §4.7 items 3, 4 and 6)

    /// The entries a device has not been given, in its number order.
    func owed(to device: String) -> [OutboxEntry] {
        guard let index = authorizedIndex(of: device) else { return [] }
        let record = pairings.devices[index]
        return outbox.entries.filter { ($0.number(for: record) ?? 0) > record.settledThrough }
            .sorted { ($0.number(for: record) ?? 0) < ($1.number(for: record) ?? 0) }
    }

    func transmit(_ entry: OutboxEntry, to device: String) -> AssistantEffect? {
        guard let index = authorizedIndex(of: device), let number = entry.number(for: pairings.devices[index]),
              let recipient = try? LinkPublicKey(hex: device),
              let rumor = try? LinkEnvelope.rumor(
                kind: entry.kind, content: entry.content, sharedTags: entry.tags, number: number,
                sentAt: LinkTime(milliseconds: entry.at), from: assistant, to: recipient) else { return nil }
        return .transmit(Transmission(recipient: recipient, rumor: rumor, delivery: .durable))
    }

    /// Appends something to the app chat: a text, a file, or a numbered
    /// control message (`menu`, `result`, `provider_result`, `relays`).
    /// It gets, in the same commit, the set of devices it is for and each
    /// one's next number. With no device in the audience nothing is
    /// written. A text that does not fit one wrap is split into parts with
    /// consecutive numbers.
    ///
    /// Stage S10: a file may carry its name and class; an inline file is
    /// split like a text; `messageID`, when given, is the entry's id (the
    /// host names the entry a file belongs to before it is written; a
    /// token of at most 64 bytes, never one the outbox holds).
    public mutating func post(
        _ body: LinkEnvelope.Body, role: LinkEnvelope.Role? = nil, typedOn origin: LinkPublicKey? = nil,
        attachedTo: String? = nil, to audience: LinkAudience, now: LinkTime, entropy: inout some LinkEntropySource,
        messageID chosen: String? = nil, fileName: String? = nil, fileClass: LinkEnvelope.FileClass? = nil
    ) throws -> [AssistantEffect] {
        guard phase == .ready else { throw LinkFailure.notReady }
        let keys: [String]
        switch audience {
        case .everyDevice: keys = pairings.devices.filter { permits($0.association) }.map { $0.key }
        case .only(let device):
            guard authorizedIndex(of: device.hex) != nil else { throw LinkFailure.unknownDevice }
            keys = [device.hex]
        case .allBut(let device):
            keys = pairings.devices.filter { !LinkText.same($0.key, device.hex) && permits($0.association) }.map { $0.key }
        case .devices(let chosen):
            for device in chosen where pairings.index(of: device.hex) == nil { throw LinkFailure.unknownDevice }
            // In the pairings' order, each once.
            keys = pairings.devices.map { $0.key }.filter { key in chosen.contains { LinkText.same($0.hex, key) } }
        }
        guard !keys.isEmpty else { return [] }
        if case .control(let message) = body, message.transport(sentBy: .assistant) != .numbered { throw LinkFailure.transport }
        if let chosen {
            guard LinkText.isToken(chosen, maximumBytes: 64),
                  !outbox.entries.contains(where: { OutboxEntry.belongs($0.id, to: chosen) }) else { throw LinkFailure.transport }
        }
        let messageID = chosen ?? LinkHex.encode(entropy.nextBytes(8))
        var envelope = LinkEnvelope(
            body: body, sentAt: now, messageID: messageID, role: role, originDevice: origin.map { LinkEnvelope.shortID(of: $0) },
            attachedTo: attachedTo, fileName: fileName, fileClass: fileClass)
        var entries: [OutboxEntry] = []
        do {
            var splittable: String?
            switch body {
            case .chat(let text): splittable = text
            case .inlineFile(_, let data): splittable = data
            case .file, .control: splittable = nil
            }
            if let text = splittable {
                let pieces = try LinkMeasure.pieces(of: text, envelope: envelope)
                for (offset, piece) in pieces.enumerated() {
                    switch body {
                    case .inlineFile(let description, _): envelope.body = .inlineFile(description, piece)
                    default: envelope.body = .chat(piece)
                    }
                    envelope.part = pieces.count > 1 ? LinkEnvelope.Part(index: offset + 1, count: pieces.count, group: messageID) : nil
                    entries.append(OutboxEntry(
                        id: pieces.count > 1 ? "\(messageID).\(offset + 1)" : messageID, at: now.milliseconds,
                        kind: envelope.kind, content: piece, tags: try envelope.sharedTags(), recipients: []))
                }
            } else {
                let tags = try envelope.sharedTags()
                guard LinkMeasure.fits(kind: envelope.kind, content: envelope.content, sharedTags: tags) else { throw LinkFailure.tooLarge }
                entries.append(OutboxEntry(
                    id: messageID, at: now.milliseconds, kind: envelope.kind, content: envelope.content, tags: tags, recipients: []))
            }
        } catch let failure as LinkEnvelope.Failure {
            throw LinkFailure.envelope(failure)
        } catch let failure as LinkChunks.Failure {
            throw LinkFailure.chunks(failure)
        }
        // Each device's next numbers, in the entry itself.
        var nextPairings = pairings
        for position in entries.indices {
            for key in keys {
                guard let index = nextPairings.index(of: key) else { continue }
                guard nextPairings.devices[index].counter < LinkNumber.maximum else { throw LinkFailure.numbersExhausted }
                nextPairings.devices[index].counter += 1
                entries[position].recipients.append(.init(
                    key: key, pairing: nextPairings.devices[index].pairing, number: nextPairings.devices[index].counter))
            }
            // What is stored must be what the reader accepts.
            guard (try? OutboxEntry(entries[position].json)) != nil else { throw LinkFailure.tooLarge }
        }
        var nextOutbox = outbox
        nextOutbox.entries += entries
        // The commit point: the entries with their devices and numbers.
        guard keys.allSatisfy({ authorizedIndex(of: $0) != nil }) else { throw LinkFailure.unknownDevice }
        guard save(.outbox, nextOutbox.encoded()) else { throw LinkFailure.storage(.outbox) }
        outbox = nextOutbox
        // Then the counters. If this save fails the counters stay ahead in
        // memory and a restart takes them from the outbox.
        _ = save(.pairings, nextPairings.encoded())
        pairings = nextPairings
        var effects: [AssistantEffect] = []
        for entry in entries {
            for key in keys {
                lastTransmitted[entry.id + "/" + key] = now
                if let effect = transmit(entry, to: key) { effects.append(effect) }
            }
        }
        return effects
    }

    /// Time passes: the pairing secret runs out, entries older than the
    /// retention are dropped with a floor, request records whose deadline
    /// has passed are forgotten, and a present phone is sent again what
    /// it has not acknowledged.
    public mutating func tick(now: LinkTime, entropy: inout some LinkEntropySource) -> [AssistantEffect] {
        guard phase == .ready else { return [] }
        if let pending = pairings.pending, !pending.isOpen(now: now) { cancelPairing() }
        guard phase == .ready else { return [] }
        // The 30-day rule: first the floor, then the removal.
        var next = pairings
        var floors = false
        for entry in outbox.entries where entry.at / 1000 + AssistantLink.retentionSeconds <= now.seconds {
            for index in next.devices.indices {
                guard let number = entry.number(for: next.devices[index]), number > next.devices[index].settledThrough else { continue }
                next.devices[index].floor = max(next.devices[index].floor, number)
                floors = true
            }
        }
        if floors, save(.pairings, next.encoded()) {
            pairings = next
            settleFiles()
        }
        // A settled record is kept until its request's deadline: from
        // then on no copy of the request is run, whenever it arrives.
        func spent(_ record: RequestRecord) -> Bool {
            if case .settled = record.state { return record.deadline <= now.seconds }
            return false
        }
        if receipts.requests.contains(where: spent) {
            var nextReceipts = receipts
            // In the same save: how far each phone's records have been
            // dropped. That, not a clock, is what keeps a copy of a
            // dropped request from looking new.
            for record in receipts.requests where spent(record) {
                nextReceipts.raiseMark(record.key, record.pairing, to: record.deadline)
            }
            nextReceipts.requests.removeAll(where: spent)
            if save(.receipts, nextReceipts.encoded()) { receipts = nextReceipts }
        }
        // Only what is still in the log has a time of transmission to remember.
        let slots = Set(outbox.entries.flatMap { entry in entry.recipients.map { entry.id + "/" + $0.key } })
        lastTransmitted = lastTransmitted.filter { slots.contains($0.key) }
        var effects: [AssistantEffect] = []
        // A phone without a session is asked for one again, a few times.
        for device in pairings.devices {
            effects += nudgeIfAdrift(device.key, heard: false, now: now, entropy: &entropy)
        }
        for device in pairings.devices {
            guard let session = sessions[device.key], session.reconciled, let heard = session.lastHeard,
                  heard.adding(seconds: AssistantLink.presenceSeconds) >= now else { continue }
            for entry in owed(to: device.key) {
                let slot = entry.id + "/" + device.key
                if let last = lastTransmitted[slot], last.adding(seconds: AssistantLink.resendSeconds) > now { continue }
                lastTransmitted[slot] = now
                if let effect = transmit(entry, to: device.key) { effects.append(effect) }
            }
        }
        return effects
    }

    // MARK: Wipe (plan §11.5)

    /// `/deleteuserdata`: the wipe generation is raised and every device's
    /// cutoff set to its counter, durably, before anything is deleted;
    /// then the outgoing log and the receipts go. Pairings and counters
    /// stay. It refuses while a handler is alive.
    public mutating func wipe(now: LinkTime, entropy: inout some LinkEntropySource) throws -> [AssistantEffect] {
        guard phase == .ready else { throw LinkFailure.notReady }
        guard live.isEmpty, liveRequests.isEmpty else { throw LinkFailure.busy }
        guard pairings.wipe < LinkNumber.maximum else { throw LinkFailure.numbersExhausted }
        var next = pairings
        next.wipe += 1
        for index in next.devices.indices { next.devices[index].cutoff = next.devices[index].counter }
        guard save(.pairings, next.encoded()) else { throw LinkFailure.storage(.pairings) }
        pairings = next
        pieces = [:]
        early = [:]
        awaitingLookup = [:]
        // The outgoing log, the receipts and the request records of the
        // old generation follow from the commit: here, or at the next
        // start if the process dies first.
        settleFiles()
        var effects: [AssistantEffect] = []
        for device in pairings.devices {
            sessions[device.key]?.reconciled = false
            sessions[device.key]?.challenge = nil
            sessions[device.key, default: Session()].used = nil
            guard permits(device.association) else { continue }
            sessions[device.key]?.nudgedAt = now
            sessions[device.key]?.nudges = 1
            if let message = try? ControlMessage(.wipe, [.number("gen", pairings.wipe)]),
               let effect = transmission(message, to: device.key, now: now) {
                effects.append(effect)
            }
            if let effect = nudge(device.key, now: now, entropy: &entropy) { effects.append(effect) }
        }
        return effects
    }
}
