#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

/// One checked socket request, or one independent idle apply. The selected
/// profile comes from the running owner in both cases. Neither a request
/// nor a persisted choice supplies the scope.
@MainActor
final class HostLocalPicker {
    typealias Operation = HostPickerOwner.Operation
    private typealias Denied = MachineDirectory.Failure

    nonisolated static func operation(_ type: String) -> Operation? {
        switch type {
        case "assistant_picker_read": return .read
        case "assistant_picker_hosts": return .list
        case "assistant_picker_choose": return .choose
        default: return nil
        }
    }

    /// Keep the registry and upgrade evidence stable through the writer's
    /// last look. Under publication only compare metadata, never open a
    /// directory reader, take a file lock or reload the settings store.
    struct Evidence: Sendable {
        let scope: PickerService.Scope
        let member: MemberLease
        let stamps: [URL: String]
        let settings: String
        var mirror: (url: URL, stamp: String)?
        var stillOwned: @Sendable () -> Bool = { true }

        static func stamp(_ url: URL) throws -> String {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return "" }
                throw Denied.unavailable
            }
            return PhonePublicIdentity.fileStamp(info)
        }

        static func read(_ owner: DirectoryObservations.Owner) throws -> Self {
            let paths = AssistantRegistry.Paths.live
            guard let member = MemberEntry.current, member.directory == MemberLeases.defaultDirectory(),
                  member.sidecar.sessionKind == "daemon", !member.sidecar.coordinator, !member.sidecar.recovery,
                  let file = try PhonePrivateFile.info(paths.registry) else { throw Denied.unavailable }
            let updates = UpgradeIntentStore.live.root.appendingPathComponent("upgrade")
            var stamps = [paths.registry: PhonePublicIdentity.fileStamp(file)]
            for url in [InstanceLease.lockURL, member.lockURL, member.sidecarURL, SoloPublication.path,
                        updates.appendingPathComponent("intents"), updates.appendingPathComponent("generation"),
                        UpgradeBarrier.Paths.live.barrier, ReplacementEpoch.url, PhoneLinkEpoch.url(StoragePaths.dataRoot)] {
                stamps[url] = try stamp(url)
            }
            stamps[HostFiles.intent] = try HostLocalCreation.checkedPickerIntent()
            let settings = try PhonePublicIdentity.stored(in: StoragePaths.configRoot).stamp()
            let source = try owner.prepare()
            let target = try source.creationPrimary()
            // Require an existing directory revision. A diagnostic projection
            // of a legacy or solo installation cannot admit a selection.
            guard let doc = try AssistantRegistry.read(paths) else { throw Denied.unavailable }
            let roster = try MachineDirectory.roster(doc)
            if try PhonePrivateFile.info(SettingsPendingStore.url) != nil {
                guard try PhonePrivateFile.info(SettingsPendingStore.lockURL) != nil else { throw Denied.unavailable }
            }
            // A choice that waits outlives the last other assistant.
            let pending = try SettingsPendingStore.read()
            guard roster.members.count > 1 || pending.slots["ai"]?.staged != nil,
                  roster.members.first?.generation == target.generation, target.isMain, target.key == source.computer,
                  pending.attempts.isEmpty else { throw Denied.unavailable }
            let result = Self(scope: .init(computer: source.computer, target: target),
                              member: member, stamps: stamps, settings: settings)
            guard result.current, result.sameSettings else { throw Denied.stale }
            return result
        }

        var current: Bool {
            MemberEntry.current === member && member.held && stillOwned() &&
                MemberEntry.generation == (scope.target.isMain ? nil : scope.target.generation) &&
                stamps.allSatisfy { (try? Self.stamp($0.key)) == $0.value }
        }

        var sameSettings: Bool {
            if let mirror, (try? Self.stamp(mirror.url)) != mirror.stamp { return false }
            return (try? Self.stamp(HostStoredState.settingsFile)) == settings
        }
    }

    private let manager: ConversationManager
    private let writer: SettingsWriter
    private let attachment: SettingsWriter.PickerAttachment
    private let usesInstalledPicker: Bool
    private let readEvidence: @Sendable () throws -> Evidence
    private let ownsManager: @MainActor (Bool) -> Bool
    private let launchCurrent: @Sendable () -> Bool
    private let monitor: Task<Void, Never>
    private let phone: PhoneLinkService?
    private let evidence: Evidence
    /// A waiting choice is taken under the keys it was made with.
    private var scope: PickerService.Scope
    private let image: HostDir.FileIdentity
    private let connected: @Sendable () -> Bool
    private let task: Int
    private var ticket: LiveRename.Admission.Ticket
    private var raised = false
    let launch: HostContext.State

    init(_ manager: ConversationManager, writer: SettingsWriter,
         connected: @escaping @Sendable () -> Bool) async throws {
        guard let task = SettingsCommitGate.currentTaskKey(), connected(),
              let (launch, hosted) = HostContext.directoryLaunch,
              let image = AppChatSocketServer.enrollmentImage, image == FirstAddAdmission.executableIdentity,
              let monitor = manager.upgradeMonitorTask, !monitor.isCancelled,
              manager.appFolder.path == StoragePaths.dataRoot.path, manager.phonePickerRuntimeReady,
              try LiveRename.writer(manager) === writer, writer.pickerService?.isolatedProfile == nil,
              !writer.gate.isHeld, writer.gate.queued == 0 else { throw Denied.unavailable }
        if AssistantProfile.isDefault {
            guard hosted, launch.features.contains("runner_v1"), HostPeer.liveRunnerHost(launch),
                  LiveEnrollment.registeredImage == image, let lease = manager.upgradeOwner, lease.label == "daemon"
            else { throw Denied.unavailable }
            let owner = try DirectoryObservations.Owner(manager)
            _ = try owner.runningMain()
            readEvidence = { try Evidence.read(owner) }
            ownsManager = { after in
                AssistantProfile.isDefault && manager.upgradeOwner === lease && lease.held &&
                    LiveEnrollment.registration === owner.registration && LiveEnrollment.owns(manager) &&
                    LiveEnrollment.registeredImage == image && (!after || (try? owner.runningMain()) === manager)
            }
            launchCurrent = { HostPeer.liveRunnerHost(launch) }
        } else {
            #if SWIFT_PACKAGE
            guard !hosted, writer.pickerService == nil, ExtrasWorker.ownsPicker(manager, image)
            else { throw Denied.unavailable }
            readEvidence = { try ExtrasWorker.pickerEvidence() }
            ownsManager = { after in
                ExtrasWorker.ownsPicker(manager, image) &&
                    (manager.directoryActivity.admitted || (!after && manager.browserSettingsMutation))
            }
            launchCurrent = { ExtrasWorker.pickerLaunch(launch) }
            #else
            throw Denied.unavailable
            #endif
        }
        self.manager = manager
        self.writer = writer
        self.monitor = monitor
        self.launch = launch
        self.image = image
        self.connected = connected
        self.task = task
        phone = manager.phoneLink
        attachment = writer.pickerAttachment
        usesInstalledPicker = writer.pickerService != nil
        ticket = writer.renameAdmission.ticket()
        let read = readEvidence
        evidence = try await PhoneEnrollmentSocket.io { () throws -> Result<Evidence, Denied> in
            // Every other failure stays unknown.
            do { return .success(try read()) } catch ExtrasRunner.Failure.busy { return .failure(.busy) }
        }.get()
        scope = evidence.scope
        guard ownsManager(true), live, evidence.sameSettings,
              !writer.gate.isHeld, writer.gate.queued == 0 else { throw Denied.unavailable }
    }

    private var live: Bool {
        guard ticket.current, connected(), !Task.isCancelled, manager.phonePickerRuntimeReady,
              ownsManager(false), manager.upgradeMonitorTask == monitor, !monitor.isCancelled,
              manager.settingsWriterStorage === writer, writer.host === manager, SettingsClient.inProcessWriter === writer,
              writer.pickerAttachment === attachment, writer.gate.admissionClosedReason == nil,
              FirstAddAdmission.executableIdentity == image,
              manager.phoneLink === phone, (manager.channels[.phone] as? PhoneLinkService) === phone,
              (manager.channels[.phone] == nil) == (phone == nil), !manager.phoneExitPending, !manager.enrollmentPending,
              manager.mainIdentityRequest == nil,
              manager.archiveRecoveryTask == nil, manager.stalledConfirmUpdateId == nil, manager.managedBotCreationTask == nil,
              !manager.admissionPaused, !manager.ordinaryUpgradeRunning, manager.upgradeParkedFor == nil,
              !manager.upgradeWorkerClosing, manager.isRestoringMind == manager.browserSettingsMutation,
              launchCurrent(), evidence.current else { return false }
        if let phone {
            if evidence.scope.target.isMain {
                if (try? phone.mainIdentity(for: manager)) != evidence.scope.computer { return false }
            } else {
                guard let key = evidence.scope.target.key, phone.assistantPublicKeyHex == key.hex else { return false }
            }
        }
        // The writer replaces its own settings on success. Disclosure after
        // release requires a fresh physical identity check on the write queue.
        return (raised && !writer.gate.isHeld) || evidence.sameSettings
    }

    // The writer awaits one preparation, barrier or lock child at a time.
    // HostPickerOwner checks the attachment there too. A task-local alone
    // would leak the fallback to other tasks, including later idle kicks.
    private struct Context: Sendable { weak var picker: HostLocalPicker? }
    @TaskLocal private static var context: Context?
    private var child: Int?

    static func submitting(to writer: SettingsWriter) -> HostLocalPicker? {
        guard let picker = context?.picker, picker.writer === writer,
              picker.task == SettingsCommitGate.currentTaskKey() else { return nil }
        return picker
    }

    func enterChild() { child = SettingsCommitGate.currentTaskKey() }
    func leaveChild() { child = nil }

    static func service(for writer: SettingsWriter) -> PickerService? {
        guard let picker = context?.picker, picker.writer === writer, !picker.usesInstalledPicker,
              let key = SettingsCommitGate.currentTaskKey(), key == picker.task || key == picker.child else { return nil }
        return picker.service
    }

    // Raising the route barrier withdraws directory activity and sets
    // browserSettingsMutation. Each invalidates rename admission once.
    static func raisedBarrier(_ manager: ConversationManager) {
        guard let picker = context?.picker, picker.manager === manager, let child = picker.child,
              child == SettingsCommitGate.currentTaskKey(),
              manager.browserSettingsMutation, manager.isRestoringMind else { return }
        let next = picker.writer.renameAdmission.ticket()
        if !picker.raised, next.generation == picker.ticket.generation &+ 2 {
            picker.ticket = next
            picker.raised = true
        }
    }

    static var listingForTesting: PickerService.Fetch?
    private lazy var service: PickerService = {
        let scope = self.scope
        var service = PickerService(current: { [weak self] in
            MainActor.assumeIsolated { self?.live == true ? scope : nil }
        }, authorized: { $0 == scope && $1 == .app }, pairingValid: { _ in false })
        #if SWIFT_PACKAGE
        if scope.target.key == nil { service.localExtra = try? LocalExtraPicker(scope: scope) }
        #endif
        if RuntimeSeams.isDev, ProcessInfo.processInfo.processName == Stage4Selftest.linkName {
            service.fetch = Self.listingForTesting ?? { _, _ in nil }
        }
        return service
    }()

    func handle(_ operation: Operation, _ input: Data) async -> Result<Data, HostPickerOwner.Failure> {
        let binding = HostPickerRead.Binding(installationID: SettingsDigest.of(StoragePaths.dataRoot.path),
                                             callerID: "app-chat-\(getuid())", scope: evidence.scope)
        let grant = HostPickerRead.Grant(binding: binding, features: [AssistantDiscovery.computer, AssistantDiscovery.picker])
        let endpoint = HostPickerOwner(writer: writer, captured: binding, currentGrant: { [weak self] in
            MainActor.assumeIsolated { self?.live == true ? grant : nil }
        }, fetch: writer.pickerService?.fetch ?? service.fetch)
        return await Self.$context.withValue(Context(picker: self)) {
            let result: Result<Data, HostPickerOwner.Failure>
            #if SWIFT_PACKAGE
            if evidence.scope.target.key == nil {
                do { result = .success(try await unkeyed(operation, input)) }
                catch let failure as HostPickerOwner.Failure { return .failure(failure) }
                catch { return .failure(.unavailable) }
            } else { result = await endpoint.handle(operation, input) }
            #else
            result = await endpoint.handle(operation, input)
            #endif
            guard case .success(let bytes) = result else { return result }
            guard live, ownsManager(true), !writer.gate.isHeld,
                  let store = try? KeychainHelper.strictSnapshot(),
                  PickerService.safe(String(decoding: bytes, as: UTF8.self), store: store)
            else { return .failure(.unavailable) }
            // The generic writer maps uncertain/partial outcomes to failed.
            // Never disclose that as a definitive refusal after submission.
            if operation == .choose, evidence.scope.target.key != nil {
                guard let json = try? LinkJSON.parse(bytes: Array(bytes), maximumBytes: operation.maximumBytes),
                      let answer = try? AssistantOperationResult(json: json), answer.code != .failed
                else { return .failure(.unavailable) }
            }
            return result
        }
    }

    #if SWIFT_PACKAGE
    private func unkeyed(_ operation: Operation, _ input: Data) async throws -> Data {
        guard let local = service.localExtra, live, writer.pickerService?.localExtra?.scope == local.scope,
              manager.admissionRefusal() == nil, manager.switchRefusal() == nil, manager.isDaemon
        else { throw Denied.unavailable }
        let access = appAccess()
        try service.check(access)
        switch operation {
        case .read:
            try local.read(input)
            return try Data(service.snapshot(access).json.encoded().utf8)
        case .list:
            let query = try local.list(input, store: await PhoneEnrollmentSocket.io { try KeychainHelper.strictSnapshot() })
            guard let reply = await service.hosts(query, access: access), reply.query == query,
                  reply.json.encoded().utf8.count <= 20_000 else { throw Denied.unavailable }
            return Data(reply.json.encoded().utf8)
        case .choose:
            let op = try local.choose(input, store: await PhoneEnrollmentSocket.io { try KeychainHelper.strictSnapshot() })
            try service.check(access)
            let reply = try await writer.applyPicker(op, access: access)
            guard reply.matches(op), reply.code != .failed else { throw Denied.unavailable }
            return Data(reply.json.encoded().utf8)
        }
    }
    #endif

    func delivery() -> @Sendable () -> Bool {
        let settings = try? Evidence.stamp(HostStoredState.settingsFile)
        let pending = try? Evidence.stamp(SettingsPendingStore.url)
        let delivery = attachment.delivery
        return { [readEvidence, ticket, launchCurrent, connected, image, evidence] in
            guard ticket.current, connected(), !delivery.stopped, !HostExitPlan.closing,
                  let fresh = try? readEvidence(), fresh.scope == evidence.scope,
                  fresh.member === evidence.member, fresh.stamps == evidence.stamps, fresh.settings == settings,
                  let pending, (try? Evidence.stamp(SettingsPendingStore.url)) == pending,
                  launchCurrent(), FirstAddAdmission.executableIdentity == image else { return false }
            return ticket.current && !delivery.stopped && connected()
        }
    }

    nonisolated static func matches(_ stage: SettingsPendingStore.Staged, in doc: SettingsPendingStore.Document,
                                    scope: PickerService.Scope) -> Bool {
        let change = stage.change
        guard change.validFormat, change.writes.isEmpty, change.deletes.isEmpty, change.storeDigest != nil,
              let intent = change.pickerIntent, intent.authority == .app, intent.phone == nil,
              let operation = intent.operation, doc.attempts.isEmpty,
              doc.picker?.id == change.id, doc.picker?.body == intent.body, doc.picker?.code == "pending",
              let records = doc.callerRequests?.filter({ $0.id == change.id }), records.count == 1,
              let record = records.first, record.phonePicker == nil, record.pickerAttempt == nil,
              record.state == "pending", record.ticket == stage.ticket, record.digest == intent.digest
        else { return false }
        #if SWIFT_PACKAGE
        if scope.target.key == nil {
            return operation.computer == scope.computer && operation.target == scope.target &&
                change.label == "AI selection" && change.reply == nil
        }
        #endif
        return scope.matches(operation)
    }

    /// Briglia runs without the app here: in a Terminal, as a service or
    /// under its own runner. Nobody can settle the app's choice then, for as
    /// long as this process lives.
    static var appGone: Bool {
        guard let (launch, _) = HostContext.directoryLaunch else { return false }
        #if SWIFT_PACKAGE
        if AssistantProfile.isExtra { return !ExtrasWorker.underApp }
        #endif
        return launch.hostValue == nil
    }

    func settle(_ stage: SettingsPendingStore.Staged, in doc: SettingsPendingStore.Document,
                apply: (PickerService.Access) async -> SettingsCommitResult?) async -> SettingsCommitResult? {
        guard !usesInstalledPicker, live, let intent = stage.change.pickerIntent, let op = intent.operation,
              Self.matches(stage, in: doc, scope: .init(computer: op.computer, target: op.target)) else { return nil }
        // The keys only serve the phones. They change when the first phone is
        // connected and when the phone link is reset. The generation says
        // whether it is still the assistant the choice was made for.
        guard op.target.id == evidence.scope.target.id, op.target.generation == evidence.scope.target.generation
        else { return SettingsWriter.drop(stage, intent, .stale) }
        scope = .init(computer: op.computer, target: op.target)
        return await Self.$context.withValue(Context(picker: self)) { await apply(appAccess()) }
    }

    private func appAccess() -> PickerService.Access {
        PickerService.Access(scope: scope, authority: .app) { [self] in
            guard MainActor.assumeIsolated({ self.live }) else { throw Denied.unavailable }
        }
    }
}
#endif
