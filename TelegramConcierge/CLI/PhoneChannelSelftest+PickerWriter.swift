import BrigliaLink
import Foundation
import NIOPosix

extension PhoneChannelSelftest {
    @MainActor static func hostPickerWriter(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        guard PhonePickerOwner.inWriterLab else { log.check("PW isolated roots", false); return }
        let world = MembershipWorld(log, group)
        let lab = PhonePickerWriterLab(log, world)
        var phase: StaticString = "temporary parent"
        do {
            // The picker owner uses Foundation's resolved URL. The sealed
            // store walks the same path one component at a time, no-follow.
            guard let path = ProcessInfo.processInfo.environment["HOME"] else { throw PhonePrivateFile.Unknown() }
            let home = URL(fileURLWithPath: path, isDirectory: true).deletingLastPathComponent()
            let scratch = home.appendingPathComponent("tmp", isDirectory: true)
            guard home.lastPathComponent.hasPrefix(rootPrefix),
                  home.deletingLastPathComponent().path == (try SelftestOwnerImage.phoneParent()).path,
                  path == home.appendingPathComponent("home").path,
                  StoragePaths.dataRoot.path.hasPrefix(path + "/"), StoragePaths.configRoot.path.hasPrefix(path + "/"),
                  [world.main.directory, world.extra.directory].allSatisfy({
                      $0.deletingLastPathComponent().path.utf8.elementsEqual(scratch.path.utf8) &&
                          $0.resolvingSymlinksInPath().path.utf8.elementsEqual($0.path.utf8)
                  }) else { throw PhonePrivateFile.Unknown() }
            _ = try PhoneOperationStore.openRoot(home)
            phase = "isolated settings"
            try StoragePaths.ensureRootsChecked()
            let prior = try KeychainHelper.strictSnapshot()
            let document = try SettingsPendingStore.serializedRead()
            guard document.slots.values.allSatisfy(\.isEmpty), document.attempts.isEmpty,
                  !SettingsSupersede.hasUnflushedInvalidations else { throw PhonePrivateFile.Unknown() }
            let old = SettingsPendingStore.afterWriteForTesting
            let look = SettingsWriter.beforeLastLookForTesting
            let write = SettingsWriter.afterSecretsWriteForTesting
            let fail = KeychainHelper._testFailWrites
            let failPending = SettingsPendingStore.failWritesForTesting
            defer {
                SettingsPendingStore.afterWriteForTesting = old
                SettingsWriter.beforeLastLookForTesting = look
                SettingsWriter.afterSecretsWriteForTesting = write
                KeychainHelper._testFailWrites = fail
                SettingsPendingStore.failWritesForTesting = failPending
                do {
                    try SettingsPendingStore.update { $0 = document }
                    try KeychainHelper.transaction { $0 = prior }
                } catch { log.check("PW restore isolated settings", false) }
            }
            phase = "pairing and activation"
            try await lab.start()
            phase = "immediate changes"
            try await lab.immediate()
            phase = "staged changes"
            try await lab.staging()
            phase = "damaged evidence"
            try await lab.damage()
            phase = "uncertain writes"
            try await lab.uncertainty()
            phase = "stopped choices"
            try await lab.stopped()
            phase = "other settings saved meanwhile"
            try await lab.meanwhile()
            phase = "replacement"
            try await lab.replacement()
        } catch { log.check("PW writer scenario completed", false, phase.description) }
        await world.stop()
    }
}

/// The steps of a save that meet a file in use, each once and in order.
private final class PickerPhases: @unchecked Sendable {
    private let lock = NSLock()
    private var left: [PhoneOperationStore.Phase]
    init(_ phases: [PhoneOperationStore.Phase]) { left = phases }

    func next(_ phase: PhoneOperationStore.Phase) -> Bool {
        lock.withLock {
            guard left.first == phase else { return false }
            left.removeFirst()
            return true
        }
    }
}

