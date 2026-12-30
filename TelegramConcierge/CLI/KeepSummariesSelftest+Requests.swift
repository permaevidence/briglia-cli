import Foundation

/// K6 immediate effect (between turns and between rounds of one turn),
/// K7 one view per request, K16 nothing leaks into the saved history,
/// K15 pressure with a large N.
extension RetentionHarness {

    func mainBodies() -> [String] {
        server.completeRequests.filter(isMainRequest).map { decodedText(String(decoding: $0.body, as: UTF8.self)) }
    }

    func runTurn(_ manager: ConversationManager, _ text: String) async {
        manager._testStartTurn(for: user(text, at: Date()))
        _ = await manager._testAwaitIdle(timeout: 60)
    }

    /// K6 between turns, K16. Two anchors more than the default, so the
    /// default itself is seen composing pointers.
    func requestSection() async throws {
        let d = KeepSummariesLimit.defaultCount
        let anchors = d + 2
        let labels = (0..<anchors).map { "K\($0)" }
        let manager = try await freshStubbed(anchors)
        // This row starts from the default: drop the mechanics N = 3 that
        // freshStubbed → resetState() stored.
        UserDefaults.standard.removeObject(forKey: KeepSummariesSetting.defaultsKey)
        let seeded = manager._testMessages
        let before = try Data(contentsOf: historyURL)
        server.router = { request in (RetentionHarness.chat("ok", prompt: 1_000), 0) }
        defer { server.router = nil }
        var counts: [Int] = []
        var pointerLines: [Int] = []
        for limit in [nil, KeepSummariesLimit.all, .count(1), .count(5), .count(3), .defaultValue] as [KeepSummariesLimit?] {
            if let limit { KeepSummariesSetting.store(limit) }
            server.clear()
            await runTurn(manager, "turn with \(limit?.description ?? "default")")
            let body = mainBodies().last ?? ""
            counts.append(fullCount(body, labels: labels))
            pointerLines.append(Self.occurrences(PruneSummaryRetention.wrapperPrefix, in: body))
        }
        let keyAbsentAgain = UserDefaults.standard.object(forKey: KeepSummariesSetting.defaultsKey) == nil
        check("K6a each turn's request shows the newest N in full (default \(d), all, 1, 5, 3, back to the default) over \(anchors) anchors: changes apply from the next request, both ways",
              counts == [d, anchors, 1, 5, 3, d] && pointerLines == [anchors - d, 0, anchors - 1, anchors - 5, anchors - 3, anchors - d]
              && keyAbsentAgain, "full \(counts) pointers \(pointerLines) key absent \(keyAbsentAgain)")
        let disk = diskHistory() ?? []
        let summaries = disk.filter(PruneSummaryRetention.isFullAnchor).map { $0.prunedContextSummary ?? "" }
        let seededAnchors = seeded.filter(PruneSummaryRetention.isFullAnchor)
        check("K16 after requests with N = 1 and all, the saved file still holds every full summary, its coverage and stub; no record was written",
              summaries == labels.map { "FULL_SUMMARY_" + $0 } && records(disk).isEmpty
              && disk.filter(PruneSummaryRetention.isFullAnchor).map(\.prunedContextSummaryStub) == seededAnchors.map(\.prunedContextSummaryStub)
              && disk.filter(PruneSummaryRetention.isFullAnchor).map(\.prunedContextSummaryCoverage) == seededAnchors.map(\.prunedContextSummaryCoverage),
              "\(summaries.count) summaries, \(records(disk).count) records")
        // The prefix of the saved file up to the seeded messages is unchanged
        // (the turns only appended).
        let seededDisk = Array(disk.prefix(seeded.count))
        let original = try JSONDecoder().decode([Message].self, from: before)
        check("K6b the persisted seeded history is byte-identical after six turns with different N",
              encodedSorted(seededDisk) == encodedSorted(Array(original.prefix(seeded.count))))
        UserDefaults.standard.removeObject(forKey: KeepSummariesSetting.defaultsKey)
    }

