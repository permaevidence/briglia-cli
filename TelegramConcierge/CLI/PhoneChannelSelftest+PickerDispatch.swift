import BrigliaLink
import Foundation
import NIOPosix

extension PhoneChannelSelftest {
    @MainActor private static var pickerLab: PickerDispatchLab?

    @MainActor static func pickerDispatchEnabled(_ manager: ConversationManager, _ service: PhoneLinkService,
                                                 _ writer: SettingsWriter) -> Bool {
        guard let lab = pickerLab, lab.enabled, lab.manager === manager, lab.service === service,
              lab.writer === writer, writer.host === manager, SettingsClient.inProcessWriter === writer,
              manager.phoneLink === service, (manager.channels[.phone] as? PhoneLinkService) === service,
              service.dataDirectory.path.utf8.elementsEqual(StoragePaths.dataRoot.path.utf8),
              lab.image == FirstAddAdmission.executableIdentity, lab.root == UpgradeService.installDir,
              adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault, PhoneExperiment.forcedOn(),
              BlobHTTP.networkGuard, PhoneLinkService.productionLinksMade == 0 else { return false }
        return true
    }

    @MainActor static var pickerDispatchOpened: (@MainActor (PhoneOperationRequest) async throws -> Void)? {
        pickerLab?.opened
    }

    @MainActor static func hostPickerDispatch(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        typealias Failure = PhonePrivateFile.Unknown
        var phase: StaticString = "private launch"
        do {
            let process = ProcessInfo.processInfo
            let root = UpgradeService.installDir
            let home = root.appendingPathComponent("home").path
            let env = process.environment
            guard adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault, PhoneExperiment.forcedOn(),
                  process.processName.hasPrefix(linkName + "-"), root.lastPathComponent.hasPrefix(rootPrefix),
                  root.deletingLastPathComponent().path == (try SelftestOwnerImage.phoneParent()).path,
                  env["HOME"] == home, env["CFFIXED_USER_HOME"] == home,
                  env["XDG_CONFIG_HOME"] == home + "/.config", env["XDG_DATA_HOME"] == home + "/.local/share",
                  env["TMPDIR"] == root.appendingPathComponent("tmp").path + "/",
                  env["BRIGLIA_RELEASE_TRUST_FILE"] == root.appendingPathComponent("picker-trust/release_trust.json").path,
                  [StoragePaths.configRoot, StoragePaths.dataRoot, MachinePaths.defaultConfigRoot(),
                   MachinePaths.defaultDataRoot(), MachinePaths.sharedRoot()].allSatisfy({
                      $0.path.hasPrefix(home + "/") && $0.resolvingSymlinksInPath().path.utf8.elementsEqual($0.path.utf8)
                  }), BlobHTTP.networkGuard, PhoneLinkService.productionLinksMade == 0,
                  pickerLab == nil, discoveryService == nil, enrollmentLab == nil,
                  let image = FirstAddAdmission.executableIdentity else { throw Failure() }
            try SelftestOwnerImage.verify()
            _ = try PhoneOperationStore.openRoot(root)
            phase = "owner lease"
            try StoragePaths.ensureRootsChecked()
            guard SoloPublication.enter(), try KeychainHelper.strictSnapshot().isEmpty,
                  try SettingsPendingStore.serializedRead().isEmpty else { throw Failure() }
            let lease = try InstanceLease.acquire(label: "daemon").get()
            defer { lease.release() }
            HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
            ConversationManager.phoneSecurityNoticesMutedForTesting = true
            defer {
                pickerLab = nil
                ConversationManager.phoneSecurityNoticesMutedForTesting = false
                HostContext.setForTesting(nil)
            }
            phase = "main settings"
            let world = ChannelWorld(log, group, tick: 3_600_000, ownerRoot: StoragePaths.dataRoot)
            let owner = try ManagerEnrollmentLab(world, lease)
            do {
                try KeychainHelper.saveBatch([ProviderProfiles.openaiApiKeyKey: "fixture-picker-private",
                                             ProviderProfiles.openaiModelKey: HostContractPickerV2.api,
                                             ProviderProfiles.openaiEffortKey: "low"])
                try ProviderProfiles.activate(.openai)
                let manager = owner.manager
                manager.serviceConfigStamp = ConversationManager.serviceCredentialDigest(try KeychainHelper.strictSnapshot())
                phase = "pairing"
                let config = world.configured()
                guard !config.production, config.pushEndpoint == nil, config.extraMembership == nil else { throw Failure() }
                world.service = PhoneLinkService(disk: world.disk, keys: .secretStore, loop: group.next(),
                    clock: world.clock, configuration: config, carriers: manager)
                manager.phoneLink = world.service
                manager.channels[.phone] = world.service
                guard await world.startPaired(), let device = world.service.pairedPhones()?.first else { throw Failure() }
                let lab = PickerDispatchLab(owner, device, root, image)
                pickerLab = lab
                try await lab.exercise()
            } catch { log.check("PD manager exchange completed", false, pickerLab?.phase.description ?? phase.description) }
            pickerLab = nil
            await owner.finish()
            for phone in world.phones { await phone.simulator.stop() }
            await world.service.stop()
            for server in world.servers { await server.stop() }
        } catch { log.check("PD isolated main started", false, phase.description) }
    }
}

