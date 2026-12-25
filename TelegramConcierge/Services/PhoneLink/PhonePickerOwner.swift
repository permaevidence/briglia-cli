import BrigliaLink
import Foundation

/// A request-scoped picker. Never install this as a general settings or
/// upgrade authorizer. A later idle apply needs a new settlement owner.
struct PhonePickerOwner: Sendable {
    private typealias Denied = PhonePrivateFile.Unknown
    private typealias Evidence = PhonePickerAuthority.Evidence

    /// Persist only this digest alongside the canonical picker intent in
    /// the same owner transaction. It confers no right without a fresh
    /// local decision. Never synthesize missing evidence on recovery.
    struct Proof: Codable, Equatable, Sendable {
        private let digest: String
        var fingerprint: String { digest }

        fileprivate init(_ intent: PickerIntent, binding: String) throws {
            guard let op = intent.operation, let receipt = intent.receiptID(for: op) else { throw Denied() }
            let fields = ["phone-picker-operation-v1", receipt, intent.digest, binding]
            digest = RuntimeFS.sha256(Data(LinkJSON.array(fields.map(LinkJSON.string)).encoded().utf8))
        }
    }

    /// Everything could be read, and the phone is still paired, but a
    /// waiting choice was made for something else than what is there now.
    /// That never changes back, unlike a file that is only busy.
    struct Outdated: Error {}

    let access: PickerService.Access
    let proof: Proof?
    private let resolver: PhonePickerAuthority
    private let admitted: Evidence
    private let sameSource: @MainActor @Sendable (Bool) -> Bool
    private let process: ProcessOwner?
    private let sameSession: @MainActor @Sendable () -> Bool
    private let original: PhoneOperationRequest?
    private let registration: PhonePickerRegistration?
    var extraPicker: PhoneExtraPicker? { process?.extra }
    var association: LinkAssociation? { resolver.device.association }

    func resolveExtra() throws -> PickerService.Scope {
        guard let extraPicker, try checked().scope.computer == extraPicker.computer else { throw Denied() }
        return admitted.scope
    }

    /// Settings and its directory mirror may have been replaced by Apply.
    /// Verify both again with the original pairing, process and binding.
    /// On the relay the delegated permission already holds its readers.
    @MainActor func extraDelivery(seal: Data, transport: PhonePermission) throws -> PhonePermission {
        guard let process, let extra = process.extra, let local = resolver.extra,
              transport.allows(), sameSession(), !Task.isCancelled,
              try PhoneOperationActivation.pickerSeal() == seal else { throw Denied() }
        let current = try resolver.withEvidence(capturing: true) { value in
            guard value.scope == admitted.scope, value.authority == admitted.authority,
                  value.binding == admitted.binding, original != nil || value == admitted else { throw Denied() }
            return value
        }
        let view = PhonePickerAuthority(main: resolver.main, extra: local, configuration: resolver.configuration,
            assistant: resolver.assistant, device: resolver.device, wipe: resolver.wipe, generation: resolver.generation,
            owner: { try process.check() }, localStore: { _ in try local.identity.stamp() })
        let validity = access.phoneContext?.validity
        return PhonePermission(handoff: { send in
            guard transport.allows(), !HostExitPlan.closing, !Task.isCancelled,
                  (try? PhoneOperationActivation.pickerSeal()) == seal else { return false }
            return withExtendedLifetime(validity) {
                view.permitsDelivery(current) {
                    guard transport.allows(), extra.pin.current else { return false }
                    send()
                    return true
                }
            }
        })
    }

    var machineRoot: URL { isolated ? resolver.main.root.resolvingSymlinksInPath() : resolver.main.root }
    var machineConfiguration: URL { resolver.main.storeLock?.deletingLastPathComponent() ?? machineRoot }
    var isolated: Bool { resolver.main.storeLock == nil }

    /// Snapshot may itself consult membership. Take it on the actor before
    /// entering the synchronous store section and never inside handoff.
    @MainActor func requireSession(barrier: Bool = false) throws {
        guard sameSource(barrier), sameSession() else { throw Denied() }
    }

