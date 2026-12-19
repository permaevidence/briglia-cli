import Foundation

/// A Mind carries participant memory only. The owner in the raw snapshot
/// authenticates no action and is never installed as a routing identity.
struct MindRoomMemory {
    typealias Disk = AssistantRoom.Disk
    static let filename = "room-memory.json"
    let owner: AssistantRoom.ID?
    let raw: AssistantRoom.Backup?

    enum Problem: LocalizedError {
        case wrongOwner, unavailable, invalid, rollback, pendingTransfer

        var errorDescription: String? {
            switch self {
            case .wrongOwner:
                return "Room memory belongs to a different assistant or a previous registration. Restore it only to the original assistant."
            case .unavailable:
                return "Cannot verify this assistant's room storage or registration. Check storage and retry."
            case .invalid:
                return "The backup's room history is incomplete or invalid."
            case .rollback:
                return "Room memory recovery is incomplete. Check free space and permissions, then restart Briglia."
            case .pendingTransfer:
                return "Room history has an unfinished transfer. Restart this assistant to recover it before exporting."
            }
        }
    }

    /// The member lease pins extras. A missing registry means solo only for
    /// default. A transient removing record must never look like empty memory.
    static func local() throws -> AssistantRoom? {
        let paths = AssistantRegistry.Paths.live
        _ = try Disk.exists(paths.root, directory: true)
        let room = try AssistantRoom.local()
        if let room {
            guard AssistantProfile.isDefault || MemberEntry.generation == room.owner.generation,
                  let doc = try AssistantRegistry.read(paths),
                  Set(doc.records.map(\.name)).count == doc.records.count,
                  doc.record(room.owner.profile)?.generation == room.owner.generation,
                  doc.record(room.owner.profile)?.state == "active" else { throw Problem.unavailable }
            let hasHistory = try Disk.exists(room.historyRoot, directory: true)
            let hasRoom = try Disk.exists(room.disk.root, directory: true)
            guard !hasHistory || hasRoom else { throw Problem.unavailable }
        } else {
            guard AssistantProfile.isDefault, AssistantRegistry.presence(paths) == .absent,
                  try !Disk.exists(Disk(registry: paths).root, directory: true) else { throw Problem.unavailable }
        }
        return room
    }

    /// Retry an interrupted retirement even after the last peer has left.
    /// Failure of shared storage alone must not prevent ordinary chat.
    static func recoverRoomIfPresent() {
        do {
            guard let room = try local(), try Disk.exists(room.disk.root, directory: true) else { return }
            try room.access { _, _, _ in }
        } catch {
            print("[Room] Cannot finish room recovery. Check room storage and registration.")
        }
    }

    static func empty(for room: AssistantRoom) -> AssistantRoom.Backup {
        .init(version: 1, owner: room.owner, messages: [], archive: nil)
    }

    /// Only the index and its referenced immutable chunks are portable.
    /// Private prune transfer journals, orphan files and temporaries must
    /// never replay from a backup. Finish transfers under the maintenance
    /// gate before export. Local rollback keeps the entire original folder.
    static func copyArchive(from source: URL, to destination: URL) throws {
        let store = RoomHistoryStore(root: source)
        let archive = source.appendingPathComponent("archive")
        guard try Disk.exists(archive, directory: true) else { return }
        // Offline exports have no manager to finish a transfer. Never copy
        // a post-prune conversation with the pre-prune private index.
        if try Disk.exists(store.folder, directory: true), try Disk.exists(store.transferURL) {
            throw Problem.pendingTransfer
        }
        let target = destination.appendingPathComponent("archive")
        try PrivateStorage.ensureDirectory(target)
        for name in try Disk.names(archive) where name.lowercased() != "room-history" {
            try FileManager.default.copyItem(at: archive.appendingPathComponent(name),
                                             to: target.appendingPathComponent(name))
        }
        let index = try store.load()
        guard try Disk.exists(store.indexURL) else { return }
        let output = RoomHistoryStore(root: destination)
        try PrivateStorage.ensureDirectory(output.folder)
        for name in archiveNames(index) {
            try PrivateStorage.copyFileAtomically(from: store.folder.appendingPathComponent(name),
                                                  to: output.folder.appendingPathComponent(name), mode: 0o600)
        }
    }

    private static func archiveNames(_ index: RoomHistoryStore.Index) -> Set<String> {
        Set(["index.json"] + index.chunks.map { $0.id.uuidString + ".json" })
    }

    /// Pin the set as well as contents. Losing an entire archive must not
    /// silently turn a complete backup into a raw-only or legacy one.
    static func manifest(at root: URL) throws -> [String: String]? {
        let file = root.appendingPathComponent(filename)
        let store = RoomHistoryStore(root: root)
        let archive = root.appendingPathComponent("archive")
        _ = try Disk.exists(archive, directory: true)
        let archived = try Disk.exists(store.folder, directory: true)
        guard try Disk.exists(file) else {
            guard !archived else { throw Problem.invalid }
            return nil
        }
        guard let digest = RuntimeFS.sha256(file: file) else { throw Problem.invalid }
        var files = [filename: digest]
        if archived {
            for name in try Disk.names(store.folder) {
                let url = store.folder.appendingPathComponent(name)
                guard try Disk.exists(url), let hash = RuntimeFS.sha256(file: url) else { throw Problem.invalid }
                files["archive/room-history/" + name] = hash
            }
        }
        return files
    }

