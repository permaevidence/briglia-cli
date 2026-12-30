import Foundation

/// One full context, one summary: over the maximum and below the ceiling the
/// history is summarized with ONE background request while the turn keeps
/// working, whatever the size of a single earlier turn. Bounded parts follow
/// only a request the model refused as too long.
enum BackgroundPruneSelftestOneSummary {
    static let partsMarker = "[ACTIVE TURN COMPACTION — maintenance]"
    static let partsText = "Fixture summary in parts: facts delta and epsilon kept."

    @MainActor static func run(_ h: BackgroundPruneSelftestHarness) async {
        await longCheapTurn(h)
        await bigTurn(h)
        await refusedAsTooLong(h)
        await refusedForAnotherReason(h)
        await bothRequestsRefused(h)
        await staleMeasurement(h)
        await refusedAfterToolCall(h)
        await refusedWhileWaiting(h)
        await unrelatedRefusalAfterApply(h)
        h.server.routedStatus = nil
    }

    // MARK: Fixtures

    /// Short earlier turns, then one turn of `rounds` steps (~`size`
    /// characters each) recorded over the Responses route, every third one
    /// with a picture.
    @MainActor static func history(_ h: BackgroundPruneSelftestHarness, rounds: Int, size: Int, replay: Bool,
                                   label: String = "newest") -> [Message] {
        var history = h.prunableHistory(pairs: 3, size: 400, label: "small")
        let base = Date().addingTimeInterval(-3_600)
        history.append(Message(role: .user, content: "\(label) question", timestamp: base))
        var assistant = Message(role: .assistant, content: "\(label) answer 0", timestamp: base.addingTimeInterval(60))
        assistant.toolInteractions = (0..<rounds).map { index in
            let round = h.toolRound(id: "\(label)-call-\(index)", size: size)
            guard replay else { return round }
            var message = round.assistantMessage
            message.responsesReplay = ResponsesReplayEnvelope(version: 1, responseID: "resp_\(index)",
                scope: ResponsesScope(endpoint: "https://fixture.invalid", profile: "fixture", model: "fixture", credentialFingerprint: "fixture"),
                fingerprint: ResponsesReplayEnvelope.fingerprint(text: nil, calls: message.toolCalls), entries: [])
            var results = round.results
            if index % 3 == 0 {
                results[0].fileAttachmentReferences = [FileAttachmentReference(filename: "picture-\(index).png", mimeType: "image/png",
                    snapshotPath: nil, sourcePath: nil, pageRange: nil, byteSize: 2_000, imageWidth: 64, imageHeight: 64, pdfPageCount: nil)]
            }
            return ToolInteraction(assistantMessage: message, results: results)
        }
        history.append(assistant)
        return history
    }

    @MainActor static func partsRequests(_ h: BackgroundPruneSelftestHarness) -> Int {
        h.server.completeRequests.filter { h.bodyText($0).contains(partsMarker) }.count
    }

    /// The turn's own requests. The parts carry an (empty) tool list too.
    @MainActor static func turnRequests(_ h: BackgroundPruneSelftestHarness) -> [String] {
        h.mainRequests.map { h.bodyText($0) }.filter { !$0.contains(partsMarker) }
    }

    /// Whether a request still carries the tool result itself. A pruned turn
    /// keeps a compact log with the first characters of every result.
    @MainActor static func carriesResult(_ body: String, _ id: String) -> Bool {
        let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
        return (json?["messages"] as? [[String: Any]] ?? []).contains { $0["role"] as? String == "tool" && $0["tool_call_id"] as? String == id }
    }

    /// Summary requests answered with `status`; parts answered normally.
    /// `afterToolCall`: the first request gets a tool call, its retry `status`.
    @MainActor static func refuse(_ h: BackgroundPruneSelftestHarness, status: Int, body: String, afterToolCall: Bool = false) {
        let router = h.router
        let call = BackgroundPruneSelftestHarness.tools([(id: "summary-call", name: "read_file", args: ["path": "/fixture"])], prompt: 100)
        router.summaryReply = { n, _ in afterToolCall && n % 2 == 1 ? call : body }
        h.server.router = { request in
            if String(decoding: request.body, as: UTF8.self).contains(partsMarker) {
                return (BackgroundPruneSelftestHarness.chat(partsText, prompt: 100), 0)
            }
            return router.route(request)
        }
        h.server.routedStatus = { request in
            let text = String(decoding: request.body, as: UTF8.self)
            guard !text.contains(partsMarker) else { return nil }
            return !afterToolCall && text.contains(BackgroundPruneSelftestRouter.summaryMarker)
                || text.contains(BackgroundPruneSelftestRouter.summaryRetryMarker) ? status : nil
        }
    }

