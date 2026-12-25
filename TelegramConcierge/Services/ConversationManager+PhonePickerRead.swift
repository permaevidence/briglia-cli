import BrigliaLink
import Foundation

/// One picker read on the original Link callback. This never borrows
/// computer discovery's admission or opens a numbered operation.
@MainActor
final class PhonePickerRead {
    private typealias Denied = PhoneRequestValidity.Revoked

    /// Pin each writer window, including reads without an intake ticket.
    /// Closing and reopening admission must still cancel the read.
    @MainActor struct Window {
        private let gate: SettingsCommitGate
        private let token: SettingsCommitGate.Token
        private let ticket: LiveRename.Admission.Ticket

        init?(_ gate: SettingsCommitGate, lifetime: PhoneRequestValidity) {
            guard SettingsCommitGate.currentTaskKey() != nil, let token = gate.acquireIfIdle() else { return nil }
            self.gate = gate
            self.token = token
            ticket = gate.renameAdmission.ticket()
            gate.setCancelHandler(token) { lifetime.revoke() }
        }

        func check() throws {
            guard ticket.current, gate.tokenHeldByCurrentTask == token, gate.queued == 0,
                  gate.admissionClosedReason == nil, !Task.isCancelled else { throw Denied() }
        }

        func end() { gate.release(token) }
    }

    struct Query {
        let request: ControlMessage
        let device: LinkPublicKey
        let pairing: Int64
        let wipe: Int64
        let scope: PickerService.Scope

        // The owner resolved the target from this installation. No target
        // or generation is taken from the state request.
        static func main(_ message: ControlMessage, context: PhoneRequestContext,
                         assistant: LinkPublicKey, access: PickerService.Access) throws -> Self {
            guard let caller = access.phoneContext, caller == context, caller.validity === context.validity,
                  access.scope.target.isMain, access.scope.computer == assistant else { throw Denied() }
            try access.stillValid()
            let query = Self(request: message, device: caller.device, pairing: caller.pairingGeneration,
                             wipe: caller.wipeGeneration, scope: access.scope)
            guard query.matches(message, context, assistant: assistant, association: nil) else { throw Denied() }
            return query
        }

        static func extra(_ message: ControlMessage, context: PhoneRequestContext,
                          grant: PhoneExtraPicker.Grant, selected: LinkAssociation?,
                          access: PickerService.Access) throws -> Self {
            guard grant.accepts(access, context: context, selected: selected),
                  try AssistantDiscovery.pickerRequest(id: context.requestID) == message else { throw Denied() }
            let query = Self(request: message, device: context.device, pairing: context.pairingGeneration,
                             wipe: context.wipeGeneration, scope: access.scope)
            guard query.accepts(message, context, assistant: grant.assistant, registration: nil) else { throw Denied() }
            return query
        }

        func matches(_ message: ControlMessage, _ context: PhoneRequestContext,
                     assistant: LinkPublicKey, association: LinkAssociation?) -> Bool {
            association == nil && accepts(message, context, assistant: assistant, registration: nil)
        }

        fileprivate func accepts(_ message: ControlMessage, _ context: PhoneRequestContext,
                                 assistant: LinkPublicKey, registration: PhoneInquiry?) -> Bool {
            if let registration {
                guard registration.assistant == assistant, registration.lifetime.isValid else { return false }
                if let link = registration.association {
                    guard link.device == device, link.computer == scope.computer, link.target == scope.target
                    else { return false }
                }
            }
            guard AssistantDiscovery.wantsPicker(message),
                  !AssistantDiscovery.wantsDirectory(message), !message.has("host_query"),
                  !message.carriesSecret, message == request, let id = message.requestID,
                  LinkText.same(id, context.requestID), scope.target.key == assistant,
                  scope.target.isMain == (scope.computer == assistant),
                  device != assistant, device != scope.computer, device == context.device,
                  pairing > 0, pairing == context.pairingGeneration, wipe >= 0,
                  wipe == context.wipeGeneration else { return false }
            return true
        }

