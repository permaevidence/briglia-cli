import BrigliaLink
import Foundation

/// A phone's changes to the assistants of this computer take the same route
/// as the Mac app's: AssistantLifecycle.apply, with the phone as the caller.
extension ConversationManager {
    /// Every end is told to the phone with its real reason, so that its
    /// pending request clears. Only an outcome that could not be settled is
    /// thrown: the phone then keeps the request, and sending it again gives
    /// the stored result or finishes the work, never a second assistant.
    func changeAssistants(_ request: PhoneOperationRequest) async throws -> PhoneOperationReceipt {
        guard AssistantProfile.isDefault, phoneLink === request.service, request.association == nil,
              runMode == .full else { return try request.refusal(.unavailable) }
        let owner: DirectoryObservations.Owner
        let grant: UpgradeAuthority
        do {
            (owner, grant) = try await AssistantChanges.pause {
                let owner = try DirectoryObservations.Owner(self)
                guard try owner.runningMain() === self else { throw AssistantLifecycle.Refusal(.busy) }
                return (owner, try PhoneDiscovery.Admission.grant(request.service, request.context, request.assistant))
            }
        } catch { return try request.refusal(.busy) }
        // An update, an exit or a restart waits for this change. A memory
        // import or a wipe is refused meanwhile, but its attempt can end this
        // change as busy too; what had begun is then undone.
        guard admitAssistantsMenuOperation() else { return try request.refusal(.busy) }
        defer { endAssistantsMenuOperation() }
        let work = upgradeShutdown.begin()
        defer { upgradeShutdown.finish(work) }
        // A running extra writes its own copy of a new name. Without this
        // only that change is refused.
        var rename: AssistantLifecycle.OwnerRename?
        if request.operation.action.kind == .edit, MemberEntry.current != nil { rename = try? await owner.liveRename() }
        do {
            return try await Self.changeAssistants(request, owner: owner, grant: grant, rename: rename)
        } catch {
            // Whatever is left half done is finished or undone without the
            // phone, which may be gone. It asks again for the result.
            settleAssistantChanges()
            throw error
        }
    }

