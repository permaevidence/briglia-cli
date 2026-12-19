import Foundation

extension AssistantRoom {
    enum DeliveryPoint { case idle, turn, round }

    /// The private half of the transfer from shared mail to an active
    /// projection. One bounded batch, including bodies, until a provider
    /// answers or a failed turn commits it. Outside the replaceable archive and
    /// backups, inside the generation's wipe root.
    private struct Inbox: Codable {
        var version = 1
        var heldThrough: Int64 = 0
        var pending: RoomDelivery?
    }

    private var inboxURL: URL { historyRoot.appendingPathComponent("delivery.json") }

    private func inbox() throws -> Inbox {
        guard try Disk.exists(historyRoot, directory: true), try Disk.exists(inboxURL) else { return Inbox() }
        let state = try Disk.load(Inbox.self, inboxURL)
        guard state.version == 1, state.heldThrough >= 0 else { throw Failure.damaged }
        if let batch = state.pending {
            guard batch.valid, batch.recipient == owner else { throw Failure.damaged }
        }
        return state
    }

    private func writeInbox(_ state: Inbox) throws {
        try Disk.ensure(historyRoot)
        try Disk.write(state, inboxURL)
    }

    /// An interrupted delivery can already be acknowledged in shared mail.
    /// Its private retry must still merge cleanly after memory replacement.
    func checkInboxForRestore(_ rows: [Message]) throws {
        guard let pending = try inbox().pending else { return }
        for item in pending.rows {
            if let other = rows.first(where: { $0.seq == item.seq || $0.id == item.id }), other != item {
                throw Failure.invalidRequest
            }
        }
    }

    /// The only callback under the store lock is a synchronous private file
    /// write. Repeating the write renews an interrupted durability barrier.
    /// Both history merge and unlink are idempotent, including a partial ack.
    func takeDelivery(at point: DeliveryPoint) throws -> RoomDelivery? {
        try access(asAssistant: true, waitSeconds: point == .idle ? 0 : 0.1) { _, _, _ in
            var state = try inbox()
            let batch: RoomDelivery
            if let pending = state.pending {
                let canWake = pending.rows.contains { $0.wake && $0.seq > state.heldThrough }
                if point != .turn && !canWake {
                    // A held batch alone never wakes us. Do not let it block
                    // a later wake, even if the earlier process died mid-ack.
                    guard point == .idle else { return nil }
                    let fresh = try disk.deliveryRows(owner, at: .round, heldThrough: state.heldThrough)
                    guard !fresh.isEmpty else { return nil }
                }
                batch = pending
            } else {
                let rows = try disk.deliveryRows(owner, at: point, heldThrough: state.heldThrough)
                guard !rows.isEmpty else { return nil }
                batch = RoomDelivery(recipient: owner, rows: rows)
                guard batch.valid else { throw Failure.damaged }
                state.pending = batch
            }
            try commitDelivery(batch.rows) { _ in try writeInbox(state) }
            return batch
        }
    }

    /// Stale turn teardown cannot settle a newer delivery.
    func finishDelivery(_ batch: RoomDelivery) throws {
        try access(asAssistant: true, waitSeconds: 0.2) { _, _, _ in
            var state = try inbox()
            guard state.pending == batch else { return }
            state.pending = nil
            try writeInbox(state)
        }
    }

    /// A stop holds the addressed backlog through an exact sequence cut.
    /// Rows stay available for the next natural turn. Later requests may wake.
    func holdRoomWakes(projected: Set<UUID>) throws {
        try access(asAssistant: true, waitSeconds: 0.2) { head, _, _ in
            var state = try inbox()
            state.heldThrough = head.last
            // A stopped carrier already durable in chat needs no more work.
            // Leave a journal-only or uncommitted round for the next turn.
            if let pending = state.pending, pending.rows.allSatisfy({ projected.contains($0.id) }) {
                state.pending = nil
            }
            try writeInbox(state)
        }
    }
}