/// A real writer in the isolated phone child. Only the settings host,
/// physical identity store and process selection are substituted.
@MainActor final class PhonePickerWriterLab: SettingsOwnerHost {
    typealias Denied = PhonePrivateFile.Unknown
    typealias Code = AssistantOperationResult.Code
    let log: TransportLog
    let world: MembershipWorld
    lazy var writer = SettingsWriter(host: self)
    var busy = false
    var blocked = false
    var barrier = false
    var reconciles = 0
    var serial = 0
    var second: LinkDevice?
    var phone: TransportPhone?
    private(set) var registration: PhoneOperationRequest?
    var onBarrier: (() -> Void)?
    var isDaemon: Bool { true }
    var toolSwitches: SettingsToolSwitches { .init(subagents: true, webSubagent: true) }
    func admissionRefusal() -> String? { blocked ? "paused" : nil }
    func beginRouteBarrier() async -> Bool {
        onBarrier?()
        if busy || barrier { return false }
        barrier = true
        return true
    }
    func endRouteBarrier() { barrier = false }
    func reconcile(after change: PreparedChange, routeChanged: Bool) async { reconciles += 1 }

    init(_ log: TransportLog, _ world: MembershipWorld) {
        self.log = log
        self.world = world
    }

    var root: URL { world.main.directory.resolvingSymlinksInPath() }
    var local: URL { root.appendingPathComponent("activation-extra", isDirectory: true) }
    var extra: ChannelWorld { world.extra }
    var api: String { HostContractPickerV2.api }

    func resolve(_ input: PhonePickerOwner.Input) throws -> PhonePickerOwner {
        try .fixture(source: extra.service, input: input, main: world.publisher,
                     extra: extra.configured().extraMembership, generation: world.generation)
    }

    func activation(_ context: PhoneRequestContext, _ computer: LinkPublicKey,
                    main: Bool = false) throws -> PhoneOperationActivation {
        try .fixture(root: root, configuration: root, local: main ? root : local, computer: computer,
                     context: context, checkpoint: { _ in }, owner: {})
    }

    func start() async throws {
        try KeychainHelper.transaction {
            $0 = [ProviderProfiles.openaiApiKeyKey: "fixture-picker-private",
                  ProviderProfiles.openaiModelKey: HostContractPickerV2.api,
                  ProviderProfiles.openaiEffortKey: "low"]
        }
        try ProviderProfiles.activate(.openai)
        let association = try await world.start()
        guard await world.main.pairPhone(),
              let other = world.main.service.pairedPhones()?.first(where: { $0.key != association.mainPhone })
        else { throw Denied() }
        second = other
        for url in [root.appendingPathComponent("machine"), root.appendingPathComponent("machine/upgrade"), local] {
            try PrivateStorage.ensureDirectory(url)
        }
        let context = PhoneRequestContext(device: association.mainPhone, requestID: "state",
            pairingGeneration: association.mainPairing, wipeGeneration: 0, validity: PhoneRequestValidity())
        // The computer may still be saving the second pairing. A first
        // preparation is then refused, and a phone asks again.
        let first = try activation(context, association.computer, main: true)
        guard await transportEventually(10, { (try? await first.prepare()) != nil }) else { throw Denied() }
        guard let offer = world.issue(association), world.publish(offer, association) else { throw Denied() }
        phone = try await world.redeem(offer)
        guard let device = extra.service.pairedPhones()?.first(where: { $0.association == association }) else { throw Denied() }
        // The isolated activation factory only supports direct local
        // records. Give that check its own scratch file. The writer and
        // handoff always use the genuine delegated Link documents.
        let bytes = Data("""
        {"v":1,"wipe":0,"pairings":\(device.pairingGeneration),"retired":[],"devices":[
        {"key":"\(device.key.hex)","paired":\(device.pairedAt),"name":"Phone","pairing":\(device.pairingGeneration),
        "counter":0,"acked":0,"floor":0,"cutoff":0,"wipeAcked":0}]}
        """.utf8)
        try PhonePrivateFile.write(bytes, local.appendingPathComponent(LinkFile.pairings.rawValue))
        log.check("PW01 genuine delegated pairing", device.association == association && writer.pickerService == nil)
    }

