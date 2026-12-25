import ArgumentParser
import BrigliaLink
import Foundation

extension AssistantLifecycle {
    /// The socket adapter must admit this exact lease, verify its own old
    /// spelling and key, and keep the writer reserved during publish(). It
    /// then reconciles its mirror from the registry before releasing it.
    /// No adapter can assert success: the directory witness is required.
    struct Rename {
        let operation: AssistantOperation
        let member: Directory.Member
        let lease: MemberLeases.Entry
        let transaction: String
        let receipt: Receipt
        let trail: Trail
        let permit = LiveRename.Permit()

        fileprivate init(_ op: AssistantOperation, _ member: Directory.Member,
                         _ lease: MemberLeases.Entry, _ receipt: Receipt, _ trail: Trail) {
            self.trail = trail
            operation = op
            self.member = member
            self.lease = lease
            transaction = receipt.transaction
            self.receipt = receipt
        }
    }
    typealias OwnerRename = (Rename, () throws -> Void) async throws -> Void

    struct EditCommit {
        let record: Receipt
        let check: (Document) throws -> Void

        func publish(original: Document, candidate: Document, solo: Bool, name: String?) throws {
            let paths = Registry.Paths.live
            var changed = candidate
            let witness = record.witness(.applied)
            changed.lifecycle = witness
            guard changed.directory?.number == record.base + 1 else { throw Refusal(.stale) }
            let main = record.profile == AssistantProfile.defaultName
            if solo {
                guard main else { throw Refusal(.stale) }
                let bytes = try Directory.encodedSolo(changed, pendingName: name)
                var held = false
                defer { if held { UpgradeAuthority.publication.unlock() } }
                try PrivateStorage.writeAtomicallyPhased(bytes, to: paths.firstAssistant, mode: 0o600) {
                    try AssistantChanges.wait { held = try Publication.locked { try check(original) } }
                }
                UpgradeAuthority.publication.unlock()
                held = false
                if let spelling = record.spelling {
                    try Directory.finishSoloName(paths, witness: witness, generation: record.main,
                                                 revision: record.base + 1, spelling: spelling)
                }
                return
            }
            // The registry spelling is authoritative. Only the owner writes
            // its own mirror. A crash after publication follows the existing
            // startup reconciliation rule, including for offline extras.
            try Publication { _ in try check(original) }.write(changed, paths)
            if main, let name {
                try KeychainHelper.save(key: KeychainHelper.assistantNameKey, value: name)
            }
        }
    }

    private static func verifyRenameWorker(_ owner: MemberLeases.Entry, _ record: Receipt) throws {
        guard let side = owner.sidecar, try users(record) == [owner], upToDate(side), ProfileLifecycle.validated(side),
              UnleasedInstances.probe(AssistantProfile.extraDataRoot(record.profile)) == .held,
              UnleasedInstances.holderPid(AssistantProfile.extraDataRoot(record.profile)) == side.pid
        else { throw Refusal(.busy) }
    }