    /// Freezes with the summary held, runs a tool round meanwhile, then
    /// applies the job at the next message.
    @MainActor static func oneBackgroundSummary(_ h: BackgroundPruneSelftestHarness, _ tag: String, _ seeded: [Message], measured: Int) async {
        let manager = await h.freshManager(history: seeded)
        h.router.holdSummaries = [1]
        manager.bgPruneTestSetLastPromptTokens(measured)
        h.startTurn(manager, "keep working", replies: [
            BackgroundPruneSelftestHarness.tools([BackgroundPruneSelftestMidLoop.readCall(h, "\(tag)-read")], prompt: measured),
            BackgroundPruneSelftestHarness.chat("finished while the summary runs", prompt: measured),
        ])
        let idle = await manager._testAwaitIdle(timeout: 40)
        h.check("\(tag) the turn runs a tool and answers while the summary is still being written", idle
                && manager.bgPruneTestPhase == "running" && h.router.gate.arrived == 1 && h.mainRequests.count == 2
                && h.channel.delivered.contains { $0.contains("finished while the summary runs") },
                "idle \(idle) phase \(manager.bgPruneTestPhase) main \(h.mainRequests.count) events \(h.allEvents)")
        h.check("\(tag) no request waited for the summary", h.eventCount("bgprune.wait.begin") == 0
                && h.eventCount("bgprune.admit.reduce") == 0, "\(h.allEvents)")
        h.check("\(tag) the size of one turn never stops the work (no inline prune, nothing ineligible)",
                h.eventCount("bgprune.freeze.pre-request") == 1 && h.eventCount(prefix: "bgprune.ineligible") == 0
                && h.eventCount(prefix: "bgprune.inline") == 0 && h.noticeTexts.isEmpty, "\(h.allEvents) \(h.channel.delivered)")
        h.router.gate.release()
        let ready = await h.waitPhase(manager, "ready")
        manager.bgPruneTestSetLastPromptTokens(1_000)
        _ = await h.turn(manager, "next message")
        let newest = manager._testMessages.first { $0.content == "newest answer 0" }
        h.check("\(tag) exactly one summary request, no parts, applied to the long turn too", ready
                && h.router.summaries == 1 && partsRequests(h) == 0 && h.eventCount("bgprune.t0.applied") == 1
                && newest?.toolInteractions.isEmpty == true && !h.summaryAnchors(manager).isEmpty,
                "ready \(ready) summaries \(h.router.summaries) parts \(partsRequests(h)) events \(h.allEvents)")
    }

    // MARK: Cases

    /// 30 December 2026: 21 steps and 9 pictures, 27k real tokens, counted as
    /// 265k by the per-step and per-picture allowance.
    @MainActor static func longCheapTurn(_ h: BackgroundPruneSelftestHarness) async {
        let seeded = history(h, rounds: 30, size: 2_000, replay: true)
        let counted = seeded.last!.toolInteractions.reduce(0) { $0 + ActiveTurnBudget.round($1) }
        let written = seeded.last!.toolInteractions.reduce(0) { $0 + $1.results.reduce(0) { $0 + $1.content.utf8.count } } / 3
        h.check("OS1 precondition: a long turn whose allowances exceed the old limit, its text does not",
                counted > ActiveTurnBudget(maximum: h.maximum).inputCeiling && written < ActiveTurnBudget(maximum: h.maximum).inputCeiling,
                "counted \(counted) written \(written)")
        await oneBackgroundSummary(h, "OS1", seeded, measured: 50_000)
    }

    /// A turn that really is bigger than the old limit, below the ceiling.
    @MainActor static func bigTurn(_ h: BackgroundPruneSelftestHarness) async {
        let seeded = history(h, rounds: 6, size: 17_000, replay: false)
        let written = seeded.last!.toolInteractions.reduce(0) { $0 + $1.results.reduce(0) { $0 + $1.content.utf8.count } } / 3
        h.check("OS2 precondition: the text of one turn exceeds the old limit",
                written > ActiveTurnBudget(maximum: h.maximum).inputCeiling, "written \(written)")
        await oneBackgroundSummary(h, "OS2", seeded, measured: 60_000)
    }

