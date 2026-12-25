import BrigliaLink
import Foundation

extension ConversationManager {
    /// A route barrier cancels upgrade delivery and pending checks. A
    /// picker must give way to that work, including on idle settlement.
    var phonePickerRuntimeReady: Bool {
        isPolling && startupRecoveryDone && runMode == .full && !upgradeShutdown.exiting &&
            pendingUpgradeCheck == nil && pendingUpgradeCheckID == nil && uncommittedUpgradeCheck == nil &&
            upgradeExecution == nil && upgradeRepairTask == nil && publicationCancellation == nil &&
            upgradeDelivery == nil && upgradeHostWait == nil && upgradeStaging == nil &&
            !HostQuit.shared.accepted && !HostQuit.shared.sealed && !HostExitPlan.closing &&
            !archiveExitPending && !botSwitchCutoverInProgress && assistantsMenuOperations == 0 &&
            !SettingsSupersede.hasUnflushedInvalidations && !Task.isCancelled
    }
}

/// One numbered phone callback. Link owns the save and the reply.
/// Discovery has its own token and blocks route changes, so a pick must
/// never occupy that slot. Only the settings writer takes the commit gate.
@MainActor
final class PhonePickerDispatch {
    private typealias Denied = PhoneRequestValidity.Revoked
    @TaskLocal private static var current: PhonePickerDispatch?

    private let manager: ConversationManager
    private let request: PhoneOperationRequest
    private let writer: SettingsWriter
    let owner: PhonePickerOwner
    private let lab: Bool
    private let seal: Data
    private let monitor: Task<Void, Never>?
    private let member: MemberLease?
    private let lease: InstanceLease?
    private let task: Int
    private let routing: Int
    private let stamp: String?
    private let lifetime = PhonePickerLifetime()
    let registration: PhonePickerRegistration
    let read: PhoneDirectoryRead?
    let image: HostDir.FileIdentity

    private init(_ manager: ConversationManager, _ request: PhoneOperationRequest) throws {
        let service = request.service
        guard Self.current == nil, case .pick = request.operation.action,
              manager.canBeginPhonePicker, manager.phonePickerRuntimeReady,
              let registration = service.registeredPicker(request, carriers: manager),
              let writer = manager.settingsWriterStorage,
              let task = SettingsCommitGate.currentTaskKey(),
              manager.appFolder.path.utf8.elementsEqual(service.dataDirectory.path.utf8)
        else { throw Denied() }
        lab = service.pickerLabOwner(manager)
        lease = manager.upgradeOwner
        member = MemberEntry.current
        if request.operation.target.isMain {
            guard registration.extra == nil, lease != nil, request.association == nil,
                  request.assistant == request.operation.computer, manager.canBeginPhoneDiscovery,
                  let registered = LiveEnrollment.registeredImage,
                  try service.discoveryIdentity(for: manager) == request.assistant else { throw Denied() }
            if !lab {
                guard try service.mainPickerIdentity(for: manager) == request.assistant else { throw Denied() }
            }
            image = registered
            read = PhoneDirectoryRead(owner: try DirectoryObservations.Owner(manager), member: member?.uuid,
                                      computer: request.assistant, context: request.context)
        } else {
            guard !lab, let pin = registration.extra, pin.attached(manager, writer: writer),
                  pin.assistant == request.assistant, pin.member === member, lease == nil else { throw Denied() }
            image = pin.image
            read = nil
        }
        seal = try PhoneOperationActivation.pickerSeal()
        self.manager = manager
        self.request = request
        self.registration = registration
        self.writer = writer
        self.task = task
        routing = manager.modelRoutingGeneration
        stamp = manager.serviceConfigStamp
        monitor = manager.upgradeMonitorTask
        owner = try PhonePickerOwner.mutation(manager: manager, request: request)
        guard matchesOwner(request, reopened: seal) else { throw Denied() }
    }

    /// Also used inside the writer handoff. No snapshots, membership
    /// readers, or settings loads here. The original registration checks
    /// the transport, route, epoch and the writer's two barrier observers.
    private func attached(barrier: Bool) -> Bool {
        guard manager.phoneLink === request.service, manager.settingsWriterStorage === writer, writer.host === manager,
              manager.modelRoutingGeneration == routing, manager.serviceConfigStamp == stamp,
              manager.upgradeOwner === lease, manager.upgradeMonitorTask == monitor,
              monitor?.isCancelled != true, MemberEntry.current === member,
              manager.directoryActivity.admitted != barrier, manager.phonePickerRuntimeReady else { return false }
        if let read {
            return (lab ? request.service.pickerLabOwner(manager) :
                (try? request.service.mainPickerIdentity(for: manager)) == read.computer) &&
                lease?.held == true && LiveEnrollment.registration === read.owner.registration &&
                LiveEnrollment.owns(manager) && LiveEnrollment.registeredImage == image
        }
        return !lab && lease == nil && owner.extraPicker?.pin.attached(manager, writer: writer) == true
    }

