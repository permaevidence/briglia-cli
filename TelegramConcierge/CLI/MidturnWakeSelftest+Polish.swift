import Foundation

/// Phone polish Part A, Codex implementation round 1, finding 1: the
/// `/status` "Last model error" line is cleared only by a decoded result of
/// the main conversational request (a model `[SKIP]` counts), never by a
/// synthetic reply such as a spend pause. A real manager over the scripted
/// loopback provider.
extension MidturnHarness {
    func polishModelErrorSection() async throws {
        let manager = await freshManager()
        clearModelSpend()
        defer { try? KeychainHelper.delete(key: KeychainHelper.openRouterToolSpendLimitDailyUSDKey) }

        // LE1: a provider refusal (400, not retried) fails the turn and is
        // kept for /status.
        server.script([#"{"error":{"message":"injected refusal le1"}}"#], statuses: [400])
        manager._testStartTurn(for: user("le1"))
        _ = await manager._testAwaitIdle(timeout: 30)
        let first = manager.lastModelError
        check("LE1 a failed model request leaves a \"Last model error\" for /status",
              first?.text.contains("le1") == true && requestBodies().count == 1,
              "\(String(describing: first)) requests \(requestBodies().count)")

        // LE2: a configured cap plus an open unknown-spend incident pauses
        // the next turn before any request (a synthetic reply).
        try KeychainHelper.save(key: KeychainHelper.openRouterToolSpendLimitDailyUSDKey, value: "10")
        try ToolChargeLedger.openUnknownAmount(jobId: UUID(), day: Date(), detail: "le2")
        server.clear()
        server.script([Self.chatText("must not be requested")])
        manager._testStartTurn(for: user("le2"))
        _ = await manager._testAwaitIdle(timeout: 30)
        let paused = manager._testMessages.last { $0.role == .assistant }?.content ?? ""
        check("LE2 a spend-paused turn (no provider request) keeps the earlier model error",
              paused.contains("can't verify today's spend") && requestBodies().isEmpty
                  && manager.lastModelError?.text == first?.text && manager.lastModelError?.at == first?.at,
              "final \(paused.prefix(100)) requests \(requestBodies().count) error \(String(describing: manager.lastModelError))")

        // LE3: without a cap the incident only reports; a model `[SKIP]`
        // is a real model result and clears the line.
        try KeychainHelper.delete(key: KeychainHelper.openRouterToolSpendLimitDailyUSDKey)
        server.clear()
        server.script([Self.chatText("[SKIP]")])
        manager._testStartTurn(for: user("le3"))
        _ = await manager._testAwaitIdle(timeout: 30)
        check("LE3 a model [SKIP] answer clears the model error",
              requestBodies().count == 1 && manager.lastModelError == nil,
              "requests \(requestBodies().count) error \(String(describing: manager.lastModelError))")

        // LE4: a new failure, then an ordinary answer, clears it too; the
        // stored text is one line.
        server.clear()
        server.script([#"{"error":{"message":"injected refusal\nle4 second line"}}"#], statuses: [400])
        manager._testStartTurn(for: user("le4"))
        _ = await manager._testAwaitIdle(timeout: 30)
        let fourth = manager.lastModelError?.text ?? ""
        server.clear()
        server.script([Self.chatText("Visible answer le4")])
        manager._testStartTurn(for: user("le4b"))
        _ = await manager._testAwaitIdle(timeout: 30)
        check("LE4 a failure is stored as one line, and an ordinary answer clears it",
              fourth.contains("le4") && !fourth.contains("\n") && manager.lastModelError == nil,
              "stored \(fourth) after \(String(describing: manager.lastModelError))")
    }
}