    func edit(_ op: AssistantOperation, _ access: Access, _ record: Receipt, _ journal: Journal,
              _ view: ComputerDirectory, _ name: String?, _ character: AssistantCharacter?,
              observed: [MemberLeases.Entry]?) async throws {
        guard let old = view.entries.first(where: { $0.identity == op.target }) else { throw Refusal(.stale) }
        if liveRename != nil, name != nil, !op.target.isMain, observed == nil { throw Refusal(.busy) }
        let member = Directory.Member(id: record.profile, generation: record.generation, name: old.name, character: old.character)
        trail.at("installed program")
        let admission = try AssistantChanges.wait { try FirstAddAdmission() }
        defer { withExtendedLifetime(admission) {} }
        if record.liveWorker == nil {
            try admission.verifyImage()
        } else {
            // Both running processes pin the installed inode. Do not start
            // a probe process or wait for a child on this path.
            try admission.checkRecordedInstallation()
        }
        try AssistantChanges.wait { try authorize(access) }
        func publish(_ owner: MemberLeases.Entry?, permit: LiveRename.Permit? = nil) throws {
            trail.at("publication")
            let commit = EditCommit(record: record) { original in
                try checkpoint(.beforePublication)
                try admission.verify()
                try journal.verify(record)
                if let owner {
                    try Self.verifyRenameWorker(owner, record)
                } else if name != nil {
                    guard op.target.isMain, try directory.readName().utf8.elementsEqual(old.name.utf8)
                    else { throw Refusal(.stale) }
                }
                try validate(op, access, original)
                if let permit {
                    try permit.validate(original)
                    try access.check()
                    try permit.connected()
                }
            }
            try directory.change(profile: member.id, name: name, character: character, expected: member,
                                 revision: record.base, mode: .assistant, lifecycle: commit,
                                 save: { _ in throw Refusal(.unavailable) })
        }

        guard name != nil, !op.target.isMain else { return try publish(nil) }
        let users = try Self.users(record)
        if let observed, users != observed { throw Refusal(.busy) }
        if let worker = users.first {
            guard users.count == 1, worker.isAssistant, let side = worker.sidecar else { throw Refusal(.busy) }
            guard Self.upToDate(side) else { throw Refusal(.restartFirst) }
            guard let liveRename else { throw Refusal(.busy) }
            // It can be busy for a moment: a settings save, or the start of
            // its phone link. Until the publication begins nothing has
            // happened, so the same worker may be asked again.
            let deadline = DispatchTime.now() + AssistantChanges.lockSeconds
            var begun = false
            while true {
                let request = Rename(op, member, worker, record, trail)
                do {
                    try await liveRename(request) {
                        begun = true
                        try publish(worker, permit: request.permit)
                    }
                    return
                } catch let refusal as Refusal {
                    guard refusal.code == .busy, !begun, DispatchTime.now() < deadline else { throw refusal }
                }
                try await Task.sleep(nanoseconds: 100_000_000)
                try AssistantChanges.wait {
                    try Self.requireMatch(op, current(access))
                    guard try Self.users(record) == [worker] else { throw Refusal(.stale) }
                }
            }
        } else {
            trail.at("rename while off")
            guard UnleasedInstances.probe(AssistantProfile.extraDataRoot(member.id)) == .free else { throw Refusal(.busy) }
            try AssistantChanges.wait { try authorize(access) }
            try offlineRename(record) { try publish($0) }
        }
    }

    /// The same installed binary takes a normal member lease and a private
    /// instance lock in the selected extra. It never receives a requested
    /// name, settings or credentials. EOF aborts the rendezvous. No registry
    /// or settings lock is held during either process wait.
    func offlineRename(_ record: Receipt, recovering: Bool = false,
                       publish: (MemberLeases.Entry) throws -> Void) throws {
        let child = Process()
        child.executableURL = UpgradeService.executableURL
        child.arguments = ["--profile", record.profile, ProfileNameMirrorCommand.verb, record.generation,
                           record.transaction, record.slot, recovering ? "recover" : "prepare"]
        var environment = HostContext.independentEnvironment()
        environment.removeValue(forKey: AssistantProfile.environmentKey)
        environment.removeValue(forKey: Supervisor.supervisedKey)
        environment.removeValue(forKey: ExtrasRunner.workerKey)
        environment[AssistantProfile.experimentalKey] = "1"
        child.environment = environment
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        let pipe = input.fileHandleForWriting
        defer {
            try? pipe.close()
            child.waitUntilExit()
        }
        guard try output.fileHandleForReading.read(upToCount: 1) == Data([1]),
              let worker = try Self.users(record).first, worker.sidecar?.pid == child.processIdentifier,
              worker.sidecar?.sessionKind == ProfileNameMirrorCommand.verb, !worker.isAssistant
        else { throw Refusal(.busy) }
        try publish(worker)
        try pipe.write(contentsOf: Data([1]))
        guard try output.fileHandleForReading.read(upToCount: 1) == Data([2]) else { throw Refusal(.unavailable) }
    }
}

