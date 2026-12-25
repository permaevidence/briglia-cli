import BrigliaLink
import Foundation
import NIOPosix

/// Real numbered submissions, synthetic decisions. No manager, ledger,
/// provisioning, provider or grant issuer is installed in this group.
@MainActor
private struct OperationLab {
    typealias Failure = PhonePrivateFile.Unknown
    let world: ChannelWorld
    let device: LinkDevice
    let main: AssistantIdentity
    let extra: AssistantIdentity
    let create: AssistantOperation
    let applied: AssistantOperationResult
    var log: TransportLog { world.log }
    var store: ChannelCarrierStore { world.store }
    var phone: TransportPhone { world.phones[0] }
    var service: PhoneLinkService { world.service }
    let assistant: LinkPublicKey

    init(_ world: ChannelWorld) async throws {
        self.world = world
        let keys = world.keys
        let identity = PhonePublicIdentity(stamp: { "fixture" }, readOwn: {
            guard let key = keys.current else { throw Failure() }
            return key.publicKey
        })
        let membership = PhoneMainMembership(root: world.directory, identity: identity,
                                             registry: world.directory.appendingPathComponent("registry"), storeLock: nil)
        world.adjust = { $0.mainMembership = membership }
        await world.startRelays()
        await world.restart()
        guard await world.pairPhone(), let device = world.service.pairedPhones()?.first,
              let key = keys.current?.publicKey else { throw Failure() }
        self.device = device
        assistant = key
        var entropy = SystemEntropy()
        main = try AssistantIdentity(id: "default", generation: "first", key: key)
        extra = try AssistantIdentity(id: "second", generation: "next", key: LinkSecretKey.generate(entropy: &entropy).publicKey)
        create = try AssistantOperation(operationID: "make", computer: key, target: main, revision: 3,
                                        action: .create(name: "/upgrade", character: .ginger, choice: nil))
        applied = try AssistantOperationResult(for: create, code: .applied, resolved: extra, revision: 4)
    }

    func control(_ operation: AssistantOperation, _ id: String) throws -> ControlMessage {
        try operation.request(id: id, pairing: device.pairingGeneration)
    }

    func acknowledged(_ id: String, _ state: String, ok: Bool? = nil, code: String? = nil,
                      by peer: TransportPhone? = nil) -> Bool {
        (peer ?? phone).reports.reports.contains {
            guard case .outcome(let mid, let word, let flag, let reason, let text) = $0 else { return false }
            return mid == id && word == state && flag == ok && reason == code && text == nil
        }
    }

    func idle(_ saves: Int) -> Bool {
        service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0 &&
            !service.upgradeWorkBusy && !service.upgradeRequestsBusy && HostQuit.shared.savesOpenForTesting == saves
    }

    func expect(_ message: ControlMessage, _ result: AssistantOperationResult) async throws -> Bool {
        guard let id = message.requestID else { throw Failure() }
        let number = phone.reports.shown.count + 1
        let exact = try result.reply(to: message)
        let saves = HostQuit.shared.savesOpenForTesting
        try await phone.simulator.request(message)
        guard await transportEventually(10, {
            self.acknowledged(id, "result", ok: result.code.ok, code: result.code.rawValue) &&
                self.phone.reports.shown.count >= number && self.idle(saves)
        }), phone.reports.shown.count == number, let entry = phone.reports.shown.last,
              entry.number == Int64(number), entry.role.isEmpty, entry.text == exact.encoded(),
              let reply = try? ControlMessage(content: entry.text) else { return false }
        return try AssistantOperationResult(reply: reply, for: message, assistant: assistant,
                                             pairing: device.pairingGeneration) == result
    }