    @MainActor func require(_ request: PhoneOperationRequest, writer: SettingsWriter) throws {
        guard let original, let registration, proof != nil, original.service === request.service,
              request.service.pickerIdentity(request) === registration,
              isolated || registration.bind(writer) else { throw Denied() }
        try requireWriter(writer)
        try requireSession()
        try access.stillValid()
    }

    @MainActor func requireWriter(_ writer: SettingsWriter, barrier: Bool = false) throws {
        guard proof != nil, sameSource(barrier), writer.gate.isHeld, writer.gate.admissionClosedReason == nil,
              let host = writer.host, host.switchRefusal() == nil, host.admissionRefusal() == nil,
              !HostExitPlan.closing, !HostQuit.shared.sealed, !Task.isCancelled,
              SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite else { throw Denied() }
        if isolated {
            guard writer.isolatedPhoneWriter, let lab = host as? PhonePickerWriterLab else { throw Denied() }
            if let original {
                guard let registration, let live = lab.registration, live.service === original.service,
                      live.service.pickerIdentity(live, barrier: barrier) === registration
                else { throw Denied() }
            }
        } else {
            guard let manager = host as? ConversationManager, manager.settingsWriterStorage === writer,
                  SettingsClient.inProcessWriter === writer,
                  resolver.profile == AssistantProfile.selectedName, resolver.root == StoragePaths.dataRoot,
                  machineRoot == MachinePaths.defaultDataRoot(),
                  machineConfiguration.path == MachinePaths.defaultConfigRoot().path else { throw Denied() }
            if original != nil {
                guard let registration, registration.owns(writer),
                      PhonePickerDispatch.permits(writer, registration, barrier: barrier) else { throw Denied() }
            }
        }
    }

    /// Only discovery() can bind the registered callback to a live owner.
    /// A fixture owner or a stand-alone Access cannot supply this binding.
    struct Discovery: Sendable {
        fileprivate let owner: PhonePickerOwner
        let inquiry: PhoneInquiry
        let message: ControlMessage
        let context: PhoneRequestContext
        var access: PickerService.Access { owner.access }
        var extraPicker: PhoneExtraPicker? { owner.extraPicker }
        var association: LinkAssociation? { owner.association }

        // Compare both optional associations, including nil. Matching the
        // local pairing alone says nothing about which main phone owns it.
        static func matches(_ original: LinkAssociation?, selected: LinkAssociation?,
                            device: LinkPublicKey, scope: PickerService.Scope) -> Bool {
            guard original == selected else { return false }
            guard let original else { return true }
            return !scope.target.isMain && original.device == device &&
                original.computer == scope.computer && original.target == scope.target
        }

        /// Re-resolve the committed pairing and membership under the picker
        /// readers. The retained Link permission is checked outside those locks.
        func resolve() throws -> PickerService.Scope {
            try inquiry.lifetime.check()
            let current = try owner.checked()
            try inquiry.lifetime.check()
            return current.scope
        }

        @MainActor func check() throws {
            try owner.requireSession()
            _ = try resolve()
        }

        @MainActor func snapshot() throws -> PickerSnapshot {
            try owner.service.snapshot(access)
        }

        @MainActor func hostBasis(for query: PickerHostQuery, original: ControlMessage) throws -> PickerBasis {
            let epoch = try ReplacementEpoch.read()
            let store = try KeychainHelper.strictSnapshot()
            guard !CredentialCatalog.unsafeModelInput(query.model, store: store),
                  PickerService.safe(query.json.encoded(), store: store),
                  original.value("sections")?.member("hosts") == PhoneStateSnapshot.hosts(store: store)
            else { throw Denied() }
            return try owner.service.ownerProjection(store, scope: access.scope, epoch: epoch).snapshot.context
        }

        @MainActor func hosts(_ query: PickerHostQuery) async -> PickerHosts? {
            guard inquiry.association == association, inquiry.lifetime.isValid,
                  PhonePickerHosts.exact(message) == query, query.context.computer == access.scope.computer,
                  query.context.target == access.scope.target else { return nil }
            return await owner.service.hosts(query, access: access)
        }

