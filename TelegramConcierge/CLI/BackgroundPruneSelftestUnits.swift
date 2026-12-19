import Foundation

/// Pure units: the threshold-relative ceiling (B6, §9.1 v4.1, overflow-safe
/// +100k, 25k headroom, learned bound), identity-keyed window lookup and
/// the exact eligible-error table (§10.2), including the real chat
/// transport's 400 prefix.
enum BackgroundPruneSelftestUnits {
    @MainActor static func run(_ h: BackgroundPruneSelftestHarness) async {
        typealias C = BackgroundPruneCeiling
        // B6 relative ceiling edges.
        h.check("B6 default maximum, unknown window → C = 350,000", C.ceiling(maximum: 250_000, window: nil, observed: nil) == 350_000)
        h.check("B6 W 400k: maximum 250k → C = 350,000", C.ceiling(maximum: 250_000, window: 400_000, observed: nil) == 350_000)
        let c1 = C.ceiling(maximum: 342_232, window: 400_000, observed: nil)
        h.check("B6 W 400k: maximum 342,232 → C 367,232, headroom 25,000 allowed",
                c1 == 367_232 && C.backgroundAllowed(maximum: 342_232, ceiling: c1))
        let c2 = C.ceiling(maximum: 342_233, window: 400_000, observed: nil)
        h.check("B6 W 400k: maximum 342,233 → headroom 24,999 → inline",
                c2 == 367_232 && !C.backgroundAllowed(maximum: 342_233, ceiling: c2))
        h.check("B6 W 272k at the default maximum → C 239,232 (below the maximum) → inline",
                C.ceiling(maximum: 250_000, window: 272_000, observed: nil) == 239_232
                && !C.backgroundAllowed(maximum: 250_000, ceiling: 239_232))
        h.check("B6 lowered maximum 150k, unknown W → C 250,000 (not 350,000)", C.ceiling(maximum: 150_000, window: nil, observed: nil) == 250_000)
        let raised = C.ceiling(maximum: 400_000, window: 1_000_000, observed: nil)
        h.check("B6 raised maximum 400k, W 1M → C 500,000, background starts",
                raised == 500_000 && C.backgroundAllowed(maximum: 400_000, ceiling: raised))
        h.check("B6 learned bound 270k at 250k, unknown W → C 270k, headroom 20k → inline (v4.1 review)",
                C.ceiling(maximum: 250_000, window: nil, observed: 270_000) == 270_000
                && !C.backgroundAllowed(maximum: 250_000, ceiling: 270_000))
        h.check("overflow: maximum Int.max saturates instead of trapping",
                C.ceiling(maximum: Int.max, window: nil, observed: nil) == Int.max
                && C.ceiling(maximum: Int.max - 5, window: 1_000_000, observed: nil) == 1_000_000 - 32_768)
        h.check("overflow: tiny window minus reserve saturates", C.ceiling(maximum: 10_000, window: Int.min + 3, observed: nil) == Int.min)
        h.check("overflow: headroom of extreme values never traps",
                !C.backgroundAllowed(maximum: Int.max, ceiling: Int.min) && C.backgroundAllowed(maximum: Int.min, ceiling: Int.max))

        // §9.2 identity-keyed lookups.
        BackgroundPruneContextWindow.overrides = ["p|openai|chat|m|together": 200_000]
        h.check("window lookup is per identity (pin part of the identity)",
                BackgroundPruneContextWindow.window(identity: "p|openai|chat|m|together", model: "m") == 200_000
                && BackgroundPruneContextWindow.window(identity: "p|openai|chat|m|deepinfra", model: "m") == nil)
        BackgroundPruneContextWindow.overrides = [:]
        h.check("catalog is empty: every identity is 'window unknown' (C = maximum + 100k)",
                BackgroundPruneContextWindow.catalog.isEmpty)

        // §10.2 eligible errors.
        let eligible: [(String, Error, Bool)] = [
            ("Responses HTTP 400", ResponsesFailure.http(400, nil), true),
            ("Responses HTTP 413", ResponsesFailure.http(413, nil), true),
            ("Responses HTTP 401", ResponsesFailure.http(401, nil), false),
            ("Responses HTTP 429", ResponsesFailure.http(429, 1), false),
            ("Responses HTTP 503", ResponsesFailure.http(503, nil), false),
            ("Responses SSE context_length_exceeded", ResponsesFailure.failed("context_length_exceeded"), true),
            ("Responses SSE other code", ResponsesFailure.failed("server_error"), false),
            ("Responses local overflow", ResponsesFailure.overflow, false),
            ("Responses disconnected", ResponsesFailure.disconnected, false),
            ("chat HTTP 400 prefix", OpenRouterError.apiError("HTTP 400: {\"error\":{}}"), true),
            ("chat HTTP 413 prefix", OpenRouterError.apiError("HTTP 413: too big"), true),
            ("chat HTTP 500", OpenRouterError.apiError("HTTP 500: boom"), false),
            ("chat 413 exhausted (different prefix)", OpenRouterError.apiError("OpenCode refused the request body (HTTP 413) on every attempt"), false),
            ("chat notConfigured", OpenRouterError.notConfigured, false),
            ("cancellation", CancellationError(), false),
        ]
        for (label, error, expected) in eligible {
            h.check("§10.2 \(label) → \(expected ? "eligible" : "not eligible")", BackgroundPruneErrors.isEligibleInBand(error) == expected)
        }

        // E-group: the real chat transport's 400 with a nested OpenRouter body.
        let manager = await h.freshManager(history: h.prunableHistory(pairs: 2, size: 200), switchOn: false)
        h.server.script(["{\"error\":{\"message\":\"Input is too long\",\"code\":400,\"metadata\":{\"raw\":\"context_length_exceeded\"}}}"], statuses: [400])
        let error = await manager.bgPruneTestRawSendError()
        h.check("E real chat transport: HTTP 400 nested body → eligible (prefix pinned)",
                error.map(BackgroundPruneErrors.isEligibleInBand) == true, "\(String(describing: error))")
        h.server.script(["{\"error\":{\"message\":\"nope\"}}"], statuses: [401])
        let unauthorized = await manager.bgPruneTestRawSendError()
        h.check("E real chat transport: HTTP 401 → not eligible", unauthorized.map(BackgroundPruneErrors.isEligibleInBand) == false)

        // Resolve the production defaults without the harness's saved overrides.
        let maximum = SettingsCapture.evaluate(store: [:]) {
            h.check("Default conversation maximum 280k and empty-room target 70k",
                    manager.maxContextTokens == 280_000 && manager.configuredTargetContextTokens() == 70_000)
            return manager.backgroundPruneMaximum()
        }
        h.check("Background pruning uses the 280k default", maximum == 280_000)
        SettingsCapture.evaluate(store: [KeychainHelper.maxContextTokensKey: "250000",
                                         KeychainHelper.targetContextTokensKey: "55000"]) {
            h.check("Explicit 250k maximum and 55k target take precedence",
                    manager.maxContextTokens == 250_000 && manager.backgroundPruneMaximum() == 250_000
                    && manager.configuredTargetContextTokens() == 55_000)
        }

        let unknown = C.ceiling(maximum: maximum, window: nil, observed: nil)
        h.check("280k with unknown window allows 100k headroom",
                unknown == 380_000 && C.backgroundAllowed(maximum: maximum, ceiling: unknown))
        let capped = C.ceiling(maximum: maximum, window: 400_000, observed: nil)
        h.check("280k with 400k window allows 87,232 headroom after reserve",
                capped == 367_232 && C.backgroundAllowed(maximum: maximum, ceiling: capped))
        let smaller = C.ceiling(maximum: maximum, window: 272_000, observed: nil)
        h.check("280k with 272k window reserves 32,768 and prunes inline",
                smaller == 239_232 && !C.backgroundAllowed(maximum: maximum, ceiling: smaller))
        let learned = C.ceiling(maximum: maximum, window: 400_000, observed: 305_000)
        h.check("280k with learned bound 305k allows exactly 25k headroom",
                learned == 305_000 && C.backgroundAllowed(maximum: maximum, ceiling: learned))
        let tight = C.ceiling(maximum: maximum, window: 400_000, observed: 304_999)
        h.check("280k with learned bound 304,999 leaves 24,999 headroom and prunes inline",
                tight == 304_999 && !C.backgroundAllowed(maximum: maximum, ceiling: tight))

        for (limit, expected) in [(70_000, 70_000), (70_001, 70_000), (80_000, 70_000),
                                  (90_000, 70_000), (90_001, 70_000)] {
            SettingsCapture.evaluate(store: [KeychainHelper.maxContextTokensKey: String(limit)]) {
                h.check("Maximum \(limit) without a saved target defaults to \(expected)",
                        manager.maxContextTokens == limit && manager.configuredTargetContextTokens() == expected)
            }
        }
        SettingsCapture.evaluate(store: [KeychainHelper.maxContextTokensKey: "80000",
                                         KeychainHelper.targetContextTokensKey: "75000"]) {
            h.check("Explicit 75k target takes precedence over the 70k fallback at 80k",
                    manager.configuredTargetContextTokens() == 75_000)
        }

        // 5k of ordinary fixed input plus 18 measured tool rounds puts both cases above 280k.
        var history = h.prunableHistory(pairs: 18, size: 100)
        for i in history.indices where history[i].role == .assistant {
            history[i].measuredToolTokens = 17_000
        }
        let total = 5_000 + history.reduce(0) { $0 + manager.toolTokensForMessage($1, isLMStudio: false) }
        let target = SettingsCapture.evaluate(store: [:]) { manager.configuredTargetContextTokens() }
        let ordinary = manager.buildPrunePlan(for: history, totalTokens: total, targetTokens: target,
                                              protectedIndex: nil, providerIsLMStudio: false)
        h.check("Ordinary pruning stops at the first whole round below 70k",
                ordinary.toolActionCount == 15 && total - ordinary.savedTokens == 56_000)
        do {
            let room = try await RoomPromptSelftest.views(h, manager: manager)
            let fixed = 17_000
            let adaptive = SettingsCapture.evaluate(store: [:]) {
                manager.configuredTargetContextTokens(maximum: maximum, room: room)
            }
            let withBlock = manager.buildPrunePlan(for: history, totalTokens: total + fixed, targetTokens: adaptive,
                                                   protectedIndex: nil, providerIsLMStudio: false)
            h.check("A rendered 17k room raises the target to 87k and keeps the same ordinary rounds",
                    room.tokens() == fixed && adaptive == 87_000 && withBlock.toolActionCount == 15
                    && total - withBlock.savedTokens == 56_000 && total + fixed - withBlock.savedTokens == 73_000)
            var rounds = history.flatMap(\.toolInteractions)
            for index in rounds.indices { rounds[index].measuredTokenCost = 17_000 }
            let budget = ActiveTurnBudget(maximum: maximum)
            h.check("Active compaction selects the same prefix with room included in fixed input and target",
                    budget.prefixCount(rounds: rounds, fixed: 5_000, target: target, pendingNonce: nil) == 15
                    && budget.prefixCount(rounds: rounds, fixed: 5_000 + fixed, target: adaptive, pendingNonce: nil) == 15)
            try await RoomPromptSelftest.pruners(h, history: history)
        } catch {
            h.check("Room prompt fixtures", false, String(describing: error))
        }

        // Stay over target so only protection can stop the scan.
        let short = Array(history.prefix(3))
        let skipped = manager.buildPrunePlan(for: short, totalTokens: total, targetTokens: target,
                                             protectedIndex: 1, providerIsLMStudio: false)
        h.check("A protected tool row still lets the scan reach the trailing user message",
                skipped.isEmpty && skipped.pruningBoundary == 3)
        let continued = manager.buildPrunePlan(for: short + [history[3]], totalTokens: total, targetTokens: target,
                                               protectedIndex: 1, providerIsLMStudio: false)
        h.check("Only the protected row is skipped when a later tool row is eligible",
                continued.affectedIndices == [3] && continued.pruningBoundary == 4)

        let author = AssistantRoom.Member(AssistantRoomSelftest.Fixture.member("b", "Birch", 2))
        let recipient = AssistantRoom.Member(AssistantRoomSelftest.Fixture.member("default", "Aster", 1))
        let row = AssistantRoom.Message(seq: 1, id: UUID(), at: short[2].timestamp, from: author,
                                        to: [recipient], wake: false, text: "FYI")
        let carrier = RoomDelivery(recipient: recipient.id, rows: [row]).carrier
        let joined = manager.pruneSelection(short + [carrier, history[3]], total: total, target: target,
                                            trigger: short[2].id, local: false)
        h.check("A joining room delivery protects the trigger and every later row",
                joined.plan.affectedIndices == [1] && joined.plan.pruningBoundary == 3
                && joined.boundary == 2 && joined.compressed.isEmpty)
    }
}
