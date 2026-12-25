import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Phone polish plan v9, Part B (§1.8): starting with no AI provider.
///
/// - `readiness`: the readiness rule against today's startup rules on every
///   stored combination; the texts; the removal rule and the wipe line, pure.
/// - `backstop`: `SessionAffinity.headers` / `decorate` refuse every lane but
///   `.probe` before touching anything, one log line per refusal, the
///   full-mode alert as a state change, the turn's failure text.
/// - `intake`: the setup exchange on Telegram, the app and the phone path:
///   saved once, the fixed reply, nothing sent to a model, the interrupted-
///   turn marker kept; `/prune`, the email callback, `/status`.
/// - `recovery`: restored attachments, the mid-turn queue, a wake that has
///   not run and an interrupted turn are kept through setup-mode starts and
///   executed by the switch; poll-loop producers paused.
/// - `switch`: equivalence of a setup start + `enterFullMode` with a full
///   start; the triggers; the admission rules in both orders; `.starting`.
/// - `removal`: the last ready provider cannot be removed through a running
///   Briglia at the enumerated points; allowed offline and when another is
///   ready.
///
/// Re-executes itself in a private scratch home and preference domain; the
/// model is the scripted loopback server; no network.
struct SetupModeSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__setup-mode-selftest",
        abstract: "Internal: verify setup mode (start with no AI provider).",
        shouldDisplay: false
    )

    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var only: String?

    static let linkName = "briglia-sm-setup"
    static let rootPrefix = "briglia-setup-mode-"

    @MainActor func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev") else {
            print("✖ development build required"); throw ExitCode(1)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard child else { try Self.reexecIsolated(only: only); return }
        let h = MidturnHarness(only: only)
        try await h.runSetupMode()
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) setup-mode check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) setup-mode checks passed")
    }

    static func reexecIsolated(only: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(rootPrefix + UUID().uuidString)
        for sub in ["home", "home/.config", "home/.local/share", "tmp"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home").path
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        env["CFFIXED_USER_HOME"] = home
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_DATA_HOME"] = home + "/.local/share"
        env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        env.removeValue(forKey: "BRIGLIA_TELEGRAM_API_BASE")
        env.removeValue(forKey: "BRIGLIA_EXPERIMENTAL_PHONE")
        env.removeValue(forKey: "BRIGLIA_PROFILE")
        env.removeValue(forKey: ForceDetach.environmentKey)
        // A differently named hard link gives the child a private preference
        // domain (see MidturnWakeSelftest.reexecIsolated).
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        let linked = root.appendingPathComponent(linkName)
        if link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        SelftestBundle.linkBeside(linked, source: source)
        let process = Process()
        process.executableURL = linked
        process.arguments = ["__setup-mode-selftest", "--child"] + (only.map { ["--only", $0] } ?? [])
        process.environment = env
        try process.run()
        process.waitUntilExit()
        TestPrefsDomains.purge(linkName)
        TestPrefsDomains.finalSweep()
        if process.terminationStatus != 0 { throw ExitCode(process.terminationStatus) }
    }
}

