import BrigliaLink
import Foundation

// Capture DirectoryObservations.Owner(self) and the original service at
// intake. The operation guard belongs to the installation and must already
// be provisioned. Neither the wire computer nor a later channel can select it.
//
// The dispatcher owns lifetime, a fresh, memory-only revocation token for
// this admission. Use a thread-safe in-memory check only. Verify
// service.mainIdentity(for:) against the independently installed guard
// at dispatch and on the inquiry registration checks. Never reconstruct the
// context, receipt key or request from fields supplied by the phone.
// Revoke synchronously on loss of the owner, registration, service or
// lifecycle admission, including changes that could be undone during a wait.
// Keep the numbered dispatcher's save and request-work tickets through
// finishEffect. Reuse the dispatcher's settings admission. No file lock
// survives a suspension.
extension ConversationManager {
    func phoneDirectoryState(
        _ original: ControlMessage, for inquiry: ControlMessage, admission: PhoneDiscovery.Admission,
        evidence: PhoneOperationActivation.DirectoryEvidence
    ) async -> ControlMessage {
        guard case .inquiry(let message, _) = admission.origin, message == inquiry,
              original.requestID == inquiry.requestID, evidence.computer == admission.computer else { return original }
        do {
            return try await withPhoneDirectory(admission.service, admission.context, admission.owner,
                evidence.computer, evidence.root, admission.lifetime, evidence: evidence, registered: {
                    (try? admission.check(self)) != nil
                }) { sample, _, _ in
                    if case .mainDirectory = admission.purpose {
                        guard let delivery = sample.delivery, sample.published else { return original }
                        let reply = try PhoneDirectoryRead.adding(sample.directory, to: original, for: inquiry,
                                                                  context: admission.context)
                        admission.directoryDelivery = delivery
                        return reply
                    }
                    // The isolated exercise masks creation only on the wire.
                    guard case .lab = admission.purpose else { return original }
                    let listing = sample.directory
                    let visible = try ComputerDirectory(computer: listing.computer, revision: listing.revision,
                        name: listing.name, reason: listing.reason ?? .unavailable, entries: listing.entries)
                    return try AssistantDiscovery.adding(visible, to: original, for: inquiry)
                }
        } catch {
            phoneDiscovery.stopped(self, at: "reading the list", error)
            return original
        }
    }

    /// State inquiries have no numbered receipt. Only the originating
    /// dispatcher can prove exact registration (including validity object
    /// identity, body, service and signer). Require that proof at every
    /// actor boundary. An old context can still have isValid == true.
    func phoneDirectoryState(
        _ original: ControlMessage, for inquiry: ControlMessage,
        service: PhoneLinkService, context: PhoneRequestContext,
        owner: DirectoryObservations.Owner, operations: PhoneOperationGuard,
        lifetime: PhoneRequestValidity,
        registered: @escaping @MainActor (PhoneLinkService, ControlMessage, PhoneRequestContext) -> Bool
    ) async -> ControlMessage {
        guard AssistantDiscovery.wantsDirectory(inquiry),
              let id = inquiry.requestID, LinkText.same(id, context.requestID),
              let answer = original.requestID, LinkText.same(answer, id),
              original.type == .state, original.number("v") == 1, !original.carriesSecret,
              let section = original.value("sections")?.member("assistants"), section.members != nil,
              section.member("omitted") == nil, section.member("computer") == nil else { return original }
        // Unnumbered inquiries have no dispatcher save ticket. Even a
        // directory read can publish a revised digest or upgrade a roster.
        let save = HostQuit.shared.beginSave()
        guard save != 0 else { return original }
        defer { HostQuit.shared.endSave(save) }
        do {
            return try await withPhoneDirectory(service, context, owner, operations.computer, operations.store.root,
                                                lifetime, registered: {
                registered(service, inquiry, context)
            }) { sample, _, _ in
                try AssistantDiscovery.adding(sample.directory, to: original, for: inquiry)
            }
        } catch { return original }
    }

