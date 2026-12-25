import BrigliaLink
import Foundation

/// Capture only inside the service's authenticated callback. Keep the
/// original context through the await. In particular a state inquiry's
/// validity is unregistered when its handler returns. Never queue preparation
/// for later, or infer authority from a capability bit or a request key.
struct PhoneOperationActivation: Sendable {
    typealias Denied = PhonePrivateFile.Unknown
    typealias Store = PhoneOperationStore
    enum Phase: Sendable { case beforeIntent, intent, mutex, folder, index, confirmed, beforeReady, ready }

    let root: URL
    let configuration: URL
    let computer: LinkPublicKey
    let main: Bool
    let mayPrepare: Bool
    private let context: PhoneRequestContext
    private let admission: PhoneRequestValidity?
    private let local: URL
    private let delegated: Bool
    private let owner: @Sendable () throws -> Void
    private let replacement: String
    private let localReplacement: String
    private let reset: String
    private(set) var checkpoint: @Sendable (Phase) throws -> Void

    struct Ticket: Sendable {
        let source: PhoneOperationActivation
        let seal: Data
        fileprivate let contents: Data

        func require(_ key: PhoneEnrollmentKey, _ context: PhoneRequestContext) throws {
            guard context.validity === source.context.validity, context == source.context,
                  key.computer == source.computer, key.contents == contents else { throw Denied() }
        }

        var directory: DirectoryEvidence { DirectoryEvidence(source: source, seal: seal) }
    }

    /// Proof of a particular ready installation, without an operation body
    /// or access to a mutable store. Reopen on the worker on both sides of
    /// the directory sample and before a grant is handed to the relay.
    struct DirectoryEvidence: Sendable {
        fileprivate let source: PhoneOperationActivation
        fileprivate let seal: Data
        fileprivate(set) var becameReady = false
        var computer: LinkPublicKey { source.computer }
        var root: URL { source.root }

        func matches(_ lifetime: PhoneRequestValidity, _ context: PhoneRequestContext) -> Bool {
            source.admission === lifetime && source.context.validity === context.validity && source.context == context
        }

        func reopened(_ pin: PhoneDiscovery.Directory) -> Bool {
            source.main && !source.mayPrepare && !becameReady && pin.matches(seal)
        }

        func check(directorySeal: Data? = nil) throws {
            _ = try source.verifiedReadySeal(expected: seal, directorySeal: directorySeal)
        }

        // The relay already verifies the delivery ticket and both owners.
        // Check the pinned seal there too, without flushing or reopening
        // the operation ledger on the event loop.
        func permitsHandoff() -> Bool {
            do {
                try source.check()
                let config = try Store.openRoot(source.configuration)
                guard try Store.read(Store.installation, in: config) == seal else { return false }
                return source.admission?.isValid == true
            } catch { return false }
        }
    }

    /// Only constructed for the registered main submission. A matching
    /// seal is a precondition for reopening, never a substitute for it.
    struct Enrollment: Sendable {
        let context: PhoneRequestContext
        let number: Int64
        let operation: AssistantOperation
        let launch: Launch
        let grant: UpgradeAuthority
        let seal: Data
        let installed: Data
        let roster: String
        let journal: String

        // Capture at Link intake, before dispatch can suspend. Read public
        // metadata only. The worker must authenticate the same journal,
        // registry, release and store independently under its normal guards.
        static func capture(_ operation: AssistantOperation, context: PhoneRequestContext, number: Int64,
                            computer: LinkPublicKey, session: PhoneEnrollmentSession) throws -> Self {
            let main = PhoneMainMembership.live
            let epoch = PhoneGrantEpoch.read()
            let seal = try PhoneOperationActivation.pickerSeal()
            guard number > 0, epoch != PhoneLinkEpoch.unreadableMarker,
                  accepts(operation, context: context, computer: computer, association: session.device.association, seal: seal),
                  let registry = try PhonePrivateFile.info(AssistantRegistry.Paths.live.registry),
                  let record = try main.record(), record.epoch == (try PhonePrivateFile.epoch(main.root)),
                  matchesMembership(record, context: context, computer: computer) else { throw Denied() }
            let grant = UpgradeAuthority.phone(session.device, link: computer.hex, epoch: record.epoch,
                                               wipe: context.wipeGeneration, switchEpoch: epoch)
            return try Self(context: context, number: number, operation: operation, launch: session.launch,
                            grant: grant, seal: seal, installed: Caller.installation(validate: false),
                            roster: PhonePublicIdentity.fileStamp(registry), journal: record.identity)
        }

        static func matchesMembership(_ record: PhoneMainMembership.Record, context: PhoneRequestContext,
                                      computer: LinkPublicKey) -> Bool {
            UUID(uuidString: record.identity)?.uuidString == record.identity && record.computer == computer.hex &&
                record.active[context.device.hex] == context.pairingGeneration &&
                record.exits["\(context.device.hex).\(context.pairingGeneration)"] == nil
        }

        static func accepts(_ operation: AssistantOperation, context: PhoneRequestContext,
                            computer: LinkPublicKey, association: LinkAssociation?, seal: Data) -> Bool {
            guard case .enroll(let device) = operation.action, association == nil,
                  operation.computer == computer, !operation.target.isMain,
                  context.device != computer, context.device != device, context.device != operation.target.key,
                  context.pairingGeneration > 0, context.wipeGeneration >= 0, !context.requestID.isEmpty,
                  context.validity.isValid else { return false }
            return Store.isReady(seal)
        }

