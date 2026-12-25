import ArgumentParser
import BrigliaLink
import Foundation
import NIOPosix

extension PhoneChannelSelftest {
    // Only the loopback services constructed here can opt in. They still
    // have to pass the real dispatcher and owner.
    @MainActor static weak var discoveryService: PhoneLinkService?
    @MainActor private(set) static weak var enrollmentLab: ManagerEnrollmentLab?

    // The early manager probes need the holding carrier. After those
    // probes reconnect the same phones and disk with the real dispatcher.
    @MainActor static func attachEnrollment(_ lab: ManagerEnrollmentLab) async throws {
        let world = lab.world
        let home = UpgradeService.installDir
        guard adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault, PhoneExperiment.forcedOn(),
              BlobHTTP.networkGuard, PhoneLinkService.productionLinksMade == 0,
              ProcessInfo.processInfo.processName.hasPrefix(linkName), home.lastPathComponent.hasPrefix(rootPrefix),
              ProcessInfo.processInfo.environment["BRIGLIA_RELEASE_TRUST_FILE"] ==
                home.appendingPathComponent("enrollment-trust/release_trust.json").path,
              world.directory.path.utf8.elementsEqual(StoragePaths.dataRoot.path.utf8),
              [world.directory, StoragePaths.configRoot].allSatisfy({
                  $0.path.hasPrefix(home.path + "/home/") && $0.resolvingSymlinksInPath().path.utf8.elementsEqual($0.path.utf8)
              }), lab.manager.phoneLink === lab.service, lab.service.requestsInFlightForTesting == 0,
              (discoveryService == nil && enrollmentLab == nil && lab.service.usesFixtureCarriers) ||
                (enrollmentLab === lab && discoveryService === lab.service)
        else { throw PhonePrivateFile.Unknown() }
        _ = try PhoneOperationStore.openRoot(home)
        var config = ChannelWorld.configuration(tick: world.tick)
        guard !config.production else { throw PhonePrivateFile.Unknown() }
        config.mainMembership = .live
        await lab.service.stop()
        world.service = PhoneLinkService(disk: world.disk, keys: world.keys.store, loop: world.group.next(),
            clock: world.clock, configuration: config, carriers: lab.manager)
        lab.manager.phoneLink = lab.service
        lab.manager.channels[.phone] = lab.service
        enrollmentLab = lab
        discoveryService = lab.service
        lab.service.start()
    }

    @MainActor static func detachEnrollment(_ lab: ManagerEnrollmentLab) {
        guard enrollmentLab === lab else { return }
        discoveryService = nil
        enrollmentLab = nil
    }

    @MainActor static func enrollmentDirectory(_ lab: ManagerEnrollmentLab, id: String) async throws -> ComputerDirectory {
        guard enrollmentLab === lab, discoveryService === lab.service, let caller = await lab.world.device(),
              let device = lab.service.pairedPhones()?.first(where: { $0.key == caller }) else { throw PhonePrivateFile.Unknown() }
        let test = DiscoveryLab(lab: lab, device: device)
        let inquiry = try AssistantDiscovery.directoryRequest(id: id)
        let result = try await DiscoveryLab.state(lab.world, inquiry)
        guard test.idle, !result.has("grant"),
              let listing = try AssistantDiscovery.directory(in: result, for: inquiry, main: lab.computer),
              listing.entries.first?.identity.key == lab.computer, !listing.canCreate,
              test.phone.reports.reports.contains(where: {
                  if case .notice(let value) = $0 { return value == result.encoded() }
                  return false
              }) else { throw PhonePrivateFile.Unknown() }
        return listing
    }

    static func reexecDiscovery(stopAfter: String?) throws {
        let root = try SelftestOwnerImage.phoneRoot()
        let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
        defer {
            try? FileManager.default.removeItem(at: root)
            TestPrefsDomains.purge(domain)
            TestPrefsDomains.finalSweep()
        }
        let ended = try runChild(only: ["host-discovery"], stopAfter: stopAfter, phone: true, root: root, domain: domain)
        if ended.status != 0 || ended.signalled { throw ExitCode(1) }
    }

