import BrigliaLink
import Foundation
import NIOPosix

/// How often the first assistant's settings were saved: every save replaces
/// the file, so its fingerprint changes and the phone key in it does not.
final class SettingsSaves: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    private var due: Int?
    var count: Int { lock.withLock { number } }
    func add() { lock.withLock { number += 1 } }
    /// The next save comes in the middle of the next look at the key, or
    /// of the one that follows so many others.
    func saveDuringNextLook(after others: Int = 0) { lock.withLock { due = others } }
    func looked() {
        lock.withLock {
            guard let left = due else { return }
            if left == 0 { number += 1 }
            due = left == 0 ? nil : left - 1
        }
    }
}

/// Two real service owners, independent stores and transports. No process
/// profile selection, installation roots or settings stores are involved.
@MainActor
final class MembershipWorld {
    let main: ChannelWorld
    let extra: ChannelWorld
    let publisher: PhoneMainMembership
    let paths: AssistantRegistry.Paths
    let reserved: LinkSecretKey
    let generation = "00000000-0000-4000-8000-000000000002"
    let saves: SettingsSaves
    let ownSaves: SettingsSaves

    /// `storeLock`: with the lock of the first assistant's settings too.
    init(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, storeLock: Bool = false) {
        let main = ChannelWorld(log, group, tick: 3_600_000)
        let extra = ChannelWorld(log, group, tick: 3_600_000)
        self.main = main
        self.extra = extra
        var entropy = SystemEntropy()
        reserved = LinkSecretKey.generate(entropy: &entropy)
        extra.keys.put(LinkSecretKey.generate(entropy: &entropy))
        let paths = AssistantRegistry.Paths(root: main.directory.appendingPathComponent("shared"))
        self.paths = paths
        let saves = SettingsSaves(), ownSaves = SettingsSaves()
        self.saves = saves
        self.ownSaves = ownSaves
        func provider(_ keys: ChannelKeyBox, saves: SettingsSaves? = nil) -> PhonePublicIdentity {
            PhonePublicIdentity(stamp: {
                guard let key = keys.current else { throw PhonePrivateFile.Unknown() }
                let saved = saves?.count ?? 0
                return SettingsDigest.of(saved == 0 ? key.publicKey.hex : "\(key.publicKey.hex) \(saved)")
            }, readOwn: {
                guard case .value(let key) = keys.store.publicIdentity() else { throw PhonePrivateFile.Unknown() }
                saves?.looked()
                return key
            })
        }
        let publisher = PhoneMainMembership(root: main.directory, identity: provider(main.keys, saves: saves), registry: paths.root,
                                            storeLock: storeLock ? main.directory.appendingPathComponent("secrets.lock") : nil)
        self.publisher = publisher
        main.adjust = { $0.mainMembership = publisher }
        let source = PhoneExtraMembership(main: publisher, root: extra.directory, profile: "work",
                                          identity: provider(extra.keys, saves: ownSaves), config: nil)
        extra.adjust = { $0.extraMembership = source }
    }

    func register(_ generation: String) throws {
        try AssistantRegistry.withLock(paths) { doc in
            doc = AssistantRegistry.Document(version: 1, records: [
                AssistantRegistry.newRecord(name: "default", displayName: "First",
                                            generation: "00000000-0000-4000-8000-000000000001"),
                AssistantRegistry.newRecord(name: "work", displayName: "Work", generation: generation)
            ])
        }
    }

    func start() async throws -> LinkAssociation {
        try PrivateStorage.ensureDirectory(main.directory)
        try PrivateStorage.ensureDirectory(extra.directory)
        if let lock = publisher.storeLock { try PhonePrivateFile.write(Data(), lock) }
        try register(generation)
        await main.startRelays()
        await extra.startRelays()
        await main.restart()
        await extra.restart()
        return try await scan(reserved)
    }

    /// A phone scans the computer's code. Returns what the extra needs to
    /// let that phone in with the device key `device`.
    func scan(_ device: LinkSecretKey) async throws -> LinkAssociation {
        guard await main.pairPhone() else { throw PhonePrivateFile.Unknown() }
        return try association(device)
    }

    func association(_ device: LinkSecretKey) throws -> LinkAssociation {
        guard let phone = main.service.pairedPhones()?.first,
              let computer = main.keys.current?.publicKey, let key = extra.keys.current?.publicKey
        else { throw PhonePrivateFile.Unknown() }
        return try LinkAssociation(computer: computer, mainPhone: phone.key, mainPairing: phone.pairingGeneration,
                                   target: AssistantIdentity(id: "work", generation: generation, key: key), device: device.publicKey)
    }

