import BrigliaLink
import Foundation
import NIOPosix
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Keep sockaddr_un short even with a long TMPDIR. Create only the leaf,
/// without walking or tightening the shared temporary directory.
struct PhoneSocketFixtureRoot {
    enum Namespace: String { case phone, ledger }
    let url: URL
    private let identity: HostDir.FileIdentity

    private struct Failure: Error {
        let phase: String
        let code: Int32
    }

    private init(_ leaf: URL) throws {
        guard mkdir(leaf.path, 0o700) == 0 else { throw Failure(phase: "root-mkdir", code: errno) }
        var info = stat()
        guard lstat(leaf.path, &info) == 0 else { throw Failure(phase: "root-lstat", code: errno) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o7777 == 0o700 else { throw Failure(phase: "root-mode", code: EPERM) }
        identity = HostDir.FileIdentity(info)
        url = leaf
    }

    private func validate() throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw Failure(phase: "root-resolved", code: errno) }
        guard url.path.utf8.elementsEqual(url.resolvingSymlinksInPath().path.utf8),
              HostDir.FileIdentity(info) == identity, info.st_mode & 0o7777 == 0o700,
              (try? PhonePrivateFile.directory(url)) != nil else { throw Failure(phase: "root-check", code: EPERM) }
    }

    static func make(_ namespace: Namespace, _ log: TransportLog) throws -> Self {
        let leaf = try SelftestOwnerImage.phoneParent()
            .appendingPathComponent("\(namespace.rawValue)-\(UUID().uuidString)", isDirectory: true)
        do {
            let root = try Self(leaf)
            // Even our own empty private directory must be refused on reuse.
            do {
                _ = try Self(leaf)
                throw Failure(phase: "root-reuse", code: EIO)
            } catch let failure as Failure {
                guard failure.phase == "root-mkdir", failure.code == EEXIST else {
                    root.remove()
                    throw failure
                }
            }
            try root.validate()
            return root
        } catch let failure as Failure {
            log.check(failure.phase, false)
            throw failure
        }
    }

    func remove() {
        guard (try? validate()) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Reopened for every transport submission. Simulates loss on either side
/// of the durable result replacement without keeping a receipt in memory.
private struct EnrollmentTestLedger: PhoneEnrollmentLedger {
    let root: URL
    var interrupt: String? = nil

    func file(_ key: PhoneEnrollmentKey) -> URL {
        let fields = [key.computer.hex, key.caller.hex, String(key.pairing), key.operationID]
        return root.appendingPathComponent(SettingsDigest.of(fields.joined(separator: "/")))
    }

    func claim(_ key: PhoneEnrollmentKey, current: () -> Bool) throws -> PhoneEnrollmentClaim {
        let url = file(key)
        let lock = try PhonePrivateFile.lock(root.appendingPathComponent("ledger.lock"), exclusive: true, create: true)
        defer { lock.release() }
        guard current() else { throw PhonePrivateFile.Unknown() }
        if let bytes = try PhonePrivateFile.read(url) {
            let pieces = bytes.split(separator: 10)
            guard let body = pieces.first, Data(body) == key.contents else { return .conflict }
            guard pieces.count == 2 else { return .uncertain }
            return try .replay(AssistantOperationResult(json: LinkJSON.parse(bytes: Array(pieces[1]), maximumBytes: 2048)))
        }
        try PhonePrivateFile.write(key.contents, url)
        return .reserved
    }

    func commit(_ key: PhoneEnrollmentKey, result: AssistantOperationResult, current: () -> Bool) throws {
        let lock = try PhonePrivateFile.lock(root.appendingPathComponent("ledger.lock"), exclusive: true, create: true)
        defer { lock.release() }
        guard interrupt != "before", try PhonePrivateFile.read(file(key)) == key.contents, current() else { throw PhonePrivateFile.Unknown() }
        try PhonePrivateFile.write(key.contents + Data([10]) + Data(result.json.encoded().utf8), file(key))
        if interrupt == "after" { throw PhonePrivateFile.Unknown() }
    }
}

@MainActor
private final class EnrollmentWorld {
    typealias Owners = PhoneEnrollmentOwners
    typealias File = PhonePrivateFile
    let scratch: PhoneSocketFixtureRoot
    var root: URL { scratch.url }
    let main: ChannelWorld
    let extra: ChannelWorld
    let publisher: PhoneMainMembership
    let identity: PhonePublicIdentity
    let source: PhoneExtraMembership
    let mainSocket = AppChatSocketServer()
    let extraSocket = AppChatSocketServer()
    let generation = "00000000-0000-4000-8000-000000000022"
    let primary = "00000000-0000-4000-8000-000000000011"
    var instances: [ProfileFileLock] = []
    var members: [MemberLease] = []
    var owners: Owners!
    var peer: Owners!
    var phase: StaticString = "fixture storage"
    var id = 0
    var result: AssistantOperationResult?
    var published = false
    var twice = false
    var failed = false
    var done = false
    var request: ControlMessage?
    var ledger: URL { root.appendingPathComponent("ledger") }
    var paths: AssistantRegistry.Paths { .init(root: publisher.registry) }
    var row: MachineDirectory.Member { .init(id: "work", generation: generation, name: "Work", character: .ginger) }

    init(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) throws {
        let scratch = try PhoneSocketFixtureRoot.make(.phone, log)
        self.scratch = scratch
        let root = scratch.url
        let a = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: root.appendingPathComponent("a"))
        let b = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: root.appendingPathComponent("b"))
        main = a
        extra = b
        func publicKey(_ keys: ChannelKeyBox) -> PhonePublicIdentity {
            PhonePublicIdentity(stamp: {
                guard let key = keys.current else { throw File.Unknown() }
                return SettingsDigest.of(key.publicKey.hex)
            }, readOwn: {
                guard case .value(let key) = keys.store.publicIdentity() else { throw File.Unknown() }
                return key
            })
        }
        let pub = PhoneMainMembership(root: a.directory, identity: publicKey(a.keys),
                                      registry: root.appendingPathComponent("shared"), storeLock: nil)
        publisher = pub
        identity = publicKey(b.keys)
        let source = PhoneExtraMembership(main: pub, root: b.directory, profile: "work", identity: identity, config: nil)
        self.source = source
        a.adjust = { $0.mainMembership = pub }
        b.adjust = { $0.extraMembership = source }
    }

    func register(_ generation: String) throws {
        try AssistantRegistry.withLock(paths) { doc in
            doc = .init(version: 1, records: [
                AssistantRegistry.newRecord(name: "default", displayName: "First", generation: primary),
                AssistantRegistry.newRecord(name: "work", displayName: "Work", generation: generation)
            ])
        }
    }

    func start() async throws {
        try PrivateStorage.ensureDirectory(ledger)
        try register(generation)
        func home(_ world: ChannelWorld, _ profile: String) throws -> Owners.Home {
            let data = world.directory
            let home = Owners.Home(data: data, config: data.appendingPathComponent("config"), members: data.appendingPathComponent("members"))
            try PrivateStorage.ensureDirectory(data)
            try PrivateStorage.ensureDirectory(home.config)
            let url = data.appendingPathComponent("instance.lock")
            try File.write(Data("\(getpid()) daemon\n".utf8), url)
            instances.append(try File.lock(url, exclusive: true))
            members.append(try MemberLease.create(in: home.members, role: "assistant", sessionKind: "daemon", profile: profile))
            return home
        }
        phase = "main lease"
        let a = try home(main, "default")
        try SelftestOwnerImage.verifySidecar(members[0])
        phase = "extra lease"
        let b = try home(extra, "work")
        try SelftestOwnerImage.verifySidecar(members[1])
        phase = "owner image identity"
        guard let image = FirstAddAdmission.executableIdentity else { throw File.Unknown() }
        owners = Owners(main: a, extra: b, registry: publisher.registry, profile: "work", generation: generation,
                        localMain: true, image: image, testLease: members[0].uuid)
        peer = Owners(main: a, extra: b, registry: publisher.registry, profile: "work", generation: generation,
                      localMain: false, image: image, testLease: members[1].uuid)
        phase = "loopback pairing"
        await main.startRelays()
        await extra.startRelays()
        await main.restart()
        await extra.restart()
        guard await main.pairPhone(), await main.pairPhone() else { throw File.Unknown() }
        phase = "main listener"
        try mainSocket.startForEnrollmentTesting(.init(owners: owners, service: main.service, defaults: main.addresses), path: a.socket.path)
        phase = "extra listener"
        try listen()
    }

    func listen(defaults: [String]? = nil) throws {
        try extraSocket.startForEnrollmentTesting(.init(owners: peer, service: extra.service, defaults: defaults ?? extra.addresses),
                                                   path: peer.extra.socket.path)
    }

    func stop() async {
        main.store.enrollment = nil
        extraSocket.stop()
        mainSocket.stop()
        await extra.stop()
        await main.stop()
        for member in members { member.release() }
        for instance in instances { instance.release() }
        scratch.remove()
    }

    func operation(_ id: String, _ reserved: LinkSecretKey, key: LinkPublicKey? = nil) throws -> AssistantOperation {
        guard let computer = main.keys.current?.publicKey else { throw File.Unknown() }
        return try AssistantOperation(operationID: id, computer: computer,
                                      target: AssistantIdentity(id: "work", generation: generation, key: key),
                                      revision: 1, action: .enroll(device: reserved.publicKey))
    }

    func ask(_ operation: AssistantOperation, from index: Int = 0, reusingID: String? = nil,
             interrupt: String? = nil, epoch: Int64? = nil,
             beforePublish: (@MainActor (PhoneRequestValidity) async -> Void)? = nil) async throws {
        guard let caller = await main.device(index), let device = main.service.pairedPhones()?.first(where: { $0.key == caller })
        else { throw File.Unknown() }
        if reusingID == nil { id += 1 }
        let control = try operation.request(id: reusingID ?? "enrollment-\(id)", pairing: epoch ?? device.pairingGeneration)
        request = control
        done = false
        result = nil
        failed = false
        published = false
        twice = false
        let coordinator = PhoneEnrollmentCoordinator(service: main.service, ledger: EnrollmentTestLedger(root: ledger, interrupt: interrupt),
                                                       fixture: (owners, identity))
        let active = PhoneRequestValidity()
        main.store.enrollment = { [weak self] message, context in
            guard let self, message.requestID == control.requestID, context.device == caller,
                  context.pairingGeneration == device.pairingGeneration else { return }
            defer { self.done = true }
            do {
                let outcome = try await coordinator.enroll(context: context, operation: operation, revision: 1,
                                                           target: operation.target, current: { active.isValid })
                self.result = outcome.result
                await beforePublish?(active)
                self.published = await outcome.publishOnce()
                self.twice = await outcome.publishOnce()
            } catch { self.failed = true }
        }
        let before = main.store.operations
        try await main.phones[index].simulator.request(control)
        if control.number("pairing") != device.pairingGeneration {
            try await main.observeRejectedEnrollment(control, device: device, before: before)
        }
        guard await transportEventually(12, { self.done }) else { throw File.Unknown() }
        main.store.enrollment = nil
    }

    func grants(to index: Int) async -> [ControlMessage] {
        guard case .value(let phone) = main.phones[index].store.loadKey(),
              let computer = main.keys.current?.publicKey else { return [] }
        let events = await main.publishedEvents()
        return events.compactMap { event in
            guard event.kind == GiftWrap.ephemeralKind,
                  let opened = try? GiftWrap.unwrap(event, recipient: phone, now: main.clock.now().seconds, acceptSigner: { $0 == computer }),
                  let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: phone.publicKey),
                  envelope.number == nil, case .control(let message) = envelope.body, message.has("grant") else { return nil }
            return message
        }
    }

    func happy(_ log: TransportLog) async throws {
        phase = "initial owner inspection"
        _ = try owners.inspect()
        phase = "empty extra readiness"
        let empty = try await PhoneEnrollmentCoordinator.readiness(for: row, revision: 1, fixture: owners)
        phase = "grant exchange"
        log.check("EN1 inspecting an empty extra never mints a key", empty.identity.key == nil && extra.keys.counts.saves == 0)
        var entropy = SystemEntropy()
        let reserved = LinkSecretKey.generate(entropy: &entropy)
        let op = try operation("first", reserved)
        try await ask(op)
        guard let result, let request, let epoch = request.number("pairing"),
              let key = extra.keys.current?.publicKey, let caller = await main.device(),
              await transportEventually(10, { await self.grants(to: 0).count == 1 }),
              let control = await grants(to: 0).first else { throw File.Unknown() }
        let offer = try AssistantEnrollment.offer(in: control, for: request, result: result, main: op.computer,
                                                  pairing: epoch, now: main.clock.now())
        let other = await grants(to: 1)
        log.check("EN2 resolved once and delivered only to the requesting live connection",
                  published && !twice && other.isEmpty && result.target.key == key && offer.assistant == key &&
                  extra.keys.counts.saves == 1 && extra.service.openOfferSerial == 0)
        let secrets = try [offer.payload(), LinkBase64URL.encode(offer.secret), LinkHex.encode(offer.secret)]
        let paths = FileManager.default.enumerator(atPath: root.path)
        var spill = false
        while let file = paths?.nextObject() as? String {
            let url = root.appendingPathComponent(file)
            guard (try? File.info(url)) != nil, let bytes = try File.read(url) else { continue }
            if secrets.contains(where: { bytes.range(of: Data($0.utf8)) != nil }) { spill = true }
        }
        log.check("EN3 no offer in receipts, roster, ledger, outbox, diagnostics or chat",
                  !spill && main.store.ids.isEmpty && main.phones.allSatisfy { phone in
                      !phone.reports.reports.contains { if case .notice(let value) = $0 { return value.contains("grant") }; return false }
                  })
        let pending = extra.fileBytes(LinkFile.pairings.rawValue)
        await main.restart()
        guard await transportEventually(10, { await self.main.service.relayStatus()?.relays.first?.caughtUp == true }) else {
            throw File.Unknown()
        }
        await main.phones[0].simulator.openSession()
        guard await transportEventually(10, { await self.main.phones[0].simulator.snapshot().reconciled &&
            self.main.service.isConnected(caller) }) else { throw File.Unknown() }
        phase = "second main session after restart"
        guard let second = await main.device(1), second != caller,
              let peer = main.service.pairedPhones()?.first(where: { $0.key == second }),
              peer.association == nil, peer.pairingGeneration != epoch else { throw File.Unknown() }
        await main.phones[1].simulator.openSession()
        guard await transportEventually(10, { await self.main.phones[1].simulator.snapshot().reconciled &&
            self.main.service.isConnected(second) }) else { throw File.Unknown() }
        phase = "original grant replay"
        try await ask(op)
        log.check("EN4 lost public receipt is replayed without another offer", self.result == result && !published &&
                  pending == extra.fileBytes(LinkFile.pairings.rawValue))
        try await ask(operation("first", LinkSecretKey.generate(entropy: &entropy)))
        log.check("EN5 changed canonical contents conflict", self.result?.code == .conflict && !published)
        let phone = extra.makePhone()
        extra.phones.append(phone)
        await phone.simulator.start()
        try await phone.simulator.pair(payload: offer.payload(), reservedForTesting: reserved)
        guard await transportEventually(20, { await phone.simulator.snapshot().reconciled }) else { throw File.Unknown() }
        _ = try await phone.simulator.say("after-grant")
        let received = await transportEventually { self.extra.store.saveCalls["after-grant"] == 1 }
        log.check("EN6 first enrollment reaches chat with the intended binding", received &&
                  extra.service.pairedPhones()?.first?.association?.mainPhone == caller)
        phase = "independent pairing"
        guard await extra.pairPhone(), let independent = await extra.device(1) else { throw File.Unknown() }
        let original = extra.service.pairedPhones()
        // Check the actual links, since replacing one would preserve the count.
        func linksIntact(_ operation: AssistantOperation) -> Bool {
            guard case .enroll(let fresh) = operation.action, let original, original.count == 2,
                  let inherited = original.first(where: { $0.key == reserved.publicKey })?.association,
                  inherited.mainPhone == caller, inherited.mainPairing == epoch, inherited.target == operation.target,
                  original.contains(where: { $0.key == independent && $0.association == nil }),
                  let current = extra.service.pairedPhones(), current.count == original.count else { return false }
            return original.allSatisfy { prior in
                prior.key != fresh && current.contains {
                    $0.key == prior.key && $0.pairingGeneration == prior.pairingGeneration && $0.association == prior.association
                }
            }
        }
        func outcomeDetail() -> String {
            "result=\(self.result?.code.rawValue ?? "none") failed=\(failed) published=\(published) twice=\(twice)"
        }
        func postsAcknowledged() -> Bool {
            guard let devices = extra.service.pairedPhones(), devices.count == 2 else { return false }
            return devices.allSatisfy { $0.acknowledged == $0.counter }
        }
        // A redeemed association blocks another device for that main pairing.
        // Keep the same request ID and operation for the other signer's own ledger.
        func refuseDuplicate(_ operation: AssistantOperation, _ label: String,
                             secondGrants: [ControlMessage]) async throws -> String {
            guard let before = extra.fileBytes(LinkFile.pairings.rawValue) else { throw File.Unknown() }
            try await ask(operation)
            guard let requestID = self.request?.requestID else { throw File.Unknown() }
            let unchanged = extra.fileBytes(LinkFile.pairings.rawValue) == before
            let text = "after-refusal-\(operation.operationID)"
            let taken = extra.service.post(text, only: reserved.publicKey) == .taken
            let received = await transportEventually(10) { self.extra.shown(0).contains(text) && postsAcknowledged() }
            let firstOffers = await grants(to: 0)
            let otherOffers = await grants(to: 1)
            log.check(label, self.result?.code == .unavailable && self.result?.matches(operation) == true &&
                      !failed && !published && !twice && unchanged && linksIntact(operation) &&
                      taken && received && !extra.shown(1).contains(text) &&
                      firstOffers == [control] && otherOffers == secondGrants,
                      "\(outcomeDetail()) unchanged=\(unchanged) chat=\(received) grants=\(firstOffers.count)/\(otherOffers.count)")
            return requestID
        }
        var legacyPost = "skipped"
        func recordPost(_ taken: Bool) -> Bool {
            legacyPost = taken ? "taken" : "not-taken"
            return taken
        }
        phase = "known-key duplicate refusal"
        let again = try operation("known", LinkSecretKey.generate(entropy: &entropy), key: key)
        let knownID = try await refuseDuplicate(again, "EN7-duplicate original caller cannot add another device", secondGrants: [])
        phase = "known-key enrollment"
        try await ask(again, from: 1, reusingID: knownID)
        let posted = recordPost(extra.service.post("legacy", only: independent) == .taken)
        log.check("EN7 existing links and ordinary offers survive a known-key enrollment",
                  published && extra.keys.counts.saves == 1 && extra.service.pairedPhones()?.count == 2 &&
                  posted,
                  "\(outcomeDetail()) saves=\(extra.keys.counts.saves) legacyPost=\(legacyPost)")
        log.check("EN7a known-key request keeps both original pairings", linksIntact(again))
        let delivered = await transportEventually { self.extra.shown(1).contains("legacy") }
        log.check("EN8 independent legacy link still delivers", delivered, "legacyPost=\(legacyPost)")
        phase = "known-key grant recipient"
        let arrived = await transportEventually(10) { await self.grants(to: 1).count == 1 }
        let firstOffers = await grants(to: 0)
        let secondOffers = await grants(to: 1)
        let knownOffer = secondOffers.first.flatMap { grant -> PairingOffer? in
            guard let request = self.request, let result = self.result else { return nil }
            return try? AssistantEnrollment.offer(in: grant, for: request, result: result, main: again.computer,
                                                  pairing: peer.pairingGeneration, now: main.clock.now())
        }
        log.check("EN7b only the second main phone gets the matching known-key grant",
                  arrived && firstOffers == [control] && secondOffers.count == 1 && knownOffer?.assistant == key &&
                  !failed && !twice && self.result?.code == .applied && !extra.shown(0).contains("legacy"),
                  "\(outcomeDetail()) grants=\(firstOffers.count)/\(secondOffers.count)")
        // The legacy acknowledgement also writes the pairings file.
        phase = "legacy delivery acknowledgement"
        guard await transportEventually(10, { postsAcknowledged() }) else { throw File.Unknown() }
        phase = "known-key readiness"
        let connected = try await PhoneEnrollmentCoordinator.readiness(for: row, revision: 1, fixture: owners)
        log.check("EN9 readiness reports the owner's existing key", connected.identity.key == key)
        phase = "disconnect operation duplicate refusal"
        let disconnected = try operation("disconnect", LinkSecretKey.generate(entropy: &entropy), key: key)
        let disconnectID = try await refuseDuplicate(disconnected,
            "EN10-duplicate original caller cannot replace the pending grant", secondGrants: secondOffers)
        phase = "disconnect before grant publication"
        guard let prior = extra.fileBytes(LinkFile.pairings.rawValue) else { throw File.Unknown() }
        var lost = false
        var committed: Data?
        try await ask(disconnected, from: 1, reusingID: disconnectID) { _ in
            committed = self.extra.fileBytes(LinkFile.pairings.rawValue)
            await self.main.relaysDown()
            lost = await transportEventually { self.main.service.snapshot().relaysUp == 0 }
        }
        log.check("EN10 a disconnected requesting relay cannot take the delayed grant",
                  lost && self.result?.code == .applied && !published && !twice,
                  "\(outcomeDetail()) relaysDown=\(lost)")
        log.check("EN10a disconnected request keeps both original pairings", linksIntact(disconnected))
        let peerDown = await transportEventually(10) { await self.main.phones[1].simulator.snapshot().relaysUp == 0 }
        let finalFirst = await grants(to: 0)
        let finalSecond = await grants(to: 1)
        log.check("EN10b committed replacement reaches neither phone after disconnect",
                  peerDown && committed != nil && committed != prior && committed == extra.fileBytes(LinkFile.pairings.rawValue) &&
                  self.result?.matches(disconnected) == true && self.request?.number("pairing") == peer.pairingGeneration &&
                  finalFirst == [control] && finalSecond == secondOffers && finalSecond.count == 1,
                  "\(outcomeDetail()) peerDown=\(peerDown) grants=\(finalFirst.count)/\(finalSecond.count)")
    }

    func failures(_ log: TransportLog) async throws {
        phase = "denial setup"
        var entropy = SystemEntropy()
        func next(_ id: String) throws -> AssistantOperation {
            try operation(id, LinkSecretKey.generate(entropy: &entropy), key: extra.keys.current?.publicKey)
        }
        guard let caller = await main.device(), let entry = main.service.pairedPhones()?.first(where: { $0.key == caller }),
              let journal = try publisher.record()?.identity else { throw File.Unknown() }
        let intent = try PhoneEnrollmentIntent(operation: next("schema"), phone: caller, pairing: entry.pairingGeneration,
                                               wipe: main.service.snapshot().wipeGeneration, journal: journal)
        let fabricated = PhoneRequestContext(device: caller, requestID: "unregistered", pairingGeneration: entry.pairingGeneration,
                                             wipeGeneration: intent.wipe, validity: PhoneRequestValidity())
        let coordinator = PhoneEnrollmentCoordinator(service: main.service, ledger: EnrollmentTestLedger(root: ledger),
                                                     fixture: (owners, identity))
        let refused = try? await coordinator.enroll(context: fabricated, operation: intent.operation, revision: 1,
                                                    target: intent.operation.target, current: { true })
        log.check("EF0f copied public fields cannot mint a request context", refused == nil && extra.keys.current == nil)
        let fields = intent.json.members ?? []
        let extended = LinkJSON.object(fields + [.init("path", .string("ignored"))])
        let repeated = LinkJSON.object(fields + Array(fields.prefix(1)))
        log.check("EF0 closed intent rejects extra fields and duplicate names",
                  (try? PhoneEnrollmentIntent(json: extended)) == nil &&
                  (try? LinkJSON.parse(repeated.encoded(), maximumBytes: PhoneEnrollmentSocket.limit)) == nil)
        var foreign = owners!
        foreign.testLease = members[1].uuid
        let impostor = try? await PhoneEnrollmentCoordinator.readiness(for: row, revision: 1, fixture: foreign)
        log.check("EF0a a same-user caller without the main owner's descriptor cannot inspect", impostor == nil)
        let side = members[1].sidecarURL
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.moveItem(at: side, to: alias)
        try FileManager.default.createSymbolicLink(at: side, withDestinationURL: alias)
        let linked = try? await PhoneEnrollmentCoordinator.readiness(for: row, revision: 1, fixture: owners)
        try FileManager.default.removeItem(at: side)
        try FileManager.default.moveItem(at: alias, to: side)
        log.check("EF0b a symlinked live sidecar is unknown", linked == nil)
        phase = "restored sidecar owner inspection"
        let timed = try owners.inspect()
        phase = "denial exchange"
        let late = try? PhoneEnrollmentSocket.request(owners, pair: timed, evidence: nil,
                                                      deadline: PhoneEnrollmentSocket.now - 1, current: { true })
        log.check("EF0c an expired request cannot connect", late == nil)
        let untrusted = try MemberLease.create(in: owners.main.members, role: "assistant", sessionKind: "daemon", profile: "default")
        try await ask(next("ambiguous"))
        log.check("EF1 ambiguous peer refused", !published && result?.code == .unavailable)
        untrusted.release()
        try register("00000000-0000-4000-8000-000000000033")
        try await ask(next("generation"))
        log.check("EF2 stale generation refused", !published && result?.code == .unavailable)
        try register(generation)
        try await ask(next("wrong-epoch"), epoch: 999)
        log.check("EF3 wrong pairing cannot obtain a live context", failed && !published)
        extraSocket.stop()
        try await ask(next("offline"))
        log.check("EF4 offline sibling unavailable", result?.code == .unavailable)
        peer.testLease = members[0].uuid
        try listen()
        try await ask(next("wrong-owner"))
        log.check("EF4a live socket without its own extra lease cannot authorize issuance",
                  result?.code == .unavailable && extra.keys.current == nil)
        extraSocket.stop()
        peer.testLease = members[1].uuid
        try listen(defaults: [])
        try await ask(next("no-relay"))
        log.check("EF4b failed dry offer leaves a fresh owner untouched",
                  result?.code == .unavailable && extra.keys.counts.saves == 0)
        extraSocket.stop()
        try listen()
        let file = extra.directory.appendingPathComponent(LinkFile.pairings.rawValue)
        try File.write(Data("{}".utf8), file)
        try await ask(next("orphan"))
        log.check("EF5 orphaned link cannot be adopted", result?.code == .unavailable && extra.keys.current == nil)
        try FileManager.default.removeItem(at: file)
        extra.keys.setUnreadable(true)
        try await ask(next("unreadable"))
        extra.keys.setUnreadable(false)
        log.check("EF6 unknown storage is never absence", result?.code == .unavailable && extra.keys.current == nil)
        let pending = try next("ambiguous-commit")
        try await ask(pending, interrupt: "before")
        let saved = try File.read(file)
        try await ask(pending)
        log.check("EF7 started operation stays uncertain after reopening the ledger",
                  failed && !published && saved != nil && saved == extra.fileBytes(LinkFile.pairings.rawValue))
        try await ask(operation("omitted", LinkSecretKey.generate(entropy: &entropy)))
        log.check("EF7a an omitted key cannot match a provisioned extra",
                  result?.code == .unavailable && !published && saved == extra.fileBytes(LinkFile.pairings.rawValue))
        try await ask(operation("wrong-key", LinkSecretKey.generate(entropy: &entropy),
                                key: LinkSecretKey.generate(entropy: &entropy).publicKey))
        log.check("EF7b a different known key cannot replace the running identity",
                  result?.code == .unavailable && !published && saved == extra.fileBytes(LinkFile.pairings.rawValue))
        let lost = try next("lost")
        try await ask(lost, interrupt: "after")
        let second = try File.read(file)
        try await ask(lost)
        log.check("EF8 lost completion recovers only the applied receipt", !published && result?.code == .applied &&
                  second != saved && second == extra.fileBytes(LinkFile.pairings.rawValue))
        try await ask(next("cancel")) { $0.revoke() }
        log.check("EF9 withdrawn intent drops the single-use delivery", result?.code == .applied && !published && !twice)
        guard let key = extra.keys.current else { throw File.Unknown() }
        let replacement = LinkSecretKey.generate(entropy: &entropy)
        try await ask(next("key")) { _ in self.extra.keys.put(replacement) }
        log.check("EF10 replaced extra key fences a delayed handoff", result?.code == .applied && !published)
        extra.keys.put(key)
        var original: Data?
        try await ask(next("damage")) { _ in
            original = try? File.read(file)
            try? File.write(Data("{}".utf8), file)
        }
        log.check("EF10a corrupt pending state blocks publication", original != nil && result?.code == .applied && !published)
        guard let savedOriginal = original else { throw File.Unknown() }
        try File.write(savedOriginal, file)
        try await ask(next("missing")) { _ in
            original = try? File.read(file)
            try? FileManager.default.removeItem(at: file)
        }
        log.check("EF10b missing pending state blocks publication", result?.code == .applied && !published)
        let uncertain = try? await PhoneEnrollmentCoordinator.readiness(for: row, revision: 1, fixture: owners)
        log.check("EF10d missing live state cannot appear as an empty assistant", uncertain == nil)
        guard let recovered = original else { throw File.Unknown() }
        try File.write(recovered, file)
        var competed = false
        let association = try LinkAssociation(computer: intent.operation.computer, mainPhone: caller, mainPairing: entry.pairingGeneration,
                                              target: AssistantIdentity(id: "work", generation: generation, key: key.publicKey),
                                              device: LinkSecretKey.generate(entropy: &entropy).publicKey)
        try await ask(next("compete")) { _ in
            competed = (try? self.extra.service.issueGrant(association, name: "Work", defaultRelays: self.extra.addresses,
                                                            current: { true }).get()) != nil
        }
        log.check("EF10c a competing grant withdraws only its predecessor", competed && result?.code == .applied && !published)
        try await ask(next("withdraw")) { _ in self.extra.service.cancelPairingOffer() }
        log.check("EF10e owner withdrawal invalidates a delayed grant", result?.code == .applied && !published)
        try await ask(next("expiry")) { _ in self.main.clock.advance(seconds: PairingOffer.lifetimeSeconds + 1) }
        log.check("EF11 expired grant dropped", result?.code == .applied && !published)
        extra.clock.advance(seconds: PairingOffer.lifetimeSeconds + 1)
        var revoked = false
        try await ask(next("revoke")) { _ in revoked = self.main.service.unpair(caller) == .taken }
        let leaked = await grants(to: 0)
        log.check("EF12 revocation after commit prevents handoff and every delayed grant stays private",
                  revoked && result?.code == .applied && !published && leaked.isEmpty)
        try await meanwhile(log)
    }

    /// The other assistant's own link goes on while a grant is made: a
    /// second passes, a phone's message is saved. That refuses nothing, so
    /// the grant is made again. A lasting reason still ends it at once.
    private func meanwhile(_ log: TransportLog) async throws {
        phase = "second main phone session"
        guard let second = await main.device(1),
              let device = main.service.pairedPhones()?.first(where: { $0.key == second }),
              let key = extra.keys.current?.publicKey, let computer = main.keys.current?.publicKey else { throw File.Unknown() }
        await main.phones[1].simulator.openSession()
        guard await transportEventually(10, { await self.main.phones[1].simulator.snapshot().reconciled &&
            self.main.service.isConnected(second) }) else { throw File.Unknown() }
        phase = "grant with a step in between"
        var entropy = SystemEntropy()
        // `step` runs in the first try only. The result is the number of tries.
        func ask(_ id: String, at moment: PhoneLinkService.GrantMoment,
                 _ step: @escaping @MainActor () async -> Void) async throws -> Int {
            var tries = 0
            let service = extra.service
            service.grantStepForTesting = { (reached: PhoneLinkService.GrantMoment) in
                guard reached == moment else { return }
                tries += 1
                if tries == 1 { await step() }
            }
            defer { service.grantStepForTesting = nil }
            try await self.ask(operation(id, LinkSecretKey.generate(entropy: &entropy), key: key), from: 1)
            return tries
        }
        func detail(_ tries: Int) -> String {
            "result=\(result?.code.rawValue ?? "none") failed=\(failed) published=\(published) tries=\(tries)"
        }
        var tries = try await ask("next-step", at: .prepared) { self.extra.service.tickForTesting() }
        log.check("EF13 a second that passes while a grant is made only has it made again",
                  result?.code == .applied && published && !twice && tries == 2, detail(tries))
        tries = try await ask("next-step-saved", at: .saved) {
            self.extra.service.tickForTesting()
            // The saved grant is read back by the tick after it.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                self.extra.service.tickForTesting()
            }
        }
        log.check("EF13a the same second right after the grant was saved",
                  result?.code == .applied && published && !twice && tries == 2, detail(tries))
        let association = try LinkAssociation(computer: computer, mainPhone: second, mainPairing: device.pairingGeneration,
                                              target: AssistantIdentity(id: "work", generation: generation, key: key),
                                              device: LinkSecretKey.generate(entropy: &entropy).publicKey)
        var moved = false
        func save() {
            let before = extra.fileBytes(LinkFile.pairings.rawValue)
            let other = extra.service.issueGrant(association, name: "Work", defaultRelays: extra.addresses, current: { true })
            if case .success = other { moved = before != extra.fileBytes(LinkFile.pairings.rawValue) }
        }
        let moments: [(id: String, at: PhoneLinkService.GrantMoment, label: String)] = [
            (id: "saved-since", at: .looked, label: "EF13b phones that were saved since the look only have the grant made again"),
            (id: "saved-agreed", at: .agreed, label: "EF13c the same when both sides had agreed on the grant"),
            (id: "saved-made", at: .made, label: "EF13d the same when the grant was made but not handed over"),
        ]
        for moment in moments {
            moved = false
            tries = try await ask(moment.id, at: moment.at) { save() }
            log.check(moment.label, moved && result?.code == .applied && published && !twice && tries == 2,
                      "\(detail(tries)) moved=\(moved)")
        }
        tries = try await ask("closed", at: .saved) { self.extra.store.phonePairingIsAdmitted = false }
        extra.store.phonePairingIsAdmitted = true
        log.check("EF14 an assistant that takes no phones now ends the grant at once",
                  result?.code == .unavailable && !published && tries == 1, detail(tries))
        extra.service.tickForTesting()
        tries = try await ask("stopped", at: .prepared) { await self.extra.service.stop() }
        log.check("EF14a an assistant that stops ends the grant at once",
                  result?.code == .unavailable && !published && tries == 1, detail(tries))
    }
}

extension PhoneChannelSelftest {
    @MainActor
    static func hostEnrollment(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup, failures: Bool) async {
        do {
            let world = try EnrollmentWorld(log, group)
            do {
                try await world.start()
                if failures { try await world.failures(log) } else { try await world.happy(log) }
            } catch { log.check("Enrollment loopback exchange completed", false, String(describing: world.phase)) }
            await world.stop()
        } catch { log.check("Enrollment fixture created", false) }
    }
}
