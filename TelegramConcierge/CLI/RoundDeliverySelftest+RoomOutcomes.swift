import Foundation

extension MidturnHarness {
    func roomOutcomeSection(_ root: URL, sender: AssistantRoom, receiver: AssistantRoom) async throws {
        let prior = RoomTool.currentForTesting
        let key = KeychainHelper.maxContextTokensKey
        let maximum = KeychainHelper.load(key: key)
        defer {
            RoomTool.currentForTesting = prior
            if let maximum { try? KeychainHelper.save(key: key, value: maximum) }
            else { try? KeychainHelper.delete(key: key) }
        }
        RoomTool.currentForTesting = receiver
        try PrivateStorage.ensureDirectory(root)
        let file = root.appendingPathComponent("ordinary.txt")
        try Data("ORDINARY_OBSERVATION".utf8).write(to: file)
        for responses in [false, true] {
            let restore: (() -> Void)? = responses ? try useResponses() : nil
            defer { restore?() }
            try KeychainHelper.save(key: key, value: "50000")
            let batch = try await silentReminder(sender, file: file, responses: responses, compact: false)
            if let batch { try await pairedCeiling(batch, responses: responses) }
            try KeychainHelper.save(key: key, value: "100000")
            _ = try await silentReminder(sender, file: file, responses: responses, compact: true)
        }
    }

    private func silentReasoningReply(responses: Bool) throws -> String {
        if responses {
            var thought = ResponsesSelftest.reasoning()
            thought["encrypted_content"] = "PRIVATE_FINAL_CIPHER"
            let reply = ResponsesSelftest.response([thought, ResponsesSelftest.message(BackgroundReply.marker)])
            return String(decoding: try ResponsesSelftest.json(reply), as: UTF8.self)
        }
        return #"{"id":"quiet","object":"chat.completion","model":"glm-5.3","choices":[{"index":0,"message":{"role":"assistant","content":"[SKIP]","reasoning":"PRIVATE_FINAL_THOUGHT"},"finish_reason":"stop"}],"usage":{"prompt_tokens":250,"completion_tokens":12,"total_tokens":262}}"#
    }