    func issue(_ a: LinkAssociation, current: Bool = true) -> PairingOffer? {
        try? extra.service.issueGrant(a, name: "Work", defaultRelays: extra.addresses, current: { current }).get()
    }

    func publish(_ offer: PairingOffer, _ a: LinkAssociation, current: Bool = true) -> Bool {
        var handed = false
        let sent = extra.service.publishGrant(offer, for: a, current: { current }) { _ in handed = true }
        return sent && handed
    }

    func redeem(_ offer: PairingOffer) async throws -> TransportPhone {
        let phone = extra.makePhone()
        extra.phones.append(phone)
        await phone.simulator.start()
        try await phone.simulator.pair(payload: offer.payload(), reservedForTesting: reserved)
        guard await transportEventually(30, { await phone.simulator.snapshot().reconciled }) else { throw PhonePrivateFile.Unknown() }
        return phone
    }

    func submit(_ offer: PairingOffer, signer: LinkSecretKey) throws {
        guard let set = extra.service.currentSetForTesting() else { throw PhonePrivateFile.Unknown() }
        let now = extra.clock.now()
        let request = try ControlMessage(.pairRequest, [
            .init("secret", .string(LinkBase64URL.encode(offer.secret))), .init("name", .string("Test")),
            .init("app", .string("test")), .init("platform", .string("sim"))
        ])
        let rumor = try LinkEnvelope(body: .control(request), sentAt: now).rumor(from: signer.publicKey, to: offer.assistant)
        var entropy = SystemEntropy()
        let wrap = try GiftWrap.wrap(rumor, author: signer, recipient: offer.assistant, delivery: .durable,
                                     now: now.seconds, entropy: &entropy)
        extra.service.deliverForTesting(.wrap(wrap, relay: 0, live: true), from: set)
    }

    /// The other assistant lets this phone in nowhere, and still has it on
    /// record: nobody has said that it was removed.
    func holdsBack(_ a: LinkAssociation, pairing: Int64) -> Bool {
        guard extra.service.pairedPhones()?.isEmpty == true,
              case .notKnown = extra.service.phone(a.device.hex, pairing: pairing) else { return false }
        return true
    }

    func reconnect(_ phone: TransportPhone) async throws {
        let listening = await transportEventually {
            await self.extra.service.relayStatus()?.relays.first?.caughtUp == true
        }
        guard listening else { throw PhonePrivateFile.Unknown() }
        await phone.simulator.openSession()
        // A service that starts asks the phone for a session too. That one
        // would end the connection of whatever the test asks at that moment,
        // so go on only when the phone opens no further one.
        let ready = await transportEventually {
            let now = await phone.simulator.snapshot()
            guard now.reconciled else { return false }
            await transportPause(0.4)
            let later = await phone.simulator.snapshot()
            return later.reconciled && later.sessions == now.sessions
        }
        guard ready else { throw PhonePrivateFile.Unknown() }
    }

    /// The extra's process ends and starts again. A phone follows only one
    /// request for a session in five seconds and keeps the next one for
    /// later, in the middle of the test.
    func restartExtra() async {
        extra.clock.advance(seconds: 6)
        await extra.restart()
    }

    func stop() async {
        await extra.stop()
        await main.stop()
    }
}

