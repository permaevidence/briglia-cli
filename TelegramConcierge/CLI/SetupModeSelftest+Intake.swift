import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import BrigliaLink

/// A flag a test hold polls (setup-mode battery).
final class SMFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _on: Bool
    init(_ on: Bool) { _on = on }
    var on: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _on }
        set { lock.lock(); _on = newValue; lock.unlock() }
    }
}

/// An ordered log of names (start points, alert events).
final class SMLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    func add(_ item: String) { lock.lock(); _items.append(item); lock.unlock() }
    var items: [String] { lock.lock(); defer { lock.unlock() }; return _items }
    func clear() { lock.lock(); _items = []; lock.unlock() }
}

extension MidturnHarness {
    /// A text as the fake Bot API records it (`code` spans become entities).
    static func smTelegramText(_ text: String) -> String { text.replacingOccurrences(of: "`", with: "") }

    // MARK: backstop

    func smBackstopSection() async throws {
        await smReset()
        smRemoveProvider()
        // A neutral address: no affinity state is read for it either way.
        let url = URL(string: "http://127.0.0.1:9/v1/chat/completions")!
        var refused: [String] = []
        for lane in [AffinityLane.main, .archive, .subagent("s1"), .ephemeral(UUID())] {
            do { _ = try SessionAffinity.headers(url: url, apiKey: "k", lane: lane) }
            catch is ProviderNotReady { refused.append(ProviderReadiness.laneKind(lane)) }
            catch { refused.append("other:\(error)") }
        }
        check("SX1 no provider: every lane but .probe is refused by headers() with ProviderNotReady",
              refused == ["main", "archive", "subagent", "ephemeral"], "\(refused)")
        let probe = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .probe(UUID()))
        check("SX2 no provider: a setup probe (.probe) passes", probe?["User-Agent"] != nil)
        var request = URLRequest(url: url)
        request.setValue("kept", forHTTPHeaderField: "X-Kept")
        let before = ProviderReadiness.refusalsForTesting
        var decorateRefused = false
        do { try SessionAffinity.decorate(&request, apiKey: "k", lane: .main) } catch is ProviderNotReady { decorateRefused = true } catch {}
        check("SX3 decorate() refuses before touching the request, counted (logged) once",
              decorateRefused && ProviderReadiness.refusalsForTesting - before == 1
              && request.allHTTPHeaderFields ?? [:] == ["X-Kept": "kept"], "\(request.allHTTPHeaderFields ?? [:])")
        try configureProvider()
        let ready = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .main)
        check("SX4 with a provider the same request passes", ready?["User-Agent"] != nil)

        // The full-mode alert: one state change each way.
        let events = SMLog()
        ProviderReadiness.alertEventForTesting = { events.add($0) }
        ProviderReadiness.armAlerts(false)
        smRemoveProvider()
        _ = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .main)
        check("SX5 setup mode (alerts not armed): a refusal raises no alert", events.items.isEmpty, "\(events.items)")
        ProviderReadiness.armAlerts(true)
        _ = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .main)
        _ = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .archive)
        try configureProvider()
        _ = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .main)
        _ = try? SessionAffinity.headers(url: url, apiKey: "k", lane: .main)
        check("SX6 full mode: two refusals raise ONE alert; readiness back clears it once",
              events.items == ["failure", "success"], "\(events.items)")
        ProviderReadiness.armAlerts(false)
        ProviderReadiness.alertEventForTesting = nil

        // The wire harness's reviewed exception (option A): OpenRouter
        // selected, no key stored, a key held only in the service's memory.
        // Refused before anything is sent. (The intercept stops any request
        // that would get further, so a regression never reaches the network.)
        smRemoveProvider()
        try KeychainHelper.save(key: KeychainHelper.llmProviderKey, value: LLMProvider.openRouter.rawValue)
        let service = OpenRouterService()
        await service.configure(apiKey: "synthetic-in-memory-key")
        let intercepted = SMFlag(false)
        WireInterceptForTesting.handler = { _, _ in intercepted.on = true }
        defer { WireInterceptForTesting.handler = nil }
        let scratch = FileManager.default.temporaryDirectory
        var notReady = false
        do {
            _ = try await service.generateResponse(messages: [user("a question")], imagesDirectory: scratch, documentsDirectory: scratch,
                                                   turnStartDate: Date(), textOnlyOverride: false, lane: .main)
        } catch is ProviderNotReady { notReady = true } catch {}
        check("SX33 OpenRouter selected with no key stored (a key only in memory): refused before any request is sent",
              notReady && !intercepted.on, "notReady \(notReady) intercepted \(intercepted.on)")
        WireInterceptForTesting.handler = nil
        try configureProvider()
    }

    /// A Briglia in full mode whose settings were hand edited to no provider:
    /// the backstop refuses the next turn's request; the turn's reply says so.
    func smBackstopFullModeSection() async throws {
        let api = TGFakeBotAPI()
        let manager = await smManager(provider: true, api: api)
        check("SX7 a start with a provider is full mode", manager.runMode == .full)
        smRemoveProvider()
        api.clear(); server.clear()
        await smTelegramText(manager, 6101, "a question after the hand edit")
        _ = await manager._testAwaitIdle(timeout: 20)
        let failureText = Self.smTelegramText(SetupModeText.turnFailure)
        _ = await waitUntil(timeout: 5) { api.sent.contains { $0.hasPrefix(failureText) } }
        check("SX8 full mode after a hand edit: no request reaches the provider; the reply is the ProviderNotReady text",
              server.completeRequests.isEmpty && api.sent.contains { $0.hasPrefix(failureText) },
              "requests \(server.completeRequests.count) sent \(api.sent)")
        let status = (await manager.handleTerminalCommand("/status") ?? []).joined(separator: "\n")
        check("SX9 /status after the hand edit: restart Briglia (EN and IT)",
              status.hasPrefix("⚠️ " + SetupModeText.notReadyNowEN) && status.contains(SetupModeText.notReadyNowIT), String(status.prefix(200)))
        // The alert the refusal opened clears at the poll loop's look once
        // the settings are ready again, with no model request (Codex R1 note).
        let events = SMLog()
        ProviderReadiness.alertEventForTesting = { events.add($0) }
        defer { ProviderReadiness.alertEventForTesting = nil }
        ProviderReadiness.armAlerts(true)
        _ = try? SessionAffinity.headers(url: URL(string: "http://127.0.0.1:9/v1/chat/completions")!, apiKey: "k", lane: .main)
        manager.fullModeReadinessLook()
        let stillOpen = ProviderReadiness.alertIsOpen
        try configureProvider()
        manager.fullModeReadinessLook()
        check("SX37 full mode: the poll loop's look keeps the alert while not ready and clears it once ready, with no request",
              stillOpen && !ProviderReadiness.alertIsOpen && events.items.last == "success", "\(events.items)")
        ProviderReadiness.armAlerts(false)
    }

    // MARK: intake

    func smIntakeSection() async throws {
        let api = TGFakeBotAPI()
        let manager = await smManager(provider: false, api: api)
        check("SM10 a start with no provider decides setup mode in init", manager.runMode == .setup)
        let earlier = user("a question from before the restart")
        manager._testSeedHistory([earlier])
        manager._testWriteActiveTurnMarker(for: earlier)
        let marker = smFileBytes(manager.activeTurnMarkerFileURL)
        api.clear(); server.clear()
        let reply = SetupModeText.reply(phoneOn: false)
        // (Telegram sends the `code` spans as entities: its text has no backticks.)
        let sentReply = Self.smTelegramText(reply)
        await smTelegramText(manager, 6201, "hello in setup mode")
        _ = await waitUntil(timeout: 5) { api.sent.contains(sentReply) }
        var history = manager._testMessages
        check("SM11 Telegram: the message is saved once and answered with the fixed reply, sent once",
              history.filter { $0.content == "hello in setup mode" }.count == 1
              && history.last?.role == .assistant && history.last?.content == reply
              && api.sent.filter { $0 == sentReply }.count == 1, "sent \(api.sent)")
        check("SM12 Telegram: nothing reaches a model, no turn starts", server.completeRequests.isEmpty && !manager._testIsActive)
        check("SM13 the interrupted-turn marker from before is kept byte for byte",
              marker != nil && smFileBytes(manager.activeTurnMarkerFileURL) == marker)
        manager._testSetPolling(true)
        let app = await manager.sendFromApp(text: "hello from the terminal", attachments: [])
        history = manager._testMessages
        let appAccepted: Bool = { if case .accepted = app { return true }; return false }()
        check("SM14 the app/terminal: accepted, saved once, the fixed reply in history, no request",
              appAccepted && history.filter { $0.content == "hello from the terminal" }.count == 1
              && history.last?.content == reply && server.completeRequests.isEmpty)
        let carrier = UUID().uuidString
        let phone = await manager.savePhoneCarrier(id: carrier, text: "hello from the phone")
        let again = await manager.savePhoneCarrier(id: carrier, text: "hello from the phone")
        history = manager._testMessages
        check("SM15 the phone path: saved (message), the fixed reply, no request",
              phone == .saved(.message) && history.last?.content == reply && server.completeRequests.isEmpty, "\(phone)")
        check("SM16 a phone resend is found, not appended again (no double append)",
              again == .saved(.message) && history.filter { $0.id.uuidString == carrier }.count == 1
              && history.filter { $0.content == reply }.count == 3, "\(again)")
        check("SM17 the marker is still the one from before after all three exchanges",
              smFileBytes(manager.activeTurnMarkerFileURL) == marker)
        manager._testSetPolling(false)
    }

    func smIntakeSurfacesSection() async throws {
        let manager = await smManager(provider: false)
        let prune = (await manager.handleTerminalCommand("/prune") ?? []).joined(separator: "\n")
        let pulisci = (await manager.handleTerminalCommand("/pulisci") ?? []).joined(separator: "\n")
        check("SM18 /prune and /pulisci in setup mode: nothing to summarize, no request",
              prune.contains(SetupModeText.pruneRefusal) && pulisci.contains(SetupModeText.pruneRefusal)
              && server.completeRequests.isEmpty, "\(prune) | \(pulisci)")
        await manager.manualPruneFromApp()
        check("SM19 the app's prune button in setup mode: refused at the shared entry, no request", server.completeRequests.isEmpty)
        let status = (await manager.handleTerminalCommand("/status") ?? []).joined(separator: "\n")
        check("SM20 /status first line in setup mode",
              status.hasPrefix(SetupModeText.statusSetupLine(phoneOn: false))
              && SetupModeText.statusSetupLine(phoneOn: false) == "⚠️ No AI provider set up yet — Briglia is in setup mode. Run `briglia menu` on the computer",
              String(status.prefix(160)))
        let email = UnreadEmail(id: "e1", threadId: nil, from: "a@example.invalid", subject: "s", date: "d", snippet: "x")
        let delivered = await manager._testProcessEmails([email])
        check("SM21 the email callback answers not delivered until full mode (the poller redelivers)",
              !delivered && server.completeRequests.isEmpty)
        let full = await smManager(provider: true)
        let fullStatus = (await full.handleTerminalCommand("/status") ?? []).joined(separator: "\n")
        check("SM22 /status in ordinary full mode has no mode line", !fullStatus.contains("setup mode") && !fullStatus.contains(SetupModeText.notReadyNowEN))
    }
}