    /// Only for the original takeOperation callback. Propagate uncertainty
    /// to the dispatcher, even if the request disappeared after commit.
    func enrollPhone(
        _ request: PhoneOperationRequest, owner: DirectoryObservations.Owner,
        operations: PhoneOperationGuard, lifetime: PhoneRequestValidity
    ) async throws -> PhoneOperationReceipt {
        let context = request.context
        let operation = request.operation
        let service = request.service
        guard case .enroll = operation.action, !operation.target.isMain,
              request.association == nil, request.assistant == operations.computer,
              operation.computer == operations.computer, operation.routes(to: request.assistant),
              request.item.device == context.device.hex, request.item.number > 0,
              request.item.generation == context.wipeGeneration else { throw PhoneRequestValidity.Revoked() }

        let evidence = operations.store.activation?.directory
        return try await withPhoneDirectory(service, context, owner, operations.computer, operations.store.root,
                                            lifetime, evidence: evidence, registered: {
            guard service.upgradeWorkBusy,
                  let (main, _, _, _) = service.enrollmentSource(operation, context: context) else { return false }
            return main.root.path.utf8.elementsEqual(operations.store.root.path.utf8) &&
                main.registry.path.utf8.elementsEqual(MachinePaths.sharedRoot().path.utf8)
        }) { sample, current, check in
            // Claim before deciding stale. First issuance can change both
            // the public key and revision. A deleted row must also reach
            // replay/conflict resolution. Main is a guaranteed mismatch
            // for every enrollment and can never become an issuance target.
            let directory = sample.directory
            guard let first = directory.entries.first, first.identity.isMain else { throw MachineDirectory.Failure.damaged }
            let target = sample.published ? directory.entries.first { $0.identity.id == operation.target.id }?.identity : nil
            let ledger = DurablePhoneEnrollmentLedger(operations: operations, context: context, begins: { request.start.begins() })
            let coordinator = PhoneEnrollmentCoordinator(service: service, ledger: PinnedEnrollment(sample: sample, ledger: ledger))
            let outcome = try await coordinator.enroll(context: context, operation: operation,
                                                       revision: directory.revision, target: target ?? first.identity, current: current)
            try check()
            guard outcome.result.matches(operation) else { throw PhoneEnrollmentCoordinator.Failure.uncertain }
            // False also means public replay. The receiver needs both the
            // public result and a matching live offer to pair. A lost
            // handoff cannot undo the decision or authorize a second grant.
            if outcome.result.code == .applied {
                if let evidence {
                    try await PhoneEnrollmentSocket.io {
                        try AssistantChanges.wait(seconds: 1) { try evidence.check() }
                        try sample.checkEnrollment()
                    }
                    try check()
                }
                _ = await outcome.publishOnce()
            }
            try check()
            if service.isProduction {
                guard let evidence else { throw PhoneRequestValidity.Revoked() }
                try await PhoneEnrollmentSocket.io {
                    try AssistantChanges.wait(seconds: 1) { try evidence.check() }
                    try sample.checkEnrollment()
                }
                try check()
            }
            return request.receipt(outcome.result)
        }
    }

