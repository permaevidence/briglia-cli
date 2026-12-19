import Foundation

extension ConversationManager {
    private var admitsRoom: Bool {
        isPolling && runMode == .full && roomStopsInProgress == 0 && !isRestoringMind && !admissionPaused &&
        !upgradeWorkerClosing && upgradeParkedFor == nil && standaloneTelegramUpgradeId == nil &&
        !HostQuit.shared.accepted && !archiveExitPending && !phoneExitPending &&
        workHeldReason == nil && !recoveryBlocked && checkpointWriteFailure == nil &&
        !stopIntent.isUnknown && !Task.isCancelled
    }

    /// The mailbox is the durable producer for the ambient drain. Never
    /// mirror peers into the direct-user queue or signal a waiting tool.
    func drainRoomWake() {
        guard activeRunId == nil, activeProcessingTask == nil, pendingMidTurnMessages.isEmpty,
              pendingAmbientTriggers.isEmpty, admitsRoom, roomInFlight == nil,
              let room = RoomTool.current else { return }
        do {
            let run = UUID()
            guard let batch = try room.takeDelivery(at: .idle, attempt: run),
                  let trigger = installRoomCarrier(batch) else { return }
            statusMessage = "Processing room messages..."
            startActiveProcessing(for: trigger, roomBatch: (run, batch))
        } catch { reportRoomFailure(error) }
    }

    /// Common start for human, resumed and ambient turns. The real trigger
    /// keeps its routing, permissions and reply policy when an FYI joins it.
    func beginRoomTurn(run: UUID, waking: RoomDelivery?) {
        guard activeRunId == run, admitsRoom, roomInFlight == nil, let room = RoomTool.current else { return }
        do {
            if let waking, waking.recipient == room.owner {
                roomInFlight = (run, waking)
            } else if let batch = try room.takeDelivery(at: .turn, attempt: run), installRoomCarrier(batch) != nil {
                roomInFlight = (run, batch)
            }
        } catch { reportRoomFailure(error) }
    }

    /// Replay after a crash can find the batch on an interrupted tool round,
    /// or already top-level. Reuse that projection. The synthetic trigger in
    /// the first case is only a turn handle, never another history message.
    func installRoomCarrier(_ batch: RoomDelivery) -> Message? {
        let missing = batch.missing(in: messages)
        if missing.isEmpty {
            guard batch.missing(in: committedMessages).isEmpty || saveConversation() else { return nil }
            return messages.first { $0.roomDelivery == batch } ?? batch.carrier
        }
        var carrier = RoomDelivery(recipient: batch.recipient, rows: missing).carrier
        if let index = messages.firstIndex(where: { $0.id == carrier.id }) {
            // A downgrade may have saved only the synthetic shell. Restore
            // solely from the private journal, preserving its history slot.
            let old = messages[index]
            guard old.role == .user, old.kind == .bashComplete, old.originChannel == nil,
                  old.roomDelivery == nil, old.content == RoomDelivery.fallback else { return nil }
            carrier = old
            carrier.roomDelivery = RoomDelivery(recipient: batch.recipient, rows: missing)
            messages[index] = carrier
            guard saveConversation() else {
                messages[index] = old
                return nil
            }
            return carrier
        }
        messages.append(carrier)
        guard saveConversation() else {
            messages.removeLast()
            return nil
        }
        return carrier
    }

    func attachRoomDelivery(run: UUID, to results: inout [ToolResultMessage]) {
        guard !results.isEmpty, activeRunId == run, admitsRoom, roomInFlight == nil,
              let room = RoomTool.current else { return }
        do {
            guard let batch = try room.takeDelivery(at: .round, attempt: run) else { return }
            let missing = batch.missing(in: messages, rounds: activeTurnCheckpoints[run]?.retainedInteractions ?? [])
            if !missing.isEmpty {
                results[results.count - 1].roomDelivery = RoomDelivery(recipient: room.owner, rows: missing)
            }
            roomInFlight = (run, batch)
            roomRoundDeliveryRun = run
        } catch { reportRoomFailure(error) }
    }

