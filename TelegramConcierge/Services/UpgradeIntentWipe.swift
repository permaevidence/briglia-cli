import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Written before entering the phone commit. Only the exact prior pairings
/// document proves no commit across a crash. A different or unreadable
/// document cannot prove an abort. With no link files, generation decides.
struct PendingUpgradeWipe: Codable {
    enum Commit: String, Codable { case unknown, committed, refused }
    let oldGeneration: Int
    let newGeneration: Int
    var phoneCommit: Commit = .unknown
    let noPhoneFiles: Bool
    let priorPairings: String?
    // Generation repair can run before a phone commit is even attempted.
    var generationRepairOnly: Bool?
    var chatEpoch: Int?

    enum CodingKeys: String, CodingKey {
        case chatEpoch = "chat_epoch"
        case generationRepairOnly = "generation_repair_only"
        case oldGeneration = "old_generation", newGeneration = "new_generation"
        case phoneCommit = "phone_commit", noPhoneFiles = "no_phone_files", priorPairings = "prior_pairings"
    }

    // The phone result is uncertain. Retire the grants, but preserve
    // the chat without restamping the phone's waiting files, even if
    // startup has to finish retiring the grants.
    mutating func keepConversation() {
        if let epoch = chatEpoch, epoch > 0 { ChatEpochs.aborted(from: epoch - 1) }
        chatEpoch = nil
    }

    static func witness(_ root: URL) -> String? {
        switch HostFiles.read(root.appendingPathComponent(LinkFile.pairings.rawValue)) {
        case .absent: return "absent"
        case .notKnown: return nil
        case .value(let data): return ReleaseSecurity.digest(data)
        }
    }

    init(root: URL, old: Int) throws {
        guard old >= 0, old < Int.max else { throw UpgradeRefusal.unreadable }
        oldGeneration = old
        newGeneration = old + 1
        noPhoneFiles = LinkFile.allCases.allSatisfy {
            if case .absent = HostFiles.read(root.appendingPathComponent($0.rawValue)) { return true }
            return false
        }
        priorPairings = Self.witness(root)
    }
}

extension UpgradeIntentStore {
    struct Repair: Error {
        let entry: String
        init(_ entry: String) { self.entry = entry }
    }
}

extension UpgradeIntentStore.Files {
    private func validGeneration() throws -> UpgradeGeneration? {
        switch directory.read("generation") {
        case .absent: return nil
        case .notKnown: throw UpgradeIntentStore.Repair("generation")
        case .value(let data):
            guard let epoch = try? JSONDecoder().decode(UpgradeGeneration.self, from: data), epoch.valid else { return nil }
            return epoch
        }
    }

    /// Damage recovery is limited to a wipe. Write a witness first so
    /// interrupted cleanup can never expose old grants under a fresh seed.
    func prepareWipe(root: URL) throws -> UpgradeGeneration {
        try resolveWipe(root: root)
        if let old = try validGeneration() { return old }
        if case .absent = directory.read("generation"), try names(wiping: true).isEmpty {
            let initial = UpgradeGeneration()
            try write(initial, "generation")
            return initial
        }
        var reset = try PendingUpgradeWipe(root: root, old: 0)
        reset.generationRepairOnly = true
        try write(reset, "pending-wipe")
        try resolveWipe(root: root)
        guard let fresh = try validGeneration() else { throw UpgradeRefusal.unreadable }
        return fresh
    }