    func check(_ manager: ConversationManager, _ request: PhoneOperationRequest) throws {
        guard Self.current === self, self.manager === manager, SettingsCommitGate.currentTaskKey() == task,
              attached(barrier: false),
              manager.canBeginPhonePicker,
              request.service === self.request.service,
              request.context.validity === self.request.context.validity,
              request.service.registeredPicker(request, carriers: manager) === registration,
              try PhoneOperationActivation.pickerSeal() == seal, matchesOwner(request, reopened: seal)
        else { throw Denied() }
        if let read {
            guard try read.owner.runningMain() === manager,
                  try request.service.discoveryIdentity(for: manager) == read.computer else { throw Denied() }
        } else {
            guard try owner.resolveExtra().computer == request.operation.computer else { throw Denied() }
        }
        try registration.pickerLaunch.check(image)
    }

    static func opening(_ manager: ConversationManager, _ request: PhoneOperationRequest) throws -> PhonePickerDispatch {
        guard let current else { throw Denied() }
        try current.check(manager, request)
        return current
    }

    static func permits(_ writer: SettingsWriter, _ registration: PhonePickerRegistration,
                        barrier: Bool) -> Bool {
        guard let current, current.writer === writer, current.registration === registration,
              current.attached(barrier: barrier) else { return false }
        return true
    }

    // Correlate the independently selected owner with the exact callback
    // and reopened installation. The ticket and registration are mandatory
    // in require(), even for an otherwise identical retry.
    static func matches(_ operation: AssistantOperation, context: PhoneRequestContext,
                        access: PickerService.Access, seal: Data, reopened: Data) -> Bool {
        guard case .pick = operation.action, access.scope.target.isMain, access.scope.matches(operation),
              let caller = access.phoneContext, caller == context, caller.validity === context.validity,
              LinkText.same(caller.requestID, context.requestID), context.validity.isValid, (try? access.stillValid()) != nil,
              seal == reopened else { return false }
        return PhoneOperationStore.isReady(seal)
    }

    private func matchesOwner(_ request: PhoneOperationRequest, reopened: Data) -> Bool {
        if let read {
            return request.assistant == read.computer && request.association == nil &&
                Self.matches(request.operation, context: request.context, access: owner.access, seal: seal, reopened: reopened)
        }
        guard let extra = owner.extraPicker, extra.pin.assistant == request.assistant else { return false }
        return extra.grant(self.request.context, association: self.request.association)
            .matches(request.operation, original: self.request.operation, context: request.context, access: owner.access,
                     selected: owner.association, seal: seal, reopened: reopened)
    }

    static func require(_ request: PhoneOperationRequest, _ operations: PhoneOperationGuard,
                        _ writer: SettingsWriter, _ lifetime: PhonePickerLifetime) throws {
        guard let current, current.writer === writer, current.lifetime === lifetime,
              operations.computer == current.owner.access.scope.computer, let ticket = operations.store.activation,
              ticket.source.main == (current.read != nil), ticket.source.computer == operations.computer,
              current.matchesOwner(request, reopened: ticket.seal),
              ticket.directory.matches(current.registration.lifetime, request.context) else { throw Denied() }
        try current.check(current.manager, request)
    }

    static func run(_ manager: ConversationManager, _ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt {
        let dispatch = try PhonePickerDispatch(manager, request)
        let shutdown = manager.upgradeShutdown.begin()
        defer {
            dispatch.lifetime.revoke()
            manager.upgradeShutdown.finish(shutdown)
        }
        return try await $current.withValue(dispatch) {
            try await withTaskCancellationHandler {
                let operations = try await PhoneOperationActivation.reopen(manager: manager, request: request)
                try dispatch.check(manager, request)
                if dispatch.lab, let observe = PhoneChannelSelftest.pickerDispatchOpened {
                    try await observe(request)
                    try dispatch.check(manager, request)
                }
                // Nothing after the decision can undo it. The link looks
                // whether the phone may still be told.
                return try await dispatch.writer.applyPhonePicker(request, operations: operations,
                    owner: dispatch.owner, lifetime: dispatch.lifetime)
            } onCancel: { [lifetime = dispatch.lifetime] in lifetime.revoke() }
        }
    }
}
