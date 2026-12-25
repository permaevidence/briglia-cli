import BrigliaLink
import Foundation

extension PhoneChannelSelftest.ComputerPeer {
    // The ordinary RemoteDesk document is independent of the two ad.
    // probes made by AssistantDesk when its authenticated scope opens.
    struct Reads {
        let main: LinkPublicKey
        let phone: LinkPublicKey
        let pairing: Int64
        let wipe: Int64
        private(set) var documents: [String] = []
        private(set) var directory: String?
        private(set) var picker: String?
        var complete: Bool { documents.count == 2 && directory != nil && picker != nil }

        init(main: LinkPublicKey, phone: LinkPublicKey, pairing: Int64, wipe: Int64) {
            self.main = main
            self.phone = phone
            self.pairing = pairing
            self.wipe = wipe
        }

        static func document(_ id: String) throws -> ControlMessage {
            let sections = ["status", "settings", "providers", "servers", "models", "hosts", "assistants", "phones"]
            return try ControlMessage(.stateGet, [
                .init("id", .string(id)), .init("sections", .array(sections.map { .string($0) }))
            ])
        }

        static func probeID(_ id: String) -> Bool {
            guard id.hasPrefix("ad."), let uuid = UUID(uuidString: String(id.dropFirst(3))) else { return false }
            return LinkText.same(id, "ad." + uuid.uuidString)
        }

        mutating func answer(_ message: ControlMessage, context: PhoneRequestContext,
                             menu: DeclineMenu? = nil) throws -> ControlMessage {
            guard message.type == .stateGet, !message.carriesSecret, let id = message.requestID,
                  LinkText.same(context.requestID, id), context.device == phone, main != phone,
                  pairing > 0, context.pairingGeneration == pairing, context.wipeGeneration == wipe,
                  context.validity.isValid, !documents.contains(id), id != directory, id != picker else { throw Failure() }
            if let menu {
                guard menu.directory.computer == main, menu.picker.context.computer == main,
                      menu.picker.context.target.key == main else { throw Failure() }
            }

            func state(_ fields: [LinkJSON.Member]) throws -> ControlMessage {
                try ControlMessage(.state, [
                    .init("id", .string(id)), .init("v", .integer(1)), .init("sections", .object(fields))
                ])
            }
            let lines = LinkJSON.Member("assistants", .object([.init("lines", .array([.string("First")]))]))
            if Self.probeID(id) {
                if directory == nil, try message == AssistantDiscovery.directoryRequest(id: id) {
                    if let menu {
                        let reply = try AssistantDiscovery.adding(menu.directory, to: state([lines]), for: message)
                        directory = id
                        return reply
                    }
                    let identity = try AssistantIdentity(id: "default", generation: "first", key: main)
                    let entry = try ComputerDirectory.Entry(identity: identity, character: .bree, name: "First", state: .working)
                    let listing = try ComputerDirectory(computer: main, revision: 1, name: "Desktop",
                                                        reason: .unavailable, entries: [entry])
                    let reply = try AssistantDiscovery.adding(listing, to: state([lines]), for: message)
                    directory = id
                    return reply
                }
                guard picker == nil, try message == AssistantDiscovery.pickerRequest(id: id) else { throw Failure() }
                let reply = try state([.init("providers", .object([.init("list", .array([]))]))])
                if let menu {
                    let offered = try AssistantDiscovery.adding(menu.picker, to: reply, for: message)
                    picker = id
                    return offered
                }
                // The read-only exercise never advertises a picker.
                picker = id
                return reply
            }

            guard LinkHex.decode(id)?.count == 8, try message == Self.document(id),
                  documents.isEmpty || (documents.count == 1 && directory != nil && picker != nil) else { throw Failure() }
            let reply = try state([.init("status", .object([.init("activity", .string("working"))])), lines])
            documents.append(id)
            return reply
        }
    }

    @MainActor final class Carriers: PhoneLinkCarriers {
        weak var service: PhoneLinkService?
        var scratch: Scratch?
        var pin: Pin?
        var main: LinkPublicKey?
        var epoch: Int?
        var source: DeclineSource?
        private(set) var decline: Decline?
        private(set) var operationLifetime: PhoneRequestValidity?
        private var ordinary: Reads?
        var reads: Reads? { decline?.initial ?? ordinary }
        private(set) var failed = false