    private func withPhoneDirectory<T>(
        _ service: PhoneLinkService, _ context: PhoneRequestContext,
        _ owner: DirectoryObservations.Owner, _ computer: LinkPublicKey, _ root: URL,
        _ lifetime: PhoneRequestValidity, evidence: PhoneOperationActivation.DirectoryEvidence? = nil,
        registered: @escaping @MainActor () -> Bool,
        perform: @MainActor (PhoneDirectoryRead.Sample, @escaping PhoneEnrollmentCoordinator.Current,
                             @MainActor () throws -> Void) async throws -> T
    ) async throws -> T {
        typealias Revoked = PhoneRequestValidity.Revoked
        guard try owner.runningMain() === self, let writer = settingsWriterStorage,
              phoneLink === service, service.dataDirectory.path.utf8.elementsEqual(appFolder.path.utf8),
              appFolder.path.utf8.elementsEqual(MachinePaths.defaultDataRoot().path.utf8),
              root.path.utf8.elementsEqual(appFolder.path.utf8), context.pairingGeneration > 0,
              context.device != computer,
              writer.gate.queued == 0 else { throw Revoked() }
        let active = phoneDiscovery.active
        if let active {
            guard active.lifetime === lifetime, active.context.validity === context.validity,
                  active.service === service, active.computer == computer,
                  evidence?.matches(lifetime, context) == true else { throw Revoked() }
        } else {
            guard service.usesFixtureCarriers, evidence == nil, !enrollmentPending, !writer.gate.isHeld else { throw Revoked() }
        }

        let cancelled = PhoneRequestValidity()
        let monitor = upgradeMonitorTask
        let activity = directoryActivity
        let current: PhoneEnrollmentCoordinator.Current = {
            !Task.isCancelled && !HostExitPlan.closing && monitor?.isCancelled != true &&
                cancelled.isValid && lifetime.isValid && context.validity.isValid && activity.admitted
        }
        let epoch = service.snapshot().epoch
        @MainActor func check() throws {
            try active?.check(self)
            guard try owner.runningMain() === self, settingsWriterStorage === writer,
                  phoneLink === service, mainIdentityRequest == nil, !HostQuit.shared.sealed, upgradeMonitorTask == monitor,
                  phonePairingIsAdmitted, phoneIntakeIsOpen, PhoneExperiment.isEnabled(),
                  service.assistantPublicKeyHex == computer.hex,
                  service.upgradeRequestsBusy, service.isConnected(context.device), registered() else { throw Revoked() }
            let link = service.snapshot()
            guard link.started, link.phase == .ready, link.pause == nil, link.epoch == epoch,
                  link.relaysUp > 0, link.wipeGeneration == context.wipeGeneration,
                  service.pairedPhones()?.contains(where: {
                      $0.key == context.device && $0.pairingGeneration == context.pairingGeneration && $0.association == nil
                  }) == true, current() else { throw Revoked() }
        }
        try check()
        // The standalone adapter also serves isolated fixtures that enter
        // without the outer dispatcher. Never reacquire its token.
        var acquired: SettingsCommitGate.Token?
        var ticket: UUID?
        defer {
            cancelled.revoke()
            if let ticket {
                upgradeShutdown.finish(ticket)
                enrollmentPending = false
            }
            if let acquired { writer.gate.release(acquired) }
        }
        if active == nil {
            guard let token = writer.gate.acquireIfIdle() else { throw Revoked() }
            acquired = token
            try check()
            guard !enrollmentPending else { throw Revoked() }
            writer.gate.setCancelHandler(token) { cancelled.revoke() }
            enrollmentPending = true
            ticket = upgradeShutdown.begin()
        }
        let read = PhoneDirectoryRead(owner: owner, member: MemberEntry.current?.uuid,
                                      computer: computer, context: context)
        let numbered = active?.installation != nil
        let publication: PhoneDirectoryRead.Publication?
        if let active, case .mainDirectory(let pin) = active.purpose {
            guard !numbered, let evidence, evidence.reopened(pin),
                  case .inquiry(_, let proof) = active.origin else { throw Revoked() }
            publication = .init(pin: pin, inquiry: proof, monitor: monitor)
        } else { publication = nil }
        return try await withTaskCancellationHandler(operation: {
            if publication != nil { try check() }
            let sample = try await PhoneEnrollmentSocket.io {
                try evidence?.check(directorySeal: publication?.pin.seal)
                let result = try read.directory(current, numbered: numbered, publication: publication)
                try evidence?.check(directorySeal: publication?.pin.seal)
                return result
            }
            try check()
            let value = try await perform(sample, current, check)
            try check()
            return value
        }, onCancel: { cancelled.revoke() })
    }
}

/// Immutable worker input. Owner's worker methods only consult its weak
/// lease and synchronized activity. Never call runningMain off the actor.
struct PhoneDirectoryRead: @unchecked Sendable {
    let owner: DirectoryObservations.Owner
    let member: String?
    let computer: LinkPublicKey
    let context: PhoneRequestContext

