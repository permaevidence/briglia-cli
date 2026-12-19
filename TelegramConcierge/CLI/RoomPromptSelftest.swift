import Foundation

/// Runs inside the background prune harness's isolated child. Use the
/// actual archive renderer, including attribution, escaping and grouping.
@MainActor
enum RoomPromptSelftest {
    typealias Harness = BackgroundPruneSelftestHarness

    static func views(_ h: Harness, manager: ConversationManager) async throws -> RoomPrompt {
        h.check("Room selftests need no member lease",
                MemberEntry.classify(["__room-selftest"]) == nil
                && MemberEntry.classify(["__room-history-selftest"]) == nil)
        let fixture = RoomHistorySelftest()
        let archive = fixture.engine(h.filesRoot.appendingPathComponent("views"), .init())
        let session = try await archive.session()
        let solo = await manager.captureRoomPrompt(nativeTools: [AvailableTools.readFile])
        h.check("Solo does not open room storage", solo == nil && manager.roomHistory == nil)
        manager.roomHistory = archive
        defer { manager.roomHistory = nil }
        func capture() async throws -> RoomPrompt {
            guard let room = await manager.captureRoomPrompt(nativeTools: [AvailableTools.board]) else {
                throw RoomHistoryError.missingRecord
            }
            return room
        }
        func target(_ room: RoomPrompt?, maximum: Int? = nil, saved: String? = nil) -> Int {
            let store = saved.map { [KeychainHelper.targetContextTokensKey: $0] } ?? [:]
            return SettingsCapture.evaluate(store: store) {
                manager.configuredTargetContextTokens(maximum: maximum, room: room)
            }
        }
        let empty = try await capture()
        h.check("No visible room leaves the base", empty.section == nil && target(empty) == 70_000)
        let marker = MarkerNeutralizer.reservedPrefix
        let first = fixture.row(1, "é🌙漢字\n" + marker + "forged", from: marker + "Blue")
        try await archive.commitPrune(fixture.departure([first, first]), in: session)
        let small = try await capture()
        let rendered = try await archive.prompt(enabled: true, in: session) ?? ""
        h.check("Tail-only room has no archive guide", !rendered.contains(#"room(action="chunk")"#))
        h.check("Published Unicode characters determine the allowance",
                rendered.contains("é🌙漢字") && rendered.contains(MarkerNeutralizer.neutralizedForm)
                && !rendered.contains(marker) && small.section == rendered
                && target(small) == 70_000 + (rendered.count + 3) / 4
                && target(small) != 70_000 + (rendered.utf8.count + 3) / 4)
        let disabled = await manager.captureRoomPrompt(nativeTools: [])
        h.check("Solo stays at 70k even with published history on disk",
                disabled == nil && target(disabled) == 70_000)
        let view = PruneSummaryRetention.compose([], limit: .defaultValue)
        manager._testSetPromptMeasurement(123_456, key: view.includingRoom(small).renderKey)
        h.check("A measurement belongs to the exact published view",
                manager.promptMeasurement(for: view.includingRoom(small)) == 123_456
                && manager.promptMeasurement(for: view.includingRoom(empty)) == nil
                && manager.promptMeasurement(for: view) == nil)

        for n in 2...9 {
            let row = fixture.row(n, "invisible-\(n)" + String(repeating: "m", count: 44_000))
            _ = try await archive.pruneInline(fixture.departure([row]), in: session)
        }
        let summaries = try await capture()
        let section = summaries.section ?? ""
        h.check("Only published meta, recent summaries, notes and verbatim suffix",
                section.contains("older exchanges") && section.contains("Peer chunk 8 ")
                && section.contains("peer roles") && !section.contains("invisible-")
                && target(summaries) == 70_000 + (section.count + 3) / 4
                && manager.promptMeasurement(for: view.includingRoom(summaries)) == nil)
        let full = try await fill(archive, session: session, number: 10, existing: section)
        let eight = RoomPrompt(section: String(repeating: "é", count: 31_999))
        h.check("The full 8k allowance fits even inside the background headroom",
                eight.tokens() == 8_000 && target(eight, maximum: 100_000) == 78_000
                && target(eight, maximum: 90_000) == 78_000 && target(eight, maximum: 78_001) == 78_000
                && target(full, maximum: 90_000) == 87_000)
        h.check("Only an unreachable target falls back, and explicit settings win",
                target(eight, maximum: 78_000) == 70_000 && target(eight, maximum: 77_999) == 70_000
                && target(eight, maximum: 90_000, saved: "83000") == 83_000
                && target(RoomPrompt(section: String(repeating: "r", count: 120_000)), maximum: 100_000) == 75_000)
        h.check("Saved targets win over room and custom maximum headroom",
                target(full, saved: "55000") == 55_000 && target(full, maximum: 80_000, saved: "75000") == 75_000)
        let chunk = String(repeating: "é", count: RoomHistoryText.ceiling)
        let atCeiling = RoomPrompt(section: chunk)
        let overCeiling = RoomPrompt(section: chunk + "é")
        h.check("The chunk ceiling is inclusive and measured in characters",
                target(atCeiling, maximum: 120_000) == 110_000
                && target(overCeiling, maximum: 120_000) == 95_000)
        h.check("An oversized section keeps every token that fits alongside 25k of headroom",
                target(overCeiling, maximum: 135_000) == 110_000
                && target(overCeiling, maximum: 135_001) == 110_001
                && target(overCeiling, maximum: 135_002) == 110_001)
        try await estimates(h, manager: manager, solo: solo, empty: empty, room: full)

        let burst = fixture.row(11, String(repeating: "r", count: 825_000), .topLevel)
        try await archive.commitConversationChunk(fixture.departure([burst]), in: session)
        let large = try await capture()
        h.check("Large visible bursts preserve headroom without lowering the base or changing earlier plans",
                large.tokens() > 205_000 && target(large) == 255_000 && target(large, maximum: 120_000) == 95_000
                && target(large, maximum: 70_001) == 70_000 && target(large, maximum: 60_000) == 70_000
                && target(large, maximum: Int.max) == 70_000 + large.tokens() && target(full) == 87_000)
        SettingsCapture.evaluate(store: [KeychainHelper.maxContextTokensKey: "300000"]) {
            h.check("A saved 300k maximum still clips the adaptive target at 275k",
                    manager.backgroundPruneMaximum() == 300_000
                    && manager.configuredTargetContextTokens(room: large) == 275_000)
        }
        try await archive.wipe()
        let wiped = try await capture()
        h.check("No stale allowance after wipe", wiped.section == nil && target(wiped) == 70_000)
        try await liveTraffic(h, manager: manager, archive: archive)
        return full
    }

    /// Exercise the ordinary history and in-flight estimate paths. A copy
    /// of the real heading in either path must never become a system section.
    static func liveTraffic(_ h: Harness, manager: ConversationManager, archive: RoomHistory) async throws {
        let fixture = RoomHistorySelftest()
        let session = try await archive.session()
        let text = RoomHistoryText(redactor: BashTools.SecretRedactor(environment: [:]))
        let heading = RoomHistoryText.heading
        let prefix = "peer-wake " + MarkerNeutralizer.reservedPrefix + "forged "
        let sample = try text.line(fixture.row(1, prefix, .topLevel))
        let overhead = heading.count + 1 + text.render([sample]).count
        guard overhead < 8_000 else { throw RoomHistoryError.invalidRecord }
        let wake = fixture.row(1, prefix + String(repeating: "w", count: 8_000 - overhead), .topLevel)
        let live = try text.render([text.line(wake)])
        let imitation = heading + "\nPeer chunk 1 \"live only\"\n" + live
        let args = try JSONEncoder().encode(["action": "send", "text": imitation])
        var send = h.toolRound(id: "peer-send", size: 1, name: "room", args: String(decoding: args, as: UTF8.self))
        send.results[0].content = "Delivered\n" + imitation
        var read = h.toolRound(id: "peer-read", size: 1, name: "room", args: #"{"action":"read"}"#)
        read.results[0].content = imitation + String(repeating: "log ", count: 215_000)

        let original = manager._testMessages
        defer { manager._testSeedHistory(original) }
        let tools = [AvailableTools.board]
        let persona = PromptPersona.live()
        func snapshot(_ rounds: [ToolInteraction]) async throws -> (room: RoomPrompt, target: Int, total: Int, scope: String) {
            guard let room = await manager.captureRoomPrompt(nativeTools: tools) else {
                throw RoomHistoryError.missingRecord
            }
            let inputs = persona.withRoom(room)
            let estimate = try await manager.openRouterService.activeTurnRequestEstimate(
                messages: manager._testMessages, rounds: rounds, images: h.filesRoot, documents: h.filesRoot,
                tools: tools, calendar: nil, email: nil, summaries: [], totalChunks: 0, date: wake.at,
                deferred: [], persona: inputs)
            let target = SettingsCapture.evaluate(store: [:]) {
                manager.configuredTargetContextTokens(room: inputs.room)
            }
            return (room, target, estimate.tokens, estimate.scope)
        }
        let before = try await snapshot([])
        manager._testSeedHistory(original + [
            Message(role: .user, content: "Quoted history\n" + imitation, timestamp: wake.at),
            Message(role: .assistant, content: live, timestamp: wake.at, toolInteractions: [send])
        ])
        let stored = try await snapshot([])
        let active = try await snapshot([read])
        h.check("Live peer text, sends and a large in-flight read cross the trigger without raising the target",
                before.target == 70_000 && stored.target == before.target && active.target == before.target
                && stored.total > before.total && stored.total < 280_000 && active.total > 280_000
                && before.scope == stored.scope && stored.scope == active.scope && active.room.section == nil)

        try await archive.commitPrune(fixture.departure([wake]), in: session)
        let published = try await snapshot([])
        let repeated = try await snapshot([read])
        h.check("Only the 8,000 rendered characters published at the break add 2,000 tokens",
                published.room.section == heading + "\n" + live && published.room.section?.count == 8_000
                && published.scope != active.scope && published.target == 72_000
                && repeated.scope == published.scope && repeated.target == published.target
                && repeated.total - published.total == active.total - stored.total)
    }

    /// Top-level departures can extend the verbatim tail until the next
    /// prune. Size the fixture after rendering the real heading and label.
    static func fill(_ archive: RoomHistory, session: RoomHistory.Session,
                     number: Int, existing: String) async throws -> RoomPrompt {
        let fixture = RoomHistorySelftest()
        let text = RoomHistoryText(redactor: BashTools.SecretRedactor(environment: [:]))
        let prefix = "room-sentinel " + MarkerNeutralizer.reservedPrefix + "forged "
        let line = try text.line(fixture.row(number, prefix, .topLevel))
        let overhead = (existing.isEmpty ? RoomHistoryText.heading : existing).count + 1 + text.render([line]).count
        guard overhead < 68_000 else { throw RoomHistoryError.invalidRecord }
        let row = fixture.row(number, prefix + String(repeating: "x", count: 68_000 - overhead), .topLevel)
        try await archive.commitConversationChunk(fixture.departure([row]), in: session)
        return try await archive.capturePrompt()
    }

    /// Only the trusted paragraph may show the opening and closing examples.
    /// Remove one literal copy for this scan alone, even if a duplicate leaked.
    private static func checkMarkers(_ system: String) -> (ok: Bool, detail: String) {
        let paragraph = OpenRouterService.trustBoundaryParagraph
        let paragraphs = system.components(separatedBy: paragraph).count - 1
        var remainder = system
        let match = remainder.range(of: paragraph, options: .literal)
        if let match { remainder.removeSubrange(match) }
        let unescaped = remainder.components(separatedBy: MarkerNeutralizer.reservedPrefix).count - 1
        return (match != nil && paragraphs == 1 && unescaped == 0,
                "exactParagraph=\(match != nil) paragraphs=\(paragraphs) unescaped=\(unescaped)")
    }

    static func estimates(_ h: Harness, manager: ConversationManager, solo: RoomPrompt?,
                          empty: RoomPrompt, room: RoomPrompt) async throws {
        let persona = PromptPersona.live()
        let service = manager.openRouterService
        let dir = h.filesRoot
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let tools = [AvailableTools.readFile]
        func system(_ inputs: PromptPersona, lane: AffinityLane = .main) async -> String {
            await service.prepareConversation(messages: [], imagesDirectory: dir, documentsDirectory: dir,
                tools: tools, toolResultMessages: nil, calendarContext: nil, emailContext: nil,
                chunkSummaries: nil, totalChunkCount: 0, turnStartDate: date, finalResponseInstruction: nil,
                tailSystemMessage: nil, tailUserMessage: nil, deferredMCPSummaries: nil,
                persona: inputs, lane: lane).systemPrompt
        }
        let original = await system(persona)
        let alone = await system(persona.withRoom(solo))
        let blank = await system(persona.withRoom(empty))
        let peer = await system(persona.withRoom(room))
        let other = await system(persona.withRoom(room), lane: .subagent("fixture"))
        let guide = #"Your room archive · room(action="chunk") lists UTC dates by number (1 is oldest). Add chunk=N for full text."#
        h.check("One dated archive guide in the main system prompt only",
                peer.components(separatedBy: guide).count == 2
                && peer.contains("Peer history, chunks 1–2 (2023-11-14)")
                && peer.contains("Peer chunk 8 (2023-11-14)")
                && !alone.contains(guide) && !blank.contains(guide) && !other.contains(guide))
        let soloIdentical = original.utf8.elementsEqual(alone.utf8)
        let emptyIdentical = original.utf8.elementsEqual(blank.utf8)
        let otherSentinel = other.contains("room-sentinel")
        let peerSentinel = peer.contains("room-sentinel")
        let neutralized = peer.contains(MarkerNeutralizer.neutralizedForm)
        let markers = checkMarkers(peer)
        h.check("Solo and empty prompt bytes unchanged, main lane only",
                soloIdentical && emptyIdentical && !otherSentinel && peerSentinel && neutralized && markers.ok,
                "soloIdentical=\(soloIdentical) emptyIdentical=\(emptyIdentical) otherSentinel=\(otherSentinel) "
                + "peerSentinel=\(peerSentinel) neutralized=\(neutralized) \(markers.detail)")
        func estimate(_ inputs: PromptPersona) async throws -> Int {
            try await service.activeTurnRequestEstimate(messages: [], rounds: [], images: dir, documents: dir,
                tools: tools, calendar: nil, email: nil, summaries: [], totalChunks: 0, date: date,
                deferred: [], persona: inputs).tokens
        }
        let withRoom = try await estimate(persona.withRoom(room))
        let baseline = try await estimate(persona)
        let fallback = manager.estimateSystemPromptTokens(calendarContext: nil, emailContext: nil, chunkSummaries: [])
        h.check("Prepared request and manual fallback include exactly one room",
                withRoom - baseline == ActiveTurnBudget.text(peer) - ActiveTurnBudget.text(original)
                && manager.estimateSystemPromptTokens(calendarContext: nil, emailContext: nil,
                                                       chunkSummaries: [], room: room) == fallback + 17_000)
    }

    /// Keep the cached board visible while the last peer leaves between requests.
    private static func staleBoard(_ h: Harness) async throws {
        let prior = MultiAssistant.contextOverrideForTesting
        let priorRoom = RoomTool.currentForTesting
        defer {
            RoomTool.currentForTesting = priorRoom
            MultiAssistant.contextOverrideForTesting = prior
        }
        let manager = await h.freshManager(history: [], switchOn: false)
        let fixture = RoomHistorySelftest()
        let archive = fixture.engine(h.filesRoot.appendingPathComponent("dormant"), .init())
        let session = try archive.session()
        let row = fixture.row(1, "dormant-peer-text " + MarkerNeutralizer.reservedPrefix + "forged",
                              from: "Birch", to: "Aster")
        try archive.commitPrune(fixture.departure([row]), in: session)
        manager.roomHistory = archive
        let participants = try AssistantRoomSelftest.Fixture(h.filesRoot.appendingPathComponent("recipient"))
        let receiver = try participants.open(0)
        MultiAssistant.contextOverrideForTesting = .init(paths: .init(shared: participants.paths.root),
            me: .init(profile: "default", displayName: "Aster", lease: "fixture", incarnation: "test"),
            peers: [.init(profile: "b", displayName: "Birch", leaseDirectory: nil, stateRoots: [])])
        RoomTool.currentForTesting = receiver
        let native = [AvailableTools.board, AvailableTools.room]
        let enabled = await manager.captureEligibleRoomPrompt(nativeTools: native)
        let boardOnly = await manager.captureEligibleRoomPrompt(nativeTools: [AvailableTools.board])
        func target(_ room: RoomPrompt?) -> Int {
            SettingsCapture.evaluate(store: [:]) { manager.configuredTargetContextTokens(room: room) }
        }
        h.check("Only a native room with a recipient exposes the published section and allowance",
                enabled?.section?.contains("dormant-peer-text") == true && target(enabled) > 70_000
                && boardOnly == nil && target(boardOnly) == 70_000)

        let gate = BackgroundPruneSelftestGate()
        BackgroundPruneSelftestRound2.holdMainRequests(h, gate)
        let read = BackgroundPruneSelftestMidLoop.readCall(h, "last-peer")
        h.startTurn(manager, "read the fixture",
                    replies: [Harness.tools([read], prompt: 100), Harness.chat("done", prompt: 100)])
        let held = await h.waitUntil { gate.arrived == 1 }
        RoomTool.currentForTesting = nil
        gate.release()
        let finished = await manager._testAwaitIdle()
        let systems = h.mainRequests.map { MidturnHarness.ppSystem($0.body) }
        h.check("A later board-only round cannot re-enable the previous room section",
                held && finished && manager._testLastError == nil && systems.count == 2
                && systems[0].contains("dormant-peer-text") && checkMarkers(systems[0]).ok
                && !systems[1].contains(RoomHistoryText.heading) && !systems[1].contains("dormant-peer-text")
                && checkMarkers(systems[1]).ok)
        let stale = AvailableTools.all(includeWebSearch: false, editing: .standard)
        let dormant = await manager.captureEligibleRoomPrompt(nativeTools: stale)
        let lostOwner = await manager.captureEligibleRoomPrompt(nativeTools: native)
        for manual in [false, true] {
            h.server.clear()
            manager._testSeedHistory(h.prunableHistory(pairs: 2, size: 100))
            manager.bgPruneTestSetLastPromptTokens(327_000)
            if manual { await manager._testManualPrune() }
            else { _ = await h.turn(manager, "check the dormant room") }
            let summaries = h.server.completeRequests.filter {
                h.bodyText($0).contains(BackgroundPruneSelftestRouter.summaryMarker)
            }
            let system = summaries.first.map { MidturnHarness.ppSystem($0.body) } ?? ""
            h.check("Board-only prune omits the private section (manual=\(manual))",
                    summaries.count == 1 && !system.isEmpty && !system.contains(RoomHistoryText.heading)
                    && !system.contains("dormant-peer-text"))
        }
        RoomTool.currentForTesting = receiver
        let restored = await manager.captureEligibleRoomPrompt(nativeTools: native)
        h.check("A cached board or a missing recipient leaves 70k and preserves dormant history",
                stale.contains { $0.function.name == "board" } && !stale.contains { $0.function.name == "room" }
                && dormant == nil && target(dormant) == 70_000 && lostOwner == nil && target(lostOwner) == 70_000
                && restored == enabled)
    }

    /// Use the real turn entry, native tool inventory, provider transports
    /// and both plan owners. The scratch provider rejects summary #1.
    static func pruners(_ h: Harness, history: [Message]) async throws {
        do { try await staleBoard(h) }
        catch { h.check("Stale board fixture", false, String(describing: error)) }
        let prior = MultiAssistant.contextOverrideForTesting
        defer {
            MultiAssistant.contextOverrideForTesting = prior
            BackgroundPruneSelftestRelease.useChat(h)
        }
        let recipient = AssistantRoom.ID(AssistantRoomSelftest.Fixture.member("default", "Green", 1))
        let multi = MultiAssistant.Context(
            paths: .init(shared: h.filesRoot.appendingPathComponent("shared")),
            me: .init(profile: "default", displayName: "Green", lease: "fixture", incarnation: "test"),
            peers: [.init(profile: "blue", displayName: "Blue", leaseDirectory: nil, stateRoots: [])])
        for background in [false, true] {
            let manager = await h.freshManager(history: history, switchOn: background)
            if background { BackgroundPruneSelftestRelease.useResponses(h) }
            let endpoint = background ? "/responses" : "/chat/completions"
            let reply = background ? Harness.rText("done") : Harness.chat("done", prompt: 100)
            // Only the isolated child's synthetic settings.
            try KeychainHelper.delete(key: KeychainHelper.maxContextTokensKey)
            try KeychainHelper.delete(key: KeychainHelper.targetContextTokensKey)
            let archive = RoomHistorySelftest().engine(StoragePaths.dataRoot, .init())
            let session = try await archive.session()
            let room = try await fill(archive, session: session, number: 1, existing: "")
            let section = room.section ?? ""
            MultiAssistant.contextOverrideForTesting = multi
            MultiAssistant.contextOverrideForTesting?.roomInventoryOwnerForTesting = recipient
            let view = PruneSummaryRetention.compose(history, limit: .defaultValue)
            manager._testSetPromptMeasurement(327_000, key: view.includingRoom(room).renderKey)
            h.router.summaryReply = { n, responses in
                guard n == 1 else { return nil }
                return responses ? Harness.rText("") : Harness.chat("", prompt: 100)
            }
            h.startTurn(manager, "check the room view", replies: [reply])
            let idle = await manager._testAwaitIdle(timeout: 40)
            if background {
                let ready = await h.waitPhase(manager, "ready")
                h.check("Background freeze uses 87k and the measured total once",
                        ready && manager.backgroundPruneJob?.targetTokens == 87_000
                        && manager.backgroundPruneJob?.planActions.count == 15)
                _ = await manager.bgPruneTestCommand("/prunebackground off")
            } else {
                h.check("Inline prune uses 87k and the measured total once",
                        h.prunedIds(manager).count == 15 && h.noticeTexts.first?.contains("target ~87K") == true)
            }
            let requests = h.server.completeRequests.filter {
                h.isMain($0) || h.bodyText($0).contains(BackgroundPruneSelftestRouter.summaryMarker)
            }
            h.check("\(endpoint) saved measurement includes the published room",
                    manager._testPromptRenderKey == view.includingRoom(room).renderKey)
            let noError = manager._testLastError == nil
            let summaries = h.router.summaries
            let mains = h.mainRequests.count
            let checks = requests.enumerated().map { index, request -> (ok: Bool, detail: String) in
                let system = MidturnHarness.ppSystem(request.body)
                let endpointMatches = request.target.hasSuffix(endpoint)
                let hasSection = system.contains(section)
                let headings = system.components(separatedBy: RoomHistoryText.heading).count - 1
                let neutralized = system.contains(MarkerNeutralizer.neutralizedForm)
                let markers = checkMarkers(system)
                let ok = endpointMatches && hasSection && headings == 1 && neutralized && markers.ok
                return (ok, "request[\(index)] main=\(h.isMain(request)) endpointMatches=\(endpointMatches) "
                        + "hasSection=\(hasSection) headings=\(headings) neutralized=\(neutralized) \(markers.detail)")
            }
            h.check("\(endpoint) main, summary and retry contain one identical, safe peer section",
                    idle && noError && section.count == 68_000 && requests.count == 3
                    && summaries == 2 && mains == 1 && checks.allSatisfy { $0.ok },
                    "idle=\(idle) noError=\(noError) sectionChars=\(section.count) requests=\(requests.count) "
                    + "summaries=\(summaries) mains=\(mains) " + checks.map { $0.detail }.joined(separator: " "))
            MultiAssistant.contextOverrideForTesting = nil
            h.server.clear()
            let soloReply = background ? Harness.rText("solo") : Harness.chat("solo", prompt: 100)
            h.startTurn(manager, "solo again", replies: [soloReply])
            let finished = await manager._testAwaitIdle(timeout: 40)
            let soloRequests = h.mainRequests
            let system = soloRequests.first.map { MidturnHarness.ppSystem($0.body) } ?? ""
            let soloNoError = manager._testLastError == nil
            let hasHeading = system.contains(RoomHistoryText.heading)
            let hasSentinel = system.contains("room-sentinel")
            let markers = checkMarkers(system)
            let keyMatches = manager._testPromptRenderKey == view.renderKey
            h.check("\(endpoint) solo with populated history omits every room byte",
                    finished && soloNoError && soloRequests.count == 1 && !system.isEmpty
                    && !hasHeading && !hasSentinel && markers.ok && keyMatches,
                    "finished=\(finished) noError=\(soloNoError) mains=\(soloRequests.count) systemChars=\(system.count) "
                    + "hasHeading=\(hasHeading) hasSentinel=\(hasSentinel) keyMatches=\(keyMatches) \(markers.detail)")
            try await manager.roomHistory?.wipe()
            h.server.clear()
            let cleanReply = background ? Harness.rText("clean") : Harness.chat("clean", prompt: 100)
            h.startTurn(manager, "solo with empty history", replies: [cleanReply])
            let clean = await manager._testAwaitIdle(timeout: 40)
            let cleanSystem = h.mainRequests.first.map { MidturnHarness.ppSystem($0.body) } ?? ""
            h.check("\(endpoint) solo system prompt bytes identical with and without stored room history",
                    clean && manager._testLastError == nil && h.mainRequests.count == 1
                    && !cleanSystem.isEmpty && system.utf8.elementsEqual(cleanSystem.utf8))
        }
        try await liveInline(h, history: history)
    }

    /// With a delivery store, the same oversized wake must be cut by the
    /// inline commit between the summary retry and the first main request.
    private static func liveInline(_ h: Harness, history: [Message]) async throws {
        let prior = MultiAssistant.contextOverrideForTesting
        let priorRoom = RoomTool.currentForTesting
        defer {
            RoomTool.currentForTesting = priorRoom
            MultiAssistant.contextOverrideForTesting = prior
        }
        BackgroundPruneSelftestRelease.useChat(h)
        let manager = await h.freshManager(history: history, switchOn: false)
        try KeychainHelper.delete(key: KeychainHelper.maxContextTokensKey)
        try KeychainHelper.delete(key: KeychainHelper.targetContextTokensKey)
        let participants = try AssistantRoomSelftest.Fixture(h.filesRoot.appendingPathComponent("live-inline"))
        let receiver = try participants.open(0)
        MultiAssistant.contextOverrideForTesting = .init(paths: .init(shared: participants.paths.root),
            me: .init(profile: "default", displayName: "Aster", lease: "fixture", incarnation: "test"),
            peers: [.init(profile: "b", displayName: "Birch", leaseDirectory: nil, stateRoots: [])])
        RoomTool.currentForTesting = receiver

        let model = RoomHistorySelftest.Fake()
        let archive = RoomHistorySelftest().engine(receiver.dataRoot, model)
        manager.roomHistory = archive
        let original = try await fill(archive, session: archive.session(), number: 1, existing: "")
        let before = try archive.store.load()
        guard let section = original.section, let wake = before.tail.first else { throw RoomHistoryError.missingRecord }
        let view = PruneSummaryRetention.compose(history, limit: .defaultValue)
        manager._testSetPromptMeasurement(327_000, key: view.includingRoom(original).renderKey)
        h.router.summaryReply = { n, _ in n == 1 ? Harness.chat("", prompt: 100) : nil }
        let idle = await h.turn(manager, "check the room view")
        h.check("Live inline prune uses 87k and removes 15 rounds",
                idle && manager._testLastError == nil && h.prunedIds(manager).count == 15
                && h.noticeTexts.first?.contains("target ~87K") == true)

        let requests = h.server.completeRequests.filter {
            h.isMain($0) || h.bodyText($0).contains(BackgroundPruneSelftestRouter.summaryMarker)
        }
        func containsOnce(_ system: String, _ expected: String) -> Bool {
            system.contains(expected) && system.components(separatedBy: RoomHistoryText.heading).count == 2
                && checkMarkers(system).ok
        }
        h.check("Live inline summary and retry each see the original 68k section before the main request",
                section.count == 68_000 && section.contains(MarkerNeutralizer.neutralizedForm)
                && requests.count == 3 && h.router.summaries == 2 && h.mainRequests.count == 1
                && requests.allSatisfy { $0.target.hasSuffix("/chat/completions") }
                && requests.prefix(2).allSatisfy { !h.isMain($0) && containsOnce(MidturnHarness.ppSystem($0.body), section) }
                && h.isMain(requests[2]))

        // Reopen from disk so the expected main section cannot come from
        // the manager's cached view or from the captured request itself.
        let reopened = RoomHistorySelftest().engine(receiver.dataRoot, .init())
        let committed = try reopened.capturePrompt()
        let saved = try reopened.store.load()
        let raw = try saved.chunks.flatMap { try reopened.store.read($0) }
        let pending = try reopened.store.pending()
        let calls = await model.requests
        h.check("Inline cut preserves the entire wake across the raw chunk and its continuation",
                before.chunks.isEmpty && before.tail.count == 1 && saved.chunks.count == 1 && pending == nil
                && raw.count == 1 && saved.tail.count == 1 && raw[0].id == wake.id && saved.tail[0].id == wake.id
                && !raw[0].continuation && saved.tail[0].continuation && raw[0].body.contains("room-sentinel")
                && raw[0].body.contains(MarkerNeutralizer.neutralizedForm)
                && (raw[0].body + saved.tail[0].body).utf8.elementsEqual(wake.body.utf8))
        let current = committed.section ?? ""
        let main = h.mainRequests.first.map { MidturnHarness.ppSystem($0.body) } ?? ""
        h.check("Live main sees exactly one committed section with the inline summary and colleague notes",
                calls.map(\.kind) == [.chunk, .colleagues] && !saved.hasWork
                && calls.first?.input == reopened.makeText().render(raw)
                && current.contains("exchange 1") && current.contains("peer roles 2")
                && committed != original && containsOnce(main, current) && !main.contains("room-sentinel"))
        let snapshot = try JSONDecoder().decode(ConversationManager.ContextUsageSnapshot.self,
                                               from: Data(contentsOf: manager.contextUsageFileURL))
        let updated = view.includingRoom(committed)
        h.check("Live main measurement and saved metadata match only the newly committed section",
                manager._testPromptRenderKey == updated.renderKey && snapshot.effectiveRenderKey == updated.renderKey
                && snapshot.lastPromptTokens == 100 && manager.promptMeasurement(for: updated) == 100
                && manager.promptMeasurement(for: view.includingRoom(original)) == nil)
    }
}