        // The standalone controls have no registration. They cannot attach
        // an association to their own access or snapshot provider.
        @MainActor func reply(to original: ControlMessage, for message: ControlMessage,
                              assistant: LinkPublicKey, association: LinkAssociation?, context: PhoneRequestContext,
                              access: PickerService.Access, lifetime: PhoneRequestValidity,
                              check: () throws -> Void, snapshot: () throws -> PickerSnapshot) -> ControlMessage {
            guard association == nil else { return original }
            return project(original, for: message, assistant: assistant, registration: nil, context: context,
                           access: access, lifetime: lifetime, check: check, snapshot: snapshot)
        }

        /// Synchronous from projection through final registration check.
        /// Never rebuild a fallback or discard a requested legacy section.
        @MainActor fileprivate func project(_ original: ControlMessage, for message: ControlMessage,
            assistant: LinkPublicKey, registration: PhoneInquiry?, context: PhoneRequestContext,
            access: PickerService.Access, lifetime: PhoneRequestValidity,
            check: () throws -> Void, snapshot: () throws -> PickerSnapshot) -> ControlMessage {
            guard let caller = access.phoneContext, caller == context, caller.validity === context.validity,
                  registration == nil || registration?.lifetime === lifetime, access.scope == scope,
                  accepts(message, context, assistant: assistant, registration: registration)
            else { return original }
            func current() throws {
                try Task.checkCancellation()
                try lifetime.check()
                try access.stillValid()
                try check()
                try context.validity.check()
                try lifetime.check()
                try Task.checkCancellation()
            }
            do {
                try current()
                guard original.type == .state, original.number("v") == 1, !original.carriesSecret,
                      let id = original.requestID, LinkText.same(id, context.requestID),
                      let sections = original.value("sections")?.members,
                      let asked = request.value("sections")?.arrayValue,
                      Set(sections.map(\.name)).count == sections.count,
                      Set(sections.map(\.name)) == Set(asked.compactMap(\.stringValue)),
                      sections.allSatisfy({ $0.value.member("omitted") == nil }),
                      let providers = original.value("sections")?.member("providers"),
                      providers.member("list")?.arrayValue != nil, providers.member("picker") == nil,
                      original.value("sections")?.member("assistants")?.member("computer") == nil
                else { return original }
                let value = try snapshot()
                guard value.context.computer == scope.computer, value.context.target == scope.target
                else { return original }
                let result = try AssistantDiscovery.adding(value, to: original, for: message)
                // Link adds this opt-in later. Do not crowd it out.
                if AssistantDiscovery.wantsPushRoute(message) {
                    _ = try AssistantDiscovery.addingPushRoute(to: result, for: message)
                }
                try current()
                return result
            } catch { return original }
        }
    }

    private let manager: ConversationManager
    let source: PhoneLinkService
    private enum Request {
        case providers(Query)
        case hosts(PhonePickerHosts)
    }
    private let request: Request
    let directory: PhoneDirectoryRead?
    let discovery: PhonePickerOwner.Discovery
    private let writer: SettingsWriter
    private var window: Window
    private let lease: InstanceLease?
    private let registration: MainIdentity.Registration?
    private let member: MemberLease?
    private let monitor: Task<Void, Never>?
    private let routing: Int
    private let stamp: String?
    let seal: Data
    private let save: Int
    private let shutdown: UUID