        /// A queued state can reach a relay after callback cleanup. Retain
        /// only a veto on that transmission, never a reusable read. Compare
        /// the already verified physical store stamp without reading keys
        /// or consulting the settings writer on the event loop.
        @MainActor func hostDelivery(seal: Data) throws -> PhonePermission {
            if extraPicker != nil {
                return try owner.extraDelivery(seal: seal, transport: inquiry.transport)
            }
            let original = owner.resolver
            guard let process = owner.process, process.roster != nil, original.extra == nil, !owner.isolated,
                  inquiry.association == nil, inquiry.lifetime.isValid,
                  PhonePickerHosts.exact(message) != nil else { throw Denied() }
            let main = original.main
            let view = PhonePickerAuthority(main: main, extra: nil, configuration: original.configuration,
                assistant: original.assistant, device: original.device, wipe: original.wipe, generation: nil,
                owner: { try process.check() }, localStore: { _ in try main.identity.stamp() })
            let expected = owner.admitted
            let transport = inquiry.transport
            let launch = inquiry.pickerLaunch
            let validity = context.validity
            return PhonePermission(handoff: { send in
                guard transport.allows(), validity.isValid, !HostExitPlan.closing,
                      (try? PhoneOperationActivation.pickerSeal()) == seal else { return false }
                return (try? view.withEvidence { current in
                    guard current == expected, transport.allows(), validity.isValid, launch.current else { return false }
                    send()
                    return true
                }) == true
            })
        }

        @MainActor func providerDelivery(seal: Data) throws -> PhonePermission {
            try owner.extraDelivery(seal: seal, transport: inquiry.transport)
        }
    }

    /// Call in the authenticated state handler. Do not retain an inquiry's
    /// access beyond its callback. Proposed hosts use a separate opt-in.
    @MainActor static func discovery(manager: ConversationManager, source: PhoneLinkService,
                                     inquiry: ControlMessage, context: PhoneRequestContext) throws -> Discovery {
        guard let registration = source.registeredInquiry(inquiry, context: context, carriers: manager),
              let writer = manager.settingsWriterStorage, writer.gate.tokenHeldByCurrentTask != nil
        else { throw Denied() }
        let owner = try live(manager, source, .discovery(inquiry, context),
                             launch: registration.pickerLaunch, inquiry: registration)
        let device = owner.resolver.device
        guard !owner.isolated, owner.proof == nil, owner.original == nil,
              owner.access.phoneContext?.validity === context.validity,
              owner.access.scope.target.key == registration.assistant,
              device.key == context.device, device.pairingGeneration == context.pairingGeneration,
              device.pairedAt == registration.device.pairedAt,
              device.wipeAcknowledged == context.wipeGeneration, owner.resolver.wipe == context.wipeGeneration,
              Discovery.matches(registration.association, selected: device.association,
                                device: device.key, scope: owner.access.scope),
              registration.isCurrent(in: source, for: inquiry, context: context, carriers: manager)
        else { throw Denied() }
        return Discovery(owner: owner, inquiry: registration, message: inquiry, context: context)
    }

    @MainActor static func mutation(manager: ConversationManager, request: PhoneOperationRequest) throws -> Self {
        guard let registration = request.service.registeredPicker(request, carriers: manager),
              let writer = manager.settingsWriterStorage, !writer.gate.isHeld else { throw Denied() }
        return try live(manager, request.service, .mutation(request), launch: registration.pickerLaunch)
    }

    /// Resolve the staged slot under this writer's token, before the
    /// route barrier closes pairing admission. Revalidate it at claim.
    @MainActor static func settlement(writer: SettingsWriter, intent: PickerIntent, proof: Proof) throws -> Self {
        guard let manager = writer.host as? ConversationManager, manager.settingsWriterStorage === writer,
              writer.gate.isHeld, let source = manager.phoneLink else { throw Denied() }
        // Settlement owns a new writer window and has no live callback.
        return try live(manager, source, .settlement(intent, proof),
                        launch: .picker(production: source.isProduction, main: AssistantProfile.isDefault))
    }

    var service: PickerService {
        PickerService(current: { try? self.checked().scope }, authorized: { scope, authority in
            scope == admitted.scope && valid(authority)
        }, pairingValid: { valid($0) }, isFinal: { isFinal($0) })
    }

