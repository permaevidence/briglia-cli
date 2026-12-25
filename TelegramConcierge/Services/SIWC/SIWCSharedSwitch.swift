import Foundation

/// One confirmation for the machine store. Only the names and the opaque
/// comparison value leave the decision here. Never accept a caller's roster.
enum SIWCSharedSwitch {
    struct Proposal: Equatable {
        let names: [String]
        let confirmation: String
    }

    static let refusal = SIWCError(.local, "Check the shared ChatGPT account and the affected assistants, then confirm the switch again.")

    /// Somebody else uses the list of assistants, or the settings of one of
    /// them, just now. Nothing was decided.
    struct RosterBusy: Error {}

    /// Pin displayed names through the synchronous decision and pointer
    /// write. Never wait for the registry while holding the SIWC lock: the
    /// caller gives that lock back before it tries again.
    /// Main's exclusive secrets lock already excludes all extra writers.
    /// An extra only holds main shared, so pin its peers separately.
    static func withRosterLocked<T>(_ body: () throws -> T) throws -> T {
        var decides = false
        do {
            return try AssistantRegistry.withExclusiveAccess(.live, waitSeconds: 0) {
                var peers: [ProfileFileLock] = []
                defer { for lock in peers { lock.release() } }
                if AssistantProfile.isExtra {
                    guard var doc = try AssistantRegistry.read(.live) else { throw refusal }
                    try MachineDirectory.assign(&doc)
                    for row in doc.records where row.name != AssistantProfile.defaultName && row.name != AssistantProfile.selectedName {
                        let url = AssistantProfile.extraConfigRoot(row.name).appendingPathComponent("secrets.lock")
                        switch ProfileFileLock.take(url, shared: true) {
                        case .acquired(let lock): peers.append(lock)
                        case .busy: throw RosterBusy()
                        case .failed: throw refusal
                        }
                    }
                }
                decides = true
                return try body()
            }
        } catch let error as AssistantRegistry.RegistryError where error.isBusy && !decides { throw RosterBusy() }
    }

    static func proposal(store: SIWCStore = .resolved()) throws -> Proposal {
        do {
            guard let regs = try store.readRegistrations(), let file = try store.readTokens() else { throw refusal }
            return try proposal(store: store, registrations: regs, file: file)
        } catch { throw refusal }
    }

    /// Use the same registration snapshot as the local account display.
    /// A definitely expired attempt can be superseded by beginPending.
    /// The writer still requires the pending marker to be gone at commit.
    static func proposal(store: SIWCStore, registrations: SIWCRegistrationsFile, file: SIWCTokenFile) throws -> Proposal {
        let expired = file.pendingExpiresAt.map { $0 <= store.nowSeconds } ?? false
        return try snapshot(store, registrations, file, allowExpiredPending: expired).proposal
    }

    /// One digest per eligible profile, including its immutable incarnation
    /// and exact saved binding. No names, subjects or credential material.
    struct Receipt: Codable, Equatable {
        let members: [String]
        let generation: String
        let mac: String
    }

    private static func member(_ row: AssistantRegistry.Record, _ binding: ChatGPTRoute.Selection) throws -> String {
        RuntimeFS.sha256(try SIWCStore.encode([row.name, row.generation, binding.registrationFingerprint,
                                             binding.identityFingerprint, binding.generation]))
    }

    private static func seal(_ store: SIWCStore, _ domain: String, _ fields: [String]) throws -> String {
        guard store.directory.standardizedFileURL.path == SubscriptionSharing.machineStoreDirectory.standardizedFileURL.path,
              let key = try store.integrityKey(create: false) else { throw refusal }
        return SIWCStore.mac(key, "siwc-shared-" + domain, try SIWCStore.encode([store.directory.standardizedFileURL.path] + fields))
    }

    private static func receipt(_ store: SIWCStore, _ target: ChatGPTRoute.Selection,
                                _ mark: SIWCEffectMark, _ members: [String]) throws -> Receipt {
        let fields = [target.registrationFingerprint, target.identityFingerprint, target.generation, mark.attempt, mark.effectId]
        return Receipt(members: members, generation: target.generation, mac: try seal(store, "active-v1", fields + members))
    }