extension PhoneChannelSelftest {
    @MainActor
    static func hostGrants(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        do {
            let association = try await world.start()
            let extra = world.extra
            let main = world.main
            let wrong = try LinkAssociation(computer: association.computer, mainPhone: association.mainPhone,
                                            mainPairing: association.mainPairing + 1, target: association.target, device: association.device)
            log.check("MG1 stale main pairing and withdrawn intent cannot issue", world.issue(wrong) == nil &&
                      world.issue(association, current: false) == nil)
            guard let first = world.issue(association), let next = world.issue(association) else { throw PhonePrivateFile.Unknown() }
            log.check("MG2 publication requires live intent, current secret and exact binding",
                      !world.publish(first, association) && !world.publish(next, wrong) &&
                      !world.publish(next, association, current: false) && world.publish(next, association))
            let payload = try next.payload()
            let secrets = [payload, LinkBase64URL.encode(next.secret), LinkHex.encode(next.secret)]
            let leaked = extra.filesInDirectory().contains { file in
                guard let data = extra.fileBytes(file) else { return false }
                return secrets.contains { data.range(of: Data($0.utf8)) != nil }
            }
            log.check("MG3 no grant payload or one-time secret in link files", !leaked)
            let lock = try PhonePrivateFile.lock(world.paths.lock, exclusive: true)
            let refused = !world.publish(next, association)
            lock.release()
            log.check("MG4 a busy registry denies immediately and recovers", refused && world.publish(next, association))
            try world.register("00000000-0000-4000-8000-000000000003")
            log.check("MG5 same name, different generation cannot use the grant", !world.publish(next, association))
            try world.register(world.generation)
            guard let computer = main.keys.current, let assistant = extra.keys.current else { throw PhonePrivateFile.Unknown() }
            var entropy = SystemEntropy()
            try world.submit(next, signer: LinkSecretKey.generate(entropy: &entropy))
            log.check("MG5d another signer cannot redeem the same secret",
                      extra.service.snapshot().devices.isEmpty && world.publish(next, association))
            main.keys.put(world.reserved)
            log.check("MG5a replaced computer identity blocks publication", !world.publish(next, association))
            main.keys.put(computer)
            extra.keys.put(world.reserved)
            log.check("MG5b saved extra key must still match the running owner", !world.publish(next, association))
            extra.keys.put(assistant)
            let pendingURL = extra.directory.appendingPathComponent(LinkFile.pairings.rawValue)
            let local = try Data(contentsOf: pendingURL)
            try PhonePrivateFile.write(Data("{}".utf8), pendingURL)
            log.check("MG5c unreadable local intent cannot publish from memory", !world.publish(next, association))
            try PhonePrivateFile.write(local, pendingURL)
            let bytes = try Data(contentsOf: world.publisher.pairings)
            try FileManager.default.removeItem(at: world.publisher.pairings)
            log.check("MG6 missing main pairings cannot publish", !world.publish(next, association))
            let alias = main.directory.appendingPathComponent("alternate")
            try PhonePrivateFile.write(bytes, alias)
            try FileManager.default.createSymbolicLink(at: world.publisher.pairings, withDestinationURL: alias)
            log.check("MG6a identical pairing bytes behind a link are not authority", !world.publish(next, association))
            try FileManager.default.removeItem(at: world.publisher.pairings)
            try PhonePrivateFile.write(bytes, world.publisher.pairings)
            log.check("MG6b valid files restored without replacing the pending offer", world.publish(next, association))
            extra.clock.advance(seconds: PairingOffer.lifetimeSeconds + 1)
            try world.submit(next, signer: world.reserved)
            log.check("MG7 delayed grant expires", !world.publish(next, association) && extra.service.snapshot().devices.isEmpty)
            extra.disk.failNextSaveForTesting(of: LinkFile.pairings.rawValue, .after)
            log.check("MG8 uncertain pending save never returns an offer", world.issue(association) == nil)
            await extra.restart()
            guard let pending = world.issue(association) else { throw PhonePrivateFile.Unknown() }
            main.disk.failNextSaveForTesting(of: LinkFile.pairings.rawValue, .before)
            let failed = main.service.unpair(association.mainPhone, erase: true)
            log.check("MG9 removal not committed leaves authority intact",
                      failed == .refused(.storage) && world.publish(pending, association))
            try world.submit(pending, signer: world.reserved)
            log.check("MG9a reserved signer redeems after recovery", extra.service.snapshot().devices.first?.association == association)
            guard PhoneLinkEpoch.writeFresh(directory: main.directory) == .written else { throw PhonePrivateFile.Unknown() }
            main.service.tickForTesting()
            await extra.restart()
            log.check("MG10 reset epoch fences old pairings even before file removal",
                      !world.publish(pending, association) && world.issue(association) == nil && !extra.service.snapshot().hasSet &&
                      extra.service.snapshot().erasuresOwed == 0)
        } catch { log.check("MG setup and service transitions completed", false) }
        await world.stop()

        let delayed = MembershipWorld(log, group)
        do {
            let a = try await delayed.start()
            guard let offer = delayed.issue(a) else { throw PhonePrivateFile.Unknown() }
            let stale = try Data(contentsOf: delayed.publisher.pairings)
            let removed = delayed.main.service.unpair(a.mainPhone)
            try delayed.submit(offer, signer: delayed.reserved)
            log.check("MG11 revocation invalidates unredeemed grants before the worker ticks",
                      removed == .taken && !delayed.publish(offer, a) && delayed.extra.service.snapshot().devices.isEmpty)
            try PhonePrivateFile.write(stale, delayed.publisher.pairings)
            delayed.main.service.tickForTesting()
            log.check("MG11a replaying the old main list cannot restore a retired grant",
                      !delayed.publish(offer, a) && delayed.issue(a) == nil)
        } catch { log.check("MG11 delayed redemption setup", false) }
        await delayed.stop()

        let siblings = MembershipWorld(log, group)
        do {
            let a = try await siblings.start()
            guard let first = siblings.issue(a) else { throw PhonePrivateFile.Unknown() }
            try siblings.submit(first, signer: siblings.reserved)
            let previous = try Data(contentsOf: siblings.publisher.document)
            guard await siblings.main.pairPhone(),
                  let second = siblings.main.service.pairedPhones()?.first(where: { $0.key != a.mainPhone })
            else { throw PhonePrivateFile.Unknown() }
            // Simulate a stop between the new pairing commit and publication.
            try PhonePrivateFile.write(previous, siblings.publisher.document)
            let blocked = siblings.extra.service.pairedPhones()?.isEmpty == true
            siblings.main.service.tickForTesting()
            log.check("MG12a only main refreshes a missing addition after an interrupted save",
                      blocked && siblings.extra.service.pairedPhones()?.first?.association == a)
            var entropy = SystemEntropy()
            let device = LinkSecretKey.generate(entropy: &entropy)
            let b = try LinkAssociation(computer: a.computer, mainPhone: second.key, mainPairing: second.pairingGeneration,
                                        target: a.target, device: device.publicKey)
            guard let offer = siblings.issue(b) else { throw PhonePrivateFile.Unknown() }
            try siblings.submit(offer, signer: device)
            await siblings.extra.service.stop()
            let removed = siblings.main.service.unpair(a.mainPhone, erase: true)
            siblings.extra.clock.advance(seconds: AssistantLink.retentionSeconds + 1)
            await siblings.extra.restart()
            let state = siblings.extra.service.snapshot()
            log.check("MG12 expired evidence cannot erase and a different main pairing stays live",
                      removed == .taken && state.erasuresOwed == 0 && state.devices.map(\.key) == [b.device] &&
                      siblings.extra.service.post("sibling", only: b.device) == .taken)
        } catch { log.check("MG12 sibling setup", false) }
        await siblings.stop()

        let leaving = MembershipWorld(log, group)
        do {
            let a = try await leaving.start()
            guard let offer = leaving.issue(a) else { throw PhonePrivateFile.Unknown() }
            try leaving.submit(offer, signer: leaving.reserved)
            await leaving.extra.service.stop()
            _ = await leaving.main.phones[0].simulator.forget()
            let gone = await transportEventually { leaving.main.service.pairedPhones()?.isEmpty == true }
            await leaving.main.service.stop()
            await leaving.extra.restart()
            let state = leaving.extra.service.snapshot()
            log.check("MG13 main phone leaving retires its offline extra without an erase order",
                      gone && state.devices.isEmpty && state.unpaired == 1 && state.erasuresOwed == 0)
        } catch { log.check("MG13 disconnect setup", false) }
        await leaving.stop()
    }

