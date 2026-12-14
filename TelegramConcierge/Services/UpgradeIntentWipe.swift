import BrigliaLink
import Foundation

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

    enum CodingKeys: String, CodingKey {
        case oldGeneration = "old_generation", newGeneration = "new_generation"
        case phoneCommit = "phone_commit", noPhoneFiles = "no_phone_files", priorPairings = "prior_pairings"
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

extension UpgradeIntentStore.Files {
    func resolveWipe(root: URL) throws {
        guard let pending = try read(PendingUpgradeWipe.self, "pending-wipe") else { return }
        guard let epoch = try read(UpgradeGeneration.self, "generation"),
              pending.oldGeneration >= 0, pending.oldGeneration < Int.max,
              pending.newGeneration == pending.oldGeneration + 1,
              [pending.oldGeneration, pending.newGeneration].contains(epoch.generation) else { throw UpgradeRefusal.unreadable }
        if epoch.generation == pending.oldGeneration {
            let unchanged = pending.priorPairings != nil && PendingUpgradeWipe.witness(root) == pending.priorPairings
            if pending.phoneCommit == .refused || pending.noPhoneFiles || (pending.phoneCommit == .unknown && unchanged) {
                try directory.remove("pending-wipe")
                return
            }
            try write(UpgradeGeneration(generation: pending.newGeneration), "generation")
        }
        // Keep the witness until every old record is gone. Retrying even
        // after a crash between individual unlinks is safe under the lock.
        for name in try names(cleanTemporary: true) { try intents.remove(name) }
        try directory.remove("check.json")
        try directory.remove("pending-wipe")
    }
}

extension UpgradeIntentStore {
    /// Called only with the replacement exclusion held, synchronously from
    /// preparation through the durable decision. Do not mask a phone abort.
    func wipe(isDefault: Bool, phone: () -> ConversationManager.PhoneWipeCommit) -> ConversationManager.PhoneWipeCommit {
        guard isDefault else { return phone() }
        var result: ConversationManager.PhoneWipeCommit?
        do {
            return try withFiles(create: true) { files in
                try files.resolveWipe(root: root)
                guard let old = try files.read(UpgradeGeneration.self, "generation") else { throw UpgradeRefusal.unreadable }
                var pending = try PendingUpgradeWipe(root: root, old: old.generation)
                try files.write(pending, "pending-wipe")
                let decision = phone()
                result = decision
                switch decision {
                case .refused:
                    pending.phoneCommit = .refused
                    try files.write(pending, "pending-wipe")
                case .done, .notKnown:
                    if !pending.noPhoneFiles {
                        pending.phoneCommit = .committed
                        try files.write(pending, "pending-wipe")
                    }
                    try files.write(UpgradeGeneration(generation: pending.newGeneration), "generation")
                }
                try files.resolveWipe(root: root)
                return decision
            }
        } catch {
            if let result {
                if case .refused = result { return result }
                return .notKnown("could not confirm the update generation after the phone wipe")
            }
            return .refused("the update wipe record could not be saved")
        }
    }
}

extension ConversationManager {
    func commitReplacementWipe() -> PhoneWipeCommit {
        UpgradeIntentStore.live.wipe(isDefault: AssistantProfile.isDefault) { commitPhoneWipe() }
    }
}
