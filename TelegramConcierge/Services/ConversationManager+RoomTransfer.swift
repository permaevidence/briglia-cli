import Foundation

/// A break belongs to the same manager and private archive session throughout
/// planning, checked persistence and any suspended maintenance calls.
@MainActor
struct RoomTransfer {
    let history: RoomHistory
    let session: RoomHistory.Session
    let room: AssistantRoom
    let enabled: Bool

    func validate(_ manager: ConversationManager) throws {
        guard !manager.isRestoringMind, manager.roomHistory === history,
              try history.session() == session else { throw RoomHistoryError.staleSession }
    }

    /// The two complete projections include unaffected copies and live rounds.
    /// No receipt text, read result or delivery body is trusted as a source.
    func prepare(_ manager: ConversationManager, before: [Message], after: [Message],
                 rounds: [ToolInteraction], retained: [ToolInteraction], prune: Bool,
                 witness: RoomHistoryStore.Intent.Witness) throws -> RoomHistoryStore.Intent? {
        try validate(manager)
        try history.flushCommit()
        let old = RoomProjection(owner: room.owner, messages: before, rounds: rounds)
        let next = RoomProjection(owner: room.owner, messages: after, rounds: retained)
        let cut = prune && enabled
        let change: RoomHistoryChange
        if old.ids.isSubset(of: next.ids) {
            guard cut, try history.needsPrune(in: session) else { return nil }
            change = .empty
        } else {
            _ = try history.needsWork(in: session) // validate private storage before the primary write
            change = try old.change(to: next, in: room, breakID: UUID())
        }
        if let batch = manager.roomInFlight?.batch {
            let removed = change.before.subtracting(change.after)
            guard !batch.rows.contains(where: { removed.contains($0.historyID) }) else {
                throw PruneArchiveStore.Failure("A colleague delivery is still awaiting its first response")
            }
        }
        let text = history.makeText()
        return try RoomHistoryStore.Intent(witness: witness, breakID: change.breakID,
                                           prune: cut, lines: change.records.map(text.line))
    }

    func finish(inline: Bool, manager: ConversationManager, charge: RoomTurnSpend? = nil,
                unposted: Double = 0) async throws {
        try validate(manager)
        try history.flushCommit()
        guard enabled, try history.needsWork(in: session) else { return }
        let limit = manager.configuredToolSpendLimitPerTurnUSD().map { max(0, $0 - unposted) }
        let run = RoomModelRun(limit: limit, spend: charge ?? history.spend(for: manager.activeRunId)) { [weak manager] in
            guard let manager else { return false }
            return (try? self.validate(manager)) != nil
        }
        if inline { _ = try await history.finishInline(in: session, run: run) }
        else { _ = try await history.finishPending(in: session, run: run) }
        try validate(manager)
    }
}

extension RoomHistory {
    /// Under the export gate only the owning manager knows which writes
    /// succeeded. Leave uncertain renames for normal restart recovery.
    func prepareForMindExport() throws {
        do { try flushCommit() }
        catch { throw MindRoomMemory.Problem.pendingTransfer }
        guard unconfirmedWrite == nil else { throw MindRoomMemory.Problem.pendingTransfer }
    }

    /// A failed import moves the original archive back, including its
    /// journal. Recover the retry state only for that local transaction.
    func resumeAfterRollback(confirmed: UUID?, uncertain: RoomHistoryStore.Intent.Witness?) throws {
        try resumeAfterReplacement()
        guard let intent = try store.pending() else { return }
        if intent.breakID == confirmed {
            pendingCommit = intent
        } else {
            unconfirmedWrite = uncertain
        }
    }

    /// Commit the private index before acknowledging the intent. Replaying a
    /// prune after the index rename uses its original break ID, so a delayed
    /// summary cannot become visible at an unrelated save.
    func flushCommit() throws {
        guard let intent = pendingCommit else { return }
        // Unlike commitConversationChunk's top-level-only input, this
        // journal contains the difference of two complete projections.
        // Archiving a whole conversation batch can remove sends and round
        // deliveries too. Only their last live copy qualifies, verbatim
        // until a prune. Never infer departures from the archive batch alone.
        _ = try transfer(intent.change, prune: intent.prune, in: session(), archivedBatch: true)
        try PrivateStorage.fsyncDirectory(store.folder.path)
        try store.acknowledge()
        pendingCommit = nil
    }

