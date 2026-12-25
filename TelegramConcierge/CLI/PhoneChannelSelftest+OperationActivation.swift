import BrigliaLink
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// No service, transport, selected-profile changes or credential store. The
/// fixture replaces manager capture only. Use real pairing documents,
/// production admission, descriptors, durable writes and guarded outcomes.
private struct ActivationLab: Sendable {
    typealias Activation = PhoneOperationActivation
    typealias Store = PhoneOperationStore
    typealias Denied = PhonePrivateFile.Unknown
    typealias Ledger = DurablePhoneEnrollmentLedger
    let log: TransportLog
    let home: URL
    let computer: LinkPublicKey
    let caller: LinkPublicKey
    let assistant: LinkPublicKey
    let operation: AssistantOperation
    let pick: AssistantOperation
    let result: AssistantOperationResult

    var root: URL { home.appendingPathComponent("data") }
    var config: URL { home.appendingPathComponent("configuration") }
    var extra: URL { home.appendingPathComponent("extra") }
    var machine: URL { root.appendingPathComponent("machine") }
    var upgrade: URL { machine.appendingPathComponent("upgrade") }
    var gate: URL { upgrade.appendingPathComponent("upgrade.lock") }
    var fence: URL { root.appendingPathComponent("memory-replacement.lock") }
    var seal: URL { config.appendingPathComponent(Store.installation) }
    var confirmed: URL { root.appendingPathComponent(Store.confirmed) }
    var mutex: URL { machine.appendingPathComponent(Store.mutex) }
    var folder: URL { machine.appendingPathComponent(Store.folder) }
    var index: URL { folder.appendingPathComponent(Store.index) }
    var key: PhoneEnrollmentKey { requestKey(operation) }

    func requestKey(_ operation: AssistantOperation) -> PhoneEnrollmentKey {
        .init(caller: caller, pairing: 1, computer: computer, operationID: operation.operationID,
              contents: Data(operation.json.encoded().utf8))
    }