    @MainActor
    static func hostMembership(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        for offline in [false, true] {
            let world = MembershipWorld(log, group)
            do {
                let a = try await world.start()
                let main = world.main
                let extra = world.extra
                guard let offer = world.issue(a), world.publish(offer, a) else { throw PhonePrivateFile.Unknown() }
                let phone = try await world.redeem(offer)
                log.check("MM1 redeemed only by the reserved device", extra.service.pairedPhones()?.first?.association == a)
                guard let registration = pushRegister(token: "abcdef12") else { throw PhonePrivateFile.Unknown() }
                try await phone.simulator.request(registration)
                let registered = await transportEventually { extra.service.delivery.push?.first?.key == a.device.hex }
                log.check("MM1a push registration is scoped to the inherited phone", registered)
                await main.service.stop()
                await extra.restart()
                try await world.reconnect(phone)
                let chat = "membership-main-off"
                _ = try await phone.simulator.say(chat)
                let received = await transportEventually { extra.store.saveCalls[chat] == 1 }
                log.check("MM2 cold extra accepts while main is down", received && extra.service.post("reply") == .taken)
                let bytes = try Data(contentsOf: world.publisher.pairings)
                try PhonePrivateFile.write(Data("{}".utf8), world.publisher.pairings)
                await extra.restart()
                log.check("MM3 damaged main file neither dials nor erases", !extra.service.snapshot().hasSet &&
                          extra.service.snapshot().erasuresOwed == 0 && extra.service.post("blocked") == .refused(.filesNotKnown) &&
                          extra.service.delivery.push?.first?.key == a.device.hex)
                try PhonePrivateFile.write(bytes, world.publisher.pairings)
                extra.service.tickForTesting()
                log.check("MM4 restored authority reopens the original pairing",
                          extra.service.snapshot().hasSet && extra.service.pairedPhones()?.first?.association == a)
                await main.restart()
                try await world.reconnect(phone)
                guard await extra.pairPhone(), let legacy = await extra.device(1) else { throw PhonePrivateFile.Unknown() }
                let sibling = extra.phones[1]
                try PhonePrivateFile.write(Data("{}".utf8), world.publisher.pairings)
                let unaffected = extra.service.post("independent", only: legacy)
                log.check("MM4a independent link stays live during an authority failure",
                          unaffected == .taken && extra.service.pairedPhones()?.map(\.key) == [legacy])
                try PhonePrivateFile.write(bytes, world.publisher.pairings)
                let shown = await transportEventually { sibling.reports.shown.contains { $0.text == "independent" } }
                log.check("MM4b independent phone receives its own traffic", shown)
                if offline {
                    await extra.service.stop()
                    main.disk.failNextSaveForTesting(of: LinkFile.pairings.rawValue, .after)
                } else {
                    extra.store.phoneIntakeIsOpen = false
                    extra.store.holdInquiry = true
                    let inquiry = try ControlMessage(.stateGet, [.init("id", .string("membership")),
                                                                 .init("sections", .array([.string("status")]))])
                    try await phone.simulator.request(inquiry)
                    _ = try await phone.simulator.say("waiting-for-intake")
                    try await phone.simulator.sendFile([1, 2, 3], mimeType: "application/octet-stream",
                                                       hosts: [], client: nil, inline: true)
                    let queued = await transportEventually {
                        extra.service.snapshot().waiting >= 2 && extra.store.inquiry?.validity.isValid == true
                    }
                    log.check("MM5 queued carrier and suspended inquiry", queued)
                }
                let beforeRemoval = try Data(contentsOf: world.publisher.document)
                let removed = main.service.unpair(a.mainPhone, erase: offline)
                log.check("MM6 committed main removal including replacement before error", removed == .taken)
                if offline {
                    await main.service.stop()
                    // Even if main died before it journalled the exit, the
                    // committed removal still corroborates the exact pairing.
                    try PhonePrivateFile.write(beforeRemoval, world.publisher.document)
                    extra.clock.advance(seconds: 86_400)
                    await extra.restart()
                } else {
                    log.check("MM7 pending authority is invalid before the next worker tick",
                              extra.store.inquiry?.validity.isValid == false &&
                              extra.service.post("no delivery", only: a.device) != .taken)
                    extra.store.phoneIntakeIsOpen = true
                    extra.store.release()
                    extra.service.tickForTesting()
                }
                let left = extra.service.snapshot()
                log.check("MM8 removed worker traffic retired, independent phone remains",
                          left.devices.map(\.key) == [legacy] && left.waiting == 0 &&
                          left.erasuresOwed == (offline ? 1 : 0) && extra.store.saveCalls["waiting-for-intake"] == nil &&
                          extra.service.fileCountsForTesting.taken == 0 && extra.service.fileCountsForTesting.refused == 0 &&
                          extra.service.delivery.push?.isEmpty == true)
                await extra.restart()
                log.check("MM9 restart preserves keep or erase and the independent chat",
                          extra.service.snapshot().erasuresOwed == (offline ? 1 : 0) &&
                          extra.service.post("legacy still works", only: legacy) == .taken &&
                          extra.service.pairedPhones()?.map(\.key) == [legacy])
            } catch { log.check("MM setup and service transitions completed", false) }
            await world.stop()
        }
    }
}