    /// After a "no": whether asking again could still give a yes. A phone is
    /// revoked when the pairing files say so, not when they cannot be read.
    func isFinal(_ code: PickerService.Code) -> Bool {
        if code == .revoked, !isolated { return admitted.authority.validity() == .revoked }
        do {
            _ = try checked()
            return false
        } catch is PhoneRequestValidity.Revoked {
            // The request says this while a file is only in use too.
            return access.phoneContext?.validity.isDenied ?? true
        } catch { return (error as? Denied)?.busy != true }
    }

    private func checked() throws -> Evidence {
        try access.stillValid()
        return try resolver.withEvidence { current in
            guard current == admitted else { throw Denied() }
            return current
        }
    }

    private func valid(_ authority: UpgradeAuthority) -> Bool {
        authority == admitted.authority && (try? checked()) != nil
    }

    /// The writer must already hold publication, then its store lock.
    /// Use for staging AND the final decision through durable effects. No
    /// waiting for another actor or reacquiring the settings lock in body.
    @MainActor func withHandoff<T>(_ intent: PickerIntent, _ body: () throws -> T) throws -> T {
        try handoff(intent, writer: nil, barrier: false, body)
    }

    @MainActor func withHandoff<T>(_ write: PhonePickerWrite, barrier: Bool, _ body: () throws -> T) throws -> T {
        guard write.owner.proof == proof, write.owner.registration === registration,
              write.owner.original?.context.validity === original?.context.validity,
              isolated || original == nil || registration?.permits(write, underBarrier: barrier) == true
        else { throw Denied() }
        let result = try handoff(write.reservation.intent, writer: write, barrier: barrier, body)
        if !isolated, !barrier, let decision = result as? SettingsWriter.SectionOutcome,
           case .needsBarrier = decision {
            registration?.expectBarrier(for: write)
        }
        return result
    }

    @MainActor private func handoff<T>(_ intent: PickerIntent, writer: PhonePickerWrite?, barrier: Bool,
                                       _ body: () throws -> T) throws -> T {
        guard sameSource(barrier), let proof, intent.phone == nil || intent.phone?.proof == proof,
              intent.authority == admitted.authority, let op = intent.operation,
              admitted.scope.matches(op), try Proof(intent, binding: admitted.binding) == proof
        else { throw Denied() }
        if writer == nil {
            guard original == nil || isolated else { throw Denied() }
            try access.stillValid()
        }
        // The manager's own route barrier withdraws its directory activity
        // signal. Only this synchronous handoff can use the equivalent
        // live manager checks above. No service receives this resolver.
        let view: PhonePickerAuthority
        if barrier, let process {
            view = .init(main: resolver.main, extra: resolver.extra, configuration: resolver.configuration,
                         assistant: resolver.assistant, device: resolver.device, wipe: resolver.wipe,
                         generation: resolver.generation, owner: { try process.check(underBarrier: true) },
                         localStore: resolver.localStore)
        } else { view = resolver }
        return try view.withEvidence { current in
            guard current == admitted else { throw Denied() }
            // The retained permission was checked before acquiring the
            // readers. Under them the exact binding is pinned by current.
            // Rechecking the permission would reopen those same files.
            guard sameSource(barrier) else { throw Denied() }
            try Task.checkCancellation()
            return try body()
        }
    }

    enum Input {
        case discovery(ControlMessage, PhoneRequestContext)
        case mutation(PhoneOperationRequest)
        case settlement(PickerIntent, Proof)
    }

