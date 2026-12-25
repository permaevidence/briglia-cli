import BrigliaLink
import Foundation
import NIOPosix

private struct OperationLab: Sendable {
    typealias Ledger = DurablePhoneEnrollmentLedger
    typealias Store = PhoneOperationStore
    typealias Key = PhoneEnrollmentKey
    typealias Op = AssistantOperation
    typealias Denied = PhonePrivateFile.Unknown
    let log: TransportLog
    let root: URL
    let computer: LinkPublicKey
    let caller: LinkPublicKey
    let device: LinkPublicKey
    let extra: LinkPublicKey
    let other: LinkPublicKey
    var store: Store { Store(root: root) }
    var operations: PhoneOperationGuard { .init(computer: computer, store: store) }
    var machine: URL { root.appendingPathComponent("machine") }
    var folder: URL { machine.appendingPathComponent(Store.folder) }

    init(_ log: TransportLog) throws {
        self.log = log
        root = try PhoneChannelSelftest.operationFixtureBase()
            .appendingPathComponent("phone-operations-\(UUID().uuidString)", isDirectory: true)
        func identity(_ n: UInt8) throws -> LinkPublicKey {
            try LinkSecretKey(bytes: Array(repeating: n, count: 32)).publicKey
        }
        computer = try identity(1)
        caller = try identity(2)
        device = try identity(3)
        extra = try identity(4)
        other = try identity(5)
        try PrivateStorage.ensureDirectory(root)
    }

    func context(_ who: LinkPublicKey? = nil, pairing: Int64 = 9, wipe: Int64 = 1) -> PhoneRequestContext {
        .init(device: who ?? caller, requestID: "fresh-item", pairingGeneration: pairing,
              wipeGeneration: wipe, validity: PhoneRequestValidity())
    }

    func ledger(_ context: PhoneRequestContext? = nil, store: Store? = nil) -> Ledger {
        Ledger(operations: .init(computer: computer, store: store ?? self.store), context: context ?? self.context())
    }

    func op(_ id: String, _ action: Op.Action? = nil, key: LinkPublicKey? = nil,
            generation: String = "row", revision: Int64? = 2) throws -> Op {
        try Op(operationID: id, computer: computer, target: .init(id: "work", generation: generation, key: key),
               revision: revision, action: action ?? .enroll(device: device))
    }

    func key(_ op: Op, caller: LinkPublicKey? = nil, pairing: Int64 = 9, computer: LinkPublicKey? = nil,
             id: String? = nil, bytes: Data? = nil) -> Key {
        Key(caller: caller ?? self.caller, pairing: pairing, computer: computer ?? self.computer,
            operationID: id ?? op.operationID, contents: bytes ?? Data(op.json.encoded().utf8))
    }

    func page(_ key: Key) throws -> URL {
        let binding = try PhoneOperationGuard.Binding(key, computer: computer)
        return folder.appendingPathComponent(String(binding.slot.prefix(2)) + ".json")
    }

    func applied(_ op: Op, key: LinkPublicKey? = nil, revision: Int64 = 2) throws -> AssistantOperationResult {
        try .init(for: op, code: .applied, resolved: .init(id: op.target.id, generation: op.target.generation,
                                                        key: key ?? extra), revision: revision)
    }

    func denied(_ body: () throws -> Void) -> Bool {
        do { try body(); return false } catch { return true }
    }