    static func begin(_ manager: ConversationManager, _ message: ControlMessage,
                      _ context: PhoneRequestContext) -> PhonePickerRead? {
        let hosts = message.has("host_query")
        // The service tries only this very question again and watches its
        // answer to the relay.
        guard !AssistantDiscovery.wantsDirectory(message), !message.carriesSecret, let source = manager.phoneLink,
              hosts ? (source.isProduction && PhonePickerHosts.exact(message) != nil) : AssistantDiscovery.wantsPicker(message),
              hosts || !source.isProduction || (try? AssistantDiscovery.pickerRequest(id: context.requestID)) == message,
              let inquiry = source.registeredInquiry(message, context: context, carriers: manager)
        else { return nil }
        if let extra = inquiry.extra {
            guard source.isProduction, manager.canBeginPhonePicker, let writer = manager.settingsWriterStorage,
                  extra.attached(manager, writer: writer), extra.assistant == inquiry.assistant else { return nil }
        } else {
            guard manager.canBeginPhoneDiscovery, manager.pickerAdmissionOpen, inquiry.association == nil,
                  (try? source.mainPickerIdentity(for: manager)) == inquiry.assistant else { return nil }
        }
        guard manager.phonePickerRuntimeReady,
              manager.settingsApplyTask == nil, manager.directoryActivity.admitted,
              let writer = try? LiveRename.writer(manager),
              let window = Window(writer.gate, lifetime: inquiry.lifetime) else { return nil }
        let save = HostQuit.shared.beginSave()
        guard save != 0, let read = try? PhonePickerRead(manager, source, message, inquiry, context, writer, window, save)
        else {
            window.end()
            if save != 0 { HostQuit.shared.endSave(save) }
            return nil
        }
        do { try read.check() } catch {
            read.finish()
            return nil
        }
        return read
    }

    private init(_ manager: ConversationManager, _ source: PhoneLinkService, _ message: ControlMessage,
                 _ inquiry: PhoneInquiry, _ context: PhoneRequestContext, _ writer: SettingsWriter,
                 _ window: Window, _ save: Int) throws {
        self.manager = manager
        self.source = source
        self.writer = writer
        self.window = window
        self.save = save
        lease = manager.upgradeOwner
        registration = AssistantProfile.isDefault ? LiveEnrollment.registration : nil
        member = MemberEntry.current
        monitor = manager.upgradeMonitorTask
        routing = manager.modelRoutingGeneration
        stamp = manager.serviceConfigStamp
        discovery = try PhonePickerOwner.discovery(manager: manager, source: source,
                                                    inquiry: message, context: context)
        let scope = discovery.access.scope
        if message.has("host_query") {
            guard let hosts = PhonePickerHosts(message, context: context, assistant: inquiry.assistant,
                                              access: discovery.access) else { throw Denied() }
            request = .hosts(hosts)
        } else if let extra = discovery.extraPicker {
            request = .providers(try Query.extra(message, context: context,
                grant: extra.grant(context, association: inquiry.association), selected: discovery.association,
                access: discovery.access))
        } else {
            request = .providers(try Query.main(message, context: context, assistant: inquiry.assistant,
                                                access: discovery.access))
        }
        if scope.target.isMain {
            directory = PhoneDirectoryRead(owner: try DirectoryObservations.Owner(manager), member: member?.uuid,
                                           computer: scope.computer, context: context)
        } else {
            guard discovery.extraPicker != nil, inquiry.extra != nil else { throw Denied() }
            directory = nil
        }
        let installed = try PhoneOperationActivation.pickerSeal()
        guard discovery.inquiry === inquiry, PhoneOperationStore.isReady(installed)
        else { throw Denied() }
        seal = installed
        shutdown = manager.upgradeShutdown.begin()
    }

