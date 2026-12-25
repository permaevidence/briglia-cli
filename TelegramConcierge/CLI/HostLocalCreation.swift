#if os(macOS)
import BrigliaLink
import Darwin
import Foundation

/// Local assistant operations on the UID-checked chat connection. The ref is only
/// correlation. A reconnect gets fresh admission and the same journal scope.
enum HostLocalCreation {
    private enum Failure: String, Error {
        case invalid, unavailable, stale, busy, full
        case phoneReset = "phone_reset"
    }
    private typealias Object = [String: Any]

    /// Only this dispatcher can bind a checked socket prepare to the
    /// single-use request that the identity writer will revalidate.
    struct CheckedPrepare: Sendable {
        let request: MainIdentity.LocalCreation

        fileprivate init(_ evidence: Evidence, ref: String) {
            request = MainIdentity.LocalCreation(caller: evidence.caller, operationID: ref) { caller, id in
                guard case .local(let installation, let principal) = caller else { return false }
                return installation == evidence.installation && principal == evidence.principal && id == ref &&
                    evidence.ticket.current && evidence.live
            }
        }
    }

    private struct Submission {
        let body: Data
        let operation: AssistantOperation
        let basis: String
        let main: PickerSelection
    }

    private enum Request {
        case prepare
        case hosts(Data, PickerHostQuery)
        case create(Submission)
        case deletePrepare
        case change(HostLocalChange)
        case picker(HostPickerOwner.Operation, Data)

        var isDeletePrepare: Bool {
            if case .deletePrepare = self { return true }
            return false
        }

        var prepares: Bool {
            if case .prepare = self { return true }
            return isDeletePrepare
        }
    }

