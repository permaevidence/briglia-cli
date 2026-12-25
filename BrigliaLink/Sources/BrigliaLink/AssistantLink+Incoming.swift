/// What arrives from phones (plan §4.7 items 7 to 14).
extension AssistantLink {
    /// An opened gift wrap. The sender is `opened.signer` and nothing else:
    /// `dev` and `role` tags are never consulted. `live` (stage S11): the
    /// relay delivered it after its "everything stored" marker, so it was
    /// published while the host listened. A backlog wrap (served again
    /// from the relay's store) is handled the same way, but it does not
    /// make its phone heard: `lastHeard` is not moved, and a nudge treats
    /// the phone as quiet.
    public mutating func receive(
        _ opened: LinkIntake.Opened, now: LinkTime, live: Bool = true, entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        guard phase == .ready else { return [.counted(.notReady)] }
        let device = opened.signer.hex
        guard let index = pairings.index(of: device) else {
            if let record = removal(of: device, now: now) { return removedHeard(record, now: now) }
            return pairingAttempt(opened, now: now, live: live)
        }
        // The seal may have been opened before membership changed. Even
        // acknowledgements and retries of a lost pair_ok need fresh rights.
        guard permits(pairings.devices[index].association) else { return [.counted(.unknownSender)] }
        if live { sessions[device, default: Session()].lastHeard = now }
        var effects: [AssistantEffect] = []
        if let upto = opened.envelope.acknowledges { effects += acknowledge(at: index, upto: upto) }
        if let number = opened.envelope.number {
            effects += numbered(opened, at: index, number: number, now: now)
        } else {
            effects += unnumberedItem(opened, now: now, live: live, entropy: &entropy)
        }
        // A phone that is heard and has no session is asked to open one
        // (a phone still waiting for its `pair_ok` opens one by itself).
        if case .control(let message) = opened.envelope.body, message.type == .pairRequest { return effects }
        return effects + nudgeIfAdrift(device, heard: live, now: now, entropy: &entropy)
    }

    // MARK: Numbered items

    private mutating func numbered(_ opened: LinkIntake.Opened, at index: Int, number: Int64, now: LinkTime) -> [AssistantEffect] {
        let device = opened.signer.hex
        let envelope = opened.envelope
        // A numbered item is a text, a file or a mutation without a
        // secret, in a stored wrap, and names its generation.
        if case .control(let message) = envelope.body, message.transport(sentBy: .phone) != .numbered {
            return [.counted(.refusedShape)]
        }
        guard opened.stored, let generation = envelope.generation, let itemID = envelope.messageID else {
            return [.counted(.refusedShape)]
        }
        let key = ReceiptKey(device: device, generation: generation, number: number)
        // An item of another generation is refused, never relabelled.
        guard generation == pairings.wipe else {
            return answer(key, itemID: itemID, state: "stale", now: now) + [.counted(.staleGeneration)]
        }
        let ledger = receipts.index(of: device).map { receipts.devices[$0] }
            ?? DeviceLedger(key: device, pairing: pairings.devices[index].pairing, generation: pairings.wipe)
        if number <= ledger.accepted {
            // Inside the compacted prefix only the number is left.
            return answer(key, itemID: itemID, state: "accepted", now: now)
        }
        if let index = ledger.index(of: number) {
            return resent(opened, key: key, receipt: ledger.receipts[index], now: now)
        }
        guard number == ledger.admitted + 1 else {
            // A gap waits for the resend; a few items ahead of it are kept.
            if early[device, default: [:]].count < AssistantLink.maximumEarlyItems { early[device, default: [:]][number] = opened }
            return [.counted(.gap)]
        }
        guard ledger.receipts.count < AssistantLink.maximumOpenReceipts else {
            // Too much is unsettled ahead of the accepted number: wait.
            return answer(key, itemID: itemID, state: "not_saved", now: now)
        }
        var effects = admit(opened, key: key, itemID: itemID, now: now)
        // Items that arrived ahead of this one follow in order.
        var following = number + 1
        while let waiting = early[device]?[following] {
            early[device]?[following] = nil
            guard receipts.index(of: device).map({ receipts.devices[$0].admitted }) == following - 1,
                  let nextID = waiting.envelope.messageID, waiting.envelope.generation == pairings.wipe else { break }
            effects += admit(waiting, key: ReceiptKey(device: device, generation: generation, number: following), itemID: nextID, now: now)
            following += 1
        }
        // Nothing at or below what is admitted now is kept waiting.
        if let admitted = receipts.index(of: device).map({ receipts.devices[$0].admitted }) {
            early[device] = early[device]?.filter { $0.key > admitted }
        }
        return effects
    }