@MainActor
private final class PickerDispatchLab {
    typealias Failure = PhonePrivateFile.Unknown
    typealias Code = AssistantOperationResult.Code
    let manager: ConversationManager
    let service: PhoneLinkService
    let writer: SettingsWriter
    let root: URL
    let image: HostDir.FileIdentity
    let world: ChannelWorld
    let computer: LinkPublicKey
    let device: LinkDevice
    var enabled = true
    var phase: StaticString = "authenticated discovery"
    var opened: (@MainActor (PhoneOperationRequest) async throws -> Void)?
    private var serial = 0
    private var log: TransportLog { world.log }
    private var phone: TransportPhone { world.phones[0] }
    private var idle: Bool {
        service.requestsInFlightForTesting == 0 && service.liveRequestsForTesting == 0 &&
            !manager.enrollmentPending && !writer.gate.isHeld && writer.gate.queued == 0 &&
            !manager.browserSettingsMutation && !manager.isRestoringMind && manager.settingsApplyTask == nil &&
            HostQuit.shared.savesOpenForTesting == 0
    }

    init(_ owner: ManagerEnrollmentLab, _ device: LinkDevice, _ root: URL, _ image: HostDir.FileIdentity) {
        manager = owner.manager
        service = owner.service
        writer = owner.manager.settingsWriter
        world = owner.world
        computer = owner.computer
        self.device = device
        self.root = root
        self.image = image
    }

    private func state(_ message: ControlMessage) async throws -> ControlMessage {
        func reply() -> ControlMessage? {
            for case .notice(let bytes) in phone.reports.reports {
                if let value = try? ControlMessage(content: bytes), value.type == .state,
                   value.requestID == message.requestID { return value }
            }
            return nil
        }
        try await phone.simulator.request(message)
        guard await transportEventually(10, { self.idle && reply() != nil }), let value = reply() else { throw Failure() }
        return value
    }

    /// Require both the outcome on the numbered item and the canonical
    /// response for this transport id. Uncertainty must have no reply.
    private func submit(_ op: AssistantOperation, _ expected: Code?) async throws {
        serial += 1
        let id = "dispatch-\(serial)"
        let ask = try op.request(id: id, pairing: device.pairingGeneration)
        let before = world.shown().count
        try await phone.simulator.request(ask)
        guard await transportEventually(15, {
            self.idle && self.world.shown().count == before + (expected == nil ? 0 : 1) &&
                self.phone.reports.reports.contains {
                    guard case .outcome(let item, let word, let ok, let code, _) = $0, item == id else { return false }
                    guard let expected else { return word == "uncertain" }
                    return word == "result" && ok == expected.ok && code == expected.rawValue
                }
        }) else { throw Failure() }
        if let expected {
            guard let text = world.shown().last else { throw Failure() }
            let value = try AssistantOperationResult(reply: ControlMessage(content: text), for: ask,
                                                       assistant: computer, pairing: device.pairingGeneration)
            guard value.code == expected, value.matches(op), try value.reply(to: ask).encoded() == text else { throw Failure() }
        }
    }