    func confirm(_ intent: RoomHistoryStore.Intent) {
        unconfirmedWrite = nil
        pendingCommit = intent
        do { try flushCommit() }
        catch { print("[RoomHistory] Private transfer pending, will retry before reuse") }
    }

    func stage(_ intent: RoomHistoryStore.Intent) throws {
        try flushCommit()
        guard try store.pending() == nil else { throw RoomHistoryError.damagedArchive }
        unconfirmedWrite = intent.witness
        try store.stage(intent)
    }
}

extension RoomHistoryStore.Intent {
    var change: RoomHistoryChange {
        let records = lines.map {
            RoomHistoryRecord(id: $0.id, at: $0.at, source: $0.source, from: $0.from, to: $0.to, text: $0.body)
        }
        return RoomHistoryChange(before: Set(records.map(\.id)), after: [],
                                 records: records, breakID: breakID)
    }
}

extension ConversationManager {
    func awaitingRoomReply(_ message: Message) -> Bool {
        guard let batch = roomInFlight?.batch else { return false }
        return batch.overlaps(message.roomDelivery) || message.toolInteractions.contains {
            $0.results.contains { batch.overlaps($0.roomDelivery) }
        }
    }

    /// Only called by a manual prune or an over-budget automatic pass.
    /// With no conversation changes the private index is the sole commit.
    /// There is no summary anchor, history rewrite or cross-file intent.
    func pruneRoomAlone(_ room: RoomPrompt?) async throws -> Bool {
        guard let room, room.section != nil, let transfer = try beginRoomTransfer(), transfer.enabled else {
            return false
        }
        let history = transfer.history
        try history.flushCommit()
        guard history.unconfirmedWrite == nil, try history.capturePrompt() == room,
              try history.needsPrune(in: transfer.session) else { return false }
        try Task.checkCancellation()
        let activity = beginMaintenance(.pruning)
        defer { endMaintenance(activity) }
        try history.commitPrune(.empty, in: transfer.session)
        try await transfer.finish(inline: true, manager: self)
        return try history.capturePrompt() != room
    }

    func beginRoomTransfer(rounds: [ToolInteraction] = []) throws -> RoomTransfer? {
        guard !isRestoringMind else { throw RoomHistoryError.replacementInProgress }
        let current = RoomTool.current
        // Dormant, previously delivered rows still belong to this profile.
        // Never start summary work or add prompt text in solo mode.
        let room: AssistantRoom
        if let current { room = current }
        else {
            guard messages.contains(where: RoomConversation.hasRoom) || rounds.contains(where: RoomConversation.hasPeerRound),
                  let local = try AssistantRoom.local() else { return nil }
            room = local
        }
        let history = roomHistory ?? RoomHistory(archive: archiveService)
        roomHistory = history
        return try RoomTransfer(history: history, session: history.session(), room: room, enabled: current != nil)
    }

    /// No suspension from the last preimage check through both publications.
    /// After an uncertain rename, preserve the intent until a successful
    /// rewrite of the old live view or a restart chooses the disk image.
    func writeRoomBoundary(_ candidate: [Message], using encoder: JSONEncoder,
                           transfer: RoomTransfer?, rounds: [ToolInteraction] = [], prune: Bool) throws {
        let data = try encoder.encode(candidate)
        let active = rounds + activeTurnCheckpoints.values.flatMap(\.retainedInteractions)
        let intent = try transfer?.prepare(self, before: messages, after: candidate, rounds: active, retained: active,
                                           prune: prune, witness: .history(ResponsesReplayEnvelope.hash(data)))
        if let transfer, let intent {
            if case .history? = transfer.history.unconfirmedWrite { try writeHistoryFile(try encoder.encode(messages)) }
            try transfer.history.stage(intent)
            try writeHistoryFile(data, stagingRoomTransfer: true)
            transfer.history.confirm(intent)
        } else {
            try writeHistoryFile(data)
        }
        messages = candidate
        committedMessages = candidate
    }