    /// The first time a number is seen, in order: the receipt is saved
    /// before anything is handed on (plan §4.7 item 8).
    private mutating func admit(
        _ opened: LinkIntake.Opened, key: ReceiptKey, itemID: String, now: LinkTime
    ) -> [AssistantEffect] {
        guard authorizedIndex(of: key.device) != nil else { return [] }
        var isEffect = false
        if case .control = opened.envelope.body { isEffect = true }
        var next = receipts
        let ledger: Int
        if let found = next.index(of: key.device) {
            ledger = found
        } else {
            guard let device = pairings.index(of: key.device) else { return [] }
            next.devices.append(DeviceLedger(key: key.device, pairing: pairings.devices[device].pairing, generation: pairings.wipe))
            ledger = next.devices.count - 1
        }
        // An effect is recorded as begun before it begins; a carrier item
        // as admitted until its carrier is saved. A part's receipt says
        // which part it is.
        let part = isEffect ? nil : opened.envelope.part
        next.devices[ledger].receipts.append(Receipt(
            number: key.number, itemID: itemID, state: isEffect ? .started : .admitted, hasCarrier: !isEffect,
            part: part?.index, partCount: part?.count))
        next.devices[ledger].admitted = key.number
        guard save(.receipts, next.encoded()) else {
            return answer(key, itemID: itemID, state: "not_saved", now: now)
        }
        receipts = next
        // The number before it may be a part that this item does not
        // continue: that group can never be completed now.
        var effects = refuseBroken(around: ReceiptKey(device: key.device, generation: key.generation, number: key.number - 1), now: now)
        effects += handOn(opened, key: key, itemID: itemID, now: now)
        return effects
    }

