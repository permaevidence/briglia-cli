import BrigliaLink
import Foundation

/// Extra picker only. The callback supplies the signer and association.
/// The selected process and the physical settings owner supply the scope.
struct PhoneExtraPicker: Sendable {
    private typealias Denied = PhoneRequestValidity.Revoked

    struct Grant: Sendable {
        let computer: LinkPublicKey
        let assistant: LinkPublicKey
        let profile: String
        let generation: String
        let association: LinkAssociation?
        let context: PhoneRequestContext

        func accepts(_ access: PickerService.Access, context candidate: PhoneRequestContext,
                     selected: LinkAssociation?) -> Bool {
            guard !access.scope.target.isMain, access.scope.computer == computer,
                  context == candidate, context.validity === candidate.validity,
                  LinkText.same(context.requestID, candidate.requestID), !context.requestID.isEmpty,
                  let caller = access.phoneContext, caller == context, caller.validity === context.validity,
                  LinkText.same(caller.requestID, context.requestID),
                  context.device != assistant, context.device != access.scope.computer,
                  context.pairingGeneration > 0, context.wipeGeneration >= 0,
                  PhoneOperationActivation.matchesPicker(access.scope, profile: profile, generation: generation,
                      assistant: assistant, device: context.device, original: association, selected: selected),
                  !Task.isCancelled, context.validity.isValid, (try? access.stillValid()) != nil else { return false }
            return true
        }

        func matches(_ operation: AssistantOperation, original: AssistantOperation,
                     context: PhoneRequestContext, access: PickerService.Access,
                     selected: LinkAssociation?, seal: Data, reopened: Data) -> Bool {
            guard case .pick = operation.action, access.scope.matches(operation), seal == reopened,
                  operation.json.encoded().utf8.elementsEqual(original.json.encoded().utf8),
                  accepts(access, context: context, selected: selected) else { return false }
            return PhoneOperationStore.isReady(seal)
        }
    }

    /// Captured at Link intake, or afresh on idle settlement. No directory
    /// owner, main lease or main launch is available to this process.
    struct Pin: Sendable {
        let member: MemberLease
        let profile: String
        let generation: String
        let image: HostDir.FileIdentity
        let launch: HostContext.State
        let monitor: Task<Void, Never>
        let writer: ObjectIdentifier
        let attachment: ObjectIdentifier
        let assistant: LinkPublicKey
        let computer: LinkPublicKey
        let seal: Data
        let installation: Data
        let journal: String
        let settings: String
        let roster: String
        private let localOwner: [String]

        // Inspect only the selected home. This verifies the actual running
        // executable, unique member, PID, instance lock and selected roots
        // without contacting a main process or opening its settings.
        private static func localEvidence(_ generation: String) throws -> [String] {
            let profile = AssistantProfile.selectedName
            let homes = try PhoneEnrollmentOwners.live(profile: profile, generation: generation, main: false)
            var evidence = try [homes.directory(homes.main.config), homes.directory(homes.main.data),
                                homes.directory(homes.registry)]
            _ = try homes.owner(homes.extra, id: profile, local: true, evidence: &evidence)
            return evidence
        }

        func verifyLocalOwner() throws {
            guard try Self.localEvidence(generation) == localOwner else { throw Denied() }
        }

        /// What a choice depends on in the list of assistants: the first one
        /// and this one. The list is written for other reasons too, like a
        /// new key, On and Off, or another assistant. A choice that is on
        /// its way stays good then.
        static func roster(in doc: AssistantRegistry.Document?, profile: String) -> String? {
            guard let first = doc?.record(AssistantProfile.defaultName), let own = doc?.record(profile), first != own,
                  own.state == "active" else { return nil }
            return RuntimeFS.sha256(Data(LinkJSON.array([first.generation, own.generation, own.displayName].map(LinkJSON.string)).encoded().utf8))
        }

        static func roster(_ profile: String, paths: AssistantRegistry.Paths = .live) throws -> String? {
            guard try PhonePrivateFile.info(paths.registry) != nil else { return nil }
            return roster(in: try AssistantRegistry.read(paths), profile: profile)
        }