    func choice(_ id: String, _ effort: PickerEffort = .high) throws -> AssistantOperation {
        guard let device = extra.service.pairedPhones()?.first(where: { $0.association != nil }),
              let association = device.association else { throw Denied() }
        let scope = PickerService.Scope(computer: association.computer, target: association.target)
        let snapshot = try PickerService.project(KeychainHelper.strictSnapshot(), scope: scope,
                                                 epoch: ReplacementEpoch.read()).snapshot
        return try HostContractPickerV2.operation(id, snapshot, "openai", api, effort)
    }

    enum Probe { case normal, forged, lost, cancel, revoke, pause, lockStage, interrupted, inUse, taskCancel, listBusy }

    /// Check the correlated result on the numbered transport. A thrown
    /// callback must have no reply, including a simulated lost reply.
    func send(_ op: AssistantOperation, _ expected: Code?, _ probe: Probe = .normal) async throws {
        guard let phone, let device = extra.service.pairedPhones()?.first(where: { $0.association != nil })
        else { throw Denied() }
        serial += 1
        let id = "writer-\(serial)"
        let message = try op.request(id: id, pairing: device.pairingGeneration)
        let before = phone.reports.shown.count
        let count = extra.store.operations
        var attempted = false
        var failure: String?
        var lock: ProfileFileLock?
        defer {
            extra.store.operationHandler = nil
            onBarrier = nil
            blocked = false
            lock?.release()
            SettingsWriter.beforeLastLookForTesting = nil
        }
        extra.store.operationHandler = { [self] request in
            guard request.operation == op, request.context.requestID == id else { throw Denied() }
            registration = request
            let lifetime = PhonePickerLifetime()
            defer { lifetime.revoke(); registration = nil }
            let owner: PhonePickerOwner
            let operations: PhoneOperationGuard
            do {
                owner = try resolve(.mutation(request))
                operations = try await activation(request.context, op.computer).reopen(op)
            } catch { failure = "not begun: \(error)"; throw error }
            switch probe {
            case .forged: try await forgery(request, owner, operations, lifetime)
            case .cancel: SettingsWriter.beforeLastLookForTesting = { lifetime.revoke() }
            case .revoke: onBarrier = { lifetime.revoke() }
            case .pause: onBarrier = { self.blocked = true }
            case .lockStage: onBarrier = {
                lock = try? PhonePrivateFile.lock(self.root.appendingPathComponent("machine/upgrade/upgrade.lock"), exclusive: true)
            }
            case .interrupted:
                var store = operations.store
                store.checkpoint = { if $0 == .afterIndex { throw Denied() } }
                attempted = true
                return try await writer.applyPhonePicker(request, operations: .init(computer: op.computer, store: store),
                                                         owner: owner, lifetime: lifetime)
            case .inUse:
                // Before the choice is in the store, and once it is there.
                let meets = PickerPhases([.beforePage, .afterPage])
                var store = operations.store
                store.checkpoint = { if meets.next($0) { throw Denied(busy: true) } }
                attempted = true
                return try await writer.applyPhonePicker(request, operations: .init(computer: op.computer, store: store),
                                                         owner: owner, lifetime: lifetime)
            case .taskCancel:
                attempted = true
                return try await Task { @MainActor in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return try await self.writer.applyPhonePicker(request, operations: operations, owner: owner, lifetime: lifetime)
                }.value
            default: break
            }
            attempted = true
            defer { lock?.release(); lock = nil }
            let answer: PhoneOperationReceipt
            do {
                answer = try await writer.applyPhonePicker(request, operations: operations, owner: owner, lifetime: lifetime)
            } catch { failure = "\(error)"; throw error }
            guard probe != .lost else { throw Denied() }
            if probe == .listBusy {
                // The list of phones is written just when the choice is over,
                // and the link looks at its open requests meanwhile.
                let writing = try PhonePrivateFile.lock(world.paths.lock, exclusive: true)
                Task { @MainActor in
                    await transportPause(0.3)
                    request.service.tickForTesting()
                    writing.release()
                }
            }
            return answer
        }
        // Says in the log why a choice did not go as expected.
        var fine = false
        var renewed: Int?
        let sessions = await phone.simulator.snapshot().sessions
        defer {
            if !fine {
                let told = phone.reports.reports.compactMap { report -> String? in
                    guard case .outcome(let item, let state, let ok, let code, _) = report, item == id else { return nil }
                    return "\(state) \(ok.map(String.init) ?? "-") \(code ?? "-")"
                }
                print("  \(id): told \(told), replies \(phone.reports.shown.count - before), attempted \(attempted), " +
                      "taken in \(extra.store.operations - count), open \(extra.service.requestsInFlightForTesting), " +
                      "gate \(writer.gate.isHeld), barrier \(barrier), error \(failure ?? "none"), " +
                      "sessions \(sessions), at the answer \(renewed.map(String.init) ?? "-")")
            }
        }
        try await phone.simulator.request(message)
        guard await transportEventually(15, {
            if renewed == nil, phone.reports.reports.contains(where: { if case .outcome(id, _, _, _, _) = $0 { true } else { false } }) {
                renewed = await phone.simulator.snapshot().sessions
            }
            return self.extra.service.requestsInFlightForTesting == 0 && phone.reports.reports.contains {
                guard case .outcome(let item, let state, let ok, let code, _) = $0, item == id else { return false }
                if let expected {
                    return state == "result" && ok == expected.ok && code == expected.rawValue && phone.reports.shown.count > before
                }
                return state == "uncertain"
            }
        }), attempted, extra.store.operations == count + 1, !writer.gate.isHeld, !barrier,
              phone.reports.shown.count == before + (expected == nil ? 0 : 1) else { throw Denied() }
        if let expected {
            guard let text = phone.reports.shown.last?.text, let assistant = op.target.key,
                  try AssistantOperationResult(reply: ControlMessage(content: text), for: message,
                    assistant: assistant, pairing: device.pairingGeneration) == AssistantOperationResult(for: op, code: expected)
            else { throw Denied() }
        }
        fine = true
    }

