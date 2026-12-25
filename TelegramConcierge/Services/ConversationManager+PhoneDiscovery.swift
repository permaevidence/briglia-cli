import BrigliaLink
import Foundation

/// One non-queueing settings admission covers the original callback, including
/// the legacy snapshot and activation. The numbered save belongs to Link.
@MainActor
final class PhoneDiscovery {
    typealias Denied = PhoneRequestValidity.Revoked
    private(set) var active: Admission?
    /// Why the last question ended without the list, for the log. Fixed
    /// words only, never a name, a key or a path.
    var obstacle = ""
    /// The same for the AI choices.
    var pickerObstacle = ""

    enum Origin {
        case inquiry(ControlMessage, PhoneInquiry)
        case enrollment(PhoneOperationRequest, PhoneRequestValidity)
    }

    enum Purpose: Sendable {
        case lab
        case preparePicker(UpgradeAuthority)
        case mainDirectory(Directory)
        case mainEnrollment(PhoneOperationActivation.Enrollment)

        // Sampling can publish a revision. Preparation never samples.
        @MainActor func reply(to original: ControlMessage,
                              publish: @MainActor () async -> ControlMessage) async -> ControlMessage {
            switch self {
            case .lab, .mainDirectory: return await publish()
            case .preparePicker, .mainEnrollment: return original
            }
        }

        // Stay in the original Link callback. A phone reacting immediately
        // must be able to take the writer for its own independent read.
        @MainActor func finish(becameReady: Bool, release: () -> Void,
                               current: () -> Bool, hint: () -> Void) {
            release()
            guard case .preparePicker = self, becameReady, !Task.isCancelled, current(), !Task.isCancelled else { return }
            hint()
        }
    }

    struct Directory: Sendable {
        let seal: Data
        let grant: UpgradeAuthority

        func matches(_ current: Data) -> Bool { seal == current && PhoneOperationStore.isReady(current) }
    }

    // The full canonical request excludes mixed capabilities, duplicates,
    // provider filters and proposed host queries. Empty solo lines are valid.
    static func preparationRequest(_ message: ControlMessage, _ context: PhoneRequestContext) -> Bool {
        guard context.pairingGeneration > 0, context.wipeGeneration >= 0, context.validity.isValid,
              let expected = try? AssistantDiscovery.directoryRequest(id: context.requestID) else { return false }
        return message == expected
    }

    static func validPreparationReply(_ original: ControlMessage, for message: ControlMessage,
                                      context: PhoneRequestContext) -> Bool {
        guard preparationRequest(message, context), original.type == .state, !original.carriesSecret,
              original.number("v") == PhoneStateSnapshot.version, let id = original.requestID,
              LinkText.same(id, context.requestID),
              let sections = original.value("sections")?.members, sections.count == 1,
              sections[0].name == "assistants", let fields = sections[0].value.members, fields.count == 1,
              fields[0].name == "lines", let lines = fields[0].value.arrayValue,
              lines.allSatisfy({ $0.stringValue != nil }) else { return false }
        return true
    }

    @MainActor
    final class Admission {
        let service: PhoneLinkService
        let context: PhoneRequestContext
        let origin: Origin
        let purpose: Purpose
        let owner: DirectoryObservations.Owner
        let computer: LinkPublicKey
        let lifetime: PhoneRequestValidity
        let image: HostDir.FileIdentity
        let member: MemberLease?
        let writer: SettingsWriter
        let token: SettingsCommitGate.Token
        fileprivate(set) var installation: PhoneOperationActivation.DirectoryEvidence?
        var directoryDelivery: PhonePermission?
        private(set) var preparedPicker = false
        private let monitor: Task<Void, Never>?
        private let routing: Int
        private let stamp: String?
        private let epoch: Int
        private let save: Int
        private let shutdown: UUID

        var read: PhoneDirectoryRead {
            PhoneDirectoryRead(owner: owner, member: member?.uuid, computer: computer, context: context)
        }