        @MainActor init?(_ manager: ConversationManager, writer: SettingsWriter, assistant: LinkPublicKey) {
            // Link may already hold a delegated view. Only sample public
            // records and physical stamps here. The owner verifies them
            // under its own readers after leaving the Link decision.
            let main = PhoneMainMembership.live
            guard AssistantProfile.isExtra, manager.upgradeOwner == nil,
                  let member = MemberEntry.current, let generation = MemberEntry.generation,
                  let localOwner = try? Self.localEvidence(generation),
                  let monitor = manager.upgradeMonitorTask, !monitor.isCancelled,
                  let image = AppChatSocketServer.enrollmentImage,
                  let (state, hosted) = HostContext.directoryLaunch, !hosted, !state.inherited,
                  state.hostValue == nil, HostContext.isInstanceID(state.instanceID), state.image > 0,
                  member.sidecar.sessionKind == (state.headless ? "daemon" : "chat"),
                  let record = try? main.record(), let computer = try? LinkPublicKey(hex: record.computer),
                  computer != assistant, (try? main.belongs(record)) == true,
                  let seal = try? PhoneOperationActivation.pickerSeal(),
                  PhoneOperationStore.isReady(seal),
                  let installation = try? PhoneOperationActivation.pickerInstallation(validate: false),
                  let settings = try? PhonePublicIdentity.stored(in: StoragePaths.configRoot).stamp(),
                  let roster = try? Self.roster(AssistantProfile.selectedName) else { return nil }
            self.computer = computer
            self.localOwner = localOwner
            self.seal = seal
            self.installation = installation
            journal = record.identity
            self.settings = settings
            self.roster = roster
            self.member = member
            self.generation = generation
            profile = AssistantProfile.selectedName
            self.image = image
            launch = state
            self.monitor = monitor
            self.writer = ObjectIdentifier(writer)
            attachment = ObjectIdentifier(writer.pickerAttachment)
            self.assistant = assistant
            guard attached(manager, writer: writer) else { return nil }
        }

        @MainActor func attached(_ manager: ConversationManager, writer: SettingsWriter) -> Bool {
            guard manager.upgradeOwner == nil, manager.upgradeMonitorTask == monitor,
                  manager.settingsWriterStorage === writer, writer.host === manager,
                  self.writer == ObjectIdentifier(writer), attachment == ObjectIdentifier(writer.pickerAttachment),
                  SettingsClient.inProcessWriter === writer, manager.phonePickerRuntimeReady,
                  let source = manager.phoneLink, (try? source.extraPickerIdentity(for: manager)) == assistant,
                  current else { return false }
            return true
        }

        var current: Bool {
            guard !Task.isCancelled, !monitor.isCancelled, !HostExitPlan.closing,
                  let (state, hosted) = HostContext.directoryLaunch, !hosted, state.hostValue == nil,
                  !state.inherited, state.instanceID == launch.instanceID, state.image == launch.image,
                  state.headless == launch.headless, state.supervised == launch.supervised,
                  MemberEntry.current === member, MemberEntry.generation == generation,
                  profile == AssistantProfile.selectedName, member.held, InstanceLease.isHeldInThisProcess,
                  image == FirstAddAdmission.executableIdentity else { return false }
            return true
        }
    }

    let pin: Pin
    var installation: Data { pin.installation }
    var computer: LinkPublicKey { pin.computer }

    init(_ pin: Pin, settling: Bool) throws {
        guard pin.current,
              !pin.member.sidecar.coordinator, !pin.member.sidecar.recovery,
              pin.member.sidecar.role == "assistant", UpgradeWork.shared.participating,
              let record = try PhoneMainMembership.live.record() else { throw Denied() }
        try pin.verifyLocalOwner()
        try PhoneOperationActivation.checkLaunch(pin.image)
        self.pin = pin
        let computer = pin.computer
        guard record.computer == computer.hex, record.identity == pin.journal,
              try PhonePublicIdentity.stored(in: StoragePaths.configRoot).stamp() == pin.settings,
              try PhoneOperationActivation.pickerInstallation(validate: settling) == pin.installation
        else { throw Denied() }
        try check()
    }

    func check() throws {
        let main = PhoneMainMembership.live
        guard pin.current, UpgradeWork.shared.participating,
              try PhonePrivateFile.info(ExtraBacklogWipe.marker) == nil,
              let record = try main.record(), record.computer == computer.hex,
              record.identity == pin.journal, try main.belongs(record),
              try Pin.roster(pin.profile) == pin.roster,
              try PhoneOperationActivation.pickerSeal() == pin.seal,
              try PhoneOperationActivation.pickerInstallation(validate: false) == installation
        else { throw Denied() }
    }

    func grant(_ context: PhoneRequestContext, association: LinkAssociation?) -> Grant {
        Grant(computer: computer, assistant: pin.assistant, profile: pin.profile, generation: pin.generation,
              association: association, context: context)
    }
}

extension ConversationManager {
    var canBeginPhonePicker: Bool {
        AssistantProfile.isDefault ? canBeginPhoneDiscovery : phonePickerObstacle == nil
    }

    /// Why the AI choices can't be read just now, nil when they can. The
    /// name goes into the log when a phone gets none.
    var phonePickerObstacle: String? {
        if AssistantProfile.isDefault, let name = phoneDiscoveryObstacle { return name }
        if let name = mainWorkObstacle { return name }
        if enrollmentPending { return "another question" }
        if assistantsMenuOperations != 0 { return "assistants being changed" }
        if !phonePickerRuntimeReady { return "update or settings work" }
        if !directoryActivity.admitted { return "not started" }
        if AssistantProfile.isDefault { return nil }
        guard phonePairingIsAdmitted, upgradeOwner == nil else { return "phone intake closed" }
        guard let writer = try? LiveRename.writer(self) else { return "settings not open" }
        if writer.gate.isHeld || writer.gate.queued != 0 { return "settings in use" }
        guard let source = phoneLink, (try? source.extraPickerIdentity(for: self)) != nil else { return "phone link not ready" }
        return nil
    }
}