    @MainActor static func hostDiscovery(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        typealias Failure = PhonePrivateFile.Unknown
        var phase: StaticString = "scratch layout"
        do {
            let home = UpgradeService.installDir
            guard adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault, PhoneExperiment.forcedOn(),
                  home.lastPathComponent.hasPrefix(rootPrefix), ProcessInfo.processInfo.processName.hasPrefix(linkName),
                  ProcessInfo.processInfo.environment["BRIGLIA_RELEASE_TRUST_FILE"] ==
                    home.appendingPathComponent("discovery-trust/release_trust.json").path,
                  [StoragePaths.configRoot, StoragePaths.dataRoot, MachinePaths.defaultDataRoot(),
                   MachinePaths.defaultConfigRoot(), MachinePaths.sharedRoot(), AssistantProfile.extraDataRoot("work"),
                   AssistantProfile.extraConfigRoot("work")].allSatisfy({
                       $0.resolvingSymlinksInPath().path.hasPrefix(home.path + "/home/")
                   }) else { throw Failure() }
            _ = try PhoneOperationStore.openRoot(home)
            phase = "main owner"
            try StoragePaths.ensureRootsChecked()
            guard SoloPublication.enter() else { throw Failure() }
            let lease = try InstanceLease.acquire(label: "daemon").get()
            defer { lease.release() }
            HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
            ConversationManager.phoneSecurityNoticesMutedForTesting = true
            defer {
                discoveryService = nil
                ConversationManager.phoneRequestStartForTesting = nil
                ConversationManager.phoneSecurityNoticesMutedForTesting = false
                HostContext.setForTesting(nil)
            }
            let world = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: StoragePaths.dataRoot)
            let lab = try ManagerEnrollmentLab(world, lease)
            let manager = lab.manager
            let endpoint = FakeBlobHost(loop: group.next())
            do {
                lab.phase = "standalone pairing"
                try await endpoint.start()
                let push = try BlobEndpoint(loopback: endpoint.base + "/")
                world.adjust = { $0.mainMembership = .live; $0.pushEndpoint = push }
                let peers = MembershipWorld(log, group)
                let extra = peers.extra
                try PrivateStorage.ensureDirectory(peers.main.directory)
                try PrivateStorage.ensureDirectory(extra.directory)
                try peers.register(peers.generation)
                await extra.startRelays()
                extra.service = PhoneLinkService(disk: extra.disk, keys: extra.keys.store, loop: group.next(),
                    clock: extra.clock, configuration: extra.configured(), carriers: manager)
                manager.phoneLink = extra.service
                manager.channels[.phone] = extra.service
                discoveryService = extra.service
                extra.service.start()
                do {
                    guard await extra.pairPhone() else { throw Failure() }
                    let message = try AssistantDiscovery.directoryRequest(id: "standalone")
                    let response = try await DiscoveryLab.state(extra, message)
                    log.check("HD1 a standalone extra keeps legacy access only",
                              response.encoded() == DiscoveryLab.legacy("standalone") && !DiscoveryLab.installed)
                } catch { log.check("HD1 standalone extra callback", false) }
                await extra.stop()
                await peers.main.stop()

                lab.phase = "main pairing"
                await world.startRelays()
                world.service = PhoneLinkService(disk: world.disk, keys: world.keys.store, loop: group.next(),
                    clock: world.clock, configuration: world.configured(), carriers: manager)
                manager.phoneLink = world.service
                manager.channels[.phone] = world.service
                world.service.start()
                guard await world.pairPhone(), let device = world.service.pairedPhones()?.first else { throw Failure() }
                let dormant = try await DiscoveryLab.state(world, AssistantDiscovery.directoryRequest(id: "dormant"))
                log.check("HD2 the default callback does not advertise management or provision",
                          dormant.encoded() == DiscoveryLab.legacy("dormant") && !DiscoveryLab.installed)
                discoveryService = world.service
                let test = DiscoveryLab(lab: lab, device: device)
                lab.phase = "legacy callbacks"
                try await test.legacyAndRaces()
                lab.phase = "solo discovery"
                try await test.solo()
                lab.phase = "main member"
                let member = try MemberLease.create(in: MemberLeases.defaultDirectory(), role: "assistant",
                                                     sessionKind: "daemon", profile: AssistantProfile.defaultName)
                MemberEntry.setTestMember(member)
                try SelftestOwnerImage.verifySidecar(member)
                try await lab.startExtra()
                lab.phase = "enrollment exchange"
                try await test.exchange()
                lab.phase = "withdrawal"
                try await test.withdraw()
            } catch { log.check("HD isolated discovery exchange completed", false, lab.phase.description) }
            discoveryService = nil
            await lab.finish()
            MemberEntry.current?.release()
            MemberEntry.setTestMember(nil)
            for phone in world.phones { await phone.simulator.stop() }
            await world.service.stop()
            for server in world.servers { await server.stop() }
            await endpoint.stop()
        } catch { log.check("HD private installation and running owner", false, phase.description) }
    }
}