    @MainActor private static func make(source: PhoneLinkService, input: Input,
                                        main: PhoneMainMembership, extra: PhoneExtraMembership?,
                                        config: URL, generation: String?,
                                        process: ProcessOwner? = nil,
                                        attached: @escaping @MainActor @Sendable (Bool) -> Bool,
                                        owner: @escaping @Sendable () throws -> Void,
                                        localStore: @escaping @Sendable (LinkPublicKey) throws -> String) throws -> Self {
        guard let hex = source.assistantPublicKeyHex, source.hasReceipts,
              source.dataDirectory.path.utf8.elementsEqual((extra?.root ?? main.root).path.utf8) else { throw Denied() }
        let assistant = try LinkPublicKey(hex: hex)
        let context: PhoneRequestContext?
        let registration: PhonePickerRegistration?
        let signer: String
        switch input {
        case .discovery(let inquiry, let caller):
            guard let id = inquiry.requestID, id.utf8.elementsEqual(caller.requestID.utf8),
                  AssistantDiscovery.wantsPicker(inquiry) || (try? PickerHostQuery(request: inquiry)) != nil
            else { throw Denied() }
            context = caller
            registration = nil
            signer = caller.device.hex
        case .mutation(let request):
            guard request.service === source, request.assistant == assistant, case .pick = request.operation.action,
                  let active = source.pickerIdentity(request),
                  request.item.number > 0, request.item.device == request.context.device.hex,
                  request.item.generation == request.context.wipeGeneration else { throw Denied() }
            context = request.context
            registration = active
            signer = request.context.device.hex
        case .settlement(let intent, _):
            guard case .phone(let device, _, _, _, _, _) = intent.authority else { throw Denied() }
            context = nil
            registration = nil
            signer = device
        }
        if let context {
            guard !context.requestID.isEmpty, context.validity.isValid else { throw Denied() }
        }
        let snapshot = source.snapshot()
        guard snapshot.started, snapshot.phase == .ready, snapshot.pause == nil,
              let device = snapshot.devices.first(where: { $0.key.hex == signer }),
              process?.extra == nil || device.wipeAcknowledged == snapshot.wipeGeneration else { throw Denied() }
        let resolver = PhonePickerAuthority(main: main, extra: extra, configuration: config, assistant: assistant,
            device: device, wipe: snapshot.wipeGeneration, generation: generation, owner: owner, localStore: localStore)
        let admitted = try resolver.withEvidence(capturing: true) { $0 }
        let scope = admitted.scope
        if let extra = process?.extra {
            guard scope.computer == extra.computer, scope.target.key == extra.pin.assistant,
                  admitted.stamps.first == extra.pin.settings,
                  scope.target.generation == extra.pin.generation, scope.target.id == extra.pin.profile,
                  !scope.target.isMain else { throw Denied() }
        }
        let authority = admitted.authority
        let access: PickerService.Access
        if let context {
            access = try .phone(scope: scope, authority: authority, context: context)
        } else {
            access = .init(scope: scope, authority: authority)
        }
        let proof: Proof?
        switch input {
        case .discovery(let inquiry, _):
            if inquiry.has("host_query") {
                let query = try PickerHostQuery(request: inquiry)
                guard query.context.computer == scope.computer, query.context.target == scope.target else { throw Denied() }
            }
            proof = nil
        case .mutation(let request):
            guard request.association == device.association, scope.matches(request.operation) else { throw Denied() }
            proof = try Proof(PickerIntent(request.operation, authority: authority), binding: admitted.binding)
        case .settlement(let intent, let saved):
            guard intent.authority == authority, let op = intent.operation else { throw Denied() }
            guard scope.matches(op), try Proof(intent, binding: admitted.binding) == saved else { throw Outdated() }
            proof = saved
        }
        let original: PhoneOperationRequest?
        if case .mutation(let request) = input { original = request } else { original = nil }
        let epoch = snapshot.epoch
        let wipe = snapshot.wipeGeneration
        return Self(access: access, proof: proof, resolver: resolver, admitted: admitted,
                    sameSource: { [weak source] barrier in
            guard attached(barrier), let source, source.hasReceipts, source.assistantPublicKeyHex == hex
            else { return false }
            if let original {
                guard let registration else { return false }
                return source.pickerIdentity(original, barrier: barrier) === registration
            }
            return true
        }, process: process, sameSession: { [weak source] in
            guard let state = source?.snapshot(), state.epoch == epoch, state.phase == .ready,
                  state.started, state.pause == nil, state.wipeGeneration == wipe else { return false }
            return state.devices.contains {
                $0.key == device.key && $0.pairingGeneration == device.pairingGeneration &&
                $0.pairedAt == device.pairedAt && $0.association == device.association &&
                $0.wipeAcknowledged == device.wipeAcknowledged
            }
        }, original: original, registration: registration)
    }

