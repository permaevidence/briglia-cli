import BrigliaLink
import Foundation

extension ManagerEnrollmentLab {
    private var phone: TransportPhone { world.phones[0] }
    private var pairings: URL { AssistantProfile.extraDataRoot("work").appendingPathComponent(LinkFile.pairings.rawValue) }
    private var bindings: URL { MachinePaths.machineDir().appendingPathComponent(PhoneOperationStore.folder) }

    // Hold a real registered inquiry while the manager reads. Let the
    // original dispatcher send the selected state to the requesting phone.
    private func directory(probes: Bool = false) async throws -> ComputerDirectory {
        serial += 1
        let id = "directory-\(serial)"
        if PhoneChannelSelftest.enrollmentLab === self {
            return try await PhoneChannelSelftest.enrollmentDirectory(self, id: id)
        }
        let inquiry = try AssistantDiscovery.directoryRequest(id: id)
        let origin = service
        let store = world.store
        store.holdInquiry = true
        defer { store.holdInquiry = false; store.stateReply = nil; store.release() }
        try await phone.simulator.request(inquiry)
        guard await transportEventually(10, { store.inquiry?.requestID == id }),
              let context = store.inquiry, let original = await manager.phoneState(inquiry, context: context)
        else { throw File.Unknown() }
        let owner = try DirectoryObservations.Owner(manager)
        let lifetime = PhoneRequestValidity()
        func decorate(_ request: ControlMessage, _ candidate: PhoneRequestContext,
                      _ guardValue: PhoneOperationGuard, _ pin: DirectoryObservations.Owner) async -> ControlMessage {
            await manager.phoneDirectoryState(original, for: request, service: origin, context: candidate,
                                             owner: pin, operations: guardValue, lifetime: lifetime) { link, body, source in
                link === origin && store.holdInquiry && store.inquiry?.validity === source.validity &&
                    source == context && body.encoded() == inquiry.encoded()
            }
        }
        let bytes = original.encoded()
        if probes {
            let old = try ControlMessage(.stateGet, [.init("id", .string(id)), .init("sections", .array([.string("assistants")]))])
            let wrong = try AssistantDiscovery.directoryRequest(id: "elsewhere")
            let legacy = await decorate(old, context, operations, owner)
            let mismatch = await decorate(wrong, context, operations, owner)
            log.check("ME1 discovery stays dormant and only the explicit matching inquiry can be decorated",
                      original.value("sections")?.member("assistants")?.member("computer") == nil &&
                      legacy.encoded() == bytes && mismatch.encoded() == bytes)
            let copy = PhoneRequestContext(device: context.device, requestID: id, pairingGeneration: context.pairingGeneration,
                                           wipeGeneration: context.wipeGeneration, validity: PhoneRequestValidity())
            let copied = await decorate(inquiry, copy, operations, owner)
            let foreign = PhoneOperationGuard(computer: try LinkSecretKey(bytes: Array(repeating: 2, count: 32)).publicKey,
                                               store: operations.store)
            let wrongComputer = await decorate(inquiry, context, foreign, owner)
            log.check("ME2 public context fields and a caller-selected computer confer no authority",
                      copied.encoded() == bytes && wrongComputer.encoded() == bytes)
            manager.startupRecoveryDone = false
            let starting = await decorate(inquiry, context, operations, owner)
            manager.startupRecoveryDone = true
            manager.admissionPaused = true
            let paused = await decorate(inquiry, context, operations, owner)
            manager.admissionPaused = false
            let gate = manager.settingsWriter.gate
            guard let token = await gate.acquire() else { throw File.Unknown() }
            let saving = await decorate(inquiry, context, operations, owner)
            gate.release(token)
            log.check("ME3 recovery, pause and an existing settings save preserve the old state",
                      [starting, paused, saving].allSatisfy { $0.encoded() == bytes })
            var closed = false
            let interrupted = await manager.phoneDirectoryState(original, for: inquiry, service: origin, context: context,
                owner: owner, operations: operations, lifetime: lifetime) { link, body, source in
                guard link === origin, store.holdInquiry, store.inquiry?.validity === source.validity,
                      source == context, body.encoded() == inquiry.encoded() else { return false }
                if self.manager.enrollmentPending {
                    closed = true
                    gate.closeAdmission(reason: "replacement")
                    gate.reopenAdmission()
                }
                return true
            }
            log.check("ME3a a lifecycle close during the read survives reopening and the settings token drains",
                      closed && interrupted.encoded() == bytes && !gate.isHeld && !manager.enrollmentPending)
            manager.phoneLink = nil
            let detached = await decorate(inquiry, context, operations, owner)
            manager.phoneLink = origin
            LiveEnrollment.register(manager, kind: "daemon")
            let replaced = await decorate(inquiry, context, operations, owner)
            log.check("ME4 detached channel and same-manager re-registration reject the original owner",
                      detached.encoded() == bytes && replaced.encoded() == bytes)
            lifetime.revoke()
            store.stateReply = { _ in original }
            store.release()
            guard await transportEventually(10, { origin.requestsInFlightForTesting == 0 }) else { throw File.Unknown() }
            return try await directory()
        }
        let result = await decorate(inquiry, context, operations, owner)
        guard let roster = try AssistantDiscovery.directory(in: result, for: inquiry, main: computer) else { throw File.Unknown() }
        store.stateReply = { $0.requestID == id ? result : nil }
        store.release()
        guard await transportEventually(10, {
            self.phone.reports.reports.contains {
                if case .notice(let value) = $0 { return value == result.encoded() }
                return false
            }
        }) else { throw File.Unknown() }
        if !AssistantRegistry.exists() {
            log.check("ME5 original lines and the independently verified main survive the wire round trip",
                      result.value("sections")?.member("assistants")?.member("lines") ==
                        original.value("sections")?.member("assistants")?.member("lines") &&
                      roster.entries.first?.identity.key == computer && roster.entries.count == 1 &&
                      !FileManager.default.fileExists(atPath: bindings.path))
        }
        return roster
    }

