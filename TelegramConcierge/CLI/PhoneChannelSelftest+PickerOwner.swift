import BrigliaLink
import Foundation
import NIOPosix

extension PhoneChannelSelftest {
    @MainActor static func hostPickerOwner(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        do { try await world.pickerOwners(log) }
        catch { log.check("PO pairing, dispatch and settlement setup", false) }
        await world.stop()
    }
}

private extension MembershipWorld {
    typealias Owner = PhonePickerOwner
    typealias File = PhonePrivateFile
    typealias Denied = PhonePrivateFile.Unknown

    func picker(_ input: Owner.Input, primary: Bool = false, enabled: TransportFlag = TransportFlag(),
                live: TransportFlag = TransportFlag()) throws -> Owner {
        try Owner.fixture(source: primary ? main.service : extra.service, input: input, main: publisher,
                          extra: primary ? nil : extra.configured().extraMembership,
                          generation: primary ? nil : generation, enabled: { enabled.isOn }) {
            guard live.isOn else { throw Denied() }
        }
    }

    func inquiry(_ device: LinkDevice, primary: Bool = false) throws -> Owner.Input {
        let service = primary ? main.service : extra.service
        let caller = PhoneRequestContext(device: device.key, requestID: "picker", pairingGeneration: device.pairingGeneration,
                                         wipeGeneration: service.snapshot().wipeGeneration, validity: PhoneRequestValidity())
        return .discovery(try AssistantDiscovery.pickerRequest(id: caller.requestID), caller)
    }

