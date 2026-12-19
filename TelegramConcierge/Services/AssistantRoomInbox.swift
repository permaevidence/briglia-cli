import Foundation

extension AssistantRoom {
    enum DeliveryPoint { case idle, turn, round }

    private struct Reference: Codable, Equatable {
        let seq: Int64
        let id: UUID

        init(_ row: Message) {
            seq = row.seq
            id = row.id
        }
    }

    /// Preparation names the rows but never copies an undelivered body.
    /// Only after participant history commits can pending carry a private
    /// retry across a partial mailbox ack, sender wipe or memory replacement.
    private struct Inbox: Codable {
        var version = 2
        var heldThrough: Int64 = 0
        var preparing: [Reference]?
        var pending: RoomDelivery?
        var held: Bool?
    }

    private var inboxURL: URL { historyRoot.appendingPathComponent("delivery.json") }
    private var receiptURL: URL { historyRoot.appendingPathComponent("settled.json") }

    /// Lock order is room, then private. Settlement takes only the latter.
    /// Keep the inode outside the directory erased by a recipient wipe.
    func withInboxLock<T>(_ body: () throws -> T) throws -> T {
        let url = dataRoot.appendingPathComponent("room-delivery.lock")
        _ = try Disk.exists(url)
        guard case .acquired(let lock) = ProfileFileLock.take(url, waitSeconds: 10) else { throw Failure.busy }
        defer { lock.release() }
        return try body()
    }

    private func inbox() throws -> Inbox {
        guard try Disk.exists(historyRoot, directory: true), try Disk.exists(inboxURL) else { return Inbox() }
        var state = try Disk.load(Inbox.self, inboxURL)
        guard (1...2).contains(state.version), state.heldThrough >= 0 else { throw Failure.damaged }
        if let refs = state.preparing {
            guard state.version == 2, (1...RoomDelivery.limit).contains(refs.count),
                  Set(refs.map(\.id)).count == refs.count, refs.allSatisfy({ $0.seq > 0 && $0.seq < Int64.max }),
                  refs.map(\.seq) == Set(refs.map(\.seq)).sorted() else { throw Failure.damaged }
        }
        if let batch = state.pending {
            guard batch.valid, batch.recipient == owner else { throw Failure.damaged }
            if state.version == 2, try Disk.exists(receiptURL),
               try Disk.load([Reference].self, receiptURL) == batch.rows.map(Reference.init) {
                state.pending = nil
            }
        }
        return state
    }

    /// Caller holds room.lock, plus the private lock for mutations.
    /// A crash can publish some history blocks before the durable retry
    /// is written. Recover only those exact rows.
    /// All others remain subject to ordinary mailbox selection (and wipe).
    /// The original journal wrote bodies before history, so treat it like
    /// preparation too. Never infer delivery from an absent mailbox file.
    private func recoveredInbox(persist: Bool = true) throws -> Inbox {
        var state = try inbox()
        let legacy = state.version == 1 ? state.pending : nil
        guard let refs = state.preparing ?? legacy?.rows.map(Reference.init) else { return state }
        let stored = try deliveryHistory(sequences: Set(refs.map(\.seq)))
        var rows = state.version == 2 ? state.pending?.rows ?? [] : []
        for row in stored {
            guard refs.contains(Reference(row)), legacy?.rows.contains(row) != false else { throw Failure.damaged }
            rows.append(row)
        }
        state.version = 2
        state.preparing = nil
        state.pending = rows.isEmpty ? nil : RoomDelivery(recipient: owner, rows: rows.sorted { $0.seq < $1.seq })
        guard state.pending?.valid != false else { throw Failure.damaged }
        if persist { try Disk.write(state, inboxURL) }
        return state
    }

    /// Resolve preparation against the old snapshot before swapping it.
    /// A replacement must neither invent a receipt nor erase a durable retry.
    func checkInboxForRestore(_ rows: [Message], replacing: Bool = false) throws {
        guard try Disk.exists(historyRoot, directory: true), try Disk.exists(inboxURL) else { return }
        // Preflight is read-only. Concurrent settlement can only remove
        // rows from this snapshot. Apply checks again under both locks.
        let state: Inbox
        if replacing {
            state = try withInboxLock { try recoveredInbox() }
        } else {
            state = try recoveredInbox(persist: false)
        }
        for item in state.pending?.rows ?? [] {
            if let other = rows.first(where: { $0.seq == item.seq || $0.id == item.id }), other != item {
                throw Failure.invalidRequest
            }
        }
    }