    private static func approved(_ store: SIWCStore, _ regs: SIWCRegistrationsFile,
                                 _ target: ChatGPTRoute.Selection, signedOut: Bool = false) -> [String] {
        guard let proof = regs.sharedSwitch, let mark = regs.activeLastEffect,
              signedOut || proof.generation == target.generation, proof.members.count <= AssistantProfile.maxProfiles,
              proof.members.allSatisfy(SIWCStore.wellFormedMAC) else { return [] }
        // A tombstone rotates the generation. Only a new explicit activation
        // can carry forward the old membership across that gap. Capture must
        // always match the live generation.
        let previous = ChatGPTRoute.Selection(registrationFingerprint: target.registrationFingerprint,
                                             identityFingerprint: target.identityFingerprint, generation: proof.generation)
        guard let checked = try? receipt(store, previous, mark, proof.members),
              SIWCJWT.constantTimeEqual(checked.mac, proof.mac) else { return [] }
        return proof.members
    }

    /// Read-only for readiness and pickers. A request still has to recheck
    /// its own actual selection under the secrets lock at operation start.
    static func permits(_ selection: ChatGPTRoute.Selection, store: SIWCStore,
                        registrations: SIWCRegistrationsFile, file: SIWCTokenFile) -> Bool {
        guard registrations.sharedSwitch != nil, file.pendingLogin == nil,
              let target = active(registrations, file),
              var doc = try? AssistantRegistry.read(.live), (try? MachineDirectory.assign(&doc)) != nil,
              let row = doc.record(AssistantProfile.selectedName),
              row.state == "active", MemberEntry.generation == nil || MemberEntry.generation == row.generation,
              let digest = try? member(row, selection) else { return false }
        return approved(store, registrations, target).contains(digest)
    }

    private static func active(_ regs: SIWCRegistrationsFile, _ file: SIWCTokenFile) -> ChatGPTRoute.Selection? {
        guard let id = regs.active, let registration = regs.registration(id), let record = file.record(id) else { return nil }
        return .init(registrationFingerprint: SIWCEndpoint.registrationFingerprint(clientId: id),
                     identityFingerprint: SIWCEndpoint.identityFingerprint(clientId: id, sub: registration.sub),
                     generation: record.generation)
    }

    /// Includes stopped assistants and saved SIWC choices behind a different
    /// active provider. No legacy, unbound or own-store choice is converted.
    private static func snapshot(_ store: SIWCStore, _ regs: SIWCRegistrationsFile,
                                 _ file: SIWCTokenFile, allowExpiredPending: Bool = false) throws -> (proposal: Proposal, members: [String]) {
        guard var doc = try AssistantRegistry.read(.live), let dirs = SIWCHost.Paths.liveStoreDirectories(),
              let caller = doc.record(AssistantProfile.selectedName),
              MemberEntry.generation == nil || MemberEntry.generation == caller.generation,
              let target = active(regs, file), let id = regs.active, let record = file.record(id),
              file.pendingLogin == nil || allowExpiredPending,
              SIWCStore.bindingProblem(record, registration: regs.registration(id), key: try store.integrityKey(create: false)) == nil
        else { throw refusal }
        try MachineDirectory.assign(&doc)
        let roster = try MachineDirectory.roster(doc)
        guard Set(dirs.dropFirst().map(\.lastPathComponent)) == Set(roster.members.dropFirst().map(\.id)) else { throw refusal }
        let prior = approved(store, regs, target, signedOut: record.identity == nil && record.tokens == nil)
        var fields = [caller.name, target.registrationFingerprint, target.identityFingerprint, target.generation,
                      SIWCRecordEvidence.mark(regs.activeLastEffect) ?? ""]
        var names: [String] = [], members: [String] = []
        for person in roster.members {
            let main = person.id == AssistantProfile.defaultName
            let root = main ? ProviderAccounts.mainRoot : AssistantProfile.extraConfigRoot(person.id)
            guard RuntimeFS.kind(root.path) == .directory else { throw refusal }
            let stored = try ProviderAccounts.read(root)
            let scope = stored[SubscriptionSharing.scopeKey] ?? "shared"
            guard scope == "shared" || (scope == "own" && !main && person.id != caller.name) else { throw refusal }
            fields += [person.id, person.generation, person.name, scope]
            guard scope == "shared", SIWCSelection.selectsSIWC(stored) else {
                // Include the initiator in the confirmation even when it
                // has no SIWC selection. This grants no rebind permission.
                if person.id == caller.name { names.append(person.name) }
                fields += ["excluded", ""]
                continue
            }
            let selected = ChatGPTRoute.isSIWCSelected(stored: stored)
            guard let binding = SIWCSelection.binding(stored), let row = doc.record(person.id) else { throw refusal }
            if selected, ChatGPTRoute.resolve(stored: stored) != .siwc(binding) { throw refusal }
            let digest = try member(row, binding)
            guard binding.sameIdentity(as: target) || prior.contains(digest) else { throw refusal }
            fields += [selected ? "active" : "saved", digest]
            members.append(digest)
            names.append(person.name)
        }
        return (Proposal(names: names, confirmation: try seal(store, "proposal-v1", fields)), members)
    }