    func exchange() async throws {
        guard await world.pairPhone(), let other = await world.device(1) else { throw Failure() }
        var entropy = SystemEntropy()
        let reserved = LinkSecretKey.generate(entropy: &entropy).publicKey
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                   selection: PickerSelection(provider: "openai", model: "test-model", effort: .high))
        let edit = try AssistantOperation(operationID: "edit", computer: assistant, target: extra, revision: 4,
                                          action: .edit(name: "PrivateLabel", character: .tofu))
        let delete = try AssistantOperation(operationID: "delete", computer: assistant, target: extra, revision: 5,
                                            action: .delete(confirmedName: "PrivateLabel"))
        let enroll = try AssistantOperation(operationID: "enroll", computer: assistant, target: extra, revision: 4,
                                            action: .enroll(device: reserved))
        let pick = try AssistantOperation(operationID: "pick", computer: assistant, target: main, revision: nil, action: .pick(choice))
        let cases = try [
            (create, applied),
            (edit, AssistantOperationResult(for: edit, code: .applied, revision: 5)),
            (delete, AssistantOperationResult(for: delete, code: .applied, revision: 6)),
            (enroll, AssistantOperationResult(for: enroll, code: .applied, revision: 4)),
            (pick, AssistantOperationResult(for: pick, code: .pending))
        ]
        let saves = HostQuit.shared.savesOpenForTesting
        var exact = true
        var live = false
        var captured: PhoneRequestContext?
        defer { store.operationHandler = nil }
        for (index, pair) in cases.enumerated() {
            let (operation, result) = pair
            let id = "item-\(index)"
            let number = Int64(index + 1)
            store.operationHandler = { request in
                let context = request.context
                exact = exact && request.service === service && request.assistant == assistant && request.association == nil &&
                    request.operation == operation && context.device == device.key && context.requestID == id &&
                    context.pairingGeneration == device.pairingGeneration && context.wipeGeneration == service.snapshot().wipeGeneration &&
                    request.item.device == device.key.hex && request.item.number == number && request.item.generation == context.wipeGeneration &&
                    context.validity.isValid && service.upgradeWorkBusy && service.upgradeRequestsBusy &&
                    service.liveRequestsForTesting == 1 && HostQuit.shared.savesOpenForTesting == saves + 1 &&
                    world.receiptState(id) == "started" && String(reflecting: request) == "PhoneOperationRequest"
                if case .enroll = operation.action {
                    captured = context
                    let wrong = PhoneRequestContext(device: other, requestID: id, pairingGeneration: context.pairingGeneration,
                                                    wipeGeneration: context.wipeGeneration, validity: context.validity)
                    live = service.enrollmentSource(operation, context: context) != nil &&
                        service.enrollmentSource(operation, context: wrong) == nil
                }
                return request.receipt(result)
            }
            let delivered = try await expect(control(operation, id), result)
            log.check("OP1.\(index) one exact numbered \(operation.action.kind.rawValue) receipt and matching acknowledgement", delivered)
        }
        log.check("OP2 authenticated instance, signer, item, epochs, save and work barriers", exact && store.operations == 5)
        log.check("OP3 enrollment authority only during the original callback",
                  live && captured?.validity.isValid == false && captured.map { service.enrollmentSource(enroll, context: $0) == nil } == true)
        store.operationHandler = nil
        let unsupported = try await expect(control(create, "unsupported"), AssistantOperationResult(for: create, code: .unavailable))
        log.check("OP4 absent handler refuses with the correlated public code", unsupported)
        store.phonePairingIsAdmitted = false
        let paused = try await expect(control(create, "paused"), AssistantOperationResult(for: create, code: .busy))
        store.phonePairingIsAdmitted = true
        log.check("OP5 a pause admits no command escape", paused && store.operations == 6)
        store.operationHandler = { request in try request.receipt(AssistantOperationResult(for: request.operation, code: .nameTaken)) }
        let conflict = try await expect(control(create, "name"), AssistantOperationResult(for: create, code: .nameTaken))
        log.check("OP6 a verified negative result retains its exact code", conflict)
        let payloads = ["/upgrade", "PrivateLabel", "test-model", reserved.hex, choice.basis, "grant"]
        let leak = LinkFile.allCases.contains { file in
            guard let bytes = world.fileBytes(file.rawValue) else { return false }
            return payloads.contains { bytes.range(of: Data($0.utf8)) != nil }
        }
        log.check("OP7 no line, provider, carrier, fallback, second recipient or payload echo",
                  !leak && store.legacyRequests == 0 && store.providerRequests == 0 && store.order.isEmpty &&
                  store.fallbacks.isEmpty && world.shown(1).isEmpty && world.shown().count == 8 &&
                  !world.shown().contains { text in payloads.contains { text.contains($0) } } &&
                  service.pairedPhones()?.first(where: { $0.key == other })?.counter == 0)
        try await wrongPhone()
    }

    func wrongPhone() async throws {
        let other = world.phones[1]
        guard let key = await world.device(1), let peer = service.pairedPhones()?.first(where: { $0.key == key }) else { throw Failure() }
        var saved: PhoneOperationReceipt?
        store.operationHandler = { request in
            if let saved { return saved }
            let receipt = request.receipt(applied)
            saved = receipt
            return receipt
        }
        let first = try await expect(control(create, "shared-id"), applied)
        try await other.simulator.request(create.request(id: "shared-id", pairing: peer.pairingGeneration))
        let refused = await transportEventually(10) { self.acknowledged("shared-id", "uncertain", by: other) }
        log.check("OP8 identical operation and item ids cannot transfer another phone's receipt",
                  first && refused && world.shown(1).isEmpty && world.shown().count == 9 && store.operations == 9)
    }

    func invalid() async throws {
        guard case .value(let signer) = phone.store.loadKey(), let set = service.currentSetForTesting(),
              let foreign = extra.key else { throw Failure() }
        let good = try control(create, "bad")
        let now = world.clock.now()
        let envelope = LinkEnvelope(body: .control(good), sentAt: now, messageID: "bad", number: 1,
                                    generation: service.snapshot().wipeGeneration)
        let base = try envelope.rumor(from: signer.publicKey, to: assistant)
        let mixed = String(base.content.dropLast()) + #","line":"/upgrade"}"#
        let unknown = base.content.replacingOccurrences(of: #""action":"create""#, with: #""action":"other""#)
        let mismatch = base.content.replacingOccurrences(of: #""id":"bad""#, with: #""id":"different""#)
        var entropy = SystemEntropy()
        for content in [mixed, unknown, mismatch] {
            let rumor = try NostrRumor(kind: base.kind, tags: base.tags, content: content, createdAt: base.createdAt,
                                        author: signer.publicKey)
            let wrap = try GiftWrap.wrap(rumor, author: signer, recipient: assistant, delivery: .durable,
                                         now: now.seconds, entropy: &entropy)
            service.deliverForTesting(.wrap(wrap, relay: 0), from: set)
        }
        log.check("OP9 mixed line, unknown action and mismatched id cannot occupy number one",
                  world.receiptState("bad") == nil && service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0)
        let target = try AssistantIdentity(id: "default", generation: "first", key: foreign)
        let wrong = try AssistantOperation(operationID: "wrong", computer: foreign, target: target, revision: 1,
                                           action: .edit(name: "/stop", character: nil))
        try await phone.simulator.request(control(wrong, "wrong-key"))
        let key = await transportEventually(10) { self.acknowledged("wrong-key", "refused", code: "invalid") }
        try await phone.simulator.request(create.request(id: "wrong-generation", pairing: device.pairingGeneration + 1))
        let epoch = await transportEventually(10) { self.acknowledged("wrong-generation", "refused", code: "invalid") }
        log.check("OP10 wrong receiver and pairing settle without dispatch or a fabricated reply",
                  key && epoch && store.operations == 0 && store.legacyRequests == 0 && store.providerRequests == 0 &&
                  world.shown().isEmpty && world.acceptedInFile() == 2)
        let valid = try applied.reply(to: good)
        let badCode = valid.encoded().replacingOccurrences(of: #""ok":true"#, with: #""ok":false"#)
        let wrongID = try control(create, "another")
        log.check("OP11 an inconsistent code, signer, epoch or transport id is never a verified receipt",
                  (try? ControlMessage(content: badCode)) == nil &&
                  (try? AssistantOperationResult(reply: valid, for: good, assistant: foreign, pairing: device.pairingGeneration)) == nil &&
                  (try? AssistantOperationResult(reply: valid, for: good, assistant: assistant, pairing: device.pairingGeneration + 1)) == nil &&
                  (try? AssistantOperationResult(reply: valid, for: wrongID, assistant: assistant, pairing: device.pairingGeneration)) == nil)
        let edit = try AssistantOperation(operationID: "same", computer: assistant, target: extra, revision: 3,
                                          action: .edit(name: "New", character: nil))
        func changed(_ id: String, _ target: AssistantIdentity, _ revision: Int64) throws -> AssistantOperationResult {
            let op = try AssistantOperation(operationID: id, computer: assistant, target: target, revision: revision,
                                            action: edit.action)
            return try AssistantOperationResult(for: op, code: .applied, revision: revision + 1)
        }
        let uncorrelated = try [changed("other", extra, 3), changed("same", main, 3), changed("same", extra, 2)]
        for (index, bad) in uncorrelated.enumerated() {
            let id = "unrelated-\(index)"
            store.operationHandler = { $0.receipt(bad) }
            try await phone.simulator.request(control(edit, id))
            let unknown = await transportEventually(10) { self.acknowledged(id, "uncertain") }
            log.check("OP12.\(index) wrong logical id, target or revision gives no public answer", unknown && world.shown().isEmpty)
        }
        store.operationHandler = { request in
            let forged = PhoneOperationRequest(service: request.service, assistant: foreign, context: request.context,
                                                item: request.item, association: nil, operation: request.operation)
            return forged.receipt(applied)
        }
        try await phone.simulator.request(control(create, "signer"))
        let signerRejected = await transportEventually(10) { self.acknowledged("signer", "uncertain") }
        log.check("OP12a a different claimed assistant cannot certify an otherwise matching reply",
                  signerRejected && world.shown().isEmpty)
        let saves = HostQuit.shared.savesOpenForTesting
        store.operationHandler = { _ in throw PhoneEnrollmentCoordinator.Failure.uncertain }
        try await phone.simulator.request(control(create, "unknown"))
        let uncertain = await transportEventually(10) { self.acknowledged("unknown", "uncertain") }
        store.operationHandler = { request in
            withUnsafeCurrentTask { $0?.cancel() }
            try Task.checkCancellation()
            return try request.unavailable()
        }
        try await phone.simulator.request(control(create, "cancelled"))
        let cancelled = await transportEventually(10) { self.acknowledged("cancelled", "uncertain") }
        log.check("OP13 ambiguous commit and cancellation leave no definite failure, public reply or outstanding work",
                  uncertain && cancelled && idle(saves) && store.operations == 6 && world.shown().isEmpty &&
                  service.pairedPhones()?.first?.counter == 0 && world.acceptedInFile() == 8)
        store.operationHandler = nil
        store.earlyResult = PhoneRequestResult(ok: true, code: "ok", lines: ["first"])
        let legacy = try ControlMessage(.command, [.init("id", .string("legacy")), .init("line", .string("/status"))])
        try await phone.simulator.request(legacy)
        let answered = await transportEventually(10) { self.acknowledged("legacy", "result", ok: true, code: "ok") && !self.world.shown().isEmpty }
        let reply = try ControlMessage(content: #"{"t":"result","id":"legacy","ok":true,"code":"ok","lines":["first"]}"#)
        log.check("OP14 legacy early answer wins once and the stream remains usable",
                  answered && world.shown() == [reply.encoded()] && store.legacyRequests == 1 && store.providerRequests == 0 &&
                  store.order.isEmpty && store.fallbacks.isEmpty && idle(saves) && service.pairedPhones()?.first?.counter == 1)
    }

    func suspended(_ id: String) async throws -> PhoneOperationRequest {
        var captured: PhoneOperationRequest?
        store.operationHandler = { request in
            captured = request
            await store.holdOperation()
            return request.receipt(applied)
        }
        try await phone.simulator.request(control(create, id))
        guard await transportEventually(10, { captured != nil }), let captured else { throw Failure() }
        store.operationHandler = nil
        return captured
    }

    func replay(failedSave: Bool) async throws {
        let saves = HostQuit.shared.savesOpenForTesting
        let request = try await suspended("offline")
        let message = try control(create, "offline")
        let exact = try applied.reply(to: message)
        await world.relaysDown()
        guard await transportEventually(10, { self.service.snapshot().relaysUp == 0 }) else { throw Failure() }
        await phone.simulator.stop()
        if failedSave {
            // The public result's outbox commit succeeds first.
            world.disk.failNextSaveForTesting(of: LinkFile.receipts.rawValue, .before)
        }
        store.release()
        guard await transportEventually(10, { self.idle(saves) }) else { throw Failure() }
        let stored = failedSave
            ? service.snapshot().pause == .failedSave && world.receiptState("offline") == "started"
            : world.acceptedInFile() == 1
        log.check("OP15 disconnected commit preserves reply ordering (receipt save fault \(failedSave))",
                  stored && world.outboxHolds("provider_result") && !world.outboxHolds("/upgrade") &&
                  !request.context.validity.isValid && world.shown().isEmpty)
        await world.relaysUp()
        await world.restart()
        guard await transportEventually(10, { await self.service.relayStatus()?.relays.first?.caughtUp == true }) else { throw Failure() }
        await phone.simulator.start()
        let received = await transportEventually(15) {
            let state = await self.phone.simulator.snapshot()
            return state.reconciled && state.unanswered == 0 && !self.world.shown().isEmpty
        }
        guard let duplicate = world.handMade(.control(message), number: 1, id: "offline"),
              let set = service.currentSetForTesting() else { throw Failure() }
        service.deliverForTesting(.wrap(duplicate, relay: 0), from: set)
        log.check("OP16 restart and retransmission deliver once (receipt save fault \(failedSave))",
                  received && world.shown() == [exact.encoded()] && phone.reports.shown.first?.number == 1 &&
                  world.acceptedInFile() == 1 && service.pairedPhones()?.first?.counter == 1 &&
                  store.operations == 1 && store.legacyRequests == 0 && idle(saves))
    }

    func late(_ transition: String) async throws {
        let original = service
        let saves = HostQuit.shared.savesOpenForTesting
        let request = try await suspended("late")
        let before = original.snapshot().wipeGeneration
        let transitioned: Bool
        switch transition {
        case "revoke":
            transitioned = original.unpair(device.key) == .taken
        case "wipe":
            let busy = original.wipe() == .refused(.link(.busy))
            original.start() // recover the started effect before advancing the wipe
            transitioned = busy && original.wipe() == .taken && original.snapshot().wipeGeneration > before
        case "shutdown":
            await world.restart()
            transitioned = service !== original && !original.snapshot().started
        default:
            original.start()
            transitioned = world.acceptedInFile() == 1
        }
        let revoked = !request.context.validity.isValid && original.liveRequestsForTesting == 0
        store.release()
        let drained = await transportEventually(10) { original.requestsInFlightForTesting == 0 && self.idle(saves) }
        log.check("OP17 \(transition) fences delayed success and balances work",
                  transitioned && revoked && drained && store.operations == 1 && world.shown().isEmpty &&
                  !world.outboxHolds("provider_result") && !original.upgradeWorkBusy &&
                  service.pairedPhones()?.allSatisfy { $0.counter == 0 } == true)
    }

    func overlap() async throws {
        let saves = HostQuit.shared.savesOpenForTesting
        let first = try await suspended("first")
        let second = try control(create, "later")
        let negative = try AssistantOperationResult(for: create, code: .conflict)
        let expected = try [negative.reply(to: second).encoded(), applied.reply(to: control(create, "first")).encoded()]
        store.operationHandler = { $0.receipt(negative) }
        try await phone.simulator.request(second)
        let settled = await transportEventually(10) { self.acknowledged("later", "result", ok: false, code: "conflict") }
        log.check("OP18 later settlement leaves the earlier started receipt and guard live",
                  settled && first.context.validity.isValid && service.requestsInFlightForTesting == 1 &&
                  world.receiptState("first") == "started" && world.receiptState("later") == "settled" &&
                  HostQuit.shared.savesOpenForTesting == saves + 1)
        store.release()
        let both = await transportEventually(10) { self.world.shown().count >= 2 && self.idle(saves) }
        log.check("OP19 each completion keeps its own id and a contiguous stream",
                  both && world.shown() == expected && world.acceptedInFile() == 2 && store.operations == 2)
    }
}

extension PhoneChannelSelftest {
    @MainActor
    static func hostOperations(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for scenario in ["exchange", "invalid", "overlap", "offline", "save", "revoke", "wipe", "recovery", "shutdown"] {
            let world = ChannelWorld(log, group, tick: 3_600_000)
            do {
                let lab = try await OperationLab(world)
                switch scenario {
                case "exchange": try await lab.exchange()
                case "invalid": try await lab.invalid()
                case "overlap": try await lab.overlap()
                case "offline", "save": try await lab.replay(failedSave: scenario == "save")
                default: try await lab.late(scenario)
                }
            } catch { log.check("Operation loopback \(scenario) completed", false) }
            world.store.operationHandler = nil
            await world.stop()
        }
        await revokedOperation(log, group)
    }
}
