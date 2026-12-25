import BrigliaLink
import Foundation
import NIOPosix
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension PhoneChannelSelftest {
    @MainActor static func hostPickerAdmission(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        let saves = HostQuit.shared.savesOpenForTesting
        var phase: StaticString = "pairing"
        do {
            // start() adds a second relay to main.
            await world.main.startRelays()
            let association = try await world.start()
            let lab = PickerAdmissionLab(world: world, association: association)
            phase = "main callbacks"
            try await lab.mainRequests(phase: &phase)
            phase = "routes"
            try await lab.routes()
            phase = "transitions"
            try await lab.transitions()
            phase = "extra callbacks"
            try await lab.extraRequests(phase: &phase)
            phase = "disconnect"
            try await lab.disconnect()
            log.check("PA32 all callback saves and work released", HostQuit.shared.savesOpenForTesting == saves &&
                      !world.main.service.upgradeWorkBusy && !world.extra.service.upgradeWorkBusy)
        } catch { log.check("PA callback scenarios completed", false, phase.description) }
        for channel in [world.main, world.extra] {
            channel.store.operationHandler = nil
            channel.store.release()
        }
        await world.stop()
    }
}

/// Hold the carrier itself. Nothing here can install a registration.
@MainActor
private struct PickerAdmissionLab {
    typealias Failure = PhonePrivateFile.Unknown
    typealias Request = PhoneOperationRequest
    let world: MembershipWorld
    let association: LinkAssociation
    var main: ChannelWorld { world.main }
    var extra: ChannelWorld { world.extra }
    var log: TransportLog { main.log }

    // Darwin can shorten a physical path back to a symlink. Resolve only
    // the parent of the isolated child, leaving every fixture component
    // for the store's no-follow walk, including both service directories.
    private func activationRoots() throws -> (main: URL, extra: URL) {
        let scratch = main.directory.deletingLastPathComponent()
        let child = scratch.deletingLastPathComponent()
        let env = ProcessInfo.processInfo.environment
        guard child.lastPathComponent.hasPrefix(PhoneChannelSelftest.rootPrefix),
              scratch.lastPathComponent == "tmp", env["TMPDIR"] == scratch.path + "/",
              env["HOME"] == child.appendingPathComponent("home").path,
              let path = realpath(child.deletingLastPathComponent().path, nil) else { throw Failure() }
        defer { free(path) }
        guard let base = String(validatingCString: path), base.hasPrefix("/") else { throw Failure() }
        let physical = URL(fileURLWithPath: base, isDirectory: true)
            .appendingPathComponent(child.lastPathComponent, isDirectory: true)
            .appendingPathComponent("tmp", isDirectory: true)

        func checked(_ channel: ChannelWorld, excluding other: ChannelWorld) throws -> URL {
            let directory = channel.directory
            guard directory.deletingLastPathComponent().path.utf8.elementsEqual(scratch.path.utf8),
                  directory.lastPathComponent.hasPrefix(PhoneChannelSelftest.rootPrefix) else { throw Failure() }
            let url = physical.appendingPathComponent(directory.lastPathComponent, isDirectory: true)
            let opened = try PhoneOperationStore.openRoot(url)
            let identity = try PhoneOperationStore.identity(opened.descriptor)
            // Both the original channel and its current service must still
            // name this directory. The other service must never match.
            guard try PhonePickerAuthority.directoryID(directory) == identity,
                  try PhonePickerAuthority.directoryID(channel.service.dataDirectory) == identity,
                  try PhonePickerAuthority.directoryID(other.service.dataDirectory) != identity,
                  opened.stillNamed() else { throw Failure() }
            return url
        }
        return (try checked(main, excluding: extra), try checked(extra, excluding: main))
    }