    /// Hands an admitted item to the host: at once, or with its group
    /// when it is a part. Also for an item that is processed again after a
    /// lookup found its carrier absent.
    private mutating func handOn(
        _ opened: LinkIntake.Opened, key: ReceiptKey, itemID: String, now: LinkTime
    ) -> [AssistantEffect] {
        guard authorizedIndex(of: key.device) != nil else { return [] }
        let envelope = opened.envelope
        func item(_ kind: InboundItem.Kind, _ numbers: [Int64], carrier: Bool, requestClass: RequestClass? = nil) -> InboundItem {
            var made = InboundItem(
                device: opened.signer, kind: kind, itemID: itemID, sentAt: envelope.sentAt,
                receipts: numbers.map { ReceiptKey(device: key.device, generation: key.generation, number: $0) },
                carrierID: carrier ? LinkIdentity.carrierID(device: key.device, generation: key.generation, itemID: itemID) : nil,
                requestClass: requestClass)
            made.fileName = envelope.fileName
            made.fileClass = envelope.fileClass
            return made
        }
        // A part of a text, or (stage S10) of an inline file. The piece is
        // kept with a mark of what it is a piece of ("c" text, "f" file):
        // a group whose pieces are not all of one kind is refused whole.
        var piece: (mark: String, text: String)?
        switch envelope.body {
        case .chat(let text) where envelope.part != nil: piece = ("c", text)
        case .inlineFile(_, let data) where envelope.part != nil: piece = ("f", data)
        default: piece = nil
        }
        if let (mark, text) = piece {
            // A part: its text is kept until every part of its group is
            // there, in whatever order they come (after a restart the
            // texts come back with the phone's resends). A handler exists
            // only from the moment the whole text is handed over.
            switch groupVerdict(of: key) {
            case .broken:
                return refuseBroken(around: key, now: now)
            case .possible(let numbers):
                pieces[key.device, default: [:]][key.number] = mark + text
                let held = numbers.compactMap { pieces[key.device]?[$0] }
                guard held.reduce(0, { $0 + $1.utf8.count - 1 }) <= LinkChunks.maximumGroupBytes,
                      held.allSatisfy({ $0.utf8.first == mark.utf8.first }) else {
                    // Too long to be one text: refused whole.
                    for number in numbers { pieces[key.device]?[number] = nil }
                    let keys = numbers.map { ReceiptKey(device: key.device, generation: key.generation, number: $0) }
                    return settle(keys, .refused(code: "parts"), now: now)
                }
                guard let ledger = receipts.index(of: key.device), let last = numbers.last, receipts.devices[ledger].admitted >= last,
                      held.count == numbers.count else {
                    return answer(key, itemID: itemID, state: "in_progress", now: now)
                }
                for number in numbers {
                    pieces[key.device]?[number] = nil
                    live.insert(ReceiptKey(device: key.device, generation: key.generation, number: number))
                }
                let whole = held.map { String($0.dropFirst()) }.joined()
                if case .inlineFile(let description, _) = envelope.body {
                    return [.process(item(.inlineFile(description, base64: whole, attachedTo: envelope.attachedTo), numbers, carrier: true))]
                }
                return [.process(item(.chat(whole), numbers, carrier: true))]
            }
        }
        live.insert(key)
        switch envelope.body {
        case .chat(let text):
            return [.process(item(.chat(text), [key.number], carrier: true))]
        case .file(let description):
            return [.process(item(.file(description, attachedTo: envelope.attachedTo), [key.number], carrier: true))]
        case .inlineFile(let description, let data):
            return [.process(item(.inlineFile(description, base64: data, attachedTo: envelope.attachedTo), [key.number], carrier: true))]
        case .control(let message):
            return [.process(item(.request(message), [key.number], carrier: false, requestClass: message.requestClass))]
        }
    }

    enum GroupVerdict {
        /// The numbers of the group; every receipt of it that exists so
        /// far is where it belongs.
        case possible([Int64])
        /// The group can never be completed.
        case broken
    }

    /// Whether the part receipt at `key` belongs to a group that can
    /// still be completed, from the receipts alone: every number of the
    /// group that has been admitted must be an unsettled part of the same
    /// text, in its place.
    func groupVerdict(of key: ReceiptKey) -> GroupVerdict {
        guard let ledger = receipts.index(of: key.device), receipts.devices[ledger].generation == key.generation,
              let index = receipts.devices[ledger].index(of: key.number) else { return .broken }
        let receipt = receipts.devices[ledger].receipts[index]
        guard let part = receipt.part, let count = receipt.partCount else { return .broken }
        let first = key.number - Int64(part - 1)
        let numbers = (0..<count).map { first + Int64($0) }
        for (offset, number) in numbers.enumerated() where number <= receipts.devices[ledger].admitted {
            guard partInPlace(number, offset: offset, of: receipt, in: receipts.devices[ledger]) else { return .broken }
        }
        return .possible(numbers)
    }

    /// Whether `number` holds the part at `offset` of the group `receipt`
    /// belongs to, admitted and not settled.
    private func partInPlace(_ number: Int64, offset: Int, of receipt: Receipt, in ledger: DeviceLedger) -> Bool {
        guard let index = ledger.index(of: number) else { return false }
        let other = ledger.receipts[index]
        return other.state == .admitted && other.hasCarrier && LinkText.same(other.itemID, receipt.itemID)
            && other.part == offset + 1 && other.partCount == receipt.partCount
    }

