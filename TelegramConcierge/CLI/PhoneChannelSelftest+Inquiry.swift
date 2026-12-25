import BrigliaLink
import Foundation
import NIOPosix

// Keep the real phoneState callback suspended while inspecting the proof.
// Every positive case comes through the service's own relay pump.
@MainActor
private struct InquiryLab {
    typealias Failure = PhonePrivateFile.Unknown
    let world: ChannelWorld
    var log: TransportLog { world.log }
    var store: ChannelCarrierStore { world.store }
    var service: PhoneLinkService { world.service }
    var phone: TransportPhone { world.phones[0] }

    func hold(_ message: ControlMessage) async throws -> PhoneRequestContext {
        let before = store.inquiry?.validity
        store.holdInquiry = true
        try await phone.simulator.request(message)
        guard await transportEventually(10, {
            store.inquiry?.requestID == message.requestID && store.inquiry?.validity !== before
        }), let context = store.inquiry else { throw Failure() }
        return context
    }

    func begin(_ message: ControlMessage) async throws -> (PhoneRequestContext, PhoneInquiry) {
        let context = try await hold(message)
        guard let proof = service.registeredInquiry(message, context: context, carriers: store),
              proof.lifetime.isValid else { throw Failure() }
        return (context, proof)
    }

    func finish() async throws {
        store.holdInquiry = false
        store.release()
        guard await transportEventually(10, {
            service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0
        }) else { throw Failure() }
    }

    func current(_ proof: PhoneInquiry, _ message: ControlMessage, _ context: PhoneRequestContext) -> Bool {
        proof.isCurrent(in: service, for: message, context: context, carriers: store)
    }

