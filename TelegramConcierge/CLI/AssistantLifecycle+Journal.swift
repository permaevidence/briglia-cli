import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension AssistantLifecycle {
    /// One file per caller and op_id. Only hashes of caller, op_id and
    /// canonical body are stored. No names, settings, command or reply text.
    /// The transaction UUID also pins the provisional/removal lease.
    struct Receipt: Codable, Equatable {
        let slot: String
        let body: String
        let computer: String
        let main: String
        let profile: String
        let generation: String
        let base: Int64
        let kind: String
        let transaction: String
        var spelling: String? = nil
        var knownKey: String? = nil
        // A live decision must never be retried through the offline helper,
        // even if the original worker has exited by the time we recover.
        var liveWorker: String? = nil
        var code: String? = nil

        static func spelling(for op: AssistantOperation) -> String? {
            switch op.action {
            case .edit(let name?, _), .delete(let name): return RuntimeFS.sha256(Data(name.utf8))
            default: return nil
            }
        }

        var proof: String {
            let parts = [slot, body, computer, main, profile, generation, String(base), kind, transaction,
                         spelling ?? "", knownKey ?? ""]
            let binding = liveWorker.map { ["live", $0] } ?? []
            return RuntimeFS.sha256(Data((parts + binding).joined(separator: "/").utf8))
        }

        func witness(_ phase: Witness.Phase) -> Witness {
            let digest = RuntimeFS.sha256(Data((proof + "/" + phase.rawValue).utf8))
            return Witness(slot: slot, proof: digest, transaction: transaction, phase: phase)
        }
    }

    /// The registry (or first-assistant file) carries just the most recent
    /// publication witness. It survives unrelated settings and legacy edits.
    /// Before replacing it, flush the corresponding terminal receipt. Thus
    /// either side of a crash has positive evidence, even after id reuse.
    struct Witness: Codable, Equatable {
        enum Phase: String, Codable { case adding, stopping, erasing, applied }
        let slot: String
        let proof: String
        let transaction: String
        let phase: Phase
    }

    struct Journal {
        let dir: HostDir
        let lock: ProfileFileLock
        let replacement: ProfileFileLock

        init(create: Bool = true) throws {
            guard case .admitted(let read) = MemoryReplacementLock.shared(waitSeconds: AssistantChanges.lockSeconds)
            else { throw Refusal(.busy) }
            replacement = read
            let parent = try UpgradeFiles.folder(Registry.Paths.live.machine, create: create)
            let opened = try Self.open(in: parent, create: create, waitSeconds: AssistantChanges.lockSeconds)
            dir = opened.dir
            lock = opened.lock
        }

        static func open(in parent: HostDir, create: Bool,
                         waitSeconds: Double = 0) throws -> (dir: HostDir, lock: ProfileFileLock) {
            let dir = try UpgradeIntentStore.live.child(parent, "assistant-operations", create: create)
            dir.requireSingleLink = true
            let file = Registry.Paths.live.machine.appendingPathComponent("assistant-operations/operations.lock")
            switch UpgradeFiles.take(file, in: dir, waitSeconds: waitSeconds, create: create, shared: false) {
            case .acquired(let held): return (dir, held)
            case .busy: throw Refusal(.busy)
            case .failed: throw Refusal(.unavailable)
            }
        }

        func slot(_ op: AssistantOperation, _ access: Access) throws -> String {
            try Self.slot(op, caller: access.caller, computer: access.computer)
        }

        static func slot(_ op: AssistantOperation, caller: Caller, computer: LinkPublicKey) throws -> String {
            let fields = try caller.scope(computer) + [computer.hex, op.operationID]
            return RuntimeFS.sha256(Data(LinkJSON.array(fields.map(LinkJSON.string)).encoded().utf8))
        }

        /// The journal's folder for a look without its lock. Like a change,
        /// it accepts no link in the place of `machine`.
        static func forReading() throws -> HostDir {
            let machine = try UpgradeFiles.folder(Registry.Paths.live.machine, create: false)
            let dir = try UpgradeIntentStore.live.child(machine, "assistant-operations", create: false)
            dir.requireSingleLink = true
            return dir
        }

        /// Read without the journal's lock: its files are replaced whole.
        static func standing(_ op: AssistantOperation, caller: Caller, computer: LinkPublicKey) -> Standing {
            let machine = Registry.Paths.live.machine
            var info = stat()
            if lstat(machine.appendingPathComponent("assistant-operations").path, &info) != 0 {
                return errno == ENOENT ? .absent : .unknown
            }
            do {
                let slot = try slot(op, caller: caller, computer: computer)
                guard let record = try read(slot, in: forReading()) else { return .absent }
                guard let saved = record.code else { return .open }
                return Code(rawValue: saved).map(Standing.closed) ?? .unknown
            } catch { return .unknown }
        }

        func close() {
            lock.release()
            replacement.release()
        }

        private struct Stored: Codable {
            let record: Receipt
            let digest: String
        }

        static func encoded(_ record: Receipt) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let stored = Stored(record: record, digest: RuntimeFS.sha256(try encoder.encode(record)))
            return try encoder.encode(stored)
        }

        func read(_ slot: String) throws -> Receipt? {
            guard lock.verifyName() else { throw Refusal(.unavailable) }
            return try Self.read(slot, in: dir)
        }

        static func read(_ slot: String, in dir: HostDir) throws -> Receipt? {
            guard slot.utf8.count == 64, LinkHex.decode(slot) != nil, dir.stillNamed() else { throw Refusal(.unavailable) }
            switch dir.read(slot + ".json") {
            case .absent: return nil
            case .notKnown: throw Refusal(.unavailable)
            case .value(let data):
                let record = try JSONDecoder().decode(Stored.self, from: data).record
                guard record.slot == slot, try encoded(record) == data, Directory.validGeneration(record.transaction),
                      Directory.validGeneration(record.main), AssistantProfile.isValidName(record.profile),
                      record.body.utf8.count == 64, LinkHex.decode(record.body) != nil,
                      0 < record.base, record.base <= 9_007_199_254_740_991,
                      ["create", "edit", "delete"].contains(record.kind) else { throw Refusal(.unavailable) }
                if let worker = record.liveWorker {
                    guard record.kind == "edit", record.spelling != nil, Directory.validGeneration(worker),
                          AssistantProfile.isUsableExtraName(record.profile),
                          Directory.validGeneration(record.generation) else { throw Refusal(.unavailable) }
                }
                return record
            }
        }

        /// Both paths use the same allocation, owner observation and pending
        /// write. The ordinary apply path still authorizes after sampling.
        func begin(_ op: AssistantOperation, _ view: ComputerDirectory, slot: String, body: String, sampleOwner: Bool,
                   authorize: () throws -> Void) throws -> (Receipt, [MemberLeases.Entry]?) {
            guard let main = view.entries.first?.identity, let base = op.revision else { throw Refusal(.unavailable) }
            let adding = op.action.kind == .create
            let profile = adding ? "a-" + String(HostContext.newInstanceID().prefix(22)) : op.target.id
            // Invalid target tokens are covered by the body digest. Never
            // copy an arbitrary request token into the private journal.
            let generation = adding ? UUID().uuidString.lowercased()
                : (Directory.validGeneration(op.target.generation) ? op.target.generation : "")
            let spelling = Receipt.spelling(for: op)
            var record = Receipt(slot: slot, body: body, computer: view.computer.hex, main: main.generation,
                                 profile: profile, generation: generation, base: base, kind: op.action.kind.rawValue,
                                 transaction: UUID().uuidString.lowercased(), spelling: spelling,
                                 knownKey: op.target.key?.hex)
            var observed: [MemberLeases.Entry]?
            if sampleOwner, op.action.kind == .edit, spelling != nil, !op.target.isMain,
               view.entries.contains(where: { $0.identity == op.target }) {
                // Preserve an inconclusive first observation through journal
                // admission. It must consume this ID without attempting an
                // offline rename, even if a subsequent probe looks clear.
                observed = try? AssistantLifecycle.users(record)
                record.liveWorker = observed?.first?.uuid
            }
            try authorize()
            try write(record)
            return (record, observed)
        }

        func write(_ record: Receipt) throws {
            var pending = record
            pending.code = nil
            guard try read(record.slot) == (record.code == nil ? nil : pending) else { throw Refusal(.unavailable) }
            try dir.replace(record.slot + ".json", with: Self.encoded(record), validate: {})
        }

        func finish(_ record: Receipt, _ code: Code) throws {
            if let stored = record.code {
                guard stored == code.rawValue, dir.flush() else { throw Refusal(.unavailable) }
                return
            }
            var completed = record
            completed.code = code.rawValue
            try write(completed)
        }

        func verify(_ record: Receipt) throws {
            guard record.code == nil, try read(record.slot) == record else { throw Refusal(.unavailable) }
        }

        /// Whether any change was ever requested on this computer.
        static var exists: Bool {
            var info = stat()
            return lstat(folder.path, &info) == 0
        }

        private static var folder: URL { Registry.Paths.live.machine.appendingPathComponent("assistant-operations") }

        /// Requests without an end result. One that cannot be read just now
        /// is left to its own repetition.
        func unfinished() throws -> [Receipt] {
            guard lock.verifyName(), dir.stillNamed() else { throw Refusal(.unavailable) }
            return try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).compactMap { name in
                guard name.hasSuffix(".json"), let record = try? read(String(name.dropLast(5))),
                      record.code == nil else { return nil }
                return record
            }
        }
    }

    func replay(_ record: Receipt, _ op: AssistantOperation, _ access: Access,
                _ journal: Journal, _ view: ComputerDirectory) throws -> Result {
        guard record.main == view.entries.first?.identity.generation, record.computer == view.computer.hex,
              record.base == op.revision, record.kind == op.action.kind.rawValue,
              record.body == RuntimeFS.sha256(Data(op.json.encoded().utf8)),
              try journal.slot(op, access) == record.slot else { throw Refusal(.stale) }
        try authorize(access)
        // No witness after recovery means a prepared request never published.
        // Consume its ID without repeating any work or allocating a new row.
        if record.code == nil { try journal.finish(record, .failed) }
        guard let code = Code(rawValue: record.code ?? "failed"), code != .pending else { throw Refusal(.unavailable) }
        guard code == .applied else { return try Result(for: op, code: code) }
        let revision = record.base + 1
        guard view.revision >= revision, Directory.validGeneration(record.generation) else { throw Refusal(.stale) }
        let created = op.action.kind == .create
        let identity = created ? try AssistantIdentity(id: record.profile, generation: record.generation, key: nil) : op.target
        guard record.profile == identity.id, record.generation == identity.generation else { throw Refusal(.stale) }
        let same = view.entries.first { $0.identity.generation == identity.generation }
        if let same {
            guard op.action.kind != .delete, same.identity.id == identity.id,
                  identity.key == nil || same.identity.key == identity.key else { throw Refusal(.stale) }
        } else if op.action.kind != .delete &&
                    (view.revision == revision || view.entries.contains(where: { $0.identity.id == identity.id })) {
            throw Refusal(.stale)
        }
        try authorize(access)
        return try Result(for: op, code: .applied, resolved: identity, revision: revision)
    }

    func document() throws -> Document {
        let paths = directory.paths
        if let doc = try Registry.read(paths) { return doc }
        let identity = try Directory.identityLock(paths)
        defer { identity.release() }
        if let doc = try Registry.read(paths) { return doc }
        return try Directory.solo(paths, name: directory.readName(), initialize: false)
    }

    /// Only finish decisions already authorized and durably recorded.
    func recover(access: Access) async throws {
        do {
            try AssistantChanges.wait { try authorize(access) }
            let journal = try Journal()
            defer { journal.close() }
            try AssistantChanges.wait { try recover(journal, access) }
            _ = try AssistantChanges.wait { try current(access) }
        } catch { throw Refusal(Self.code(error)) }
    }

    /// After a start. The last change is finished or undone, and every other
    /// request still open never got as far as a change: it ends as failed.
    /// So a repeated request finds its answer, whoever repeats it.
    func settle(access: Access) throws {
        try AssistantChanges.wait { try authorize(access) }
        let journal = try Journal()
        defer { journal.close() }
        try AssistantChanges.wait { try recover(journal, access) }
        let last = try AssistantChanges.wait { try document() }.lifecycle
        for record in try journal.unfinished() where record.slot != last?.slot {
            try AssistantChanges.wait { try repairFailure(record, journal, .failed) }
        }
    }

    func recover(_ journal: Journal, _ access: Access, mirrored: Bool = false) throws {
        let paths = directory.paths
        if let pending = try Directory.pendingSolo(paths) {
            let identity = try Directory.identityLock(paths)
            defer { identity.release() }
            guard let edit = try journal.read(pending.slot), edit.witness(.applied) == pending,
                  edit.kind == "edit", edit.generation == edit.main,
                  edit.profile == AssistantProfile.defaultName, let spelling = edit.spelling
            else { throw Refusal(.unavailable) }
            try authorize(access)
            try Directory.finishSoloName(paths, witness: pending, generation: edit.main,
                                         revision: edit.base + 1, spelling: spelling)
            try mainMirrored?(spelling)
        }
        let doc = try document()
        guard let witness = doc.lifecycle else { return }
        // The witness binds its record. The computer's key may be another
        // one by now, after a reset of the phone link: an old change must
        // still settle, and never block a new one.
        let record: Receipt
        let clock: Directory.Revision
        do {
            guard let saved = try journal.read(witness.slot), witness == saved.witness(witness.phase),
                  saved.main == doc.record(AssistantProfile.defaultName)?.generation,
                  Directory.validGeneration(saved.generation), let number = doc.directory else { throw Refusal(.unavailable) }
            record = saved
            clock = number
        } catch where witness.phase == .applied && !AssistantChanges.passing(error) {
            // A change that took place needs its record no longer. After a
            // backup of only one of the two folders it can be missing.
            return
        }
        try authorize(access)
        switch witness.phase {
        case .applied:
            guard clock.number > record.base else { throw Refusal(.unavailable) }
            guard record.code == nil else {
                guard record.code == Code.applied.rawValue, journal.dir.flush() else { throw Refusal(.unavailable) }
                return
            }
            try PrivateStorage.fsyncDirectory(Registry.exists() ? directory.paths.root.path : directory.paths.machine.path)
            if record.kind == "delete" { try? AssistantRoom.reconcile() }
            if record.kind == "edit", record.profile == AssistantProfile.defaultName, Registry.exists(),
               let spelling = record.spelling {
                if case .unavailable = AssistantName.reconcile() { throw Refusal(.unavailable) }
                try mainMirrored?(spelling)
            }
            if !mirrored, record.liveWorker == nil, record.kind == "edit", record.spelling != nil,
               AssistantProfile.isUsableExtraName(record.profile),
               let row = doc.record(record.profile), row.generation == record.generation,
               RuntimeFS.sha256(Data(row.displayName.utf8)) == record.spelling,
               try Self.users(record).isEmpty {
                let admission = try FirstAddAdmission()
                defer { withExtendedLifetime(admission) {} }
                try admission.verifyImage()
                try authorize(access)
                // If it can't take the name now, because its settings need
                // to be repaired first, say, it does so at its next start.
                try? offlineRename(record, recovering: true) { _ in
                    try admission.verify()
                    try journal.verify(record)
                    try authorize(access)
                }
            }
            try authorize(access)
            try journal.finish(record, .applied)
            MultiAssistant.invalidate()
            if record.kind == "create" {
                try authorize(access)
                reconcile()
            }
        case .adding, .stopping:
            try repairFailure(record, journal, .failed)
        case .erasing:
            let admission = try FirstAddAdmission()
            try finishDeletion(record, journal, access, admission)
            try recover(journal, access)
            AssistantFolders.removeLeftovers()
        }
    }

    /// Compensation needs no continuing grant. It may only undo the exact
    /// still-provisional change and cannot revive an irreversible deletion.
    func repairFailure(_ record: Receipt, _ journal: Journal, _ code: Code) throws {
        guard try undoProvisional(record, journal) else { return }
        try? removeStaged(record)
        try journal.finish(record, code)
    }

    /// What an interrupted create can leave behind: two private folders,
    /// with a copy of the shared keys, and an empty work folder. Only for an
    /// id this journal made up itself, that no assistant has or uses.
    private func removeStaged(_ record: Receipt) throws {
        let name = record.profile
        guard record.kind == "create", name.utf8.count == 24, name.hasPrefix("a-"),
              LinkHex.decode(String(name.dropFirst(2))) != nil,
              try Registry.read(directory.paths)?.record(name) == nil, try Self.users(record).isEmpty,
              UnleasedInstances.probe(AssistantProfile.extraDataRoot(name)) == .free else { return }
        for url in AssistantFolders.of(name) {
            guard try AssistantFolders.present(url), ProviderAccounts.distinctFromMain(url) else { continue }
            try AssistantFolders.moveAside(url)
        }
        AssistantFolders.removeLeftovers()
        rmdir(home(name).path)
    }

    // A numbered caller rechecks its original authority after compensation
    // and before writing a terminal receipt. Never undo a sealed removal.
    func undoProvisional(_ record: Receipt, _ journal: Journal) throws -> Bool {
        let doc = try document()
        if let witness = doc.lifecycle, witness.slot == record.slot {
            guard witness == record.witness(witness.phase) else { throw Refusal(.unavailable) }
            if witness.phase == .applied || witness.phase == .erasing { return false }
            try journal.verify(record)
            let paths = directory.paths
            let identity = try Directory.identityLock(paths)
            defer { identity.release() }
            let share = try ChatGPTShare.takeLock()
            defer { share?.release() }
            try Registry.withLock(paths) { stored in
                guard var current = stored, current.lifecycle == witness,
                      current.record(AssistantProfile.defaultName)?.generation == record.main,
                      let i = current.index(record.profile), AssistantProfile.isUsableExtraName(record.profile),
                      current.records[i].generation == record.generation,
                      ProfileFileLock.probe(paths.txLease(record.transaction)) == .dead else { throw Refusal(.busy) }
                let row = current.records[i]
                if witness.phase == .adding {
                    guard record.kind == "create", row.state == "adding", row.addingOp == record.transaction,
                          try Self.users(record).isEmpty else { throw Refusal(.busy) }
                    current.records.remove(at: i)
                } else {
                    guard record.kind == "delete", row.state == "removing", row.removingOp == record.transaction else {
                        throw Refusal(.unavailable)
                    }
                    current.records[i].state = "active"
                    current.records[i].removingOp = nil
                    if row.autostart { current.records[i].startRevision = try Self.nextStart(row) }
                }
                current.lifecycle = nil
                stored = current
            }
        }
        return true
    }
}