    func run(phase: inout StaticString) async throws {
        let request = try op("opaque-ID")
        let original = key(request)
        let result = try applied(request)
        let owner = ledger()
        let untouched = !FileManager.default.fileExists(atPath: machine.path)
        log.check("OL1 constructing a guard leaves legacy installs untouched", untouched)
        log.check("OL2 opening without explicit initialization refuses", denied {
            _ = try ledger().claim(original, current: { true })
        })
        phase = "ledger root"
        _ = try Store.openRoot(root)
        phase = "ledger initialization"
        try store.initialize()
        log.check("OL3 provisioning never clears existing state", denied { try store.initialize() })
        phase = "initial index"
        guard let initial = try PhonePrivateFile.read(folder.appendingPathComponent(Store.index), limit: Store.limit),
              try Store.heads(Store.decode(initial)) == Array(repeating: "", count: 256) else { throw Denied() }
        phase = "reservation and replay"
        guard case .reserved = try owner.claim(original, current: { true }),
              case .uncertain = try ledger().claim(original, current: { true }) else { throw Denied() }
        log.check("OL4 only the successful claimant may finish", denied {
            try ledger().commit(original, result: result, current: { true })
        })
        try owner.commit(original, result: result, current: { true })
        log.check("OL5 terminal result cannot be overwritten", denied {
            try owner.commit(original, result: .init(for: request, code: .stale), current: { true })
        })
        guard case .replay(let replay) = try ledger(context(wipe: 2)).claim(original, current: { true }) else { throw Denied() }
        let retry = try request.request(id: "another-item", pairing: 9)
        let response = try AssistantOperationResult(reply: replay.reply(to: retry), for: retry, assistant: computer, pairing: 9)
        log.check("OL6 public result survives reopening, wipe and transport ID changes", response == result)
        let revoked = context()
        revoked.validity.revoke()
        log.check("OL7 authorization precedes replay", denied { _ = try ledger(revoked).claim(original, current: { true }) }
                  && denied { _ = try ledger().claim(original, current: { false }) })
        for changed in try [op("opaque-ID", .enroll(device: other)), op("opaque-ID", generation: "reused"),
                            op("opaque-ID", revision: 3), op("opaque-ID", key: extra)] {
            guard case .conflict = try ledger().claim(key(changed), current: { true }) else { throw Denied() }
        }
        let bytes = original.contents
        let repeated = Data(("{\"v\":1," + String(decoding: bytes.dropFirst(), as: UTF8.self)).utf8)
        let invalid = [key(request, bytes: bytes + Data([32])), key(request, bytes: repeated),
                       key(request, bytes: Data(repeating: 65, count: 8193)), key(request, id: "opaque-id"),
                       key(request, computer: other), key(request, caller: other), key(request, pairing: 10),
                       key(try op("self", .enroll(device: caller))), key(try op("same", key: caller)),
                       key(try op("delete", .delete(confirmedName: "Work")))]
        log.check("OL8 exact canonical body, caller, action, computer, ID and pairing required",
                  invalid.allSatisfy { bad in denied { _ = try ledger().claim(bad, current: { true }) } })
        guard case .reserved = try ledger(context(other)).claim(key(request, caller: other), current: { true }),
              case .reserved = try ledger(context(pairing: 10)).claim(key(request, pairing: 10), current: { true }),
              case .reserved = try ledger().claim(key(op("opaque-id")), current: { true }) else { throw Denied() }
        log.check("OL9 distinct signer, pairing or case-sensitive logical ID has an independent slot", true)
        phase = "interrupted writes"
        try failures()
        phase = "owner journals"
        try await journals()
        phase = "page damage and restoration"
        try damage()
        phase = "partial allocation"
        try partialCreation()
        phase = "page capacity"
        try capacity()
    }