/// Internal owner of the offline mirror. This cannot initiate an edit or
/// supply a value. Even a direct invocation can only reconcile a matching
/// published generation, using the existing selected-profile setter.
struct ProfileNameMirrorCommand: ParsableCommand {
    static let verb = "__profile-name-mirror"
    static let configuration = CommandConfiguration(commandName: verb, shouldDisplay: false)
    @Argument var generation: String
    @Argument var transaction: String
    @Argument var slot: String
    @Argument var mode: String

    func run() throws {
        guard AssistantProfile.isExtra, MemberEntry.generation == generation, MachineDirectory.validGeneration(transaction),
              let member = MemberEntry.current, member.verifiesCurrentProcess(),
              member.sidecar.sessionKind == Self.verb else { throw ExitCode(2) }
        let profile = AssistantProfile.selectedName
        let folder = AssistantRegistry.Paths.live.machine.appendingPathComponent("assistant-operations")
        let dir = try AssistantLifecycle.Journal.forReading()
        guard ProfileFileLock.probe(folder.appendingPathComponent("operations.lock")) == .live,
              let record = try AssistantLifecycle.Journal.read(slot, in: dir), record.transaction == transaction,
              record.profile == profile, record.generation == generation, record.kind == "edit",
              record.code == nil, let spelling = record.spelling else { throw ExitCode(2) }
        guard case .admitted(let replacement) = MemoryReplacementLock.shared(waitSeconds: 0) else { throw ExitCode(2) }
        defer { replacement.release() }
        let lease = try InstanceLease.acquire(label: Self.verb, plainFileOnly: true).get()
        defer { lease.release() }
        // Do not race recovery of an interrupted settings write.
        if try SettingsPendingStore.presence() {
            guard try SettingsPendingStore.read().attempts.isEmpty else { throw ExitCode(2) }
        }
        guard let before = try AssistantRegistry.read(.live),
              before.record(AssistantProfile.defaultName)?.generation == record.main,
              let row = before.record(profile), row.state == "active", row.generation == generation
        else { throw ExitCode(2) }
        if mode == "recover" {
            guard before.lifecycle == record.witness(.applied), RuntimeFS.sha256(Data(row.displayName.utf8)) == spelling
            else { throw ExitCode(2) }
        } else {
            guard mode == "prepare", before.directory?.number == record.base,
                  try AssistantName.strictCurrent().utf8.elementsEqual(row.displayName.utf8) else { throw ExitCode(2) }
        }
        switch PhoneLinkKeyStore.secretStore.publicIdentity() {
        case .absent where record.knownKey == nil: break
        // The list had no key when this assistant has not run since 0.2.86.
        case .value(let identity) where record.knownKey == nil || identity.hex == record.knownKey: break
        default: throw ExitCode(2)
        }
        try FileHandle.standardOutput.write(contentsOf: Data([1]))
        // A dead parent closes the pipe. The witness alone decides whether
        // the owner must still finish mirroring an already committed edit.
        _ = try FileHandle.standardInput.read(upToCount: 1)
        guard lease.verifiesOwner(),
              member.verifiesCurrentProcess(), let doc = try AssistantRegistry.read(.live),
              doc.lifecycle == record.witness(.applied), let revision = doc.directory?.number, revision > record.base,
              doc.record(AssistantProfile.defaultName)?.generation == record.main,
              let updated = doc.record(profile), updated.generation == generation, updated.state == "active",
              RuntimeFS.sha256(Data(updated.displayName.utf8)) == spelling
        else { throw ExitCode(2) }
        if case .unavailable = AssistantName.reconcile() { throw ExitCode(2) }
        try FileHandle.standardOutput.write(contentsOf: Data([2]))
    }
}