    func takeDelivery(at point: DeliveryPoint) throws -> RoomDelivery? {
        try access(asAssistant: true, waitSeconds: point == .idle ? 0 : 0.1) { _, _, _ in
            var firstPage: [Message]?
            if try !Disk.exists(historyRoot, directory: true) {
                let page = try disk.deliveryRows(owner, at: point, heldThrough: 0)
                guard !page.isEmpty else { return nil }
                try Disk.ensure(historyRoot)
                firstPage = page
            }
            return try withInboxLock {
                var state = try recoveredInbox()
                var rows = state.pending?.rows ?? []
                var fresh: [Message] = []
                if rows.isEmpty {
                    fresh = try firstPage ?? disk.deliveryRows(owner, at: point, heldThrough: state.heldThrough)
                    guard !fresh.isEmpty else { return nil }
                } else if point != .turn && !rows.contains(where: { $0.wake && $0.seq > state.heldThrough }) {
                    // A held retry alone cannot start a turn. Include the
                    // later wake when it fits, preserving the previous retry
                    // until the new row also has a participant copy.
                    guard point == .idle,
                          let wake = try disk.deliveryRows(owner, at: .round, heldThrough: state.heldThrough).first
                    else { return nil }
                    if rows.count < RoomDelivery.limit,
                       rows.reduce(wake.text.utf8.count, { $0 + $1.text.utf8.count }) <= RoomDelivery.byteLimit {
                        fresh = [wake]
                    }
                }
                rows.append(contentsOf: fresh)
                let batch = RoomDelivery(recipient: owner, rows: rows.sorted { $0.seq < $1.seq })
                guard batch.valid else { throw Failure.damaged }
                state.version = 2
                if !fresh.isEmpty {
                    state.preparing = fresh.map(Reference.init)
                    try Disk.write(state, inboxURL)
                }
                // Renew both barriers even on replay before unlinking mail.
                try saveHistory(batch.rows)
                state.preparing = nil
                state.pending = batch
                state.held = nil
                try Disk.write(state, inboxURL)
                try disk.ack(owner, rows: batch.rows, sent: false)
                return batch
            }
        }
    }

    /// No dependency on room.lock, shared recovery or the presence of peers.
    /// A late answer cannot recreate wiped state or clear another batch.
    func finishDelivery(_ batch: RoomDelivery) throws {
        guard hasAssistantLease else { throw Failure.unavailable }
        guard batch.recipient == owner, try Disk.exists(historyRoot, directory: true) else { return }
        try withInboxLock {
            var state = try inbox()
            guard state.version == 2, state.preparing == nil, state.held != true, state.pending == batch else { return }
            state.pending = nil
            do { try Disk.write(state, inboxURL) }
            catch {
                // A failed journal replacement need not repeat paid work.
                // This bounded fallback is inert for every other batch.
                try Disk.write(batch.rows.map(Reference.init), receiptURL)
            }
        }
    }

    /// A stop holds the addressed backlog through an exact sequence cut.
    /// Rows stay available for the next natural turn. Later requests may wake.
    func holdRoomWakes(projected: Set<UUID>) throws {
        try access(asAssistant: true, waitSeconds: 0.2) { head, _, _ in
            try Disk.ensure(historyRoot)
            try withInboxLock {
                var state = try recoveredInbox()
                state.heldThrough = head.last
                // A stopped carrier already durable in chat needs no more work.
                // Leave an uncommitted round for the next turn.
                if let pending = state.pending {
                    if pending.rows.allSatisfy({ projected.contains($0.id) }) {
                        try disk.ack(owner, rows: pending.rows, sent: false)
                        state.pending = nil
                        state.held = nil
                    } else {
                        // A late completion of the stopped run must not
                        // settle this batch before it is taken again.
                        state.held = true
                    }
                }
                try Disk.write(state, inboxURL)
            }
        }
    }
}