    /// If the receipt at `key` is a part whose group can no longer be
    /// completed, the parts of that group that are in their place (and
    /// the part itself) are refused, for good: the phone shows the text
    /// as not delivered. (A group that is being handled is whole, and a
    /// whole group is never broken.)
    private mutating func refuseBroken(around key: ReceiptKey, now: LinkTime) -> [AssistantEffect] {
        guard let ledger = receipts.index(of: key.device), receipts.devices[ledger].generation == key.generation,
              let index = receipts.devices[ledger].index(of: key.number) else { return [] }
        let receipt = receipts.devices[ledger].receipts[index]
        guard receipt.state == .admitted, let part = receipt.part, let count = receipt.partCount,
              case .broken = groupVerdict(of: key) else { return [] }
        let first = key.number - Int64(part - 1)
        var numbers: [Int64] = []
        for offset in 0..<count {
            let number = first + Int64(offset)
            if number == key.number || partInPlace(number, offset: offset, of: receipt, in: receipts.devices[ledger]) { numbers.append(number) }
        }
        let keys = numbers.map { ReceiptKey(device: key.device, generation: key.generation, number: $0) }
        for refused in keys { pieces[key.device]?[refused.number] = nil }
        return settle(keys, .refused(code: "parts"), now: now)
    }

    /// A number that already has a receipt (plan §4.7 item 12): answered
    /// from the receipt, never run again.
    private mutating func resent(
        _ opened: LinkIntake.Opened, key: ReceiptKey, receipt: Receipt, now: LinkTime
    ) -> [AssistantEffect] {
        // The same number with another id, or as another part: not the
        // item that was admitted.
        let part = receipt.hasCarrier ? opened.envelope.part : nil
        guard let itemID = opened.envelope.messageID, LinkText.same(itemID, receipt.itemID),
              part?.index == receipt.part, part?.count == receipt.partCount else {
            return answer(key, itemID: opened.envelope.messageID ?? receipt.itemID, state: "conflict", now: now) + [.counted(.conflict)]
        }
        switch receipt.state {
        case .settled(let outcome):
            return settledAnswer(key, itemID: itemID, outcome, now: now)
        case .started:
            if live.contains(key) { return answer(key, itemID: itemID, state: "in_progress", now: now) }
            // No handler is alive: it is not run again.
            return settle([key], replyOutcome(device: key.device, requestID: itemID) ?? .uncertain, now: now)
        case .admitted:
            // Being handled, or a part whose text is held for its group.
            if live.contains(key) || pieces[key.device]?[key.number] != nil {
                return answer(key, itemID: itemID, state: "in_progress", now: now)
            }
            // Its carrier may or may not be stored: the host looks.
            awaitingLookup[key] = opened
            return [.lookup(CarrierLookup(
                receipt: key, itemID: itemID,
                carrierID: LinkIdentity.carrierID(device: key.device, generation: key.generation, itemID: itemID)))]
        }
    }

    /// The host's answer to a lookup asked for a resent item.
    public mutating func lookupResult(_ key: ReceiptKey, _ result: LookupResult, now: LinkTime) -> [AssistantEffect] {
        guard phase == .ready, let opened = awaitingLookup.removeValue(forKey: key), authorizedIndex(of: key.device) != nil,
              let itemID = opened.envelope.messageID,
              let ledger = receipts.index(of: key.device), receipts.devices[ledger].generation == key.generation,
              let index = receipts.devices[ledger].index(of: key.number),
              receipts.devices[ledger].receipts[index].state == .admitted, !live.contains(key) else { return [] }
        switch result {
        case .found(let outcome):
            return settle([key], outcome, now: now)
        case .unreadable:
            return answer(key, itemID: itemID, state: "unresolved", now: now)
        case .absent:
            // Readably absent and no handler alive: it is processed now, once.
            return handOn(opened, key: key, itemID: itemID, now: now)
        }
    }