    /// The model refuses the request as too long: the job hands over to the
    /// inline prune, whose own refused request is followed by the parts.
    @MainActor static func refusedAsTooLong(_ h: BackgroundPruneSelftestHarness) async {
        let manager = await h.freshManager(history: history(h, rounds: 6, size: 16_000, replay: false))
        refuse(h, status: 400, body: BackgroundPruneSelftestRelease.contextBody)
        manager.bgPruneTestSetLastPromptTokens(60_000)
        _ = await h.turn(manager, "summary refused in the background")
        let handed = await h.waitUntil { manager.bgPruneTestPhase == "none" }
        h.check("OS3 a refused background request ends the job without a compact log and owes the inline prune", handed
                && h.router.summaries == 1 && partsRequests(h) == 0 && h.eventCount("bgprune.summary.too-long") == 1
                && manager.bgPruneTestFallbackDue
                && manager._testMessages.contains { $0.content == "newest answer 0" && !$0.toolInteractions.isEmpty },
                "phase \(manager.bgPruneTestPhase) summaries \(h.router.summaries) events \(h.allEvents)")
        manager.bgPruneTestSetLastPromptTokens(60_000)
        h.server.clear()
        let idle = await h.turn(manager, "next message after the refusal")
        let summary = manager._testMessages.compactMap(\.prunedContextSummary).joined(separator: "\n")
        let turns = turnRequests(h)
        h.check("OS3 the next message summarizes in parts and keeps their text", idle && h.router.summaries == 2 && partsRequests(h) >= 1
                && summary.contains(partsText) && !summary.contains("[Fallback prune summary]") && !manager.bgPruneTestFallbackDue
                && turns.count == 1 && !carriesResult(turns[0], "newest-call-0"),
                "idle \(idle) turns \(turns.count) \(turns.map { carriesResult($0, "newest-call-0") }) summaries \(h.router.summaries) parts \(partsRequests(h)) events \(h.allEvents) summary \(summary.prefix(200))")
        h.server.routedStatus = nil
    }

    /// Any other refusal keeps the compact log, with no parts.
    @MainActor static func refusedForAnotherReason(_ h: BackgroundPruneSelftestHarness) async {
        let manager = await h.freshManager(history: history(h, rounds: 6, size: 16_000, replay: false))
        refuse(h, status: 422, body: "{\"error\":{\"message\":\"unprocessable fixture\"}}")
        manager.bgPruneTestSetLastPromptTokens(60_000)
        _ = await h.turn(manager, "summary refused for another reason")
        let ready = await h.waitPhase(manager, "ready")
        manager.bgPruneTestSetLastPromptTokens(1_000)
        _ = await h.turn(manager, "next message")
        let summary = manager._testMessages.compactMap(\.prunedContextSummary).joined(separator: "\n")
        h.check("OS4 another refusal keeps the compact log: one request, no parts", ready && h.router.summaries == 1
                && partsRequests(h) == 0 && h.eventCount("bgprune.summary.too-long") == 0 && summary.contains("[Fallback prune summary]"),
                "ready \(ready) summaries \(h.router.summaries) parts \(partsRequests(h)) events \(h.allEvents)")
        h.server.routedStatus = nil
    }

    /// The model refuses the summary AND the turn's own request. The provider's
    /// count alone said "over the maximum", the text estimate is lower: the
    /// recovery must still reduce the history and send the turn's request again.
    @MainActor static func bothRequestsRefused(_ h: BackgroundPruneSelftestHarness) async {
        let manager = await h.freshManager(history: history(h, rounds: 12, size: 4_000, replay: true))
        refuse(h, status: 400, body: BackgroundPruneSelftestRelease.contextBody)
        manager.bgPruneTestSetLastPromptTokens(nil)
        let text = await manager.bgPruneTestTextEstimate()
        let measured = h.maximum + 4_000
        h.check("OS5 precondition: the text estimate is below the maximum", text < h.maximum, "text \(text) maximum \(h.maximum)")
        manager.bgPruneTestSetLastPromptTokens(measured)
        h.server.script([BackgroundPruneSelftestRelease.contextBody, BackgroundPruneSelftestHarness.chat("answered after the recovery", prompt: 1_000)],
                        statuses: [400, 200])
        manager._testStartTurn(for: Message(role: .user, content: "both requests are too long"))
        let idle = await manager._testAwaitIdle(timeout: 60)
        let mains = turnRequests(h)
        h.check("OS5 both requests refused: the history is reduced once in parts and the turn answers", idle
                && manager._testLastError == nil && h.eventCount("bgprune.converge.resent") == 1 && partsRequests(h) >= 1
                && mains.count == 2 && carriesResult(mains[0], "newest-call-0") && !carriesResult(mains[1], "newest-call-0")
                && h.channel.delivered.contains { $0.contains("answered after the recovery") } && !manager.bgPruneTestFallbackDue,
                "idle \(idle) error \(String(describing: manager._testLastError)) main \(mains.count) parts \(partsRequests(h)) events \(h.allEvents)")
        h.server.routedStatus = nil
    }

