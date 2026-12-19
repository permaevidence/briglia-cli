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
        var attempt: UUID?
    }

    private struct WakeHold: Codable {
        let through: Int64
        let projected: [Reference]
    }

    private var inboxURL: URL { historyRoot.appendingPathComponent("delivery.json") }
    private var holdURL: URL { historyRoot.appendingPathComponent("held-wakes.json") }

    // Each run can answer several batches. A delayed writer must never
    // replace another run's evidence, even for an identical reissued batch.
    private func receiptURL(_ batch: RoomDelivery, attempt: UUID?) -> URL {
        guard let attempt else { return historyRoot.appendingPathComponent("settled.json") }
        return historyRoot.appendingPathComponent("settled-\(attempt)-\(batch.rows[0].id).json")
    }

    /// Lock order is room, then private. Settlement takes only the latter.
    /// Keep the inode outside the directory erased by a recipient wipe.
    func withInboxLock<T>(opportunistic: Bool = false, _ body: () throws -> T) throws -> T {
        let url = dataRoot.appendingPathComponent("room-delivery.lock")
        _ = try Disk.exists(url)
        let lock: ProfileFileLock
        switch ProfileFileLock.take(url, waitSeconds: opportunistic ? 0 : 10) {
        case .acquired(let acquired): lock = acquired
        case .busy: throw Failure.busy
        case .failed: throw Failure.damaged
        }
        defer { lock.release() }
        return try body()
    }

    private func inbox() throws -> Inbox {
        guard try Disk.exists(historyRoot, directory: true), try Disk.exists(inboxURL) else { return Inbox() }
        let state = try Disk.load(Inbox.self, inboxURL)
        guard (1...2).contains(state.version), state.heldThrough >= 0 else { throw Failure.damaged }
        if let refs = state.preparing {
            guard state.version == 2, (1...RoomDelivery.limit).contains(refs.count),
                  Set(refs.map(\.id)).count == refs.count, refs.allSatisfy({ $0.seq > 0 && $0.seq < Int64.max }),
                  refs.map(\.seq) == Set(refs.map(\.seq)).sorted() else { throw Failure.damaged }
        }
        if let batch = state.pending {
            guard batch.valid, batch.recipient == owner else { throw Failure.damaged }
        }
        return state
    }

    /// A receipt is authoritative even if cleanup never ran. Remove it
    /// only after the cleared journal has passed its directory barrier.
    private func reconcileReceipt(_ state: inout Inbox, persist: Bool) throws {
        guard state.version == 2, state.held != true, state.preparing == nil,
              let batch = state.pending else { return }
        let url = receiptURL(batch, attempt: state.attempt)
        guard try Disk.exists(url), try Disk.load([Reference].self, url) == batch.rows.map(Reference.init) else { return }
        state.pending = nil
        state.attempt = nil
        if persist {
            try Disk.write(state, inboxURL)
            try Disk.remove(url)
        }
    }

    /// Caller holds room.lock, plus the private lock for mutations.
    /// A crash can publish some history blocks before the durable retry
    /// is written. Recover only those exact rows.
    /// All others remain subject to ordinary mailbox selection (and wipe).
    /// The original journal wrote bodies before history, so treat it like
    /// preparation too. Never infer delivery from an absent mailbox file.
    private func recoveredInbox(persist: Bool = true) throws -> Inbox {
        var state = try inbox()
        try reconcileReceipt(&state, persist: persist)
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

    func takeDelivery(at point: DeliveryPoint, attempt: UUID? = nil) throws -> RoomDelivery? {
        try access(asAssistant: true, waitSeconds: point == .idle ? 0 : 0.1) { _, _, _ in
            var firstPage: [Message]?
            if try !Disk.exists(historyRoot, directory: true) {
                let page = try disk.deliveryRows(owner, at: point, heldThrough: 0)
                guard !page.isEmpty else { return nil }
                try Disk.ensure(historyRoot)
                firstPage = page
            }
            return try withInboxLock(opportunistic: true) {
                var state = try recoveredInbox()
                try applyWakeHold(to: &state)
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
                state.attempt = attempt
                try Disk.write(state, inboxURL)
                try disk.ack(owner, rows: batch.rows, sent: false)
                return batch
            }
        }
    }

    /// Publish evidence BEFORE trying either lock. Never create a directory
    /// here or write a journal from an unlocked snapshot. An interrupted
    /// cleanup is replayed by the next take or memory replacement.
    func finishDelivery(_ batch: RoomDelivery, attempt: UUID? = nil) throws {
        guard hasAssistantLease else { throw Failure.unavailable }
        func matches(_ state: Inbox) throws -> Bool {
            guard state.version == 2, state.preparing == nil, state.held != true,
                  state.attempt == attempt, state.pending == batch else { return false }
            return try !Disk.exists(holdURL)
        }
        guard batch.recipient == owner, try matches(inbox()) else { return }
        let url = receiptURL(batch, attempt: attempt)
        do {
            try Disk.write(batch.rows.map(Reference.init), url)
        } catch {
            // If only the receipt path failed, the journal can still settle.
            try withInboxLock {
                var state = try inbox()
                guard try matches(state) else { return }
                state.pending = nil
                state.attempt = nil
                try Disk.write(state, inboxURL)
            }
            return
        }
        do {
            try withInboxLock(opportunistic: true) {
                var state = try inbox()
                guard try matches(state) else { return }
                try reconcileReceipt(&state, persist: true)
            }
        } catch Failure.busy {
            // The receipt alone is sufficient.
        } catch {
            print("[Room] Delivery settled. Journal cleanup will retry.")
        }
    }

    /// The atomic head rename commits a sequence, including an unfinished
    /// append redo. On contention sample just that publication, never the
    /// partly updated mail directory. No wall clock or later drain sets the cut.
    func holdRoomWakes(projected: Set<UUID>) throws {
        func record(_ through: Int64) throws {
            guard through > 0 else { return }
            try Disk.ensure(historyRoot)
            let pending = try inbox().pending?.rows ?? []
            let saved = pending.filter { projected.contains($0.id) }.map(Reference.init)
            try Disk.write(WakeHold(through: through, projected: saved), holdURL)
        }
        do {
            try access(asAssistant: true, waitSeconds: 0.2) { head, _, _ in try record(head.last) }
        } catch Failure.busy {
            guard hasAssistantLease, let doc = try AssistantRegistry.read(disk.registry),
                  let me = doc.record(owner.profile), me.state == "active", ID(me) == owner else {
                throw Failure.unavailable
            }
            guard try Disk.exists(disk.headFile) else { return }
            try record(disk.readHead().last)
        }
    }

    /// Under both locks, before any selection. Retrying after a crash can
    /// repeat an ack, but cannot move the cut forward or hold a newer wake.
    private func applyWakeHold(to state: inout Inbox) throws {
        guard try Disk.exists(holdURL) else { return }
        let hold = try Disk.load(WakeHold.self, holdURL)
        guard hold.through > 0, hold.through < Int64.max else { throw Failure.damaged }
        state.heldThrough = max(state.heldThrough, hold.through)
        if let pending = state.pending, pending.rows.allSatisfy({ $0.seq <= hold.through }) {
            if pending.rows.map(Reference.init) == hold.projected {
                try disk.ack(owner, rows: pending.rows, sent: false)
                state.pending = nil
                state.held = nil
            } else {
                state.held = true
            }
            state.attempt = nil
        }
        try Disk.write(state, inboxURL)
        try Disk.remove(holdURL)
        try PrivateStorage.fsyncDirectory(historyRoot.path)
    }
}