    /// K6 between rounds of one turn; K7 one view per request.
    func requestViewSection() async throws {
        let labels = (0..<6).map { "K\($0)" }
        var manager = try await freshStubbed(6)
        let switched = LockedFlag()
        server.router = { request in
            let body = String(decoding: request.body, as: UTF8.self)
            if body.contains("[PRUNE SUMMARY") { return nil }
            if !switched.value {
                switched.value = true
                KeepSummariesSetting.store(.all)
                return (RetentionHarness.tools("call-1", prompt: 1_000), 0)
            }
            return (RetentionHarness.chat("done", prompt: 1_200), 0)
        }
        server.clear()
        await runTurn(manager, "two rounds")
        server.router = nil
        let bodies = mainBodies()
        check("K6c N changed between rounds of one turn: round 1 composed with the stored 3, round 2 with all",
              bodies.count == 2 && fullCount(bodies[0], labels: labels) == 3 && fullCount(bodies[1], labels: labels) == 6,
              "\(bodies.map { fullCount($0, labels: labels) })")
        UserDefaults.standard.removeObject(forKey: KeepSummariesSetting.defaultsKey)

        // K7: the setting changes right after the request view is built (the
        // round already captured its limit): estimate and send keep that view.
        manager = try await freshStubbed(6)
        var observed: [KeepSummariesLimit] = []
        ConversationManager.requestViewObserverForTesting = { view in
            observed.append(view.limit)
            KeepSummariesSetting.store(.count(1))
        }
        server.router = { _ in (RetentionHarness.chat("ok", prompt: 1_000), 0) }
        server.clear()
        await runTurn(manager, "change while composing")
        ConversationManager.requestViewObserverForTesting = nil
        server.router = nil
        let body = mainBodies().last ?? ""
        check("K7 a change while a request is composed does not split it: the captured view's limit is the one sent (observed at build time and in the final body; the estimator input is not observed independently)",
              observed.first == RetentionHarness.mechanicsLimit && fullCount(body, labels: labels) == 3 && KeepSummariesSetting.current() == .count(1),
              "observed \(observed), full \(fullCount(body, labels: labels))")
        UserDefaults.standard.removeObject(forKey: KeepSummariesSetting.defaultsKey)

        // K15: N = all over a budget-exceeding history: the pre-request prune
        // sees the composed full view (it prunes), and the request still
        // shows every summary in full (no automatic override of N). Inline
        // (`/prunebackground off`) the request waits for the prune. In the
        // background (the default) it goes out at once, however large the one
        // turn is (0.2.89), and the next turn applies the summary.
        try KeychainHelper.save(key: KeychainHelper.maxContextTokensKey, value: "40000")
        try KeychainHelper.save(key: KeychainHelper.targetContextTokensKey, value: "20000")
        defer {
            try? KeychainHelper.delete(key: KeychainHelper.maxContextTokensKey)
            try? KeychainHelper.delete(key: KeychainHelper.targetContextTokensKey)
            UserDefaults.standard.removeObject(forKey: ConversationManager.backgroundPruneDefaultsKey)
            UserDefaults.standard.removeObject(forKey: KeepSummariesSetting.defaultsKey)
            server.router = nil
        }
        // Longer than the start of a result that the compact log keeps.
        let heavyText = String(repeating: "HEAVY OUTPUT ", count: 100)
        for backgroundOn in [false, true] {
            manager = try await freshStubbed(6) { history in
                var turn = self.toolTurn("HEAVY", at: self.at(2026, 9, 29, 10, 0), issued: [self.at(2026, 9, 29, 9, 30)])
                turn.toolInteractions[0].results[0].content = String(repeating: "HEAVY OUTPUT ", count: 16_000)
                history.append(turn)
            }
            UserDefaults.standard.set(backgroundOn, forKey: ConversationManager.backgroundPruneDefaultsKey)
            KeepSummariesSetting.store(.all)
            server.router = { request in
                let text = String(decoding: request.body, as: UTF8.self)
                return (text.contains("[PRUNE SUMMARY") ? RetentionHarness.chat("PRESSURE_SUMMARY", prompt: 50) : RetentionHarness.chat("ok", prompt: 1_000), 0)
            }
            func heavyPruned() -> Bool { message(manager._testMessages, "REPLY_HEAVY")?.toolInteractions.isEmpty == true }
            server.clear()
            await runTurn(manager, "over budget with all")
            let requests = server.completeRequests.count
            let main = mainBodies().last ?? ""
            guard backgroundOn else {
                check("K15 (Chat Completions, N = all only) over the budget: the prune runs on the composed view (the heavy turn is pruned) and the request still shows all six summaries",
                      heavyPruned() && requests > 1 && fullCount(main, labels: labels) == 6 && !main.contains(heavyText),
                      "\(requests) requests, full \(fullCount(main, labels: labels)), heavy pruned \(heavyPruned())")
                continue
            }
            check("K15-bg the same in the background: the request goes out at once with the heavy turn and all six summaries",
                  !heavyPruned() && main.contains(heavyText) && fullCount(main, labels: labels) == 6,
                  "full \(fullCount(main, labels: labels)), heavy pruned \(heavyPruned())")
            let deadline = Date().addingTimeInterval(60)
            while manager.bgPruneTestPhase != "ready", Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
            let phase = manager.bgPruneTestPhase
            server.clear()
            await runTurn(manager, "after the background summary")
            let next = mainBodies().last ?? ""
            check("K15-bg the next turn applies the one summary: the heavy turn is pruned and the request still shows all six summaries",
                  phase == "ready" && heavyPruned() && mainBodies().count == 1 && !next.contains(heavyText)
                  && next.contains("PRESSURE_SUMMARY") && fullCount(next, labels: labels) == 6,
                  "phase \(phase), \(mainBodies().count) requests, full \(fullCount(next, labels: labels)), heavy pruned \(heavyPruned())")
        }
    }
}

/// A flag shared with the loopback server's thread.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