    /// First request of a turn: the old measurement is below the ceiling, the
    /// history as it is now is not (new tools, recovered work). It waits.
    @MainActor static func staleMeasurement(_ h: BackgroundPruneSelftestHarness) async {
        let manager = await h.freshManager(history: h.prunableHistory(pairs: 24, size: 16_000))
        let ceiling = h.maximum + 26_000
        BackgroundPruneSelftestCeiling.capped(h, ceiling)
        manager.bgPruneTestSetLastPromptTokens(nil)
        let text = await manager.bgPruneTestTextEstimate()
        h.router.holdSummaries = [1]
        manager.bgPruneTestSetLastPromptTokens(h.maximum + 4_000)
        h.check("OS6 precondition: the text estimate is at the ceiling, the old measurement is not", text >= ceiling, "text \(text) ceiling \(ceiling)")
        h.startTurn(manager, "a measurement from before", replies: [BackgroundPruneSelftestHarness.chat("done", prompt: 1_000)])
        let waited = await h.waitUntil(timeout: 10) { h.eventCount("bgprune.wait.begin") == 1 }
        h.check("OS6 a first request does not trust an old measurement alone", waited && h.mainRequests.isEmpty,
                "main \(h.mainRequests.count) events \(h.allEvents)")
        h.router.gate.release()
        let idle = await manager._testAwaitIdle(timeout: 40)
        h.check("OS6 the summary is applied, then the request is sent once", idle && h.eventCount("bgprune.applied") == 1
                && h.mainRequests.count == 1 && manager._testLastError == nil, "events \(h.allEvents)")
        BackgroundPruneContextWindow.overrides = [:]
    }

    /// The model answers the summary request with a tool call and refuses the
    /// longer retry: no further identical requests, the same way as OS3.
    @MainActor static func refusedAfterToolCall(_ h: BackgroundPruneSelftestHarness) async {
        let manager = await h.freshManager(history: history(h, rounds: 6, size: 16_000, replay: false))
        refuse(h, status: 400, body: BackgroundPruneSelftestRelease.contextBody, afterToolCall: true)
        manager.bgPruneTestSetLastPromptTokens(60_000)
        _ = await h.turn(manager, "summary retry refused in the background")
        let handed = await h.waitUntil { manager.bgPruneTestPhase == "none" }
        h.check("OS7 a refused retry in the background: two requests, then the inline prune is owed", handed
                && h.router.summaries == 2 && h.eventCount("bgprune.summary.too-long") == 1 && manager.bgPruneTestFallbackDue,
                "phase \(manager.bgPruneTestPhase) summaries \(h.router.summaries) events \(h.allEvents)")
        manager.bgPruneTestSetLastPromptTokens(60_000)
        let idle = await h.turn(manager, "next message after the refused retry")
        let summary = manager._testMessages.compactMap(\.prunedContextSummary).joined(separator: "\n")
        h.check("OS7 a refused retry inline: two requests, then parts", idle && h.router.summaries == 4 && partsRequests(h) >= 1
                && summary.contains(partsText), "summaries \(h.router.summaries) parts \(partsRequests(h)) summary \(summary.prefix(200))")
        h.server.routedStatus = nil
    }

