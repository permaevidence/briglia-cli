import Foundation

extension AssistantRoom {
    /// Opaque archive state for the prune/chunk worker (chunk membership,
    /// summaries, colleague context). Use explicit message IDs, never a high
    /// water mark: an older incoming row can be delivered after a newer send.
    struct Checkpoint: Codable, Equatable {
        let revision: UUID
        let data: Data?
    }

    /// The entire memory payload. No shared log, queues, retry index, read
    /// counters or delivery state. A restore cannot enqueue or acknowledge.
    struct Backup: Codable, Equatable {
        let version: Int
        let owner: ID
        let messages: [Message]
        let archive: Data?
    }

    private struct Index: Codable {
        let snapshot: UUID
    }

    // Fixed ranges keep a history append small even years into use. An
    // out-of-order delivery only touches the affected ranges. The index is
    // also the atomic publication point for a staged replacement history.
    private static let width: Int64 = 64
    var historyRoot: URL { dataRoot.appendingPathComponent("room-history-\(owner.key)", isDirectory: true) }
    private var indexFile: URL { historyRoot.appendingPathComponent("index.json") }
    private func folder(_ index: Index) -> URL {
        historyRoot.appendingPathComponent(index.snapshot.uuidString, isDirectory: true)
    }

    func finishLocalWipe(_ head: inout Head) throws {
        guard head.reset.contains(owner) else { return }
        // A peer may have completed the shared half after our process died.
        // Only this generation, in its own root, finishes the private half.
        if try Disk.exists(historyRoot, directory: true) {
            try withInboxLock { try Disk.eraseDirectory(historyRoot) }
        } else {
            // Repeat the parent durability barrier after an interrupted erase.
            try Disk.eraseDirectory(historyRoot)
        }
        head.reset.remove(owner)
        try disk.store(head)
    }

    private func index() throws -> Index {
        try Disk.ensure(historyRoot)
        if try Disk.exists(indexFile) {
            let index = try Disk.load(Index.self, indexFile)
            guard try Disk.exists(folder(index), directory: true) else { throw Failure.damaged }
            return index
        }
        let index = Index(snapshot: UUID())
        try Disk.ensure(folder(index))
        try Disk.write(index, indexFile)
        return index
    }

    // Keep the worker's potentially large payload off the send/deliver path.
    private func archive(_ index: Index) -> URL {
        folder(index).appendingPathComponent("checkpoint")
    }

    private func checkpoint(_ index: Index) throws -> Checkpoint {
        let file = archive(index)
        guard try Disk.exists(file) else { return Checkpoint(revision: index.snapshot, data: nil) }
        return try Disk.load(Checkpoint.self, file)
    }

    private func block(_ number: Int64, in index: Index) throws -> [Message] {
        let url = folder(index).appendingPathComponent("\(number).json")
        guard try Disk.exists(url) else { return [] }
        let rows = try Disk.load([Message].self, url)
        var last: Int64 = 0
        for row in rows {
            guard row.seq > last, row.seq / Self.width == number, row.involves(owner) else { throw Failure.damaged }
            last = row.seq
        }
        return rows
    }

    private func merge(_ rows: [Message], into index: Index) throws {
        for (number, incoming) in Dictionary(grouping: rows, by: { $0.seq / Self.width }) {
            var stored = try block(number, in: index)
            for row in incoming {
                if let old = stored.first(where: { $0.seq == row.seq }) {
                    guard old == row else { throw Failure.damaged }
                } else {
                    stored.append(row)
                }
            }
            // Rewriting even on replay renews a failed durability barrier.
            try Disk.write(stored.sorted { $0.seq < $1.seq }, folder(index).appendingPathComponent("\(number).json"))
        }
    }

    func saveHistory(_ rows: [Message]) throws {
        try merge(rows, into: index())
    }

    /// Read the published snapshot under the caller's room lock. Recovery
    /// and restore preflight must neither create an index nor flush sent mail.
    func deliveryHistory(sequences: Set<Int64>) throws -> [Message] {
        guard try Disk.exists(indexFile) else { return [] }
        let current = try Disk.load(Index.self, indexFile)
        guard try Disk.exists(folder(current), directory: true) else { throw Failure.damaged }
        return try Set(sequences.map { $0 / Self.width }).sorted().flatMap {
            try block($0, in: current).filter { sequences.contains($0.seq) }
        }
    }

    func saveSent() throws {
        guard let row = try disk.sent(owner) else { return }
        try saveHistory([row])
        try disk.ack(owner, rows: [row], sent: true)
    }

    private func historyAccess<T>(_ body: (Index) throws -> T) throws -> T {
        try access { _, _, _ in
            try saveSent()
            return try body(index())
        }
    }

    private func blocks(_ index: Index) throws -> [Int64] {
        try Disk.names(folder(index)).filter { $0.hasSuffix(".json") }.map { name in
            guard let number = Int64(name.dropLast(5)), number >= 0 else { throw Failure.damaged }
            return number
        }.sorted()
    }