    /// What became of the carrier of an item handed on with `.process`.
    public mutating func carrierOutcome(_ item: InboundItem, _ outcome: CarrierOutcome, now: LinkTime) -> [AssistantEffect] {
        guard phase == .ready, let last = item.receipts.last, item.receipts.allSatisfy({ live.contains($0) }) else { return [] }
        switch outcome {
        case .saved(let settled):
            return settle(item.receipts, settled, now: now)
        case .notSaved:
            for key in item.receipts { live.remove(key) }
            return answer(last, itemID: item.itemID, state: "not_saved", now: now)
        case .uncertain:
            for key in item.receipts { live.remove(key) }
            return answer(last, itemID: item.itemID, state: "unresolved", now: now)
        }
    }

    /// A text turned out to be an effect without a carrier (a sign-in
    /// address): its receipts are marked as begun before the effect runs.
    /// If this throws, the effect must not run. A text that came in
    /// parts is one effect: every receipt of the item is converted in the
    /// same save, and from then on they are receipts of an effect, not
    /// parts of a group (a crash before the effect ends settles each of
    /// them `uncertain` at the next start, and nothing is run again).
    public mutating func beginEffect(_ item: InboundItem) throws {
        guard phase == .ready, let first = item.receipts.first, let ledger = receipts.index(of: first.device),
              receipts.devices[ledger].generation == first.generation, authorizedIndex(of: first.device) != nil else {
            throw LinkFailure.unknownReceipt
        }
        var next = receipts
        for key in item.receipts {
            guard live.contains(key), LinkText.same(key.device, first.device), key.generation == first.generation,
                  let index = next.devices[ledger].index(of: key.number),
                  next.devices[ledger].receipts[index].state == .admitted else { throw LinkFailure.unknownReceipt }
            next.devices[ledger].receipts[index].state = .started
            next.devices[ledger].receipts[index].hasCarrier = false
            next.devices[ledger].receipts[index].part = nil
            next.devices[ledger].receipts[index].partCount = nil
        }
        guard save(.receipts, next.encoded()) else { throw LinkFailure.storage(.receipts) }
        receipts = next
    }

    /// An effect ended. Its reply, if it has one (`result`,
    /// `provider_result`), goes into the requesting phone's numbered
    /// stream first, then the receipt is settled: a crash in between is
    /// settled from the saved reply at the next start, and the effect is
    /// not run again.
    public mutating func finishEffect(
        _ item: InboundItem, outcome: ItemOutcome, reply: ControlMessage? = nil, now: LinkTime,
        entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        guard phase == .ready, !item.receipts.isEmpty, item.receipts.allSatisfy({ live.contains($0) }) else { return [] }
        var effects: [AssistantEffect] = []
        if let reply {
            guard let posted = try? post(.control(reply), to: .only(item.device), now: now, entropy: &entropy) else {
                // The reply could not be saved: the effect did happen, and
                // the receipts say so without the reply's lines.
                return settle(item.receipts, outcome, now: now)
            }
            effects += posted
        }
        return effects + settle(item.receipts, outcome, now: now)
    }

    /// Settles receipts with one outcome, in one save, and answers the
    /// phone. If the save fails the receipts stay as they were and the
    /// handler is over: a resend finds them and asks again.
    mutating func settle(_ keys: [ReceiptKey], _ outcome: ItemOutcome, now: LinkTime) -> [AssistantEffect] {
        guard let first = keys.first, let ledger = receipts.index(of: first.device),
              receipts.devices[ledger].generation == first.generation else { return [] }
        var next = receipts
        var answers: [(ReceiptKey, String)] = []
        for key in keys {
            guard let index = next.devices[ledger].index(of: key.number) else { continue }
            if case .settled = next.devices[ledger].receipts[index].state { continue }
            next.devices[ledger].receipts[index].state = .settled(outcome.sanitized)
            answers.append((key, next.devices[ledger].receipts[index].itemID))
        }
        next.devices[ledger].advance()
        for key in keys { live.remove(key) }
        guard save(.receipts, next.encoded()) else {
            return answers.suffix(1).flatMap { answer($0.0, itemID: $0.1, state: "unresolved", now: now) }
        }
        receipts = next
        // A reply that was kept as this receipt's evidence can go now.
        settleFiles()
        return answers.flatMap { settledAnswer($0.0, itemID: $0.1, outcome, now: now) }
    }