    func forgery(_ request: PhoneOperationRequest, _ owner: PhonePickerOwner, _ operations: PhoneOperationGuard,
                 _ lifetime: PhonePickerLifetime) async throws {
        let other = try choice("substitute")
        let forged = PhoneOperationRequest(service: request.service, assistant: request.assistant, context: request.context,
            item: request.item, association: request.association, operation: other)
        let unrelated = try await activation(request.context, other.computer).reopen(other)
        let altered = try? await writer.applyPhonePicker(forged, operations: unrelated,
                                                         owner: resolve(.mutation(forged)), lifetime: lifetime)
        let mismatch = try? await writer.applyPhonePicker(request, operations: unrelated, owner: owner, lifetime: lifetime)
        let unsealed = PhoneOperationGuard(computer: operations.computer, store: .init(root: root))
        let missing = try? await writer.applyPhonePicker(request, operations: unsealed, owner: owner, lifetime: lifetime)
        log.check("PW02 substituted request, unrelated guard and missing activation refused",
                  altered == nil && mismatch == nil && missing == nil)
        let context = request.context
        let copy = PhoneRequestContext(device: context.device, requestID: context.requestID,
                                       pairingGeneration: context.pairingGeneration, wipeGeneration: context.wipeGeneration,
                                       validity: PhoneRequestValidity())
        let copied = PhoneOperationRequest(service: request.service, assistant: request.assistant, context: copy,
                                            item: request.item, association: request.association, operation: request.operation)
        let fresh = try await activation(copy, request.operation.computer).reopen(request.operation)
        let copiedResult = try? await writer.applyPhonePicker(copied, operations: fresh,
                                                              owner: resolve(.mutation(copied)), lifetime: lifetime)
        let wrongGuard = try? await writer.applyPhonePicker(request, operations: fresh, owner: owner, lifetime: lifetime)
        log.check("PW02a copied context and another admission cannot act", copiedResult == nil && wrongGuard == nil)
        let bypass = try await writer.applyPicker(request.operation, access: owner.access, phoneGuard: operations)
        var service = owner.service
        service.selectScratchOwner(owner)
        let change = try await service.prepare(.init(request.operation, authority: owner.access.authority), access: owner.access)
        let refused = await writer.commit(change)
        log.check("PW03 legacy access and prepared changes cannot grant phone authority",
                  bypass.code == .revoked && refused.state == .refused && (try? SettingsWriter.stage(change)) == nil)
    }
}