    func check() throws {
        try window.check()
        let target = discovery.access.scope.target
        let inquiry = discovery.inquiry
        let message = discovery.message
        let context = discovery.context
        guard manager.phonePickerRuntimeReady,
              manager.settingsApplyTask == nil, !manager.mindHistorySwapInProgress, manager.memoryReplacementLock == nil,
              manager.phoneLink === source, (manager.channels[.phone] as? PhoneLinkService) === source,
              manager.appFolder.path.utf8.elementsEqual(source.dataDirectory.path.utf8),
              manager.directoryActivity.admitted, manager.modelRoutingGeneration == routing,
              manager.serviceConfigStamp == stamp, manager.upgradeMonitorTask == monitor,
              monitor?.isCancelled != true, manager.upgradeOwner === lease, MemberEntry.current === member,
              try LiveRename.writer(manager) === writer,
              target.id == AssistantProfile.selectedName, target.isMain == AssistantProfile.isDefault,
              inquiry.isCurrent(in: source, for: message, context: context, carriers: manager)
        else { throw Denied() }
        if let directory {
            guard manager.pickerAdmissionOpen, try directory.owner.runningMain() === manager,
                  directory.computer == inquiry.assistant, inquiry.association == nil else { throw Denied() }
            try inquiry.pickerLaunch.check(LiveEnrollment.registeredImage)
        }
        if target.isMain {
            guard manager.ownsUpgradeWork, lease?.verifiesOwner(nonblocking: true) == true,
                  LiveEnrollment.registration === registration, LiveEnrollment.owns(manager),
                  LiveEnrollment.registeredImage == FirstAddAdmission.executableIdentity,
                  try source.pickerReadIdentity(for: manager, inquiry: inquiry, context: context) == inquiry.assistant
            else { throw Denied() }
        } else {
            guard lease == nil, member != nil, MemberEntry.generation == target.generation,
                  InstanceLease.verifiedLocalOwner, manager.pickerAdmissionOpen,
                  let extra = discovery.extraPicker, extra.pin.attached(manager, writer: writer),
                  extra.grant(context, association: inquiry.association).accepts(discovery.access,
                      context: context, selected: discovery.association) else { throw Denied() }
            try inquiry.pickerLaunch.check(extra.pin.image)
        }
        if let member {
            guard member.verifiesCurrentProcess(), !member.sidecar.coordinator, monitor != nil else { throw Denied() }
        } else if monitor != nil || CoordinationMode.active { throw Denied() }
        try discovery.check()
        try window.check()
        guard try PhoneOperationActivation.pickerSeal() == seal,
              inquiry.isCurrent(in: source, for: message, context: context, carriers: manager)
        else { throw Denied() }
    }

    func reply(to original: ControlMessage) -> ControlMessage {
        guard case .providers(let query) = request else { return original }
        let inquiry = discovery.inquiry
        let result = query.project(original, for: discovery.message, assistant: inquiry.assistant, registration: inquiry,
                                   context: discovery.context, access: discovery.access, lifetime: inquiry.lifetime,
                                   check: check, snapshot: discovery.snapshot)
        if result != original, discovery.extraPicker != nil {
            guard let permission = try? discovery.providerDelivery(seal: seal), (try? check()) != nil else { return original }
            inquiry.delivery.permission = permission
        }
        return result
    }

    func hostReply(to original: ControlMessage) async -> ControlMessage {
        guard case .hosts(let hosts) = request else { return original }
        let lifetime = discovery.inquiry.lifetime
        return await hosts.reply(to: original, lifetime: lifetime, current: {
            try self.check()
            let basis = try self.discovery.hostBasis(for: hosts.query, original: original)
            try self.check()
            return basis
        }, lookup: { query in
            // Do not keep a writer queued behind the endpoint request.
            // The original inquiry's admission ticket spans both windows.
            self.window.end()
            let result = await self.discovery.hosts(query)
            try lifetime.check()
            guard let result, self.manager.canBeginPhonePicker,
                  let next = Window(self.writer.gate, lifetime: lifetime) else { throw Denied() }
            self.window = next
            try await PhoneOperationActivation.reopen(manager: self.manager, picker: self)
            return result
        })
    }

    func hostDelivery() throws -> PhonePermission {
        guard case .hosts = request else { throw Denied() }
        try check()
        return try discovery.hostDelivery(seal: seal)
    }

    func finish() {
        discovery.inquiry.lifetime.revoke()
        window.end()
        manager.upgradeShutdown.finish(shutdown)
        HostQuit.shared.endSave(save)
    }
}