    init(_ log: TransportLog, in home: URL) throws {
        self.log = log
        self.home = home
        func publicKey(_ n: UInt8) throws -> LinkPublicKey {
            try LinkSecretKey(bytes: Array(repeating: n, count: 32)).publicKey
        }
        computer = try publicKey(1)
        caller = try publicKey(2)
        assistant = try publicKey(3)
        operation = try AssistantOperation(operationID: "one", computer: computer,
                                            target: .init(id: "work", generation: "row", key: nil),
                                            revision: 3, action: .enroll(device: publicKey(4)))
        let target = try AssistantIdentity(id: "work", generation: "row", key: assistant)
        result = try AssistantOperationResult(for: operation, code: .applied, resolved: target, revision: 3)
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                   selection: PickerSelection(provider: "openai", model: "test", effort: .high))
        pick = try AssistantOperation(operationID: "one", computer: computer, target: target,
                                     revision: nil, action: .pick(choice))
        for dir in [upgrade, config, extra] { try PrivateStorage.ensureDirectory(dir) }
        for dir in [root, extra] { try pairing(in: dir) }
    }

    func pairing(in data: URL, generation: Int = 1, wipe: Int = 0) throws {
        let bytes = Data("""
        {"v":1,"wipe":\(wipe),"pairings":\(generation),"retired":[],"devices":[
        {"key":"\(caller.hex)","paired":1,"name":"Phone","pairing":\(generation),
        "counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":0}]}
        """.utf8)
        try PhonePrivateFile.write(bytes, data.appendingPathComponent(LinkFile.pairings.rawValue))
    }

    func context() -> PhoneRequestContext {
        .init(device: caller, requestID: "inquiry", pairingGeneration: 1, wipeGeneration: 0,
              validity: PhoneRequestValidity())
    }

    func source(_ original: PhoneRequestContext? = nil, local: URL? = nil, identity: LinkPublicKey? = nil,
                live: TransportFlag = TransportFlag(),
                checkpoint: @escaping @Sendable (Activation.Phase) throws -> Void = { _ in }) throws -> Activation {
        try Activation.fixture(root: root, configuration: config, local: local ?? root, computer: identity ?? computer,
                               context: original ?? context(), checkpoint: checkpoint) {
            guard live.isOn else { throw Denied() }
        }
    }

    func absent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    func refused<T>(_ body: () async throws -> T) async -> Bool {
        do { _ = try await body(); return false } catch { return true }
    }

    func open(_ other: AssistantOperation? = nil) async throws -> Ledger {
        let fresh = context()
        return try await Ledger(operations: source(fresh).reopen(other ?? operation), context: fresh)
    }

    func replay() async throws {
        let ledger = try await open()
        guard case .replay(let saved) = try ledger.claim(key, current: { true }), saved == result else { throw Denied() }
    }

    func admission(phase: inout StaticString) async throws {
        let original = context()
        let old = try ControlMessage(.stateGet, [.init("id", .string("inquiry")),
                                                 .init("sections", .array([.string("status")]))])
        guard !Activation.optedIn(old, original),
              !Activation.optedIn(try AssistantDiscovery.pushRouteRequest(id: "inquiry"), original),
              !Activation.optedIn(try AssistantDiscovery.directoryRequest(id: "wrong"), original),
              Activation.optedIn(try AssistantDiscovery.directoryRequest(id: "inquiry"), original),
              Activation.optedIn(try AssistantDiscovery.pickerRequest(id: "inquiry"), original) else { throw Denied() }
        log.check("OA1 legacy and unrelated inquiries cannot select activation", absent(seal))
        let first = try source(original)
        let secondary = try source(local: extra)
        // A bad ancestor or pairing would also make every negative probe refuse.
        phase = "configuration root"
        _ = try Store.openRoot(config)
        phase = "main caller"
        try first.check()
        phase = "extra caller"
        try secondary.check()
        phase = "admission refusals"
        guard await refused({ try await first.reopen(operation) }),
              await refused({ try await secondary.prepare() }),
              await refused({ try await secondary.reopen() }),
              await refused({ try await secondary.reopen(pick) }) else { throw Denied() }
        log.check("OA2 ordinary requests and extras cannot provision", [seal, confirmed, mutex, folder, fence, gate].allSatisfy(absent))

        original.validity.revoke()
        let live = TransportFlag()
        let stale = try source(live: live)
        live.turnOff()
        guard await refused({ try await first.prepare() }), await refused({ try await stale.prepare() }) else { throw Denied() }
        try pairing(in: root, generation: 2)
        guard await refused({ try await source().prepare() }) else { throw Denied() }
        try pairing(in: root, wipe: 1)
        guard await refused({ try await source().prepare() }) else { throw Denied() }
        try pairing(in: root)
        log.check("OA3 revoked, stopped, re-paired and wiped callers leave no trace", absent(seal) && absent(gate))

        let contested = try source()
        for url in [gate, fence] {
            let held = try PhonePrivateFile.lock(url, exclusive: true, create: true)
            defer { held.release() }
            guard await refused({ try await contested.prepare() }), absent(seal) else { throw Denied() }
        }
        let journal = upgrade.appendingPathComponent("journal.json")
        try PhonePrivateFile.write(Data("unknown".utf8), journal)
        guard await refused({ try await contested.prepare() }) else { throw Denied() }
        try FileManager.default.removeItem(at: journal)
        log.check("OA4 first add, upgrade, recovery and replacement exclude provisioning", absent(seal))

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await refused { try await contested.prepare() }
        }
        let stopped = await cancelled.value
        log.check("OA5 cancellation precedes intent", stopped && absent(seal))

        phase = "before intent"
        let lost = context()
        guard await refused({ try await source(lost) { if $0 == .beforeIntent { lost.validity.revoke() } }.prepare() }),
              absent(seal) else { throw Denied() }
        guard !lost.validity.isValid else { throw Denied() }
        phase = "before ready"
        let failed = TransportFlag()
        guard await refused({ try await source(live: failed) { if $0 == .beforeReady { failed.turnOff() } }.prepare() }),
              !failed.isOn, !absent(index), await refused({ try await open() }) else {
            if failed.isOn { phase = "installation staging" }
            throw Denied()
        }
        log.check("OA6 authority is sampled again after staging and before publication", true)

        phase = "solo recovery"
        // Legacy solo has neither registry nor membership. Make unrelated
        // files unusable, including chat, and check their exact contents.
        let unrelated = [config.appendingPathComponent("secrets.json"), root.appendingPathComponent("conversation.json"),
                         root.appendingPathComponent(LinkFile.outbox.rawValue), root.appendingPathComponent(LinkFile.receipts.rawValue)]
        let canary = Data("unrelated-canary".utf8)
        for url in unrelated {
            try PhonePrivateFile.write(canary, url)
            guard chmod(url.path, 0) == 0 else { throw Denied() }
        }
        try await source().prepare()
        let ready = try Data(contentsOf: seal)
        try await source().prepare()
        _ = try await open()
        try await secondary.reopen()
        for url in unrelated {
            guard chmod(url.path, 0o600) == 0, try Data(contentsOf: url) == canary else { throw Denied() }
        }
        log.check("OA7 solo upgrade is idempotent and needs no accounts, chat or membership",
                  try Data(contentsOf: seal) == ready && absent(root.appendingPathComponent(PhoneMainMembership.lockName)))
        // A restored backup or a new phone link has another key or other
        // files. That must not lock the phones out of this installation.
        try await source(identity: assistant).prepare()
        guard try Data(contentsOf: seal) == ready,
              await refused({ try await secondary.reopen(operation) }) else { throw Denied() }
        log.check("OA8 a changed main key keeps the installation, extras only reopen for picker", true)

        phase = "restart locks and validity"
        for file in [fence, gate, mutex] {
            let held = try PhonePrivateFile.lock(file, exclusive: true)
            defer { held.release() }
            guard await refused({ try await open() }), await refused({ try await source().prepare() }) else { throw Denied() }
        }
        log.check("OA9 nonblocking contention also excludes restarts", true)

        let authorized = context()
        let operations = try await source(authorized).reopen(operation)
        let different = Ledger(operations: operations, context: context())
        guard await refused({ try different.claim(key, current: { true }) }) else { throw Denied() }
        authorized.validity.revoke()
        let invalid = Ledger(operations: operations, context: authorized)
        guard await refused({ try invalid.claim(key, current: { true }) }) else { throw Denied() }
        let oldHandle = try await open()
        try PhonePrivateFile.write(Data("1\n".utf8), root.appendingPathComponent(ReplacementEpoch.fileName))
        guard await refused({ try oldHandle.claim(key, current: { true }) }) else { throw Denied() }
        log.check("OA10 an open handle retains its exact validity and replacement epoch", true)
    }

    func commit() async throws {
        let fresh = context()
        let operations = try await source(fresh).reopen(operation)
        var storage = operations.store
        let claiming = TransportFlag()
        storage.checkpoint = { phase in
            if phase == .afterPage && !claiming.isOn { throw Denied() }
        }
        let ledger = Ledger(operations: .init(computer: computer, store: storage), context: fresh)
        guard case .reserved = try ledger.claim(key, current: { true }) else { throw Denied() }
        claiming.turnOff()
        guard await refused({ try ledger.commit(key, result: result, current: { true }) }) else { throw Denied() }
        try await source().prepare()
        try await replay()
        log.check("OA11 committed outcome survives loss of its reply before index advance", true)
        try PhonePrivateFile.write(Data("2\n".utf8), root.appendingPathComponent(ReplacementEpoch.fileName))
        try await replay()
        log.check("OA12 fresh authority replays across memory replacement", true)

        let signer = context()
        let guardExtra = try await source(signer, local: extra).reopen(pick)
        let scope = PickerService.Scope(computer: computer, target: pick.target)
        let service = PickerService(current: { scope }, authorized: { _, _ in true }, pairingValid: { _ in true })
        let authority = UpgradeAuthority.phone(device: caller.hex, pairing: "paired", generation: 1,
                                               link: assistant.hex, wipe: 0, switchEpoch: "unchanged")
        let access = try PickerService.Access.phone(scope: scope, authority: authority, context: signer)
        let answer = try await guardExtra.picker(pick, access: access, service: service)
        try FileManager.default.removeItem(at: extra)
        try await replay()
        log.check("OA13 extra picker shares the slot and assistant removal retains the outcome", answer == .conflict)
    }

    func damage() async throws {
        let fm = FileManager.default
        let moved = home.appendingPathComponent("moved")
        let handle = try await open()
        func closed() async -> Bool {
            guard await refused({ try await source().prepare() }), await refused({ try await open() }),
                  await refused({ try handle.claim(key, current: { true }) }) else { return false }
            return true
        }
        for path in [seal, confirmed, index, folder, mutex] {
            try fm.moveItem(at: path, to: moved)
            guard await closed(), absent(path) else { throw Denied() }
            try fm.createSymbolicLink(at: path, withDestinationURL: moved)
            guard await closed() else { throw Denied() }
            try fm.removeItem(at: path)
            try fm.moveItem(at: moved, to: path)
        }
        try await replay()
        log.check("OA14 missing or linked installation, confirmation, index and mutex are never repaired", true)
    }

    func rollback() async throws {
        let fm = FileManager.default
        try await source().prepare()
        let empty = try Data(contentsOf: index)
        let ledger = try await open()
        guard case .reserved = try ledger.claim(key, current: { true }) else { throw Denied() }
        try ledger.commit(key, result: result, current: { true })
        let binding = try PhoneOperationGuard.Binding(key, computer: computer)
        let page = folder.appendingPathComponent(String(binding.slot.prefix(2)) + ".json")
        try fm.removeItem(at: page)
        guard await refused({ try await open().claim(key, current: { true }) }) else { throw Denied() }
        try PhonePrivateFile.write(empty, index)
        guard await refused({ try await open() }), await refused({ try await source().prepare() }) else { throw Denied() }
        log.check("OA15 a valid empty index over a lost committed page cannot authorize replay", absent(page))
        try fm.moveItem(at: machine, to: home.appendingPathComponent("retired"))
        try PrivateStorage.ensureDirectory(upgrade)
        guard await refused({ try await source().prepare() }), await refused({ try await open() }) else { throw Denied() }
        log.check("OA16 loss of the machine subtree cannot authorize first use", absent(gate) && absent(mutex))
    }

    func publications() async throws {
        try await source().prepare()
        let signer = context()
        var storage = try await source(signer).reopen(self.operation).store
        let active = TransportFlag()
        storage.checkpoint = { phase in
            if phase == .beforeRename && !active.isOn { signer.validity.revoke() }
        }
        let ledger = Ledger(operations: .init(computer: computer, store: storage), context: signer)
        guard case .reserved = try ledger.claim(key, current: { true }) else { throw Denied() }
        active.turnOff()
        guard await refused({ try ledger.commit(key, result: result, current: { true }) }),
              !signer.validity.isValid, case .uncertain = try await open().claim(key, current: { true }) else { throw Denied() }
        log.check("OA28 revocation at terminal rename leaves only the durable reservation", true)
    }

    static func interruptions(_ log: TransportLog, in home: URL) async throws {
        let phases: [Activation.Phase] = [.beforeIntent, .intent, .mutex, .folder, .index, .confirmed, .beforeReady, .ready]
        for (i, phase) in phases.enumerated() {
            let lab = try Self(log, in: home.appendingPathComponent("interrupted-\(i)"))
            let reached = TransportFlag()
            let first = try lab.source { step in
                if step == phase { reached.turnOff(); throw Denied() }
            }
            guard await lab.refused({ try await first.prepare() }), !reached.isOn else { throw Denied() }
            if phase != .ready {
                guard await lab.refused({ try await lab.open() }) else { throw Denied() }
            }
            try await lab.source().prepare()
            let ledger = try await lab.open()
            guard case .reserved = try ledger.claim(lab.key, current: { true }) else { throw Denied() }
            try await lab.source().prepare()
            let fresh = try await lab.open()
            guard case .uncertain = try fresh.claim(lab.key, current: { true }) else { throw Denied() }
            log.check("OA17.\(i) only an initial empty store resumes after \(phase)", true)
        }

        let lab = try Self(log, in: home.appendingPathComponent("post-write"))
        let old = HostDir.failReplaceFlushForTesting
        defer { HostDir.failReplaceFlushForTesting = old }
        HostDir.failReplaceFlushForTesting = { $0 == Store.index }
        guard await lab.refused({ try await lab.source().prepare() }), !lab.absent(lab.index),
              lab.absent(lab.confirmed) else { throw Denied() }
        HostDir.failReplaceFlushForTesting = old
        try await lab.source().prepare()
        let ledger = try await lab.open()
        guard case .reserved = try ledger.claim(lab.key, current: { true }) else { throw Denied() }
        HostDir.failReplaceFlushForTesting = { $0 == Store.index }
        guard await lab.refused({ try ledger.commit(lab.key, result: lab.result, current: { true }) }) else { throw Denied() }
        HostDir.failReplaceFlushForTesting = old
        try await lab.replay()
        guard let recovered = try PhonePrivateFile.read(lab.index, limit: Store.limit),
              try PhonePrivateFile.read(lab.confirmed) == Data(RuntimeFS.sha256(recovered).utf8) else { throw Denied() }
        log.check("OA18 a visible but unflushed index is verified against its exact predecessor", true)

        let partial = try Self(log, in: home.appendingPathComponent("unexpected"))
        let stop = try partial.source { if $0 == .folder { throw Denied() } }
        guard await partial.refused({ try await stop.prepare() }) else { throw Denied() }
        let page = partial.folder.appendingPathComponent("a0.json")
        try PhonePrivateFile.write(Data("unknown".utf8), page)
        guard await partial.refused({ try await partial.source().prepare() }) else { throw Denied() }
        log.check("OA19 residual page prevents empty-store recovery", partial.absent(partial.index))

        let changed = try Self(log, in: home.appendingPathComponent("changed"))
        let stale = try changed.source { if $0 == .beforeReady { try changed.pairing(in: changed.root, generation: 2) } }
        guard await changed.refused({ try await stale.prepare() }) else { throw Denied() }
        try changed.pairing(in: changed.root)
        guard await changed.refused({ try await changed.open() }) else { throw Denied() }
        log.check("OA20 a new pairing at publication prevents readiness", !changed.absent(changed.confirmed))

        let racing = try Self(log, in: home.appendingPathComponent("racing"))
        let contended = TransportFlag()
        let other = try racing.source()
        let winner = try racing.source { step in
            if step == .beforeIntent {
                do { try other.withStore(preparing: true) { _, _ in } }
                catch { contended.turnOff() }
            }
        }
        try await winner.prepare()
        _ = try await racing.open()
        log.check("OA21 concurrent provisioners cannot publish two intents", !contended.isOn)
    }

    // MARK: A save that ends early

    /// The program ends, or it goes on without the right to finish. The
    /// second one ends after the index and before its confirmation.
    enum Ending: CaseIterable { case crash, unconfirmed, permission, cancelled }

    /// A ledger whose save ends at `phase`, once `waits` is off.
    func ending(_ ending: Ending, at phase: Store.Phase, _ operation: AssistantOperation,
                after waits: TransportFlag) async throws -> Ledger {
        let signer = context()
        var storage = try await source(signer).reopen(operation).store
        storage.checkpoint = { step in
            guard step == phase, !waits.isOn else { return }
            switch ending {
            case .crash, .unconfirmed: throw Denied()
            case .permission: signer.validity.revoke()
            case .cancelled: withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        return Ledger(operations: .init(computer: computer, store: storage), context: signer)
    }

    /// In a task of its own, which an ending may cancel. Then what a
    /// program that ended leaves behind.
    func endsEarly(_ ending: Ending, _ save: @escaping @Sendable () throws -> Void) async throws -> Bool {
        let refused = await Task { do { try save(); return false } catch { return true } }.value
        if ending == .crash {
            try PhonePrivateFile.write(Data("half".utf8), folder.appendingPathComponent(".00.json.tmp-\(UUID().uuidString)"))
        }
        if ending == .unconfirmed {
            guard let fields = try Store.decode(Data(contentsOf: index)).arrayValue, fields.count == 2,
                  let previous = fields[0].stringValue else { throw Denied() }
            try PhonePrivateFile.write(Data(previous.utf8), confirmed)
        }
        return refused
    }

    /// The phone's next question gets the list, and nothing is left to finish.
    func lists(_ ready: Data) async -> Bool {
        guard (try? await source().reopenDirectory(expectedSeal: ready)) != nil else { return false }
        return (try? source().verifiedReadySeal(directorySeal: ready)) == ready
    }

    func applied(_ operation: AssistantOperation) throws -> AssistantOperationResult {
        try .init(for: operation, code: .applied, resolved: result.target, revision: 3)
    }

    /// What a phone is told that sends this request now. Only "reserved"
    /// lets it be carried out.
    func answer(_ other: AssistantOperation? = nil) async -> String {
        let operation = other ?? self.operation
        guard let ledger = try? await open(operation),
              let claim = try? ledger.claim(requestKey(operation), current: { true }) else { return "refused" }
        switch claim {
        case .reserved: return "reserved"
        case .uncertain: return "uncertain"
        case .conflict: return "conflict"
        case .replay(let saved): return saved == (try? applied(operation)) ? "replay" : "another result"
        }
    }

    /// Another request that is kept on the same page as the first one.
    func neighbour() throws -> AssistantOperation {
        let page = try PhoneOperationGuard.Binding(key, computer: computer).slot.prefix(2)
        for n in 0..<10_000 {
            let other = try AssistantOperation(operationID: "next-\(n)", computer: computer, target: operation.target,
                                               revision: 3, action: operation.action)
            if try PhoneOperationGuard.Binding(requestKey(other), computer: computer).slot.hasPrefix(page) { return other }
        }
        throw Denied()
    }

    static func endings(_ log: TransportLog, in home: URL) async throws {
        var lists = [String](), requests = [String](), neighbours = [String]()
        var other: AssistantOperation?
        for ending in Ending.allCases {
            for phase in [Store.Phase.allocated, .beforeRename, .afterPage, .afterIndex] {
                if ending == .unconfirmed, phase != .allocated, phase != .afterIndex { continue }
                let name = "\(ending) at \(phase)"
                let lab = try Self(log, in: home.appendingPathComponent("ending-\(ending)-\(phase)"))
                try await lab.source().prepare()
                let ready = try Data(contentsOf: lab.seal)
                let waits = TransportFlag()
                waits.turnOff()
                let first = try await lab.ending(ending, at: phase, lab.operation, after: waits)
                let key = lab.key
                let early = try await lab.endsEarly(ending) { _ = try first.claim(key, current: { true }) }
                let left = try RuntimeFS.sha256(Data(contentsOf: lab.index))
                if await !lab.lists(ready) { lists.append(name) }

                // Once the request itself was saved, nobody can tell any
                // more whether it was carried out, so it never is again.
                let saved = phase == .afterPage || phase == .afterIndex
                let told = await [lab.answer(), lab.answer()]
                if !early || told != (saved ? ["uncertain", "uncertain"] : ["reserved", "uncertain"]) {
                    requests.append("\(name): \(told)")
                }
                if !saved, try Store.decode(Data(contentsOf: lab.index)).arrayValue?.first != .string(left) {
                    requests.append("\(name): allocated a second time")
                }

                let next = try other ?? lab.neighbour()
                other = next
                let nextKey = lab.requestKey(next), result = try lab.applied(next)
                let commits = TransportFlag()
                let second = try await lab.ending(ending, at: phase, next, after: commits)
                guard case .reserved? = try? second.claim(nextKey, current: { true }) else {
                    neighbours.append("\(name): refused")
                    continue
                }
                // An outcome never needs a new page.
                if phase == .allocated { continue }
                commits.turnOff()
                let cut = try await lab.endsEarly(ending) { try second.commit(nextKey, result: result, current: { true }) }
                if await !lab.lists(ready) { lists.append("\(name), an outcome") }
                let kept = await lab.answer(next)
                if !cut || kept != (saved ? "replay" : "uncertain") { neighbours.append("\(name): \(kept)") }
            }
        }
        log.check("OA29 wherever the save of a request ends early, the phone's next question gets the list",
                  lists.isEmpty, lists.joined(separator: ", "))
        log.check("OA30 the request itself is reserved once at most, and at its next try if nothing of it was saved",
                  requests.isEmpty, requests.joined(separator: ", "))
        log.check("OA31 another request on the same page works, and an outcome that was saved is kept",
                  neighbours.isEmpty, neighbours.joined(separator: ", "))
        try await stillRefused(log, in: home)
    }

    /// Only a save that ended early is finished, and only by its holder.
    static func stillRefused(_ log: TransportLog, in home: URL) async throws {
        func cut(_ name: String, at phase: Store.Phase) async throws -> Self {
            let lab = try Self(log, in: home.appendingPathComponent(name))
            try await lab.source().prepare()
            let waits = TransportFlag()
            waits.turnOff()
            let ledger = try await lab.ending(.crash, at: phase, lab.operation, after: waits)
            guard await lab.refused({ try ledger.claim(lab.key, current: { true }) }) else { throw Denied() }
            return lab
        }
        let lab = try await cut("busy", at: .afterPage)
        let ready = try Data(contentsOf: lab.seal)
        func state(_ lab: Self) throws -> [Data] { try [lab.index, lab.confirmed].map { try Data(contentsOf: $0) } }
        let before = try state(lab)
        let reader = try PhonePrivateFile.lock(lab.mutex)
        var busy = false
        do { _ = try await lab.source().reopenDirectory(expectedSeal: ready) } catch { busy = AssistantChanges.passing(error) }
        let untouched = try state(lab) == before
        reader.release()
        let opened = await lab.lists(ready)
        log.check("OA32 while somebody else reads the record it is in use, not damaged, and nothing is finished",
                  busy && untouched && opened, "in use \(busy) untouched \(untouched) opened \(opened)")

        func refuses(_ lab: Self) async throws -> Bool {
            let before = try state(lab)
            let listed = try? await lab.source().reopenDirectory(expectedSeal: ready)
            let told = await lab.answer()
            return try listed == nil && told == "refused" && state(lab) == before
        }
        let slot = try PhoneOperationGuard.Binding(lab.key, computer: lab.computer).slot
        let name = String(slot.prefix(2)) + ".json"
        let page = lab.folder.appendingPathComponent(name)
        let good = try Data(contentsOf: page)
        guard var fields = try Store.decode(good).arrayValue, fields.count == 3 else { throw Denied() }
        fields[1] = .string(String(repeating: "0", count: 64))
        let foreign = try Store.encode(.array(fields))
        try FileManager.default.removeItem(at: page)
        var accepted = [String]()
        if try await !refuses(lab) { accepted.append("a missing page") }
        let empty = try await cut("allocated", at: .allocated)
        for (which, broken) in [("a page", lab), ("an allocated page", empty)] {
            for (what, bytes) in [("damaged", Data("damaged".utf8)), ("of another history", foreign)] {
                try PhonePrivateFile.write(bytes, broken.folder.appendingPathComponent(name))
                if try await !refuses(broken) { accepted.append("\(which), \(what)") }
            }
        }
        try PhonePrivateFile.write(good, page)
        let whole = await lab.lists(ready), told = await lab.answer()
        log.check("OA33 a missing, damaged or foreign page stays refused, and the right one is accepted again",
                  accepted.isEmpty && whole && told == "uncertain", "accepted: \(accepted) then \(whole) \(told)")
    }

    static func unsafe(_ log: TransportLog, in home: URL) async throws {
        let fm = FileManager.default
        let lab = try Self(log, in: home.appendingPathComponent("partial"))
        try PrivateStorage.ensureDirectory(lab.folder)
        guard await lab.refused({ try await lab.source().prepare() }), lab.absent(lab.seal) else { throw Denied() }
        try fm.removeItem(at: lab.folder)
        try PhonePrivateFile.write(Data(), lab.mutex)
        guard await lab.refused({ try await lab.source().prepare() }), lab.absent(lab.seal) else { throw Denied() }
        try fm.removeItem(at: lab.mutex)
        try PhonePrivateFile.write(Data("unknown".utf8), lab.seal)
        guard await lab.refused({ try await lab.source().prepare() }) else { throw Denied() }
        log.check("OA22 no adoption of orphan folder, orphan mutex or malformed intent", lab.absent(lab.index))

        let changed = try Self(log, in: home.appendingPathComponent("path"))
        let moved = home.appendingPathComponent("real")
        let first = try changed.source()
        try fm.moveItem(at: changed.machine, to: moved)
        try fm.createSymbolicLink(at: changed.machine, withDestinationURL: moved)
        guard await changed.refused({ try await first.prepare() }), changed.absent(changed.seal) else { throw Denied() }
        try fm.removeItem(at: changed.machine)
        try fm.moveItem(at: moved, to: changed.machine)
        guard chmod(changed.machine.path, 0o755) == 0,
              await changed.refused({ try await first.prepare() }), chmod(changed.machine.path, 0o700) == 0 else { throw Denied() }
        log.check("OA23 an unsafe machine folder or a link in its place refuses without provisioning", changed.absent(changed.seal))

        try await first.prepare()
        let alias = changed.home.appendingPathComponent("alias")
        try fm.linkItem(at: changed.index, to: alias)
        guard await changed.refused({ try await changed.open() }) else { throw Denied() }
        try fm.removeItem(at: alias)
        guard chmod(changed.index.path, 0o644) == 0,
              await changed.refused({ try await changed.source().prepare() }) else { throw Denied() }
        // End the mode fault before injecting bad bytes. The private writer
        // itself refuses an exposed file, even inside this fixture.
        guard await changed.refused({ try PhonePrivateFile.info(changed.index) }),
              chmod(changed.index.path, 0o600) == 0 else { throw Denied() }
        _ = try await changed.open()
        try PhonePrivateFile.write(Data("broken".utf8), changed.index)
        guard await changed.refused({ try await changed.open() }), await changed.refused({ try await first.prepare() })
        else { throw Denied() }
        log.check("OA24 hard-linked, exposed or damaged index stays unavailable", try Data(contentsOf: changed.index) == Data("broken".utf8))

        for i in 0..<3 {
            let used = try Self(log, in: home.appendingPathComponent("lock-\(i)"))
            try await used.source().prepare()
            let ledger = try await used.open()
            guard case .reserved = try ledger.claim(used.key, current: { true }) else { throw Denied() }
            let path = [used.gate, used.fence, used.mutex][i]
            let contents = try Data(contentsOf: path)
            try fm.moveItem(at: path, to: used.home.appendingPathComponent("previous-lock"))
            guard await used.refused({ try await used.source().prepare() }), used.absent(path) else { throw Denied() }
            // A restored backup has the same file again, as a new one.
            try PhonePrivateFile.write(contents, path)
            guard case .uncertain = try await used.open().claim(used.key, current: { true }) else { throw Denied() }
            log.check("OA25.\(i) a lost lock refuses and is not made anew, a restored one keeps the request", true)
        }

        let swapped = try Self(log, in: home.appendingPathComponent("swap"))
        let diverted = swapped.home.appendingPathComponent("detached")
        let swapping = try swapped.source { phase in
            guard phase == .beforeReady else { return }
            try FileManager.default.moveItem(at: swapped.machine, to: diverted)
            try PrivateStorage.ensureDirectory(swapped.upgrade)
        }
        guard await swapped.refused({ try await swapping.prepare() }),
              await swapped.refused({ try await swapped.source().prepare() }), !swapped.absent(diverted) else { throw Denied() }
        log.check("OA26 parent substitution during the final rename cannot publish readiness", swapped.absent(swapped.mutex))
    }

    /// People move Briglia's folders to another disk, or keep them with
    /// their other settings, and put links in their place.
    static func links(_ log: TransportLog, in home: URL) async throws {
        let fm = FileManager.default
        func link(_ url: URL, to place: URL) throws {
            try fm.moveItem(at: url, to: place)
            try fm.createSymbolicLink(at: url, withDestinationURL: place)
        }
        func owners(_ lab: Self) -> PhoneEnrollmentOwners {
            let part = PhoneEnrollmentOwners.Home(data: lab.root, config: lab.config, members: lab.machine.appendingPathComponent("members"))
            return PhoneEnrollmentOwners(main: part, extra: part, registry: home.appendingPathComponent("shared"), profile: "work",
                                         generation: "row", localMain: true, image: .init(device: 0, inode: 0))
        }
        /// The checks of such a folder that refuse this one.
        func refusals(_ root: URL, _ lab: Self) -> [String] {
            let checks: [(String, (URL) throws -> Void)] = [
                ("directory", { _ = try PhonePrivateFile.directory($0) }), ("opened", { _ = try Store.openRoot($0) }),
                ("owners", { _ = try owners(lab).directory($0) }), ("identity", { _ = try PhonePickerAuthority.directoryID($0) }),
                ("parent", { try PhonePrivateFile.profileParent($0.appendingPathComponent("work")) })
            ]
            return checks.compactMap { name, check in
                do { try check(root); return nil } catch { return name }
            }
        }

        let above = try Self(log, in: home.appendingPathComponent("above"))
        try link(above.home, to: home.appendingPathComponent("dotfiles"))
        let own = try Self(log, in: home.appendingPathComponent("own"))
        let disk = home.appendingPathComponent("disk-data")
        try link(own.root, to: disk)
        try link(own.config, to: home.appendingPathComponent("disk-configuration"))
        var trouble: [String] = []
        for lab in [above, own] {
            trouble += refusals(lab.root, lab) + refusals(lab.config, lab)
            if await lab.refused({ try await lab.source().prepare() }) { trouble.append("prepare") }
            // The second one as after a restart.
            let answers = [await lab.answer(), await lab.answer()]
            if answers != ["reserved", "uncertain"] { trouble.append("\(answers)") }
        }
        log.check("OA34 Briglia's folders may be links, and so may those above them", trouble.isEmpty, "\(trouble)")

        var exposed: [[String]] = []
        for mode: mode_t in [0o755, 0o730, 0o700] {
            guard chmod(disk.path, mode) == 0 else { throw Denied() }
            exposed.append(refusals(own.root, own))
        }
        let members = own.machine.appendingPathComponent("members")
        try PrivateStorage.ensureDirectory(members)
        func inside() -> [Bool] {
            [(try? PhonePrivateFile.inner(own.machine)) != nil, (try? owners(own).inner(own.machine)) != nil,
             (try? owners(own).inner(members)) != nil]
        }
        let before = inside()
        let file = home.appendingPathComponent("disk-index")
        try link(own.index, to: file)
        let fileTold = await own.answer()
        try fm.removeItem(at: own.index)
        try fm.moveItem(at: file, to: own.index)
        let same = await own.answer()
        try link(own.machine, to: home.appendingPathComponent("disk-machine"))
        let after = inside(), told = await own.answer()
        let four = ["directory", "opened", "owners", "identity"]
        let expected: [[String]] = [four, four + ["parent"], []]
        let strict = !before.contains(false) && !after.contains(true) && told == "refused"
        log.check("OA35 a folder at the end of a link that others may open stays refused, and so does a link inside Briglia's folders",
                  exposed == expected && strict && fileTold == "refused" && same == "uncertain",
                  "\(exposed) \(before) \(after) \(fileTold) \(same) \(told)")

        // The link leads to another folder in the middle of a change, to
        // one that has all that was there.
        let turned = try Self(log, in: home.appendingPathComponent("turned"))
        let from = home.appendingPathComponent("disk-from"), elsewhere = home.appendingPathComponent("disk-elsewhere")
        try link(turned.root, to: from)
        let root = turned.root
        let turning = try turned.source { phase in
            guard phase == .mutex else { return }
            try FileManager.default.copyItem(at: from, to: elsewhere)
            try FileManager.default.removeItem(at: root)
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: elsewhere)
        }
        let stopped = await turned.refused({ try await turning.prepare() })
        let arrived = [turned.folder, turned.confirmed].filter { !turned.absent($0) }.map(\.lastPathComponent)
        try fm.removeItem(at: root)
        try fm.createSymbolicLink(at: root, withDestinationURL: from)
        let resumed = await !turned.refused({ try await turned.source().prepare() }), answer = await turned.answer()
        log.check("OA37 a link that leads to another folder in the middle of a change ends it, nothing arrives there, and with the right one it goes on",
                  stopped && arrived.isEmpty && resumed && answer == "reserved", "\(stopped) \(arrived) \(resumed) \(answer)")

        let nowhere = home.appendingPathComponent("nowhere")
        try fm.createSymbolicLink(at: nowhere, withDestinationURL: home.appendingPathComponent("unplugged"))
        let gone = try AssistantFolders.present(home.appendingPathComponent("unplugged"), linked: true)
        let unknown = try? AssistantFolders.present(nowhere, linked: true)
        log.check("OA38 a link that leads nowhere, as when its disk is not connected, doesn't count as a folder that is gone",
                  !gone && unknown == nil && refusals(nowhere, own).count == 5, "\(gone) \(unknown.map { "\($0)" } ?? "refused")")

        // Root can make a folder of somebody else. Others find one on most Linux computers.
        var theirs = URL(fileURLWithPath: "/root")
        if geteuid() == 0 {
            theirs = home.appendingPathComponent("theirs")
            try PrivateStorage.ensureDirectory(theirs)
            guard chown(theirs.path, 1, 1) == 0 else { throw Denied() }
        }
        var info = stat()
        guard lstat(theirs.path, &info) == 0, info.st_uid != geteuid(), info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0
        else { return print("– OA36 (a link to a folder of somebody else): NOT CHECKED HERE, there is none") }
        let foreign = home.appendingPathComponent("foreign")
        try fm.createSymbolicLink(at: foreign, withDestinationURL: theirs)
        let refused = refusals(foreign, own)
        log.check("OA36 a link to a folder of somebody else stays refused", refused.count == 5, "\(refused)")
    }
}