    /// Seal the displayed evidence to the exact post-save target for the
    /// waiting slot. A newer publication also invalidates a deferred switch.
    static func approval(_ confirmation: String, store: SIWCStore, op: SIWCSettingsOp, file: SIWCTokenFile) throws -> String {
        guard let save = file.record(op.clientId)?.lastEffect, save.attempt == file.lastAttempt else { throw refusal }
        return try seal(store, "activation-v1", [confirmation, op.registrationFingerprint, op.identityFingerprint,
                                                 op.projectedGeneration, save.attempt, save.effectId])
    }

    /// Writer only, under the sharing, SIWC, registry and settings locks.
    static func decide(_ op: SIWCSettingsOp, store: SIWCStore, regs: SIWCRegistrationsFile,
                       file: SIWCTokenFile, mark: SIWCEffectMark) throws -> Receipt? {
        let target = ChatGPTRoute.Selection(registrationFingerprint: op.registrationFingerprint,
                                           identityFingerprint: op.identityFingerprint, generation: op.projectedGeneration)
        if op.kind == .sharedSwitch {
            guard let authorization = op.switchApproval, regs.active != op.clientId, op.replacementId == nil,
                  file.record(op.clientId)?.staged == nil else { throw refusal }
            let current = try snapshot(store, regs, file)
            let expected = try approval(current.proposal.confirmation, store: store, op: op, file: file)
            guard SIWCJWT.constantTimeEqual(authorization, expected) else { throw refusal }
            return try receipt(store, target, mark, current.members)
        }
        guard op.switchApproval == nil else { throw refusal }
        if regs.active == op.clientId {
            // Renewal of the same verified login retains exactly the
            // outstanding approvals, including assistants still stopped.
            guard let old = active(regs, file), old.sameIdentity(as: target) else { return nil }
            let record = file.record(op.clientId)
            let members = approved(store, regs, old, signedOut: record?.identity == nil && record?.tokens == nil)
            return members.isEmpty ? nil : try receipt(store, target, mark, members)
        }
        if regs.active != nil, store.directory.standardizedFileURL.path == SubscriptionSharing.machineStoreDirectory.standardizedFileURL.path {
            guard try !requiresConfirmation() else { throw refusal }
        }
        return nil
    }

    static func requiresConfirmation() throws -> Bool {
        guard let dirs = SIWCHost.Paths.liveStoreDirectories() else { throw refusal }
        if dirs.count > 1 { return true }
        guard var doc = try AssistantRegistry.read(.live) else { return false }
        try MachineDirectory.assign(&doc)
        return try MachineDirectory.roster(doc).members.count > 1
    }
}