    /// After every start, and after a change whose outcome is open: it is
    /// finished or undone now, not only when somebody asks for the next one.
    /// What cannot be checked yet is looked at again: every second for a
    /// minute, then once a minute.
    func settleAssistantChanges() {
        guard AssistantProfile.isDefault, AssistantLifecycle.Journal.exists || AssistantRegistry.exists() else { return }
        let looking = assistantsSettleTries != nil
        assistantsSettleTries = 0
        guard !looking else { return }
        Task.detached(priority: .utility) { AssistantFolders.removeLeftovers() }
        Task { [weak self] in
            while let self, let tries = self.assistantsSettleTries, !self.upgradeWorkerClosing {
                self.assistantsSettleTries = tries + 1
                if tries < 60 || tries % 60 == 0 {
                    let look = await self.settleOnce()
                    if look.settled, self.assistantsSettleTries == tries + 1 { break }   // Not asked again meanwhile.
                    // After a minute, and then once an hour.
                    if let obstacle = look.obstacle, tries % 3600 == 60 {
                        print("[Assistants] earlier changes to the assistants could not be settled yet: \(obstacle)")
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self?.assistantsSettleTries = nil
        }
    }

    /// Without an obstacle it could not even look, which says nothing about
    /// a change.
    func settleOnce() async -> (settled: Bool, obstacle: String?) {
        guard let owner = try? DirectoryObservations.Owner(self), (try? owner.runningMain()) === self,
              admitAssistantsMenuOperation() else { return (false, nil) }
        defer { endAssistantsMenuOperation() }
        let work = upgradeShutdown.begin()
        defer { upgradeShutdown.finish(work) }
        if let obstacle = await Self.settleAssistantChanges(owner) { return (false, obstacle) }
        phoneLink?.assistantsChanged()   // The list may have been out of reach until now.
        return (true, nil)
    }

    /// What is in the way, for the log: never a name, a path or a key. Nil
    /// when nothing is open any more. The two do not wait for each other.
    nonisolated private static func settleAssistantChanges(_ owner: DirectoryObservations.Owner) async -> String? {
        let recorded = await settleRecorded(owner)
        let interrupted = try? await AssistantChanges.turn(until: .now() + AssistantChanges.answerSeconds) {
            try ProfileLifecycle.finishInterrupted()
        }
        return recorded ?? (interrupted == true ? nil : "one that was cut off can't be finished yet")
    }

    nonisolated private static func settleRecorded(_ owner: DirectoryObservations.Owner) async -> String? {
        guard AssistantLifecycle.Journal.exists else { return nil }
        do {
            let main: LinkPublicKey, service: AssistantLifecycle
            do {
                let source = try AssistantChanges.wait { try owner.prepare() }
                main = source.computer
                service = source.lifecycle()
            } catch MachineDirectory.Failure.missingKey {
                // After a reset of the phone link this computer has no key
                // until a phone is connected. An open change is bound to its
                // own record and not to the key, so one made up here will do.
                var entropy = SystemEntropy()
                let key = LinkSecretKey.generate(entropy: &entropy).publicKey
                main = key
                service = AssistantLifecycle(directory: MachineDirectory(readMain: { .value(key) }),
                                             inputs: { _ in throw MachineDirectory.Failure.missingKey })
            }
            let access = AssistantLifecycle.Access(computer: main, caller: .local(installation: "start", caller: "start")) { _, computer in
                do { try owner.check() } catch { throw AssistantLifecycle.Refusal(.busy) }
                return computer == main
            }
            try await AssistantChanges.turn(until: .now() + AssistantChanges.answerSeconds) {
                try service.settle(access: access)
            }
            return nil
        } catch let failure as MachineDirectory.Failure { return failure.description }
        catch { return AssistantLifecycle.code(error).rawValue }
    }

    // Off the main actor: a status answer or a chat turn may need it while
    // this change waits for a lock.
    nonisolated private static func changeAssistants(_ request: PhoneOperationRequest, owner: DirectoryObservations.Owner,
                                                     grant: UpgradeAuthority,
                                                     rename: AssistantLifecycle.OwnerRename?) async throws -> PhoneOperationReceipt {
        let op = request.operation
        let context = request.context
        let access = AssistantLifecycle.Access(computer: request.assistant, caller: .phone(context)) { caller, computer in
            guard case .phone(let current) = caller, current == context, current.validity === context.validity,
                  computer == request.assistant else { return false }
            do { try owner.check() } catch { throw AssistantLifecycle.Refusal(.busy) }
            // Read from the files, also under the lock that pairing changes
            // take: a phone removed meanwhile cannot commit.
            switch grant.validity() {
            case .valid: return true
            case .revoked: return false
            case .unknown: throw AssistantLifecycle.Refusal(.busy)
            }
        }
        var service: AssistantLifecycle
        do {
            let source = try AssistantChanges.wait { try owner.prepare() }
            // The confirmed name of a delete is compared, never stored.
            if op.action.kind != .delete {
                do { try HostAssistantCreation.screen(op, store: KeychainHelper.strictSnapshot()) }
                catch is HostAssistantCreation.Failure { return try request.refusal(.invalid) }
            }
            service = source.lifecycle()
            service.liveRename = rename
            if case .create(_, _, .some) = op.action {
                let scope = PickerService.Scope(computer: request.assistant, target: try AssistantChanges.wait { try source.creationPrimary() })
                let picker = PickerService(current: { scope }, authorized: { $0 == scope && $1 == grant },
                                           pairingValid: { $0.validity() != .revoked })
                service.choose = try picker.creationChoice(
                    access: .phone(scope: scope, authority: grant, context: context), for: access)
            }
        } catch { return try request.refusal(AssistantLifecycle.code(error)) }
        return request.receipt(try await service.settled(op, access: access))
    }
}