    func resolveWipe(root: URL) throws {
        let pending: PendingUpgradeWipe
        switch directory.read("pending-wipe") {
        case .absent: return
        case .notKnown: throw UpgradeIntentStore.Repair("pending-wipe")
        case .value(let data):
            guard let witness = try? JSONDecoder().decode(PendingUpgradeWipe.self, from: data),
                  witness.oldGeneration >= 0, witness.oldGeneration < Int.max,
                  witness.newGeneration == witness.oldGeneration + 1 else { throw UpgradeIntentStore.Repair("pending-wipe") }
            pending = witness
        }
        let epoch = try validGeneration()
        if epoch?.generation == pending.oldGeneration {
            let unchanged = pending.priorPairings != nil && PendingUpgradeWipe.witness(root) == pending.priorPairings
            if pending.phoneCommit == .refused || pending.noPhoneFiles || (pending.phoneCommit == .unknown && unchanged) {
                try directory.remove("pending-wipe")
                return
            }
        }
        if epoch?.generation != pending.newGeneration {
            guard epoch == nil || epoch?.generation == pending.oldGeneration else { throw UpgradeIntentStore.Repair("generation") }
            try write(UpgradeGeneration(generation: pending.newGeneration), "generation")
        }
        HostUpdates.shared.invalidate()
        // An earlier generation rename might still lack its directory sync.
        guard directory.flush() else { throw UpgradeIntentStore.Uncertain(operationID: nil) }
        // Retry on startup while the commit witness still exists.
        if pending.generationRepairOnly != true { try TelegramBotService.clearBacklog(in: root) }
        for name in try names(cleanTemporary: true, wiping: true) {
            let read = intents.readIdentified(name)
            guard let data = read.stored.value, let identity = read.identity else {
                throw UpgradeIntentStore.Repair("intents/" + name)
            }
            if let record = try? JSONDecoder().decode(UpgradeIntent.self, from: data),
               name == record.id + ".json", record.valid {
                try preserveTransaction(record)
            }
            try intents.remove(name, ifStill: identity, contents: data)
        }
        guard intents.flush() else { throw UpgradeRefusal.unreadable }
        do { try directory.remove("check.json") }
        catch { throw UpgradeIntentStore.Repair("check.json") }
        try ChatEpochs.recordWipe(pending.chatEpoch)
        try directory.remove("pending-wipe")
    }
}

extension UpgradeIntentStore {
    /// Resolve only a pre-existing witness before phone recovery changes
    /// the evidence. The owner retries under the same locks at activation.
    func reconcileBeforePhoneRecovery() {
        if AssistantProfile.isExtra {
            guard ExtraBacklogWipe.pending, case .acquired(let lock) = MemoryReplacementLock.tryExclusive() else { return }
            defer { lock.release() }
            try? ExtraBacklogWipe.resolve()
            return
        }
        guard case .admitted(let replacement) = MemoryReplacementLock.shared(waitSeconds: 0) else { return }
        defer { replacement.release() }
        try? withFiles { try $0.resolveWipe(root: root) }
    }

    // Phone storage follows the configured path. The intent store continues
    // to use the target resolved at startup, even if a link is retargeted.
    var sameDataRoot: Bool {
        var current = stat(), pinned = stat()
        return stat(location.path, &current) == 0 && lstat(root.path, &pinned) == 0
            && pinned.st_mode & S_IFMT == S_IFDIR && HostDir.FileIdentity(current) == HostDir.FileIdentity(pinned)
    }

    /// Called only with the replacement exclusion held, synchronously from
    /// preparation through the durable decision. Do not mask a phone abort.
    func wipe(isDefault: Bool, chatEpoch: Int? = nil, phone: () -> ConversationManager.PhoneWipeCommit) -> ConversationManager.PhoneWipeCommit {
        guard isDefault else {
            return AssistantProfile.isExtra ? ExtraBacklogWipe.commit(phone, chatEpoch: chatEpoch) : phone()
        }
        let changed = ConversationManager.PhoneWipeCommit.refused("Briglia's data folder changed while it was running. Restart Briglia, then try again.")
        guard sameDataRoot else { return changed }
        var result: ConversationManager.PhoneWipeCommit?
        do {
            return try withFiles(create: true, wiping: true) { files in
                let old = try files.prepareWipe(root: root)
                var pending = try PendingUpgradeWipe(root: root, old: old.generation)
                pending.chatEpoch = chatEpoch
                try files.write(pending, "pending-wipe")
                ChatEpochs.checkpoint?("before-commit")
                let decision = sameDataRoot ? phone() : changed
                result = decision
                switch decision {
                case .refused:
                    pending.phoneCommit = .refused
                    try files.write(pending, "pending-wipe")
                case .done, .notKnown:
                    if case .notKnown = decision { pending.keepConversation() }
                    if !pending.noPhoneFiles || pending.chatEpoch != chatEpoch {
                        pending.phoneCommit = .committed
                        try files.write(pending, "pending-wipe")
                    }
                    try files.write(UpgradeGeneration(generation: pending.newGeneration), "generation")
                    ChatEpochs.checkpoint?("committed")
                }
                try files.resolveWipe(root: root)
                return decision
            }
        } catch {
            if let result, case .refused = result { return result }
            if case UpgradeRefusal.busy = error { return .refused("the update store is busy. Please retry shortly") }
            let folder = root.appendingPathComponent("upgrade")
            let path = (error as? Repair).map { folder.appendingPathComponent($0.entry).path } ?? folder.path
            let repair = "Repair the update store at \(path) before deleting again. Its folders must be writable and its records must be valid, plain files without links"
            if result != nil { return .notKnown("could not confirm the update generation after the phone wipe. " + repair, retry: false) }
            return .refused("the update wipe record could not be saved. " + repair)
        }
    }
}