    /// Cancellation or restart may replace even an uncommitted raw prefix
    /// with a bounded outcome. Publish only after the replacement checkpoint
    /// is durable. No maintenance requests run from recovery.
    func writeInterruptedCheckpoint(_ bounded: TurnCheckpoint, replacing original: TurnCheckpoint) throws {
        guard bounded.retainedInteractions.isEmpty, let ref = bounded.overflowReference,
              original.retainedInteractions.contains(where: RoomConversation.hasPeerRound),
              let transfer = try beginRoomTransfer(rounds: original.retainedInteractions) else {
            try writeTurnCheckpoint(bounded)
            return
        }
        if case .history? = transfer.history.unconfirmedWrite {
            try writeHistoryFile(try JSONEncoder().encode(messages))
        }
        if case .checkpoint? = transfer.history.unconfirmedWrite {
            // Restore the raw checkpoint before superseding an uncertain
            // compaction attempt with this different set of departures.
            try writeTurnCheckpoint(original)
            try transfer.history.store.acknowledge()
            transfer.history.unconfirmedWrite = nil
        }
        // A snapshot contains ordinary output, never typed deliveries. Save
        // the live carrier FIRST. On restart there is no in-memory receipt
        // proving which incoming batch was answered, so conservatively keep
        // those rows live until the next ordinary prune. Installation checks
        // every row ID against history, including a previous interrupted save.
        // Outgoing receipts and known settled batches can still depart.
        for round in original.retainedInteractions {
            for batch in round.results.compactMap(\.roomDelivery) where batch.recipient == transfer.room.owner {
                if activeRunId == original.runID, roomInFlight?.batch.overlaps(batch) != true { continue }
                guard installRoomCarrier(batch) != nil else {
                    throw PruneArchiveStore.Failure("Could not preserve interrupted colleague delivery")
                }
            }
        }
        let intent = try transfer.prepare(self, before: messages, after: messages,
            rounds: original.retainedInteractions, retained: [], prune: true, witness: .checkpoint(ref.id))
        if let intent { try transfer.history.stage(intent) }
        try writeTurnCheckpoint(bounded)
        if let intent { transfer.history.confirm(intent) }
    }

    /// Called on the exact bytes read from disk, before migration or salvage.
    /// Recovery never starts a model request. The next prune owns retries.
    func recoverRoomTransfer(historyBytes: Data) throws {
        let store = roomHistory?.store ?? RoomHistoryStore(root: StoragePaths.dataRoot)
        guard FileManager.default.fileExists(atPath: store.transferURL.path),
              let intent = try store.pending() else { return }
        let committed: Bool
        switch intent.witness {
        case .history(let digest):
            committed = ResponsesReplayEnvelope.hash(historyBytes) == digest
        case .checkpoint(let snapshot):
            let data = try TurnCheckpointStore.read(turnSalvageFileURL)
            let checkpoint = try data.map { try JSONDecoder().decode(TurnCheckpoint.self, from: $0) }
            committed = checkpoint?.activeTurnCompaction?.latestSnapshotReference.id == snapshot
                || (checkpoint?.pendingRecovery == false && checkpoint?.overflowReference?.id == snapshot)
                || messages.contains { $0.activeTurnCompaction?.latestSnapshotReference.id == snapshot
                    || $0.pruneArchiveReferences.contains(where: { $0.id == snapshot }) }
        }
        let history = roomHistory ?? RoomHistory(archive: archiveService)
        roomHistory = history
        history.unconfirmedWrite = nil
        if committed {
            history.confirm(intent)
            try history.flushCommit()
        } else {
            try store.acknowledge()
        }
    }

    /// Only the room can change inside the turn's frozen persona, and only
    /// at a transfer boundary. Reading the cached view seals publication.
    func publishedRoom(_ initial: RoomPrompt?) -> RoomPrompt? {
        guard initial != nil, let history = roomHistory, !isRestoringMind else { return nil }
        return try? history.capturePrompt()
    }
}

extension RoomProjection {
    static func unchanged(_ old: [Message], _ new: [Message], owner: AssistantRoom.ID?) -> Bool {
        guard let owner else { return true }
        return RoomProjection(owner: owner, messages: old).ids == RoomProjection(owner: owner, messages: new).ids
    }
}