    func exercise() async throws {
        let inquiry = try AssistantDiscovery.directoryRequest(id: "directory")
        let answer = try await state(inquiry)
        let seal = StoragePaths.configRoot.appendingPathComponent(PhoneOperationStore.installation)
        guard let directory = try AssistantDiscovery.directory(in: answer, for: inquiry, main: computer),
              directory.entries.count == 1, let main = directory.entries.first?.identity, main.key == computer,
              let installed = try PhonePrivateFile.read(seal) else { throw Failure() }
        let scope = PickerService.Scope(computer: computer, target: main)
        func choice(_ id: String, _ effort: PickerEffort = .high) throws -> AssistantOperation {
            let snapshot = try PickerService.project(KeychainHelper.strictSnapshot(), scope: scope,
                                                      epoch: ReplacementEpoch.read()).snapshot
            return try HostContractPickerV2.operation(id, snapshot, "openai", HostContractPickerV2.api, effort)
        }
        let picker = try AssistantDiscovery.pickerRequest(id: "providers")
        let legacy = try await state(picker)
        log.check("PD01 isolated discovery seals main without advertising the picker",
                  (try AssistantDiscovery.snapshot(in: legacy, for: picker, assistant: computer)) == nil &&
                  (try? service.mainIdentity(for: manager)) == nil && writer.pickerService == nil)

        phase = "default refusal"
        manager.noteUserActivity(on: ChannelAddress(kind: .telegram, chatId: "123"))
        let previous = manager.lastUserChannelAddress
        let original = try KeychainHelper.strictSnapshot()
        let first = try choice("immediate")
        let conflict = try choice("immediate", .medium)
        let stale = try choice("stale", .medium)
        enabled = false
        try await submit(first, .unavailable)
        enabled = true
        log.check("PD02 no picker opt-in leaves the original unavailable result",
                  try SettingsPendingStore.serializedRead().isEmpty && manager.lastUserChannelAddress == previous)

        phase = "missing installation"
        let moved = seal.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: seal, to: moved)
        try await submit(first, nil)
        log.check("PD03 a numbered callback cannot provision a missing seal", try PhonePrivateFile.info(seal) == nil)
        try FileManager.default.moveItem(at: moved, to: seal)
        phase = "launch admission"
        HostContext.setForTesting(nil)
        try await submit(first, nil)
        HostContext.setForTesting(HostContext.read(environment: [:], pid: getpid(), headless: true))
        log.check("PD03a missing launch evidence refuses the sealed request",
                  try SettingsPendingStore.serializedRead().isEmpty && (try? PhonePrivateFile.read(seal)) == installed)
        phase = "registration loss"
        try await interruptions(first)
        log.check("PD08 pre-writer interruptions leave settings and caller records untouched",
                  try SettingsPendingStore.serializedRead().isEmpty && (try? KeychainHelper.strictSnapshot()) == original)