    func pick(_ target: AssistantIdentity, computer: LinkPublicKey, id: String = "selection") throws -> AssistantOperation {
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                   selection: PickerSelection(provider: "openai", model: "test", effort: .high))
        return try AssistantOperation(operationID: id, computer: computer, target: target, revision: nil, action: .pick(choice))
    }

    func allowed(_ owner: Owner) -> Bool {
        let service = owner.service
        return service.current() == owner.access.scope && service.pairingValid(owner.access.authority)
            && service.authorized(owner.access.scope, owner.access.authority) && (try? service.checkGrant(owner.access)) != nil
    }

    func blocked(_ owner: Owner) -> Bool {
        let service = owner.service
        return service.current() == nil && !service.pairingValid(owner.access.authority)
            && !service.authorized(owner.access.scope, owner.access.authority) && (try? service.checkGrant(owner.access)) == nil
    }

    func pickerOwners(_ log: TransportLog) async throws {
        let a = try await start()
        let fence = main.directory.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)
        try File.write(Data(), fence)
        guard let first = main.service.pairedPhones()?.first, await main.pairPhone(),
              let second = main.service.pairedPhones()?.first(where: { $0.key != first.key }),
              await extra.pairPhone(), let independent = extra.service.pairedPhones()?.first,
              let source = extra.configured().extraMembership, let key = a.target.key else { throw Denied() }
        let primary = try picker(inquiry(first, primary: true), primary: true)
        let legacy = try picker(inquiry(independent))
        let mainScope = primary.access.scope
        log.check("PO1 main uses its own active row and exact standalone pairing",
                  allowed(primary) && (try? primary.service.check(primary.access)) != nil &&
                  mainScope.target.isMain && mainScope.computer == a.computer &&
                  mainScope.target.key == a.computer && primary.access.authority == .phone(first, link: a.computer.hex,
                      epoch: PhoneLinkEpoch.none, wipe: 0, switchEpoch: nil))
        log.check("PO2 an extra-only phone needs no inheritance pin and cannot target main",
                  allowed(legacy) && legacy.access.scope.target == a.target && legacy.access.scope.computer == a.computer &&
                  !legacy.service.authorized(mainScope, legacy.access.authority) && !FileManager.default.fileExists(atPath: source.pin.path))
        guard let offer = issue(a), publish(offer, a) else { throw Denied() }
        let phone = try await redeem(offer)
        guard let device = extra.service.pairedPhones()?.first(where: { $0.association == a }) else { throw Denied() }
        let query = try AssistantDiscovery.pickerRequest(id: "discover")
        extra.store.holdInquiry = true
        try await phone.simulator.request(query)
        guard await transportEventually(10, { self.extra.store.inquiry?.requestID == query.requestID }),
              let context = extra.store.inquiry else { throw Denied() }
        let discovery = try picker(.discovery(query, context))
        let authority = UpgradeAuthority.phone(device, link: key.hex, epoch: PhoneLinkEpoch.none,
                                              wipe: context.wipeGeneration, switchEpoch: nil)
        log.check("PO3 authenticated discovery derives all local pairing fields and no write proof",
                  allowed(discovery) && discovery.access.scope == legacy.access.scope && discovery.proof == nil &&
                  discovery.access.authority == authority && discovery.access.phoneContext?.validity === context.validity)
        let wrong = try AssistantDiscovery.pickerRequest(id: "unrelated")
        let old = try ControlMessage(.stateGet, [.init("id", .string(context.requestID)),
                                                .init("sections", .array([.string("providers")]))])
        log.check("PO4 unmatched and legacy inquiries cannot enter picker discovery",
                  (try? picker(.discovery(wrong, context))) == nil && (try? picker(.discovery(old, context))) == nil)
        func hosts(_ scope: PickerService.Scope) throws -> Owner.Input {
            let basis = try PickerBasis(computer: scope.computer, target: scope.target, basis: String(repeating: "b", count: 64))
            let message = try PickerHostQuery(context: basis, model: "vendor/model").request(id: context.requestID)
            return .discovery(message, context)
        }
        log.check("PO5 host queries must address this assistant", (try? picker(hosts(legacy.access.scope))) != nil &&
                  (try? picker(hosts(mainScope))) == nil)
        let operation = try pick(a.target, computer: a.computer)
        let intent = PickerIntent(operation, authority: authority)
        let bad = UpgradeAuthority.phone(device: device.key.hex, pairing: String(repeating: "0", count: 32),
                                         generation: device.pairingGeneration, link: key.hex, wipe: context.wipeGeneration)
        log.check("PO6 matching device, generation and link with a different pairing ID is insufficient",
                  !discovery.service.pairingValid(bad) && !discovery.service.authorized(discovery.access.scope, bad))
        log.check("PO7 discovery cannot settle or confer another caller's rights",
                  (try? discovery.withHandoff(intent) { true }) == nil &&
                  !discovery.service.authorized(mainScope, authority) && !discovery.service.pairingValid(primary.access.authority) &&
                  !discovery.service.authorized(legacy.access.scope, legacy.access.authority) &&
                  !discovery.service.authorized(discovery.access.scope, .app))
        let local = extra.directory.appendingPathComponent(LinkFile.pairings.rawValue)
        let standalone = try AssistantLink.storedPairings(Array(Data(contentsOf: local)))
        log.check("PO8 the upgrade reader still finds only the standalone phone",
                  standalone.devices.map(\.key) == [independent.key] && !primary.service.pairingValid(authority) &&
                  !legacy.service.pairingValid(authority))
        extra.store.holdInquiry = false
        extra.store.release()
        guard await transportEventually(10, { self.extra.service.requestsInFlightForTesting == 0 }) else { throw Denied() }
        let proof = try await numberedPick(log, phone: phone, device: device, intent: intent)
        await extra.relaysDown()
        await main.service.stop()
        await extra.restart()
        let input = Owner.Input.settlement(intent, proof)
        let recovered = try picker(input)
        log.check("PO14 a fresh owner can settle with main offline after the transport has ended",
                  recovered.access.phoneContext == nil && recovered.proof == proof && allowed(recovered) &&
                  (try? recovered.withHandoff(intent) { true }) == true)
        let corrupt = try JSONDecoder().decode(Owner.Proof.self, from: Data(#"{"digest":"damaged"}"#.utf8))
        log.check("PO14a invalid evidence cannot be regenerated from a valid current tuple",
                  (try? picker(.settlement(intent, corrupt))) == nil)
        let changed = PickerIntent(try pick(a.target, computer: a.computer, id: "another"), authority: authority)
        log.check("PO15 a proof cannot move to another operation or tuple",
                  (try? picker(.settlement(changed, proof))) == nil &&
                  (try? recovered.withHandoff(changed) { true }) == nil &&
                  (try? picker(.settlement(PickerIntent(operation, authority: bad), proof))) == nil)
        let changedChoice = try AssistantOperation.Choice(basis: String(repeating: "b", count: 64),
            selection: PickerSelection(provider: "openai", model: "test", effort: .low))
        let altered = try AssistantOperation(operationID: operation.operationID, computer: a.computer, target: a.target,
                                             revision: nil, action: .pick(changedChoice))
        let alteredIntent = PickerIntent(altered, authority: authority)
        log.check("PO15a even the same receipt ID cannot substitute new picker contents",
                  alteredIntent.receiptID(for: altered) == intent.receiptID(for: operation) &&
                  (try? picker(.settlement(alteredIntent, proof))) == nil)
        try pickerDamage(log, input: input, recovered: recovered, local: local, source: source, device: device)
        try await pickerReplacement(log, input: input, a: a, device: device, second: second, local: local)
    }

    func numberedPick(_ log: TransportLog, phone: TransportPhone, device: LinkDevice,
                      intent: PickerIntent) async throws -> Owner.Proof {
        guard let op = intent.operation else { throw Denied() }
        let message = try op.request(id: "numbered-picker", pairing: device.pairingGeneration)
        var captured: Owner?
        var handed = 0
        var locked = false
        var rejected = false
        defer { extra.store.operationHandler = nil }
        extra.store.operationHandler = { [self] request in
            let owner = try picker(.mutation(request))
            let other = PhoneOperationRequest(service: request.service, assistant: request.assistant, context: request.context,
                                              item: request.item, association: nil, operation: request.operation)
            let edit = try AssistantOperation(operationID: "foreign", computer: op.computer, target: op.target,
                                              revision: 1, action: .edit(name: "Other", character: nil))
            let unrelated = PhoneOperationRequest(service: request.service, assistant: request.assistant, context: request.context,
                                                  item: request.item, association: request.association, operation: edit)
            rejected = (try? picker(.mutation(other))) == nil && (try? picker(.mutation(unrelated))) == nil
            try underWriterLocks(owner, intent) {
                handed += 1
                locked = ProfileFileLock.probeAnyHolder(paths.lock) == .live && ProfileFileLock.probeAnyHolder(publisher.lockURL) == .live
                    && ProfileFileLock.probeAnyHolder(main.directory.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)) == .live
            }
            captured = owner
            return try request.unavailable()
        }
        try await phone.simulator.request(message)
        guard await transportEventually(10, { self.extra.store.operations == 1 && self.extra.service.requestsInFlightForTesting == 0 }),
              let captured, let proof = captured.proof else { throw Denied() }
        log.check("PO9 one signed numbered pick with the authenticated association reached the factory",
                  captured.access.authority == intent.authority && captured.access.phoneContext?.device == device.key &&
                  handed == 1 && extra.store.legacyRequests == 0 && extra.store.providerRequests == 0)
        log.check("PO10 final handoff retains registry, replacement and membership readers", locked)
        log.check("PO11 stripped association and non-picker operation refused", rejected)
        log.check("PO12 transport authority expires when dispatch returns",
                  blocked(captured) && (try? captured.withHandoff(intent) { true }) == nil)
        let bytes = try JSONEncoder().encode(proof)
        let record = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: 128)
        log.check("PO13 durable evidence contains just one digest",
                  record.members?.count == 1 && UpgradeGeneration.hex(record.member("digest")?.stringValue ?? "", length: 64))
        return try JSONDecoder().decode(Owner.Proof.self, from: bytes)
    }

    /// Two profiles share one test process. Exercise the lock order with
    /// a private flock, without changing global selection or settings.
    func underWriterLocks(_ owner: Owner, _ intent: PickerIntent, _ body: () -> Void) throws {
        UpgradeAuthority.publication.lock()
        defer { UpgradeAuthority.publication.unlock() }
        let lock = try File.lock(extra.directory.appendingPathComponent("secrets.lock"), exclusive: true, create: true)
        defer { lock.release() }
        guard allowed(owner) else { throw Denied() }
        try owner.withHandoff(intent, body)
    }

    func pickerDamage(_ log: TransportLog, input: Owner.Input, recovered: Owner, local: URL,
                      source: PhoneExtraMembership, device: LinkDevice) throws {
        guard case .settlement(let intent, _) = input else { throw Denied() }
        func denied() -> Bool {
            blocked(recovered) && (try? picker(input)) == nil && (try? recovered.withHandoff(intent) { true }) == nil
        }
        let live = TransportFlag()
        let enabled = TransportFlag()
        let stopped = try picker(input, live: live)
        let disabled = try picker(input, enabled: enabled)
        live.turnOff()
        enabled.turnOff()
        log.check("PO16 owner loss and the saved switch each withdraw access",
                  blocked(stopped) && blocked(disabled) && (try? picker(input, enabled: enabled)) == nil)
        let fence = main.directory.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)
        for (index, url) in [publisher.lockURL, paths.lock, fence].enumerated() {
            let lock = try File.lock(url, exclusive: true)
            let contested = denied()
            lock.release()
            log.check("PO17.\(index) contention refuses without waiting or poisoning the next read", contested && allowed(recovered))
        }
        let grant = extra.directory.appendingPathComponent(PhoneGrantEpoch.url.lastPathComponent)
        try File.write(Data(String(repeating: "a", count: 32).utf8), grant)
        let afterOff = denied()
        try File.write(Data("damaged".utf8), grant)
        log.check("PO18 off then on and an unreadable grant epoch both fence staged work", afterOff && denied())
        try FileManager.default.removeItem(at: grant)
        for (index, root) in [extra.directory, main.directory].enumerated() {
            let epoch = root.appendingPathComponent(ReplacementEpoch.fileName)
            try File.write(Data("1\n".utf8), epoch)
            let replaced = denied()
            try File.write(Data("invalid".utf8), epoch)
            log.check("PO19.\(index) replacement or damaged replacement epoch fences the original pick", replaced && denied())
            try FileManager.default.removeItem(at: epoch)
        }
        guard let original = extra.keys.current else { throw Denied() }
        extra.keys.put(reserved)
        let wrongKey = denied()
        extra.keys.put(original)
        extra.keys.setUnreadable(true)
        log.check("PO20 substituted or unreadable local owner refuses", wrongKey && denied())
        extra.keys.setUnreadable(false)
        try register("00000000-0000-4000-8000-000000000003")
        log.check("PO21 reusing a profile and key cannot move a staged operation to another generation", denied())
        try register(generation)
        let pin = try Data(contentsOf: source.pin)
        try File.write(Data(repeating: 48, count: 32), source.pin)
        log.check("PO22 a different pin refuses without repair", denied() && (try? Data(contentsOf: source.pin)) != pin)
        try File.write(pin, source.pin)
        for (index, url) in [publisher.document, publisher.pairings, local, paths.registry].enumerated() {
            let saved = try Data(contentsOf: url)
            try File.write(Data("{}".utf8), url)
            let damaged = denied()
            try FileManager.default.removeItem(at: url)
            log.check("PO23.\(index) damaged or missing evidence stays unusable and absent files stay absent",
                      damaged && denied() && !FileManager.default.fileExists(atPath: url.path))
            try File.write(saved, url)
        }
        let saved = try Data(contentsOf: local)
        let later = try changedPairing(saved, device: device.key) { name, value in
            name == "paired" ? .integer(device.pairedAt + 1) : value
        }
        try File.write(later, local)
        log.check("PO24 the same delegated record with a different pairing time fails the exact tuple", denied())
        try File.write(saved, local)
        let mainData = try Data(contentsOf: publisher.pairings)
        guard let a = device.association, let parent = try AssistantLink.storedPairings(Array(mainData)).devices.first(where: {
            $0.key == a.mainPhone
        }) else { throw Denied() }
        let repaired = try changedPairing(mainData, device: parent.key) { name, value in
            name == "paired" ? .integer(parent.pairedAt + 1) : value
        }
        try File.write(repaired, publisher.pairings)
        log.check("PO25 reused main key and counter with a later pairing time cannot settle",
                  denied() && (try? picker(inquiry(device))) != nil)
        try File.write(mainData, publisher.pairings)
        for (index, directory) in [main.directory, extra.directory].enumerated() {
            guard PhoneLinkEpoch.writeFresh(directory: directory) == .written else { throw Denied() }
            log.check("PO26.\(index) reset of either link withdraws a queued pick", denied())
            try FileManager.default.removeItem(at: PhoneLinkEpoch.url(directory))
        }
        log.check("PO27 restored unchanged evidence is usable", allowed(recovered) && (try? picker(input)) != nil)
        // A restart can give the disk, and with it every folder, another
        // number. The same files in a new folder of that name stand for it.
        let files = FileManager.default
        let folder = extra.directory
        let kept = folder.appendingPathExtension("kept")
        func moveAll(_ from: URL, _ to: URL) throws {
            for name in try files.contentsOfDirectory(atPath: from.path) {
                try files.moveItem(at: from.appendingPathComponent(name), to: to.appendingPathComponent(name))
            }
        }
        try files.moveItem(at: folder, to: kept)
        try PrivateStorage.ensureDirectory(folder, mode: 0o700)
        try moveAll(kept, folder)
        let renumbered = try? picker(input)
        try moveAll(folder, kept)
        try files.removeItem(at: folder)
        try files.moveItem(at: kept, to: folder)
        log.check("PO27a a waiting choice survives another number of its folder", renumbered != nil && allowed(recovered))
    }

    /// Edit just one device in a copy of the scratch Link document.
    /// Preserve member order for the delegated association checksum.
    func changedPairing(_ data: Data, device: LinkPublicKey,
                        edit: (String, LinkJSON) -> LinkJSON) throws -> Data {
        guard let fields = try LinkJSON.parse(bytes: Array(data), maximumBytes: File.limit).members,
              let rows = fields.first(where: { $0.name == "devices" })?.value.arrayValue else { throw Denied() }
        let updated: [LinkJSON] = rows.map { row in
            guard row.member("key") == .string(device.hex), let items = row.members else { return row }
            return .object(items.map { .init($0.name, edit($0.name, $0.value)) })
        }
        let bindings = updated.compactMap { $0.member("pairing") }.filter { $0.members != nil }
        let checksum = RuntimeFS.sha256(Data(LinkJSON.array(bindings).encoded().utf8))
        let result = LinkJSON.object(fields.map { field in
            switch field.name {
            case "devices": return .init(field.name, .array(updated))
            case "bindings": return .init(field.name, .string(checksum))
            default: return field
            }
        })
        let bytes = Data(result.encoded().utf8)
        _ = try AssistantLink.storedPairings(Array(bytes))
        guard bytes != data else { throw Denied() }
        return bytes
    }

    func pickerReplacement(_ log: TransportLog, input: Owner.Input, a: LinkAssociation, device: LinkDevice,
                           second: LinkDevice, local: URL) async throws {
        guard case .settlement(let intent, _) = input else { throw Denied() }
        let old = try picker(input)
        await extra.service.stop()
        log.check("PO28 stopped service cannot hand off a decision", (try? old.withHandoff(intent) { true }) == nil)
        let saved = try Data(contentsOf: local)
        let alternate = try changedPairing(saved, device: device.key) { name, value in
            guard name == "pairing", let fields = value.members else { return value }
            return .object(fields.map { field in
                guard field.name == "association", let entries = field.value.members else { return field }
                return .init(field.name, .object(entries.map { item in
                    switch item.name {
                    case "mainPhone": return .init(item.name, .string(second.key.hex))
                    case "mainPairing": return .init(item.name, .integer(second.pairingGeneration))
                    default: return item
                    }
                }))
            })
        }
        try File.write(alternate, local)
        await extra.restart()
        let replacement = try picker(inquiry(device))
        log.check("PO29 a valid new main association with an identical public local tuple cannot inherit a pick",
                  allowed(replacement) && replacement.access.authority == intent.authority &&
                  extra.service.pairedPhones()?.first(where: { $0.key == device.key })?.association?.mainPhone == second.key &&
                  (try? picker(input)) == nil)
        await extra.service.stop()
        try File.write(saved, local)
        await extra.restart()
        let back = try picker(input)
        let prior = try [LinkFile.pairings, .outbox, .receipts].map { file -> (URL, Data?) in
            let url = extra.directory.appendingPathComponent(file.rawValue)
            return (url, try File.read(url))
        }
        guard extra.service.wipe() == .taken else { throw Denied() }
        log.check("PO30 a wipe revokes the old grant while the fresh pairing is still recognized",
                  blocked(back) && (try? picker(input)) == nil && (try? picker(inquiry(device))) != nil)
        await extra.service.stop()
        // Restore the pre-wipe scratch documents for the independent
        // offline removal check. No local wipe should explain the refusal.
        for (url, data) in prior {
            if let data { try File.write(data, url) }
            else if try File.info(url) != nil { try FileManager.default.removeItem(at: url) }
        }
        await extra.restart()
        let before = try picker(input)
        await extra.service.stop()
        await main.restart()
        guard main.service.unpair(a.mainPhone) == .taken else { throw Denied() }
        log.check("PO31 main removal wins even with an unchanged offline extra record",
                  blocked(before) && (try? Data(contentsOf: local)) == saved)
        await extra.restart()
        log.check("PO32 a revoked pick stays refused on restart and the independent phone stays paired",
                  (try? picker(input)) == nil && extra.service.pairedPhones()?.count == 1 &&
                  extra.service.pairedPhones()?.first?.association == nil)
    }
}