        fileprivate init(_ manager: ConversationManager, _ service: PhoneLinkService,
                         _ context: PhoneRequestContext, _ origin: Origin, _ purpose: Purpose) throws {
            guard manager.canBeginPhoneDiscovery, manager.phoneLink === service,
                  (manager.channels[.phone] as? PhoneLinkService) === service,
                  let image = LiveEnrollment.registeredImage,
                  let writer = manager.settingsWriterStorage else { throw Denied() }
            let owner: DirectoryObservations.Owner
            if case .mainDirectory = purpose { owner = try .init(manager, nonblocking: true) }
            else { owner = try .init(manager) }
            let computer = try service.discoveryIdentity(for: manager)
            guard try owner.runningMain() === manager,
                  service.dataDirectory.path.utf8.elementsEqual(manager.appFolder.path.utf8),
                  manager.appFolder.path.utf8.elementsEqual(MachinePaths.defaultDataRoot().path.utf8)
            else { throw Denied() }

            let registration: PhoneRequestValidity
            switch origin {
            case .inquiry(let message, let proof):
                guard proof.assistant == computer, proof.association == nil,
                      AssistantDiscovery.wantsDirectory(message),
                      proof.isCurrent(in: service, for: message, context: context, carriers: manager)
                else { throw Denied() }
                registration = proof.lifetime
                save = HostQuit.shared.beginSave()
                guard save != 0 else { throw Denied() }
            case .enrollment(let request, let submission):
                guard request.context.validity === context.validity, request.context == context,
                      request.assistant == computer, request.service === service,
                      service.registeredEnrollment(request, carriers: manager) === submission else { throw Denied() }
                registration = submission
                save = 0
            }
            guard let token = writer.gate.acquireIfIdle() else {
                if save != 0 { HostQuit.shared.endSave(save) }
                throw Denied()
            }
            self.owner = owner
            self.computer = computer
            self.image = image
            self.service = service
            self.context = context
            self.origin = origin
            self.purpose = purpose
            self.writer = writer
            self.token = token
            member = MemberEntry.current
            epoch = service.snapshot().epoch
            shutdown = manager.upgradeShutdown.begin()
            let monitor = manager.upgradeMonitorTask
            self.monitor = monitor
            routing = manager.modelRoutingGeneration
            stamp = manager.serviceConfigStamp
            let activity = manager.directoryActivity
            lifetime = PhoneRequestValidity(permission: PhonePermission(check: {
                registration.isValid && activity.admitted && monitor?.isCancelled != true &&
                    !HostExitPlan.closing
            }))
            writer.gate.setCancelHandler(token) { [lifetime] in lifetime.revoke() }
        }

        func check(_ manager: ConversationManager) throws {
            guard manager.phoneDiscovery.active === self, lifetime.isValid, !Task.isCancelled,
                  try owner.runningMain() === manager, manager.settingsWriterStorage === writer,
                  writer.gate.tokenHeldByCurrentTask == token, writer.gate.queued == 0,
                  manager.mainIdentityRequest == nil, manager.settingsApplyTask == nil,
                  manager.assistantsMenuOperations == 0, !manager.upgradeShutdown.exiting,
                  manager.upgradeRepairTask == nil, manager.upgradeExecution == nil, manager.publicationCancellation == nil,
                  manager.upgradeMonitorTask == monitor, !HostQuit.shared.sealed,
                  manager.phoneLink === service, manager.phonePairingIsAdmitted, manager.phoneIntakeIsOpen,
                  PhoneExperiment.isEnabled(), MemberEntry.current === member,
                  LiveEnrollment.registeredImage == image, try service.discoveryIdentity(for: manager) == computer,
                  service.upgradeRequestsBusy, service.snapshot().epoch == epoch else { throw Denied() }
            switch origin {
            case .inquiry(let message, let proof):
                guard proof.isCurrent(in: service, for: message, context: context, carriers: manager) else { throw Denied() }
                if case .preparePicker(let grant) = purpose {
                    // This admission now owns the discovery slot and writer.
                    // Requiring either to be idle here would reject our own callback.
                    guard manager.phonePickerRuntimeReady, !manager.mindHistorySwapInProgress,
                          manager.memoryReplacementLock == nil, !service.upgradeWorkBusy,
                          try service.mainPickerIdentity(for: manager) == computer,
                          try Self.grant(service, context, computer) == grant else { throw Denied() }
                } else if case .mainDirectory(let pin) = purpose {
                    guard service.isProduction, proof.association == nil, proof.extra == nil,
                          proof.pickerLaunch.currentDirectory, manager.mainWorkObstacle == nil,
                          try service.mainPickerIdentity(for: manager) == computer,
                          try Self.grant(service, context, computer) == pin.grant else { throw Denied() }
                }
            case .enrollment(let request, let submission):
                guard service.registeredEnrollment(request, carriers: manager) === submission else { throw Denied() }
                if case .mainEnrollment(let pin) = purpose {
                    guard manager.mainEnrollmentReady, service.upgradeWorkBusy,
                          try service.mainPickerIdentity(for: manager) == computer,
                          try Self.grant(service, context, computer) == pin.grant,
                          try PhoneOperationActivation.pickerSeal() == pin.seal else { throw Denied() }
                }
            }
            try lifetime.check()
        }