    struct Pin: Equatable, Sendable {
        let stamp: String
        let epoch: String
        let replacement: String
        let journal: String?
    }

    struct Sample: Sendable {
        let directory: ComputerDirectory
        let published: Bool
        let read: PhoneDirectoryRead
        let pin: Pin
        var delivery: PhonePermission?

        // The coordinator already holds main membership and settings
        // admission. Compare the original basis without retaking locks.
        func checkEnrollment() throws {
            let main = PhoneMainMembership.live
            try read.checkOwner()
            guard let journal = pin.journal, let record = try main.record(),
                  record.identity == journal, record.epoch == pin.epoch, record.stamp == pin.stamp,
                  try DirectoryIdentity.replacement(main.root) == pin.replacement else { throw PhoneRequestValidity.Revoked() }
        }
    }

    private func checkOwner() throws {
        try owner.check()
        let lease = MemberEntry.current
        guard member == lease?.uuid, lease?.verifiesCurrentProcess() != false,
              member != nil || AssistantRegistry.presence() == .absent else { throw PhoneRequestValidity.Revoked() }
    }

    func authenticate() throws -> Pin {
        typealias File = PhonePrivateFile
        let main = PhoneMainMembership.live
        try checkOwner()
        let replacement = try DirectoryIdentity.replacement(main.root)
        if try File.info(main.lockURL) != nil {
            return try PhoneEnrollmentIntent.authenticated(main, computer: computer, phone: context.device,
                                                           pairing: context.pairingGeneration,
                                                           wipe: context.wipeGeneration, local: true) { record in
                Pin(stamp: record.stamp, epoch: record.epoch, replacement: replacement, journal: record.identity)
            }
        }
        // No extra was ever active, so there are no membership files yet.
        // Authenticate the direct pairing without creating them. Never fall
        // back to this path on unreadable or incomplete membership.
        let presence = AssistantRegistry.presence()
        if case .unreadable = presence { throw File.Unknown() }
        guard try File.info(main.document) == nil, let url = main.storeLock else { throw File.Unknown() }
        let lock = try File.lock(url)
        defer { lock.release() }
        let stamp = try main.identity.verified(computer)
        let active = try main.committed(computer)
        guard active.active[context.device] == context.pairingGeneration, active.wipe == context.wipeGeneration,
              try File.info(main.lockURL) == nil, AssistantRegistry.presence() == presence else { throw File.Unknown() }
        return try Pin(stamp: stamp, epoch: File.epoch(main.root), replacement: replacement, journal: nil)
    }

    func directory(_ current: PhoneEnrollmentCoordinator.Current, numbered: Bool,
                   publication: Publication? = nil) throws -> Sample {
        guard current() else { throw PhoneRequestValidity.Revoked() }
        // The link asks again for a phone's question, and leaves the
        // settings to others in between. The other callers have one try.
        func waiting<T>(_ step: () throws -> T) throws -> T {
            publication == nil ? try AssistantChanges.wait(step) : try step()
        }
        let pin = try waiting(authenticate)
        let source = try waiting(owner.prepare)
        guard source.computer == computer, current() else { throw PhoneRequestValidity.Revoked() }
        let result: ComputerDirectory
        let published: Bool
        var delivery: PhonePermission?
        if let publication {
            guard !numbered else { throw PhoneRequestValidity.Revoked() }
            let reply = try publication.publish(self, source, current)
            result = reply.0
            delivery = reply.1
            published = true
        } else if numbered {
            // Only discovery may initialize a roster or publish its digest.
            // Compare fresh observations against the existing revision in
            // memory. A changed roster permits replay, never a fresh grant.
            let paths = AssistantRegistry.Paths.live
            let lock = try waiting { try PhonePrivateFile.lock(paths.lock) }
            defer { lock.release() }
            guard pin.journal != nil, var doc = try AssistantRegistry.read(paths),
                  var revision = doc.directory else { throw PhoneRequestValidity.Revoked() }
            try MachineDirectory.assign(&doc)
            let roster = try MachineDirectory.roster(doc)
            let inputs = try source.inputs(roster)
            let directory = MachineDirectory(readMain: {
                guard let proof = try? owner.prepare() else { return .unreadable }
                return .value(proof.computer)
            })
            result = try directory.project(inputs, roster: roster, revision: &revision)
            guard lock.verifyName(), try AssistantRegistry.read(paths) == doc else { throw PhoneRequestValidity.Revoked() }
            published = doc.directory == revision
        } else {
            result = try source.read()
            published = true
        }
        guard result.computer == computer, result.entries.first?.identity.key == computer,
              result.entries.count == 1 || pin.journal != nil,
              current(), try waiting(authenticate) == pin, current() else { throw PhoneRequestValidity.Revoked() }
        return Sample(directory: result, published: published, read: self, pin: pin, delivery: delivery)
    }
}