    private enum Interruption: Equatable, Sendable {
        case none, legacy, revoke, ambiguous, disconnect, withdraw, checkReplay(LinkAssociation)
    }

    private func submit(_ op: AssistantOperation, _ interruption: Interruption = .none,
                        from index: Int = 0, requestID: String? = nil, replayOnly: Bool = false,
                        expected: AssistantOperationResult.Code?) async throws -> ControlMessage {
        let recipient = world.phones[index]
        guard let caller = await world.device(index),
              let paired = service.pairedPhones()?.first(where: { $0.key == caller }) else { throw File.Unknown() }
        if requestID == nil { serial += 1 }
        let id = requestID ?? "submission-\(serial)"
        let message = try op.request(id: id, pairing: paired.pairingGeneration)
        let before = world.shown(index).count
        let otherBefore = world.shown(1 - index).count
        let saves = HostQuit.shared.savesOpenForTesting
        let started = TransportFlag()
        let fired = TransportFlag()
        let extra = AssistantProfile.extraDataRoot("work")
        let instance = extra.appendingPathComponent("instance.lock")
        let moved = extra.appendingPathComponent("withdrawn")
        let missing = FileManager.default.fileExists(atPath: bindings.appendingPathExtension("saved").path)
        var observed = false
        var ticketed = false
        defer {
            beforeOpen = nil
            world.store.operationHandler = nil
            if FileManager.default.fileExists(atPath: moved.path) { try? FileManager.default.moveItem(at: moved, to: instance) }
        }
        func verify(_ request: PhoneOperationRequest) throws -> (PhoneRequestValidity, RelaySet) {
            guard !observed, request.service === service, request.context.requestID == id, request.operation == op,
                  request.context.device == caller, request.context.pairingGeneration == paired.pairingGeneration,
                  request.item.device == caller.hex,
                  let (_, _, route, _) = service.enrollmentSource(op, context: request.context),
                  let relay = service.currentSetForTesting(), HostQuit.shared.savesOpenForTesting == saves + 1
            else { throw File.Unknown() }
            observed = true
            return (route, relay)
        }
        func probe(_ request: PhoneOperationRequest, _ active: PhoneDiscovery.Admission,
                   _ route: PhoneRequestValidity, _ relay: RelaySet, _ operations: PhoneOperationGuard) async throws -> Checkpoint {
            guard !ticketed, operations.computer == computer, operations.store.activation != nil else { throw File.Unknown() }
            ticketed = true
            let owner = active.owner
            let lifetime = active.lifetime
            if case .checkReplay(let association) = interruption {
                let context = request.context
                let forged = PhoneRequestContext(device: context.device, requestID: id, pairingGeneration: context.pairingGeneration,
                                                 wipeGeneration: context.wipeGeneration, validity: PhoneRequestValidity())
                func denied(_ candidate: PhoneRequestContext, _ binding: LinkAssociation?,
                            _ guardValue: PhoneOperationGuard) async -> Bool {
                    let altered = PhoneOperationRequest(service: request.service, assistant: request.assistant, context: candidate,
                                                        item: request.item, association: binding, operation: op)
                    let receipt = try? await self.manager.enrollPhone(altered, owner: owner, operations: guardValue, lifetime: lifetime)
                    return receipt == nil
                }
                let copied = await denied(forged, nil, operations)
                let delegated = await denied(context, association, operations)
                let other = await denied(context, nil, PhoneOperationGuard(computer: association.device, store: operations.store))
                log.check("ME11a no replay for an unregistered copy, inherited request or another computer",
                          copied && delegated && other)
                fired.turnOff()
            }
            return { phase in
                if phase == .afterIndex && started.isOn {
                    started.turnOff()
                    if interruption == .revoke { fired.turnOff(); lifetime.revoke() }
                } else if phase == .afterPage && !started.isOn && interruption == .ambiguous {
                    fired.turnOff()
                    throw File.Unknown()
                } else if phase == .afterIndex && !started.isOn {
                    if interruption == .disconnect { fired.turnOff(); route.revoke() }
                    if interruption == .withdraw {
                        relay.beforeNextHandingForTesting {
                            do { try FileManager.default.moveItem(at: instance, to: moved); fired.turnOff() }
                            catch { }
                        }
                    }
                }
            }
        }
        if case .legacy = interruption {
            world.store.operationHandler = { [self] request in
                _ = try verify(request)
                return try await manager.runPhoneOperation(request)
            }
        } else {
            beforeOpen = { request, active in
                let (route, relay) = try verify(request)
                return { operations in try await probe(request, active, route, relay, operations) }
            }
        }
        try await recipient.simulator.request(message)
        let ended = await transportEventually(15) {
            self.service.requestsInFlightForTesting == 0 && recipient.reports.reports.contains {
                guard case .outcome(let mid, let word, let ok, let code, _) = $0, mid == id else { return false }
                if let expected {
                    return word == "result" && ok == expected.ok && code == expected.rawValue && self.world.shown(index).count > before
                }
                return word == "uncertain"
            }
        }
        let conditions: [(String, Bool)] = [("no such outcome", !ended), ("not observed", !observed), ("ticket \(ticketed)", ticketed != (interruption != .legacy && !missing)),
                     ("a save is open", HostQuit.shared.savesOpenForTesting != saves), ("pending", manager.enrollmentPending),
                     ("settings held", manager.settingsWriter.gate.isHeld),
                     ("shown \(world.shown(index).count - before)", world.shown(index).count != before + (expected == nil ? 0 : 1)),
                     ("shown to the other phone", world.shown(1 - index).count != otherBefore),
                     ("carried out again", replayOnly && !started.isOn),
                     ("not interrupted", interruption != .none && interruption != .legacy && fired.isOn)]
        let wrong = conditions.filter { $0.1 }.map { $0.0 }
        guard wrong.isEmpty else {
            let outcomes = recipient.reports.reports.compactMap { report -> String? in
                guard case .outcome(let mid, let word, _, let code, _) = report, mid == id else { return nil }
                return "\(word) \(code ?? "")"
            }
            phase += ": " + (wrong + outcomes).joined(separator: ", ")
            throw File.Unknown()
        }
        if let expected { guard try result(message, on: index).code == expected else { throw File.Unknown() } }
        return message
    }