    static func export(to root: URL) throws -> [String: String]? {
        let room = try local()
        var raw: AssistantRoom.Backup?
        if let room, try Disk.exists(room.disk.root, directory: true) {
            let backup = try room.backup()
            try room.validateBackup(backup)
            let indexed = try Disk.exists(RoomHistoryStore(root: root).indexURL)
            if !backup.messages.isEmpty || backup.archive != nil || indexed {
                raw = backup
                try Disk.write(backup, root.appendingPathComponent(filename))
            }
        }
        try verifyMemory(at: root, raw: raw)
        guard try local()?.owner == room?.owner else { throw Problem.unavailable }
        return try manifest(at: root)
    }

    /// Old Minds have neither the declaration nor the file. They replace
    /// private room memory with empty memory, leaving live mail untouched.
    static func stage(at root: URL, manifest expected: [String: String]?) throws -> Self {
        let file = root.appendingPathComponent(filename)
        guard try manifest(at: root) == expected else { throw Problem.invalid }
        let room = try local()
        let raw = expected != nil ? try Disk.load(AssistantRoom.Backup.self, file) : nil
        if let raw {
            guard let room, raw.owner == room.owner else { throw Problem.wrongOwner }
            try room.validateBackup(raw)
        }
        try verifyMemory(at: root, raw: raw)
        let memory = Self(owner: room?.owner, raw: raw)
        _ = try memory.preflight()
        return memory
    }

    func preflight() throws -> AssistantRoom? {
        let room = try Self.local()
        guard room?.owner == owner else { throw Problem.wrongOwner }
        let store = RoomHistoryStore(root: StoragePaths.dataRoot)
        _ = try Disk.exists(store.root.appendingPathComponent("archive"), directory: true)
        let archived = try Disk.exists(store.folder, directory: true)
        guard let room else {
            guard !archived else { throw Problem.unavailable }
            return nil
        }
        let hasHistory = try Disk.exists(room.historyRoot, directory: true)
        guard raw != nil || hasHistory || archived else { return nil }
        try room.preflightRestore(raw ?? Self.empty(for: room))
        return room
    }

    private static func verifyMemory(at root: URL, raw: AssistantRoom.Backup?) throws {
        let store = RoomHistoryStore(root: root)
        let index = try store.load()
        if try Disk.exists(store.folder, directory: true) {
            guard raw != nil, try Set(Disk.names(store.folder)) == archiveNames(index) else { throw Problem.invalid }
        }
        var rows: [RoomHistoryRecord.ID: AssistantRoom.Message] = [:]
        for row in raw?.messages ?? [] { rows[row.historyID] = row }
        var covered = Set<RoomHistoryRecord.ID>()
        func check(_ lines: [RoomHistoryText.Line]) throws {
            for line in lines {
                guard let row = rows[line.id], !line.body.isEmpty, line.at == row.at,
                      (line.source == .sent) == (row.from.id == raw?.owner) else { throw Problem.invalid }
                covered.insert(line.id)
            }
        }
        try check(index.tail)
        for chunk in index.chunks { try check(store.read(chunk)) }
        guard covered == index.seen else { throw Problem.invalid }

        // A live projection must still be transferable after restore. A
        // typed carrier in a legacy Mind cannot supply its own provenance.
        let file = root.appendingPathComponent("conversation.json")
        guard try Disk.exists(file) else { return }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        // A pre-room Mind may contain an older conversation representation.
        // Use the actual decoder for typed occurrences, including escaped keys.
        guard let messages = try? JSONDecoder().decode([Message].self, from: data) else {
            guard raw == nil else { throw Problem.invalid }
            return
        }
        func checkDelivery(_ delivery: RoomDelivery?) throws {
            guard let delivery else { return }
            guard delivery.recipient == raw?.owner,
                  delivery.rows.allSatisfy({ rows[$0.historyID] == $0 }) else { throw Problem.invalid }
        }
        for message in messages {
            try checkDelivery(message.roomDelivery)
            for round in message.toolInteractions {
                for result in round.results {
                    try checkDelivery(result.roomDelivery)
                    if raw == nil,
                       let call = round.assistantMessage.toolCalls.first(where: { $0.id == result.toolCallId }),
                       RoomTool.sentID(call: call, result: result) != nil { throw Problem.invalid }
                }
            }
        }
        if let owner = raw?.owner {
            for (id, source) in RoomProjection(owner: owner, messages: messages).sources {
                guard let row = rows[id], (source == .sent) == (row.from.id == owner) else { throw Problem.invalid }
            }
        }
    }
}