    private func silentReminder(_ sender: AssistantRoom, file: URL, responses: Bool, compact: Bool) async throws -> RoomDelivery? {
        let tag = "reminder responses=\(responses) compact=\(compact)"
        let manager = await roundFresh()
        let context = MultiAssistant.contextOverrideForTesting
        defer {
            ConversationManager.roundDeliveryInterleaveForTesting = nil
            MultiAssistant.contextOverrideForTesting = context
            manager._testSetPolling(false)
        }
        let peer = "ROUND_PEER_\(responses)_\(compact)"
        let hostile = MarkerNeutralizer.reservedPrefix + "hostile"
        var receipt: UUID?
        onceAt("after-reads") {
            receipt = try? sender.send(to: ["Dune"], text: peer + " " + hostile, wake: true, key: peer).id
        }
        var replies = [tools([("ordinary", "read_file", ["path": file.path])], responses: responses)]
        if compact {
            // The second model answer settles the delivery. Its measured
            // delta forces the completed first round into a real snapshot.
            replies.append(CompactionScript.reply(responses: responses, text: nil,
                calls: [("retained", "read_file", ["path": file.path])], tokens: 120_000))
            replies.append(text("EARLIER_ORDINARY_WORK", responses: responses))
        }
        replies.append(try silentReasoningReply(responses: responses))
        server.script(replies)
        manager._testSetPolling(true)
        manager._testStartTurn(for: Message(role: .user, content: "[SCHEDULED REMINDER]\nCHECK_NOW", kind: .reminderFired))
        let idle = await manager._testAwaitIdle()
        manager._testSetPolling(false)
        let bodies = requestBodies()
        guard idle, bodies.count == replies.count, let receipt, let final = manager.committedMessages.last else {
            check("\(tag) completed the scripted rounds", false, "requests=\(bodies.count)")
            return nil
        }
        let batch = results(manager).compactMap(\.roomDelivery).first
        let secret = responses ? "PRIVATE_FINAL_CIPHER" : "PRIVATE_FINAL_THOUGHT"
        check("\(tag) typed batch arrived only at the tool boundary and settled",
              !bodies[0].contains(peer) && occurrences(peer, in: bodies[1]) == 1 && !bodies[1].contains(hostile) &&
              manager.roomInFlight == nil && manager._testMessages.compactMap(\.roomDelivery).isEmpty &&
              (compact ? batch == nil : batch?.rows.first?.id == receipt))
        check("\(tag) durable silent outcome survives settlement and prefix removal",
              final.silentRoomOutcome && final.content == BackgroundReply.marker && final.hasFinalReasoningPayload &&
              savedConversationText().contains(secret) && (final.activeTurnCompaction != nil) == compact)
        if compact {
            check("\(tag) settled receipt left the active prefix before the final answer",
                  bodies[2].contains("ACTIVE TURN COMPACTION") && !bodies[2].contains(peer) &&
                  bodies[3].contains("EARLIER_ORDINARY_WORK"))
        } else {
            let live = RoomRequestProjection.currentMessage(final)
            let service = manager.openRouterService
            let route = await service.executionContext(modelOverride: nil, providerOverride: nil,
                reasoningEffortOverride: nil, textOnlyOverride: nil, lane: .main)
            var request = ASFixtures.conversation(manager.committedMessages, rounds: [], omitAmbient: true)
            request.roomOwner = batch?.recipient
            let capture = await ASFixtures.capture(service, request, route)
            let replay = String(decoding: capture ?? Data(), as: UTF8.self)
            check("\(tag) retained typed result authorizes full live replay cost",
                  live?.hasFinalReasoningPayload == true && live?.measuredTokens == final.measuredTokens &&
                  live?.content == BackgroundReply.marker && ActiveTurnBudget.message(final) > 0 &&
                  replay.contains(secret) && replay.contains(peer) && !replay.contains(hostile))
            var legacy = final
            legacy.silentRoomOutcome = false
            let solo = RoomRequestProjection(owner: nil).message(legacy)
            check("\(tag) pre-flag tool receipt alone identifies the silent outcome",
                  solo?.content == "" && solo?.hasFinalReasoningPayload == false && solo?.measuredTokens == nil)
        }

        // Compaction alone detaches the final while paired. In the other
        // case remove the participant, leaving the receipt on disk.
        if !compact { MultiAssistant.contextOverrideForTesting = nil }
        let restarted = await restart()
        let projected = RoomRequestProjection.current.history(restarted._testMessages).last
        check("\(tag) projection keeps work and drops only the final and aggregate measurements",
              projected?.content == "" && projected?.hasFinalReasoningPayload == false &&
              projected?.measuredTokens == nil && projected?.measuredToolTokens == nil &&
              projected?.toolInteractions.count == 1 && restarted.estimatedFinalReasoningTokens(final) == 0)
        server.clear()
        server.script([text("continued", responses: responses)])
        restarted._testStartTurn(for: user("continue ordinary work"))
        let done = await restarted._testAwaitIdle()
        let wire = requestBodies().first ?? ""
        let items = ASFixtures.items(server.completeRequests.first?.body ?? Data())
        let replayed = items.contains { ASFixtures.role($0) == "assistant" && ASFixtures.text($0).contains(BackgroundReply.marker) }
        check("\(tag) reload preserves work without leaking private final replay",
              done && requestBodies().count == 1 && !replayed && !wire.contains(secret) && wire.contains("CHECK_NOW") &&
              (compact ? wire.contains("EARLIER_ORDINARY_WORK") : wire.contains("ORDINARY_OBSERVATION") && !wire.contains(peer)) &&
              restarted.committedMessages.last?.content == "continued" && savedConversationText().contains(secret))
        return batch
    }