// host-operations uses the same independent owners. Deliver a signed item
// synchronously so removal wins before the scheduled handler can start.
extension PhoneChannelSelftest {
    @MainActor
    static func revokedOperation(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        let extra = world.extra
        let saves = HostQuit.shared.savesOpenForTesting
        do {
            let association = try await world.start()
            // No concurrent relay handoff can hold the membership lock
            // while main removes the phone. The signed wraps enter below.
            await extra.relaysDown()
            guard let offer = world.issue(association) else { throw PhonePrivateFile.Unknown() }
            try world.submit(offer, signer: world.reserved)
            let service = extra.service
            guard let device = service.pairedPhones()?.first, device.association == association,
                  let key = association.target.key, let set = service.currentSetForTesting() else { throw PhonePrivateFile.Unknown() }
            let choice = try AssistantOperation.Choice(basis: String(repeating: "b", count: 64),
                                                       selection: PickerSelection(provider: "openai", model: "test", effort: .low))
            let operation = try AssistantOperation(operationID: "delegated", computer: association.computer,
                                                   target: association.target, revision: nil, action: .pick(choice))
            let request = try operation.request(id: "inherited", pairing: device.pairingGeneration)
            let now = extra.clock.now()
            let envelope = LinkEnvelope(body: .control(request), sentAt: now, messageID: "inherited", number: 1,
                                        generation: service.snapshot().wipeGeneration)
            let rumor = try envelope.rumor(from: association.device, to: key)
            var entropy = SystemEntropy()
            let wrap = try GiftWrap.wrap(rumor, author: world.reserved, recipient: key, delivery: .durable,
                                         now: now.seconds, entropy: &entropy)
            service.deliverForTesting(.wrap(wrap, relay: 0, live: true), from: set)
            let admitted = service.liveRequestsForTesting == 1 && extra.receiptState("inherited") == "started"
            let removed = world.main.service.unpair(association.mainPhone)
            let finished = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
            service.tickForTesting()
            log.check("OP20 main removal between admission and dispatch withdraws inherited authority",
                      admitted && removed == .taken && finished && service.liveRequestsForTesting == 0 &&
                      !service.upgradeWorkBusy && HostQuit.shared.savesOpenForTesting == saves &&
                      extra.store.operations == 0 && extra.store.legacyRequests == 0 && !extra.outboxHolds("provider_result") &&
                      service.pairedPhones()?.isEmpty == true)
        } catch { log.check("OP20 two-owner operation setup", false) }
        await world.stop()
    }
}