    func answers() async throws {
        let legacy = try ControlMessage(content: #"{"t":"state_get","id":"legacy","sections":["assistants"]}"#)
        let push = try AssistantDiscovery.pushRouteRequest(id: "push")
        let wrong = try ControlMessage(content: #"{"t":"state_get","id":"wrong","sections":["providers"],"caps":["computer_v1"]}"#)
        let directory = try AssistantDiscovery.directoryRequest(id: "directory")
        let both = try ControlMessage(content: #"{"t":"state_get","id":"both","sections":["assistants"],"caps":["push_route_v1","computer_v1"]}"#)
        defer { store.stateReply = nil }
        let saves = HostQuit.shared.savesOpenForTesting
        let loads = world.keys.counts.loads
        for request in [legacy, push, wrong, directory, both] {
            guard let id = request.requestID else { throw Failure() }
            let original = try ControlMessage(content: #"{"t":"state","id":"\#(id)","v":1,"sections":{"assistants":{"lines":["unchanged"]}}}"#)
            var expected = original
            if request == push || request == both {
                expected = try AssistantDiscovery.addingPushRoute(to: original, for: request)
            }
            store.stateReply = { _ in original }
            let context = try await hold(request)
            let proof = service.registeredInquiry(request, context: context, carriers: store)
            let eligible = request == directory || request == both
            log.check("IQ1-\(id) registration follows the requested section and opt-in",
                      (proof != nil) == eligible && !service.upgradeWorkBusy &&
                      HostQuit.shared.savesOpenForTesting == saves && world.keys.counts.loads == loads)
            try await finish()
            let answered = await transportEventually(10) {
                phone.reports.reports.contains {
                    guard case .notice(let bytes) = $0 else { return false }
                    return LinkText.same(bytes, expected.encoded())
                }
            }
            log.check("IQ2-\(id) exact original state and existing push decoration after cleanup",
                      answered && proof?.lifetime.isValid != true && context.validity.isValid &&
                      service.registeredInquiry(request, context: context, carriers: store) == nil &&
                      world.receiptState(id) == nil && !service.upgradeRequestsBusy)
        }
    }

    func identity() async throws {
        let message = try ControlMessage(content: #"{"t":"state_get","id":"same","sections":["providers"],"caps":["picker_v2"],"provider":"openai","server":"one"}"#)
        let (first, a) = try await begin(message)
        let (second, b) = try await begin(message)
        log.check("IQ3 identical concurrent inquiries retain independent registrations",
                  first == second && first.validity !== second.validity && a !== b && a.lifetime !== b.lifetime &&
                  current(a, message, first) && current(b, message, second) &&
                  !current(a, message, second) && !current(b, message, first) && service.liveRequestsForTesting == 2)

        func copy(_ validity: PhoneRequestValidity, key: LinkPublicKey? = nil, id: String? = nil,
                  pairing: Int64? = nil, wipe: Int64? = nil) -> PhoneRequestContext {
            PhoneRequestContext(device: key ?? first.device, requestID: id ?? first.requestID,
                                pairingGeneration: pairing ?? first.pairingGeneration,
                                wipeGeneration: wipe ?? first.wipeGeneration, validity: validity)
        }
        let copies = [copy(PhoneRequestValidity()), copy(first.validity), copy(second.validity),
                      copy(first.validity, key: a.assistant), copy(first.validity, id: "other"),
                      copy(first.validity, pairing: first.pairingGeneration + 1),
                      copy(first.validity, wipe: first.wipeGeneration + 1)]
        log.check("IQ4 constructed contexts cannot borrow a live inquiry",
                  copies[0] == first && copies.allSatisfy {
                      service.registeredInquiry(message, context: $0, carriers: store) == nil
                  })
        let other = PhoneLinkService(disk: world.disk, keys: world.keys.store, loop: world.group.next(),
                                     clock: world.clock, configuration: world.configured(), carriers: store)
        log.check("IQ5 exact service and carrier required",
                  !a.isCurrent(in: other, for: message, context: first, carriers: store) &&
                  !a.isCurrent(in: service, for: message, context: first, carriers: ChannelCarrierStore()))
        let changes = try [
            ("same", "other"), ("one", "two"), ("openai", "openrouter"),
            ("providers", "assistants"), ("picker_v2", "computer_v1")
        ].map { try ControlMessage(content: message.encoded().replacingOccurrences(of: $0.0, with: $0.1)) }
        let plain = try AssistantDiscovery.pickerRequest(id: "same")
        let directory = try AssistantDiscovery.directoryRequest(id: "same")
        let target = try AssistantIdentity(id: "default", generation: "first", key: a.assistant)
        let basis = try PickerBasis(computer: a.assistant, target: target, basis: String(repeating: "a", count: 64))
        let hosts = try PickerHostQuery(context: basis, model: "test/model").request(id: "same")
        let secret = try ControlMessage(content: #"{"t":"server_check","id":"same","address":"fixture","key":"sample"}"#)
        log.check("IQ6 changed id, query fields, opt-in and other control bodies cannot substitute",
                  (changes + [plain, directory, hosts, secret]).allSatisfy { !current(a, $0, first) } && current(a, message, first))
        first.validity.revoke()
        log.check("IQ7 revoking one callback leaves its twin live",
                  !a.lifetime.isValid && !current(a, message, first) && b.lifetime.isValid && current(b, message, second))
        try await finish()
        let (third, c) = try await begin(message)
        log.check("IQ8 nil response closes only its own proof, even with an identical later query",
                  second.validity.isValid && !b.lifetime.isValid && !current(b, message, second) &&
                  !current(c, message, second) && current(c, message, third))
        var closedInsideCallback = false
        defer { store.stateReply = nil }
        store.stateReply = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            closedInsideCallback = !c.lifetime.isValid
            return nil
        }
        try await finish()
        log.check("IQ8a cancellation revokes the proof before callback exit",
                  closedInsideCallback && third.validity.isValid && !current(c, message, third))
    }

    func transitions() async throws {
        let message = try AssistantDiscovery.directoryRequest(id: "held")
        let (one, paused) = try await begin(message)
        store.phonePairingIsAdmitted = false
        let denied = !current(paused, message, one)
        store.phonePairingIsAdmitted = true
        log.check("IQ9 an observed admission pause cannot be undone",
                  denied && !paused.lifetime.isValid && !current(paused, message, one))
        try await finish()

        let (two, detached) = try await begin(message)
        service.invalidateInquiries()
        log.check("IQ10 synchronous detach closes discovery without revoking ordinary state",
                  !detached.lifetime.isValid && two.validity.isValid && !current(detached, message, two))
        try await finish()

        let (held, intake) = try await begin(message)
        store.phoneIntakeIsOpen = false
        service.tickForTesting()
        store.phoneIntakeIsOpen = true
        log.check("IQ10a intake closed during suspension stays closed for that inquiry",
                  !intake.lifetime.isValid && !current(intake, message, held))
        try await finish()

        let (quiet, earlier) = try await begin(message)
        world.clock.advance(seconds: AssistantLink.presenceSeconds + 1)
        let (heard, later) = try await begin(message)
        log.check("IQ10b a new live wrap after presence expiry cannot renew earlier work between ticks",
                  quiet == heard && !earlier.lifetime.isValid && !current(earlier, message, quiet) &&
                  current(later, message, heard))
        try await finish()

        let (three, session) = try await begin(message)
        await phone.simulator.openSession()
        let renewed = await transportEventually(10) {
            await phone.simulator.snapshot().reconciled && !session.lifetime.isValid
        }
        log.check("IQ11 a new session on the same relay ends the original one",
                  renewed && three.validity.isValid && !current(session, message, three))
        try await finish()

        let (four, old) = try await begin(message)
        let origin = service
        store.holdInquiry = false
        await world.restart()
        log.check("IQ12 service replacement over the same files ends a suspended inquiry",
                  !old.lifetime.isValid && !four.validity.isValid && !current(old, message, four) &&
                  !old.isCurrent(in: origin, for: message, context: four, carriers: store))
        store.release()
        guard await transportEventually(10, {
            await service.relayStatus()?.relays.first?.caughtUp == true &&
                origin.requestsInFlightForTesting == 0 && origin.liveRequestsForTesting == 0
        }) else { throw Failure() }
        await phone.simulator.openSession()
        guard await transportEventually(10, { await phone.simulator.snapshot().reconciled }) else { throw Failure() }
        let (five, replacement) = try await begin(message)
        log.check("IQ13 the replacement can prove only its own otherwise equal inquiry",
                  four == five && current(replacement, message, five) && !current(old, message, four))

        let outbox = LinkFile.outbox.rawValue
        world.disk.failNextSaveForTesting(of: outbox, .before, thenUnreadable: true)
        let outcome = service.post("recovery probe")
        let lost = !replacement.lifetime.isValid
        world.disk.setUnreadableForTesting(outbox, false)
        service.tickForTesting()
        log.check("IQ14 failed save and recovery do not revive the callback",
                  outcome == .unknown && lost && service.snapshot().pause == nil && !current(replacement, message, five))
        try await finish()
    }

    func linesReady() async -> Bool {
        await transportEventually(10) {
            guard let host = await service.relayStatus(), let peer = await phone.simulator.relayStatus() else { return false }
            return host.relays.count == 2 && peer.relays.count == 2 &&
                host.relays.allSatisfy(\.caughtUp) && peer.relays.allSatisfy(\.caughtUp)
        }
    }

    func routes() async throws {
        guard world.servers.count == 2, await linesReady() else { throw Failure() }
        let first = world.servers[0], second = world.servers[1]
        // Force the opening wrap through one line, keep the other live.
        await second.setFaults { $0.holdStored = true }
        let message = try AssistantDiscovery.pickerRequest(id: "line")
        let (context, proof) = try await begin(message)
        await second.setFaults { $0.holdStored = false }
        await second.releaseHeld()
        await first.pauseListening()
        await first.dropConnections()
        let down = await transportEventually(10) { service.snapshot().relaysUp == 1 }
        log.check("IQ15 loss of the accepting route ends discovery despite another live relay",
                  down && !proof.lifetime.isValid && service.isConnected(context.device) && context.validity.isValid)
        try await first.resumeListening()
        let reopened = await linesReady()
        log.check("IQ16 replacement of a relay line cannot restore its earlier proof",
                  reopened && !current(proof, message, context))
        try await finish()

        // Reverse the roles. Dropping only the other line must leave
        // the original inquiry live.
        await first.setFaults { $0.holdStored = true }
        let (kept, live) = try await begin(message)
        await first.setFaults { $0.holdStored = false }
        await first.releaseHeld()
        await first.pauseListening()
        await first.dropConnections()
        let otherDown = await transportEventually(10) { service.snapshot().relaysUp == 1 }
        log.check("IQ16a loss of an unrelated relay preserves the accepted route",
                  otherDown && live.lifetime.isValid && current(live, message, kept))
        try await finish()

        let (fresh, wipe) = try await begin(message)
        let wiped = service.wipe()
        log.check("IQ17 wipe revokes the outstanding callback",
                  wiped == .taken && !wipe.lifetime.isValid && !current(wipe, message, fresh))
        try await finish()
    }

    func removal() async throws {
        let request = try AssistantDiscovery.pickerRequest(id: "member")
        let (context, proof) = try await begin(request)
        guard service.unpair(context.device) == .taken, await world.pairPhone() else { throw Failure() }
        log.check("IQ18 another pairing cannot adopt a removed phone's pending inquiry",
                  !proof.lifetime.isValid && !context.validity.isValid && !current(proof, request, context))
        try await finish()
        store.holdInquiry = true
        try await world.phones[1].simulator.request(request)
        guard await transportEventually(10, { store.inquiry?.device != context.device }),
              let new = store.inquiry, let active = service.registeredInquiry(request, context: new, carriers: store)
        else { throw Failure() }
        let result = service.reset()
        log.check("IQ19 reset ends the new pairing and all of its inquiries",
                  result == .taken && !active.lifetime.isValid && !current(active, request, new))
        try await finish()
    }

    func inherited(_ owners: MembershipWorld, _ association: LinkAssociation) async throws {
        let directory = try AssistantDiscovery.directoryRequest(id: "not-main")
        let wrong = try await hold(directory)
        log.check("IQ20 directory-only requests on an inherited link confer no discovery rights",
                  service.registeredInquiry(directory, context: wrong, carriers: store) == nil)
        try await finish()
        let request = try AssistantDiscovery.pickerRequest(id: "inherited")
        let (one, first) = try await begin(request)
        let lock = try PhonePrivateFile.lock(owners.publisher.lockURL, exclusive: true)
        let cheap = first.lifetime.isValid
        let denied = !current(first, request, one)
        lock.release()
        log.check("IQ21 lightweight lifetime does no membership IO, actor check fails closed across reopening",
                  cheap && denied && !first.lifetime.isValid && !current(first, request, one))
        try await finish()
        let (two, second) = try await begin(request)
        let removed = owners.main.service.unpair(association.mainPhone)
        log.check("IQ22 main revocation wins during a held extra picker without waiting for its tick",
                  second.association == association && second.assistant == association.target.key &&
                  removed == .taken && !current(second, request, two) && !second.lifetime.isValid)
        try await finish()
    }

    func backlog() async throws {
        guard let relay = world.servers.first else { throw Failure() }
        await relay.setFaults { $0.withholdEndOfStored = true }
        service.start()
        guard await world.pairPhone() else { throw Failure() }
        let request = try AssistantDiscovery.directoryRequest(id: "backlog")
        let context = try await hold(request)
        log.check("IQ23 authenticated traffic before end of stored events has no live registration",
                  !service.isConnected(context.device) && context.validity.isValid &&
                  service.registeredInquiry(request, context: context, carriers: store) == nil)
        try await finish()
    }
}

extension PhoneChannelSelftest {
    @MainActor
    static func hostInquiry(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let endpoint = FakeBlobHost(loop: group.next())
        do {
            try await endpoint.start()
            let push = try BlobEndpoint(loopback: endpoint.base + "/")
            let world = ChannelWorld(log, group, tick: 3_600_000, adjust: { $0.pushEndpoint = push })
            do {
                guard await world.startPaired() else { throw PhonePrivateFile.Unknown() }
                let lab = InquiryLab(world: world)
                try await lab.answers()
                try await lab.identity()
                try await lab.transitions()
            } catch { log.check("IQ callback setup, identity and lifecycle", false) }
            await world.stop()
        } catch { log.check("IQ loopback push setup", false) }
        await endpoint.stop()

        let routes = ChannelWorld(log, group, tick: 3_600_000)
        await routes.startRelays(2)
        routes.service.start()
        do {
            guard await routes.pairPhone() else { throw PhonePrivateFile.Unknown() }
            try await InquiryLab(world: routes).routes()
        } catch { log.check("IQ multiple relay setup and transitions", false) }
        await routes.stop()

        let pairings = ChannelWorld(log, group, tick: 3_600_000)
        do {
            guard await pairings.startPaired() else { throw PhonePrivateFile.Unknown() }
            try await InquiryLab(world: pairings).removal()
        } catch { log.check("IQ removal and reset", false) }
        await pairings.stop()

        let owners = MembershipWorld(log, group)
        do {
            let association = try await owners.start()
            guard let offer = owners.issue(association), owners.publish(offer, association) else { throw PhonePrivateFile.Unknown() }
            _ = try await owners.redeem(offer)
            try await InquiryLab(world: owners.extra).inherited(owners, association)
        } catch { log.check("IQ inherited pairing and revocation", false) }
        await owners.stop()

        let backlog = ChannelWorld(log, group, tick: 3_600_000)
        await backlog.startRelays()
        do { try await InquiryLab(world: backlog).backlog() }
        catch { log.check("IQ backlog setup and delivery", false) }
        await backlog.stop()
    }
}