    // MARK: Unnumbered traffic

    private mutating func unnumberedItem(
        _ opened: LinkIntake.Opened, now: LinkTime, live: Bool, entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        let device = opened.signer.hex
        guard authorizedIndex(of: device) != nil else { return [.counted(.unknownSender)] }
        // Texts and files are always numbered; a control message travels
        // the way its type says, and a numbered type never arrives bare.
        guard case .control(let message) = opened.envelope.body, opened.envelope.messageID == nil,
              let transport = message.transport(sentBy: .phone), transport != .numbered,
              (transport == .durable) == opened.stored else { return [.counted(.refusedShape)] }
        // Only a mutation names the generation it was issued under.
        guard (opened.envelope.generation != nil) == (message.requestClass == .secretMutation) else { return [.counted(.refusedShape)] }
        switch message.type {
        case .hello:
            return hello(message, from: device, now: now, live: live, entropy: &entropy)
        case .reconcile:
            return reconcile(message, from: device, now: now)
        case .ack:
            guard let upto = message.number("upto"), let index = pairings.index(of: device) else { return [] }
            return acknowledge(at: index, upto: upto)
        case .presence:
            return [.notice(opened.signer, message)]
        case .stateGet:
            // The authenticated signer owns this single pairing. Remember
            // only understood flags, even when old inquiries are replayed.
            if message.value("caps")?.arrayValue?.contains(.string("updates_ui")) == true,
               let index = pairings.index(of: device), !pairings.devices[index].updatesUI {
                var next = pairings
                next.devices[index].updatesUI = true
                guard save(.pairings, next.encoded()) else { phase = .paused(.pairings); return [] }
                pairings = next
            }
        case .pairRequest:
            // A paired phone that did not get its `pair_ok`.
            return pairedAgain(device, now: now)
        case .unpair:
            // The phone left by itself ("forget"): it is owed nothing later.
            return (try? unpairDevice(opened.signer, erase: false, remembered: false, now: now)) ?? []
        default:
            break
        }
        guard authorizedIndex(of: device) != nil, let requestClass = message.requestClass,
              let requestID = message.requestID else { return [.counted(.refusedShape)] }
        let item = InboundItem(
            device: opened.signer, kind: .request(message), itemID: requestID, sentAt: opened.envelope.sentAt, receipts: [],
            carrierID: nil, requestClass: requestClass)
        guard requestClass == .secretMutation else {
            // Asking twice is harmless: no record.
            return [.process(item)]
        }
        // A mutation issued under another generation is refused: the
        // records of that generation went with the wipe, so a stored copy
        // of an old request must not look new.
        guard opened.envelope.generation == pairings.wipe else {
            return answer(device, itemID: requestID, generation: nil, number: nil, state: "stale", now: now) + [.counted(.staleGeneration)]
        }
        // The deadline all copies of the request share: the time the
        // phone issued it, which every resend repeats, plus the lifetime.
        let issued = opened.envelope.sentAt.seconds
        let (deadline, overflow) = issued.addingReportingOverflow(AssistantLink.requestLifetimeSeconds)
        return recordedRequest(item, type: message.type, deadline: overflow ? Int64.max : deadline, now: now)
    }