        func confirmReply(_ manager: ConversationManager, evidence: PhoneOperationActivation.DirectoryEvidence) throws {
            try check(manager)
            if case .mainDirectory(let pin) = purpose {
                guard evidence.matches(lifetime, context), evidence.computer == computer,
                      evidence.reopened(pin) else { throw Denied() }
            }
            guard case .preparePicker = purpose else { return }
            guard evidence.computer == computer, evidence.matches(lifetime, context) else { throw Denied() }
            preparedPicker = evidence.becameReady
        }

        static func grant(_ service: PhoneLinkService, _ context: PhoneRequestContext,
                          _ computer: LinkPublicKey) throws -> UpgradeAuthority {
            let state = service.snapshot()
            let epoch = PhoneGrantEpoch.read()
            guard epoch != PhoneLinkEpoch.unreadableMarker, state.wipeGeneration == context.wipeGeneration,
                  let phone = state.devices.first(where: { $0.key == context.device }),
                  phone.association == nil, phone.pairingGeneration == context.pairingGeneration,
                  phone.wipeAcknowledged == context.wipeGeneration else { throw Denied() }
            return try .phone(phone, link: computer.hex, epoch: PhonePrivateFile.epoch(service.dataDirectory),
                              wipe: state.wipeGeneration, switchEpoch: epoch)
        }

        fileprivate func finish(_ manager: ConversationManager) {
            lifetime.revoke()
            writer.gate.release(token)
            manager.upgradeShutdown.finish(shutdown)
            if save != 0 { HostQuit.shared.endSave(save) }
        }
    }

    fileprivate func begin(_ manager: ConversationManager, _ service: PhoneLinkService,
                           _ context: PhoneRequestContext, _ origin: Origin) -> Admission? {
        guard manager.phoneDiscovery === self, active == nil else { return refused("another question") }
        let purpose: Purpose
        if service.isProduction {
            switch origin {
            case .inquiry(let message, let proof):
                guard proof.association == nil, Self.preparationRequest(message, context) else { return nil }
                if let name = manager.phoneDiscoveryObstacle ?? manager.mainWorkObstacle { return refused(name) }
                guard proof.isCurrent(in: service, for: message, context: context, carriers: manager)
                else { return refused("question no longer registered") }
                guard (try? service.mainPickerIdentity(for: manager)) == proof.assistant
                else { return refused("first assistant's identity") }
                guard let grant = try? Admission.grant(service, context, proof.assistant)
                else { return refused("phone's pairing") }
                guard let store = try? PhoneOperationActivation.directoryStore(in: MachinePaths.defaultConfigRoot())
                else { return refused("record of requests") }
                switch store {
                case .prepare:
                    guard manager.phonePickerRuntimeReady, !service.upgradeWorkBusy else { return refused("update work") }
                    purpose = .preparePicker(grant)
                case .installed(let seal):
                    guard proof.pickerLaunch.currentDirectory else { return refused("Mac app not answering") }
                    guard proof.extra == nil, PhoneOperationStore.isReady(seal) else { return refused("record of requests") }
                    purpose = .mainDirectory(Directory(seal: seal, grant: grant))
                }
            case .enrollment(let request, let submission):
                guard manager.canBeginPhoneDiscovery, manager.mainEnrollmentReady, service.upgradeWorkBusy,
                      let pin = service.enrollmentPin(request, carriers: manager, submission: submission),
                      (try? service.mainPickerIdentity(for: manager)) == request.assistant,
                      (try? Admission.grant(service, context, request.assistant)) == pin.grant,
                      (try? PhoneOperationActivation.pickerSeal()) == pin.seal
                else { return nil }
                purpose = .mainEnrollment(pin)
            }
        } else {
            // Isolated channel exercises keep their own publication policy.
            guard adaCLIVersion.hasSuffix("-dev") else { return nil }
            if PhoneChannelSelftest.discoveryService !== service {
                guard case .inquiry = origin, service.pickerLabOwner(manager) else { return nil }
            }
            purpose = .lab
        }
        guard let admission = try? Admission(manager, service, context, origin, purpose) else { return refused("admission") }
        active = admission
        return admission
    }

    private func refused(_ name: String) -> Admission? {
        obstacle = name
        return nil
    }

    /// What stopped an admitted question. A condition that no longer holds
    /// says more than the step that noticed it.
    func stopped(_ manager: ConversationManager, at step: String, _ error: Error? = nil) {
        obstacle = manager.mainWorkObstacle ?? Self.named(step, error)
    }