    func pick(_ target: AssistantIdentity, id: String = "selection",
              effort: PickerEffort = .high, computer: LinkPublicKey? = nil) throws -> AssistantOperation {
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
            selection: PickerSelection(provider: "openai", model: "test-model", effort: effort))
        return try AssistantOperation(operationID: id, computer: computer ?? association.computer,
                                      target: target, revision: nil, action: .pick(choice))
    }

    func hold(_ channel: ChannelWorld, _ id: String, phone: Int = 0,
              operation: AssistantOperation? = nil) async throws -> Request {
        let target = try AssistantIdentity(id: "default", generation: "00000000-0000-4000-8000-000000000001",
                                           key: association.computer)
        let op = try operation ?? pick(channel === main ? target : association.target)
        guard let key = await channel.device(phone),
              let peer = channel.service.pairedPhones()?.first(where: { $0.key == key }) else { throw Failure() }
        var held: Request?
        let store = channel.store
        store.operationHandler = { request in
            held = request
            await store.holdOperation()
            return try request.unavailable()
        }
        defer { store.operationHandler = nil }
        try await channel.phones[phone].simulator.request(op.request(id: id, pairing: peer.pairingGeneration))
        guard await transportEventually(10, { held != nil }), let held, held.context.requestID == id,
              held.operation == op, held.context.device == key else { throw Failure() }
        return held
    }

    func finish(_ channel: ChannelWorld, source: PhoneLinkService? = nil) async throws {
        let service = source ?? channel.service
        channel.store.release()
        guard await transportEventually(10, {
            service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0
        }) else { throw Failure() }
    }

    func registration(_ request: Request) -> PhonePickerRegistration? {
        let channel = request.service === main.service ? main : extra
        return channel.service.registeredPicker(request, carriers: channel.store)
    }

    func owner(_ request: Request) throws -> PhonePickerOwner {
        let primary = request.service === main.service
        return try .fixture(source: primary ? main.service : extra.service, input: .mutation(request),
                            main: world.publisher, extra: primary ? nil : extra.configured().extraMembership,
                            generation: primary ? nil : world.generation)
    }

    func replacement(_ r: Request, service: PhoneLinkService? = nil, assistant: LinkPublicKey? = nil,
                     context: PhoneRequestContext? = nil, item: ReceiptKey? = nil,
                     operation: AssistantOperation? = nil) -> Request {
        Request(service: service ?? r.service, assistant: assistant ?? r.assistant,
                context: context ?? r.context, item: item ?? r.item,
                association: r.association, operation: operation ?? r.operation)
    }

    func refused(_ request: Request) -> Bool {
        registration(request) == nil && (try? owner(request)) == nil
    }

    func mainRequests(phase: inout StaticString) async throws {
        let saves = HostQuit.shared.savesOpenForTesting
        let first = try await hold(main, "numbered")
        let context = first.context
        guard let proof = registration(first) else { throw Failure() }
        let admitted = try owner(first)
        let intent = PickerIntent(first.operation, authority: admitted.access.authority)
        log.check("PA01 main callback owns one started item and its save",
                  proof.lifetime.isValid && context.validity.isValid && first.item.number == 1 &&
                  main.receiptState(context.requestID) == "started" && main.service.upgradeWorkBusy &&
                  HostQuit.shared.savesOpenForTesting == saves + 1 && admitted.proof != nil &&
                  (try? admitted.withHandoff(intent) { true }) == true)
        log.check("PA01a pending numbered receipt still prevents a wipe",
                  main.service.wipe() == .refused(.link(.busy)) && registration(first) === proof)

        func copy(_ validity: PhoneRequestValidity, id: String? = nil, device: LinkPublicKey? = nil,
                  pairing: Int64? = nil, wipe: Int64? = nil) -> Request {
            replacement(first, context: PhoneRequestContext(device: device ?? context.device,
                requestID: id ?? context.requestID, pairingGeneration: pairing ?? context.pairingGeneration,
                wipeGeneration: wipe ?? context.wipeGeneration, validity: validity))
        }
        let borrowed = copy(context.validity)
        log.check("PA02 equal context with original validity cannot borrow the callback",
                  borrowed.context == context && refused(borrowed) && refused(copy(PhoneRequestValidity())))
        log.check("PA03 signer, pairing, wipe and transport ID are fixed",
                  refused(copy(context.validity, device: association.device)) &&
                  refused(copy(context.validity, pairing: context.pairingGeneration + 1)) &&
                  refused(copy(context.validity, wipe: context.wipeGeneration + 1)) &&
                  refused(copy(context.validity, id: "another")))
        log.check("PA04 service, assistant and carrier must agree",
                  refused(replacement(first, service: extra.service)) &&
                  refused(replacement(first, assistant: association.device)) &&
                  main.service.registeredPicker(first, carriers: extra.store) == nil)
        let changed = try pick(first.operation.target, effort: .low)
        let renamed = try pick(first.operation.target, id: "other")
        let edit = try AssistantOperation(operationID: first.operation.operationID, computer: association.computer,
            target: first.operation.target, revision: 1, action: .edit(name: "Other", character: nil))
        log.check("PA05 same logical ID with a changed body, another ID and a non-picker are refused",
                  refused(replacement(first, operation: changed)) && refused(replacement(first, operation: renamed)) &&
                  refused(replacement(first, operation: edit)) && registration(first) === proof)

        let other = try await hold(main, "twin")
        guard let twin = registration(other) else { throw Failure() }
        log.check("PA06 concurrent identical operations cannot exchange numbered receipts",
                  first.item != other.item && twin !== proof && refused(replacement(first, item: other.item)) &&
                  refused(replacement(first, context: other.context)) && registration(first) === proof &&
                  registration(other) === twin)
        let foreign = PhonePickerWriterLab(log, world)
        let writer = foreign.writer
        guard let token = writer.gate.acquireIfIdle() else { throw Failure() }
        log.check("PA07 holding a foreign settings gate confers no writer rights",
                  (try? admitted.require(first, writer: writer)) == nil &&
                  (try? admitted.requireWriter(writer, barrier: true)) == nil)
        writer.gate.release(token)

        phase = "main activation roots"
        let root = try activationRoots().main
        phase = "machine directories"
        let machine = root.appendingPathComponent("machine")
        try PrivateStorage.ensureDirectory(machine)
        try PrivateStorage.ensureDirectory(machine.appendingPathComponent("upgrade"))
        phase = "main activation fixture"
        let activation = try PhoneOperationActivation.fixture(root: root, configuration: root, local: root,
            computer: first.operation.computer, context: context, checkpoint: { _ in }, owner: {})
        phase = "main activation prepare"
        // As in the writer's test: a link in this process may be saving a
        // pairing. A first preparation is then refused, and asked for again.
        guard await transportEventually(10, { (try? await activation.prepare()) != nil }) else { throw Failure() }
        phase = "main activation reopen"
        let operations = try await activation.reopen(first.operation)
        phase = "main activation ticket"
        guard let ticket = operations.store.activation else { throw Failure() }
        let key = PhoneEnrollmentKey(caller: context.device, pairing: context.pairingGeneration,
            computer: first.operation.computer, operationID: first.operation.operationID,
            contents: Data(first.operation.json.encoded().utf8))
        log.check("PA08 same operation on a second item cannot reuse the first activation",
                  (try? ticket.require(key, context)) != nil && (try? ticket.require(key, other.context)) == nil)
        phase = "main callback completion"
        other.context.validity.revoke()
        log.check("PA09 revoking one of two callbacks leaves its sibling valid",
                  !twin.lifetime.isValid && refused(other) && registration(first) === proof)
        try await finish(main)
        let reopened = try? await activation.reopen(first.operation)
        log.check("PA10 return ends access, handoff and activation, and balances both saves",
                  !proof.lifetime.isValid && !context.validity.isValid && refused(first) && reopened == nil &&
                  (try? admitted.withHandoff(intent) { true }) == nil &&
                  HostQuit.shared.savesOpenForTesting == saves)

        let fresh = try await hold(main, "fresh")
        log.check("PA11 later callback for the same operation has its own authority",
                  registration(fresh) != nil && refused(first) && (try? ticket.require(key, fresh.context)) == nil)
        try await finish(main)
        let nonPicker = try await hold(main, "edit", operation: edit)
        log.check("PA12 ordinary numbered edits have no picker registration",
                  nonPicker.context.validity.isValid && refused(nonPicker))
        try await finish(main)
        let message = try ControlMessage(.command, [.init("id", .string("legacy")), .init("line", .string("/status"))])
        try await main.phones[0].simulator.request(message)
        let legacy = await transportEventually(10) {
            main.store.legacyRequests == 1 && main.service.requestsInFlightForTesting == 0 &&
                main.phones[0].reports.reports.contains {
                    guard case .outcome(let id, let state, let ok, let code, _) = $0 else { return false }
                    return id == "fresh" && state == "result" && ok == false && code == "unavailable"
                }
        }
        log.check("PA13 legacy command and correlated unavailable picker answer are unchanged",
                  legacy && main.store.providerRequests == 0)
    }

    func routes() async throws {
        func ready() async -> Bool {
            await transportEventually(10) {
                guard let host = await main.service.relayStatus(),
                      let peer = await main.phones[0].simulator.relayStatus() else { return false }
                return host.relays.count == 2 && peer.relays.count == 2 &&
                    host.relays.allSatisfy(\.caughtUp) && peer.relays.allSatisfy(\.caughtUp)
            }
        }
        guard main.servers.count == 2, await ready() else { throw Failure() }
        let first = main.servers[0], second = main.servers[1]
        for index in 0...1 {
            let held = index == 0 ? second : first
            await held.setFaults { $0.holdStored = true }
            let request = try await hold(main, "route-\(index)")
            guard let active = registration(request) else { throw Failure() }
            await held.setFaults { $0.holdStored = false }
            await held.releaseHeld()
            await first.pauseListening()
            await first.dropConnections()
            guard await transportEventually(10, { main.service.snapshot().relaysUp == 1 }) else { throw Failure() }
            let kept = registration(request) === active && active.lifetime.isValid
            log.check("PA13.\(index) only loss of the accepting route ends admission",
                      main.service.isConnected(request.context.device) && kept == (index == 1))
            try await first.resumeListening()
            guard await ready() else { throw Failure() }
            log.check("PA13r.\(index) reconnect preserves the surviving registration only",
                      (registration(request) === active) == (index == 1))
            try await finish(main)
        }
    }

    func transitions() async throws {
        let detached = try await hold(main, "detach")
        guard let old = registration(detached) else { throw Failure() }
        main.service.invalidatePhoneAdmissions()
        log.check("PA14 detach ends the callback synchronously without retiring the receipt",
                  !old.lifetime.isValid && refused(detached) && main.receiptState("detach") == "started")
        try await finish(main)
        let paused = try await hold(main, "pause")
        guard let prior = registration(paused) else { throw Failure() }
        main.store.phonePairingIsAdmitted = false
        let rejected = registration(paused) == nil
        main.store.phonePairingIsAdmitted = true
        log.check("PA15 a pairing pause cannot be undone by reopening admission",
                  rejected && !prior.lifetime.isValid && refused(paused))
        try await finish(main)
        let intake = try await hold(main, "intake")
        guard let permission = registration(intake) else { throw Failure() }
        main.store.phoneIntakeIsOpen = false
        main.service.tickForTesting()
        main.store.phoneIntakeIsOpen = true
        log.check("PA16 intake closed during suspension stays closed for that item",
                  !permission.lifetime.isValid && refused(intake))
        try await finish(main)

        var cancelled = false
        main.store.operationHandler = { request in
            guard let active = registration(request) else { throw Failure() }
            withUnsafeCurrentTask { $0?.cancel() }
            cancelled = !active.lifetime.isValid && registration(request) == nil
            try Task.checkCancellation()
            return try request.unavailable()
        }
        let message = try detached.operation.request(id: "cancel", pairing: detached.context.pairingGeneration)
        try await main.phones[0].simulator.request(message)
        let drained = await transportEventually(10) {
            cancelled && main.service.requestsInFlightForTesting == 0 && !main.service.upgradeWorkBusy
        }
        main.store.operationHandler = nil
        log.check("PA17 callback cancellation invalidates before return and drains the save", drained)

        let session = try await hold(main, "session")
        guard let original = registration(session) else { throw Failure() }
        await main.phones[0].simulator.openSession()
        let renewed = await transportEventually(10) {
            await main.phones[0].simulator.snapshot().reconciled && !original.lifetime.isValid
        }
        log.check("PA18 session replacement cannot renew the accepting connection", renewed && refused(session))
        try await finish(main)
        let quiet = try await hold(main, "quiet")
        guard let earlier = registration(quiet) else { throw Failure() }
        main.clock.advance(seconds: AssistantLink.presenceSeconds + 1)
        let awake = try await hold(main, "awake")
        log.check("PA19 fresh traffic after presence expiry does not revive an earlier request",
                  !earlier.lifetime.isValid && refused(quiet) && registration(awake) != nil)
        try await finish(main)

        let pending = try await hold(main, "replace")
        guard let active = registration(pending) else { throw Failure() }
        let source = main.service
        await main.restart()
        log.check("PA20 a replacement over the same files cannot claim the old callback",
                  source !== main.service && !active.lifetime.isValid &&
                  source.registeredPicker(pending, carriers: main.store) == nil &&
                  refused(replacement(pending, service: main.service)))
        try await finish(main, source: source)
        guard await transportEventually(10, { await main.service.relayStatus()?.relays.first?.caughtUp == true })
        else { throw Failure() }
        await main.phones[0].simulator.openSession()
        guard await transportEventually(10, { await main.phones[0].simulator.snapshot().reconciled }) else { throw Failure() }
        let new = try await hold(main, "replacement")
        log.check("PA21 only a new signed request receives the replacement registration",
                  registration(new) != nil && refused(pending))
        try await finish(main)
    }

    func extraRequests(phase: inout StaticString) async throws {
        guard await extra.pairPhone() else { throw Failure() }
        let standalone = try await hold(extra, "local")
        let local = try owner(standalone)
        let intent = PickerIntent(standalone.operation, authority: local.access.authority)
        log.check("PA22 standalone extra resolves its own picker on this computer",
                  standalone.association == nil && registration(standalone) != nil &&
                  local.access.scope.target == association.target && local.access.scope.computer == association.computer &&
                  (try? local.withHandoff(intent) { true }) == true)
        phase = "extra activation roots"
        let roots = try activationRoots()
        phase = "extra activation fixture"
        let activation = try PhoneOperationActivation.fixture(root: roots.main, configuration: roots.main,
            local: roots.extra, computer: association.computer,
            context: standalone.context, checkpoint: { _ in }, owner: {})
        let provision: Void? = try? await activation.prepare()
        phase = "extra activation reopen"
        let opened = try await activation.reopen(standalone.operation)
        phase = "extra callback completion"
        log.check("PA23 extra can reopen the main installation and cannot prepare it",
                  provision == nil && opened.store.activation?.source.main == false)
        let foreign = try pick(association.target, computer: association.mainPhone)
        let another = try AssistantIdentity(id: "work", generation: "00000000-0000-4000-8000-000000000003",
                                            key: association.target.key)
        let wrongGeneration = try pick(another)
        log.check("PA24 a different computer or generation cannot borrow a standalone registration",
                  refused(replacement(standalone, operation: foreign)) &&
                  refused(replacement(standalone, operation: wrongGeneration)))
        try await finish(extra)
        let stale = try await hold(extra, "stale", operation: wrongGeneration)
        log.check("PA25 authentic traffic for a stale row cannot acquire a picker owner", (try? owner(stale)) == nil)
        try await finish(extra)

        guard let offer = world.issue(association), world.publish(offer, association) else { throw Failure() }
        _ = try await world.redeem(offer)
        let inherited = try await hold(extra, "delegated", phone: 1)
        let delegated = try owner(inherited)
        let choice = PickerIntent(inherited.operation, authority: delegated.access.authority)
        guard let proof = delegated.proof, let permission = registration(inherited) else { throw Failure() }
        var locked = false
        try delegated.withHandoff(choice) {
            locked = extra.service.pickerIdentity(inherited) === permission &&
                ProfileFileLock.probeAnyHolder(world.paths.lock) == .live &&
                ProfileFileLock.probeAnyHolder(world.publisher.lockURL) == .live
        }
        log.check("PA26 genuine inherited handoff pins registry and membership", locked && inherited.association == association)
        let changed = try LinkAssociation(computer: association.computer, mainPhone: association.mainPhone,
            mainPairing: association.mainPairing + 1, target: association.target, device: association.device)
        func replaceAssociation(_ value: LinkAssociation?) -> Request {
            Request(service: inherited.service, assistant: inherited.assistant, context: inherited.context,
                    item: inherited.item, association: value, operation: inherited.operation)
        }
        log.check("PA27 stripping or changing the upstream association is refused",
                  refused(replaceAssociation(nil)) && refused(replaceAssociation(changed)) &&
                  registration(inherited) === permission)
        let lock = try PhonePrivateFile.lock(world.publisher.lockURL, exclusive: true)
        let memoryOnly = extra.service.pickerIdentity(inherited) === permission && permission.lifetime.isValid
        let denied = registration(inherited) == nil
        lock.release()
        log.check("PA28 identity does no membership IO and failed full validation is final",
                  memoryOnly && denied && !permission.lifetime.isValid && refused(inherited))
        try await finish(extra)
        let settlement = try PhonePickerOwner.fixture(source: extra.service, input: .settlement(choice, proof),
            main: world.publisher, extra: extra.configured().extraMembership, generation: world.generation)
        log.check("PA29 independent settlement uses saved evidence after callback return",
                  settlement.access.phoneContext == nil && (try? settlement.withHandoff(choice) { true }) == true &&
                  (try? delegated.withHandoff(choice) { true }) == nil)
        let pending = try await hold(extra, "withdraw", phone: 1)
        guard let active = registration(pending) else { throw Failure() }
        let removed = main.service.unpair(association.mainPhone)
        log.check("PA30 upstream revocation ends inherited admission and settlement",
                  removed == .taken && refused(pending) && !active.lifetime.isValid &&
                  (try? settlement.withHandoff(choice) { true }) == nil)
        try await finish(extra)
    }

    func disconnect() async throws {
        let held = try await hold(extra, "disconnect")
        guard let active = registration(held) else { throw Failure() }
        await extra.relaysDown()
        let down = await transportEventually(10) { extra.service.snapshot().relaysUp == 0 }
        let ended = !active.lifetime.isValid && refused(held)
        await extra.relaysUp()
        guard await transportEventually(10, { await extra.service.relayStatus()?.relays.first?.caughtUp == true })
        else { throw Failure() }
        log.check("PA31 reconnecting cannot restore disconnected authority", down && ended && refused(held))
        try await finish(extra)
        try await world.reconnect(extra.phones[0])
        let reset = try await hold(extra, "reset")
        guard let before = registration(reset) else { throw Failure() }
        let result = extra.service.reset()
        log.check("PA31a reset ends the callback before its carrier returns",
                  result == .taken && !before.lifetime.isValid && refused(reset))
        try await finish(extra)

        guard let relay = extra.servers.first else { throw Failure() }
        await relay.setFaults { $0.withholdEndOfStored = true }
        await extra.restart()
        guard await extra.pairPhone(), let key = extra.keys.current?.publicKey else { throw Failure() }
        let target = try AssistantIdentity(id: "work", generation: world.generation, key: key)
        let backlog = try await hold(extra, "backlog", phone: extra.phones.count - 1, operation: pick(target))
        log.check("PA31b authenticated numbered backlog has no live registration",
                  !extra.service.isConnected(backlog.context.device) && backlog.context.validity.isValid && refused(backlog))
        try await finish(extra)
    }
}