    private static func validRef(_ ref: String) -> Bool {
        (1...128).contains(ref.utf8.count) && ref.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private static func parse(_ line: Data, type: String, ref: String) throws -> Request {
        let shape: (limit: Int, fields: Int)
        switch type {
        case "assistant_create_prepare", "assistant_delete_prepare": shape = (512, 4)
        case "assistant_create_hosts": shape = (4_096, 5)
        case "assistant_create": shape = (12_288, 7)
        case "assistant_delete", "assistant_edit": shape = (6_144, 5)
        case "assistant_picker_read": shape = (2_048, 5)
        case "assistant_picker_hosts": shape = (4_096, 5)
        case "assistant_picker_choose": shape = (6_144, 5)
        default: throw Failure.invalid
        }
        guard line.count <= shape.limit,
              let json = try? LinkJSON.parse(bytes: Array(line), maximumBytes: shape.limit),
              json.members?.count == shape.fields, json.member("type") == .string(type),
              json.member("ref") == .string(ref), let id = json.member("instance_id")?.stringValue,
              HostContext.isInstanceID(id), let image = json.member("image")?.integerValue,
              (1..<1_000_000).contains(image) else { throw Failure.invalid }
        guard id == HostContext.instanceID, image == Int64(HostContext.image) else { throw Failure.stale }
        if type == "assistant_create_prepare" { return .prepare }
        if type == "assistant_delete_prepare" { return .deletePrepare }
        func bytes(_ field: String, limit: Int) throws -> Data {
            guard let text = json.member(field)?.stringValue, let data = Data(base64Encoded: text),
                  !data.isEmpty, data.count <= limit, data.base64EncodedString() == text else { throw Failure.invalid }
            return data
        }
        if let operation = HostLocalPicker.operation(type) {
            return .picker(operation, try bytes(operation == .choose ? "operation" : "query",
                                                limit: operation.maximumBytes))
        }
        if type == "assistant_create_hosts" {
            let input = try bytes("query", limit: HostPickerListing.maximumBytes)
            guard input.allSatisfy({ $0 > 0x20 }),
                  let value = try? LinkJSON.parse(bytes: Array(input), maximumBytes: HostPickerListing.maximumBytes),
                  let query = try? PickerHostQuery(json: value) else { throw Failure.invalid }
            return .hosts(input, query)
        }
        let body = try bytes("operation", limit: HostAssistantCreation.maximumBytes)
        if type == "assistant_delete" || type == "assistant_edit" {
            guard let change = HostLocalChange(body, editing: type == "assistant_edit") else { throw Failure.invalid }
            return .change(change)
        }
        let main = try bytes("main", limit: 1_024)
        guard let operation = try? HostAssistantCreation.decode(body),
              let basis = json.member("basis")?.stringValue,
              basis.utf8.count == 64, LinkHex.decode(basis) != nil,
              main.allSatisfy({ $0 > 0x20 }),
              let value = try? LinkJSON.parse(bytes: Array(main), maximumBytes: 1_024),
              let selection = try? PickerSelection(json: value) else { throw Failure.invalid }
        return .create(Submission(body: body, operation: operation, basis: basis, main: selection))
    }

    @MainActor static func serve(_ line: Data, type: String, ref: String?, manager: ConversationManager?,
                                 client: ClientHandle, listener: AppChatSocketServer.AcceptToken) async {
        let connected: @Sendable () -> Bool = { !listener.stopped && !client.readEnded.stopped }
        let save = HostQuit.shared.beginSave()
        var work: UUID?
        defer {
            if let work { manager?.upgradeShutdown.finish(work) }
            HostQuit.shared.endSave(save)
        }
        var reply: Object = ["type": type + "_result"]
        var deliver = connected
        var submitted: (operation: AssistantOperation, binding: HostPickerRead.Binding)?
        do {
            guard let ref, validRef(ref) else { throw Failure.invalid }
            reply["ref"] = ref
            let request = try parse(line, type: type, ref: ref)
            guard save != 0, let manager, connected(), let (launch, hosted) = HostContext.directoryLaunch,
                  let writer = manager.settingsWriterStorage else { throw Failure.unavailable }
            await manager.dropPhoneLinkWithoutKey()
            #if SWIFT_PACKAGE
            if AssistantProfile.isExtra {
                guard case .picker(let operation, let input) = request else { throw Failure.unavailable }
                guard manager.settingsApplyTask == nil, !writer.gate.isHeld, writer.gate.queued == 0
                else { throw Failure.busy }
                work = manager.upgradeShutdown.begin()
                let picker = try await HostLocalPicker(manager, writer: writer, connected: connected)
                guard manager.settingsApplyTask == nil else { throw Failure.busy }
                try await sendPicker(picker, launch, operation, input, type, ref, client)
                return
            }
            #endif
            guard hosted, launch.features.contains("runner_v1"), HostPeer.liveRunnerHost(launch),
                  manager.upgradeOwner?.label == "daemon", manager.appFolder.path == StoragePaths.dataRoot.path,
                  manager.appFolder.path == MachinePaths.defaultDataRoot().path,
                  let image = LiveEnrollment.registeredImage, image == AppChatSocketServer.enrollmentImage
            else { throw Failure.unavailable }
            let owner = try DirectoryObservations.Owner(manager)
            let attachment = writer.pickerAttachment
            let phone = manager.phoneLink
            let cached = try phone?.mainIdentity(for: manager)
            @MainActor func check() throws {
                guard connected(), !HostQuit.shared.sealed, !manager.upgradeShutdown.exiting,
                      try owner.runningMain() === manager, manager.phoneLink === phone,
                      try phone?.mainIdentity(for: manager) == cached, LiveEnrollment.registeredImage == image,
                      manager.settingsWriterStorage === writer, writer.pickerAttachment === attachment,
                      manager.upgradeMonitorTask?.isCancelled != true,
                      (manager.upgradeMonitorTask == nil) == (MemberEntry.current == nil),
                      HostPeer.liveRunnerHost(launch) else { throw Failure.unavailable }
                guard !manager.enrollmentPending, manager.mainIdentityRequest == nil,
                      !writer.gate.isHeld, writer.gate.queued == 0, manager.settingsApplyTask == nil,
                      manager.upgradeExecution == nil, manager.upgradeRepairTask == nil,
                      manager.publicationCancellation == nil, manager.pendingUpgradeCheck == nil,
                      manager.archiveRecoveryTask == nil, manager.stalledConfirmUpdateId == nil,
                      manager.managedBotCreationTask == nil else { throw Failure.busy }
            }
            try check()
            if case .picker(let operation, let input) = request {
                // This is a settings transaction. Counting it as a menu
                // operation or a command would deny its own idle barrier.
                guard manager.assistantsMenuOperations == 0 else { throw Failure.busy }
                work = manager.upgradeShutdown.begin()
                let picker = try await HostLocalPicker(manager, writer: writer, connected: connected)
                try check()
                try await sendPicker(picker, launch, operation, input, type, ref, client)
                return
            }
            guard manager.assistantsMenuOperations == 0, manager.admitAssistantsMenuOperation() else { throw Failure.busy }
            defer { manager.endAssistantsMenuOperation() }
            work = manager.upgradeShutdown.begin()
            let ticket = writer.renameAdmission.ticket()
            let evidence = try await Evidence.capture(launch, image, ticket, connected)
            try check()
            guard ticket.current else { throw Failure.unavailable }
            let source: DirectoryObservations
            do { source = try await observations(owner) }
            catch MachineDirectory.Failure.missingKey where request.prepares {
                // Only an explicit prepare can bootstrap the public identity.
                try check()
                guard cached == nil, ticket.current else { throw Failure.unavailable }
                let key = try await owner.provisionForHostPrepare(CheckedPrepare(evidence, ref: ref))
                source = try await observations(owner)
                guard source.computer == key else { throw Failure.stale }
            }
            try check()
            guard cached == nil || cached == source.computer else { throw Failure.stale }
            guard ticket.current, evidence.live else { throw Failure.unavailable }
            let prepared = try await resolve(source, request: request)
            let scope = prepared.scope
            try check()
            guard ticket.current, evidence.live else { throw Failure.unavailable }
            @MainActor func creationPicker() throws -> PickerService {
                let picker = writer.pickerService ?? localPicker(scope, evidence)
                guard picker.isolatedProfile == nil else { throw Failure.unavailable }
                return picker
            }
            let binding = HostPickerRead.Binding(installationID: evidence.installation,
                                                 callerID: evidence.principal, scope: scope)
            var listingReader: HostPickerRead?
            switch request {
            case .picker: throw Failure.invalid // dispatched before menu admission
            case .deletePrepare:
                guard writer.pickerService?.isolatedProfile == nil, let directory = prepared.directory
                else { throw Failure.unavailable }
                #if SWIFT_PACKAGE
                if let view = prepared.view, view.entries.count > 1, manager.assistantsMenuOperations == 1 {
                    // This optional local projection cannot change the directory reply.
                    try? await PhoneEnrollmentSocket.io {
                        try WorkerPickerPublic.publish(view, from: source) { ticket.current && evidence.live }
                    }
                }
                #endif
                reply["directory"] = directory
            case .change(let change):
                guard writer.pickerService?.isolatedProfile == nil else { throw Failure.unavailable }
                guard change.computer == scope.computer else { throw Failure.stale }
                guard manager.assistantsMenuOperations == 1 else { throw Failure.busy }
                var service = source.lifecycle()
                // A running extra writes its own copy of a new name. The only
                // assistant has no coordination and no extras.
                if change.editing, MemberEntry.current != nil { service.liveRename = try await owner.liveRename() }
                submitted = (change.operation, binding)
                let bytes = try await change.submit(service, source, owner: owner, binding: binding) {
                    ticket.current && evidence.live
                }
                reply["result"] = bytes.base64EncodedString()
            case .create(let submission):
                let picker = try creationPicker()
                guard scope.matches(submission.operation) else { throw Failure.stale }
                let context = try PickerBasis(computer: scope.computer, target: scope.target, basis: submission.basis)
                let handler = HostAssistantCreation(owner: owner, lifecycle: source.lifecycle(), writer: writer,
                                                    localPicker: picker) {
                    // Internal permission for these two projections only.
                    guard evidence.live else { return nil }
                    return .init(binding: binding, features: [AssistantDiscovery.computer, AssistantDiscovery.picker])
                }
                submitted = (submission.operation, binding)
                let result = await handler.handleBound(submission.body, captured: binding,
                    draft: .init(context: context, main: submission.main))
                // A failed handoff can follow publication. Never synthesize
                // a domain refusal or repeat the operation here.
                guard case .success(let bytes) = result else { throw Failure.unavailable }
                reply["result"] = bytes.base64EncodedString()
            case .hosts(let input, let query):
                let picker = try creationPicker()
                guard query.context.computer == scope.computer, query.context.target == scope.target
                else { throw Failure.stale }
                let revision = try await listingRevision(source, scope)
                try check()
                guard manager.assistantsMenuOperations == 1, ticket.current, evidence.live
                else { throw Failure.unavailable }
                let access = PickerService.Access(scope: scope, authority: .app)
                let snapshot = try picker.snapshot(access)
                guard snapshot.active != nil, snapshot.change?.status != .pending else { throw Failure.unavailable }

                // This resolver is exclusive to the read path. It can re-read
                // the primary around the fetch, unlike a publication callback.
                let listing = HostPickerListing(currentGrant: {
                    guard ticket.current, evidence.live, try source.creationPrimary() == scope.target
                    else { return nil }
                    try picker.check(access)
                    return .init(binding: binding, features: [AssistantDiscovery.computer, AssistantDiscovery.picker])
                }, fetch: picker.fetch)
                let result = await listing.handle(input, captured: binding)
                try check()
                guard case .success(let bytes) = result, ticket.current, evidence.live,
                      try await listingRevision(source, scope) == revision else { throw Failure.unavailable }
                try check()
                let current = try picker.snapshot(access)
                guard ticket.current, evidence.live, current.context == snapshot.context,
                      current.active != nil, current.change?.status != .pending,
                      PickerService.safe(String(decoding: bytes, as: UTF8.self), store: try KeychainHelper.strictSnapshot())
                else { throw Failure.unavailable }
                reply["hosts"] = bytes.base64EncodedString()
                listingReader = HostPickerRead(currentGrant: listing.currentGrant)
            case .prepare:
                let snapshot = try creationPicker().snapshot(.init(scope: scope, authority: .app))
                guard let directory = prepared.directory, snapshot.context.computer == scope.computer,
                      snapshot.context.target == scope.target, snapshot.active != nil,
                      snapshot.change?.status != .pending else { throw Failure.unavailable }
                reply["directory"] = directory
                reply["picker"] = Data(snapshot.json.encoded().utf8).base64EncodedString()
            }
            try check()
            guard manager.assistantsMenuOperations == 1, evidence.live else { throw Failure.unavailable }
            if let listingReader {
                deliver = {
                    (try? listingReader.checkedScope(binding)) == scope && ticket.current && evidence.live
                }
            } else {
                let delivery = writer.renameAdmission.ticket()
                deliver = {
                    delivery.current && evidence.live && (try? source.creationPrimary()) == scope.target &&
                        delivery.current && connected()
                }
            }
            reply["ok"] = true
        } catch {
            let reason: Failure
            switch error {
            case let failure as Failure: reason = failure
            case MachineDirectory.Failure.busy: reason = .busy
            case MachineDirectory.Failure.full: reason = .full
            case MachineDirectory.Failure.stale: reason = .stale
            case MachineDirectory.Failure.phoneReset: reason = .phoneReset
            default: reason = .unavailable
            }
            reply = reply.filter { ["type", "ref"].contains($0.key) }
            reply["ok"] = false
            // The Mac app takes this one as "not confirmed", never as refused.
            reply["error"] = (submitted == nil ? reason : Failure.unavailable).rawValue
            // Finish or undo it now, not only with the next change.
            if let (operation, binding) = submitted, AssistantLifecycle.Journal.standing(
                operation, caller: .local(installation: binding.installationID, caller: binding.callerID),
                computer: binding.scope.computer) == .open { manager?.settleAssistantChanges() }
        }
        guard connected() else { return }
        client.send(reply, whileCurrent: deliver)
        await client.whenWritten()
    }

    @MainActor private static func sendPicker(_ picker: HostLocalPicker, _ launch: HostContext.State,
                                               _ operation: HostPickerOwner.Operation, _ input: Data,
                                               _ type: String, _ ref: String, _ client: ClientHandle) async throws {
        guard picker.launch.instanceID == launch.instanceID, picker.launch.image == launch.image
        else { throw Failure.stale }
        let result = await picker.handle(operation, input)
        switch result {
        case .failure(.invalid): throw Failure.invalid
        case .failure(.denied) where operation != .choose: throw Failure.stale
        case .failure: throw Failure.unavailable
        case .success(let bytes):
            // A choice can already be durable. Lose the reply if
            // the original owner is gone, never invent a refusal.
            client.send(["type": type + "_result", "ref": ref, "ok": true,
                         "result": bytes.base64EncodedString()], whileCurrent: picker.delivery())
            await client.whenWritten()
            return
        }
    }

    private static func observations(_ owner: DirectoryObservations.Owner) async throws -> DirectoryObservations {
        try owner.prepare()
    }

    private static func localPicker(_ scope: PickerService.Scope, _ evidence: Evidence) -> PickerService {
        var picker = PickerService(current: { evidence.live ? scope : nil },
            authorized: { $0 == scope && $1 == .app && evidence.live }, pairingValid: { _ in false })
        // Stage 4 installs its synthetic fetch on the isolated writer.
        // A missing attachment must never fall back to a real lookup.
        if RuntimeSeams.isDev, ProcessInfo.processInfo.processName == Stage4Selftest.linkName {
            picker.fetch = { _, _ in nil }
        }
        return picker
    }

    // Unlike discovery, a host lookup must not initialize a solo roster,
    // migrate a registry or publish a new directory revision.
    private static func listingRevision(_ source: DirectoryObservations, _ scope: PickerService.Scope) async throws
        -> MachineDirectory.Revision {
        try Evidence.checkUpdates()
        let directory = MachineDirectory(readMain: { .value(source.computer) })
        let roster = try directory.status()
        // Project into a throwaway revision. Its digest includes observed
        // keys and eligibility but excludes changes in turn activity.
        var revision = MachineDirectory.Revision(number: roster.revision)
        let view = try directory.project(source.inputs(roster), roster: roster, revision: &revision)
        _ = try checkedDirectory(view, scope)
        return revision
    }

    private static func resolve(_ source: DirectoryObservations, request: Request) async throws
        -> (scope: PickerService.Scope, directory: String?, view: ComputerDirectory?) {
        let view = request.prepares ? try source.read() : nil
        let target = try source.creationPrimary()
        let scope = PickerService.Scope(computer: source.computer, target: target)
        guard let view else { return (scope, nil, nil) }
        let text = try checkedDirectory(view, scope, forDeletion: request.isDeletePrepare)
        return (scope, Data(text.utf8).base64EncodedString(), view)
    }

    private static func checkedDirectory(_ view: ComputerDirectory, _ scope: PickerService.Scope,
                                         forDeletion: Bool = false) throws -> String {
        guard forDeletion || view.canCreate else {
            switch view.reason {
            case .full: throw Failure.full
            case .busy: throw Failure.busy
            default: throw Failure.unavailable
            }
        }
        let text = view.json.encoded()
        let store = try KeychainHelper.strictSnapshot()
        guard view.computer == scope.computer, view.entries.first?.identity == scope.target,
              PickerService.safe(view.assistantsText, store: store) else { throw Failure.unavailable }
        if forDeletion {
            try HostLocalChange.screen(view, store: store)
        } else {
            guard view.entries.allSatisfy({
                PickerService.safe($0.name, store: store) && !CredentialCatalog.looksLikeCredential($0.name, store: store)
            }) else { throw Failure.unavailable }
        }
        return text
    }

    static func checkedPickerIntent() throws -> String { try Evidence.checkedIntent() }

    /// Only local liveness and file stamps in publication callbacks.
    /// The lifecycle revalidates the locked roster and the settings digest.
    fileprivate struct Evidence: Sendable {
        let launch: HostContext.State
        let image: HostDir.FileIdentity
        let ticket: LiveRename.Admission.Ticket
        let connected: @Sendable () -> Bool
        let intent: String
        let pending: String?
        let member: MemberLease?
        let solo: UInt64?
        let installation = SettingsDigest.of(StoragePaths.dataRoot.path)
        let principal = "app-chat-\(getuid())"
        var caller: AssistantLifecycle.Caller { .local(installation: installation, caller: principal) }

        static func capture(_ launch: HostContext.State, _ image: HostDir.FileIdentity,
                            _ ticket: LiveRename.Admission.Ticket,
                            _ connected: @escaping @Sendable () -> Bool) async throws -> Self {
            let intent = try checkedIntent()
            let pending = try PhonePrivateFile.info(SettingsPendingStore.url).map(PhonePublicIdentity.fileStamp)
            do { try SettingsPendingStore.checkIdleMainIdentity() }
            catch { throw Failure.busy }
            let proof = Self(launch: launch, image: image, ticket: ticket, connected: connected,
                             intent: intent, pending: pending,
                             member: MemberEntry.current, solo: UpgradeWork.shared.soloRevision)
            guard proof.member != nil || proof.solo != nil, proof.live else { throw Failure.unavailable }
            return proof
        }

        static func checkedIntent() throws -> String {
            guard UpgradeIntentStore.live.sameDataRoot, let info = try PhonePrivateFile.info(HostFiles.intent)
            else { throw Failure.unavailable }
            switch DirectoryObservations.creation() {
            case .available: break
            case .busy: throw Failure.busy
            default: throw Failure.unavailable
            }
            try checkUpdates()
            return PhonePublicIdentity.fileStamp(info)
        }

        static func checkUpdates() throws {
            guard case .value(let updates) = UpgradeIntentStore.live.read(now: Int(Date().timeIntervalSince1970)),
                  updates.active == nil, UpgradeBarrier.current()?.isActive != true else { throw Failure.busy }
        }

        var live: Bool {
            guard connected(), !Task.isCancelled, !HostExitPlan.closing,
                  HostPeer.liveRunnerHost(launch), FirstAddAdmission.executableIdentity == image,
                  let info = try? PhonePrivateFile.info(HostFiles.intent), PhonePublicIdentity.fileStamp(info) == intent
            else { return false }
            do {
                guard try PhonePrivateFile.info(SettingsPendingStore.url).map(PhonePublicIdentity.fileStamp) == pending
                else { return false }
            } catch { return false }
            let current = MemberEntry.current
            if ticket.current { return member === current }
            // First enrollment installs one monitor, invalidating exactly
            // one ticket. Its verified rollback removes that monitor again.
            guard member == nil, let solo else { return false }
            let changes = ticket.admission.ticket().generation &- ticket.generation
            if let current { return changes == 1 && current.sidecar.sessionKind == "daemon" && current.held }
            return changes == 2 && UpgradeWork.shared.soloRevision == solo &+ 2
        }
    }
}
#endif