    static func named(_ step: String, _ error: Error?) -> String {
        switch error {
        case let error as MachineDirectory.Failure: return "\(step): \(error)"
        case let error as PhonePrivateFile.Unknown: return step + (error.busy ? ": a file in use" : ": a file not readable")
        case .some(let error): return "\(step): \(type(of: error))"
        case nil: return step
        }
    }

    func end(_ manager: ConversationManager, _ admission: Admission) {
        guard active === admission else { return }
        admission.purpose.finish(becameReady: admission.preparedPicker) {
            admission.finish(manager)
            active = nil
        } current: {
            // finish revokes the writer admission. Link still owns the
            // separate inquiry until phoneState returns.
            guard case .inquiry(let message, let proof) = admission.origin,
                  admission.service.isProduction, manager.phoneLink === admission.service,
                  manager.settingsWriterStorage === admission.writer, !admission.writer.gate.isHeld,
                  manager.upgradeMonitorTask?.isCancelled != true,
                  (try? admission.owner.runningMain()) === manager else { return false }
            return proof.isCurrent(in: admission.service, for: message, context: admission.context, carriers: manager)
        } hint: {
            admission.service.sendStateChanged()
        }
    }
}

extension ConversationManager {
    var canBeginPhoneDiscovery: Bool { phoneDiscoveryObstacle == nil }

    /// The first condition that a new question from a phone does not meet.
    var phoneDiscoveryObstacle: String? {
        if !AssistantProfile.isDefault || !ownsUpgradeWork || !LiveEnrollment.owns(self) { return "not the first assistant" }
        if enrollmentPending { return "another question" }
        if !isPolling { return "not started" }
        if !startupRecoveryDone { return "still starting" }
        if runMode != .full { return "no AI provider" }
        if !phoneIntakeIsOpen || !phonePairingIsAdmitted { return "phone intake closed" }
        if upgradeShutdown.exiting || HostQuit.shared.sealed || upgradeMonitorTask?.isCancelled == true { return "stopping" }
        if publicationCancellation != nil || upgradeRepairTask != nil || upgradeExecution != nil { return "update running" }
        if assistantsMenuOperations != 0 { return "assistants being changed" }
        if settingsApplyTask != nil { return "settings being applied" }
        guard let writer = try? LiveRename.writer(self) else { return "settings not open" }
        return writer.gate.isHeld || writer.gate.queued != 0 ? "settings in use" : nil
    }

    func beginPhoneInquiry(_ request: ControlMessage, context: PhoneRequestContext) -> PhoneDiscovery.Admission? {
        guard AssistantProfile.isDefault, AssistantDiscovery.wantsDirectory(request), let service = phoneLink,
              let proof = service.registeredInquiry(request, context: context, carriers: self) else { return nil }
        return phoneDiscovery.begin(self, service, context, .inquiry(request, proof))
    }

    func runPhoneOperation(_ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt {
        if [.create, .edit, .delete].contains(request.operation.action.kind) {
            return try await changeAssistants(request)
        }
        if case .pick = request.operation.action {
            if !request.service.pickerLabOwner(self) {
                guard let registration = request.service.registeredPicker(request, carriers: self)
                else { return try request.unavailable() }
                if request.operation.target.isMain {
                    guard request.association == nil,
                          (try? request.service.mainPickerIdentity(for: self)) == request.assistant
                    else { return try request.unavailable() }
                } else {
                    guard let pin = registration.extra, pin.assistant == request.assistant,
                          let writer = settingsWriterStorage, pin.attached(self, writer: writer)
                    else { return try request.unavailable() }
                }
            }
            return try await PhonePickerDispatch.run(self, request)
        }
        guard case .enroll = request.operation.action, !request.operation.target.isMain,
              AssistantProfile.isDefault, phoneLink === request.service,
              let submission = request.service.registeredEnrollment(request, carriers: self),
              let admission = phoneDiscovery.begin(self, request.service, request.context, .enrollment(request, submission))
        else { return try request.unavailable() }
        defer { phoneDiscovery.end(self, admission) }
        let receipt = try await withTaskCancellationHandler(operation: {
            try admission.check(self)
            let operations = try await PhoneOperationActivation.reopen(manager: self, request: request)
            try admission.check(self)
            guard let ticket = operations.store.activation, operations.computer == admission.computer else {
                throw PhoneRequestValidity.Revoked()
            }
            admission.installation = ticket.directory
            let result = try await enrollPhone(request, owner: admission.owner, operations: operations,
                                               lifetime: admission.lifetime)
            try admission.check(self)
            return result
        }, onCancel: { [lifetime = admission.lifetime] in lifetime.revoke() })
        try admission.check(self)
        return receipt
    }
}