extension MidturnHarness {
    func runSetupMode() async throws {
        let data = StoragePaths.dataRoot.path
        guard data.contains(SetupModeSelftest.rootPrefix),
              ProcessInfo.processInfo.processName == SetupModeSelftest.linkName else {
            print("✖ refusing to run outside the isolated scratch home / private preference domain (data root \(data))")
            failures += 1; return
        }
        server = try CaptureServer()
        defer {
            server.stop()
            TelegramBotService.transportOverrideForTesting = nil
            smClearSeams()
        }
        try configureProvider()
        // No manager of this battery polls by itself (a stored pairing would
        // start one); the sections start polling explicitly.
        ConversationManager().shouldResumePollingOnLaunch = false
        // A /restart that would exec the test process is a failure, never a
        // silent end of the battery.
        UpgradeService.restartInterceptForTesting = {
            print("✖ SX0 a /restart reached the exec inside the setup-mode battery")
            fflush(stdout)
            exit(3)
        }
        if section("readiness") { smReadinessSection() }
        if section("readiness") { smRemovalRuleSection() }
        if section("readiness") { smWipeLineSection() }
        if section("backstop") { try await smBackstopSection() }
        if section("backstop") { try await smBackstopFullModeSection() }
        if section("intake") { try await smIntakeSection() }
        if section("intake") { try await smIntakeSurfacesSection() }
        if section("recovery") { try await smAttachmentsSection() }
        if section("recovery") { try await smQueueAndMarkerSection() }
        if section("recovery") { try await smWakeSection() }
        if section("recovery") { try await smInitReadyRaceSection() }
        if section("recovery") { try await smProducersSection() }
        if section("switch") { try await smEquivalenceSection() }
        if section("switch") { try await smTriggersSection() }
        if section("switch") { try await smAdmissionSection() }
        if section("switch") { try await smStartingSection() }
        if section("switch") { try await smCommandInProgressSection() }
        if section("switch") { try await smSwitchTableSection() }
        if section("switch") { try await smSwitchReverseSection() }
        if section("switch") { try await smStatusFirstSection() }
        if section("switch") { try await smChargeLookupSection() }
        if section("removal") { try await smRemovalSection() }
    }

    // MARK: Shared helpers

    static let smProviderKeys = [KeychainHelper.llmProviderKey, KeychainHelper.openAICompatibleBaseURLKey,
                                 KeychainHelper.openAICompatibleApiKeyKey, KeychainHelper.openAICompatibleModelKey,
                                 KeychainHelper.openRouterApiKeyKey, KeychainHelper.lmStudioModelKey,
                                 ProviderProfiles.activeProfileKey]

    func smRemoveProvider() {
        var changes: [String: String?] = [:]
        for key in Self.smProviderKeys { changes[key] = String?.none }
        try? KeychainHelper.saveBatch(changes)
    }

    func smClearSeams() {
        ConversationManager.startPointForTesting = nil
        ConversationManager.fullModeHoldForTesting = nil
        ConversationManager.runModeChangeForTesting = nil
        ProviderReadiness.enforcesRemovalForTesting = nil
        ProviderReadiness.alertEventForTesting = nil
        ProviderReadiness.armAlerts(false)
    }