    @MainActor private static func live(_ manager: ConversationManager, _ source: PhoneLinkService,
                                        _ input: Input, launch: PhoneOperationActivation.Launch,
                                        inquiry: PhoneInquiry? = nil) throws -> Self {
        guard manager.phoneLink === source, (manager.channels[.phone] as? PhoneLinkService) === source,
              manager.isPolling, manager.phoneIntakeIsOpen, manager.phonePairingIsAdmitted,
              !manager.enrollmentPending, !manager.ordinaryUpgradeRunning, !manager.upgradeWorkerClosing,
              manager.upgradeParkedFor == nil, !HostExitPlan.closing, !Task.isCancelled,
              SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite,
              PhoneExperiment.isEnabled(), source.dataDirectory.path == StoragePaths.dataRoot.path,
              StoragePaths.configRoot == AssistantProfile.selectedConfigRoot(),
              StoragePaths.dataRoot == AssistantProfile.selectedDataRoot() else { throw Denied() }
        let writer = manager.settingsWriterStorage
        switch input {
        case .discovery:
            guard source.upgradeRequestsBusy, inquiry?.lifetime.isValid == true else { throw Denied() }
        case .mutation, .settlement:
            guard let writer, writer.host === manager, writer.gate.admissionClosedReason == nil else { throw Denied() }
            if case .mutation = input, !source.upgradeRequestsBusy { throw Denied() }
        }
        let extra: PhoneExtraMembership?
        let extraPicker: PhoneExtraPicker?
        let lab = source.pickerLabOwner(manager)
        let installed: Data?
        if AssistantProfile.isDefault {
            guard manager.ownsUpgradeWork, manager.upgradeOwner?.verifiesOwner(nonblocking: true) == true
            else { throw Denied() }
            let identity: LinkPublicKey
            if lab {
                installed = nil
                if case .discovery = input { throw Denied() }
                guard manager.phonePickerRuntimeReady, LiveEnrollment.owns(manager) else { throw Denied() }
                identity = try source.discoveryIdentity(for: manager)
                try PhoneOperationActivation.checkLaunch(LiveEnrollment.registeredImage)
            } else if case .discovery(_, let context) = input, let inquiry {
                identity = try source.pickerReadIdentity(for: manager, inquiry: inquiry, context: context)
                installed = try PhoneOperationActivation.pickerInstallation(validate: false)
            } else {
                identity = try source.mainPickerIdentity(for: manager)
                guard manager.phonePickerRuntimeReady else { throw Denied() }
                try launch.check(LiveEnrollment.registeredImage)
                let settling: Bool
                if case .settlement = input { settling = true } else { settling = false }
                installed = try PhoneOperationActivation.pickerInstallation(validate: settling)
            }
            guard identity.hex == source.assistantPublicKeyHex else { throw Denied() }
            extra = nil
            extraPicker = nil
        } else {
            installed = nil
            guard !lab, let writer, case .standard = launch else { throw Denied() }
            let identity = try source.extraPickerIdentity(for: manager)
            let candidate: PhoneExtraPicker.Pin?
            let settling: Bool
            switch input {
            case .discovery:
                candidate = inquiry?.extra
                settling = false
            case .mutation(let request):
                candidate = source.registeredPicker(request, carriers: manager)?.extra
                settling = false
            case .settlement:
                candidate = PhoneExtraPicker.Pin(manager, writer: writer, assistant: identity)
                settling = true
            }
            guard let pin = candidate, pin.assistant == identity, pin.attached(manager, writer: writer)
            else { throw Denied() }
            extraPicker = try PhoneExtraPicker(pin, settling: settling)
            let local = try source.enrollmentExtra(name: AssistantName.defaultName, defaults: [])
            guard local.configuration.production, local.source.profile == AssistantProfile.selectedName,
                  local.source.config == StoragePaths.configRoot, ProviderAccounts.distinctFromMain(StoragePaths.configRoot)
            else { throw Denied() }
            extra = local.source
        }
        let process = try ProcessOwner(manager, input: input, extra: extraPicker)
        let config = StoragePaths.configRoot
        let monitor = manager.upgradeMonitorTask
        let registration = extraPicker == nil ? LiveEnrollment.registration : nil
        let image = extraPicker == nil ? LiveEnrollment.registeredImage : nil
        return try make(source: source, input: input, main: .live, extra: extra, config: config,
                        generation: MemberEntry.generation, process: process,
                        attached: { [weak manager, weak source, weak writer] barrier in
            guard let manager, let source, let writer, manager.settingsWriterStorage === writer,
                  writer.host === manager, writer.gate.isHeld, writer.gate.admissionClosedReason == nil else { return false }
            if lab {
                guard source.pickerLabOwner(manager), LiveEnrollment.registration === registration,
                      LiveEnrollment.owns(manager), manager.phonePickerRuntimeReady,
                      (try? PhoneOperationActivation.checkLaunch(LiveEnrollment.registeredImage)) != nil
                else { return false }
            } else if let extraPicker {
                guard extraPicker.pin.attached(manager, writer: writer),
                      (try? extraPicker.check()) != nil, (try? launch.check(extraPicker.pin.image)) != nil
                else { return false }
            } else if let installed {
                guard LiveEnrollment.registration === registration, LiveEnrollment.registeredImage == image,
                      manager.phonePickerRuntimeReady, (try? source.mainPickerIdentity(for: manager)) != nil,
                      (try? launch.check(image)) != nil,
                      (try? PhoneOperationActivation.pickerInstallation(validate: false)) == installed
                else { return false }
            }
            if barrier {
                guard manager.browserSettingsMutation, manager.isRestoringMind, !manager.admissionPaused,
                      !manager.isTurnActive, !manager.mindHistorySwapInProgress, manager.memoryReplacementLock == nil
                else { return false }
            } else if !manager.phonePairingIsAdmitted { return false }
            return manager.phoneLink === source && (manager.channels[.phone] as? PhoneLinkService) === source
                && manager.phoneIntakeIsOpen && !manager.enrollmentPending
                && manager.isPolling && !manager.ordinaryUpgradeRunning && manager.upgradeParkedFor == nil
                && !manager.upgradeWorkerClosing && !HostExitPlan.closing && !HostQuit.shared.sealed
                && manager.upgradeMonitorTask == monitor && monitor?.isCancelled != true
                && manager.mainIdentityRequest == nil && !manager.upgradeStarting && manager.upgradeCoordinatorTask == nil
        }, owner: {
            // The registration lifetime is memory-only. Full Link checks
            // must happen outside the resolver's membership readers.
            try inquiry?.lifetime.check()
            guard launch.current else { throw Denied() }
            try process.check()
        }) { assistant in
            // Read only the selected physical store. The running switch
            // was initialized before entering the writer.
            let local = try PhonePhysicalStore.readOwn(.stored(in: config))
            guard local.key?.publicKey == assistant, PhoneAppSwitch.forced(ProcessInfo.processInfo.environment) != false,
                  local.enabled == nil || PhoneAppSwitch.parse(local.enabled) == true else { throw Denied() }
            return local.stamp
        }
    }