@MainActor
private struct DiscoveryLab {
    typealias Failure = PhonePrivateFile.Unknown
    typealias Store = PhoneOperationStore
    let lab: ManagerEnrollmentLab
    let device: LinkDevice
    var manager: ConversationManager { lab.manager }
    var world: ChannelWorld { lab.world }
    var log: TransportLog { world.log }
    var service: PhoneLinkService { world.service }
    var phone: TransportPhone { world.phones[0] }
    static var seal: URL { StoragePaths.configRoot.appendingPathComponent(Store.installation) }
    static var installed: Bool { FileManager.default.fileExists(atPath: seal.path) }
    var idle: Bool {
        service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0 &&
            !manager.enrollmentPending && !manager.settingsWriter.gate.isHeld && HostQuit.shared.savesOpenForTesting == 0
    }

    static func legacy(_ id: String) -> String {
        #"{"t":"state","id":"\#(id)","v":1,"sections":{"assistants":{"lines":[]}}}"#
    }

    static func state(_ world: ChannelWorld, _ request: ControlMessage) async throws -> ControlMessage {
        let phone = world.phones[0]
        func answer() -> ControlMessage? {
            for case .notice(let bytes) in phone.reports.reports {
                if let state = try? ControlMessage(content: bytes), state.type == .state,
                   state.requestID == request.requestID { return state }
            }
            return nil
        }
        try await phone.simulator.request(request)
        guard await transportEventually(10, { world.service.requestsInFlightForTesting == 0 && answer() != nil }),
              let response = answer() else { throw Failure() }
        return response
    }

    func directory(_ id: String) async throws -> ComputerDirectory {
        let message = try AssistantDiscovery.directoryRequest(id: id)
        let answer = try await Self.state(world, message)
        guard idle, !answer.has("grant"),
              let listing = try AssistantDiscovery.directory(in: answer, for: message, main: lab.computer),
              listing.entries.first?.identity.key == lab.computer, !listing.canCreate else { throw Failure() }
        return listing
    }

    func legacyAndRaces() async throws {
        let old = try ControlMessage(content: #"{"t":"state_get","id":"old","sections":["assistants"]}"#)
        let legacy = try await Self.state(world, old)
        let push = try AssistantDiscovery.pushRouteRequest(id: "push")
        let routed = try await Self.state(world, push)
        let expected = try AssistantDiscovery.addingPushRoute(to: ControlMessage(content: Self.legacy("push")), for: push)
        log.check("HD3 unchanged legacy and push-only bytes", legacy.encoded() == Self.legacy("old") &&
                  routed.encoded() == expected.encoded() && !Self.installed)
        try await phone.simulator.request(PhoneChannelSelftest.routeRegistration("register", hint: PhoneChannelSelftest.routeHint))
        guard await transportEventually(10, { idle && service.delivery.registration(for: device) != nil }) else { throw Failure() }
        let saved = service.delivery.registration(for: device)
        log.check("HD4 push registration still belongs to the original pairing",
                  saved?.pairing == device.pairingGeneration && saved?.notificationRoute == PhoneChannelSelftest.routeHint)

        let gate = manager.settingsWriter.gate
        guard let held = gate.acquireIfIdle() else { throw Failure() }
        let busy = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "busy"))
        gate.release(held)
        log.check("HD5 a competing settings holder prevents provisioning",
                  busy.encoded() == Self.legacy("busy") && !Self.installed)