// host-push-route uses the private two-owner fixture above.
extension PhoneChannelSelftest {
    @MainActor
    static func extraPushRoute(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, _ seam: BlobEndpoint) async {
        let world = MembershipWorld(log, group)
        let extra = world.extra
        let configure = extra.adjust
        extra.adjust = { configuration in
            configure(&configuration)
            configuration.pushEndpoint = seam
        }
        do {
            let association = try await world.start()
            let main = world.main
            let askMain = try AssistantDiscovery.pushRouteRequest(id: "main")
            let mainReply = try await routeInquiry(main, main.phones[0], askMain)
            let supported = try AssistantDiscovery.supportsPushRoute(in: mainReply, for: askMain)
            log.check("PR27 a host without a push endpoint omits the flag",
                      !supported && mainReply.value("sections")?.member("assistants")?.member("push_route_v1") == nil)
            guard let offer = world.issue(association), world.publish(offer, association) else { throw PhonePrivateFile.Unknown() }
            let phone = try await world.redeem(offer)
            let ask = try AssistantDiscovery.pushRouteRequest(id: "extra")
            let state = try await routeInquiry(extra, phone, ask)
            let available = try AssistantDiscovery.supportsPushRoute(in: state, for: ask)
            log.check("PR28 an extra supports routing independently of main and the directory",
                      available && state.value("sections")?.member("assistants")?.member("computer") == nil)
            guard available else { throw PhonePrivateFile.Unknown() }
            let hint = String(repeating: "d", count: 32)
            try await phone.simulator.request(routeRegistration("extra-push", hint: hint))
            guard await transportEventually(10, { extra.service.delivery.push?.first?.notificationRoute == hint }),
                  let saved = extra.service.delivery.push?.first else { throw PhonePrivateFile.Unknown() }
            let current = extra.service.pingIsCurrent(saved)
            log.check("PR29 main revocation blocks the inherited ping before the next extra tick",
                      current() && main.service.unpair(association.mainPhone) == .taken && !current())
            await extra.restart()
            log.check("PR30 cold extra purges revoked registration",
                      extra.service.pairedPhones()?.isEmpty == true && extra.service.delivery.push?.isEmpty == true
                        && PhonePushDocument.registrations(in: extra.service.delivery.files)?.isEmpty == true)
        } catch { log.check("PR extra pairing and revocation", false) }
        await world.stop()
    }
}