    func smReset() async {
        await resetState()
        smClearSeams()
        let root = StoragePaths.dataRoot
        for name in ["pending_attachments.json", "pending_ambient.json", "run-mode"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        try? KeychainHelper.delete(key: KeychainHelper.telegramBotTokenKey)
        try? KeychainHelper.delete(key: KeychainHelper.telegramChatIdKey)
        try? KeychainHelper.save(key: KeychainHelper.emailCalendarProviderKey, value: EmailCalendarProvider.none.rawValue)
        TelegramBotService.transportOverrideForTesting = nil
    }

    /// Telegram answered in process; getUpdates is an empty batch.
    func smInstallTelegram(_ api: TGFakeBotAPI) {
        TelegramBotService.transportOverrideForTesting = { request in
            if request.url?.lastPathComponent == "getUpdates" {
                let url = request.url!
                let data = try! JSONSerialization.data(withJSONObject: ["ok": true, "result": [Any]()])
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                              headerFields: ["Content-Type": "application/json"])!)
            }
            return api.handle(request)
        }
    }

    /// A manager over clean state (or `keep` files), with or without a
    /// provider in the store when it is made, Telegram paired when `api`.
    func smManager(provider: Bool, api: TGFakeBotAPI? = nil, reset: Bool = true) async -> ConversationManager {
        if reset { await smReset() }
        if provider { try? configureProvider() } else { smRemoveProvider() }
        let manager = ConversationManager()
        await manager._testPrepareScriptedProvider(apiKey: apiKey)
        if let api {
            smInstallTelegram(api)
            try? KeychainHelper.save(key: KeychainHelper.telegramBotTokenKey, value: Self.tgToken)
            try? KeychainHelper.save(key: KeychainHelper.telegramChatIdKey, value: String(Self.tgChatId))
            await manager._svRegisterTelegram()
        }
        return manager
    }

    /// A Telegram text from the paired user, through the poll loop's call.
    func smTelegramText(_ manager: ConversationManager, _ id: Int, _ text: String) async {
        await manager._testProcessPolledUpdate(Self.tgUpdate(id, ["text": text]))
    }

    func smFileBytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    func smSettle(_ seconds: Double = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    // MARK: readiness (pure)

    /// Today's (9ed790d5) startup rules of `configure()`, copied as the oracle.
    static func smOldConfigureRule(_ s: [String: String]) -> String? {
        func v(_ k: String) -> String { (s[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        switch LLMProvider.fromStoredValue(s[KeychainHelper.llmProviderKey]) {
        case .openRouter:
            return v(KeychainHelper.openRouterApiKeyKey).isEmpty ? "Please configure your OpenRouter API key" : nil
        case .lmStudio:
            return v(KeychainHelper.lmStudioModelKey).isEmpty ? "Please configure your local model name" : nil
        case .openAICompatible:
            if v(KeychainHelper.openAICompatibleBaseURLKey).isEmpty { return "Please configure your OpenAI-compatible endpoint URL" }
            if v(KeychainHelper.openAICompatibleModelKey).isEmpty { return "Please configure your OpenAI-compatible model name" }
            if v(KeychainHelper.openAICompatibleApiKeyKey).isEmpty && !ChatGPTRoute.isSIWCSelected(stored: s) {
                return "Please configure your OpenAI-compatible API key"
            }
            return nil
        }
    }

    func smReadinessSection() {
        let providers: [String?] = [nil, "openrouter", "lmstudio", "openai_compatible", " OpenRouter ", "garbage"]
        let values: [String?] = [nil, "", "   ", "x"]
        var combos = 0, mismatches: [String] = []
        for provider in providers {
            for orKey in values { for local in values { for base in values { for model in values { for key in values {
                for siwc in [false, true] {
                    var s: [String: String] = [:]
                    if let provider { s[KeychainHelper.llmProviderKey] = provider }
                    if let orKey { s[KeychainHelper.openRouterApiKeyKey] = orKey }
                    if let local { s[KeychainHelper.lmStudioModelKey] = local }
                    if let base { s[KeychainHelper.openAICompatibleBaseURLKey] = base }
                    if let model { s[KeychainHelper.openAICompatibleModelKey] = model }
                    if let key { s[KeychainHelper.openAICompatibleApiKeyKey] = key }
                    if siwc { s[ProviderProfiles.activeProfileKey] = "chatgpt"; s[ChatGPTRoute.routeKey] = "siwc" }
                    combos += 1
                    if ProviderReadiness.problem(stored: s) != Self.smOldConfigureRule(s) { mismatches.append("\(s)") }
                }
            } } } } }
        }
        check("SM1 readiness equals today's startup rules on every stored combination (\(combos))",
              mismatches.isEmpty, mismatches.prefix(3).joined(separator: " | "))
        check("SM2 the SIWC route needs no runtime key; the legacy ChatGPT route does",
              ProviderReadiness.problem(stored: [KeychainHelper.llmProviderKey: "openai_compatible",
                  KeychainHelper.openAICompatibleBaseURLKey: "https://x", KeychainHelper.openAICompatibleModelKey: "m",
                  ProviderProfiles.activeProfileKey: "chatgpt", ChatGPTRoute.routeKey: "siwc"]) == nil
              && ProviderReadiness.problem(stored: [KeychainHelper.llmProviderKey: "openai_compatible",
                  KeychainHelper.openAICompatibleBaseURLKey: "https://x", KeychainHelper.openAICompatibleModelKey: "m",
                  ProviderProfiles.activeProfileKey: "chatgpt"]) == "Please configure your OpenAI-compatible API key")
        let en = "I can't answer yet: no AI provider is set up. On the computer, run `briglia menu` and add one (OpenRouter is the quickest)."
        let it = "Non posso ancora rispondere: nessun fornitore AI è configurato. Sul computer esegui `briglia menu` e aggiungine uno (OpenRouter è il più rapido)."
        check("SM3 the setup reply: one message, EN then IT, exact",
              SetupModeText.reply(phoneOn: false) == en + "\n\n" + it, SetupModeText.reply(phoneOn: false))
        check("SM4 the setup reply names the app only with the phone switch on",
              SetupModeText.reply(phoneOn: true) == en + " You can also add one in the Briglia app: Settings → Provider.\n\n"
                + it + " Puoi aggiungerlo anche nell'app Briglia: Impostazioni → Fornitore.")
        check("SM5 the turn's failure text for ProviderNotReady (EN then IT); other errors unchanged",
              ConversationManager.turnFailureText(ProviderNotReady(reason: "x")) == SetupModeText.turnFailure
              && SetupModeText.turnFailure.hasPrefix("No AI provider is set up now. Restart Briglia to set one up (it starts in setup mode: run `briglia menu`).")
              && SetupModeText.turnFailure.hasSuffix("Ora non c'è nessun fornitore AI configurato. Riavvia Briglia per configurarne uno (si avvia in modalità di configurazione: esegui `briglia menu`).")
              && ConversationManager.turnFailureText(URLError(.timedOut)).hasPrefix("❌ Something went wrong"))
        check("SM6 doctor's endpoint rule is the readiness rule (an OpenRouter key passes; a key-less compatible endpoint fails)",
              Doctor.mainEndpointProblem(stored: [KeychainHelper.llmProviderKey: "openrouter", KeychainHelper.openRouterApiKeyKey: "k"]) == nil
              && Doctor.mainEndpointProblem(stored: [KeychainHelper.llmProviderKey: "openai_compatible",
                  KeychainHelper.openAICompatibleBaseURLKey: "https://x", KeychainHelper.openAICompatibleModelKey: "m"])
                == "Please configure your OpenAI-compatible API key")
        check("SM7 doctor's hint follows the running Briglia's mode",
              Doctor.readinessHint("p", running: .full).contains(SetupModeText.notReadyNowEN)
              && Doctor.readinessHint("p", running: .full).contains(SetupModeText.notReadyNowIT)
              && Doctor.readinessHint("p", running: .setup).contains("setup mode")
              && Doctor.readinessHint("p", running: nil).contains("briglia menu"))
        // The menu already says it (§1.6): its page with no lane set up.
        let menuJS = QuickSetupPreflight.pageDirectory().flatMap { try? String(contentsOf: $0.appendingPathComponent("menu.js"), encoding: .utf8) } ?? ""
        check("SM8 the menu's home with no provider: \"No AI set up yet.\" and \"Choose a provider\" (EN/IT)",
              menuJS.contains("T('No AI set up yet.', 'Nessuna AI configurata.')") && menuJS.contains("T('Choose a provider', 'Scegli un fornitore')"))
        // Keyless servers stay ready (coordinator, 2026-11-30): a local or
        // OpenAI-compatible server with a model and no key (Ollama, LM Studio,
        // the test assistant's `provider=local` placeholder) is a provider. A
        // named server without a key runs on the local carrier, which needs
        // only a model (today's rule); only OpenRouter, OpenCode and OpenAI-key
        // routes need a key.
        let placeholder = [KeychainHelper.llmProviderKey: LLMProvider.lmStudio.rawValue,
                           KeychainHelper.lmStudioBaseURLKey: "http://127.0.0.1:1234/v1",
                           KeychainHelper.lmStudioModelKey: "waiting-for-phone-key"]
        var serverStore: [String: String] = [:]
        let keyless = try? ProviderServers.save(ProviderServers.Input(id: nil, name: "Ollama", baseURL: "http://localhost:11434/v1",
                                                                       apiKey: nil, model: "llama3", effort: nil, textOnly: false,
                                                                       wireProtocol: nil, nativeToolMedia: nil), in: &serverStore)
        let used = keyless.flatMap { try? ProviderServers.use($0.id, in: &serverStore) }
        let keyed: [(String, [String: String])] = [
            ("openrouter", [KeychainHelper.llmProviderKey: "openrouter"]),
            ("opencode", [KeychainHelper.llmProviderKey: "openai_compatible", KeychainHelper.openAICompatibleBaseURLKey: OpenCodeGo.baseURL,
                          KeychainHelper.openAICompatibleModelKey: "m", ProviderProfiles.activeProfileKey: "opencode"]),
            ("openai", [KeychainHelper.llmProviderKey: "openai_compatible", KeychainHelper.openAICompatibleBaseURLKey: "https://api.openai.com/v1",
                        KeychainHelper.openAICompatibleModelKey: "m", ProviderProfiles.activeProfileKey: "openai"])]
        check("SM38 keyless servers stay ready (the test assistant's local placeholder; a keyless named server activated); OpenRouter, OpenCode and OpenAI-key routes without a key do not",
              ProviderReadiness.problem(stored: placeholder) == nil
              && keyless?.carrier == .local && used != nil
              && serverStore[KeychainHelper.llmProviderKey] == LLMProvider.lmStudio.rawValue
              && ProviderReadiness.problem(stored: serverStore) == nil
              && keyed.allSatisfy { ProviderReadiness.problem(stored: $0.1) != nil },
              "placeholder \(ProviderReadiness.problem(stored: placeholder) ?? "ready") server \(ProviderReadiness.problem(stored: serverStore) ?? "ready") carrier \(String(describing: keyless?.carrier))")
    }

    func smRemovalRuleSection() {
        let orReady = [KeychainHelper.llmProviderKey: "openrouter", KeychainHelper.openRouterApiKeyKey: "k"]
        var orGone = orReady; orGone.removeValue(forKey: KeychainHelper.openRouterApiKeyKey)
        let local = [KeychainHelper.llmProviderKey: "lmstudio", KeychainHelper.lmStudioModelKey: "m"]
        let none = ProviderReadiness.LoginFacts.none
        ProviderReadiness.enforcesRemovalForTesting = true
        defer { ProviderReadiness.enforcesRemovalForTesting = nil }
        check("RP1 removing the last ready provider is refused, with the fixed text",
              ProviderReadiness.removalRefusal(before: orReady, after: orGone, auth: (none, none))
                == "This is the AI provider Briglia is using, and no other is set up. Add or choose another one first.")
        check("RP2 a change that leaves another provider ready is allowed",
              ProviderReadiness.removalRefusal(before: orReady, after: local, auth: (none, none)) == nil)
        check("RP3 a change from an unready state is not this rule's business",
              ProviderReadiness.removalRefusal(before: orGone, after: orGone, auth: (none, none)) == nil)
        let chat = [KeychainHelper.llmProviderKey: "openai_compatible", KeychainHelper.openAICompatibleBaseURLKey: "https://x",
                    KeychainHelper.openAICompatibleModelKey: "m", KeychainHelper.openAICompatibleApiKeyKey: "gen",
                    ProviderProfiles.activeProfileKey: "chatgpt"]
        let withLogin = ProviderReadiness.LoginFacts(legacyLogin: true, siwcLogin: false)
        check("RP4 for this rule a ChatGPT route needs its login: signing the legacy login out is refused; without one before, nothing to refuse",
              ProviderReadiness.removalRefusal(before: chat, after: chat, auth: (withLogin, none)) != nil
              && ProviderReadiness.removalRefusal(before: chat, after: chat, auth: (none, none)) == nil)
        var siwc = chat; siwc[ChatGPTRoute.routeKey] = "siwc"; siwc.removeValue(forKey: KeychainHelper.openAICompatibleApiKeyKey)
        check("RP5 the SIWC route uses the SIWC login fact, not the legacy one",
              ProviderReadiness.removalRefusal(before: siwc, after: siwc,
                    auth: (ProviderReadiness.LoginFacts(legacyLogin: false, siwcLogin: true), withLogin)) != nil)
        ProviderReadiness.enforcesRemovalForTesting = false
        check("RP6 offline (no running Briglia) the last provider may be removed",
              ProviderReadiness.removalRefusal(before: orReady, after: orGone, auth: (none, none)) == nil)
    }

    func smWipeLineSection() {
        typealias O = SubscriptionSharing.WipeOutcome
        let ready = [KeychainHelper.llmProviderKey: "openai_compatible", KeychainHelper.openAICompatibleBaseURLKey: "https://x",
                     KeychainHelper.openAICompatibleModelKey: "m", KeychainHelper.openAICompatibleApiKeyKey: "gen",
                     ProviderProfiles.activeProfileKey: "chatgpt"]
        var notReady = ready; notReady.removeValue(forKey: KeychainHelper.openAICompatibleApiKeyKey)
        func line(_ o: O, after: [String: String], active: Bool = true, siwc: Bool = false) -> String? {
            ConversationManager.chatGPTWipeLine(chatgptWasActive: active, onSIWC: siwc, outcome: o, after: after)
        }
        check("WL1 never-multi legacy: signed out, settings still ready → line 1 (kind b)",
              line(O(legacySignedOut: true), after: ready) == SetupModeText.wipeSignedOutStillReady
              && SetupModeText.wipeSignedOutStillReady.hasPrefix("ChatGPT was signed out. To keep using Briglia, sign in again or choose another provider with `briglia menu`."))
        check("WL2 shared login kept, selection cleared → line 2 (kind a)",
              line(O(legacySelectionCleared: true, legacyLoginKept: true), after: notReady) == SetupModeText.wipeSelectionCleared
              && line(O(siwcSelectionCleared: true, siwcLoginKept: true), after: notReady, siwc: true) == SetupModeText.wipeSelectionCleared
              && SetupModeText.wipeSelectionCleared.contains("Questo assistente non usa più l'accesso ChatGPT condiviso"))
        check("WL3 signed out and selection cleared (SIWC sole provider, own login) → line 3 (kind a)",
              line(O(siwcSignedOut: true, siwcSelectionCleared: true), after: notReady, siwc: true) == SetupModeText.wipeSignedOutAndCleared
              && line(O(legacySignedOut: true, legacySelectionCleared: true), after: notReady) == SetupModeText.wipeSignedOutAndCleared)
        check("WL4 a reported failure of the step: no added line, whatever else happened",
              line(O(legacySignedOut: true, legacySelectionCleared: true, failed: true), after: notReady) == nil
              && line(O(legacySignedOut: true, failed: true), after: ready) == nil)
        check("WL5 no login found and nothing cleared: no added line, ready or not",
              line(O(), after: ready) == nil && line(O(), after: notReady) == nil)
        check("WL6 ChatGPT not the active provider: no added line",
              line(O(legacySignedOut: true, legacySelectionCleared: true), after: notReady, active: false) == nil)
        check("WL7 the facts of the route that was selected: a legacy sign-out on the SIWC route adds nothing",
              line(O(legacySignedOut: true), after: ready, siwc: true) == nil)
        check("WL16 a selection cleared with no login found (none signed out, none kept for others): no added line, on either route",
              line(O(siwcSelectionCleared: true), after: notReady, siwc: true) == nil
              && line(O(legacySelectionCleared: true), after: notReady) == nil)
    }
}
