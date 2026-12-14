import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Decode the socket's JSON strictly. In particular, JSON booleans also
/// bridge to NSNumber and can otherwise pass a check for Int zero or one.
struct HostActivityReading: Equatable {
    let state: String
    let since: Int
    let started: Int
    let finished: Int

    init?(_ reply: [String: Any]?) {
        guard let block = reply?["activity"] as? [String: Any],
              Set(block.keys) == ["state", "since", "turns_started", "turns_finished"] else { return nil }
        func integer(_ key: String) -> Int? {
            guard let number = block[key] as? NSNumber,
                  ["i", "l", "q", "I", "L", "Q"].contains(String(cString: number.objCType)) else { return nil }
            return number as? Int
        }
        guard let state = block["state"] as? String, let since = integer("since"),
              since > 1_600_000_000, since <= Int(Date().timeIntervalSince1970),
              let started = integer("turns_started"), let finished = integer("turns_finished"),
              finished >= 0, started >= finished, started - finished <= 1,
              state == (started == finished ? "idle" : "working") else { return nil }
        self.state = state
        self.since = since
        self.started = started
        self.finished = finished
    }

    func idle(after count: Int) -> Bool {
        state == "idle" && started == count && finished == count
    }
}

extension HostContractSocket {
    @MainActor
    static func activity(_ log: HostCheckLog, manager: ConversationManager) async {
        func poll() async -> HostActivityReading? {
            HostActivityReading(await ask(["type": "host_status"], reply: "host_status_result"))
        }
        let initial = await poll()
        let setupReplies = ConversationManager.setupRepliesForTesting
        // The socket lab has no provider. Drive app ingress without launching
        // any polling services, then stand in only for the model/tool loop.
        guard manager.runMode == .setup else { return log.check("HA1 the socket lab starts in setup mode", false) }
        manager.isPolling = true
        defer {
            manager.isPolling = false
            manager.turnResponseForTesting = nil
        }
        _ = await manager.sendFromApp(text: "setup exchange", attachments: [])
        let setup = await poll()
        log.check("HA1 a setup exchange leaves the initial idle state and both zero counters unchanged",
                  ConversationManager.setupRepliesForTesting == setupReplies + 1
                    && setup == initial && initial?.idle(after: 0) == true)

        manager.runMode = .full
        let idle = await poll()
        log.check("HA2 full mode starts idle with the same recorder", idle == initial && idle != nil)
        let answer = ConversationManager.ToolAwareResponse(
            finalText: "offline answer", finalReasoning: nil, finalReasoningDetails: nil, compactToolLog: nil,
            toolInteractions: [], accessedProjects: nil, measuredToolTokens: nil, measuredUserTokens: nil,
            measuredAssistantTokens: nil, measuredAssistantCompletionTokens: nil, editedFilePaths: [],
            generatedFilePaths: [], subagentSessionEvents: [])
        var senderReady = false
        var hold = true
        manager.turnResponseForTesting = {
            senderReady = true
            while hold { try await Task.sleep(nanoseconds: 10_000_000) }
            return answer
        }
        let beforeStart = Int(Date().timeIntervalSince1970)
        _ = await manager.sendFromApp(text: "first turn", attachments: [])
        let working = await poll()
        log.check("HA3 app ingress starts one main turn",
                  working?.state == "working" && working?.started == 1 && working?.finished == 0
                    && (working?.since ?? 0) >= beforeStart)
        // The turn installs its sender before entering the model loop. Cross
        // a whole-second boundary so a reset of since would also be visible.
        let ready = await HostContractLab.waitUntilAsync(3) {
            senderReady && Int(Date().timeIntervalSince1970) > (working?.since ?? 0)
        }
        let progress = ToolCall(id: "ha-progress", type: "function", function: FunctionCall(
            name: "mid_turn_message_user", arguments: #"{"text":"offline progress"}"#))
        let result = try? await manager.toolExecutor.execute(progress)
        let stillWorking = await poll()
        log.check("HA3a mid-turn delivery keeps the same working span and finishes no turn",
                  ready && result != nil && manager.messages.last?.content == "offline progress"
                    && stillWorking?.state == "working" && stillWorking == working)
        hold = false
        await manager.activeProcessingTask?.value
        let answered = await poll()
        log.check("HA4 only the final reply returns to idle, advances since and finishes the turn once",
                  stillWorking == working && answered?.idle(after: 1) == true
                    && (answered?.since ?? 0) > (working?.since ?? 0)
                    && manager.messages.last?.content == answer.finalText)

        let maintenance = manager._testBeginMaintenance()
        let pruning = await poll()
        manager._testEndMaintenance(maintenance)
        let registry = SubagentBackgroundRegistry.shared
        let handle = SubagentBackgroundRegistry.Handle(id: "host-activity", subagentType: "general",
                                                       description: "offline work", startedAt: Date())
        await registry._testRegisterRunning(handle)
        let running = await poll()
        await registry._testMarkCompleted(id: handle.id, result: .init(
            sessionId: "activity", isNewSession: true, finalMessage: "finished", turnsUsed: 1,
            toolsCalled: [], filesTouched: [], spendUSD: 0, error: nil))
        let queued = await poll()
        log.check("HA5 pruning and a subagent running and finishing on its own leave activity unchanged",
                  answered != nil && pruning == answered && running == answered && queued == answered)

        // No poll between the delivery starting a main turn and its end.
        await manager._testSubagentDrainOnly()
        await manager.activeProcessingTask?.value
        let quick = await poll()
        log.check("HA6 a background result delivered between polls advances both counters once",
                  quick?.idle(after: 2) == true && manager.messages.contains { $0.kind == .subagentComplete }
                    && manager.messages.last?.content == answer.finalText)

        manager.error = nil
        manager.turnResponseForTesting = { throw URLError(.badServerResponse) }
        manager._testStartTurn(for: Message(role: .user, content: "fail", originChannel: ConversationManager.appChannelAddress))
        await manager.activeProcessingTask?.value
        let failed = await poll()
        log.check("HA7 a failed main turn finishes once", manager.error != nil && failed?.idle(after: 3) == true)

        // A stopped owner may release the slot immediately or keep it until
        // checkpoint salvage. Await the original task even after early release.
        manager.turnResponseForTesting = {
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return answer
        }
        for checkpoint in [false, true] {
            let trigger = Message(role: .user, content: "stop me")
            manager._testStartTurn(for: trigger)
            let task = manager.activeProcessingTask
            if checkpoint, let run = manager.activeRunId {
                var record = TurnCheckpoint(runID: run, taskMessageID: trigger.id)
                record.generation = 1
                manager.activeTurnCheckpoints[run] = record
            }
            let busy = await poll()
            await manager._testStop()
            await task?.value
            let stopped = await poll()
            let count = checkpoint ? 5 : 4
            log.check("HA8 /stop finishes once including late teardown (checkpoint \(checkpoint))",
                      busy?.state == "working" && busy?.started == count && task?.isCancelled == true
                        && stopped?.idle(after: count) == true)
        }

        // The active run's open claim scope engages the restore gate.
        // A held turn owns the slot even when it never reaches the model.
        let held = ConversationManager.turnsHeldByRestoreGateForTesting
        let dropped = ConversationManager.turnsDroppedAfterReplacementForTesting
        manager.turnResponseForTesting = { return answer }
        let gate = manager.beginMindRestore()
        manager._testStartTurnOnly(for: Message(role: .user, content: "before replacement"))
        let waiting = await HostContractLab.waitUntilAsync(5) {
            ConversationManager.turnsHeldByRestoreGateForTesting > held
        }
        let blocked = await poll()
        await manager.invalidateArchiveJobForReplacedHistory()
        if gate { manager.endMindRestore() }
        await manager.activeProcessingTask?.value
        let replaced = await poll()
        log.check("HA9 a turn dropped after history replacement returns to idle exactly once",
                  gate && waiting && blocked?.state == "working" && blocked?.started == 6
                    && ConversationManager.turnsDroppedAfterReplacementForTesting == dropped + 1
                    && replaced?.idle(after: 6) == true)

        await finalDeliveryActivity(log, manager: manager, answer: answer, poll: poll)
    }

    @MainActor
    private static func finalDeliveryActivity(_ log: HostCheckLog, manager: ConversationManager,
                                              answer: ConversationManager.ToolAwareResponse,
                                              poll: () async -> HostActivityReading?) async {
        let telegram = SVRecordingChannel(kind: .telegram)
        let address = ChannelAddress(kind: .telegram, chatId: "42")
        let savedChannels = manager.channels
        let savedClock = ParkedOutboundQueue.clockOverrideForTesting
        let clock = ParkedOutboundSelftest.SimClock()
        ParkedOutboundQueue.clockOverrideForTesting = { clock.t }
        defer {
            ParkedOutboundQueue.clockOverrideForTesting = savedClock
            manager.channels = savedChannels
        }
        manager._svRegisterChannel(telegram)
        telegram.hold(call: 1)
        manager._testStartTurn(for: Message(role: .user, content: "wire reply", originChannel: address))
        let wireTask = manager.activeProcessingTask
        let sending = await HostContractLab.waitUntilAsync(5) { telegram.hasStarted(call: 1) }
        let onWire = await poll()
        log.check("HA10 saving the final answer does not finish a suspended wire send",
                  sending && manager.messages.last?.content == answer.finalText && telegram.delivered.isEmpty
                    && onWire?.state == "working" && onWire?.started == 7 && onWire?.finished == 6)
        telegram.release(call: 1)
        await wireTask?.value
        let sent = await poll()
        log.check("HA10a final wire delivery finishes once",
                  telegram.delivered == [answer.finalText] && sent?.idle(after: 7) == true)

        // The app delivers text through history. Its successful no-op send
        // must still trigger the due queue, without waiting for Telegram.
        let media = SVRecordingChannel(kind: .app)
        manager._svRegisterChannel(AppLocalChannel(
            onPhoto: { _, _, _ in },
            onDocument: { _, name, _, _ in try? await media.sendText(chatId: "app", text: name) }))
        manager.parkedOutbound.park("older", address: address)
        manager.parkedOutbound.park("later", address: address)
        clock.t += ParkedOutboundQueue.backoffSchedule[0]
        telegram.hold(call: 2)
        _ = await manager.sendFromApp(text: "local reply", attachments: [])
        // Bound the wait so an inline flush fails the test without deadlocking it.
        let retrying = await HostContractLab.waitUntilAsync(5) {
            telegram.hasStarted(call: 2) && manager.activeProcessingTask == nil
        }
        let duringRetry = await poll()
        log.check("HA11 the local reply finishes once while an older Telegram retry is held",
                  retrying && manager.messages.last?.content == answer.finalText
                    && manager.parkedOutbound.isFlushing && telegram.callCount == 2
                    && telegram.delivered == [answer.finalText] && duringRetry?.idle(after: 8) == true)
        telegram.release(call: 2)
        let drained = await HostContractLab.waitUntilAsync(5) {
            !manager.parkedOutbound.isFlushing && manager.parkedOutbound.isEmpty
        }
        let afterRetry = await poll()
        log.check("HA11a the retry drains in order once without another finish",
                  drained && telegram.delivered == [answer.finalText, "older", "later"]
                    && afterRetry == duringRetry && afterRetry != nil)

        // Queue a real document through the tool and suspend its app delivery.
        let file = manager.documentsDirectory.appendingPathComponent("activity.txt")
        let executor = manager.toolExecutor
        manager.turnResponseForTesting = {
            try PrivateStorage.writeAtomically(Data("offline".utf8), to: file)
            let args = try JSONEncoder().encode(["file_path": file.path])
            let call = ToolCall(id: "ha-document", type: "function", function: FunctionCall(
                name: "send_document_to_chat", arguments: String(decoding: args, as: UTF8.self)))
            _ = try await executor.execute(call)
            return answer
        }
        media.hold(call: 1)
        _ = await manager.sendFromApp(text: "include a document", attachments: [])
        let mediaTask = manager.activeProcessingTask
        let delivering = await HostContractLab.waitUntilAsync(5) { media.hasStarted(call: 1) }
        let duringMedia = await poll()
        log.check("HA12 the final text is visible but the turn still owns its document delivery",
                  delivering && manager.messages.last?.content == answer.finalText && media.delivered.isEmpty
                    && duringMedia?.state == "working" && duringMedia?.started == 9 && duringMedia?.finished == 8)
        media.release(call: 1)
        await mediaTask?.value
        let afterMedia = await poll()
        log.check("HA12a completing the document finishes the turn once",
                  media.delivered == [file.lastPathComponent] && afterMedia?.idle(after: 9) == true)
    }
}