        func phoneWasPaired(_ device: LinkDevice) {
            guard !failed, reads == nil, let main, main != device.key, device.association == nil,
                  device.pairingGeneration == 1, device.wipeAcknowledged == 0 else { failed = true; return }
            let session = Reads(main: main, phone: device.key, pairing: device.pairingGeneration, wipe: device.wipeAcknowledged)
            if source != nil {
                guard let scenario = try? Decline(session) else { failed = true; return }
                decline = scenario
            } else {
                ordinary = session
            }
        }

        func current(_ host: PhoneLinkService) -> Bool {
            let snapshot = host.snapshot()
            guard !failed, service === host, host.usesFixtureCarriers, let reads, reads.main == main,
                  host.assistantKeyHexForTesting == reads.main.hex, snapshot.epoch == epoch,
                  snapshot.started, snapshot.phase == .ready, snapshot.pause == nil,
                  snapshot.relayCount == 1, snapshot.relaysUp == 1, snapshot.setsMade == 1,
                  snapshot.paired == 1, snapshot.unpaired == 0, !snapshot.pairingOpen,
                  snapshot.devices.count == 1, let device = snapshot.devices.first, device.key == reads.phone,
                  device.association == nil, device.pairingGeneration == reads.pairing,
                  device.counter == (operationLifetime?.isValid == false ? 1 : 0),
                  device.wipeAcknowledged == reads.wipe, snapshot.wipeGeneration == reads.wipe,
                  host.isConnected(device.key) else { return false }
            return true
        }

        // The ordinary document has no discovery ticket. Require evidence
        // that this service accepted the phone's sync on the saved relay
        // before answering even the first document. The disk began empty.
        private func confirmed(_ host: PhoneLinkService, _ reads: Reads) -> Bool {
            guard let scratch, let pin, (try? scratch.verify()) != nil,
                  host.dataDirectory == scratch.url, let device = host.pairedPhones()?.first,
                  let addresses = host.relayList, addresses == [pin.endpoint.text],
                  let state = host.delivery.relayState, let identity = state.id,
                  host.confirmationWriteFailuresForTesting == 0,
                  case .value(let record) = PhoneLinkConfirmations.read(directory: scratch.url),
                  record.lost.isEmpty, record.entries.count == 1, let entry = record.entries.first else { return false }
            let id = ConversationManager.pairingID(assistant: reads.main.hex, phone: reads.phone, generation: reads.pairing,
                                                   pairedAt: device.pairedAt, resetEpoch: PhoneLinkEpoch.none)
            return entry.id == id && entry.state == identity && entry.version == state.version &&
                entry.relays == PhoneLinkConfirmations.relayDigest(addresses, canonical: { $0 })
        }

        func phoneState(_ request: ControlMessage, context: PhoneRequestContext) async -> ControlMessage? {
            guard let service, current(service), !Task.isCancelled, var reads,
                  service.liveRequestsForTesting > 0, confirmed(service, reads) else { failed = true; return nil }
            // Only the two capability probes have live inquiry registrations.
            // No suspension between validating the original callback and reply.
            if AssistantDiscovery.wantsDirectory(request) || AssistantDiscovery.wantsPicker(request) {
                guard let proof = service.registeredInquiry(request, context: context, carriers: self),
                      proof.assistant == reads.main, proof.association == nil, proof.lifetime.isValid else {
                    failed = true
                    return nil
                }
            }
            if var decline {
                // A new reading is evidence of receipt only after the original
                // callback ended and the phone advanced its stored prefix.
                if decline.command != nil {
                    guard operationLifetime?.isValid == false,
                          service.snapshot().devices.first?.acknowledged == 1 else { failed = true; return nil }
                }
                guard let answer = try? decline.answer(request, context: context) else { failed = true; return nil }
                self.decline = decline
                return answer
            }
            guard let answer = try? reads.answer(request, context: context) else { failed = true; return nil }
            ordinary = reads
            return answer
        }