    // Materialize a full page in one write instead of forcing hundreds of
    // disk barriers. Its last outstanding enrollment must still fit.
    func capacity() throws {
        let fresh = root.appendingPathComponent("full")
        try PrivateStorage.ensureDirectory(fresh)
        let storage = Store(root: fresh)
        try storage.initialize()
        let operation = try op("waiting")
        let k = key(operation)
        let holder = ledger(store: storage)
        guard case .reserved = try holder.claim(k, current: { true }) else { throw Denied() }
        let dir = fresh.appendingPathComponent("machine").appendingPathComponent(Store.folder)
        let file = dir.appendingPathComponent(try self.page(k).lastPathComponent)
        let index = dir.appendingPathComponent(Store.index)
        func payload(_ url: URL) throws -> [LinkJSON] {
            let bytes = try Data(contentsOf: url)
            guard let envelope = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: Store.limit).arrayValue,
                  envelope.count == 3, let value = envelope[1].arrayValue else { throw Denied() }
            return value
        }
        func replace(_ values: [LinkJSON], at url: URL) throws -> Data {
            let value = LinkJSON.array(values)
            let hash = RuntimeFS.sha256(Data(value.encoded().utf8))
            let bytes = Data(LinkJSON.array([.integer(1), value, .string(hash)]).encoded().utf8)
            try PhonePrivateFile.write(bytes, url)
            return bytes
        }
        var page = try payload(file)
        var heads = try payload(index)
        guard let prefix = page[0].stringValue, let number = Int(prefix, radix: 16),
              let original = page[2].arrayValue?.first else { throw Denied() }
        func row(_ n: Int) -> Store.Entry {
            let id = prefix + String(repeating: "0", count: 58) + String(format: "%04x", n)
            return .init(slot: id, body: id, scope: id, state: .applied, resolved: extra.hex)
        }
        var entries = (1..<Store.capacity).map { row($0).json }
        entries.append(original)
        entries.sort { $0.encoded() < $1.encoded() }
        page[2] = .array(entries)
        heads[number] = .string(RuntimeFS.sha256(try replace(page, at: file)))
        _ = try replace(heads, at: index)
        let overflow = row(Store.capacity)
        guard denied({
            try storage.update(overflow.slot, current: { true }) { _ in
                ((), Store.Entry(slot: overflow.slot, body: overflow.body, scope: overflow.scope, state: .started))
            }
        }) else { throw Denied() }
        let result = try applied(operation)
        try holder.commit(k, result: result, current: { true })
        guard case .replay(let replay) = try ledger(store: storage).claim(k, current: { true }) else { throw Denied() }
        let final = try payload(file)
        log.check("OL29 a full page refuses new IDs and retains all existing outcomes",
                  replay == result && final[2].arrayValue?.count == Store.capacity)
    }

    func partialCreation() throws {
        let fresh = root.appendingPathComponent("interrupted")
        try PrivateStorage.ensureDirectory(fresh)
        let broken = Store(root: fresh) { if $0 == .allocated { throw Denied() } }
        try broken.initialize()
        let k = key(try op("allocated"))
        let reopened = Store(root: fresh)
        let file = fresh.appendingPathComponent("machine").appendingPathComponent(Store.folder)
            .appendingPathComponent(try page(k).lastPathComponent)
        guard denied({ _ = try ledger(store: broken).claim(k, current: { true }) }),
              !FileManager.default.fileExists(atPath: file.path),
              denied({ try reopened.initialize() }) else { throw Denied() }
        var reserved = false, kept = false
        if case .reserved? = try? ledger(store: reopened).claim(k, current: { true }) { reserved = true }
        if case .uncertain? = try? ledger(store: reopened).claim(k, current: { true }) { kept = true }
        log.check("OL26 an allocation without its page is an unused slot, reserved once", reserved && kept,
                  "reserved \(reserved) kept \(kept)")
        try FileManager.default.removeItem(at: file)
        log.check("OL26a a page that the index names by its hash is never taken for an unused one",
                  denied { _ = try ledger(store: reopened).claim(k, current: { true }) }
                    && !FileManager.default.fileExists(atPath: file.path))
    }

    func failures() throws {
        for (i, phase) in [Store.Phase.beforePage, .afterPage, .afterIndex].enumerated() {
            let operation = try self.op("start-\(i)")
            let k = key(operation)
            let broken = Store(root: root) { if $0 == phase { throw Denied() } }
            let failed = ledger(store: broken)
            guard denied({ _ = try failed.claim(k, current: { true }) }),
                  denied({ try failed.commit(k, result: applied(operation), current: { true }) }) else { throw Denied() }
            switch try ledger().claim(k, current: { true }) {
            case .reserved where i == 0, .uncertain where i != 0: break
            default: throw Denied()
            }
            let op = try self.op("finish-\(i)")
            let commit = key(op)
            let ready = TransportFlag()
            let losing = ledger(store: Store(root: root) { if !ready.isOn && $0 == phase { throw Denied() } })
            guard case .reserved = try losing.claim(commit, current: { true }) else { throw Denied() }
            ready.turnOff()
            let result = try applied(op)
            guard denied({ try losing.commit(commit, result: result, current: { true }) }) else { throw Denied() }
            switch try ledger().claim(commit, current: { true }) {
            case .uncertain where i == 0: break
            case .replay(let replay) where i != 0 && replay == result: break
            default: throw Denied()
            }
            log.check("OL10 interrupted reservation and lost commit at phase \(i)", true)
        }
        for i in 0...5 {
            let a = try op("bad-\(i)")
            let k = key(a)
            let claimant = ledger()
            guard case .reserved = try claimant.claim(k, current: { true }) else { throw Denied() }
            let changed = try op("bad-\(i)", revision: 1)
            let bad: AssistantOperationResult
            switch i {
            case 0: bad = try applied(a, key: device)
            case 1: bad = try applied(a, revision: 3)
            case 2: bad = try applied(op("other"))
            case 3: bad = try .init(for: a, code: .conflict)
            default: bad = try applied(a)
            }
            guard denied({ try claimant.commit(i == 4 ? key(changed) : k, result: bad, current: { i != 5 }) }),
                  case .uncertain = try ledger().claim(k, current: { true }) else { throw Denied() }
        }
        log.check("OL11 forged, mismatched and revoked commits leave no replay or grant right", true)

        let expiry = TransportFlag(), valid = TransportFlag()
        let atRename = ledger(store: Store(root: root) { phase in
            if phase == .beforeRename && !expiry.isOn { valid.turnOff() }
        })
        let late = try op("late")
        guard case .reserved = try atRename.claim(key(late), current: { true }) else { throw Denied() }
        expiry.turnOff()
        guard denied({ try atRename.commit(key(late), result: applied(late), current: { valid.isOn }) }),
              case .uncertain = try ledger().claim(key(late), current: { true }) else { throw Denied() }
        log.check("OL27 expired authorization after file flush prevents the terminal rename", !valid.isOn)

        // The store is in use at the claim, then at the commit.
        let waiting = try op("waiting")
        let patient = ledger()
        func inUse(_ step: () throws -> Void) throws -> Bool {
            let other = try PhonePrivateFile.lock(machine.appendingPathComponent(Store.mutex), exclusive: true)
            defer { other.release() }
            do { try step(); return false } catch { return AssistantChanges.passing(error) }
        }
        let first = try inUse { _ = try patient.claim(key(waiting), current: { true }) }
        var reserved = false
        if case .reserved? = try? patient.claim(key(waiting), current: { true }) { reserved = true }
        let second = try inUse { try patient.commit(key(waiting), result: applied(waiting), current: { true }) }
        let committed = !denied { try patient.commit(key(waiting), result: applied(waiting), current: { true }) }
        var kept = false
        if case .replay(let answer)? = try? ledger().claim(key(waiting), current: { true }) { kept = try answer == applied(waiting) }
        log.check("OL29 a store in use can be asked again for the claim and for the commit",
                  first && reserved && second && committed && kept)

        let a = try op("race")
        let k = key(a)
        let b = key(try op("race", revision: 3))
        let contested = TransportFlag()
        let racing = ledger(store: Store(root: root) { phase in
            if phase == .beforePage {
                guard denied({ _ = try ledger().claim(b, current: { true }) }),
                      denied({ _ = try ledger().claim(k, current: { true }) }) else { throw Denied() }
                contested.turnOff()
            }
        })
        guard case .reserved = try racing.claim(k, current: { true }),
              case .conflict = try ledger().claim(b, current: { true }) else { throw Denied() }
        log.check("OL12 independent handles contend during the actual write", !contested.isOn)
        let epoch = root.appendingPathComponent(ReplacementEpoch.fileName)
        try PhonePrivateFile.write(Data("1\n".utf8), epoch)
        log.check("OL13 replacement between claim and commit refuses", denied {
            try racing.commit(k, result: applied(a), current: { true })
        })
        let replacement = try PhonePrivateFile.lock(root.appendingPathComponent("memory-replacement.lock"),
                                                    exclusive: true, create: true)
        defer { replacement.release() }
        log.check("OL14 exclusive replacement blocks even an existing lookup", denied {
            _ = try ledger().claim(k, current: { true })
        })
    }

    func journals() async throws {
        let signer = context()
        let choice = try Op.Choice(basis: String(repeating: "a", count: 64),
                                   selection: PickerSelection(provider: "openai", model: "model-canary", effort: .high))
        let other = try Op.Choice(basis: choice.basis,
                                  selection: PickerSelection(provider: "openai", model: "model-canary", effort: .low))
        let pick = try op("picker-canary", .pick(choice), key: extra, revision: nil)
        let scope = PickerService.Scope(computer: computer, target: pick.target)
        let service = PickerService(current: { scope }, authorized: { _, _ in true }, pairingValid: { _ in true })
        func picker(_ epoch: String) throws -> PickerService.Access {
            let authority = UpgradeAuthority.phone(device: caller.hex, pairing: "pair-canary", generation: 9,
                                                   link: extra.hex, wipe: 1, switchEpoch: epoch)
            return try .phone(scope: scope, authority: authority, context: signer)
        }
        let input = try picker("original")
        guard try await operations.picker(pick, access: input, service: service) == .first,
              try await operations.picker(pick, access: input, service: service) == .retry,
              try await operations.picker(pick, access: picker("changed"), service: service) == .uncertain,
              try await operations.picker(op("picker-canary", .pick(other), key: extra, revision: nil),
                                          access: input, service: service) == .conflict,
              try await operations.picker(op("opaque-ID", .pick(choice), key: extra, revision: nil),
                                          access: input, service: service) == .conflict,
              case .conflict = try ledger().claim(key(op("picker-canary")), current: { true }) else { throw Denied() }
        log.check("OL15 exact bytes, scope and conflicts between the AI choice and connecting, in both directions", true)
        let intent = PickerIntent(pick, authority: input.authority)
        guard let id = intent.receiptID(for: pick) else { throw Denied() }
        var request = PreparedChange(id: id, origin: "picker_v2", label: "AI selection", epoch: 0)
        request.requestDigest = intent.digest
        let now = Date(timeIntervalSince1970: 100)
        var doc = SettingsPendingStore.Document()
        func replay() -> AssistantOperationResult.Code {
            PhoneOperationGuard.pickerReplay(request, in: doc).pickerCode
        }
        guard replay() == .unavailable else { throw Denied() }
        doc.callerRequests = [.init(id: id, digest: intent.digest, state: "in_flight", at: now)]
        guard replay() == .unavailable else { throw Denied() }
        doc.slots["route"] = .init(staged: .init(ticket: "ticket", change: request, stagedAt: now))
        guard replay() == .pending else { throw Denied() }
        doc.slots = [:]
        doc.appendResult(.init(clientRequestId: id, category: "route", label: "AI selection", state: "applied", at: now))
        guard replay() == .applied else { throw Denied() }
        request.requestDigest = String(repeating: "0", count: 64)
        log.check("OL16 picker consults current owner settlement and refuses missing or mismatched proof", replay() == .conflict)
        let conflict = SettingsCommitResult.pickerRefusal(.conflict)
        log.check("OL30 picker operation ID conflict survives conversion through settings",
                  conflict.code == SettingsCallerRequests.conflictCode && conflict.pickerCode == .conflict)
        for code in ["conflict", "epoch", "stale"] {
            var refusal = SettingsCommitResult(state: .refused)
            refusal.code = code
            log.check("OL31 settings refusal \(code) still means stale to the picker", refusal.pickerCode == .stale)
        }
        signer.validity.revoke()
        let late = try? await operations.picker(pick, access: input, service: service)
        log.check("OL17 a revoked retry cannot read a binding", late == nil)
        let forbidden = ["model-canary", "pair-canary", "picker-canary", "opaque-ID", caller.hex, computer.hex, device.hex, "grant", "offer", "ticket"]
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard let data = try PhonePrivateFile.read(file, limit: Store.limit),
                  !forbidden.contains(where: { data.range(of: Data($0.utf8)) != nil }) else { throw Denied() }
        }
        log.check("OL18 private bounded pages contain no labels, signer, destination, operation IDs or grants", true)
    }

    func damage() throws {
        let k = key(try op("damage"))
        let claimant = ledger()
        guard case .reserved = try claimant.claim(k, current: { true }) else { throw Denied() }
        let file = try page(k)
        // Keep the directory URL stable while its entry is missing.
        let folder = self.folder
        let index = folder.appendingPathComponent(Store.index)
        let fm = FileManager.default
        let moved = root.appendingPathComponent("moved")
        func refuses() -> Bool { denied { _ = try ledger().claim(k, current: { true }) } }
        let stale = try Data(contentsOf: file)
        try claimant.commit(k, result: .init(for: op("damage"), code: .unavailable), current: { true })
        let good = try Data(contentsOf: file)
        for bytes in [stale, Data("[]".utf8), good + Data([32]), Data(repeating: 0, count: Store.limit + 1)] {
            try bytes.write(to: file)
            guard refuses() else { throw Denied() }
        }
        try good.write(to: file)
        guard case .replay(let result) = try ledger().claim(k, current: { true }),
              result.code == .unavailable else { throw Denied() }
        for url in [file, index, machine.appendingPathComponent(Store.mutex), folder] {
            try fm.moveItem(at: url, to: moved)
            guard refuses(), denied({ try store.initialize() }) else { throw Denied() }
            try fm.createSymbolicLink(at: url, withDestinationURL: moved)
            guard refuses() else { throw Denied() }
            try fm.removeItem(at: url)
            if url != folder {
                try fm.linkItem(at: moved, to: url)
                guard refuses() else { throw Denied() }
                try fm.removeItem(at: url)
            }
            try fm.moveItem(at: moved, to: url)
        }
        let original = try Data(contentsOf: index)
        try Data("[2,[],\"future\"]".utf8).write(to: index)
        guard refuses() else { throw Denied() }
        try original.write(to: index)
        log.check("OL19 stale, damaged, linked, lost and unsupported files refuse until restored", !refuses())
    }
}

extension PhoneChannelSelftest {
    @MainActor
    static func hostOperationLedger(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        var phase: StaticString = "ledger setup"
        do {
            let lab = try OperationLab(log)
            defer { try? FileManager.default.removeItem(at: lab.root) }
            try await lab.run(phase: &phase)
            phase = "ledger coordinator"
            try await ledgerCoordinator(log, group)
        } catch { log.check("OL20 ledger scenarios completed", false, phase.description) }
    }
}