        // Already inside the owner's worker checks. Read the committed
        // public pairing without reentering membership or settings readers.
        func check(_ root: URL, pin: PhoneDirectoryRead.Pin) throws {
            let data = try Store.openRoot(root)
            let epoch = PhoneGrantEpoch.read()
            guard epoch != PhoneLinkEpoch.unreadableMarker, try PhoneOperationActivation.pickerSeal() == seal,
                  let record = try PhoneMainMembership.live.record(), record.identity == journal,
                  record.stamp == pin.stamp, record.epoch == pin.epoch,
                  Self.matchesMembership(record, context: context, computer: operation.computer),
                  let bytes = try Store.read(LinkFile.pairings.rawValue, in: data, maximum: PhonePrivateFile.limit)
            else { throw Denied() }
            try checkPairing(bytes, reset: pin.epoch, switchEpoch: epoch)
            try Self.started(context, number: number, in: data)
        }

        /// The link's own durable record that this numbered item was handed
        /// over in this pairing and has no outcome yet.
        static func started(_ context: PhoneRequestContext, number: Int64, in root: HostDir) throws {
            typealias File = PhonePrivateFile
            guard let bytes = try Store.read(LinkFile.receipts.rawValue, in: root, maximum: File.limit),
                  let devices = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: File.limit).member("devices")?.arrayValue
            else { throw Denied() }
            let matches = devices.filter { $0.member("key") == .string(context.device.hex) }
            guard matches.count == 1, let ledger = matches.first,
                  ledger.member("pairing") == .integer(context.pairingGeneration),
                  ledger.member("gen") == .integer(context.wipeGeneration),
                  let receipts = ledger.member("receipts")?.arrayValue else { throw Denied() }
            let items = receipts.filter { $0.member("n") == .integer(number) }
            guard items.count == 1, let item = items.first, item.members?.count == 4,
                  item.member("state") == .string("started"), item.member("carrier") == .bool(false),
                  let id = item.member("mid")?.stringValue, LinkText.same(id, context.requestID) else { throw Denied() }
        }