    /// An unnumbered mutation: replay-protected by its request id (plan
    /// §4.7 item 14). The record holds the id, the type and the outcome.
    private mutating func recordedRequest(
        _ item: InboundItem, type: ControlType, deadline: Int64, now: LinkTime
    ) -> [AssistantEffect] {
        let device = item.device.hex
        let liveKey = device + "/" + item.itemID
        if let index = receipts.request(device, item.itemID) {
            let record = receipts.requests[index]
            // The same id with another type or another issue time is not
            // the request that was recorded.
            guard LinkText.same(record.type, type.rawValue), record.deadline == deadline else {
                return answer(device, itemID: item.itemID, generation: nil, number: nil, state: "conflict", now: now) + [.counted(.conflict)]
            }
            let outcome: ItemOutcome
            switch record.state {
            case .settled(let settled):
                outcome = settled
            case .started, .admitted:
                if liveRequests.contains(liveKey) {
                    return answer(device, itemID: item.itemID, generation: nil, number: nil, state: "in_progress", now: now)
                }
                // Begun, and no handler is alive: never run again.
                outcome = replyOutcome(device: device, requestID: item.itemID) ?? .uncertain
                var next = receipts
                next.requests[index].state = .settled(outcome)
                if save(.receipts, next.encoded()) {
                    receipts = next
                    settleFiles()
                }
            }
            return answer(device, itemID: item.itemID, generation: nil, number: nil, state: outcome.word, outcome: outcome, now: now)
        }
        // No record. It is run only if it was issued after every request
        // of this phone whose record has been dropped (its deadline is
        // later than the mark): otherwise nothing could tell a copy of a
        // request that already ran from a new one. That holds whatever
        // any clock does. By our clock, it must also not be past its
        // deadline (a first copy that arrives a week late is not run),
        // nor dated further ahead than a lifetime (its record would have
        // to be kept that much longer).
        guard let paired = authorizedIndex(of: device) else { return [] }
        guard deadline > receipts.droppedThrough(device, pairings.devices[paired].pairing), deadline > now.seconds,
              deadline - AssistantLink.requestLifetimeSeconds <= now.seconds + AssistantLink.requestLifetimeSeconds else {
            return answer(device, itemID: item.itemID, generation: nil, number: nil, state: "expired", now: now) + [.counted(.expired)]
        }
        guard receipts.requests.filter({ LinkText.same($0.key, device) }).count < AssistantLink.maximumRequestRecords else {
            return answer(device, itemID: item.itemID, generation: nil, number: nil, state: "not_saved", now: now)
        }
        var next = receipts
        next.requests.append(RequestRecord(
            key: device, pairing: pairings.devices[paired].pairing, id: item.itemID, type: type.rawValue, state: .started,
            generation: pairings.wipe, deadline: deadline))
        guard save(.receipts, next.encoded()) else {
            return answer(device, itemID: item.itemID, generation: nil, number: nil, state: "not_saved", now: now)
        }
        receipts = next
        guard authorizedIndex(of: device) != nil else { return [] }
        liveRequests.insert(liveKey)
        return [.process(item)]
    }

    /// An unnumbered mutation ended; as `finishEffect`.
    public mutating func finishRequest(
        _ item: InboundItem, outcome: ItemOutcome, reply: ControlMessage? = nil, now: LinkTime,
        entropy: inout some LinkEntropySource
    ) -> [AssistantEffect] {
        let device = item.device.hex
        let liveKey = device + "/" + item.itemID
        guard phase == .ready, item.receipts.isEmpty, liveRequests.contains(liveKey) else { return [] }
        var effects: [AssistantEffect] = []
        if let reply, let posted = try? post(.control(reply), to: .only(item.device), now: now, entropy: &entropy) {
            effects += posted
        }
        liveRequests.remove(liveKey)
        guard let index = receipts.request(device, item.itemID) else { return effects }
        var next = receipts
        next.requests[index].state = .settled(outcome.sanitized)
        guard save(.receipts, next.encoded()) else {
            return effects + answer(device, itemID: item.itemID, generation: nil, number: nil, state: "unresolved", now: now)
        }
        receipts = next
        settleFiles()
        return effects + answer(device, itemID: item.itemID, generation: nil, number: nil, state: outcome.word, outcome: outcome, now: now)
    }
}