    private func pairedCeiling(_ batch: RoomDelivery, responses: Bool) async throws {
        let tag = "paired responses=\(responses)"
        let manager = await roundFresh()
        let row = batch.rows[0]
        var history: [Message] = []
        for n in 1...760 {
            let wake = AssistantRoom.Message(seq: Int64(n), id: UUID(), at: ASFixtures.now, from: row.from,
                to: row.to, wake: true, text: "RECLAIM_WAKE")
            history.append(RoomDelivery(recipient: batch.recipient, rows: [wake]).carrier)
            var reply = Message(role: .assistant, content: BackgroundReply.marker, timestamp: ASFixtures.now,
                finalReasoning: .string("RECLAIM_REASONING"), measuredToolTokens: 700_000, measuredTokens: 900_000)
            reply.silentRoomOutcome = true
            history.append(reply)
        }
        let livePair = Array(history.prefix(2))
        let room = RoomPrompt(section: nil)
        let liveKey = PruneSummaryRetention.compose(history, limit: .defaultValue).includingRoom(room).renderKey
        let selected = Set(history.indices.filter { history[$0].roomDelivery != nil })
        let removed = manager.pruneCompressibleUserMessages(upToIndex: history.count, in: &history, selected: selected)
        manager._testSeedHistory(history)
        let fresh = await restart()
        let rows = fresh._testMessages
        let view = PruneSummaryRetention.compose(rows, limit: .defaultValue).includingRoom(room)
        fresh._testSetPromptMeasurement(900_000, key: liveKey)
        check("\(tag) pruned wake invalidates the live prompt measurement",
              removed == 760 && rows.count == 1520 && fresh.promptMeasurement(for: view) == nil)
        fresh._testSetPromptMeasurement(nil, key: PruneSummaryRetention.emptyRenderKey)
        let tools = AvailableTools.all(includeWebSearch: false, editing: .standard)
        let dir = FileManager.default.temporaryDirectory
        let persona = PromptPersona.live().withRoom(room)
        func estimate(_ input: [Message]) async throws -> (Int, Int) {
            let value = try await fresh.openRouterService.activeTurnRequestEstimate(messages: input, rounds: [],
                images: dir, documents: dir, tools: tools, calendar: nil, email: nil, summaries: [], totalChunks: 0,
                date: ASFixtures.now, deferred: [], persona: persona)
            return (value.tokens, value.fixedTextTokens)
        }
        let question = user("ordinary paired question")
        let baseline = try await estimate([question])
        let actual = try await estimate(rows + [question])
        let live = try await estimate(livePair + [question])
        let split = try await estimate([livePair[1], question])
        let plan = fresh.buildPrunePlan(for: rows, totalTokens: 90_000, targetTokens: 10_000,
                                        protectedIndex: nil, providerIsLMStudio: false)
        check("\(tag) both full estimates reclaim detached outcomes and retain live replies",
              tools.contains { $0.function.name == "room" } && actual == baseline && split == baseline &&
              actual.0 < 50_000 && live.0 > actual.0 && live.1 > actual.1 && plan.isEmpty &&
              fresh.estimatedHistoryTokens(rows, isLMStudio: false) == 0 &&
              fresh.estimatedHistoryTokens(livePair, isLMStudio: false) > fresh._testPromptTokens(livePair[0]))
        let detached = livePair[1]
        check("\(tag) isolated outcome carries no measured or estimated cost",
              !detached.isTokenCountMeasured && detached.displayTokenCount == 0 && ActiveTurnBudget.message(detached) == 0 &&
              fresh._testPromptTokens(detached) == 0 && fresh.estimatedFinalReasoningTokens(detached) == 0 &&
              fresh.toolTokensForMessage(detached, isLMStudio: false) == 0)
        server.script([text("ordinary paired answer", responses: responses)])
        fresh._testStartTurn(for: question)
        let idle = await fresh._testAwaitIdle()
        let wire = requestBodies().first ?? ""
        let items = ASFixtures.items(server.completeRequests.first?.body ?? Data())
        check("\(tag) full first request fits 50k after 760 pruned wakes and reload",
              idle && fresh.configuredMaxContextTokens() == 50_000 && requestBodies().count == 1 &&
              server.completeRequests.first?.target.hasSuffix(responses ? "/responses" : "/chat/completions") == true &&
              wire.contains("Shared log of the assistants") && wire.contains(question.content) &&
              !wire.contains("RECLAIM_") && !wire.contains(RoomDelivery.fallback) &&
              !items.contains { ASFixtures.role($0) == "assistant" } && fresh._testMessages.last?.content == "ordinary paired answer")
        let durable = fresh.committedMessages.filter(\.silentRoomOutcome)
        check("\(tag) request leaves all typed silent records intact",
              durable.count == 760 && durable.allSatisfy {
                  $0.content == BackgroundReply.marker && $0.measuredTokens == 900_000 &&
                      $0.finalReasoning?.responsesString == "RECLAIM_REASONING"
              })
    }
}