    /// Own sent and durably received messages, in shared sequence order.
    /// The same exclusive cursors as read(). No peer traffic is imported.
    func history(after: Int64? = nil, before: Int64? = nil, limit: Int = 30) throws -> [Message] {
        try Self.validate(limit: limit, after: after, before: before)
        return try historyAccess { index in
            var numbers = try blocks(index)
            if after == nil { numbers.reverse() }
            var result: [Message] = []
            let lower = after ?? 0
            let upper = before ?? Int64.max
            for number in numbers where number >= lower / Self.width && number <= upper / Self.width {
                var rows = try block(number, in: index).filter { $0.seq > lower && $0.seq < upper }
                if after == nil { rows.reverse() }
                result.append(contentsOf: rows.prefix(limit - result.count))
                if result.count == limit { break }
            }
            if after == nil { result.reverse() }
            return result
        }
    }

    /// Fetch just the messages leaving the conversation, or a saved chunk.
    /// Check the returned IDs against the worker's saved references.
    func history(sequences: Set<Int64>) throws -> [Message] {
        try historyAccess { index in
            let numbers = Set(sequences.map { $0 / Self.width })
            return try numbers.sorted().flatMap { try block($0, in: index).filter { sequences.contains($0.seq) } }
        }
    }

    func checkpoint() throws -> Checkpoint {
        try historyAccess { try checkpoint($0) }
    }

    /// Commit only the archive worker's state. New messages arriving during
    /// summarization survive. Restore, wipe and competing workers invalidate
    /// the old revision. Save a pending chunk before starting model work.
    @discardableResult
    func saveCheckpoint(_ data: Data, replacing revision: UUID) throws -> Checkpoint {
        try historyAccess { index in
            guard try checkpoint(index).revision == revision else { throw Failure.staleBatch }
            let updated = Checkpoint(revision: UUID(), data: data)
            try Disk.write(updated, archive(index))
            return updated
        }
    }

    func backup() throws -> Backup {
        try historyAccess { index in
            let messages = try blocks(index).flatMap { try block($0, in: index) }
            return Backup(version: 1, owner: owner, messages: messages, archive: try checkpoint(index).data)
        }
    }

    func validateBackup(_ backup: Backup) throws {
        guard backup.version == 1, backup.owner == owner else { throw Failure.invalidRequest }
        var previous: Int64 = 0
        var ids: Set<UUID> = []
        for row in backup.messages {
            guard row.seq > previous, row.seq < Int64.max, ids.insert(row.id).inserted,
                  row.involves(owner), row.from.id.valid, !row.to.isEmpty,
                  row.to.count < AssistantProfile.maxProfiles, row.to.allSatisfy({ $0.id.valid }),
                  Set(row.to.map(\.id) + [row.from.id]).count == row.to.count + 1,
                  row.at.timeIntervalSince1970.isFinite,
                  (row.to + [row.from]).allSatisfy({ (1...1024).contains($0.displayName.utf8.count) }),
                  !row.text.isEmpty, row.text.utf8.count <= Self.maxTextBytes else { throw Failure.invalidRequest }
            previous = row.seq
        }
    }

    /// Validate under the existing lock without creating a room, draining a
    /// sent copy, finishing a journal or changing any private state.
    func preflightRestore(_ backup: Backup) throws {
        try validateBackup(backup)
        guard try Disk.exists(disk.root, directory: true) else {
            guard backup.messages.isEmpty, try !Disk.exists(historyRoot, directory: true) else { throw Failure.damaged }
            return
        }
        let url = disk.root.appendingPathComponent("room.lock")
        guard try Disk.exists(url), case .acquired(let lock) = ProfileFileLock.take(url, waitSeconds: 10, shared: true)
        else { throw Failure.busy }
        defer { lock.release() }
        let head = try disk.readHead()
        guard head.change == nil, !head.reset.contains(owner),
              (backup.messages.last?.seq ?? 0) <= head.last else { throw Failure.invalidRequest }
        try disk.checkRestore(owner, rows: backup.messages)
        try checkInboxForRestore(backup.messages)
        if try Disk.exists(historyRoot, directory: true), try Disk.exists(indexFile) {
            let current = try Disk.load(Index.self, indexFile)
            guard try Disk.exists(folder(current), directory: true) else { throw Failure.damaged }
            _ = try checkpoint(current)
            for number in try blocks(current) { _ = try block(number, in: current) }
        }
    }

    /// Use under the caller's memory replacement gate. Restoring memory
    /// never mutates the delivery queue or reinstates a sender's retry keys.
    func restore(_ backup: Backup) throws {
        try validateBackup(backup)
        try access { head, _, _ in
            guard (backup.messages.last?.seq ?? 0) <= head.last else { throw Failure.invalidRequest }
            try disk.checkRestore(owner, rows: backup.messages)
            try checkInboxForRestore(backup.messages, replacing: true)
            try saveSent()
            try Disk.ensure(historyRoot)
            let replacement = Index(snapshot: UUID())
            try Disk.ensure(folder(replacement))
            try merge(backup.messages, into: replacement)
            if let data = backup.archive {
                try Disk.write(Checkpoint(revision: UUID(), data: data), archive(replacement))
            }
            try Disk.write(replacement, indexFile)
            for name in try Disk.names(historyRoot) where UUID(uuidString: name) != nil && name != replacement.snapshot.uuidString {
                try Disk.eraseDirectory(historyRoot.appendingPathComponent(name))
            }
        }
    }
}