    /// Starts a turn whose summary is held, lets one tool result take the
    /// request to the ceiling and returns once the turn waits for the summary.
    @MainActor static func waitAtCeiling(_ h: BackgroundPruneSelftestHarness, _ manager: ConversationManager, _ tag: String,
                                         replies: [String], statuses: [Int]) async -> Bool {
        let tool = BackgroundPruneSelftestGate()
        ToolExecutor.toolBodyHoldForTesting = { name in if name == "read_file" { tool.wait() } }
        h.router.holdSummaries = [1]
        let ceiling = h.maximum + 6_000
        manager.bgPruneTestSetLastPromptTokens(h.maximum + 4_000)
        h.server.script([BackgroundPruneSelftestHarness.tools([BackgroundPruneSelftestMidLoop.readCall(h, "\(tag)-read")], prompt: ceiling)] + replies,
                        statuses: [200] + statuses)
        manager._testStartTurn(for: Message(role: .user, content: "\(tag) reach the ceiling"))
        let working = await h.waitUntil { tool.arrived == 1 && manager.bgPruneTestPhase == "running" }
        BackgroundPruneSelftestCeiling.capped(h, ceiling)
        tool.release()
        let waiting = await h.waitUntil { h.eventCount("bgprune.wait.begin") == 1 }
        ToolExecutor.toolBodyHoldForTesting = nil
        return working && waiting
    }

    /// The summary is refused while the turn waits for it at the ceiling: the
    /// one inline prune must not be spent on a lower text estimate.
    @MainActor static func refusedWhileWaiting(_ h: BackgroundPruneSelftestHarness) async {
        let manager = await h.freshManager(history: history(h, rounds: 12, size: 4_000, replay: true))
        refuse(h, status: 400, body: BackgroundPruneSelftestRelease.contextBody)
        let waiting = await waitAtCeiling(h, manager, "OS8", replies: [BackgroundPruneSelftestHarness.chat("answered after the wait", prompt: 1_000)],
                                          statuses: [200])
        h.router.gate.release()
        let idle = await manager._testAwaitIdle(timeout: 60)
        let turns = turnRequests(h)
        h.check("OS8 a summary refused during the wait: the history is reduced in parts before the next request", waiting && idle
                && manager._testLastError == nil && h.eventCount("bgprune.inline") == 1 && partsRequests(h) >= 1
                && turns.count == 2 && carriesResult(turns[0], "newest-call-0") && !carriesResult(turns[1], "newest-call-0")
                && carriesResult(turns[1], "OS8-read"),
                "waiting \(waiting) idle \(idle) error \(String(describing: manager._testLastError)) turns \(turns.count) parts \(partsRequests(h)) events \(h.allEvents)")
        h.server.routedStatus = nil
        BackgroundPruneContextWindow.overrides = [:]
    }

    /// The summary is applied during the wait; then the request fails with a
    /// 400 that has nothing to do with its size. The size from before the
    /// summary must not cost the remaining history.
    @MainActor static func unrelatedRefusalAfterApply(_ h: BackgroundPruneSelftestHarness) async {
        let seeded = history(h, rounds: 12, size: 4_000, replay: true)
            + history(h, rounds: 12, size: 100, replay: true, label: "cheap").suffix(2)
        let manager = await h.freshManager(history: seeded)
        try? KeychainHelper.save(key: KeychainHelper.targetContextTokensKey, value: String(h.maximum - 4_000))
        let waiting = await waitAtCeiling(h, manager, "OS9", replies: ["{\"error\":{\"message\":\"unrelated fixture refusal\"}}"], statuses: [400])
        h.router.gate.release()
        let idle = await manager._testAwaitIdle(timeout: 60)
        func rounds(_ label: String) -> Int { manager._testMessages.first { $0.content == "\(label) answer 0" }?.toolInteractions.count ?? -1 }
        h.check("OS9 precondition: the summary was applied during the wait and the refusal reached the recovery", waiting && idle
                && h.eventCount("bgprune.applied") == 1 && h.eventCount("bgprune.converge.reduce") == 1 && rounds("newest") == 0,
                "waiting \(waiting) idle \(idle) newest \(rounds("newest")) events \(h.allEvents)")
        h.check("OS9 an unrelated refusal after it removes nothing more and is reported", h.router.summaries == 1 && partsRequests(h) == 0
                && rounds("cheap") == 12 && turnRequests(h).count == 2 && (manager._testLastError ?? "").contains("400"),
                "summaries \(h.router.summaries) cheap \(rounds("cheap")) turns \(turnRequests(h).count) error \(String(describing: manager._testLastError)) events \(h.allEvents)")
        try? KeychainHelper.save(key: KeychainHelper.targetContextTokensKey, value: String(h.target))
        BackgroundPruneContextWindow.overrides = [:]
    }
}