    /// Validate process ownership on capture. Under writer locks probe the
    /// same held files without taking the member or instance mutex again.
    private struct ProcessOwner: Sendable {
        let extra: PhoneExtraPicker?
        let profile: String
        let activity: DirectoryActivity
        let instance: String
        let holder: Data
        let settingsLock: HostDir.FileIdentity
        let member: (lock: URL, lease: String, sidecar: URL, data: Data)?
        let roots: [URL: String]
        let roster: String?

        // A roster edit during a lookup can leave the main generation
        // unchanged. Pin the file the resolver reads, including solo.
        private static func rosterStamp() throws -> String {
            let paths = AssistantRegistry.Paths.live
            let url: URL
            switch AssistantRegistry.presence(paths) {
            case .absent: url = paths.firstAssistant
            case .present: url = paths.registry
            case .unreadable: throw Denied()
            }
            guard let info = try PhonePrivateFile.info(url) else { throw Denied() }
            return PhonePublicIdentity.fileStamp(info)
        }

        @MainActor init(_ manager: ConversationManager, input: Input, extra: PhoneExtraPicker?) throws {
            self.extra = extra
            if case .discovery(let message, _) = input, message.has("host_query") {
                guard PhonePickerHosts.exact(message) != nil else { throw Denied() }
                // Extras pin their roster at intake, before this capture.
                roster = extra == nil ? try Self.rosterStamp() : nil
            } else { roster = nil }
            profile = AssistantProfile.selectedName
            activity = manager.directoryActivity
            guard InstanceLease.verifiedLocalOwner, UpgradeIntentStore.live.sameDataRoot,
                  let lock = try PhonePrivateFile.info(StoragePaths.configRoot.appendingPathComponent("secrets.lock")),
                  let held = try PhoneEnrollmentOwners.held(InstanceLease.lockURL, alone: true),
                  let bytes = try PhonePrivateFile.read(InstanceLease.lockURL, limit: 128)
            else { throw Denied() }
            instance = held
            holder = bytes
            settingsLock = HostDir.FileIdentity(lock)
            if let current = MemberEntry.current {
                guard current.directory == MemberLeases.directory(profile: profile, generation: MemberEntry.generation),
                      current.verifiesCurrentProcess(), current.sidecar.role == "assistant", !current.sidecar.recovery,
                      ["daemon", "chat"].contains(current.sidecar.sessionKind),
                      let held = try PhoneEnrollmentOwners.held(current.lockURL, alone: true),
                      let data = try PhonePrivateFile.read(current.sidecarURL, limit: 65536),
                      try JSONDecoder().decode(MemberLease.Sidecar.self, from: data) == current.sidecar else { throw Denied() }
                member = (current.lockURL, held, current.sidecarURL, data)
            } else {
                guard AssistantProfile.isDefault, AssistantRegistry.presence() == .absent else { throw Denied() }
                member = nil
            }
            var pinned: [URL: String] = [:]
            for url in [StoragePaths.dataRoot, StoragePaths.configRoot, MachinePaths.defaultDataRoot(),
                        MachinePaths.defaultConfigRoot()] {
                let directory = try PhoneOperationStore.openRoot(url)
                pinned[url] = try withExtendedLifetime(directory) { try PhoneOperationStore.identity(directory.descriptor) }
            }
            roots = pinned
        }