extension PhoneDirectoryRead {
    @MainActor static func adding(_ directory: ComputerDirectory, to original: ControlMessage,
                                  for inquiry: ControlMessage, context: PhoneRequestContext) throws -> ControlMessage {
        guard PhoneDiscovery.validPreparationReply(original, for: inquiry, context: context),
              directory.entries.first?.identity.key == directory.computer else { throw PhoneRequestValidity.Revoked() }
        let reply = try AssistantDiscovery.adding(directory, to: original, for: inquiry)
        guard let section = reply.value("sections")?.member("assistants"),
              section.encoded().utf8.count <= PhoneStateSnapshot.maximumBytes else { throw PhoneRequestValidity.Revoked() }
        return reply
    }

    static func safe(_ directory: ComputerDirectory, store: PickerService.Store) -> Bool {
        PickerService.safe(directory.assistantsText, store: store) && directory.entries.allSatisfy {
            PickerService.safe($0.name, store: store) && !CredentialCatalog.looksLikeCredential($0.name, store: store)
        }
    }

    /// The list for a paired phone. It is read whole under its own locks and
    /// changes nothing but its own revision. A change that runs meanwhile
    /// only delays it.
    struct Publication: Sendable {
        let pin: PhoneDiscovery.Directory
        let inquiry: PhoneInquiry
        let monitor: Task<Void, Never>?

        func publish(_ read: PhoneDirectoryRead, _ source: DirectoryObservations,
                     _ current: PhoneEnrollmentCoordinator.Current) throws -> (ComputerDirectory, PhonePermission) {
            // Startup owns the identity of the first assistant. A question
            // from a phone never creates it.
            let directory = source.lifecycle().directory
            let listing = try directory.build(initialize: false, resolving: source.inputs)
            // Asked once more when the answer is handed to the relay: a
            // phone removed meanwhile gets nothing.
            let delivery = PhonePermission(check: {
                pin.grant.validity() == .valid && read.context.validity.isValid && inquiry.transport.allows() &&
                    inquiry.pickerLaunch.currentDirectory && monitor?.isCancelled != true &&
                    !HostExitPlan.closing && !Task.isCancelled
            })
            guard current(), delivery.allows(),
                  try PhoneDirectoryRead.safe(listing, store: KeychainHelper.strictSnapshot())
            else { throw PhoneRequestValidity.Revoked() }
            return (listing, delivery)
        }
    }
}

/// Keep all file checks on the coordinator worker. Its general liveness
/// predicate also runs on the conversation actor and the relay event loop.
private struct PinnedEnrollment: PhoneEnrollmentLedger {
    let sample: PhoneDirectoryRead.Sample
    let ledger: DurablePhoneEnrollmentLedger

    func claim(_ key: PhoneEnrollmentKey, current: () -> Bool) throws -> PhoneEnrollmentClaim {
        try sample.checkEnrollment()
        return try ledger.claim(key) { current() && (try? sample.read.owner.check()) != nil }
    }

    func commit(_ key: PhoneEnrollmentKey, result: AssistantOperationResult, current: () -> Bool) throws {
        try sample.checkEnrollment()
        try ledger.commit(key, result: result) { current() && (try? sample.read.owner.check()) != nil }
    }
}
