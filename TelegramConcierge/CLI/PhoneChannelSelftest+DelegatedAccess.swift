import BrigliaLink
import Foundation
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Keep the transport probe separate so a lost pair_ok cannot hide the
/// checks on the two kinds of retained permission.
extension PhoneChannelSelftest {
    @MainActor
    static func hostDelegatedAccess(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        do {
            try await world.checkRetainedAccess(log)
        } catch { log.check("DA retained access setup and transitions", false) }
        await world.stop()

        let transport = MembershipWorld(log, group)
        do {
            try await transport.checkInheritedPick(log)
        } catch { log.check("DA inherited enrollment and numbered dispatch", false) }
        await transport.stop()
    }
}

private extension MembershipWorld {
    func checkInheritedPick(_ log: TransportLog) async throws {
        let association = try await start()
        guard let offer = issue(association), publish(offer, association),
              let assistant = association.target.key else { throw PhonePrivateFile.Unknown() }
        let phone = try await redeem(offer)
        let service = extra.service
        let store = extra.store
        guard let device = service.pairedPhones()?.first, device.association == association else {
            throw PhonePrivateFile.Unknown()
        }
        let wipe = service.snapshot().wipeGeneration
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                   selection: PickerSelection(provider: "openai", model: "test", effort: .low))
        let pick = try AssistantOperation(operationID: "extra-pick", computer: association.computer,
                                          target: association.target, revision: nil, action: .pick(choice))
        let id = "extra-item"
        let message = try pick.request(id: id, pairing: device.pairingGeneration)
        var dispatched = false
        var validity: PhoneRequestValidity?
        defer { store.operationHandler = nil }
        store.operationHandler = { [extra] request in
            let context = request.context
            validity = context.validity
            dispatched = request.service === service && request.assistant == assistant && request.operation == pick &&
                request.association == association && context.device == association.device && context.requestID == id &&
                context.pairingGeneration == device.pairingGeneration && context.wipeGeneration == wipe &&
                request.item.device == device.key.hex && request.item.generation == wipe && request.item.number == 1 &&
                context.validity.isValid && extra.receiptState(id) == "started"
            // This carrier has no settings writer. Exercise its real refusal.
            return try request.unavailable()
        }
        try await phone.simulator.request(message)
        let answered = await transportEventually(10) {
            service.requestsInFlightForTesting == 0 && !phone.reports.shown.isEmpty && phone.reports.reports.contains {
                guard case .outcome(let item, let state, let ok, let code, _) = $0 else { return false }
                return item == id && state == "result" && ok == false && code == "unavailable"
            }
        }
        log.check("DA1 the numbered pick reaches the typed carrier under live authority",
                  dispatched && store.operations == 1 && validity?.isValid == false && service.liveRequestsForTesting == 0)
        guard answered, let entry = phone.reports.shown.first,
              let duplicate = extra.handMade(.control(message), number: 1, id: id),
              let set = service.currentSetForTesting() else { throw PhonePrivateFile.Unknown() }
        let reply = try AssistantOperationResult(reply: ControlMessage(content: entry.text), for: message,
                                                 assistant: assistant, pairing: device.pairingGeneration)
        service.deliverForTesting(.wrap(duplicate, relay: 0, live: true), from: set)
        log.check("DA2 one correlated relay reply and no second dispatch on replay",
                  reply.code == .unavailable && entry.number == 1 && phone.reports.shown.count == 1 &&
                  extra.acceptedInFile() == 1 && service.pairedPhones()?.first?.counter == 1 &&
                  service.requestsInFlightForTesting == 0 && store.operations == 1 &&
                  store.providerRequests == 0 && store.legacyRequests == 0)
    }

    func checkRetainedAccess(_ log: TransportLog) async throws {
        let a = try await start()
        guard await main.pairPhone(), let other = main.service.pairedPhones()?.first(where: { $0.key != a.mainPhone }),
              let source = extra.configured().extraMembership, let key = a.target.key else { throw PhonePrivateFile.Unknown() }
        await extra.relaysDown()
        // Replace a pending offer across an owner reset, before any device
        // is paired. Both bindings come from the extra's membership view.
        guard issue(a) != nil else { throw PhonePrivateFile.Unknown() }
        let earlier = try source.view(key: key).binding
        guard PhoneLinkEpoch.writeFresh(directory: extra.directory) == .written,
              let offer = issue(a), publish(offer, a) else { throw PhonePrivateFile.Unknown() }
        try submit(offer, signer: reserved)
        guard let device = extra.service.pairedPhones()?.first, device.association == a,
              let owner = extra.keys.current, let computer = main.keys.current else { throw PhonePrivateFile.Unknown() }
        let wipe = extra.service.snapshot().wipeGeneration
        let binding = try source.view(key: key).binding
        let local = extra.directory.appendingPathComponent(LinkFile.pairings.rawValue)
        let saved = try Data(contentsOf: local)
        let legacy = try AssistantLink.storedPairings(Array(saved))
        let primary = try AssistantLink.storedPairings(Array(Data(contentsOf: publisher.pairings)))
        log.check("DA3 standalone reads still exclude inherited devices and retain main phones",
                  legacy.wipe == wipe && legacy.devices.isEmpty && Set(primary.devices.map(\.key)) == [a.mainPhone, other.key])

        func permissions(_ epoch: Int64, _ pin: Data) -> [PhonePermission] {
            [true, false].map { source.permission(for: device, key: key, wipe: epoch, binding: pin, request: $0) }
        }
        let retained = permissions(wipe, binding)
        let saves = extra.disk.activity.saves
        for (index, permission) in retained.enumerated() {
            var commits = 0
            var locked = false
            let allowed = permission.handoff {
                commits += 1
                locked = ProfileFileLock.probeAnyHolder(self.paths.lock) == .live && ProfileFileLock.probeAnyHolder(self.publisher.lockURL) == .live
            }
            log.check("DA4.\(index) one commit with registry and membership locked", allowed && commits == 1 && locked)
        }
        let concurrent = await withTaskGroup(of: Bool.self) { group in
            for permission in retained { group.addTask { permission.allows() } }
            var allowed = 0
            for await result in group where result { allowed += 1 }
            return allowed
        }
        log.check("DA5 concurrent readers preserve the committed file and release both locks",
                  concurrent == 2 && extra.disk.activity.saves == saves && extra.fileBytes(LinkFile.pairings.rawValue) == saved &&
                  ProfileFileLock.probeAnyHolder(paths.lock) == .dead && ProfileFileLock.probeAnyHolder(publisher.lockURL) == .dead)

        let alternate = try LinkAssociation(computer: a.computer, mainPhone: other.key, mainPairing: other.pairingGeneration,
                                            target: a.target, device: a.device)
        try withExtendedLifetime(source.view(key: key)) { held in
            func matches(_ assistant: LinkPublicKey, _ association: LinkAssociation, _ phone: LinkPublicKey, _ pairing: Int64) -> Bool {
                AssistantLink.matchesDelegatedPairing(Array(saved), authority: held.authority, assistant: assistant,
                                                      association: association, device: phone, pairing: pairing, wipe: wipe)
            }
            let generation = device.pairingGeneration
            log.check("DA6 only the retained device, local assistant and pairing generation match",
                      matches(key, a, device.key, generation) && !matches(key, a, other.key, generation) &&
                      !matches(a.computer, a, device.key, generation) && !matches(key, a, device.key, generation + 1))
            log.check("DA7 another active main pairing cannot substitute its association",
                      held.authority.allows(alternate) && !matches(key, alternate, device.key, generation))
        }

        func denied(_ permissions: [PhonePermission]) -> Bool {
            var commits = 0
            let results = permissions.map { $0.handoff { commits += 1 } }
            return !results.contains(true) && commits == 0
        }
        log.check("DA8 an old owner binding cannot use the new pairing", earlier != binding && denied(permissions(wipe, earlier)))
        let writer = try PhonePrivateFile.lock(publisher.lockURL, exclusive: true)
        let blocked = denied(retained)
        // One request that arrives during the write.
        let request = PhoneRequestValidity(permission: retained[0])
        let kept = !request.isValid && !request.isRevoked && !request.isDenied
        // An AI choice ends with its callback too.
        let callback = PhoneRequestValidity()
        let choice = PhoneRequestValidity(callback, with: request)
        let choiceKept = !choice.isValid && !choice.isRevoked && !choice.isDenied
        let fd = writer.fd
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { _ = flock(fd, LOCK_UN) }
        let settled = await request.settled()
        writer.release()
        log.check("DA9 a membership writer excludes both handoffs", blocked && retained.allSatisfy { $0.allows() })
        log.check("DA9a a writer is waited out and never ends the authority of a request", kept && settled && request.isValid)
        let choiceGoes = choice.isValid
        callback.revoke()
        log.check("DA9b nor that of an AI choice, which ends with its callback",
                  choiceKept && choiceGoes && !choice.isValid && choice.isDenied && request.isValid)
        extra.keys.put(reserved)
        log.check("DA10 a different extra owner cannot inherit the retained permission", denied(retained))
        extra.keys.put(owner)
        extra.keys.setUnreadable(true)
        log.check("DA10a an unreadable local owner cannot authorize a handoff", denied(retained))
        extra.keys.setUnreadable(false)
        main.keys.put(reserved)
        log.check("DA11 a stale computer projection blocks both handoffs", denied(retained))
        main.keys.put(computer)
        try register("00000000-0000-4000-8000-000000000003")
        log.check("DA12 a new generation of the same assistant is a different target", denied(retained))
        try register(generation)
        try PhonePrivateFile.write(earlier, source.pin)
        log.check("DA13 a replaced pin is never repaired by a reader", denied(retained) && (try? Data(contentsOf: source.pin)) == earlier)
        try PhonePrivateFile.write(binding, source.pin)
        try PhonePrivateFile.write(Data("{}".utf8), local)
        log.check("DA14 damaged local pairings deny both handoffs without recovery",
                  denied(retained) && extra.fileBytes(LinkFile.pairings.rawValue) == Data("{}".utf8))
        try FileManager.default.removeItem(at: local)
        log.check("DA14a missing pairings deny both handoffs without recreating the file",
                  denied(retained) && !FileManager.default.fileExists(atPath: local.path))
        let alias = extra.directory.appendingPathComponent("saved-pairings")
        try PhonePrivateFile.write(saved, alias)
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: alias)
        log.check("DA15 even matching bytes behind a symlink are unreadable", denied(retained))
        try FileManager.default.removeItem(at: local)
        try PhonePrivateFile.write(saved, local)
        guard retained.allSatisfy({ $0.allows() }), extra.service.wipe() == .taken else { throw PhonePrivateFile.Unknown() }
        let current = extra.service.snapshot().wipeGeneration
        let fresh = permissions(current, binding)
        log.check("DA16 a committed wipe fences the original tickets",
                  current > wipe && denied(retained) && fresh.allSatisfy { $0.allows() })
        await extra.service.stop()
        let offline = try Data(contentsOf: local)
        guard main.service.unpair(a.mainPhone) == .taken else { throw PhonePrivateFile.Unknown() }
        let matches = try withExtendedLifetime(source.view(key: key)) { revoked in
            AssistantLink.matchesDelegatedPairing(Array(offline), authority: revoked.authority, assistant: key,
                                                  association: a, device: device.key, pairing: device.pairingGeneration, wipe: current)
        }
        log.check("DA17 main revocation wins while the extra still has its exact offline pairing",
                  !matches && denied(fresh) && extra.fileBytes(LinkFile.pairings.rawValue) == offline)
        let removed = PhoneRequestValidity(permission: fresh[0])
        let allowed = await removed.settled()
        log.check("DA17a a request of a removed phone ends for good", !allowed && removed.isRevoked)
        await extra.restart()
        log.check("DA18 the revoked phone stays out on restart",
                  extra.service.pairedPhones()?.isEmpty == true && extra.service.snapshot().unpaired == 1 &&
                  extra.service.post("blocked", only: a.device) == .refused(.link(.unknownDevice)))
    }
}
