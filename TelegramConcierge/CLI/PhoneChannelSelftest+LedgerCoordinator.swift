import BrigliaLink
import Foundation
import NIOPosix
#if os(Linux)
import Glibc
#else
import Darwin
#endif

extension PhoneChannelSelftest {
    /// Two independent owners, private stores and the genuine request,
    /// membership, ticket and handoff predicates. Lose the result after
    /// the page replacement while the issuing owner still has its offer.
    @MainActor
    static func ledgerCoordinator(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async throws {
        typealias File = PhonePrivateFile
        typealias Owners = PhoneEnrollmentOwners
        let scratch = try PhoneSocketFixtureRoot.make(.ledger, log)
        let root = scratch.url
        defer { scratch.remove() }
        let main = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: root.appendingPathComponent("a"))
        let extra = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: root.appendingPathComponent("b"))
        let a = AppChatSocketServer(), b = AppChatSocketServer()
        var locks: [ProfileFileLock] = []
        var members: [MemberLease] = []
        defer {
            a.stop()
            b.stop()
            for lease in members { lease.release() }
            for lock in locks { lock.release() }
        }
        func identity(_ box: ChannelKeyBox) -> PhonePublicIdentity {
            PhonePublicIdentity(stamp: {
                guard let value = box.current else { throw File.Unknown() }
                return SettingsDigest.of(value.publicKey.hex)
            }, readOwn: {
                guard let value = box.current else { throw File.Unknown() }
                return value.publicKey
            })
        }
        let registry = root.appendingPathComponent("shared")
        let generation = "00000000-0000-4000-8000-000000000022"
        let publisher = PhoneMainMembership(root: main.directory, identity: identity(main.keys), registry: registry, storeLock: nil)
        let source = PhoneExtraMembership(main: publisher, root: extra.directory, profile: "work",
                                          identity: identity(extra.keys), config: nil)
        main.adjust = { $0.mainMembership = publisher }
        extra.adjust = { $0.extraMembership = source }
        func register(_ row: String) throws {
            try AssistantRegistry.withLock(.init(root: registry)) { document in
                document = .init(version: 1, records: [
                    AssistantRegistry.newRecord(name: "default", displayName: "First", generation: "00000000-0000-4000-8000-000000000011"),
                    AssistantRegistry.newRecord(name: "work", displayName: "Work", generation: row)
                ])
            }
        }
        func home(_ data: URL, profile: String) throws -> Owners.Home {
            let home = Owners.Home(data: data, config: data.appendingPathComponent("config"), members: data.appendingPathComponent("members"))
            try PrivateStorage.ensureDirectory(data)
            try PrivateStorage.ensureDirectory(home.config)
            let url = data.appendingPathComponent("instance.lock")
            try File.write(Data("\(getpid()) daemon\n".utf8), url)
            locks.append(try File.lock(url, exclusive: true))
            let member = try MemberLease.create(in: home.members, role: "assistant", sessionKind: "daemon", profile: profile)
            members.append(member)
            try SelftestOwnerImage.verifySidecar(member)
            return home
        }
        try register(generation)
        let first = try home(main.directory, profile: "default")
        let second = try home(extra.directory, profile: "work")
        guard let image = FirstAddAdmission.executableIdentity else { throw File.Unknown() }
        func peer(_ local: Bool) -> Owners {
            Owners(main: first, extra: second, registry: registry, profile: "work", generation: generation,
                   localMain: local, image: image, testLease: members[local ? 0 : 1].uuid)
        }
        let store = PhoneOperationStore(root: main.directory)
        try store.initialize()
        await main.startRelays()
        await extra.startRelays()
        await main.restart()
        await extra.restart()
        do {
            guard await main.pairPhone(), let phone = await main.device(), let computer = main.keys.current?.publicKey,
                  let pairing = main.service.pairedPhones()?.first?.pairingGeneration else { throw File.Unknown() }
            try a.startForEnrollmentTesting(.init(owners: peer(true), service: main.service, defaults: main.addresses),
                                            path: first.socket.path)
            try b.startForEnrollmentTesting(.init(owners: peer(false), service: extra.service, defaults: extra.addresses),
                                            path: second.socket.path)
            let device = try LinkSecretKey(bytes: Array(repeating: 6, count: 32)).publicKey
            func operation(_ id: String, known: LinkPublicKey?) throws -> AssistantOperation {
                try .init(operationID: id, computer: computer, target: .init(id: "work", generation: generation, key: known),
                          revision: 1, action: .enroll(device: device))
            }
            var serial = 0
            func ask(_ operation: AssistantOperation, revision: Int64 = 1,
                     loseCommit: Bool = false, first: (@MainActor () -> Void)? = nil) async throws -> (AssistantOperationResult?, Bool) {
                serial += 1
                let message = try operation.request(id: "submission-\(serial)", pairing: pairing)
                var finished = false
                var result: AssistantOperationResult?
                var published = false
                let started = TransportFlag()
                var storage = store
                if loseCommit {
                    storage.checkpoint = { phase in
                        if phase == .afterPage && !started.isOn { throw File.Unknown() }
                        if phase == .afterIndex { started.turnOff() }
                    }
                }
                let operations = PhoneOperationGuard(computer: computer, store: storage)
                main.store.enrollment = { incoming, context in
                    guard incoming.requestID == message.requestID else { return }
                    defer { finished = true }
                    first?()
                    let ledger = DurablePhoneEnrollmentLedger(operations: operations, context: context)
                    let coordinator = PhoneEnrollmentCoordinator(service: main.service, ledger: ledger,
                                                                 fixture: (peer(true), source.identity))
                    do {
                        let op = try AssistantOperation(request: incoming, assistant: computer, pairing: context.pairingGeneration)
                        let outcome = try await coordinator.enroll(context: context, operation: op, revision: revision,
                                                                   target: op.target, current: { true })
                        result = outcome.result
                        published = await outcome.publishOnce()
                        let repeated = await outcome.publishOnce()
                        log.check("OL21 a handoff cannot be used twice", !repeated)
                    } catch { result = nil }
                }
                defer { main.store.enrollment = nil }
                try await main.phones[0].simulator.request(message)
                guard await transportEventually(12, { finished }) else { throw File.Unknown() }
                return (result, published)
            }
            let original = try operation("lost", known: nil)
            let lost = try await ask(original, loseCommit: true)
            guard let key = extra.keys.current?.publicKey, let saved = extra.fileBytes(LinkFile.pairings.rawValue)
            else { throw File.Unknown() }
            await main.restart()
            guard await transportEventually(10, { await main.service.relayStatus()?.relays.first?.caughtUp == true })
            else { throw File.Unknown() }
            await main.phones[0].simulator.openSession()
            guard await transportEventually(10, {
                await main.phones[0].simulator.snapshot().reconciled && main.service.isConnected(phone)
            }) else { throw File.Unknown() }
            let retry = try await ask(original)
            log.check("OL22 lost completion only replays the public resolution", lost.0 == nil && !lost.1 &&
                      retry.0?.code == .applied && retry.0?.target.key == key && !retry.1 &&
                      saved == extra.fileBytes(LinkFile.pairings.rawValue))
            let fresh = try operation("fresh", known: key)
            let success = try await ask(fresh)
            guard let applied = success.0, applied.code == .applied, success.1 else { throw File.Unknown() }
            let request = try fresh.request(id: "submission-\(serial)", pairing: pairing)
            guard case .value(let recipient) = main.phones[0].store.loadKey() else { throw File.Unknown() }
            func delivered() async -> [PairingOffer] {
                let events = await main.publishedEvents()
                return events.compactMap { event in
                    guard event.kind == GiftWrap.ephemeralKind,
                          let opened = try? GiftWrap.unwrap(event, recipient: recipient, now: main.clock.now().seconds,
                                                           acceptSigner: { $0 == computer }),
                          let envelope = try? LinkEnvelope(rumor: opened.rumor, recipient: recipient.publicKey),
                          envelope.number == nil, case .control(let control) = envelope.body else { return nil }
                    return try? AssistantEnrollment.offer(in: control, for: request, result: applied, main: computer,
                                                          pairing: pairing, now: main.clock.now())
                }
            }
            guard await transportEventually(10, { await delivered().count == 1 }),
                  let offer = await delivered().first else { throw File.Unknown() }
            let forbidden = try [offer.payload(), LinkHex.encode(offer.secret), LinkBase64URL.encode(offer.secret),
                                 LinkHex.encode(recipient.secretBytes()), "submission-", "Work"]
            let folder = main.directory.appendingPathComponent("machine").appendingPathComponent(PhoneOperationStore.folder)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                guard let data = try File.read(file, limit: PhoneOperationStore.limit),
                      !forbidden.contains(where: { data.range(of: Data($0.utf8)) != nil }) else { throw File.Unknown() }
            }
            log.check("OL28 delivered offer and synthetic key material stay out of durable bindings", true)
            /// Somebody uses the file from the claim on, for so long.
            func during(_ file: URL, _ seconds: Double, _ operation: AssistantOperation) async throws
                -> (code: AssistantOperationResult.Code?, published: Bool, early: Bool) {
                let held = TransportFlag()
                var over: Task<Void, Never>?
                let told = try await ask(operation, first: {
                    guard let lock = try? File.lock(file, exclusive: true) else { return }
                    over = Task { await transportPause(seconds); lock.release(); held.turnOff() }
                })
                guard let over else { throw File.Unknown() }
                let early = held.isOn
                await over.value
                return (told.0?.code, told.1, early)
            }
            // The list of the assistants is first read after the claim.
            let refusal = try operation("in-use", known: key)
            let busy = try await during(AssistantRegistry.Paths(root: registry).lock, 5, refusal)
            let kept = try await ask(refusal)
            let next = try await ask(operation("next", known: key))
            log.check("OL30 a new connection that meets a file in use is told so, and the next one works",
                      busy.code == .busy && !busy.published && busy.early && kept.0?.code == .unavailable && !kept.1 &&
                      next.0?.code == .applied && next.1)
            let brief = try await during(main.directory.appendingPathComponent("machine").appendingPathComponent(PhoneOperationStore.mutex),
                                         1, operation("brief", known: key))
            log.check("OL31 a store in use for a second at the claim only delays a new connection",
                      brief.code == .applied && brief.published && !brief.early)
            let pending = extra.fileBytes(LinkFile.pairings.rawValue)
            try register("00000000-0000-4000-8000-000000000033")
            let later = try await ask(fresh, revision: 4)
            let conflict = try await ask(operation("fresh", known: nil), revision: 4)
            log.check("OL23 fresh authorization replays ahead of roster checks without issuing again",
                      later.0 == applied && !later.1 && conflict.0?.code == .conflict && !conflict.1 &&
                      pending == extra.fileBytes(LinkFile.pairings.rawValue) && extra.keys.counts.saves == 1)
            let stale = try operation("stale", known: key)
            let refused = try await ask(stale, revision: 4)
            let again = try await ask(stale)
            log.check("OL24 a committed refusal stays terminal", refused.0?.code == .stale && again.0 == refused.0 && !again.1)
            let removal = main.service.unpair(phone)
            let wiped = main.service.snapshot().wipeGeneration
            let denied = try? PhoneEnrollmentIntent.authenticated(publisher, computer: computer, phone: phone,
                                                                   pairing: pairing, wipe: wiped, local: true) { _ in true }
            log.check("OL25 removed phone cannot reach the reservation or replay boundary", removal == .taken && denied == nil)
        } catch {
            await extra.stop()
            await main.stop()
            throw error
        }
        await extra.stop()
        await main.stop()
    }
}
