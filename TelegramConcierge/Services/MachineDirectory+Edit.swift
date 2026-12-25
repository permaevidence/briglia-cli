import BrigliaLink
import Foundation

extension MachineDirectory {
    /// Local edit for the selected profile. Character-only edits can also
    /// be made by main for an extra without opening its private store.
    /// Link authorization and operation receipts belong to the caller.
    @discardableResult
    func edit(_ target: Member, revision: Int64, name: String? = nil,
              character: AssistantCharacter? = nil) throws -> Int64 {
        guard target.id == AssistantProfile.selectedName || (AssistantProfile.isDefault && name == nil),
              name != nil || character != nil, SettingsCapture.current == nil else { throw Failure.unavailable }
        return try change(profile: target.id, name: name, character: character, expected: target,
                          revision: revision, mode: IdentityChange.processMode,
                          save: { try KeychainHelper.save(key: KeychainHelper.assistantNameKey, value: $0) })
    }

    /// Legacy setters have no caller-supplied revision. They still reserve
    /// against every record (including pending additions and removals).
    @discardableResult
    func change(profile: String, name: String?, character: AssistantCharacter?,
                expected: Member? = nil, revision: Int64? = nil, mode: IdentityChange.Mode,
                identityLockURL: URL? = nil, identityHeld: Bool = false,
                generation: String? = nil, reservation: Registry.Transaction? = nil,
                ownLease: String? = MemberEntry.current?.uuid,
                leaseDirectory: ((Record) -> URL?)? = nil,
                lifecycle: AssistantLifecycle.EditCommit? = nil,
                restore: ((String) throws -> Void)? = nil,
                save: (String) throws -> Void) throws -> Int64 {
        if let name, !AssistantName.isExact(name) { throw AssistantName.Refusal("Invalid assistant name.") }
        let main = profile == AssistantProfile.defaultName
        let identity = main && !identityHeld ? try Self.identityLock(paths, at: identityLockURL) : nil
        defer { identity?.release() }

        func apply(_ original: Document, solo: Bool) throws -> Int64 {
            var doc = original
            try Self.assign(&doc)
            guard let index = doc.index(profile), var clock = doc.directory else { throw Failure.unavailable }
            let old = doc.records[index]
            if let generation, generation != old.generation { throw Failure.stale }
            guard old.state == "active", old.addingOp == nil, old.removingOp == nil else { throw Failure.busy }
            // An open change counts on the number of the list it was asked for.
            if let open = doc.lifecycle, open.phase != .applied { throw Failure.busy }
            if let expected {
                let current = try Self.roster(doc)
                guard revision == current.revision, expected.id == profile, expected.generation == old.generation,
                      expected.name.utf8.elementsEqual(old.displayName.utf8),
                      expected.character.rawValue == old.character else { throw Failure.stale }
            }
            if !main, profile == AssistantProfile.selectedName, let generation = MemberEntry.generation,
               old.generation != generation { throw Failure.stale }
            if !solo, name != nil, mode == .offline {
                let dir = leaseDirectory.map { $0(old) } ?? MemberLeases.directory(profile: profile, generation: old.generation)
                if let dir, !MemberLeases.users(dir, assistantsOnly: true, except: ownLease).isEmpty {
                    throw AssistantName.Refusal(AssistantName.runningMessage)
                }
            }
            if let name {
                if Registry.displayNameTaken(name, in: doc, excluding: profile) {
                    throw AssistantName.Refusal(AssistantName.takenMessage(name))
                }
                doc.records[index].displayName = name
            }
            if let character {
                doc.records[index].character = try Self.available(character, in: doc, excluding: profile).rawValue
            }
            if !old.displayName.utf8.elementsEqual(doc.records[index].displayName.utf8)
                || old.character != doc.records[index].character {
                try clock.advance()
                doc.directory = clock
            } else if expected != nil { throw Failure.stale }

            if let reservation {
                guard !solo, reservation.profile == profile else { throw Failure.stale }
                try reservation.stageCutover(&doc)
            }
            if original.directory != doc.directory || reservation != nil {
                if let lifecycle {
                    try lifecycle.publish(original: original, candidate: doc, solo: solo, name: name)
                    return clock.number
                }
                let bytes: Data
                if solo { bytes = try Self.encodedSolo(doc) }
                else { bytes = try Registry.encoded(doc) }
                let file = solo ? paths.firstAssistant : paths.registry
                try Self.publish(bytes, to: file, save: {
                    if let name { try save(name) }
                }, undo: {
                    if name != nil {
                        if let restore { try restore(old.displayName) }
                        else { try save(old.displayName) }
                    }
                })
            } else if let name { try save(name) }
            if let name, !main, paths.root == Registry.Paths.live.root {
                AssistantName.updateMetadata(profile: profile, name: name)
            }
            return clock.number
        }

        if Registry.exists(paths) {
            let wait = lifecycle?.record.liveWorker == nil ? Registry.lockWaitSeconds : 0
            return try Registry.withExclusiveAccess(paths, waitSeconds: wait) {
                guard let doc = try Registry.read(paths) else { throw Failure.unavailable }
                return try apply(doc, solo: false)
            }
        }
        guard main else { throw AssistantName.Refusal("This assistant is no longer registered.") }
        guard reservation == nil else { throw Failure.stale }
        if expected == nil, generation == nil, let name, character == nil,
           try Registry.readFile(paths.firstAssistant, limit: 4096) == nil {
            // Preserve the secret-only setter before first startup. A solo
            // directory also checks the actual stored spelling on each build.
            try save(name)
            return 0
        }
        // Setup can choose the character before the first start creates the file.
        let doc = try Self.solo(paths, name: readName(), initialize: expected == nil && character != nil)
        return try apply(doc, solo: true)
    }

    /// Write and flush the candidate before saving the name. A refused save
    /// discards the temporary file. On a failed rename restore the old mirror
    /// under the same lock. After the rename both values are already visible.
    static func publish(_ bytes: Data, to file: URL, save: () throws -> Void, undo: () throws -> Void) throws {
        var saved = false
        do {
            try PrivateStorage.writeAtomicallyPhased(bytes, to: file, mode: 0o600) {
                try save()
                saved = true
            }
        } catch is PrivateStorage.ReplacedButNotDurable where saved {
            // Retry the durability barrier without replaying a settings write.
            try PrivateStorage.fsyncDirectory(file.deletingLastPathComponent().path)
        } catch {
            if saved { try undo() }
            throw error
        }
    }
}