        func savePhoneCarrier(id: String, text: String) async -> CarrierOutcome { failed = true; return .notSaved }
        func lookupPhoneCarrier(id: String) -> LookupResult { failed = true; return .unreadable }
        func isPhoneSignInAddress(_ text: String) -> Bool { failed = true; return false }
        func takePhoneSignIn(_ text: String) async -> String? { failed = true; return nil }
        func handPhoneFallback(_ text: String) { failed = true }
        func savePhoneFile(_ file: PhoneInboundFile) async -> PhoneFileOutcome {
            failed = true
            return PhoneFileOutcome(outcome: .notSaved, notice: nil)
        }
        func runPhoneRequest(_ request: ControlMessage, context: PhoneRequestContext,
                             deliver: @escaping @MainActor (PhoneRequestResult) -> Void) async -> PhoneRequestResult {
            failed = true
            return PhoneRequestResult(ok: false, code: PhoneLinkService.unsupportedCode, lines: [])
        }
        func runPhoneOperation(_ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt {
            do {
                guard let source, var decline, let scratch, let service, request.service === service,
                      request.association == nil, current(service), confirmed(service, decline.initial),
                      operationLifetime == nil else { throw Failure() }
                let context = request.context
                let result = try decline.refuse(request.operation, context: context, assistant: request.assistant,
                                                device: request.item.device, generation: request.item.generation,
                                                number: request.item.number)
                // Check the actual encrypted submission, including the fields
                // that the typed callback does not retain. Recheck after await.
                let stats = await source.relay.currentStats()
                guard stats.accepted == 2, stats.connections == 2, stats.open == 2, stats.left == 0 else { throw Failure() }
                let events = await source.relay.publishedEvents()
                try decline.audit(events, key: source.key, now: source.clock.now(), finished: false)
                guard !Task.isCancelled, current(service), confirmed(service, decline.initial),
                      service.requestsInFlightForTesting == 1, service.liveRequestsForTesting == 1,
                      service.upgradeWorkBusy, service.upgradeRequestsBusy, HostQuit.shared.savesOpenForTesting == 1,
                      service.stateCountsForTesting.answered == 3, service.stateCountsForTesting.dropped == 0,
                      service.failedLinkSavesForTesting == 0, service.snapshot().counted.isEmpty,
                      operationLifetime == nil, let command = decline.command else { throw Failure() }
                try decline.checkLedger(scratch, settled: false)
                let receipt = request.receipt(result)
                guard let checked = receipt.verified(for: request, message: command),
                      checked.outcome == .result(ok: false, code: "name_taken"),
                      try checked.reply == result.reply(to: command), context.validity.isValid else { throw Failure() }
                operationLifetime = context.validity
                self.decline = decline
                return receipt
            } catch {
                failed = true
                throw Failure()
            }
        }
        func runPhoneProviderRequest(_ request: ControlMessage, context: PhoneRequestContext) async -> PhoneProviderResult {
            failed = true
            return .refused(PhoneLinkService.unsupportedCode)
        }
    }

    // Some inputs (including push registration and file fragments) can be
    // consumed before a carrier callback. Check the entire bounded relay
    // record with the fresh in-memory recipient, including the session order.
    static func transcript(_ events: [NostrEvent], key: LinkSecretKey, now: LinkTime, expected: Reads) throws {
        guard events.count < 512, key.publicKey == expected.main, expected.complete else { throw Failure() }
        var intake = LinkIntake()
        var paired = false, hello = false, synced = false
        var documents: [String] = []
        var directory = false, picker = false
        for event in events {
            if event.kind == Deletion.kind { continue }
            guard event.kind == GiftWrap.durableKind || event.kind == GiftWrap.ephemeralKind else { throw Failure() }
            if event.tags.first == ["p", expected.phone.hex] { continue }
            guard case .opened(let input) = intake.take(event, recipient: key, now: now, admits: { $0 == expected.phone }),
                  input.envelope.number == nil, input.envelope.generation == nil, input.envelope.messageID == nil,
                  case .control(let message) = input.envelope.body,
                  message.transport(sentBy: .phone) == (input.stored ? .durable : .ephemeral) else { throw Failure() }
            switch message.type {
            case .pairRequest:
                guard !paired, message.text("platform") == "ios", message.text("app") == "briglia-ios" else { throw Failure() }
                paired = true
            case .hello:
                guard paired, !hello, message.number("s") == 1 else { throw Failure() }
                hello = true
            case .reconcile:
                guard hello, !synced, message.number("wipe") == expected.wipe, message.number("have") == 0
                else { throw Failure() }
                synced = true
            case .ack, .presence:
                guard hello else { throw Failure() }
            case .stateGet:
                guard synced, let id = message.requestID else { throw Failure() }
                if id == expected.directory, !directory, try message == AssistantDiscovery.directoryRequest(id: id) {
                    directory = true
                } else if id == expected.picker, !picker, try message == AssistantDiscovery.pickerRequest(id: id) {
                    picker = true
                } else {
                    guard documents.count < 2, id == expected.documents[documents.count],
                          try message == Reads.document(id) else { throw Failure() }
                    documents.append(id)
                }
            default: throw Failure()
            }
        }
        guard directory, picker, documents == expected.documents else { throw Failure() }
    }
}