        phase = "immediate selection"
        var captured: PhoneOperationRequest?
        var bound = false
        opened = { [self] request in
            captured = request
            let altered = PhoneOperationRequest(service: service, assistant: computer, context: request.context,
                                                item: request.item, association: nil, operation: conflict)
            let rejected = try? await PhoneOperationActivation.reopen(manager: manager, request: altered)
            let original = request.context
            let copy = PhoneRequestContext(device: original.device, requestID: original.requestID,
                pairingGeneration: original.pairingGeneration, wipeGeneration: original.wipeGeneration,
                validity: original.validity)
            let borrowed = PhoneOperationRequest(service: service, assistant: computer, context: copy,
                                                 item: request.item, association: nil, operation: request.operation)
            let refused = try? await PhoneOperationActivation.reopen(manager: manager, request: borrowed)
            bound = rejected == nil && refused == nil && service.registeredPicker(altered, carriers: manager) == nil &&
                service.registeredPicker(request, carriers: manager) != nil && HostQuit.shared.savesOpenForTesting == 1
        }
        defer { opened = nil }
        let generation = manager.modelRoutingGeneration
        try await submit(first, .applied)
        opened = nil
        guard let captured else { throw Failure() }
        log.check("PD09 only the registered body and context can reopen and the callback expires",
                  bound && service.registeredPicker(captured, carriers: manager) == nil && !captured.context.validity.isValid)
        let saved = try KeychainHelper.strictSnapshot()
        let applied = try SettingsPendingStore.serializedRead()
        log.check("PD10 the real barrier commits one selection under the original approval",
                  saved[ProviderProfiles.openaiEffortKey] == "high" && manager.modelRoutingGeneration == generation + 1 &&
                  applied.callerRequests?.count == 1 && applied.callerRequests?.first?.phonePicker != nil &&
                  applied.attempts.isEmpty && applied.picker?.code == "applied" && applied.lastResults.count == 1)
        phase = "replay and stale basis"
        try await submit(first, .applied)
        try await submit(conflict, .conflict)
        try await submit(stale, .stale)
        let replay = try SettingsPendingStore.serializedRead()
        log.check("PD11 replay precedes basis validation and a different body cannot reuse the id",
                  replay.lastResults.count == 1 && replay.picker?.id == applied.picker?.id &&
                  replay.callerRequests?.last?.code == "stale" && (try? KeychainHelper.strictSnapshot()) == saved)
        phase = "busy turn"
        try await staging(choice("waiting", .medium), before: saved)
        phase = "decision failures"
        try await decisions(choice("closed"), choice("failure"), choice("completed"))
        phase = "unconfirmed terminal write"
        try await uncertain(choice("unconfirmed", .low))
        log.check("PD18 numbered choices preserve the latest channel, installation and pairing",
                  idle && manager.lastUserChannelAddress == previous && (try? PhonePrivateFile.read(seal)) == installed &&
                  service.pairedPhones()?.first?.key == device.key && service.pairedPhones()?.first?.pairingGeneration == device.pairingGeneration)
    }

    private func interruptions(_ op: AssistantOperation) async throws {
        let changes: [(String, @MainActor () -> Void)] = [
            ("PD04 a closed gate cannot be reopened for the same callback", { [self] in
                writer.gate.closeAdmission(reason: "replacement")
                writer.gate.reopenAdmission()
            }),
            ("PD05 a replacement writer cannot use the original registration", { [self] in
                SettingsClient.inProcessWriter = SettingsWriter(host: manager)
                SettingsClient.inProcessWriter = writer
            }),
            ("PD06 a new owner registration invalidates the old callback", { [self] in
                LiveEnrollment.register(manager, kind: "daemon")
            }),
            ("PD07 cancellation after reopen stops submission", { withUnsafeCurrentTask { $0?.cancel() } })
        ]
        for (name, change) in changes {
            var lost = false
            opened = { [self] request in
                guard let registration = service.registeredPicker(request, carriers: manager) else { throw Failure() }
                await Task.yield()
                change()
                lost = !registration.lifetime.isValid
            }
            defer { opened = nil }
            try await submit(op, nil)
            log.check(name, lost && idle)
        }
        let pending = "picker-upgrade-check"
        opened = { [self] _ in
            await Task.yield()
            manager.pendingUpgradeCheckID = pending
        }
        defer { opened = nil; manager.pendingUpgradeCheckID = nil }
        try await submit(op, nil)
        log.check("PD07a a pending update check survives the interrupted callback",
                  manager.pendingUpgradeCheckID == pending && idle)
    }

    private func staging(_ op: AssistantOperation, before: [String: String]) async throws {
        manager._testSetActiveRunPlaceholder(true)
        defer { manager._testSetActiveRunPlaceholder(false) }
        try await submit(op, .pending)
        let doc = try SettingsPendingStore.serializedRead()
        guard let stage = doc.slots["ai"]?.staged, let intent = stage.change.pickerIntent,
              case .phone(let signer, _, let pairing, let link, let wipe, _) = intent.authority,
              let binding = intent.phone, let caller = doc.callerRequests?.last else { throw Failure() }
        log.check("PD12 the active turn keeps its route and stages the exact phone approval",
                  manager.isTurnActive && signer == device.key.hex && pairing == device.pairingGeneration &&
                  link == computer.hex && wipe == device.wipeAcknowledged && intent.operation == op &&
                  stage.change.writes.isEmpty && stage.change.deletes.isEmpty && caller.phonePicker == binding &&
                  caller.ticket == stage.ticket && caller.code == "pending" && doc.picker?.id == caller.id &&
                  doc.picker?.code == "pending" && (try? KeychainHelper.strictSnapshot()) == before)
        try await submit(op, .pending)
        let repeated = try SettingsPendingStore.serializedRead()
        log.check("PD13 a busy retry keeps one ticket",
                  repeated.slots["ai"]?.staged?.ticket == stage.ticket && repeated.callerRequests?.count == doc.callerRequests?.count)
        manager._testSetActiveRunPlaceholder(false)
        manager.kickSettingsApply()
        guard await transportEventually(15, { self.idle && !self.manager.settingsChangesStaged() }) else { throw Failure() }
        let after = try KeychainHelper.strictSnapshot()
        try await submit(op, .applied)
        let settled = try SettingsPendingStore.serializedRead()
        log.check("PD14 idle settlement and replay use the original authority exactly once",
                  after[ProviderProfiles.openaiEffortKey] == "medium" && (try? KeychainHelper.strictSnapshot()) == after &&
                  settled.attempts.isEmpty && settled.slots.isEmpty && settled.picker?.code == "applied" &&
                  settled.callerRequests?.last?.phonePicker == binding &&
                  settled.lastResults.filter { $0.ticket == stage.ticket && $0.state == "applied" }.count == 1)
    }

    private func decisions(_ closed: AssistantOperation, _ failure: AssistantOperation,
                           _ completed: AssistantOperation) async throws {
        let before = try KeychainHelper.strictSnapshot()
        var raised = false
        ConversationManager.routeBarrierAttemptForTesting = { [self] began in
            raised = began && manager.isRestoringMind && manager.browserSettingsMutation
            manager.admissionPaused = true
            manager.admissionPaused = false
            return began
        }
        defer {
            ConversationManager.routeBarrierAttemptForTesting = nil
            SettingsWriter.afterIntentForTesting = nil
            writer.duringReconciliationForTesting = nil
        }
        let told = (try? await submit(closed, .busy)) != nil
        ConversationManager.routeBarrierAttemptForTesting = nil
        let interrupted = try SettingsPendingStore.serializedRead()
        let ended = (try? await submit(closed, .busy)) != nil
        let repeated = try SettingsPendingStore.serializedRead()
        log.check("PD15 external closure during the writer barrier ends an interrupted id without a change, and the phone hears it",
                  told && ended && raised && interrupted.callerRequests?.last?.state == "refused" &&
                  repeated.callerRequests?.last?.id == interrupted.callerRequests?.last?.id &&
                  repeated.callerRequests?.last?.state == "refused" && repeated.attempts.isEmpty &&
                  (try? KeychainHelper.strictSnapshot()) == before)
        phase = "failed intent"
        SettingsWriter.afterIntentForTesting = { throw Failure() }
        try await submit(failure, .failed)
        SettingsWriter.afterIntentForTesting = nil
        try await submit(failure, .failed)
        let failed = try SettingsPendingStore.serializedRead()
        log.check("PD16 failure after the intent is terminal on retry",
                  failed.attempts.isEmpty && failed.lastResults.last?.state == "failed" &&
                  failed.callerRequests?.last?.code == "failed" && (try? KeychainHelper.strictSnapshot()) == before)
        phase = "late cancellation"
        var reconciled = false
        writer.duringReconciliationForTesting = {
            reconciled = (try? SettingsPendingStore.serializedRead().callerRequests?.last?.code) == "applied"
            withUnsafeCurrentTask { $0?.cancel() }
        }
        try await submit(completed, .applied)
        writer.duringReconciliationForTesting = nil
        let saved = try KeychainHelper.strictSnapshot()
        try await submit(completed, .applied)
        log.check("PD17 late cancellation preserves the proven reply and one durable change",
                  reconciled && saved[ProviderProfiles.openaiEffortKey] == "high" &&
                  (try? KeychainHelper.strictSnapshot()) == saved)
    }

    private func uncertain(_ op: AssistantOperation) async throws {
        SettingsWriter.afterSecretsWriteForTesting = { SettingsPendingStore.failWritesForTesting = true }
        defer {
            SettingsWriter.afterSecretsWriteForTesting = nil
            SettingsPendingStore.failWritesForTesting = false
        }
        try await submit(op, nil)
        SettingsWriter.afterSecretsWriteForTesting = nil
        SettingsPendingStore.failWritesForTesting = false
        let saved = try KeychainHelper.strictSnapshot()
        let journal = try SettingsPendingStore.serializedRead()
        guard let attempt = journal.attempts.values.first else { throw Failure() }
        try await submit(op, nil)
        let repeated = try SettingsPendingStore.serializedRead()
        log.check("PD17a a lost terminal write leaves the same attempt uncertain without a second apply",
                  journal.attempts.count == 1 && attempt.phonePicker != nil &&
                  saved[ProviderProfiles.openaiEffortKey] == "low" && saved[SettingsWriter.attemptMarkerKey("ai")] == attempt.attempt &&
                  repeated.attempts.count == 1 && repeated.attempts[attempt.attempt]?.phonePicker == attempt.phonePicker &&
                  (try? KeychainHelper.strictSnapshot()) == saved)
    }
}