    /// Called only on a decoded provider reply. In particular a local spend
    /// pause, a failed render or a projection that lost the round is no receipt.
    func roomRequestAnswered(_ run: UUID?, history: [Message], rounds: [ToolInteraction], recipient: AssistantRoom.ID?) {
        guard let (owner, batch) = roomInFlight, run == owner, activeRunId == owner,
              recipient == batch.recipient,
              batch.missing(in: history, rounds: rounds).isEmpty,
              (!turnSalvageWriteFailedRuns.contains(owner) && checkpointWriteFailure == nil) ||
                batch.missing(in: committedMessages).isEmpty,
              let room = RoomTool.settlementRoom, room.owner == batch.recipient else { return }
        do {
            try room.finishDelivery(batch, attempt: owner)
            roomInFlight = nil
            if admitsRoom { checkRoomExchange(room) }
        } catch {
            showMaintenanceNotice("Could not save the room delivery receipt. Pending messages may wake this assistant again.")
        }
    }

    func endRoomTurn(run: UUID) {
        if roomRoundDeliveryRun == run { roomRoundDeliveryRun = nil }
        guard let (owner, batch) = roomInFlight, owner == run else { return }
        roomInFlight = nil
        // A failed request or a spend pause ends like other ambient work:
        // replay the saved carrier on the next turn, without a retry loop.
        // If a round disappeared before transmission, leave its wake intact.
        // Shutdown and update leave recovery to the next owner.
        guard admitsRoom, batch.missing(in: committedMessages).isEmpty,
              let room = RoomTool.settlementRoom, room.owner == batch.recipient else { return }
        do { try room.finishDelivery(batch, attempt: run) }
        catch {
            showMaintenanceNotice("Could not save the room delivery receipt. Pending messages may wake this assistant again.")
        }
    }

    func stopRoomWakes() {
        guard !isRestoringMind, !admissionPaused, upgradeParkedFor == nil,
              !upgradeWorkerClosing, let room = RoomTool.current else { return }
        do {
            let projected = RoomDelivery.receivedIDs(for: room.owner, in: committedMessages)
            try room.holdRoomWakes(projected: projected)
        }
        catch { showMaintenanceNotice("Could not save the room stop. Pending messages may wake this assistant again.") }
    }

    private func reportRoomFailure(_ error: Error) {
        if case AssistantRoom.Failure.busy = error { return }
        print("[Room] Delivery unavailable. Retrying at a later boundary.")
    }
}

extension RoomDelivery {
    /// An older run's salvage can outlive the history write that already
    /// published it, even with newer messages behind it. Never use a call
    /// ID alone to decide whether its room payload made it to disk.
    static func recovering(_ rounds: [ToolInteraction], over history: [Message]) -> [ToolInteraction] {
        var recovered = rounds
        var seen = Set<UUID>()
        for i in rounds.indices {
            for j in rounds[i].results.indices {
                guard let batch = rounds[i].results[j].roomDelivery else { continue }
                let fresh = batch.missing(in: history).filter { seen.insert($0.id).inserted }
                recovered[i].results[j].roomDelivery = fresh.isEmpty ? nil : Self(recipient: batch.recipient, rows: fresh)
            }
        }
        return recovered
    }

    func missing(in history: [Message], rounds: [ToolInteraction] = []) -> [AssistantRoom.Message] {
        let ids = Self.receivedIDs(for: recipient, in: history, rounds: rounds)
        return rows.filter { !ids.contains($0.id) }
    }

    static func receivedIDs(for recipient: AssistantRoom.ID, in history: [Message],
                            rounds: [ToolInteraction] = []) -> Set<UUID> {
        var ids = Set<UUID>()
        func include(_ batch: RoomDelivery?) {
            guard let batch, batch.recipient == recipient else { return }
            ids.formUnion(batch.rows.map(\.id))
        }
        func scan(_ interactions: [ToolInteraction]) {
            for round in interactions {
                for result in round.results { include(result.roomDelivery) }
            }
        }
        for message in history {
            include(message.roomDelivery)
            scan(message.toolInteractions)
        }
        scan(rounds)
        return ids
    }
}