        func check(underBarrier: Bool = false) throws {
            try extra?.check()
            if let roster, try Self.rosterStamp() != roster { throw Denied() }
            guard profile == AssistantProfile.selectedName, underBarrier || activity.admitted, SoloPublication.admitted,
                  SettingsCapture.current == nil, !SettingsSupersede.maintenanceWrite,
                  let lock = try PhonePrivateFile.info(StoragePaths.configRoot.appendingPathComponent("secrets.lock")),
                  HostDir.FileIdentity(lock) == settingsLock,
                  try PhoneEnrollmentOwners.held(InstanceLease.lockURL, alone: true) == instance,
                  try PhonePrivateFile.read(InstanceLease.lockURL, limit: 128) == holder else { throw Denied() }
            if let member {
                guard try PhoneEnrollmentOwners.held(member.lock, alone: true) == member.lease,
                      try PhonePrivateFile.read(member.sidecar, limit: 65536) == member.data else { throw Denied() }
            } else if AssistantRegistry.presence() != .absent { throw Denied() }
            for (url, stamp) in roots {
                guard try PhonePickerAuthority.directoryID(url) == stamp else { throw Denied() }
            }
        }
    }

    /// Scratch services substitute only process selection and physical
    /// settings. Use their real in-memory Link and committed membership.
    @MainActor static func fixture(source: PhoneLinkService, input: Input, main: PhoneMainMembership,
                                   extra: PhoneExtraMembership?, generation: String?,
                                   enabled: @escaping @Sendable () -> Bool = { true },
                                   owner: @escaping @Sendable () throws -> Void = {}) throws -> Self {
        guard adaCLIVersion.hasSuffix("-dev"), main.root.path != MachinePaths.defaultDataRoot().path,
              source.dataDirectory.path != StoragePaths.dataRoot.path, main.storeLock == nil, extra?.config == nil
        else { throw Denied() }
        return try make(source: source, input: input, main: main, extra: extra, config: source.dataDirectory,
                        generation: generation, attached: { _ in true }, owner: owner) { key in
            guard enabled() else { throw Denied() }
            return try (extra?.identity ?? main.identity).verified(key)
        }
    }
}