/// Extras have no intents or upgrade generation. Keep the witness beside
/// their own cursor. The replacement exclusion spans preparation, phone
/// decision and retirement, just as on the default path.
enum ExtraBacklogWipe {
    static var marker: URL { StoragePaths.dataRoot.appendingPathComponent("telegram-pending-wipe") }

    static var pending: Bool {
        if case .absent = HostFiles.read(marker) { return false }
        return true
    }

    static func resolve() throws {
        let root = StoragePaths.dataRoot
        let pending: PendingUpgradeWipe
        switch HostFiles.read(marker) {
        case .absent: return
        case .notKnown: throw UpgradeRefusal.unreadable
        case .value(let data): pending = try JSONDecoder().decode(PendingUpgradeWipe.self, from: data)
        }
        let unchanged = pending.priorPairings != nil && PendingUpgradeWipe.witness(root) == pending.priorPairings
        if pending.phoneCommit == .committed ||
            (pending.phoneCommit == .unknown && !pending.noPhoneFiles && !unchanged) {
            try TelegramBotService.clearBacklog(in: root)
            try ChatEpochs.recordWipe(pending.chatEpoch)
        }
        try FileManager.default.removeItem(at: marker)
        try PrivateStorage.fsyncDirectory(root.path)
    }

    static func commit(_ phone: () -> ConversationManager.PhoneWipeCommit, chatEpoch: Int? = nil) -> ConversationManager.PhoneWipeCommit {
        var decision: ConversationManager.PhoneWipeCommit?
        do {
            try resolve()
            var pending = try PendingUpgradeWipe(root: StoragePaths.dataRoot, old: 0)
            pending.chatEpoch = chatEpoch
            try PrivateStorage.writeAtomically(try JSONEncoder().encode(pending), to: marker)
            ChatEpochs.checkpoint?("before-commit")
            let result = phone()
            decision = result
            switch result {
            case .refused: pending.phoneCommit = .refused
            case .done: pending.phoneCommit = .committed
            case .notKnown:
                pending.phoneCommit = .committed
                pending.keepConversation()
            }
            try PrivateStorage.writeAtomically(try JSONEncoder().encode(pending), to: marker)
            ChatEpochs.checkpoint?("committed")
            if pending.phoneCommit == .committed { UpgradeJournal.killPoint("extra-wipe-committed") }
            try resolve()
            return result
        } catch {
            if let decision {
                if case .refused = decision { return decision }
                return .notKnown("could not finish deleting the Telegram backlog", retry: true)
            }
            return .refused("the Telegram wipe record could not be saved")
        }
    }
}

extension ConversationManager {
    func commitReplacementWipe() -> PhoneWipeCommit {
        guard let epoch = try? ReplacementEpoch.read() else { return .refused(ChatEpochs.saveWarning) }
        return UpgradeIntentStore.live.wipe(isDefault: AssistantProfile.isDefault, chatEpoch: epoch) { commitPhoneWipe() }
    }
}