extension PhoneChannelSelftest {
    // Foundation can shorten a physical Darwin path back to a symlink.
    // Resolve only the existing temporary parent, never a fixture child.
    static func operationFixtureBase() throws -> URL {
        guard let path = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw PhonePrivateFile.Unknown() }
        defer { free(path) }
        guard let base = String(validatingCString: path), base.hasPrefix("/") else { throw PhonePrivateFile.Unknown() }
        return URL(fileURLWithPath: base, isDirectory: true)
    }

    static func hostOperationActivation(_ log: TransportLog) async {
        var phase: StaticString = "temporary parent"
        do {
            let home = try operationFixtureBase().appendingPathComponent("activation-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: home) }
            phase = "activation setup"
            let lab = try ActivationLab(log, in: home.appendingPathComponent("solo"))
            try await lab.admission(phase: &phase)
            phase = "commit recovery"
            try await lab.commit()
            phase = "interrupted saves"
            try await ActivationLab.endings(log, in: home)
            phase = "installation damage"
            try await lab.damage()
            phase = "rollback"
            try await ActivationLab(log, in: home.appendingPathComponent("rollback")).rollback()
            phase = "interruption recovery"
            try await ActivationLab.interruptions(log, in: home)
            phase = "unsafe installation"
            try await ActivationLab.unsafe(log, in: home)
            phase = "linked folders"
            try await ActivationLab.links(log, in: home)
            phase = "publication"
            try await ActivationLab(log, in: home.appendingPathComponent("publications")).publications()
        } catch { log.check("OA scenario completed", false, phase.description) }
    }
}