    private func result(_ message: ControlMessage, on index: Int = 0) throws -> AssistantOperationResult {
        guard let pairing = message.number("pairing"), let text = world.shown(index).last else { throw File.Unknown() }
        let reply = try ControlMessage(content: text)
        let result = try AssistantOperationResult(reply: reply, for: message, assistant: computer, pairing: pairing)
        guard !reply.has("grant"), try result.reply(to: message).encoded() == text else { throw File.Unknown() }
        return result
    }

    private func grants(_ index: Int = 0) async -> [ControlMessage] {
        guard case .value(let key) = world.phones[index].store.loadKey() else { return [] }
        let events = await world.publishedEvents()
        return events.compactMap { event in
            guard event.kind == GiftWrap.ephemeralKind,
                  let opened = try? GiftWrap.unwrap(event, recipient: key, now: world.clock.now().seconds,
                                                    acceptSigner: { $0 == computer }),
                  let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: key.publicKey),
                  envelope.number == nil, case .control(let value) = envelope.body, value.has("grant") else { return nil }
            return value
        }
    }

    /// A service that starts asks its phones for a session. A phone follows
    /// one such request in five seconds and keeps a second one for later:
    /// its new session would then end the connection of whatever this test
    /// is asking at that moment.
    private func promptAtOnce() { world.clock.advance(seconds: 6) }

    private func reconnect() async throws {
        guard let caller = await world.device() else { throw File.Unknown() }
        promptAtOnce()
        try await PhoneChannelSelftest.attachEnrollment(self)
        guard await transportEventually(10, { await self.service.relayStatus()?.relays.first?.caughtUp == true })
        else { throw File.Unknown() }
        await phone.simulator.openSession()
        guard await transportEventually(10, {
            await self.phone.simulator.snapshot().reconciled && self.service.isConnected(caller)
        }) else { throw File.Unknown() }
        // Both main phones need a session with the replacement service.
        guard let other = await world.device(1), other != caller else { throw File.Unknown() }
        await world.phones[1].simulator.openSession()
        guard await transportEventually(10, {
            await self.world.phones[1].simulator.snapshot().reconciled && self.service.isConnected(other)
        }) else { throw File.Unknown() }
    }

    func run() async throws {
        defer { beforeOpen = nil; PhoneChannelSelftest.detachEnrollment(self) }
        await attach()
        guard await world.pairPhone(), await world.pairPhone() else { throw File.Unknown() }
        _ = try await directory(probes: true)
        try await startExtra()
        let initial = try await directory()
        guard initial.entries.count == 2, let target = initial.entries.last?.identity else { throw File.Unknown() }
        phase = "enrollment submissions"
        log.check("ME6 directory reads never provision an extra or activate the operation store",
                  target.id == "work" && target.generation == Self.generation && target.key == nil &&
                  !FileManager.default.fileExists(atPath: pairings.path) && !FileManager.default.fileExists(atPath: bindings.path))
        let reserved = try LinkSecretKey(bytes: Array(repeating: 6, count: 32))
        let op = try AssistantOperation(operationID: "first", computer: computer, target: target,
                                        revision: initial.revision, action: .enroll(device: reserved.publicKey))
        _ = try await submit(op, .legacy, expected: .unavailable)
        let untouched = !FileManager.default.fileExists(atPath: bindings.path)
        // A separate authenticated inquiry provisions the sealed installation.
        // Keep the original operation, revision and numbered request IDs.
        phase = "enrollment dispatcher reconnect"
        try await reconnect()
        phase = "authenticated ledger preparation"
        let seal = StoragePaths.configRoot.appendingPathComponent(PhoneOperationStore.installation)
        let head = StoragePaths.dataRoot.appendingPathComponent(PhoneOperationStore.confirmed)
        guard untouched, try File.info(seal) == nil, try File.info(head) == nil else { throw File.Unknown() }
        let prepared = try await PhoneChannelSelftest.enrollmentDirectory(self, id: "prepare")
        guard prepared.revision == initial.revision, prepared.entries.last?.identity == target,
              let ready = try File.read(seal), let confirmed = try File.read(head),
              try File.info(pairings) == nil else { throw File.Unknown() }
        // Hide only the ledger. Neither the seal nor the witness can be
        // replaced, and the original folder must be usable on restoration.
        phase = "missing ledger"
        let saved = bindings.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: bindings, to: saved)
        _ = try await submit(op, expected: nil)
        log.check("ME7 unchanged default and missing bindings leave the installation untouched",
                  untouched && !FileManager.default.fileExists(atPath: bindings.path) &&
                  !FileManager.default.fileExists(atPath: pairings.path))
        guard try File.read(seal) == ready, try File.read(head) == confirmed else { throw File.Unknown() }
        phase = "restored ledger and first grant"
        try FileManager.default.moveItem(at: saved, to: bindings)
        let message = try await submit(op, expected: .applied)
        let applied = try result(message)
        guard let epoch = message.number("pairing"),
              await transportEventually(10, { await self.grants().count == 1 }),
              let grant = await grants().first, let pending = try File.read(pairings) else { throw File.Unknown() }
        let offer = try AssistantEnrollment.offer(in: grant, for: message, result: applied, main: computer,
                                                 pairing: epoch, now: world.clock.now())
        let others = await grants(1)
        log.check("ME8 only the original main phone receives the grant", others.isEmpty && world.shown(1).isEmpty &&
                  applied.target.key == offer.assistant && applied.revision == initial.revision)
        try privacy(offer)
        phase = "resolved directory"
        let fresh = try await directory()
        log.check("ME10 first issuance changes the revision and resolves the same generation",
                  fresh.revision > initial.revision && fresh.entries.last?.identity == applied.target)
        phase = "restart and replay"
        try await reconnect()
        guard let caller = await world.device(), let main = service.pairedPhones()?.first(where: { $0.key == caller })
        else { throw File.Unknown() }
        let association = try LinkAssociation(request: message, result: applied, main: main)
        let retry = try await submit(op, .checkReplay(association), expected: .applied)
        let replay = try result(retry)
        let duplicate = try File.read(pairings)
        let wrongItem = try? AssistantEnrollment.offer(in: grant, for: retry, result: replay, main: computer,
                                                      pairing: epoch, now: world.clock.now())
        log.check("ME11 replay across restart precedes mutable preconditions and cannot redeem the earlier item",
                  replay == applied && duplicate == pending && wrongItem == nil)
        let conflict = try AssistantOperation(operationID: op.operationID, computer: computer, target: applied.target,
                                              revision: fresh.revision, action: op.action)
        _ = try await submit(conflict, expected: .conflict)
        let stale = try AssistantOperation(operationID: "stale", computer: computer, target: applied.target,
                                           revision: initial.revision, action: op.action)
        _ = try await submit(stale, expected: .stale)
        let omitted = try AssistantOperation(operationID: "omitted", computer: computer, target: target,
                                             revision: fresh.revision, action: op.action)
        _ = try await submit(omitted, expected: .stale)
        let old = try AssistantIdentity(id: target.id, generation: "00000000-0000-4000-8000-000000000033", key: applied.target.key)
        let replaced = try AssistantOperation(operationID: "replaced", computer: computer, target: old,
                                              revision: fresh.revision, action: op.action)
        _ = try await submit(replaced, expected: .stale)
        let unchanged = try File.read(pairings)
        let delivered = await grants()
        log.check("ME12 conflict, stale revision, omitted key and replaced generation issue nothing",
                  unchanged == pending && delivered.count == 1)

        phase = "inherited chat"
        let inherited = world.makePhone()
        world.phones.append(inherited)
        await inherited.simulator.start()
        try await inherited.simulator.pair(payload: offer.payload(), reservedForTesting: reserved)
        guard await transportEventually(20, { await inherited.simulator.snapshot().reconciled }) else { throw File.Unknown() }
        _ = try await inherited.simulator.say("inherited")
        let settled = try await waitForReply(inherited, association: association)
        try await interruptions(fresh, op, settled: settled)
    }

    private static func acknowledged(_ record: LinkJSON, through reply: Int64) -> Bool {
        guard reply > 0, let counter = record.member("counter")?.integerValue else { return false }
        return counter >= reply && record.member("acked")?.integerValue == counter
    }

    // Exercise both sides of the race even when the first read is already settled.
    private static func acknowledgementCases() -> Bool {
        func record(_ counter: Int64, _ acked: Int64) -> LinkJSON {
            .object([.init("counter", .integer(counter)), .init("acked", .integer(acked))])
        }
        return acknowledged(record(2, 2), through: 2) &&
            !acknowledged(record(2, 1), through: 2) && !acknowledged(record(2, 1), through: 1) &&
            !acknowledged(record(1, 1), through: 2) && !acknowledged(record(0, 0), through: 0) &&
            !acknowledged(.object([.init("counter", .integer(2))]), through: 2)
    }

    private func waitForReply(_ inherited: TransportPhone, association: LinkAssociation) async throws -> Data {
        // The simulator reports .shown before it sends its acknowledgement.
        // Both directions must finish within the original chat deadline.
        phase = "inherited reply display"
        var settled: Data?
        let answered = await transportEventually(10) {
            guard self.world.shown(2).contains("inherited reply"),
                  let reply = inherited.reports.shown.first(where: { $0.text == "inherited reply" }) else { return false }
            self.phase = "inherited message receipt"
            // This fresh phone has sent one item. Its final receipt can also
            // arrive as the accepted position during session reconciliation.
            guard inherited.reports.outcomes.contains(where: { $0 == "message" || $0 == "accepted" }) else { return false }
            self.phase = "inherited pairing document"
            guard let data = try? File.read(self.pairings),
                  (try? AssistantLink.storedPairings(Array(data))) != nil,
                  let document = try? LinkJSON.parse(bytes: Array(data), maximumBytes: File.limit) else { return false }
            // storedPairings validates the document but omits delegated devices.
            self.phase = "inherited pending offer"
            guard document.member("pending") == nil else { return false }
            self.phase = "inherited device binding"
            guard let devices = document.member("devices")?.arrayValue, devices.count == 1, let record = devices.first,
                  record.member("key")?.stringValue == association.device.hex,
                  let binding = record.member("pairing")?.member("association"),
                  binding.member("mainPhone")?.stringValue == association.mainPhone.hex,
                  binding.member("mainPairing")?.integerValue == association.mainPairing else { return false }
            self.phase = "inherited reply acknowledgement"
            guard Self.acknowledged(record, through: reply.number) else { return false }
            settled = data
            return true
        }
        let cases = Self.acknowledgementCases()
        log.check("ME13 reserved key redeems the grant and inherited chat works in both directions", answered && cases,
                  "\(phase) settled=\(answered) cases=\(cases)")
        guard answered, let settled else { throw File.Unknown() }
        return settled
    }

    private func privacy(_ offer: PairingOffer) throws {
        let forbidden = try [offer.payload(), LinkHex.encode(offer.secret), LinkBase64URL.encode(offer.secret)]
        let files = FileManager.default.enumerator(atPath: UpgradeService.installDir.appendingPathComponent("home").path)
        var clean = files != nil
        while let name = files?.nextObject() as? String {
            let file = UpgradeService.installDir.appendingPathComponent("home").appendingPathComponent(name)
            guard (try? File.info(file)) != nil else { continue }
            let data = try File.read(file)
            if forbidden.contains(where: { data?.range(of: Data($0.utf8)) != nil }) { clean = false }
        }
        guard manager.phoneFallbacksHanded == 0, manager.messages.isEmpty else { throw File.Unknown() }
        log.check("ME9 no grant in files, chat, diagnostics, fallback or another carrier",
                  clean && world.store.ids.isEmpty && world.store.fallbacks.isEmpty &&
                  world.phones.allSatisfy { phone in
                      !phone.reports.reports.contains {
                          if case .notice(let value) = $0 { return value.contains("grant") }
                          return false
                      }
                  })
    }

    private func interruptions(_ directory: ComputerDirectory, _ original: AssistantOperation, settled: Data) async throws {
        guard let row = directory.entries.last?.identity else { throw File.Unknown() }
        func next(_ id: String, _ byte: UInt8) throws -> AssistantOperation {
            let device = try LinkSecretKey(bytes: Array(repeating: byte, count: 32)).publicKey
            return try AssistantOperation(operationID: id, computer: computer, target: row,
                                          revision: directory.revision, action: .enroll(device: device))
        }
        phase = "reservation revocation"
        let revoked = try next("cancel", 7)
        let before = try File.read(pairings)
        func changes(_ sample: Data?) -> String {
            guard let sample, let original = try? LinkJSON.parse(bytes: Array(settled), maximumBytes: File.limit),
                  let current = try? LinkJSON.parse(bytes: Array(sample), maximumBytes: File.limit) else { return "readable=false" }
            let first = original.member("devices")?.arrayValue?.first
            let device = current.member("devices")?.arrayValue?.first
            let delivery = ["floor", "cutoff", "wipeAcked"].contains { first?.member($0) != device?.member($0) }
            return "devicesChanged=\(original.member("devices") != current.member("devices")) " +
                "keyChanged=\(first?.member("key") != device?.member("key")) " +
                "bindingChanged=\(first?.member("pairing") != device?.member("pairing")) " +
                "counterChanged=\(first?.member("counter") != device?.member("counter")) " +
                "ackedChanged=\(first?.member("acked") != device?.member("acked")) otherDeliveryChanged=\(delivery) " +
                "pendingChanged=\(original.member("pending") != current.member("pending"))"
        }
        _ = try await submit(revoked, .revoke, expected: nil)
        _ = try await submit(revoked, expected: nil)
        let afterRevocation = try? File.read(pairings)
        log.check("ME14 revoked admission after reservation stays uncertain without issuing",
                  before != nil && afterRevocation == before && before == settled,
                  "baselineMatches=\(before == settled) \(changes(afterRevocation))")
        // ME13 redeemed the first phone's offer. A new device for that
        // pairing must be refused even if the public decision was lost.
        phase = "duplicate pairing commit"
        let lost = try next("lost", 8)
        let attempt = try await submit(lost, .ambiguous, expected: nil)
        let declined = try File.read(pairings)
        phase = "duplicate pairing recovery"
        // A replay can repair the index but must never reserve a new entry.
        let retry = try await submit(lost, replayOnly: true, expected: .unavailable)
        let refusal = try result(retry)
        let firstOffers = await grants()
        let secondOffers = await grants(1)
        let afterRefusal = try? File.read(pairings)
        log.check("ME14a duplicate active pairing recovers only a refusal",
                  declined == before && afterRefusal == before &&
                  firstOffers.count == 1 && secondOffers.isEmpty,
                  "commitMatches=\(declined == before) replayMatches=\(afterRefusal == before) " +
                  "firstOnly=\(firstOffers.count == 1 && secondOffers.isEmpty) \(changes(declined != before ? declined : afterRefusal))")

        // Only the second main phone can still enroll. Keep the same
        // operation and submission IDs in the two signers' own streams.
        phase = "second phone enrollment basis"
        guard let active = before, row.key != nil, let first = await world.device(), let other = await world.device(1),
              let peer = service.pairedPhones()?.first(where: { $0.key == other }),
              let inherited = await world.device(2) else { throw File.Unknown() }
        let baseline = try LinkJSON.parse(bytes: Array(active), maximumBytes: File.limit)
        guard baseline.member("pending") == nil, let devices = baseline.member("devices")?.arrayValue,
              devices.count == 1, devices[0].member("key")?.stringValue == inherited.hex,
              let binding = devices[0].member("pairing")?.member("association"),
              binding.member("mainPhone")?.stringValue == first.hex,
              binding.member("mainPairing")?.integerValue == retry.number("pairing")
        else { throw File.Unknown() }
        func replacement(_ bytes: Data?, for operation: AssistantOperation) throws -> (matches: Bool, detail: String) {
            guard let bytes, case .enroll(let device) = operation.action else { return (false, "offer=false") }
            _ = try AssistantLink.storedPairings(Array(bytes))
            let document = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: File.limit)
            let pending = document.member("pending")?.member("digest")?.member("association")
            let preserved = document.member("devices")?.arrayValue == devices
            let phoneMatches = pending?.member("mainPhone")?.stringValue == peer.key.hex
            let pairingMatches = pending?.member("mainPairing")?.integerValue == peer.pairingGeneration
            let deviceMatches = pending?.member("device")?.stringValue == device.hex
            let detail = preserved ? "devicesPreserved=true" : changes(bytes)
            return (preserved && phoneMatches && pairingMatches && deviceMatches,
                    "\(detail) pendingBound=\(pending != nil) phoneMatches=\(phoneMatches) " +
                    "pairingMatches=\(pairingMatches) deviceMatches=\(deviceMatches)")
        }
        phase = "ambiguous commit recovery"
        _ = try await submit(lost, .ambiguous, from: 1, requestID: attempt.requestID, expected: nil)
        let committed = try File.read(pairings)
        phase = "second phone commit replay"
        let recovered = try await submit(lost, from: 1, requestID: retry.requestID, replayOnly: true, expected: .applied)
        let success = try result(recovered, on: 1)
        log.check("ME15 lost commit recovers only the public result", committed != before && (try? File.read(pairings)) == committed)
        let originalOffers = await grants()
        let recoveredOffers = await grants(1)
        phase = "recovered pairing document"
        let recovery = try replacement(committed, for: lost)
        log.check("ME15a only the second pairing has a pending offer and neither phone receives it",
                  recovery.matches && originalOffers == firstOffers && recoveredOffers.isEmpty,
                  "\(recovery.detail) firstUnchanged=\(originalOffers == firstOffers) secondEmpty=\(recoveredOffers.isEmpty)")
        phase = "owner withdrawal"
        let withdrawn = try next("withdraw", 9)
        let item = try await submit(withdrawn, .withdraw, from: 1, expected: .applied)
        let resultOnly = try result(item, on: 1)
        let receipt = try resultOnly.reply(to: item)
        let refused = try? AssistantEnrollment.offer(in: receipt, for: item, result: resultOnly, main: computer,
                                                    pairing: item.number("pairing") ?? 0, now: world.clock.now())
        let offers = await grants()
        let withdrawnOffers = await grants(1)
        log.check("ME16 withdrawn owner blocks the handoff and a public receipt alone cannot pair", refused == nil && offers.count == 1)
        phase = "withdrawn pairing document"
        let withdrawal = try replacement(File.read(pairings), for: withdrawn)
        log.check("ME16a withdrawal preserves the first link and withholds the replacement offer",
                  withdrawal.matches && withdrawnOffers.isEmpty, "\(withdrawal.detail) secondEmpty=\(withdrawnOffers.isEmpty)")
        phase = "route loss and recovery"
        let disconnected = try next("disconnect", 10)
        _ = try await submit(disconnected, .disconnect, from: 1, expected: nil)
        let issued = try File.read(pairings)
        phase = "route loss reconnect"
        try await reconnect()
        phase = "second phone route replay"
        _ = try await submit(disconnected, from: 1, replayOnly: true, expected: .applied)
        let after = await grants()
        let reconnectedOffers = await grants(1)
        log.check("ME17 lost route after commit cannot publish on the new connection",
                  issued != nil && (try? File.read(pairings)) == issued && after.count == 1)
        phase = "disconnected pairing document"
        let routeLoss = try replacement(issued, for: disconnected)
        log.check("ME17a the first link and the second phone's pending offer survive route loss without a grant",
                  routeLoss.matches && reconnectedOffers.isEmpty, "\(routeLoss.detail) secondEmpty=\(reconnectedOffers.isEmpty)")
        phase = "second phone decision replay"
        let replayID = "duplicate-replay"
        let secondAgain = try await submit(lost, from: 1, requestID: replayID, replayOnly: true, expected: .applied)
        let repeatedSuccess = try result(secondAgain, on: 1)
        phase = "original phone refusal replay"
        let again = try await submit(lost, requestID: replayID, replayOnly: true, expected: .unavailable)
        let repeated = try result(again)
        let finalFirst = await grants()
        let finalSecond = await grants(1)
        log.check("ME17b identical operations retain separate decisions across restart",
                  repeated == refusal && repeatedSuccess == success && success.revision == directory.revision &&
                  recovered.number("pairing") != retry.number("pairing") && (try? File.read(pairings)) == issued &&
                  finalFirst == firstOffers && finalSecond.isEmpty)
        phase = "deleted target replay"
        try AssistantRegistry.withLock(.live) { doc in
            doc?.records.removeAll { $0.name == "work" }
            try doc?.directory?.advance()
        }
        _ = try await submit(next("deleted", 11), expected: .stale)
        _ = try await submit(original, expected: .applied)
        log.check("ME18 deleted target cannot be enrolled again or change its historical decision",
                  (try? File.read(pairings)) == issued)
        guard let caller = await world.device(), let pairing = service.pairedPhones()?.first(where: { $0.key == caller })
        else { throw File.Unknown() }
        phase = "unpair before replay"
        var denied = false
        beforeOpen = { [self] request, active in
            guard request.context.requestID == "revoked", request.operation == original else { throw File.Unknown() }
            return { [self] operations in
                guard service.unpair(caller) == .taken else { throw File.Unknown() }
                let value = try? await manager.enrollPhone(request, owner: active.owner, operations: operations, lifetime: active.lifetime)
                denied = value == nil && !request.context.validity.isValid
                throw File.Unknown()
            }
        }
        try await phone.simulator.request(original.request(id: "revoked", pairing: pairing.pairingGeneration))
        let finished = await transportEventually(10) { denied && self.service.requestsInFlightForTesting == 0 }
        log.check("ME19 unpairing before replay revokes the exact request and releases the save",
                  finished && HostQuit.shared.savesOpenForTesting == 0 && !manager.settingsWriter.gate.isHeld)
        phase = "remaining phone wipe"
        beforeOpen = nil
        PhoneChannelSelftest.detachEnrollment(self)
        promptAtOnce()
        await attach()
        guard await transportEventually(10, { await self.service.relayStatus()?.relays.first?.caughtUp == true })
        else { throw File.Unknown() }
        try await wipeInquiry()
    }

    private func wipeInquiry() async throws {
        let peer = world.phones[1]
        guard let device = await world.device(1) else { throw File.Unknown() }
        await peer.simulator.openSession()
        guard await transportEventually(10, {
            await peer.simulator.snapshot().reconciled && self.service.isConnected(device)
        }) else { throw File.Unknown() }
        let ask = try AssistantDiscovery.directoryRequest(id: "before-wipe")
        let store = world.store
        store.holdInquiry = true
        defer { store.holdInquiry = false; store.release() }
        try await peer.simulator.request(ask)
        guard await transportEventually(10, { store.inquiry?.requestID == ask.requestID }),
              let context = store.inquiry, let original = await manager.phoneState(ask, context: context)
        else { throw File.Unknown() }
        let owner = try DirectoryObservations.Owner(manager)
        let origin = service
        let wiped = origin.wipe() == .taken
        let answer = await manager.phoneDirectoryState(original, for: ask, service: origin, context: context, owner: owner,
            operations: operations, lifetime: PhoneRequestValidity()) { link, request, candidate in
            link === origin && request.encoded() == ask.encoded() && store.inquiry?.validity === candidate.validity
        }
        log.check("ME20 a wipe invalidates an outstanding directory read even for the remaining paired phone",
                  wiped && !context.validity.isValid && origin.snapshot().wipeGeneration > context.wipeGeneration &&
                  answer.encoded() == original.encoded())
    }
}