        func checkPairing(_ bytes: Data, reset: String, switchEpoch: String?) throws {
            let stored = try AssistantLink.storedPairings(Array(bytes))
            guard let phone = stored.devices.first(where: { $0.key == context.device }),
                  stored.wipe == context.wipeGeneration, phone.wipeAcknowledged == stored.wipe,
                  phone.pairingGeneration == context.pairingGeneration,
                  grant == .phone(phone, link: operation.computer.hex, epoch: reset,
                                  wipe: stored.wipe, switchEpoch: switchEpoch) else { throw Denied() }
        }
    }

    /// The main link's in-memory public key is independent of every wire
    /// field. On extras use the main owner's projection, even for an old
    /// standalone pairing. Never ask an extra to read main's private keys.
    private struct Caller: @unchecked Sendable {
        let context: PhoneRequestContext
        let assistant: LinkPublicKey
        let directory: URL
        let profile: String
        let generation: String?
        weak var lease: InstanceLease?
        weak var activity: DirectoryActivity?
        weak var member: MemberLease?
        let memberID: String?
        let admission: PhoneRequestValidity?
        let image: HostDir.FileIdentity?
        let launch: Launch
        let enrollment: Enrollment?
        let extra: PhoneExtraPicker?
        let mutation: PhonePickerOwner?
        var main: Bool { profile == AssistantProfile.defaultName }

        @MainActor init(_ manager: ConversationManager, source: PhoneLinkService,
                        context: PhoneRequestContext, active: PhoneDiscovery.Admission? = nil,
                        picker: PhonePickerDispatch? = nil, pickerRead: PhonePickerRead? = nil) throws {
            if let active {
                try active.check(manager)
                guard active.service === source, active.context == context,
                      active.context.validity === context.validity else { throw Denied() }
            } else if manager.enrollmentPending { throw Denied() }
            if let active, case .mainEnrollment(let pin) = active.purpose {
                guard source.isProduction, case .enrollment = active.origin,
                      picker == nil, pickerRead == nil else { throw Denied() }
                enrollment = pin
            } else { enrollment = nil }
            extra = pickerRead?.discovery.extraPicker ?? picker?.owner.extraPicker
            mutation = picker?.owner.extraPicker == nil ? nil : picker?.owner
            if let extra {
                guard active == nil, source.isProduction, !AssistantProfile.isDefault,
                      pickerRead?.directory == nil, picker?.read == nil, (pickerRead == nil) != (picker == nil),
                      let writer = manager.settingsWriterStorage, extra.pin.attached(manager, writer: writer),
                      try source.extraPickerIdentity(for: manager) == extra.pin.assistant else { throw Denied() }
                image = extra.pin.image
                if let pickerRead {
                    guard pickerRead.source === source, pickerRead.discovery.context.validity === context.validity,
                          pickerRead.discovery.context == context else { throw Denied() }
                    admission = pickerRead.discovery.inquiry.lifetime
                    launch = pickerRead.discovery.inquiry.pickerLaunch
                } else if let picker {
                    admission = picker.registration.lifetime
                    launch = picker.registration.pickerLaunch
                } else { throw Denied() }
            } else if let pickerRead, let read = pickerRead.directory {
                guard active == nil, picker == nil, source === pickerRead.source,
                      try read.owner.runningMain() === manager, read.context.validity === context.validity,
                      read.context == context, let registered = LiveEnrollment.registeredImage else { throw Denied() }
                admission = pickerRead.discovery.inquiry.lifetime
                image = registered
                launch = pickerRead.discovery.inquiry.pickerLaunch
            } else {
                admission = active?.lifetime ?? picker?.registration.lifetime
                image = active?.image ?? picker?.image
                if let enrollment {
                    launch = enrollment.launch
                } else if let active, case .inquiry(_, let inquiry) = active.origin {
                    switch active.purpose {
                    case .preparePicker, .mainDirectory: launch = inquiry.pickerLaunch
                    case .lab: launch = .standard
                    case .mainEnrollment: throw Denied()
                    }
                } else {
                    launch = picker?.registration.pickerLaunch ?? .standard
                }
            }
            guard manager.phoneLink === source, manager.isPolling, manager.phoneIntakeIsOpen,
                  manager.phonePairingIsAdmitted, !manager.ordinaryUpgradeRunning,
                  !manager.upgradeWorkerClosing, manager.upgradeParkedFor == nil, !HostExitPlan.closing,
                  source.upgradeRequestsBusy, source.hasReceipts, !Task.isCancelled,
                  let hex = source.assistantPublicKeyHex else { throw Denied() }
            self.context = context
            assistant = try LinkPublicKey(hex: hex)
            directory = source.dataDirectory
            profile = AssistantProfile.selectedName
            generation = MemberEntry.generation
            activity = manager.directoryActivity
            let current = MemberEntry.current
            member = current
            memberID = current?.uuid
            lease = manager.upgradeOwner
            if AssistantProfile.isDefault {
                // On main there is no delegated resolver in the snapshot.
                let snapshot = source.snapshot()
                guard manager.ownsUpgradeWork, lease != nil, snapshot.pause == nil,
                      snapshot.phase == .ready, snapshot.wipeGeneration == context.wipeGeneration,
                      snapshot.devices.contains(where: {
                          $0.key == context.device && $0.pairingGeneration == context.pairingGeneration && $0.association == nil
                      }) else { throw Denied() }
            } else {
                guard let extra, member === extra.pin.member, generation == extra.pin.generation,
                      assistant == extra.pin.assistant, lease == nil, case .standard = launch else { throw Denied() }
            }
        }

        func checkOwner() throws {
            if let admission {
                try admission.check()
                try PhoneOperationActivation.checkLaunch(image, purpose: launch)
            }
            guard profile == AssistantProfile.selectedName, activity?.admitted == true, !HostExitPlan.closing,
                  SoloPublication.admitted, UpgradeIntentStore.live.sameDataRoot,
                  MemberEntry.current === member, member?.uuid == memberID else { throw Denied() }
            if main {
                guard lease?.verifiesOwner(nonblocking: true) == true else { throw Denied() }
            } else {
                guard let extra, extra.pin.member === member, extra.pin.image == image,
                      AssistantProfile.isUsableExtraName(profile), generation == MemberEntry.generation,
                      InstanceLease.verifiedLocalOwner else { throw Denied() }
                try extra.check()
            }
            if let member {
                guard member.directory == MemberLeases.directory(profile: profile, generation: generation),
                      member.sidecar.role == "assistant", member.sidecar.profile == profile,
                      ["daemon", "chat"].contains(member.sidecar.sessionKind),
                      !member.sidecar.recovery, member.verifiesCurrentProcess() else { throw Denied() }
            }
            let presence = AssistantRegistry.presence()
            if enrollment != nil, presence != .present { throw Denied() }
            switch presence {
            case .absent:
                guard main, member == nil || AssistantProfile.experimentalEnabled else { throw Denied() }
                // A retired solo identity is positive evidence of a lost
                // registry. Never ask the directory to initialize it.
                let paths = AssistantRegistry.Paths.live
                if try PhonePrivateFile.info(paths.firstAssistant) != nil {
                    _ = try MachineDirectory.solo(paths, name: AssistantName.defaultName, initialize: false)
                }
            case .present:
                guard member != nil else { throw Denied() }
                let pathsLive = AssistantRegistry.Paths.live
                let directory = try Store.openRoot(pathsLive.root)
                let name = pathsLive.registry.lastPathComponent
                guard let before = try Store.info(name, in: directory) else { throw Denied() }
                try PhonePrivateFile.check(before)
                guard var doc = try AssistantRegistry.read(pathsLive),
                      let after = try Store.info(name, in: directory),
                      PhonePublicIdentity.fileStamp(before) == PhonePublicIdentity.fileStamp(after) else { throw Denied() }
                try PhonePrivateFile.check(after)
                if let enrollment {
                    guard PhonePublicIdentity.fileStamp(after) == enrollment.roster,
                          let revision = doc.directory, !revision.digest.isEmpty,
                          doc.lifecycle == nil || doc.lifecycle?.phase == .applied else { throw Denied() }
                }
                try MachineDirectory.assign(&doc)
                guard let row = doc.record(profile), row.state == "active", row.addingOp == nil,
                      row.removingOp == nil, main || row.generation == generation else { throw Denied() }
            case .unreadable: throw Denied()
            }
        }

        func resolve(association: LinkAssociation?, preparing: Bool = false, preparationGrant: UpgradeAuthority? = nil,
                     read: PhoneDirectoryRead? = nil,
                     directoryPin: PhoneDiscovery.Directory? = nil,
                     discovery: PhonePickerOwner.Discovery? = nil) async throws -> PhoneOperationActivation {
            try Task.checkCancellation()
            try context.validity.check()
            let root = MachinePaths.defaultDataRoot()
            let config = MachinePaths.defaultConfigRoot()
            let local = StoragePaths.dataRoot
            guard directory.path.utf8.elementsEqual(local.path.utf8),
                  root.path.utf8.elementsEqual(StoragePaths.resolveDataRoot().path.utf8),
                  config.path.utf8.elementsEqual(StoragePaths.resolveConfigRoot().path.utf8),
                  main || local.path.utf8.elementsEqual(AssistantProfile.extraDataRoot(profile).path.utf8)
            else { throw Denied() }
            _ = try Store.openRoot(root)
            let configuration = try Store.openRoot(config)
            _ = try Store.openRoot(local)
            try checkOwner()
            let pin = try read?.authenticate()
            if let directoryPin {
                guard main, !preparing, association == nil, preparationGrant == nil, discovery == nil,
                      admission != nil, image != nil, let pin,
                      directoryPin.matches(try PhoneOperationActivation.pickerSeal()),
                      directoryPin.grant.validity() == .valid else { throw Denied() }
            }
            if let enrollment {
                guard main, !preparing, association == nil, discovery == nil, preparationGrant == nil,
                      image != nil, member != nil, let pin, pin.journal == enrollment.journal else { throw Denied() }
                let physical = try PhonePhysicalStore.readOwn(PhoneMainMembership.live.identity)
                guard physical.stamp == pin.stamp, physical.key?.publicKey == assistant,
                      physical.enabled == nil || PhoneAppSwitch.parse(physical.enabled) == true else { throw Denied() }
                try enrollment.check(root, pin: pin)
            }
            let installed = try image.map { _ in try Self.installation(validate: true) }
            if let enrollment, installed != enrollment.installed { throw Denied() }
            if let extra {
                guard !main, !preparing, read == nil, preparationGrant == nil,
                      admission != nil, installed == extra.installation else { throw Denied() }
            }
            let provision = try preparing && PhoneOperationActivation.needsPreparation(in: configuration)
            if let read {
                guard main, read.computer == assistant,
                      try read.owner.prepare().computer == assistant else { throw Denied() }
            }
            // Startup owns the roster. A picker inquiry must never initialize
            // or publish it. Pin its current members before entering the store.
            let roster = try preparationGrant.map { grant in
                guard provision, main, pin != nil, installed != nil, grant.validity() == .valid
                else { throw Denied() }
                return try MachineDirectory().status()
            }
            let key: LinkPublicKey
            if let discovery {
                if read != nil {
                    guard main, association == nil, pin != nil, installed != nil,
                          admission === discovery.inquiry.lifetime else { throw Denied() }
                } else if let extra {
                    guard admission === discovery.inquiry.lifetime, discovery.inquiry.extra?.member === extra.pin.member,
                          discovery.association == association else { throw Denied() }
                } else if !main || admission != nil || image != nil { throw Denied() }
                guard !preparing, discovery.context == context, discovery.context.validity === context.validity,
                      discovery.inquiry.assistant == assistant
                else { throw Denied() }
                if discovery.message.has("host_query") {
                    guard (read != nil && main && generation == nil && association == nil) || extra != nil,
                          PhonePickerHosts(discovery.message, context: context, assistant: assistant,
                                           access: discovery.access) != nil else { throw Denied() }
                } else {
                    guard PhoneOperationActivation.optedIn(discovery.message, context),
                          AssistantDiscovery.wantsPicker(discovery.message),
                          !AssistantDiscovery.wantsDirectory(discovery.message) else { throw Denied() }
                }
                let scope = try discovery.resolve()
                guard PhoneOperationActivation.matchesPicker(scope, profile: profile, generation: generation,
                    assistant: assistant, device: context.device, original: discovery.inquiry.association, selected: association)
                else { throw Denied() }
                key = scope.computer
            } else if main {
                guard association == nil else { throw Denied() }
                key = assistant
            } else {
                guard let extra, let mutation,
                      extra.grant(context, association: association).accepts(mutation.access, context: context,
                          selected: mutation.association) else { throw Denied() }
                key = try mutation.resolveExtra().computer
            }
            if let extra, key != extra.computer { throw Denied() }
            return try PhoneOperationActivation(root: root, configuration: config, local: local, main: main,
                                                 mayPrepare: provision, computer: key, context: context,
                                                 admission: discovery?.inquiry.lifetime ?? admission,
                                                 delegated: association != nil) {
                try self.checkOwner()
                if let enrollment = self.enrollment {
                    guard let pin else { throw Denied() }
                    try enrollment.check(root, pin: pin)
                }
                if let extra = self.extra {
                    guard try Self.installation(validate: false) == installed,
                          try PhoneMainMembership.live.record()?.computer == extra.computer.hex else { throw Denied() }
                    if let mutation = self.mutation, try mutation.resolveExtra().computer != key { throw Denied() }
                }
                if let discovery {
                    // This owner compares the full original binding under
                    // publication, registry, replacement and membership readers.
                    guard try discovery.resolve().computer == key else { throw Denied() }
                    if read == nil && self.extra == nil { return }
                }
                if let installed, let pin {
                    guard try Self.installation(validate: false) == installed,
                          try PhoneMainMembership.live.identity.stamp() == pin.stamp,
                          try PhoneMainMembership.live.record()?.identity == pin.journal,
                          try PhonePrivateFile.epoch(root) == pin.epoch,
                          try DirectoryIdentity.replacement(root) == pin.replacement else { throw Denied() }
                    // Numbered writes already hold membership and the main
                    // store. Directory requests take their own readers.
                    if let directoryPin {
                        guard self.launch.currentDirectory, try read?.authenticate() == pin,
                              directoryPin.matches(try PhoneOperationActivation.pickerSeal())
                        else { throw Denied() }
                    } else if preparing {
                        guard try read?.authenticate() == pin,
                              !provision || [.available, .updateHost].contains(DirectoryObservations.creation())
                        else { throw Denied() }
                        if let preparationGrant {
                            // authenticate() just checked the physical store stamp.
                            // Reuse the pinned solo name instead of taking the
                            // settings mutex under the installation locks.
                            guard let roster, let first = roster.members.first, first.id == profile,
                                  try MachineDirectory(readName: { first.name }).status() == roster,
                                  preparationGrant.validity() == .valid
                            else { throw Denied() }
                        }
                    }
                    try admission?.check()
                }
                if !main {
                    let projection = PhoneMainMembership.live
                    guard var saved = try projection.record(), saved.computer == key.hex,
                          saved.epoch == (try PhonePrivateFile.epoch(root)),
                          try projection.belongs(saved) else { throw Denied() }
                    let live = try projection.committed(key)
                    try saved.reconcile(live, adding: false)
                    if let association {
                        guard association.computer == key, association.device == context.device,
                              association.target.key == assistant, association.target.id == profile,
                              association.target.generation == generation,
                              live.active[association.mainPhone] == association.mainPairing else { throw Denied() }
                    }
                }
            }
        }

        // A terminal installation may predate coordinated updates. Once
        // observed, even absence is pinned for the duration of this call.
        static func installation(validate: Bool) throws -> Data {
            let paths = UpgradeBarrier.Paths.live
            let folder = try UpgradeFiles.folder(paths.root, create: false)
            try Store.privateDirectory(folder)
            guard let data = try Store.read(paths.installed.lastPathComponent, in: folder) else { return Data() }
            guard !data.isEmpty else { throw Denied() }
            if validate {
                _ = try LinkJSON.parse(bytes: Array(data), maximumBytes: Store.limit)
                let saved = try UpgradeBarrier.decoder().decode(UpgradeBarrier.Installed.self, from: data)
                // As good as none, but pinned like any other: a record that
                // comes in its place during the call is noticed.
                if UpgradeBarrier.isOutdated(saved, paths) { return data }
                guard saved.sequence == ReleaseSequence.compiled, saved.sequence > 0, saved.version == adaCLIVersion,
                      saved.executable.utf8.elementsEqual(UpgradeService.executableURL.path.utf8),
                      UpgradeBarrier.validatedInstalled(paths) == saved else { throw Denied() }
            }
            return data
        }
    }

    // A skip only. The worker repeats this decision and withStore verifies
    // pristine state or the exact interrupted intent under installation locks.
    static func needsPreparation(in configuration: URL) throws -> Bool {
        try needsPreparation(in: Store.openRoot(configuration))
    }

    private static func needsPreparation(in configuration: HostDir) throws -> Bool {
        if case .prepare = try DirectoryStore(Store.read(Store.installation, in: configuration)) { return true }
        return false
    }

    enum DirectoryStore: Equatable {
        case prepare
        case installed(Data)

        init(_ record: Data?) throws {
            guard let record, try Store.decode(record).arrayValue?.first?.stringValue != "preparing"
            else { self = .prepare; return }
            self = .installed(record)
        }
    }

    static func directoryStore(in configuration: URL) throws -> DirectoryStore {
        try DirectoryStore(Store.read(Store.installation, in: Store.openRoot(configuration)))
    }

    // Pin the original record before the worker reopens the entire store.
    // Neither this read nor the field comparison authorizes a reservation.
    static func pickerSeal() throws -> Data {
        let config = try Store.openRoot(MachinePaths.defaultConfigRoot())
        guard let seal = try Store.read(Store.installation, in: config) else { throw Denied() }
        return seal
    }

    // The full release check runs once during resolve, or on independent
    // idle settlement. Compare its original bytes at the writer handoff.
    static func pickerInstallation(validate: Bool) throws -> Data {
        try Caller.installation(validate: validate)
    }

    /// Keep the original incarnation across waits. The numbered enrollment
    /// callback carries its own pin and cannot authorize discovery.
    enum Launch: Sendable {
        case standard
        case mainPicker(HostContext.State)
        case mainEnrollment(HostContext.State)

        static func enrollment(_ state: HostContext.State, hosted: Bool) -> Self {
            hosted ? .mainEnrollment(state) : .standard
        }

        // Capture a candidate only. A missing snapshot leaves the original
        // policy in force and cannot be filled in by a later runner.
        static func picker(
            production: Bool, main: Bool,
            snapshot: @autoclosure () -> (state: HostContext.State, hosted: Bool)? = HostContext.directoryLaunch
        ) -> Self {
            guard production, main, let (state, _) = snapshot() else { return .standard }
            return .mainPicker(state)
        }

        private static func sameLaunch(_ original: HostContext.State, _ state: HostContext.State) -> Bool {
            state.instanceID == original.instanceID && state.image == original.image &&
                state.hostValue == original.hostValue && state.parent == original.parent &&
                state.nonce == original.nonce && state.features == original.features &&
                state.headless == original.headless && state.supervised == original.supervised &&
                state.inherited == original.inherited && state.adopted == original.adopted &&
                state.maximum == original.maximum
        }

        func admits(_ state: HostContext.State, hosted: Bool,
                    runnerHost: (HostContext.State) -> Bool = HostPeer.liveRunnerHost) -> Bool {
            switch self {
            case .standard:
                return state.hostValue == nil
            case .mainPicker(let original), .mainEnrollment(let original):
                // Only the Mac app's runner depends on another process. Any
                // other launch runs the assistants itself, or not at all
                // under an older app, and the list says so.
                guard original.features.contains("runner_v1") else {
                    return (hosted || state.hostValue == nil) && Self.sameLaunch(original, state)
                }
                #if os(macOS)
                return hosted && state.features == original.features && runnerHost(original)
                #else
                return false
                #endif
            }
        }

        // A veto only, including after the writer or inquiry has closed.
        // Never reopen installation or intent files on the relay.
        var current: Bool {
            if case .standard = self { return true }
            guard let (state, hosted) = HostContext.directoryLaunch else { return false }
            return admits(state, hosted: hosted)
        }

        // Only the first assistant's own capture can opt into directory
        // reads. Require the exact launch it was taken from.
        func admitsDirectory(_ state: HostContext.State, hosted: Bool,
                             runnerHost: (HostContext.State) -> Bool = HostPeer.liveRunnerHost) -> Bool {
            guard case .mainPicker(let original) = self, Self.sameLaunch(original, state),
                  HostContext.isInstanceID(original.instanceID) else { return false }
            return admits(state, hosted: hosted, runnerHost: runnerHost)
        }

        var currentDirectory: Bool {
            guard let (state, hosted) = HostContext.directoryLaunch else { return false }
            return admitsDirectory(state, hosted: hosted)
        }

        func check(_ image: HostDir.FileIdentity?) throws {
            try PhoneOperationActivation.checkLaunch(image, purpose: self)
        }
    }

    static func checkLaunch(_ image: HostDir.FileIdentity?, purpose: Launch = .standard) throws {
        guard let image, image == AppChatSocketServer.enrollmentImage,
              image == FirstAddAdmission.executableIdentity, !SettingsSupersede.maintenanceWrite,
              let (launch, hosted) = HostContext.directoryLaunch,
              purpose.admits(launch, hosted: hosted)
        else { throw Denied() }
        try SoloPublication.checkEnrollment()
    }

    /// Main-only preparation before authenticated capability publication.
    /// No running manager, no authenticated caller or no opt-in means no I/O.
    @MainActor static func prepare(manager: ConversationManager, source: PhoneLinkService,
                                   inquiry: ControlMessage, context: PhoneRequestContext) async throws {
        _ = try await directory(manager: manager, source: source, inquiry: inquiry, context: context)
    }

    @MainActor static func directory(manager: ConversationManager, source: PhoneLinkService,
                                     inquiry: ControlMessage, context: PhoneRequestContext,
                                     preparing: Bool = true, original: ControlMessage? = nil) async throws -> DirectoryEvidence {
        guard AssistantProfile.isDefault, AssistantDiscovery.wantsDirectory(inquiry),
              let active = manager.phoneDiscovery.active, case .inquiry(_, let proof) = active.origin,
              proof.isCurrent(in: source, for: inquiry, context: context, carriers: manager) else { throw Denied() }
        let grant: UpgradeAuthority?
        var directoryPin: PhoneDiscovery.Directory?
        switch active.purpose {
        case .lab: grant = nil
        case .mainEnrollment: throw Denied()
        case .mainDirectory(let pin):
            guard source.isProduction, !preparing, let original,
                  PhoneDiscovery.validPreparationReply(original, for: inquiry, context: context) else { throw Denied() }
            grant = nil
            directoryPin = pin
        case .preparePicker(let current):
            guard preparing, let original,
                  PhoneDiscovery.validPreparationReply(original, for: inquiry, context: context) else { throw Denied() }
            grant = current
        }
        let caller = try Caller(manager, source: source, context: context, active: active)
        let activation = try await caller.resolve(association: nil, preparing: preparing,
                                                  preparationGrant: grant, read: active.read, directoryPin: directoryPin)
        try active.check(manager)
        let evidence: DirectoryEvidence
        if grant != nil { evidence = try await activation.preparePickerDirectory() }
        else if let directoryPin { evidence = try await activation.reopenDirectory(expectedSeal: directoryPin.seal) }
        else { evidence = try await activation.openDirectory() }
        try active.check(manager)
        if let directoryPin, !evidence.reopened(directoryPin) { throw Denied() }
        return evidence
    }

    // A successful open alone can be a reopen if another writer won since
    // resolve. Observe this call's ready rename on the worker, and report it
    // only after withStore has also verified the seal, index and owner.
    func preparePickerDirectory() async throws -> DirectoryEvidence {
        final class Transition: @unchecked Sendable {
            private let lock = NSLock()
            private var ready = false
            func record() { lock.withLock { ready = true } }
            var observed: Bool { lock.withLock { ready } }
        }
        let transition = Transition()
        var attempt = self
        attempt.checkpoint = { [checkpoint] phase in
            try checkpoint(phase)
            if phase == .ready { transition.record() }
        }
        let seal = try attempt.withStore(preparing: true) { _, seal in seal }
        return DirectoryEvidence(source: self, seal: seal, becameReady: transition.observed)
    }

    private func openDirectory() async throws -> DirectoryEvidence {
        if mayPrepare {
            return try withStore(preparing: true) { _, seal in DirectoryEvidence(source: self, seal: seal) }
        }
        return try DirectoryEvidence(source: self, seal: verifiedReadySeal())
    }

    func reopenDirectory(expectedSeal: Data) async throws -> DirectoryEvidence {
        func read() throws -> DirectoryEvidence {
            try DirectoryEvidence(source: self, seal: verifiedReadySeal(directorySeal: expectedSeal))
        }
        do { return try read() } catch is Store.Unfinished {
            // A request was interrupted while it was being saved. If the
            // store is in use just now, the link asks again in a moment.
            try withStore(preparing: false) { files, _ in try Store.finish(files) }
            return try read()
        }
    }

    static func optedIn(_ inquiry: ControlMessage, _ context: PhoneRequestContext) -> Bool {
        guard let id = inquiry.requestID, id.utf8.elementsEqual(context.requestID.utf8) else { return false }
        return AssistantDiscovery.wantsDirectory(inquiry) || AssistantDiscovery.wantsPicker(inquiry)
    }

    // Scope comparison only. The caller must independently resolve both
    // the selected process and the original inquiry's live membership.
    static func matchesPicker(_ scope: PickerService.Scope, profile: String, generation: String?,
                              assistant: LinkPublicKey, device: LinkPublicKey,
                              original: LinkAssociation?, selected: LinkAssociation?) -> Bool {
        guard scope.target.id == profile, scope.target.key == assistant,
              PhonePickerOwner.Discovery.matches(original, selected: selected, device: device, scope: scope)
        else { return false }
        if scope.target.isMain { return scope.computer == assistant }
        return scope.target.generation == generation && scope.computer != assistant
    }

    /// Only the registered callback can reopen this read. Never derive
    /// delegation from the absence of a local standalone pairing.
    @MainActor static func reopen(manager: ConversationManager, picker: PhonePickerRead) async throws {
        try picker.check()
        let discovery = picker.discovery
        let source = picker.source
        let context = discovery.context
        let caller = try Caller(manager, source: source, context: context, pickerRead: picker)
        let activation = try await caller.resolve(association: discovery.inquiry.association,
                                                  read: picker.directory, discovery: discovery)
        try picker.check()
        try await activation.reopen(expectedSeal: picker.seal)
        try picker.check()
        let after = try Caller(manager, source: source, context: context, pickerRead: picker)
        guard caller.lease === after.lease, caller.member === after.member, caller.memberID == after.memberID,
              caller.profile == after.profile, caller.generation == after.generation, caller.image == after.image,
              caller.assistant == after.assistant else { throw Denied() }
    }

    /// Numbered AI choices, on every profile, and enrollments can only
    /// reopen. The returned guard belongs to this one dispatch. Target,
    /// revision, owner journal and final publication authorization remain
    /// the handler's obligations. Changes to the assistants never come
    /// here: AssistantLifecycle keeps their journal.
    @MainActor static func reopen(manager: ConversationManager, request: PhoneOperationRequest) async throws -> PhoneOperationGuard {
        let operation = request.operation
        guard [.pick, .enroll].contains(operation.action.kind) else { throw Denied() }
        let active: PhoneDiscovery.Admission?
        if case .enroll = operation.action {
            guard let original = manager.phoneDiscovery.active, case .enrollment(_, let submission) = original.origin,
                  request.service.registeredEnrollment(request, carriers: manager) === submission else { throw Denied() }
            active = original
        } else { active = nil }
        let picker: PhonePickerDispatch?
        if case .pick = operation.action {
            picker = try PhonePickerDispatch.opening(manager, request)
        } else { picker = nil }
        let caller = try Caller(manager, source: request.service, context: request.context, active: active, picker: picker)
        guard request.assistant == caller.assistant, operation.routes(to: caller.assistant),
              request.item.device == request.context.device.hex, request.item.number > 0,
              request.item.generation == request.context.wipeGeneration else { throw Denied() }
        if !caller.main {
            guard case .pick = operation.action, operation.target.id == caller.profile,
                  operation.target.generation == caller.generation,
                  request.association == nil || request.association?.target == operation.target else { throw Denied() }
        } else if case .pick = operation.action, !operation.target.isMain { throw Denied() }
        let activation = try await caller.resolve(association: request.association, read: active?.read ?? picker?.read)
        try picker?.check(manager, request)
        try active?.check(manager)
        // The isolated manager exercise can observe the registered callback
        // and interrupt writes. It cannot supply a ticket or a receipt.
        let opened: ManagerEnrollmentLab.Opened?
        if adaCLIVersion.hasSuffix("-dev"), let active, case .lab = active.purpose, !request.service.isProduction,
           let lab = PhoneChannelSelftest.enrollmentLab,
           lab.manager === manager, lab.service === request.service, PhoneChannelSelftest.discoveryService === lab.service {
            guard let probe = lab.beforeOpen else { throw Denied() }
            opened = try probe(request, active)
        } else { opened = nil }
        let result = try await activation.reopen(operation)
        try picker?.check(manager, request)
        if let enrollment = caller.enrollment {
            guard let ticket = result.store.activation, ticket.seal == enrollment.seal,
                  ticket.contents.elementsEqual(enrollment.operation.json.encoded().utf8) else { throw Denied() }
        }
        let after = try Caller(manager, source: request.service, context: request.context, active: active, picker: picker)
        guard caller.lease === after.lease, caller.member === after.member, caller.memberID == after.memberID,
              caller.profile == after.profile, caller.generation == after.generation, caller.image == after.image,
              caller.assistant == after.assistant else { throw Denied() }
        if let opened, let active {
            guard let ticket = result.store.activation, ticket.directory.matches(active.lifetime, request.context)
            else { throw Denied() }
            var store = result.store
            store.checkpoint = try await opened(result)
            try active.check(manager)
            return PhoneOperationGuard(computer: result.computer, store: store)
        }
        return result
    }

    private init(root: URL, configuration: URL, local: URL, main: Bool, mayPrepare: Bool, computer: LinkPublicKey,
                 context: PhoneRequestContext, admission: PhoneRequestValidity? = nil,
                 delegated: Bool, checkpoint: @escaping @Sendable (Phase) throws -> Void = { _ in },
                 owner: @escaping @Sendable () throws -> Void) throws {
        self.root = root
        self.configuration = configuration
        self.local = local
        self.main = main
        self.mayPrepare = mayPrepare
        self.computer = computer
        self.context = context
        self.admission = admission
        self.delegated = delegated
        self.owner = owner
        self.checkpoint = checkpoint
        replacement = try DirectoryIdentity.replacement(root)
        localReplacement = try DirectoryIdentity.replacement(local)
        reset = try PhonePrivateFile.epoch(local)
    }

    func check() throws {
        try Task.checkCancellation()
        try admission?.check()
        guard SettingsCapture.current == nil, context.pairingGeneration > 0, context.wipeGeneration >= 0,
              context.device != computer, !context.requestID.isEmpty, context.validity.isValid else { throw Denied() }
        let data = try Store.openRoot(local)
        try owner()
        guard try DirectoryIdentity.replacement(root) == replacement,
              try DirectoryIdentity.replacement(local) == localReplacement,
              try PhonePrivateFile.epoch(local) == reset,
              let bytes = try Store.read(LinkFile.pairings.rawValue, in: data, maximum: PhonePrivateFile.limit)
        else { throw Denied() }
        if main {
            let committed = try MainMembership(computer: computer, pairings: Array(bytes))
            guard committed.wipe == context.wipeGeneration, committed.active[context.device] == context.pairingGeneration
            else { throw Denied() }
        } else {
            let stored = try AssistantLink.storedPairings(Array(bytes))
            guard stored.wipe == context.wipeGeneration else { throw Denied() }
            // storedPairings lists standalone devices only. Delegated calls
            // also require the original live Link permission on every use.
            if !delegated {
                guard stored.devices.contains(where: {
                    $0.key == context.device && $0.pairingGeneration == context.pairingGeneration
                }) else { throw Denied() }
            }
        }
        try context.validity.check()
        try admission?.check()
        try Task.checkCancellation()
    }

    // Nonisolated async entry keeps synchronous disk work off the actor and
    // preserves caller cancellation. No suspension while holding any lock.
    func prepare() async throws {
        try withStore(preparing: true) { _, _ in }
    }

    func reopen(expectedSeal: Data? = nil) async throws {
        _ = try verifiedReadySeal(expected: expectedSeal)
    }

    func reopen(_ operation: AssistantOperation) async throws -> PhoneOperationGuard {
        guard operation.computer == computer, main || operation.action.kind == .pick else { throw Denied() }
        if [.create, .edit, .delete].contains(operation.action.kind),
           root.path == MachinePaths.defaultDataRoot().path { throw Denied() }
        // Before the settings turn, on a worker, with nothing held.
        return try AssistantChanges.wait(seconds: 2) {
            try withStore(preparing: false) { _, seal in
                let ticket = Ticket(source: self, seal: seal, contents: Data(operation.json.encoded().utf8))
                return PhoneOperationGuard(computer: computer, store: Store(root: root, activation: ticket))
            }
        }
    }

    static func fixture(root: URL, configuration: URL, local: URL, computer: LinkPublicKey,
                        context: PhoneRequestContext, checkpoint: @escaping @Sendable (Phase) throws -> Void,
                        owner: @escaping @Sendable () throws -> Void) throws -> Self {
        guard adaCLIVersion.hasSuffix("-dev"), root.path != MachinePaths.defaultDataRoot().path,
              configuration.path != MachinePaths.defaultConfigRoot().path else { throw Denied() }
        return try Self(root: root, configuration: configuration, local: local, main: local == root, mayPrepare: true,
                        computer: computer, context: context, delegated: false, checkpoint: checkpoint, owner: owner)
    }
}