        let changes: [(String, @MainActor () -> Void)] = [
            ("pause", { manager.admissionPaused = true; manager.admissionPaused = false }),
            ("detach", { manager.phoneLink = nil; manager.phoneLink = service }),
            ("channel", { manager.channels[.phone] = nil; manager.channels[.phone] = service }),
            ("settings", { gate.closeAdmission(reason: "replacement"); gate.reopenAdmission() }),
            ("writer", { SettingsClient.inProcessWriter = nil; SettingsClient.inProcessWriter = manager.settingsWriter }),
            ("apply", { manager.settingsApplyTask = Task {}; manager.settingsApplyTask = nil }),
            ("browser", { manager.browserSettingsMutation = true; manager.browserSettingsMutation = false }),
            ("restore", { manager.isRestoringMind = true; manager.isRestoringMind = false }),
            ("stop", { manager.isPolling = false; manager.isPolling = true }),
            ("closing", { manager.upgradeWorkerClosing = true; manager.upgradeWorkerClosing = false }),
            ("parked", { manager.upgradeParkedFor = "other"; manager.upgradeParkedFor = nil }),
            ("lease", {
                let owner = manager.upgradeOwner
                manager.upgradeOwner = nil
                manager.upgradeOwner = owner
            }),
            ("menu", { manager.assistantsMenuOperations += 1; manager.assistantsMenuOperations -= 1 }),
            ("upgrade", { manager.upgradeStarting = true; manager.upgradeStarting = false }),
            ("enrollment", { manager.enrollmentPending = true; manager.enrollmentPending = false }),
            ("owner", { LiveEnrollment.register(manager, kind: "daemon") }),
            ("cancel", { withUnsafeCurrentTask { $0?.cancel() } })
        ]
        for (id, change) in changes {
            var revoked = false
            ConversationManager.phoneRequestStartForTesting = { request in
                guard request.requestID == id, let active = manager.phoneDiscovery.active,
                      case .inquiry(_, let proof) = active.origin, proof.lifetime.isValid else { return }
                await Task.yield()
                change()
                revoked = !proof.lifetime.isValid && !active.lifetime.isValid
            }
            defer { ConversationManager.phoneRequestStartForTesting = nil }
            let answer = try await Self.state(world, AssistantDiscovery.directoryRequest(id: id))
            log.check("HD6-\(id) reopening cannot revive the callback", revoked && idle &&
                      answer.encoded() == Self.legacy(id) && !Self.installed)
        }
        var accepted = false
        ConversationManager.phoneRequestStartForTesting = { request in
            guard request.requestID == "quit", let active = manager.phoneDiscovery.active else { return }
            let surface = HostQuit.Surface.live(manager)
            let quit = HostQuit.Request(attempt: "quit", seq: 1, instanceID: surface.instanceID, stop: true, confirmed: true)
            accepted = HostQuit.shared.quit(quit, on: surface) == .accepted && !active.lifetime.isValid
        }
        let quit = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "quit"))
        ConversationManager.phoneRequestStartForTesting = nil
        log.check("HD6-quit accepted host shutdown closes the callback and drains its save",
                  accepted && idle && quit.encoded() == Self.legacy("quit") && !Self.installed)
        HostQuit.shared.resetForTesting()
        manager.upgradeShutdown.exiting = false
        manager.upgradeWorkerClosing = false
        manager.phoneExitPending = false
        manager.archiveExitPending = false
        manager.resumeAdmission()
        log.check("HD7 discovery failures preserve the registration", service.delivery.registration(for: device) == saved)
    }

    func solo() async throws {
        HostContext.setForTesting(nil)
        let absent = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "no-host"))
        HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
        log.check("HD8-host missing launch evidence refuses preparation",
                  absent.encoded() == Self.legacy("no-host") && !Self.installed)
        let premature = try AssistantOperation(operationID: "early", computer: lab.computer,
            target: .init(id: "work", generation: ManagerEnrollmentLab.generation, key: nil), revision: 1,
            action: .enroll(device: LinkSecretKey(bytes: Array(repeating: 6, count: 32)).publicKey))
        try await phone.simulator.request(premature.request(id: "early", pairing: device.pairingGeneration))
        let denied = await transportEventually(10) {
            idle && phone.reports.reports.contains {
                if case .outcome("early", "uncertain", _, _, _) = $0 { return true }
                return false
            }
        }
        log.check("HD8-numbered enrollment cannot provision", denied && !Self.installed)
        let installed = UpgradeBarrier.Paths.live.installed
        try PhonePrivateFile.write(Data("damaged".utf8), installed)
        let damaged = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "damaged"))
        let newer = UpgradeBarrier.Installed(version: "new", sequence: ReleaseSequence.compiled + 1,
            executable: UpgradeService.executableURL.path, binarySHA256: String(repeating: "1", count: 64), bundleHash: "absent")
        try UpgradeBarrier.writeFile(newer, to: installed)
        let ahead = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "ahead"))
        try FileManager.default.removeItem(at: installed)
        log.check("HD8 damaged and newer installation records deny even the first write",
                  damaged.encoded() == Self.legacy("damaged") && ahead.encoded() == Self.legacy("ahead") && !Self.installed)
        try await otherRecords(installed)
        try await interruptWrite()
        var captured: PhoneDiscovery.Admission?
        var refused = false
        let request = try AssistantDiscovery.directoryRequest(id: "solo")
        ConversationManager.phoneRequestStartForTesting = { message in
            guard let active = manager.phoneDiscovery.active else { return }
            captured = active
            let context = active.context
            let copy = PhoneRequestContext(device: context.device, requestID: context.requestID,
                pairingGeneration: context.pairingGeneration, wipeGeneration: context.wipeGeneration, validity: context.validity)
            let altered = try? ControlMessage(content: #"{"t":"state_get","id":"solo","sections":["assistants"],"caps":["computer_v1","push_route_v1"]}"#)
            guard let altered else { return }
            refused = service.registeredInquiry(message, context: copy, carriers: manager) == nil &&
                service.registeredInquiry(altered, context: context, carriers: manager) == nil &&
                service.registeredInquiry(message, context: context, carriers: world.store) == nil
        }
        // The installer put this program in place. The record of the update
        // before that is still there, with its lower number.
        try UpgradeBarrier.writeFile(UpdateFixture.record(ReleaseSequence.compiled - 1), to: installed)
        let byHand = try? await directory("solo")
        ConversationManager.phoneRequestStartForTesting = nil
        log.check("HD10-by-hand the first list comes although an older update's record is still there", byHand != nil)
        guard let solo = byHand else { throw Failure() }
        guard let captured, case .inquiry(_, let proof) = captured.origin else { throw Failure() }
        let late: Void? = try? await PhoneOperationActivation.prepare(manager: manager, source: service,
                                                                     inquiry: request, context: captured.context)
        log.check("HD10 real callback, exact context, no authority after completion",
                  refused && late == nil && !proof.lifetime.isValid && !captured.lifetime.isValid &&
                  captured.context.validity.isValid && solo.entries.count == 1 && Self.installed)
        let hints = service.stateCountsForTesting.hints
        let again = try await directory("again")
        log.check("HD11 unchanged discovery keeps the same revision and sends no refresh hint",
                  again == solo && hints == service.stateCountsForTesting.hints && service.pairedPhones()?.first?.key == device.key)
        try FileManager.default.removeItem(at: installed)
        let combined = try ControlMessage(content: #"{"t":"state_get","id":"both","sections":["assistants"],"caps":["computer_v1","push_route_v1"]}"#)
        let both = try await Self.state(world, combined)
        let decorated = try AssistantDiscovery.adding(solo, to: ControlMessage(content: Self.legacy("both")), for: combined)
        let expected = try AssistantDiscovery.addingPushRoute(to: decorated, for: combined)
        log.check("HD11-push both opt-ins retain legacy bytes and the original push route",
                  both.encoded() == expected.encoded() && service.delivery.registration(for: device)?.notificationRoute == PhoneChannelSelftest.routeHint)
        let head = StoragePaths.dataRoot.appendingPathComponent(Store.confirmed)
        let saved = head.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: head, to: saved)
        let missing = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "missing"))
        log.check("HD12 a lost confirmation is never bootstrapped again",
                  missing.encoded() == Self.legacy("missing") && !FileManager.default.fileExists(atPath: head.path))
        try FileManager.default.moveItem(at: saved, to: head)
    }

    /// Refused before the first write: a record of another program, the old
    /// record in the middle of an update, and one that is exchanged while
    /// the first list is prepared.
    func otherRecords(_ installed: URL) async throws {
        try UpgradeBarrier.writeFile(UpdateFixture.record(ReleaseSequence.compiled), to: installed)
        let foreign = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "foreign"))
        log.check("HD8-same a record with this number but another program denies the first write",
                  foreign.encoded() == Self.legacy("foreign") && !Self.installed)
        let journal = UpgradeBarrier.Paths.live.journal
        try UpgradeBarrier.writeFile(UpdateFixture.record(ReleaseSequence.compiled - 1), to: installed)
        try UpgradeBarrier.writeJournal(UpdateFixture.journal(.placed))
        let updating = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "updating"))
        try FileManager.default.removeItem(at: journal)
        log.check("HD8-updating the new program in place without its record yet denies the first write",
                  updating.encoded() == Self.legacy("updating") && !Self.installed)
        let unchanged = TransportFlag()
        HostDir.beforeFinalLookForTesting = { name in
            guard name == Store.installation,
                  case .value(let now) = UpgradeBarrier.readFile(installed, as: UpgradeBarrier.Installed.self) else { return }
            let last = ReleaseSequence.compiled - 1
            unchanged.turnOff()
            try? UpgradeBarrier.writeFile(UpdateFixture.record(now.sequence == last ? last - 1 : last), to: installed)
        }
        defer { HostDir.beforeFinalLookForTesting = nil }
        let exchanged = try await Self.state(world, AssistantDiscovery.directoryRequest(id: "exchanged"))
        log.check("HD8-exchanged an old record that is exchanged during the first write cancels it",
                  !unchanged.isOn && exchanged.encoded() == Self.legacy("exchanged") && !Self.installed)
        try FileManager.default.removeItem(at: installed)
    }

    func interruptWrite() async throws {
        let reached = TransportFlag()
        let timeout = TransportFlag()
        let proceed = DispatchSemaphore(value: 0)
        HostDir.beforeFinalLookForTesting = { name in
            guard name == Store.installation else { return }
            reached.turnOff()
            if proceed.wait(timeout: .now() + 8) != .success { timeout.turnOff() }
        }
        defer { proceed.signal(); HostDir.beforeFinalLookForTesting = nil }
        let request = try AssistantDiscovery.directoryRequest(id: "worker")
        let reply = Task { @MainActor in try await Self.state(world, request) }
        let staged = await transportEventually(6) { !reached.isOn }
        manager.admissionPaused = true
        manager.admissionPaused = false
        proceed.signal()
        let answer = try await reply.value
        log.check("HD9 pause and resume before the first rename cancel the worker",
                  staged && timeout.isOn && answer.encoded() == Self.legacy("worker") && !Self.installed && idle)
    }

    func submit(_ operation: AssistantOperation, id: String, expected: AssistantOperationResult.Code,
                from caller: (index: Int, device: LinkDevice)? = nil) async throws
        -> (ControlMessage, AssistantOperationResult) {
        let index = caller?.index ?? 0
        let device = caller?.device ?? self.device
        let phone = world.phones[index]
        let ask = try operation.request(id: id, pairing: device.pairingGeneration)
        let before = world.shown(index).count
        try await phone.simulator.request(ask)
        guard await transportEventually(15, {
            idle && world.shown(index).count == before + 1 && phone.reports.reports.contains {
                guard case .outcome(let item, let word, let ok, let code, _) = $0 else { return false }
                return item == id && word == "result" && ok == expected.ok && code == expected.rawValue
            }
        }), let text = world.shown(index).last else { throw Failure() }
        let answer = try ControlMessage(content: text)
        let result = try AssistantOperationResult(reply: answer, for: ask, assistant: lab.computer,
                                                   pairing: device.pairingGeneration)
        guard !answer.has("grant"), result.code == expected, try result.reply(to: ask).encoded() == text else { throw Failure() }
        return (ask, result)
    }

    func grants(to index: Int = 0) async throws -> [ControlMessage] {
        guard case .value(let key) = world.phones[index].store.loadKey() else { throw Failure() }
        return await world.publishedEvents().compactMap { event in
            guard event.kind == GiftWrap.ephemeralKind,
                  let opened = try? GiftWrap.unwrap(event, recipient: key, now: world.clock.now().seconds,
                                                    acceptSigner: { $0 == lab.computer }),
                  let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: key.publicKey),
                  envelope.number == nil, case .control(let value) = envelope.body, value.has("grant") else { return nil }
            return value
        }
    }

    func interruptEnrollment(_ operation: AssistantOperation) async throws {
        let reached = TransportFlag()
        let timeout = TransportFlag()
        let proceed = DispatchSemaphore(value: 0)
        HostDir.beforeFinalLookForTesting = { name in
            guard name == Store.index else { return }
            reached.turnOff()
            if proceed.wait(timeout: .now() + 8) != .success { timeout.turnOff() }
        }
        defer { proceed.signal(); HostDir.beforeFinalLookForTesting = nil }
        let ask = try operation.request(id: "interrupted", pairing: device.pairingGeneration)
        try await phone.simulator.request(ask)
        guard await transportEventually(6, { !reached.isOn }), let active = manager.phoneDiscovery.active,
              case .enrollment(let request, let token) = active.origin else { throw Failure() }
        let original = request.context
        let copy = PhoneRequestContext(device: original.device, requestID: original.requestID,
            pairingGeneration: original.pairingGeneration, wipeGeneration: original.wipeGeneration, validity: original.validity)
        let forged = PhoneOperationRequest(service: service, assistant: request.assistant, context: copy,
                                            item: request.item, association: nil, operation: operation)
        service.invalidateInquiries()
        log.check("HD13 exact independent enrollment under the original save and receipt",
                  service.registeredEnrollment(request, carriers: manager) === token && active.lifetime.isValid &&
                  service.registeredEnrollment(forged, carriers: manager) == nil &&
                  service.upgradeWorkBusy && HostQuit.shared.savesOpenForTesting == 1)
        manager.channels[.phone] = nil
        manager.channels[.phone] = service
        proceed.signal()
        guard await transportEventually(10, {
            idle && phone.reports.reports.contains {
                if case .outcome("interrupted", "uncertain", _, _, _) = $0 { return true }
                return false
            }
        }) else { throw Failure() }
        let issued = try await grants()
        log.check("HD14 detaching during reservation drains the callback without a grant",
                  timeout.isOn && !active.lifetime.isValid && !token.isValid && issued.isEmpty &&
                  service.registeredEnrollment(request, carriers: manager) == nil)
    }

    func exchange() async throws {
        let first = try await directory("multi")
        guard first.entries.count == 2, let target = first.entries.last?.identity, target.key == nil,
              target.generation == ManagerEnrollmentLab.generation else { throw Failure() }
        let reserved = try LinkSecretKey(bytes: Array(repeating: 6, count: 32))
        let op = try AssistantOperation(operationID: "connect", computer: lab.computer, target: target,
                                        revision: first.revision, action: .enroll(device: reserved.publicKey))
        try await interruptEnrollment(op)
        let main = first.entries[0].identity
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
            selection: PickerSelection(provider: "openai", model: "test-model", effort: .high))
        // (Create, edit and delete are real here: `phone-assistant-changes`.)
        let pick = try AssistantOperation(operationID: "pick", computer: lab.computer, target: main,
                                          revision: nil, action: .pick(choice))
        _ = try await submit(pick, id: "pick", expected: .unavailable)
        log.check("HD15-pick correlated unavailable", idle)

        let (message, result) = try await submit(op, id: "original", expected: .applied)
        guard await transportEventually(10, { (try? await grants().count) == 1 }),
              let grant = try await grants().first else { throw Failure() }
        let offer = try AssistantEnrollment.offer(in: grant, for: message, result: result, main: lab.computer,
                                                 pairing: device.pairingGeneration, now: world.clock.now())
        let pairings = AssistantProfile.extraDataRoot("work").appendingPathComponent(LinkFile.pairings.rawValue)
        guard let pending = try PhonePrivateFile.read(pairings) else { throw Failure() }
        let refreshed = try await directory("resolved")
        log.check("HD16 only a private offer resolves the same extra and advances the one revision",
                  result.target.key == offer.assistant && result.revision == first.revision &&
                  refreshed.entries.last?.identity == result.target && refreshed.revision == first.revision + 1)
        let (retry, replay) = try await submit(op, id: "retry", expected: .applied)
        let reused = try? AssistantEnrollment.offer(in: grant, for: retry, result: replay, main: lab.computer,
                                                   pairing: device.pairingGeneration, now: world.clock.now())
        let offers = try await grants()
        log.check("HD17 replay returns the same public decision with no second issuance",
                  result == replay && reused == nil && offers.count == 1 && (try? PhonePrivateFile.read(pairings)) == pending)
        let token = try offer.payload()
        let forbidden = [token, LinkHex.encode(offer.secret), LinkBase64URL.encode(offer.secret)]
        let files = LinkFile.allCases.compactMap { try? PhonePrivateFile.read(world.directory.appendingPathComponent($0.rawValue)) }
        log.check("HD18 no offer in chat or main receipts", !forbidden.contains { secret in
            world.shown().contains(where: { $0.contains(secret) }) || files.contains(where: { $0.range(of: Data(secret.utf8)) != nil })
        })
        let inherited = world.makePhone()
        world.phones.append(inherited)
        await inherited.simulator.start()
        try await inherited.simulator.pair(payload: token, reservedForTesting: reserved)
        guard await transportEventually(15, { await inherited.simulator.snapshot().reconciled }) else { throw Failure() }
        _ = try await inherited.simulator.say("inherited")
        let replied = await transportEventually(10) { world.shown(1).contains("inherited reply") }
        log.check("HD19 the original main pairing opens the extra's independent chat", replied && idle)
        try await interruptHandoff(refreshed, pairings, grant, inherited)
    }

    func interruptHandoff(_ directory: ComputerDirectory, _ pairings: URL, _ original: ControlMessage,
                          _ inherited: TransportPhone) async throws {
        // The inherited reply's acknowledgement updates this file too.
        // Let it settle before changing main membership or comparing bytes.
        lab.phase = "HD19 inherited reply acknowledgement"
        guard await transportEventually(10, {
            guard let data = try? PhonePrivateFile.read(pairings),
                  let document = try? LinkJSON.parse(bytes: Array(data), maximumBytes: PhonePrivateFile.limit),
                  let devices = document.member("devices")?.arrayValue, devices.count == 1,
                  let record = devices.first, let counter = record.member("counter")?.integerValue else { return false }
            return counter > 0 && record.member("acked")?.integerValue == counter
        }) else { throw Failure() }
        lab.phase = "HD19 second main pairing"
        // The inherited chat occupies slot 1 and belongs to the extra.
        let index = world.phones.count
        guard await world.pairPhone(), let key = await world.device(index), key != device.key,
              let second = service.pairedPhones()?.first(where: { $0.key == key }),
              second.association == nil, second.pairingGeneration != device.pairingGeneration,
              service.isConnected(key), service.isConnected(device.key),
              let target = directory.entries.last?.identity else { throw Failure() }
        let peer = world.phones[index]
        let next = try AssistantOperation(operationID: "handoff", computer: lab.computer, target: target,
            revision: directory.revision, action: .enroll(device: LinkSecretKey(bytes: Array(repeating: 9, count: 32)).publicKey))
        lab.phase = "HD19 original caller duplicate refusal"
        guard let before = try PhonePrivateFile.read(pairings) else { throw Failure() }
        _ = try await submit(next, id: "handoff", expected: .unavailable)
        let unchanged = try PhonePrivateFile.read(pairings) == before
        lab.phase = "HD19 inherited chat after refusal"
        try await inherited.simulator.say("after refused handoff", itemID: "after-refusal")
        let accepted = await transportEventually(10) {
            inherited.reports.reports.contains {
                if case .outcome("after-refusal", "message", _, _, _) = $0 { return true }
                return false
            }
        }
        let retained = try await grants()
        let misdirected = try await grants(to: index)
        log.check("HD19-duplicate original caller cannot add another device and keeps the inherited chat",
                  unchanged && accepted && world.shown(1).contains("inherited reply") && world.shown(index).isEmpty &&
                  retained == [original] && misdirected.isEmpty,
                  "unchanged=\(unchanged) chat=\(accepted) grants=\(retained.count)/\(misdirected.count)")

        lab.phase = "HD19 second main grant handoff"
        guard let relay = service.currentSetForTesting() else { throw Failure() }
        let firstMessages = world.shown()
        let secondMessages = world.shown(index)
        let waiting = TransportFlag()
        let timeout = TransportFlag()
        let proceed = DispatchSemaphore(value: 0)
        defer { proceed.signal(); HostDir.beforeFinalLookForTesting = nil }
        HostDir.beforeFinalLookForTesting = { name in
            guard name == Store.confirmed else { return }
            // Reservation also advances the ledger. Arm only once the
            // extra has actually saved the new offer, before public commit.
            guard let pending = try? PhonePrivateFile.read(pairings), pending != before else { return }
            relay.beforeNextHandingForTesting {
                waiting.turnOff()
                if proceed.wait(timeout: .now() + 3) != .success { timeout.turnOff() }
            }
        }
        try await peer.simulator.request(next.request(id: "handoff", pairing: second.pairingGeneration))
        guard await transportEventually(8, { !waiting.isOn }) else { throw Failure() }
        lab.phase = "HD19 live second main admission"
        guard let active = manager.phoneDiscovery.active,
              case .enrollment(let request, let submission) = active.origin, request.operation == next,
              request.context.requestID == "handoff", request.context.device == key,
              request.context.pairingGeneration == second.pairingGeneration,
              service.registeredEnrollment(request, carriers: manager) === submission,
              active.lifetime.isValid else { throw Failure() }
        manager.browserSettingsMutation = true
        manager.browserSettingsMutation = false
        let revoked = !submission.isValid && !active.lifetime.isValid
        proceed.signal()
        lab.phase = "HD19 withdrawn second main outcome"
        guard await transportEventually(10, {
            idle && peer.reports.reports.contains {
                if case .outcome("handoff", "uncertain", _, _, _) = $0 { return true }
                return false
            }
        }), let saved = try PhonePrivateFile.read(pairings) else { throw Failure() }
        HostDir.beforeFinalLookForTesting = nil
        let noReply = world.shown(index) == secondMessages
        lab.phase = "HD19 second main committed replay"
        _ = try await submit(next, id: "recover", expected: .applied, from: (index, second))
        let offers = try await grants()
        let secondOffers = try await grants(to: index)
        log.check("HD19-revoke closing admission at handoff leaves only the committed public result on replay",
                  timeout.isOn && !active.lifetime.isValid && offers.count == 1 && (try? PhonePrivateFile.read(pairings)) == saved &&
                  revoked && noReply && saved != before && world.shown() == firstMessages &&
                  offers == [original] && secondOffers.isEmpty,
                  "revoked=\(revoked) noReply=\(noReply) grants=\(offers.count)/\(secondOffers.count)")

        // Restore the original single main phone for the withdrawal cases.
        lab.phase = "HD19 second main removal"
        guard service.unpair(key) == .taken, service.pairedPhones()?.map(\.key) == [device.key] else { throw Failure() }
        await peer.simulator.stop()
        world.phones.removeLast()
    }

    func withdraw() async throws {
        for id in ["unpair", "wipe", "reset"] {
            if id != "unpair" { guard await world.pairPhone() else { throw Failure() } }
            let index = id == "unpair" ? 0 : world.phones.count - 1
            let peer = world.phones[index]
            guard let key = await world.device(index) else { throw Failure() }
            var ended = false
            ConversationManager.phoneRequestStartForTesting = { message in
                guard message.requestID == id, let active = manager.phoneDiscovery.active else { return }
                await Task.yield()
                let result = id == "unpair" ? service.unpair(key) : (id == "wipe" ? service.wipe() : service.reset())
                ended = result == .taken && !active.lifetime.isValid
            }
            defer { ConversationManager.phoneRequestStartForTesting = nil }
            try await peer.simulator.request(AssistantDiscovery.directoryRequest(id: id))
            let drained = await transportEventually(10) { ended && idle }
            log.check("HD20-\(id) loss of pairing during the callback drops the directory", drained &&
                !peer.reports.reports.contains {
                    if case .notice(let bytes) = $0 { return (try? ControlMessage(content: bytes))?.requestID == id }
                    return false
                })
        }
    }
}
