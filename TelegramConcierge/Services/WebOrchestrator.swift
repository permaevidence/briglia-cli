import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - OpenRouter Configuration for Web Search Pipeline
enum ORModel {
    // Agent loop and final answer run on the MAIN agent's provider, model
    // and effort (owner decision 2026-09-25; `answer(agentService:)`), in
    // BOTH modes; `defaultMainModel` below only serves harnesses that drive
    // the orchestrator without a service. The mechanical stages below run on
    // Luna, at medium effort: benchmarked 2026-08-01 against gpt-oss-120b on
    // Groq, Luna is ~2x faster on 90k-token extraction inputs (prefill-bound)
    // and missed fewer excerpts. GPT-6 Luna replaced GPT-5.6 Luna on
    // 2026-09-23 (owner decision; verified live on the API key, OpenRouter
    // and the ChatGPT subscription: strict-JSON extraction up to 170k-token
    // pages, tools over Responses, vision). Its 1M window keeps the large
    // extraction chunks; pricing in openAIRates(forModel:).
    static let webExcerpts       = "openai/gpt-6-luna"
    static let deepExcerpt       = "openai/gpt-6-luna"
    /// web_fetch page compression: what this model drops from a page is
    /// invisible to the calling agent, so selection judgment matters here.
    static let webFetchCompression = "openai/gpt-6-luna"
    /// Page extraction and web_fetch compression while OpenRouter is the
    /// MAIN provider: GPT-6 Luna, the same model and effort (medium) as the
    /// OpenAI and ChatGPT lanes, on the hosts in
    /// `WebSearchBackend.openRouterExtractorHosts` (owner decision
    /// 2026-09-30: block selection answers in a few hundred tokens, so the
    /// model's speed decides; Luna ~4.5 s a page against 12.5 s for DeepSeek
    /// V4 Flash on Reka and 28 s on DigitalOcean). It was
    /// `deepseek/deepseek-v4-flash-0731` at low effort from 2026-09-25.
    /// Verified live 2026-09-30 on /models: id `openai/gpt-6-luna`, 1.05M
    /// context, response_format + structured_outputs + reasoning_effort, list
    /// price $0.10/M in, $0.50/M out. Spend is what OpenRouter reports
    /// (`usage.cost`, or the upstream cost on a BYOK key).
    static let openRouterExtractor = "openai/gpt-6-luna"
    static let defaultMainModel  = KeychainHelper.defaultWebSearchModel
}

enum Endpoints {
    static let openrouter     = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    /// Agent rounds on the OpenAI backend: Luna rejects function tools +
    /// reasoning_effort on chat completions, so they go through Responses.
    static let openaiResponses = URL(string: "https://api.openai.com/v1/responses")!
    static let serperSearch   = URL(string: "https://google.serper.dev/search")!
    static let jinaReaderBase = "https://r.jina.ai/"

    /// Development-build seams for hermetic selftests (same pattern as the
    /// affinity `BRIGLIA_DEV_AFFINITY_*` bases): release builds ignore the
    /// environment and always use the production hosts.
    static var serperSearchURL: URL {
        if adaCLIVersion.hasSuffix("-dev"), let raw = ProcessInfo.processInfo.environment["BRIGLIA_DEV_SERPER_BASE"],
           !raw.isEmpty, let url = URL(string: raw + "/search") { return url }
        return serperSearch
    }
    static var jinaReaderBaseURL: String {
        if adaCLIVersion.hasSuffix("-dev"), let raw = ProcessInfo.processInfo.environment["BRIGLIA_DEV_JINA_READER_BASE"],
           !raw.isEmpty { return raw.hasSuffix("/") ? raw : raw + "/" }
        return jinaReaderBase
    }
}

// MARK: - Web Search Backend
/// Which gateway serves every LLM call in the web pipeline. Selected in
/// onboarding and Settings ("Ricerca e lettura") via `selectionKey`.
enum WebSearchBackend: String, Sendable {
    /// The ONE backend/model resolver of the web pipeline and the Web
    /// researcher subagent (Codex R1a review R1). `requested` is the stored
    /// web model setting (an OpenRouter-style `vendor/model` slug; default
    /// `openai/gpt-6-luna`). `honoured` says whether the requested value is
    /// what runs:
    /// - `.openrouter`: the slug as configured, always honoured.
    /// - `.openai`: only an `openai/<id>` slug is honoured (native id = the
    ///   slug minus the prefix). A foreign gateway slug (`google/…`) and a
    ///   bare id without a vendor prefix are NOT honoured — the backend's
    ///   default runs instead (the pipeline's legacy rule, unchanged; the
    ///   researcher reports the substitution in its result note).
    /// - `.opencode`: the pinned research model by design (the backend has
    ///   no model setting), reported as honoured — no substitution note.
    static func researchModel(for backend: WebSearchBackend, requested: String) -> (model: String, honoured: Bool) {
        let fallback = KeychainHelper.defaultWebSearchModel
        let nativeFallback = fallback.hasPrefix("openai/") ? String(fallback.dropFirst("openai/".count)) : fallback
        switch backend {
        case .openrouter:
            return (requested, true)
        case .openai, .chatgpt:
            if requested.hasPrefix("openai/") { return (String(requested.dropFirst("openai/".count)), true) }
            return (nativeFallback, requested == fallback)
        case .opencode:
            return (WebOrchestrator.opencodeResearchModel, true)
        }
    }

    case openrouter   // current OpenRouter envelope, models as configured
    case openai       // api.openai.com — same models, native slugs (no "openai/" prefix)
    /// OpenCode Go. Page extraction and web_fetch compression run on GPT-6
    /// Luna over the Responses API (`WebOrchestrator.opencodeExtractorModel`,
    /// v0.2.44; mimo-v2.6-flash over chat completions before).
    case opencode
    /// The user's ChatGPT subscription (chatgpt.com Responses, streamed).
    /// Never stored and never selectable with /websearch: it is DERIVED —
    /// active exactly while the main provider is the ChatGPT subscription
    /// (owner decision 2026-09-23, "the researcher, extractor and web fetch
    /// should follow"). When the subscription reports its usage limit, web
    /// research fails with that error: no API fallback, no cooldown, no
    /// retry (owner decision 2026-09-24 — the main agent is out too).
    case chatgpt

    static let selectionKey = "ada.webSearchBackend"
    /// Since the live menu (KEYLESS_WEB_AND_LIVE_MENU plan B.4) the choice
    /// lives in secrets.json, the one atomic store every route input the
    /// menu or Telegram changes lives in. Reads prefer it; the preference
    /// above is the fallback for an install not migrated yet and is still
    /// mirrored (best effort) so a downgraded binary sees the choice.
    static let secretsSelectionKey = "ada.web.extractionBackend"

    /// The raw stored choice: secrets.json first, then the old preference.
    static func storedSelection(stored: [String: String]) -> String? {
        if ProviderAccounts.enabled { return stored[secretsSelectionKey] }
        return stored[secretsSelectionKey] ?? Prefs.store.string(forKey: selectionKey)
    }

    /// Saves a /websearch choice: secrets.json (the source of truth) plus the
    /// best-effort preference mirror.
    static func saveSelection(_ backend: WebSearchBackend) throws {
        try KeychainHelper.save(key: secretsSelectionKey, value: backend.rawValue)
        mirrorSelection(backend.rawValue)
    }

    /// The downgrade mirror (never while a change is only being prepared).
    static func mirrorSelection(_ raw: String) {
        if let capture = SettingsCapture.current {
            if !capture.readOnly { capture.recordWebBackendMirror(raw) }
            return
        }
        Prefs.store.set(raw, forKey: selectionKey)
    }

    /// Startup migration: a preference value is copied into secrets.json if
    /// that has none (the preference stays as the mirror).
    static func migrateSelectionToSecrets() {
        guard !ProviderAccounts.enabled else { return }
        guard let raw = Prefs.store.string(forKey: selectionKey), parseSelectable(raw) != nil else { return }
        _ = try? KeychainHelper.conditionalTransaction { store in
            if store[secretsSelectionKey] == nil { store[secretsSelectionKey] = raw }
        }
    }

    /// Pure resolver over a dictionary (RouteSnapshot): the backend that
    /// serves the mechanical stages and whether it is the OpenRouter follow.
    static func selection(stored: [String: String]) -> (backend: WebSearchBackend, followsMainOpenRouter: Bool) {
        if followsSubscription(stored: stored) { return (.chatgpt, false) }
        if followsOpenRouter(stored: stored) { return (.openrouter, true) }
        return (resolve(override: nil, stored: storedSelection(stored: stored),
                        hasOpenAIKey: usesOpenAI(stored),
                        hasLegacyOpenRouterKey: !(stored[KeychainHelper.openRouterApiKeyKey] ?? "").isEmpty), false)
    }

    /// Backends the user can store with /websearch or setup-api. `.chatgpt`
    /// is derived from the main provider, never stored.
    static let selectable: [WebSearchBackend] = [.openai, .opencode, .openrouter]

    /// Parse a stored or user-typed selection. Rejects `chatgpt`: a stored
    /// "chatgpt" is not a valid explicit choice (it would pin the web
    /// pipeline to a subscription the main provider may no longer use).
    static func parseSelectable(_ raw: String?) -> WebSearchBackend? {
        guard let raw, let parsed = WebSearchBackend(rawValue: raw), parsed != .chatgpt else { return nil }
        return parsed
    }

    /// Process-local override for the __web-live-test harness. Never
    /// persisted, so a killed test run cannot leave the machine's stored
    /// selection flipped (the old UserDefaults set/restore dance could).
    static var processOverride: WebSearchBackend?

    static var active: WebSearchBackend { activeSelection.backend }

    /// The backend serving the mechanical stages plus whether it is the
    /// OpenRouter follow (main provider = OpenRouter ⇒ extraction on
    /// `ORModel.openRouterExtractor` on the pinned hosts), read from ONE settings
    /// snapshot so the two can never disagree.
    static var activeSelection: (backend: WebSearchBackend, followsMainOpenRouter: Bool) {
        if let processOverride { return (processOverride, false) }
        return selection(stored: KeychainHelper.loadSnapshot())
    }

    /// Pure rule: the main provider is OpenRouter with a key (selftest seam).
    /// Derived, never stored — like the subscription follow, it wins over
    /// the /websearch choice while it holds, and the choice returns after.
    static func followsOpenRouter(stored: [String: String]) -> Bool {
        LLMProvider.fromStoredValue(stored[KeychainHelper.llmProviderKey]) == .openRouter
            && !(stored[KeychainHelper.openRouterApiKeyKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The model/effort/routing a mechanical stage actually sends. Unchanged
    /// unless the OpenRouter follow holds; then GPT-6 Luna at the stage's own
    /// effort (medium, as on the OpenAI lane) on the pinned extraction hosts,
    /// the /orprovider pin deliberately ignored (it governs the main model;
    /// its host may not serve this one), strict response_format honoured by
    /// requiring hosts that support it.
    static func stageRoute(followsMainOpenRouter: Bool, model: String, reasoning: ORChatReq.Reasoning?,
                           provider: ORChatReq.Provider?, hasResponseFormat: Bool)
        -> (model: String, reasoning: ORChatReq.Reasoning?, provider: ORChatReq.Provider?) {
        guard followsMainOpenRouter else { return (model, reasoning, provider) }
        var routing = ORChatReq.Provider(order: nil, only: openRouterExtractorHosts, allow_fallbacks: true, sort: nil)
        if hasResponseFormat { routing.require_parameters = true }
        return (ORModel.openRouterExtractor, reasoning, routing)
    }

    /// Hosts the extractor may use (GPT-6 Luna since 2026-09-30). OpenRouter
    /// serves Luna from OpenAI and Azure at list price, plus an `openai/flex`
    /// endpoint (half price, flex processing: p90 latency ~24 s on
    /// OpenRouter's stats), an `openai/fast` one (double price) and Amazon
    /// Bedrock (no response_format). The slugs `openai` and `azure` select
    /// the standard list-price endpoints only (verified by the billed rate:
    /// `openai` = 1.0×, `openai/flex` 0.5×, `openai/fast` 2.0×); with no
    /// `only`, a key without an OpenAI BYOK would be sent to the cheapest
    /// endpoint, flex. Both returned valid strict JSON on every probe
    /// (medians 4–6 s on 15–53k-token pages). A failed host is excluded on
    /// the retry, so an OpenAI outage falls to Azure and back.
    /// Until 2026-09-30 DeepSeek V4 Flash ran here on Reka and DigitalOcean
    /// (Makora dropped 2026-09-29; Cohere and others failed earlier probes).
    static let openRouterExtractorHosts = ["openai", "azure"]

    /// Total wall-clock limit for ONE extractor request (extract.excerpts,
    /// web_fetch compression and its chunks) on EVERY page-reading backend:
    /// OpenRouter (follow or /websearch), the OpenAI API key, the ChatGPT
    /// subscription and OpenCode Go. Counted from the first send of a
    /// completion attempt, transport retries and their backoff included,
    /// regardless of keepalive bytes. A time limit, not a token cap: no
    /// body sends an output cap. It bounds Briglia's WAIT, not the upstream
    /// generation: a paid per-call request (OpenRouter, OpenAI API key) keeps
    /// running and billing after the client leaves, so each cut request is
    /// recorded as an unknown-spend incident (ToolChargeLedger); the flat
    /// subscriptions (ChatGPT, OpenCode Go) have no per-call charge.
    /// Owner decisions: 300 s on the OpenRouter follow (2026-09-29, after
    /// uncapped hosts looped for 17–21 min); 120 s on every backend
    /// (2026-09-30: the one-pass block extractor returns identifiers only —
    /// slowest GPT-6 Luna extraction seen 64 s, a 291k-token page up to 29 s).
    static let extractorDeadlineSeconds: TimeInterval = 120
    /// Selftest seam: a short deadline (never persisted).
    static var extractorDeadlineOverride: TimeInterval?
    static var extractorDeadline: TimeInterval { extractorDeadlineOverride ?? extractorDeadlineSeconds }

    /// Backends billed per request. A request cut at its deadline (or
    /// otherwise abandoned while open) there has an UNKNOWN cost: written
    /// ahead, gated by the spend pause, and turned into an unknown-amount
    /// incident when abandoned. The ChatGPT subscription and OpenCode Go
    /// are flat allowances: no per-request dollars, nothing to record.
    var billedPerRequest: Bool { self == .openrouter || self == .openai }

    /// The pinned host slug an OpenRouter reply was served by, from the
    /// display name OpenRouter reports ("OpenAI", "Azure"), or nil
    /// when the name is absent or not one of the pinned hosts.
    static func extractorHostSlug(servedBy provider: String?) -> String? {
        func key(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        guard let provider, !key(provider).isEmpty else { return nil }
        return openRouterExtractorHosts.first { key($0) == key(provider) }
    }

    /// The follow route for a retry after the listed hosts failed: the same
    /// routing with those hosts removed from the pinned set, so OpenRouter
    /// cannot resend the identical request to the host that just failed. If
    /// every pinned host has failed, the full set again (never an empty
    /// `only`, which would route anywhere).
    static func steeredProvider(_ provider: ORChatReq.Provider, excluding failed: [String]) -> ORChatReq.Provider {
        let pinned = provider.only ?? openRouterExtractorHosts
        let remaining = pinned.filter { !failed.contains($0) }
        var steered = ORChatReq.Provider(order: provider.order, only: remaining.isEmpty ? pinned : remaining,
                                         allow_fallbacks: provider.allow_fallbacks, sort: provider.sort)
        steered.require_parameters = provider.require_parameters
        return steered
    }

    /// The stored/inferred backend, ignoring the subscription follow — what
    /// serves when the main provider is not the subscription.
    static var configured: WebSearchBackend {
        let snapshot = KeychainHelper.loadSnapshot()
        return resolve(
            override: nil,
            stored: storedSelection(stored: snapshot),
            hasOpenAIKey: usesOpenAI(snapshot),
            hasLegacyOpenRouterKey: !(snapshot[KeychainHelper.openRouterApiKeyKey] ?? "").isEmpty
        )
    }

    /// True while the main provider is the ChatGPT subscription with a
    /// login generation. A usage limit does not switch web research away:
    /// the main agent is on the same allowance, so both fail with the
    /// subscription's usage message.
    static var subscriptionFollowActive: Bool {
        followsSubscription(stored: KeychainHelper.loadSnapshot())
    }

    /// Pure rule behind `subscriptionFollowActive` (selftest seam).
    static func followsSubscription(stored: [String: String]) -> Bool {
        // Sign in with ChatGPT (SIWC plan §3.8): decided from the route keys,
        // never from the runtime slot. An ambiguous or disabled SIWC selection
        // still "follows" so its lanes refuse instead of moving to a paid key.
        switch ChatGPTRoute.resolve(stored: stored) {
        case .siwc, .ambiguous, .disabled: return true
        case .legacy, .notChatGPT: break
        }
        guard stored[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.chatgpt.rawValue,
              stored[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue,
              !(stored[KeychainHelper.openAICompatibleApiKeyKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        return true
    }

    /// The VALID saved choice, or nil when the backend is being inferred.
    /// An unparseable stored value is not explicit — resolve() ignores it,
    /// so /websearch and doctor must not present it as a saved choice.
    static var explicitlyStored: WebSearchBackend? {
        parseSelectable(storedSelection(stored: KeychainHelper.loadSnapshot()))
    }

    /// Pure resolution logic, separated so the selftest can exercise every
    /// combination without touching the machine's real preferences.
    ///
    /// No stored choice means the wizard's write went missing (prefs loss,
    /// partial restore, install predating the backend picker). Infer what
    /// the wizard would have stored: step 2 (mandatory OpenAI key) writes
    /// "openai", so an OpenAI key is the strongest signal — checking only
    /// the legacy OpenRouter key here used to silently downgrade such
    /// machines to OpenCode/mimo (hit live, 2026-08-16).
    static func resolve(
        override: WebSearchBackend?,
        stored: String?,
        hasOpenAIKey: Bool,
        hasLegacyOpenRouterKey: Bool
    ) -> WebSearchBackend {
        if let override { return override }
        if let parsed = parseSelectable(stored) { return parsed }
        if hasOpenAIKey { return .openai }
        return hasLegacyOpenRouterKey ? .openrouter : .opencode
    }

    /// The credential each backend would use, from stored settings alone.
    /// Mirrors WebOrchestrator.apiKey(for:) minus that instance's in-memory
    /// OpenRouter key (which can carry an env-var override for live tests).
    static func storedKey(for backend: WebSearchBackend) -> String {
        storedKey(for: backend, snapshot: KeychainHelper.loadSnapshot())
    }

    static func usesOpenAI(_ snapshot: [String: String]) -> Bool {
        // A removed borrowed key fails on the selected backend. It cannot
        // cause inference to switch to a different account.
        if let source = snapshot[ProviderAccounts.webFallback].flatMap(ProviderAccounts.WebFallback.init(rawValue:)),
           source == .voice || source == .images { return true }
        return !storedKey(for: .openai, snapshot: snapshot).isEmpty
    }

    static func storedKey(for backend: WebSearchBackend, snapshot: [String: String]) -> String {
        func first(_ keys: String...) -> String {
            for key in keys {
                if let value = snapshot[key], !value.isEmpty { return value }
            }
            return ""
        }
        switch backend {
        case .openrouter:
            return first(KeychainHelper.openRouterApiKeyKey)
        case .openai:
            if let source = snapshot[ProviderAccounts.webFallback] {
                let dedicated = first(KeychainHelper.webSearchOpenAIApiKeyKey)
                if !dedicated.isEmpty { return dedicated }
                switch ProviderAccounts.WebFallback(rawValue: source) {
                case .voice: return first(KeychainHelper.openAITranscriptionApiKeyKey)
                case .images: return first(KeychainHelper.openAIImageApiKeyKey)
                default: return ""
                }
            }
            return first(KeychainHelper.webSearchOpenAIApiKeyKey,
                         KeychainHelper.openAITranscriptionApiKeyKey,
                         KeychainHelper.openAIImageApiKeyKey)
        case .chatgpt:
            // The login generation, not a secret: the credential itself is
            // read per request from the subscription store.
            guard followsSubscription(stored: snapshot) else { return "" }
            return first(KeychainHelper.openAICompatibleApiKeyKey)
        case .opencode:
            let dedicated = first(KeychainHelper.webSearchOpenCodeApiKeyKey)
            if !dedicated.isEmpty { return dedicated }
            // The saved OpenCode provider profile is the durable credential:
            // the runtime slot below only holds it while OpenCode is the
            // ACTIVE main provider, so an opencode web selection must not
            // lose its key when the main agent hops to another provider.
            let profileKey = first(ProviderProfiles.opencodeApiKeyKey)
            if !profileKey.isEmpty { return profileKey }
            let mainBase = snapshot[KeychainHelper.openAICompatibleBaseURLKey] ?? ""
            let usesGo = ProviderAccounts.enabled
                ? ProviderServers.normalizeBase(mainBase) == OpenCodeGo.baseURL
                : SessionAffinity.isOpenCodeBaseURL(mainBase)
            if usesGo {
                return first(KeychainHelper.openAICompatibleApiKeyKey)
            }
            return ""
        }
    }

    var displayName: String {
        switch self {
        case .openrouter: return "OpenRouter"
        case .openai:     return "OpenAI"
        case .opencode:   return "OpenCode Go"
        case .chatgpt:    return "ChatGPT subscription"
        }
    }

    /// /websearch and doctor wording for the OpenRouter follow.
    static var openRouterFollowSummary: String { "GPT-6 Luna (\(ORModel.openRouterExtractor)) via openrouter.ai, OpenAI or Azure host" }

    /// What actually answers searches on this backend — shown by /websearch.
    var modelSummary: String {
        switch self {
        case .openrouter: return "configured models via openrouter.ai"
        case .openai:     return "GPT-6 Luna via api.openai.com"
        case .opencode:   return "GPT-6 Luna via your OpenCode Go plan"
        case .chatgpt:    return "GPT-6 Luna via your ChatGPT subscription"
        }
    }

    var endpoint: URL {
        // Development builds may point a backend at a local capture server
        // (affinity selftest); release builds ignore the variables.
        if adaCLIVersion.hasSuffix("-dev") {
            let env = ProcessInfo.processInfo.environment
            switch self {
            case .opencode:
                if let raw = env["BRIGLIA_DEV_AFFINITY_OPENCODE_BASE"], !raw.isEmpty, let url = URL(string: raw + "/zen/go/v1/chat/completions") { return url }
            case .openrouter:
                if let raw = env["BRIGLIA_DEV_AFFINITY_OPENROUTER_BASE"], !raw.isEmpty, let url = URL(string: raw + "/api/v1/chat/completions") { return url }
            case .openai:
                if let raw = env["BRIGLIA_DEV_OPENAI_WEB_BASE"], !raw.isEmpty, let url = URL(string: raw + "/v1/chat/completions") { return url }
            case .chatgpt:
                break
            }
        }
        switch self {
        case .openrouter: return Endpoints.openrouter
        case .openai:     return URL(string: "https://api.openai.com/v1/chat/completions")!
        case .opencode:   return URL(string: "https://opencode.ai/zen/go/v1/chat/completions")!
        // Responses only (SubscriptionWebTransport); never a chat endpoint.
        case .chatgpt:    return URL(string: SubscriptionEndpoint.inference)!
        }
    }

    /// OpenCode Go's Responses route: the extraction stages' transport on
    /// that backend since v0.2.44 (GPT-6 Luna is served on Go over Responses
    /// only; verified 2026-09-30: non-streamed JSON reply, strict
    /// `text.format` json_schema honoured, reasoning effort medium).
    static var openCodeResponsesEndpoint: URL {
        if adaCLIVersion.hasSuffix("-dev"), let raw = ProcessInfo.processInfo.environment["BRIGLIA_DEV_AFFINITY_OPENCODE_BASE"],
           !raw.isEmpty, let url = URL(string: raw + "/zen/go/v1/responses") { return url }
        return URL(string: "https://opencode.ai/zen/go/v1/responses")!
    }

    /// Whether a CHAT-COMPLETIONS extraction body attaches strict
    /// `response_format`. OpenAI enforces it (verified), OpenRouter forwards
    /// it to supporting providers; OpenCode's chat route served mimo, which
    /// ignores it (probed 2026-08-16). OpenCode's extraction stages now go
    /// through Responses (`openCodeResponsesEndpoint`), where GPT-6 Luna
    /// honours the strict `text.format` schema and it is always attached.
    var supportsResponseFormat: Bool { self != .opencode }
}

struct ProviderSettings {
    static let only = ["groq", "google-vertex"]
    static let order: [String]? = nil
    static let allowFallbacks = true
}

// MARK: - Reasoning Configuration
enum ReasoningEffort {
    case off
    case minimal, low, medium, high
    case budgetTokens(Int)
}

struct ReasoningSettings {
    static var agent:    ReasoningEffort = .medium
    static var excerpts: ReasoningEffort = .medium
    static var finalAns: ReasoningEffort = .medium
}

func makeReasoning(_ r: ReasoningEffort) -> ORChatReq.Reasoning? {
    switch r {
    case .off: return nil
    case .minimal: return .init(effort: "minimal", max_tokens: nil, exclude: true)
    case .low:    return .init(effort: "low",    max_tokens: nil, exclude: true)
    case .medium: return .init(effort: "medium", max_tokens: nil, exclude: true)
    case .high:   return .init(effort: "high",   max_tokens: nil, exclude: true)
    case .budgetTokens(let n): return .init(effort: nil, max_tokens: n, exclude: true)
    }
}

private func parseReasoningEffort(_ rawValue: String?) -> ReasoningEffort {
    let value = (rawValue ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()

    switch value {
    case "minimal":
        return .minimal
    case "low":
        return .low
    case "medium":
        return .medium
    case "high":
        return .high
    default:
        // Keep aligned with OpenRouterService fallback when setting is missing.
        return .high
    }
}

enum ResearchMode {
    case webSearch
    case deepResearch
}

// MARK: - OpenRouter Types for Pipeline
struct ORChatReq: Encodable {
    struct Msg: Encodable {
        let role: String
        /// Nil on assistant messages that carry only tool calls. Synthesized
        /// Encodable omits nil optionals, which is what the gateways expect.
        let content: String?
        var tool_calls: [ORToolCall]? = nil
        var tool_call_id: String? = nil
        /// Reasoning replay: OpenRouter returns/accepts `reasoning` and
        /// structured `reasoning_details` (which can carry provider
        /// signatures that MUST be replayed unchanged during tool use);
        /// OpenCode-style gateways use `reasoning_content`. All are kept as
        /// JSONValue and replayed verbatim, mirroring the main-agent
        /// transport (OpenRouterAPIMessage).
        var reasoning: JSONValue? = nil
        var reasoning_details: JSONValue? = nil
        var reasoning_content: JSONValue? = nil
    }
    struct Reasoning: Encodable {
        let effort: String?
        let max_tokens: Int?
        let exclude: Bool?
    }
    struct Provider: Encodable {
        let order: [String]?
        let only: [String]?
        let allow_fallbacks: Bool?
        let sort: String?
        /// Only endpoints that honour every sent parameter (strict
        /// response_format included). Omitted (nil) everywhere else.
        var require_parameters: Bool? = nil
    }
    let model: String
    let messages: [Msg]
    // No output-token cap field (max_tokens / max_completion_tokens) by
    // design (owner rule 2026-09-29): reasoning models may think at length,
    // and a cap starved them into empty completions. Calls stay bounded by
    // their timeouts, the output validation and the spend caps.
    // No temperature field either, by design (owner rule 2026-09-29): every
    // web request uses the host/model default sampling. Temperature 0.1 on
    // DeepSeek V4 Flash looped the hidden reasoning on ~1 in 5 extract.assets
    // calls (0 of 57 at 1.0/unset); the field is gone so no path can send one.
    let stream: Bool?
    let reasoning: Reasoning?
    /// OpenAI/OpenCode shape: top-level effort string instead of the object.
    let reasoning_effort: String?
    var provider: Provider?
    /// Native function calling for agent rounds (see WebAgentLoop.swift).
    var tools: [ORToolDef]? = nil
    var tool_choice: String? = nil
    /// Strict structured outputs for the extraction stages.
    var response_format: ORResponseFormat? = nil
}

struct ORChatResp: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let role: String?
            let content: String?
            let tool_calls: [ORToolCall]?
            let reasoning: JSONValue?
            let reasoning_details: JSONValue?
            let reasoning_content: JSONValue?
        }
        let message: Message
        let finish_reason: String?
        let native_finish_reason: String?
    }
    let choices: [Choice]
    let usage: OpenRouterUsage?
    /// OpenRouter names the upstream provider that served the call; OpenAI
    /// and OpenCode omit it.
    let provider: String?
}

/// Why an HTTP-2xx OpenRouter stage reply carried no usable completion,
/// decoded field by field so a partial envelope still yields what it has
/// (the old log printed an opaque 300-byte prefix of the body, which the
/// keepalive whitespace OpenRouter sends before the JSON often cut to
/// nothing useful). Carries the reply's usage so a failed but billed
/// attempt is still counted in spend.
struct StageNoCompletion {
    enum Kind: String {
        /// finish_reason (or the host's native reason) is length: the output
        /// cap ran out, typically all of it spent reasoning.
        case lengthStarved = "length_starved"
        /// The host stopped a reasoning loop (native_finish_reason
        /// repetition) with no content.
        case repetition
        /// 2xx with nothing but whitespace: the upstream dropped the call;
        /// OpenRouter does not say which host.
        case emptyBody = "empty_body"
        /// OpenRouter put an error object in a 2xx body.
        case providerError = "provider_error"
        /// A completion envelope with empty content for another reason.
        case noContent = "no_content"
        case unparseable
    }
    let kind: Kind
    let generationId: String?
    let provider: String?
    let finishReason: String?
    let nativeFinishReason: String?
    let completionTokens: Int?
    let reasoningTokens: Int?
    let bodyBytes: Int
    /// Error message (provider_error) or a short body prefix (unparseable).
    let detail: String?
    let usage: OpenRouterUsage?

    private struct Envelope: Decodable {
        struct Choice: Decodable {
            let finish_reason: String?
            let native_finish_reason: String?
        }
        struct Usage: Decodable {
            struct Details: Decodable { let reasoning_tokens: Int? }
            let completion_tokens: Int?
            let completion_tokens_details: Details?
        }
        let id: String?
        let provider: String?
        let choices: [Choice]?
        let usage: Usage?
    }
    private struct UsageOnly: Decodable { let usage: OpenRouterUsage? }

    static func classify(_ data: Data) -> StageNoCompletion {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        func make(_ kind: Kind, _ env: Envelope? = nil, provider: String? = nil, detail: String? = nil) -> StageNoCompletion {
            let choice = env?.choices?.first
            return StageNoCompletion(
                kind: kind, generationId: env?.id, provider: provider ?? env?.provider,
                finishReason: choice?.finish_reason, nativeFinishReason: choice?.native_finish_reason,
                completionTokens: env?.usage?.completion_tokens,
                reasoningTokens: env?.usage?.completion_tokens_details?.reasoning_tokens,
                bodyBytes: data.count, detail: detail,
                usage: (try? JSONDecoder().decode(UsageOnly.self, from: data))?.usage)
        }
        if text.isEmpty { return make(.emptyBody) }
        if let apiError = try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data) {
            let env = try? JSONDecoder().decode(Envelope.self, from: data)
            return make(.providerError, env, provider: apiError.error.metadata?.providerName, detail: apiError.error.composedMessage)
        }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: data), env.choices != nil || env.id != nil else {
            return make(.unparseable, detail: String(text.prefix(300)))
        }
        let choice = env.choices?.first
        let reasons = [choice?.finish_reason, choice?.native_finish_reason].compactMap { $0?.lowercased() }
        if reasons.contains(where: { $0 == "length" || $0 == "max_tokens" }) { return make(.lengthStarved, env) }
        if reasons.contains("repetition") { return make(.repetition, env) }
        return make(.noContent, env)
    }

    /// The one-line diagnosis written to the web log for a failed attempt.
    var logFields: String {
        func v(_ s: String?) -> String { s.map { $0.isEmpty ? "\"\"" : $0 } ?? "-" }
        func n(_ i: Int?) -> String { i.map(String.init) ?? "-" }
        var line = "kind=\(kind.rawValue) provider=\(v(provider)) finish=\(v(finishReason)) native=\(v(nativeFinishReason)) completion_tokens=\(n(completionTokens)) reasoning_tokens=\(n(reasoningTokens)) gen=\(v(generationId)) body_bytes=\(bodyBytes)"
        if let cost = usage?.cost?.value { line += " cost=\(cost)" }
        if let detail, !detail.isEmpty { line += " detail=\(LogText.reason(detail))" }
        return line
    }
}

struct ScrapeRequest: Codable {
    let url: String
    let focus: String
}

// MARK: - Serper Types
struct SerperSearchReq: Encodable { let q: String; let num: Int; let autocorrect: Bool = true }
struct SerperSearchResp: Decodable {
    struct Organic: Decodable { let title: String?; let link: String?; let snippet: String?; let date: String? }
    struct PAA: Decodable { let question: String?; let snippet: String?; let title: String?; let link: String? }
    struct Top: Decodable { let title: String?; let link: String?; let source: String?; let date: String? }
    struct AnswerBox: Decodable { let answer: String?; let snippet: String?; let title: String?; let link: String?; let type: String? }
    struct KG: Decodable { let title: String?; let type: String?; let description: String?; let source: String?; let url: String? }
    let organic: [Organic]?
    let peopleAlsoAsk: [PAA]?
    let topStories: [Top]?
    let answerBox: AnswerBox?
    let knowledgeGraph: KG?
}


// MARK: - Web Context Types
struct WebContext: Codable {
    var queries_used: [QueryRecord]
    var results: [WebResult]
    var answerBox: WebAnswerBox?
    var knowledgeGraph: WebKG?
    var peopleAlsoAsk: [WebPAA]?
    var topStories: [WebTop]?
    var scraped: [ScrapedDoc]
    
    static func empty() -> WebContext {
        WebContext(queries_used: [], results: [], answerBox: nil, knowledgeGraph: nil, peopleAlsoAsk: nil, topStories: nil, scraped: [])
    }
    
    func clamped(to maxBytes: Int) -> WebContext {
        var t = self
        func size(_ x: WebContext) -> Int { (try? JSONEncoder().encode(x).count) ?? .max }
        if size(t) <= maxBytes { return t }
        if t.results.count > 8 { t.results = Array(t.results.prefix(8)) }
        if size(t) <= maxBytes { return t }
        t.peopleAlsoAsk = nil; t.topStories = nil
        if size(t) <= maxBytes { return t }
        t.results = Array(t.results.prefix(5))
        return t
    }
    
    mutating func merge(with other: WebContext, maxBytes: Int) {
        let have = Set(self.results.map { $0.link })
        let add = other.results.filter { !have.contains($0.link) }
        self.results.append(contentsOf: add.prefix(40 - self.results.count))
        self.queries_used.append(contentsOf: other.queries_used)
        if self.answerBox == nil { self.answerBox = other.answerBox }
        if self.knowledgeGraph == nil { self.knowledgeGraph = other.knowledgeGraph }
        var paa = (self.peopleAlsoAsk ?? []) + (other.peopleAlsoAsk ?? [])
        if paa.count > 8 { paa = Array(paa.prefix(8)) }
        self.peopleAlsoAsk = paa.isEmpty ? nil : paa
        var ts = (self.topStories ?? []) + (other.topStories ?? [])
        if ts.count > 8 { ts = Array(ts.prefix(8)) }
        self.topStories = ts.isEmpty ? nil : ts
        self = self.clamped(to: maxBytes)
    }
}

struct QueryRecord: Codable { let query: String; let retrievedAtStep: Int }
struct WebResult: Codable { let title: String; let snippet: String; let link: String; let source: String; let date: String?; let retrievedAtStep: Int }
struct WebAnswerBox: Codable { let answer: String?; let snippet: String?; let title: String?; let link: String?; let type: String?
    init(_ x: SerperSearchResp.AnswerBox) { answer = x.answer; snippet = x.snippet; title = x.title; link = x.link; type = x.type }
}
struct WebKG: Codable { let title: String?; let type: String?; let description: String?; let source: String?; let url: String?
    init(_ x: SerperSearchResp.KG) { title = x.title; type = x.type; description = x.description; source = x.source; url = x.url }
}
struct WebPAA: Codable { let question: String?; let snippet: String?; let title: String?; let link: String?
    init(_ x: SerperSearchResp.PAA) { question = x.question; snippet = x.snippet; title = x.title; link = x.link }
}
struct WebTop: Codable { let title: String?; let link: String?; let source: String?; let date: String?
    init(_ x: SerperSearchResp.Top) { title = x.title; link = x.link; source = x.source; date = x.date }
}
struct ScrapedDoc: Codable {
    let url: String
    let source: String
    let title: String?
    let excerpts: [String]
    let links: [ExtractedLink]
    let images: [ExtractedImage]
    let retrievedAtStep: Int

    enum CodingKeys: String, CodingKey {
        case url, source, title, excerpts, links, images, retrievedAtStep
    }

    init(
        url: String,
        source: String,
        title: String?,
        excerpts: [String],
        links: [ExtractedLink] = [],
        images: [ExtractedImage] = [],
        retrievedAtStep: Int
    ) {
        self.url = url
        self.source = source
        self.title = title
        self.excerpts = excerpts
        self.links = links
        self.images = images
        self.retrievedAtStep = retrievedAtStep
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.url = try container.decode(String.self, forKey: .url)
        self.source = try container.decode(String.self, forKey: .source)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.excerpts = try container.decodeIfPresent([String].self, forKey: .excerpts) ?? []
        self.links = try container.decodeIfPresent([ExtractedLink].self, forKey: .links) ?? []
        self.images = try container.decodeIfPresent([ExtractedImage].self, forKey: .images) ?? []
        self.retrievedAtStep = try container.decode(Int.self, forKey: .retrievedAtStep)
    }
}

// MARK: - URL Reading Types (for web_fetch tool)

struct JinaReaderResult: Codable {
    let url: String
    let title: String?
    let content: String
    let links: [ExtractedLink]
    let images: [ExtractedImage]
    /// Cache/source-time metadata, present only while the Web switch is on
    /// (WEB_SUBAGENT_PLAN §4.2, O12); nil = legacy result shape, byte for byte.
    var fetched_at: String? = nil
    var served_from_cache: Bool? = nil
    var previously_fetched: String? = nil

    func asJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(self),
              let json = String(data: data, encoding: .utf8) else {
            return "{\"url\": \"\(url)\", \"error\": \"Failed to encode result\"}"
        }
        return json
    }
}

struct ExtractedLink: Codable {
    let text: String
    let url: String
}

struct ExtractedImage: Codable {
    let caption: String
    let url: String?
}

// MARK: - Web Orchestrator
struct ResearchExecutionError: LocalizedError {
    let underlyingError: Error
    let spendUSD: Double

    var errorDescription: String? {
        underlyingError.localizedDescription
    }
}

actor WebOrchestrator {
    enum ProgressStage: String {
        case planning   = "Planning..."
        case searching  = "Searching..."
        case scraping   = "Scraping..."
        case analyzing  = "Analyzing..."
        case answering  = "Generating Answer..."
    }
    
    var onProgress: ((ProgressStage) -> Void)?
    
    /// Shared with the owning executor and its children (KEYLESS_WEB plan
    /// A.9): each service call reads `current` once at its start.
    nonisolated let webConfig: WebServiceConfigBox
    private var openRouterApiKey: String { webConfig.current.openRouterKey }

    init(webConfig: WebServiceConfigBox = WebServiceConfigBox()) {
        self.webConfig = webConfig
    }
    
    private let maxWebSearchSteps = 5
    private let maxDeepResearchSteps = 6
    private let perQueryDepth = 10
    private let maxContextBytes = 300_000
    private let excerptThreshold = 8_000
    private let chunkSizeChars = 800_000
    private let maxChunksForExtraction = 5
    private let chunkOverlapChars = 4_000
    /// web_fetch chunking: 800K chars ≈ 230k tokens — comfortable in Luna's 1M
    /// window with prompt and output. (Was 300K under gpt-oss's 131k window.)
    private let webFetchChunkChars = 800_000
    private let webFetchMaxChunks = 5
    private let webFetchNoContentSentinel = "NO_RELEVANT_CONTENT"
    
    private struct ExecutionState {
        var queriesUsed: [String] = []
        var spendUSD: Double = 0
        /// The ChatGPT route of this web run, captured ONCE at run start
        /// (SIWC plan §4.1; Codex round 1 R5): every round, retry and stage of
        /// the run uses it; a later /provider or account switch never rebinds it.
        var siwc = SIWCOperationCapture.capture()
    }

    private var executionStates: [UUID: ExecutionState] = [:]

    /// Stage dispatch honours the run's captured SIWC route (round 2 R5).
    static func stageBackend(_ current: WebSearchBackend, capture: SIWCOperationCapture?) -> WebSearchBackend {
        switch capture {
        case .source?, .failure?: return .chatgpt
        case .notSIWC?, nil: return current
        }
    }

    /// The route captured at the start of `executionID`'s run. A missing
    /// state is a bug, never a reason to capture now (SIWC round 2 R5).
    private func capturedOperation(_ executionID: UUID) throws -> SIWCOperationCapture {
        guard let capture = executionStates[executionID]?.siwc else {
            throw NSError(domain: "WebOrchestrator", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "internal: a ChatGPT web request outside a captured web run"])
        }
        return capture
    }
    /// The legacy loop's agent-round backend per run, fixed at run start so a
    /// mid-run /provider hop (which moves `WebSearchBackend.active` on or off
    /// the subscription) never switches a transcript's transport. A
    /// subscription run moves to the OpenAI key once on usage exhaustion.
    private var agentBackend: [UUID: WebSearchBackend] = [:]
    /// The main-transport service of a legacy loop run (owner decision
    /// 2026-09-25), for the run's lifetime.
    private var agentServices: [UUID: OpenRouterService] = [:]

    // MARK: - web_fetch Cache
    // Two-tier LRU cache with 15-minute TTL (matches Claude Code WebFetch behavior).
    // Tier 1: url -> raw Jina markdown (shared across different prompts on same URL).
    // Tier 2: (url, prompt) -> compressed excerpt (fast repeat hits).
    private struct CachedMarkdown {
        let title: String?
        let markdown: String
        let cachedAt: Date
        /// Harness-clock time of the reader request (reported as fetched_at;
        /// `cachedAt` stays the wall clock the TTL is measured against).
        var fetchedAt: Date = Date()
    }
    private struct CachedExcerpt {
        let payload: JinaReaderResult
        let cachedAt: Date
        /// When the SOURCE bytes were fetched (the markdown tier's time), so
        /// a later excerpt-cache hit reports the original fetch time
        /// (WEB_SUBAGENT_PLAN §4.2, O12).
        var fetchedAt: Date = Date()
    }
    private let webFetchCacheTTL: TimeInterval = 15 * 60
    private let webFetchCacheCapacity = 64
    private var markdownCache: [String: CachedMarkdown] = [:]
    private var excerptCache: [String: CachedExcerpt] = [:]

    private func prunedMarkdownCache() {
        let now = Date()
        markdownCache = markdownCache.filter { now.timeIntervalSince($0.value.cachedAt) < webFetchCacheTTL }
        if markdownCache.count > webFetchCacheCapacity {
            let sorted = markdownCache.sorted { $0.value.cachedAt < $1.value.cachedAt }
            for (k, _) in sorted.prefix(markdownCache.count - webFetchCacheCapacity) {
                markdownCache.removeValue(forKey: k)
            }
        }
    }
    private func prunedExcerptCache() {
        let now = Date()
        excerptCache = excerptCache.filter { now.timeIntervalSince($0.value.cachedAt) < webFetchCacheTTL }
        if excerptCache.count > webFetchCacheCapacity {
            let sorted = excerptCache.sorted { $0.value.cachedAt < $1.value.cachedAt }
            for (k, _) in sorted.prefix(excerptCache.count - webFetchCacheCapacity) {
                excerptCache.removeValue(forKey: k)
            }
        }
    }

    // MARK: - Configuration
    
    func configure(openRouterKey: String, serperKey: String, jinaKey: String) {
        webConfig.install(.make(openRouterKey: openRouterKey, serperKey: serperKey, jinaKey: jinaKey))
    }
    
    // MARK: - Tool Interface
    
    /// Execute web search as a tool and return a condensed result for the main LLM
    func executeForTool(query: String, agentService: OpenRouterService? = nil) async throws -> WebSearchResult {
        try await executeForTool(query: query, mode: .webSearch, agentService: agentService)
    }

    /// Execute deep research as a tool and return a detailed result for the main LLM
    func executeDeepResearchForTool(query: String, agentService: OpenRouterService? = nil) async throws -> WebSearchResult {
        try await executeForTool(query: query, mode: .deepResearch, agentService: agentService)
    }

    // MARK: - Web researcher subagent tools (WEB_SUBAGENT_PLAN §4.2, R1a)
    //
    // The loop's `search` / `fetch_and_extract` network phases as first-class
    // entry points for the `web_query` / `web_extract` tools of the Web
    // subagent. Same code, same per-call caps and payload bounds; the
    // evidence bookkeeping (no hidden results, fetched_at) is the caller's.

    struct WebQueryOutcome {
        let context: WebContext
        let failures: [String]
        let dropped: Int
        let queriesRun: [String]
        /// Whether usable evidence came back (`gotResults`).
        var gotResults: Bool { !context.results.isEmpty || context.answerBox != nil || context.knowledgeGraph != nil }
    }

    struct WebExtractOutcome {
        let docs: [ScrapedDoc]
        let failures: [String]
        let dropped: Int
        /// Time of the reader requests of this call (one value for the call).
        let fetchedAt: Date
        /// Excerpt-extraction spend inside the tool.
        let spendUSD: Double
    }

    func executeWebQuery(queries: [String]) async throws -> WebQueryOutcome {
        let (queriesToRun, dropped) = WebAgentSupport.capped(queries, to: WebAgentTools.maxQueriesPerCall)
        let executionID = UUID()
        executionStates[executionID] = ExecutionState()
        defer { executionStates.removeValue(forKey: executionID) }
        let outcome = try await executeSearch(queries: queriesToRun, atStep: 1, executionID: executionID)
        return WebQueryOutcome(context: outcome.context, failures: outcome.failures, dropped: dropped, queriesRun: queriesToRun)
    }

    func executeWebExtract(requests: [ScrapeRequest], mode: ResearchMode) async throws -> WebExtractOutcome {
        let (requestsToRun, dropped) = WebAgentSupport.capped(requests, to: WebAgentTools.maxFetchRequestsPerCall)
        let executionID = UUID()
        executionStates[executionID] = ExecutionState()
        defer { executionStates.removeValue(forKey: executionID) }
        let fetchedAt = HarnessClock.now()
        let outcome = try await executeScrape(requests: requestsToRun, atStep: 1, mode: mode, executionID: executionID)
        let spend = executionStates[executionID]?.spendUSD ?? 0
        return WebExtractOutcome(docs: outcome.docs, failures: outcome.failures, dropped: dropped, fetchedAt: fetchedAt, spendUSD: spend)
    }

    /// Per-fetch excerpt budget of one `web_extract` call (the loop's bound).
    static var webExtractPayloadBudget: Int { fetchPayloadExcerptBudget }

    /// Normalized form of a URL for the evidence ledger (the same
    /// normalization the search dedup uses).
    func normalizedURL(_ url: String) -> String { normalize(url) }

    private func executeForTool(query: String, mode: ResearchMode, agentService: OpenRouterService?) async throws -> WebSearchResult {
        let executionID = UUID()
        executionStates[executionID] = ExecutionState()

        do {
            let answer = try await answer(
                userPrompt: query,
                historyPairs: [],
                mode: mode,
                executionID: executionID,
                agentService: agentService
            )
            let state = executionStates.removeValue(forKey: executionID) ?? ExecutionState()

            // Extract source URLs from the answer (angle brackets, markdown
            // links, or bare URLs — the extractor accepts all three)
            let sources = extractSourceURLs(from: answer)

            return WebSearchResult(
                summary: answer,
                sources: sources,
                searchQueriesUsed: state.queriesUsed,
                spendUSD: state.spendUSD > 0 ? state.spendUSD : nil
            )
        } catch {
            let state = executionStates.removeValue(forKey: executionID) ?? ExecutionState()
            throw ResearchExecutionError(underlyingError: error, spendUSD: state.spendUSD)
        }
    }
    
    private func extractSourceURLs(from text: String) -> [String] {
        // The prompts ask for <https://…>, but models routinely emit markdown
        // links or bare URLs instead — accept all three so `sources` doesn't
        // depend on prompt compliance. (Field-found by Briglia: web_search answers
        // used [title](url) and the angle-only regex returned zero sources on
        // every search.)
        let patterns = [
            "<(https?://[^>\\s]+)>",              // <https://example.com>
            "\\]\\((https?://[^)\\s]+)\\)",       // [title](https://example.com)
            "(?<![<(\\]])(https?://[^\\s<>()\\[\\]\"']+)"  // bare URL in prose
        ]
        var seen = Set<String>()
        var ordered: [String] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                guard let urlRange = Range(match.range(at: 1), in: text) else { continue }
                var url = String(text[urlRange])
                // Sentence punctuation glued to bare URLs ("…vedi example.com.")
                while let last = url.last, ".,;:!?".contains(last) { url.removeLast() }
                if seen.insert(url).inserted { ordered.append(url) }
            }
        }
        return ordered
    }
    
    // MARK: - Main Entry Point
    //
    // Native tool-calling agent loop. The model
    // drives real function calls; a text response without tool calls IS the
    // final answer. The old JSON-in-content protocol, its scratchpad, and the
    // separate final-answer stage are gone — the transcript is the memory.
    func answer(
        userPrompt: String,
        historyPairs: [(user: String, assistant: String)],
        mode: ResearchMode = .webSearch,
        executionID: UUID,
        agentService: OpenRouterService? = nil
    ) async throws -> String {
        // `answer` is itself an entry point: a run without state gets one here
        // (the ChatGPT route captured at its start, SIWC round 2 R5).
        let ownsState = executionStates[executionID] == nil
        if ownsState { executionStates[executionID] = ExecutionState() }
        defer { if ownsState { executionStates.removeValue(forKey: executionID) } }
        let backend = WebSearchBackend.active
        agentBackend[executionID] = backend
        defer { agentBackend[executionID] = nil }
        let userContent = buildConversationContext(historyPairs: historyPairs, currentQuestion: userPrompt)
        let maxRounds = maxSteps(for: mode)
        let systemPrompt = agentSystemPrompt(mode: mode, maxRounds: maxRounds)

        // Agent rounds run on the MAIN agent's provider, model and effort
        // (owner decision 2026-09-25), snapshotted once for the whole loop
        // run and sent through the main transport; page extraction below
        // stays on the /websearch backend. Without a service (harnesses
        // that drive the orchestrator directly) the per-backend transports
        // remain: Responses for OpenAI/subscription, chat completions with
        // tools for OpenRouter/OpenCode.
        let main: WebAgentMainTranscript?
        let chat: WebAgentChatTranscript?
        let responses: WebAgentResponsesTranscript?
        if let agentService {
            let context = await agentService.legacyWebAgentExecutionContext(executionID: executionID)
            main = WebAgentMainTranscript(context: context, systemPrompt: systemPrompt, user: userContent, at: HarnessClock.now())
            agentServices[executionID] = agentService
            chat = nil
            responses = nil
        } else if backend == .openai || backend == .chatgpt {
            main = nil
            chat = nil
            responses = WebAgentResponsesTranscript(instructions: systemPrompt, user: userContent)
        } else {
            main = nil
            chat = WebAgentChatTranscript(system: systemPrompt, user: userContent)
            responses = nil
        }
        defer {
            main?.context.responsesTurn.close()
            agentServices[executionID] = nil
        }
        func appendUser(_ text: String) {
            main?.appendNote(text)
            chat?.appendUser(text)
            responses?.appendUser(text)
        }

        // Distinguishes "searched and found nothing" (a valid outcome) from
        // "never searched at all" (the empty-report bug class).
        var webActionsAttempted = false
        var nudgedForZeroSearches = false
        var anyResultsRetrieved = false
        var pipelineFailures: [String] = []
        var seenLinks = Set<String>()

        var round = 0
        while round < maxRounds {
            round += 1
            try Task.checkCancellation()
            onProgress?(round == 1 ? .planning : .analyzing)

            let agentRound: WebAgentRound
            do {
                agentRound = try await callAgentRound(
                    main: main,
                    chat: chat,
                    responses: responses,
                    mode: mode,
                    toolChoice: nil,
                    stage: "agent.round\(round)",
                    executionID: executionID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A failed round after context has been gathered should not
                // discard that work: salvage by forcing the final answer.
                guard anyResultsRetrieved, !Self.isUsageExhausted(error) else { throw error }
                webLog("[WebOrchestrator] agent.round\(round) failed (\(LogText.reason(error))); forcing final answer from gathered context")
                appendUser("(A research step failed: \(error.localizedDescription). Write the final answer now using everything gathered so far; no more tool calls are available.)")
                return try await forcedFinalAnswer(main: main, chat: chat, responses: responses, mode: mode, executionID: executionID)
            }

            if agentRound.toolCalls.isEmpty {
                // Text without tool calls: the final answer — subject to the
                // zero-search and broken-plumbing guards.
                if !webActionsAttempted {
                    if !nudgedForZeroSearches && round < maxRounds {
                        nudgedForZeroSearches = true
                        webLog("[WebOrchestrator] agent.round\(round) ZERO_SEARCHES: concluded without attempting any search — re-prompting once")
                        appendUser("(No search has been attempted yet. You must issue at least one search tool call before the final answer can be produced.)")
                        continue
                    }
                    webLog("[WebOrchestrator] ZERO_SEARCHES: \(modeLabel(mode)) ended without any search attempted — failing instead of answering")
                    throw NSError(domain: "WebOrchestrator", code: 5, userInfo: [
                        NSLocalizedDescriptionKey: "The research agent ended without attempting a single web search, even after a re-prompt. Retry the operation."
                    ])
                }
                try throwIfOnlyFailures(anyResultsRetrieved: anyResultsRetrieved, pipelineFailures: pipelineFailures)
                return agentRound.visibleText
            }

            // Execute this round's tool calls CONCURRENTLY (each also fans
            // out internally), then render results sequentially in call
            // order so cross-round dedup stays deterministic.
            let calls = agentRound.toolCalls
            if calls.contains(where: { $0.name.lowercased() == WebAgentTools.searchName }) { onProgress?(.searching) }
            if calls.contains(where: { $0.name.lowercased() == WebAgentTools.fetchName }) { onProgress?(.scraping) }
            var networkResults = [AgentToolNetworkResult?](repeating: nil, count: calls.count)
            try await withThrowingTaskGroup(of: (Int, AgentToolNetworkResult).self) { group in
                for (index, call) in calls.enumerated() {
                    group.addTask {
                        (index, try await self.performAgentToolNetwork(call, round: round, mode: mode, executionID: executionID))
                    }
                }
                for try await (index, result) in group {
                    networkResults[index] = result
                }
            }
            for (index, call) in calls.enumerated() {
                guard let network = networkResults[index] else { continue }
                let outcome = renderAgentToolOutcome(network, seenLinks: seenLinks, executionID: executionID)
                seenLinks = outcome.seenLinks
                if outcome.attemptedWebAction { webActionsAttempted = true }
                if outcome.gotResults { anyResultsRetrieved = true }
                pipelineFailures.append(contentsOf: outcome.failures)
                main?.appendToolResult(callID: call.id, content: outcome.payload)
                chat?.appendToolResult(callID: call.id, content: outcome.payload)
                responses?.appendToolResult(callID: call.id, content: outcome.payload)
            }
            main?.commitRound()
        }

        // Round budget exhausted with the model still calling tools: force
        // the final answer over everything gathered.
        if !webActionsAttempted {
            webLog("[WebOrchestrator] ZERO_SEARCHES: \(modeLabel(mode)) exhausted rounds without any search attempted — failing instead of answering")
            throw NSError(domain: "WebOrchestrator", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "The research agent ended without attempting a single web search. Retry the operation."
            ])
        }
        try throwIfOnlyFailures(anyResultsRetrieved: anyResultsRetrieved, pipelineFailures: pipelineFailures)
        appendUser("(Research budget exhausted. Write the final answer now using everything gathered so far; no more tool calls are available.)")
        return try await forcedFinalAnswer(main: main, chat: chat, responses: responses, mode: mode, executionID: executionID)
    }

    /// Nothing was retrieved AND at least one action failed: answering now
    /// would fabricate an "I found nothing" from broken plumbing. Report the
    /// real failures instead so the caller (and the user) can see the cause.
    private func throwIfOnlyFailures(anyResultsRetrieved: Bool, pipelineFailures: [String]) throws {
        guard !anyResultsRetrieved, !pipelineFailures.isEmpty else { return }
        let summary = pipelineFailures.prefix(5).joined(separator: "; ")
        throw NSError(domain: "WebOrchestrator", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "No web results could be retrieved. Failures: \(summary)"
        ])
    }

    /// Final answer with tool calls disabled (`tool_choice: "none"`), used
    /// when the round budget runs out or a round fails after context exists.
    private func forcedFinalAnswer(
        main: WebAgentMainTranscript?,
        chat: WebAgentChatTranscript?,
        responses: WebAgentResponsesTranscript?,
        mode: ResearchMode,
        executionID: UUID
    ) async throws -> String {
        onProgress?(.answering)
        let round = try await callAgentRound(
            main: main,
            chat: chat,
            responses: responses,
            mode: mode,
            toolChoice: "none",
            stage: "agent.final",
            executionID: executionID
        )
        let text = round.visibleText
        guard !text.isEmpty else {
            throw NSError(domain: "WebOrchestrator", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "The research agent produced no final answer after its tool budget was exhausted."
            ])
        }
        return text
    }

    private func appendQueriesUsed(_ queries: [String], executionID: UUID) {
        guard !queries.isEmpty else { return }
        var state = executionStates[executionID] ?? ExecutionState()
        state.queriesUsed.append(contentsOf: queries)
        executionStates[executionID] = state
    }

    private func addSpend(_ amountUSD: Double?, executionID: UUID) {
        guard let amountUSD, amountUSD.isFinite, amountUSD > 0 else { return }
        var state = executionStates[executionID] ?? ExecutionState()
        state.spendUSD += amountUSD
        executionStates[executionID] = state
    }
    
    // MARK: - Agent System Prompts

    private func agentSystemPrompt(mode: ResearchMode, maxRounds: Int) -> String {
        if mode == .deepResearch {
            return """
            **Today is: \(nowStamp())**

            You are a deep research agent. Research the user's question thoroughly with the tools, then write the final report.

            ## HOW TO WORK
            - You have a budget of \(maxRounds) tool rounds; several tool calls fit in one round.
            - With every tool call, write a one-line visible note on what you are doing and why — it stays in the conversation and keeps the research coherent.
            - When research is complete, write the final report as a normal message with NO tool calls. A message without tool calls ends the research.
            - You must attempt at least one search before writing the report.

            ## DEEP RESEARCH STRATEGY
            1. Create a broad plan, then systematically cover subtopics.
            2. Seek primary/high-quality sources and triangulate key claims.
            3. Actively search for conflicting or limiting evidence.
            4. Keep collecting until major gaps are resolved across scope, evidence quality, and recency.

            ## FINAL REPORT CONTRACT
            - Detailed, complete, and long (not concise); cover the topic comprehensively across major subtopics.
            - Explain important nuance, caveats, and uncertainty; compare conflicting evidence when present.
            - Prefer recent and high-quality sources where appropriate.
            - Cite source URLs in angle brackets like <https://example.com> so claims can be verified. Never invent citations — only URLs that appeared in tool results.
            - End with a substantial "Sources" section listing all cited URLs.
            """
        }

        return """
        **Today is: \(nowStamp())**

        You are a research agent. Answer the user's question by researching the live web with the tools, then write the final answer.

        ## HOW TO WORK
        - You have a budget of \(maxRounds) tool rounds; use as few as the question needs. Several tool calls fit in one round.
        - With every tool call, write a one-line visible note on what you are doing and why — it stays in the conversation and keeps the research coherent.
        - When you have enough information, write the final answer as a normal message with NO tool calls. A message without tool calls ends the research.
        - You must attempt at least one search before answering.

        ## FINAL ANSWER CONTRACT
        - Concise and direct; if sources conflict, note it briefly.
        - Prefer recent sources when appropriate.
        - Cite source URLs in angle brackets like <https://example.com> so claims can be verified. Never invent citations — only URLs that appeared in tool results.
        - End with a "Sources" list of all cited URLs.
        """
    }

    private func buildConversationContext(historyPairs: [(user: String, assistant: String)], currentQuestion: String) -> String {
        var context = ""
        if !historyPairs.isEmpty {
            context += "### Previous Conversation\n\n"
            for (i, pair) in historyPairs.enumerated() {
                context += "User (\(i + 1)): \(pair.user)\nAssistant (\(i + 1)): \(pair.assistant)\n\n"
            }
        }
        context += "### Current Question\n\n\(currentQuestion)"
        return context
    }
    
    // MARK: - Agent Rounds (native tool calling)

    private func callAgentRound(
        main: WebAgentMainTranscript?,
        chat: WebAgentChatTranscript?,
        responses: WebAgentResponsesTranscript?,
        mode: ResearchMode,
        toolChoice: String?,
        stage: String,
        executionID: UUID
    ) async throws -> WebAgentRound {
        if let stub = agentRoundStubForTesting {
            return try await stub(stage, toolChoice)
        }
        if let main, let service = agentServices[executionID] {
            return try await callMainAgentRound(main, service: service, mode: mode, toolChoice: toolChoice, stage: stage, executionID: executionID)
        }
        if let responses {
            return try await callResponsesRound(
                responses, mode: mode, toolChoice: toolChoice, stage: stage, executionID: executionID)
        }
        guard let chat else {
            throw NSError(domain: "WebOrchestrator", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Internal error: no agent transcript for backend \(WebSearchBackend.active.rawValue)"
            ])
        }
        return try await callChatRound(
            chat, mode: mode, toolChoice: toolChoice, stage: stage, executionID: executionID)
    }

    /// Agent round on the MAIN transport (owner decision 2026-09-25): the
    /// loop run's main snapshot, the main agent's serializers, retries,
    /// reasoning replay and spend pricing. `tool_choice: none` (the forced
    /// final) becomes a tail instruction — the main transport keeps the tool
    /// list constant — and tool calls in that answer are never executed.
    /// A round with neither text nor tool calls is retried, then thrown.
    private func callMainAgentRound(
        _ transcript: WebAgentMainTranscript,
        service: OpenRouterService,
        mode: ResearchMode,
        toolChoice: String?,
        stage: String,
        executionID: UUID
    ) async throws -> WebAgentRound {
        let forcedFinal = toolChoice == "none"
        let model = transcript.context.model
        let maxAttempts = 3
        var attempt = 1
        while true {
            try Task.checkCancellation()
            var tail = transcript.pendingTail
            if forcedFinal {
                tail = [tail, "(Tool calls are disabled for this final answer. Reply with the answer as text only.)"]
                    .compactMap { $0 }.joined(separator: "\n\n")
            }
            webLog("[WebOrchestrator] main request stage=\(stage) mode=\(modeLabel(mode)) model=\(model) api=\(transcript.context.wireProtocol == .responses ? "responses" : "chat") effort=\(transcript.context.reasoningEffort ?? transcript.context.reasoning?.effort ?? "default") rounds=\(transcript.interactions.count) forced_final=\(forcedFinal)")
            let response = try await service.generateLegacyWebAgentRound(
                systemPrompt: transcript.systemPrompt, messages: transcript.messages,
                tools: WebAgentTools.mainTransportTools, toolResultMessages: transcript.interactions,
                tailUserMessage: tail, context: transcript.context)
            let detail: String
            switch response {
            case .text(let content, _, _, let promptTokens, let completionTokens, let spend, _, _):
                addSpend(ResearchSpend.settle(reported: spend, promptTokens: promptTokens,
                    completionTokens: completionTokens, context: transcript.context), executionID: executionID)
                let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
                webLog("[WebOrchestrator] main response stage=\(stage) content_chars=\(text.count) tool_calls=0 tokens=\(promptTokens.map(String.init) ?? "?")/\(completionTokens.map(String.init) ?? "?")")
                if !text.isEmpty {
                    transcript.clearNotes()
                    return WebAgentRound(visibleText: text, toolCalls: [])
                }
                detail = "empty text response"
            case .toolCalls(let assistant, let calls, let promptTokens, let completionTokens, let spend):
                // Paid OpenAI API rounds carry tokens only (the Responses
                // adapter reports no dollars): priced here, locally to
                // research, so they count toward tool spend and limits.
                addSpend(ResearchSpend.settle(reported: spend, promptTokens: promptTokens,
                    completionTokens: completionTokens, context: transcript.context), executionID: executionID)
                let text = (assistant.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                webLog("[WebOrchestrator] main response stage=\(stage) content_chars=\(text.count) tool_calls=\(calls.count) tokens=\(promptTokens.map(String.init) ?? "?")/\(completionTokens.map(String.init) ?? "?")")
                if forcedFinal {
                    // Never executed: the answer is whatever text came with them.
                    if !text.isEmpty {
                        transcript.clearNotes()
                        return WebAgentRound(visibleText: text, toolCalls: [])
                    }
                    detail = "tool calls instead of the forced final answer"
                } else {
                    transcript.clearNotes()
                    transcript.recordAssistant(assistant)
                    return WebAgentRound(visibleText: text, toolCalls: calls.map {
                        WebAgentToolCall(id: $0.id, name: $0.function.name, argumentsJSON: $0.function.arguments)
                    })
                }
            }
            guard attempt < maxAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "main model returned no usable agent round for '\(stage)' (model \(model)): \(detail)"
                ])
            }
            webLog("[WebOrchestrator] main stage=\(stage) empty agent round (attempt \(attempt)/\(maxAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1_500_000_000))
            attempt += 1
        }
    }

    /// Agent round over chat completions (openrouter / opencode backends).
    /// A valid round has tool calls and/or non-empty content; anything else
    /// is retried, then thrown.
    private func callChatRound(
        _ transcript: WebAgentChatTranscript,
        mode: ResearchMode,
        toolChoice: String?,
        stage: String,
        executionID: UUID
    ) async throws -> WebAgentRound {
        let backend = agentBackend[executionID] ?? WebSearchBackend.configured
        let agentMdl = agentModel(for: mode)
        // Deep-research rounds and the forced final answer reason over a
        // large transcript — same generous non-retried ceiling as before;
        // standard rounds keep the fast retried default.
        let generous = mode == .deepResearch || stage == "agent.final"

        // Agent rounds REPLAY reasoning across tool calls, so it must come
        // back in the response: strip the exclude flag the mechanical stages
        // use (on OpenRouter, exclude:true lets the model reason but returns
        // nothing to replay — reasoning continuity would silently die).
        var body = buildChatBody(
            backend: backend,
            stage: stage,
            mode: mode,
            model: agentMdl,
            messages: transcript.messages,
            reasoning: WebAgentSupport.includedInResponse(agentReasoning(for: mode)),
            provider: providerPreferences(forModel: agentMdl),
            responseFormat: nil
        )
        body.tools = WebAgentTools.chatTools
        body.tool_choice = toolChoice

        let maxAttempts = 3
        var attempt = 1
        var droppedReasoning = false
        while true {
            let data: Data
            do {
                data = try await httpJSONPostWithRetry(
                    url: backend.endpoint,
                    body: body,
                    headers: try requestHeaders(for: backend, url: backend.endpoint, lane: .ephemeral(executionID)),
                    timeout: generous ? 600 : 120,
                    label: "\(backend.rawValue) \(stage)",
                    retryTimeouts: !generous, authorization: .model(backend)
                )
            } catch let httpError as HTTPError where httpError.statusCode == 400 && !droppedReasoning {
                // Some gateways reject function tools combined with reasoning
                // parameters (OpenAI chat completions does for Luna). Retry
                // once without reasoning rather than failing the research.
                let detail = httpError.localizedDescription.lowercased()
                guard detail.contains("reasoning"), body.reasoning != nil || body.reasoning_effort != nil else {
                    throw httpError
                }
                droppedReasoning = true
                webLog("[WebOrchestrator] \(stage) REASONING_DROPPED_FOR_TOOLS backend=\(backend.rawValue): \(LogText.reason(httpError))")
                body = ORChatReq(
                    model: body.model, messages: body.messages,
                    stream: body.stream, reasoning: nil, reasoning_effort: nil, provider: body.provider,
                    tools: body.tools, tool_choice: body.tool_choice, response_format: nil)
                continue
            }

            if let resp = try? JSONDecoder().decode(ORChatResp.self, from: data),
               let choice = resp.choices.first {
                let message = choice.message
                let content = (message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let toolCalls = (message.tool_calls ?? []).map {
                    WebAgentToolCall(id: $0.id, name: $0.function.name, argumentsJSON: $0.function.arguments)
                }
                let finish = choice.finish_reason ?? "nil"
                let promptTok = resp.usage?.promptTokens.map(String.init) ?? "?"
                let completionTok = resp.usage?.completionTokens.map(String.init) ?? "?"
                webLog("[WebOrchestrator] \(backend.rawValue) response stage=\(stage) mode=\(modeLabel(mode)) content_chars=\(content.count) tool_calls=\(toolCalls.count) finish=\(finish) provider=\(resp.provider ?? "-") tokens=\(promptTok)/\(completionTok)")
                if !content.isEmpty || !toolCalls.isEmpty {
                    addSpend(callSpendUSD(for: backend, model: self.resolvedModel(for: backend, requested: agentMdl), usage: resp.usage), executionID: executionID)
                    if let finishReason = choice.finish_reason, finishReason != "stop", finishReason != "tool_calls" {
                        webLog("[WebOrchestrator] TRUNCATED_GENERATION stage=\(stage) finish=\(finishReason) completion_tokens=\(completionTok)")
                    }
                    transcript.appendAssistant(message)
                    return WebAgentRound(visibleText: content, toolCalls: toolCalls)
                }
            }

            let detail: String
            if let apiError = try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data) {
                detail = apiError.error.composedMessage
            } else {
                let snippet = String(data: data.prefix(300), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                detail = snippet.isEmpty ? "empty response body" : "unexpected response: \(snippet)"
            }
            guard attempt < maxAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "\(backend.rawValue) returned no usable agent round for '\(stage)' (model \(resolvedModel(for: backend, requested: agentMdl))): \(detail)"
                ])
            }
            webLog("[WebOrchestrator] \(backend.rawValue) stage=\(stage) empty agent round (attempt \(attempt)/\(maxAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1_500_000_000))
            attempt += 1
        }
    }

    /// Agent round over the OpenAI Responses API: function tools + reasoning
    /// coexist there, and encrypted reasoning items are replayed for true
    /// chain-of-thought continuity across rounds (store:false — stateless).
    private func callResponsesRound(
        _ transcript: WebAgentResponsesTranscript,
        mode: ResearchMode,
        toolChoice: String?,
        stage: String,
        executionID: UUID
    ) async throws -> WebAgentRound {
        if agentBackend[executionID] == .chatgpt {
            return try await callSubscriptionResponsesRound(
                transcript, mode: mode, toolChoice: toolChoice, stage: stage, executionID: executionID)
        }
        let generous = mode == .deepResearch || stage == "agent.final"
        let model = resolvedModel(for: .openai, requested: agentModel(for: mode))
        let effort = agentReasoning(for: mode)?.effort

        let req = OAIResponsesReq(
            model: model,
            instructions: transcript.instructions,
            input: transcript.input,
            tools: WebAgentTools.responsesTools,
            tool_choice: toolChoice,
            reasoning: effort.map { OAIResponsesReq.Reasoning(effort: $0) }
        )
        webLog("[WebOrchestrator] openai request stage=\(stage) mode=\(modeLabel(mode)) model=\(model) api=responses reasoning=\(effort ?? "default") input_items=\(transcript.input.count) tool_choice=\(toolChoice ?? "auto")")

        let maxAttempts = 3
        var attempt = 1
        while true {
            let data = try await httpJSONPostWithRetry(
                url: Endpoints.openaiResponses,
                body: req,
                headers: try requestHeaders(for: .openai, url: Endpoints.openaiResponses, lane: .ephemeral(executionID)),
                timeout: generous ? 600 : 120,
                label: "openai \(stage)",
                retryTimeouts: !generous,
                usageRecord: ResponsesUsageStore.Record(requestID: UUID(), operationID: executionID,
                    provider: .openaiAPI, model: String(model.prefix(128)), lane: "ephemeral", operation: .webResearch, attempt: 1),
                authorization: .model(.openai)
            )

            var detail = "empty response body"
            if let resp = try? JSONDecoder().decode(OAIResponsesResp.self, from: data) {
                if let apiError = resp.error, let message = apiError.message {
                    detail = "\(apiError.code ?? "error"): \(message)"
                } else {
                    let output = resp.output ?? []
                    let round = WebAgentResponsesTranscript.parseRound(outputItems: output)
                    let inTok = resp.usage?.input_tokens
                    let outTok = resp.usage?.output_tokens
                    webLog("[WebOrchestrator] openai response stage=\(stage) mode=\(modeLabel(mode)) status=\(resp.status ?? "nil") output_items=\(output.count) content_chars=\(round.visibleText.count) tool_calls=\(round.toolCalls.count) tokens=\(inTok.map(String.init) ?? "?")/\(outTok.map(String.init) ?? "?")")
                    if resp.status == "incomplete" {
                        webLog("[WebOrchestrator] TRUNCATED_GENERATION stage=\(stage) status=incomplete output_tokens=\(outTok.map(String.init) ?? "?")")
                    }
                    if !round.visibleText.isEmpty || !round.toolCalls.isEmpty {
                        addSpend(estimatedOpenAISpendUSD(model: model, promptTokens: inTok, completionTokens: outTok), executionID: executionID)
                        transcript.appendOutputItems(output)
                        return round
                    }
                    detail = "no message or tool call in \(output.count) output items (status \(resp.status ?? "nil"))"
                }
            } else {
                let snippet = String(data: data.prefix(300), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !snippet.isEmpty { detail = "unexpected response: \(snippet)" }
            }

            guard attempt < maxAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "openai returned no usable agent round for '\(stage)' (model \(model)): \(detail)"
                ])
            }
            webLog("[WebOrchestrator] openai stage=\(stage) empty agent round (attempt \(attempt)/\(maxAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1_500_000_000))
            attempt += 1
        }
    }

    /// Legacy-loop agent round over the ChatGPT subscription: the same
    /// Responses transcript, tools and effort as the OpenAI-key round, sent
    /// through SubscriptionWebTransport (streamed; no max_output_tokens).
    private func callSubscriptionResponsesRound(
        _ transcript: WebAgentResponsesTranscript,
        mode: ResearchMode,
        toolChoice: String?,
        stage: String,
        executionID: UUID
    ) async throws -> WebAgentRound {
        let model = resolvedModel(for: .chatgpt, requested: agentModel(for: mode))
        let effort = agentReasoning(for: mode)?.effort
        var body: [String: JSONValue] = [
            "model": .string(model),
            "instructions": .string(transcript.instructions),
            "input": .array(transcript.input),
            "tools": .array(WebAgentTools.responsesTools),
            "include": .array([.string("reasoning.encrypted_content")]),
        ]
        if let toolChoice { body["tool_choice"] = .string(toolChoice) }
        if let effort { body["reasoning"] = .object(["effort": .string(effort)]) }
        webLog("[WebOrchestrator] chatgpt request stage=\(stage) mode=\(modeLabel(mode)) model=\(model) api=responses reasoning=\(effort ?? "default") input_items=\(transcript.input.count) tool_choice=\(toolChoice ?? "auto")")
        let generous = mode == .deepResearch || stage == "agent.final"
        let maxAttempts = 3
        var attempt = 1
        while true {
            let data = try await SubscriptionWebTransport.post(body: body, lane: .ephemeral(executionID), timeout: generous ? 600 : 180,
                                                               operation: try capturedOperation(executionID))
            var detail = "empty response body"
            if let resp = try? JSONDecoder().decode(OAIResponsesResp.self, from: data) {
                let output = resp.output ?? []
                let round = WebAgentResponsesTranscript.parseRound(outputItems: output)
                webLog("[WebOrchestrator] chatgpt response stage=\(stage) mode=\(modeLabel(mode)) status=\(resp.status ?? "nil") output_items=\(output.count) content_chars=\(round.visibleText.count) tool_calls=\(round.toolCalls.count) tokens=\(resp.usage?.input_tokens.map(String.init) ?? "?")/\(resp.usage?.output_tokens.map(String.init) ?? "?")")
                if resp.status == "incomplete" && !round.toolCalls.isEmpty {
                    // A truncated round may carry half-formed calls: never
                    // execute them (the transport already refuses `failed`).
                    detail = "incomplete response with \(round.toolCalls.count) tool call(s), not executed"
                } else if !round.visibleText.isEmpty || !round.toolCalls.isEmpty {
                    if resp.status == "incomplete" {
                        webLog("[WebOrchestrator] TRUNCATED_GENERATION stage=\(stage) status=incomplete backend=chatgpt content_chars=\(round.visibleText.count)")
                    }
                    transcript.appendOutputItems(output)
                    return round
                } else {
                    detail = "no message or tool call in \(output.count) output items (status \(resp.status ?? "nil"))"
                }
            }
            guard attempt < maxAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "chatgpt returned no usable agent round for '\(stage)' (model \(model)): \(detail)"
                ])
            }
            webLog("[WebOrchestrator] chatgpt stage=\(stage) empty agent round (attempt \(attempt)/\(maxAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1_500_000_000))
            attempt += 1
        }
    }

    // MARK: - Agent Tool Dispatch
    //
    // Two phases: the NETWORK phase (Serper/Jina/extraction — safe to run
    // concurrently across a round's calls) and the RENDER phase (pure,
    // sequential in call order, so the cross-round `seenLinks` dedup is
    // deterministic regardless of network completion order).

    /// Network-phase result of one tool call. Internal so the selftest can
    /// stub the network phase and exercise the orchestration state machine.
    /// `queriesRun` rides along so the render phase records query history in
    /// deterministic call order (recording inside the concurrent phase made
    /// the ordering depend on network completion).
    enum AgentToolNetworkResult {
        case search(context: WebContext, failures: [String], dropped: Int, queriesRun: [String])
        case fetch(docs: [ScrapedDoc], failures: [String], dropped: Int)
        /// Bad arguments or unknown tool — reported to the model, does not
        /// count as an attempted web action.
        case toolError(message: String)
    }

    private struct AgentToolOutcome {
        let payload: String
        let attemptedWebAction: Bool
        let gotResults: Bool
        let failures: [String]
        let seenLinks: Set<String>
    }

    /// Per-fetch excerpt budget entering the transcript. Matches the old
    /// behavior's practical bound (a 32k-token extraction output).
    private static let fetchPayloadExcerptBudget = 120_000

    private func performAgentToolNetwork(
        _ call: WebAgentToolCall,
        round: Int,
        mode: ResearchMode,
        executionID: UUID
    ) async throws -> AgentToolNetworkResult {
        if let stub = toolNetworkStubForTesting {
            return try await stub(call)
        }
        switch call.name.lowercased() {
        case WebAgentTools.searchName:
            guard let args = try? JSONDecoder().decode(SearchToolArgs.self, from: Data(call.argumentsJSON.utf8)),
                  !args.queries.isEmpty else {
                return .toolError(message: "Could not parse arguments. Expected {\"queries\": [\"...\"]} with at least one query.")
            }
            let (queriesToRun, dropped) = WebAgentSupport.capped(args.queries, to: WebAgentTools.maxQueriesPerCall)
            let outcome = try await executeSearch(queries: queriesToRun, atStep: round, executionID: executionID)
            return .search(context: outcome.context, failures: outcome.failures, dropped: dropped, queriesRun: queriesToRun)

        case WebAgentTools.fetchName:
            guard let args = try? JSONDecoder().decode(FetchToolArgs.self, from: Data(call.argumentsJSON.utf8)),
                  !args.requests.isEmpty else {
                return .toolError(message: "Could not parse arguments. Expected {\"requests\": [{\"url\": \"...\", \"focus\": \"...\"}]} with at least one request.")
            }
            let (requestsToRun, dropped) = WebAgentSupport.capped(args.requests, to: WebAgentTools.maxFetchRequestsPerCall)
            let outcome = try await executeScrape(requests: requestsToRun, atStep: round, mode: mode, executionID: executionID)
            return .fetch(docs: outcome.docs, failures: outcome.failures, dropped: dropped)

        default:
            return .toolError(message: "Unknown tool '\(call.name)'. Available tools: \(WebAgentTools.searchName), \(WebAgentTools.fetchName).")
        }
    }

    private func renderAgentToolOutcome(
        _ network: AgentToolNetworkResult,
        seenLinks: Set<String>,
        executionID: UUID
    ) -> AgentToolOutcome {
        func encodePayload<T: Encodable>(_ value: T) -> String {
            (try? String(data: JSONEncoder().encode(value), encoding: .utf8) ?? "{}") ?? "{}"
        }
        struct ToolErrorPayload: Encodable { let error: String }

        switch network {
        case .search(let context, let failures, let dropped, let queriesRun):
            appendQueriesUsed(queriesRun, executionID: executionID)
            var seen = seenLinks
            let (fresh, omitted) = WebAgentSupport.dedupeAgainstSeen(context.results, seen: &seen)
            let payload = SearchToolPayload(
                results: fresh,
                answer_box: context.answerBox,
                knowledge_graph: context.knowledgeGraph,
                people_also_ask: context.peopleAlsoAsk,
                top_stories: context.topStories,
                failed_queries: failures.isEmpty ? nil : failures,
                dropped_queries: dropped > 0 ? dropped : nil,
                omitted_repeats: omitted > 0 ? omitted : nil
            )
            let gotResults = !context.results.isEmpty
                || context.answerBox != nil
                || context.knowledgeGraph != nil
            return AgentToolOutcome(
                payload: encodePayload(payload),
                attemptedWebAction: true,
                gotResults: gotResults,
                failures: failures.map { "search — \($0)" },
                seenLinks: seen)

        case .fetch(let docs, let failures, let dropped):
            let perDocBudget = Self.fetchPayloadExcerptBudget / max(1, docs.count)
            let pages = docs.map { doc -> FetchToolPayload.Page in
                let (kept, truncated) = WebAgentSupport.clampExcerpts(doc.excerpts, totalBudget: perDocBudget)
                if truncated {
                    webLog("[WebOrchestrator] fetch payload truncated site=\(LogText.site(doc.url)) budget=\(perDocBudget)")
                }
                return FetchToolPayload.Page(
                    url: doc.url,
                    title: doc.title,
                    excerpts: kept,
                    relevant_links: doc.links.isEmpty ? nil : doc.links,
                    relevant_images: doc.images.isEmpty ? nil : doc.images,
                    excerpts_truncated: truncated ? true : nil
                )
            }
            let payload = FetchToolPayload(
                pages: pages,
                failed_urls: failures.isEmpty ? nil : failures,
                dropped_requests: dropped > 0 ? dropped : nil
            )
            return AgentToolOutcome(
                payload: encodePayload(payload),
                attemptedWebAction: true,
                gotResults: !docs.isEmpty,
                failures: failures.map { "scrape — \($0)" },
                seenLinks: seenLinks)

        case .toolError(let message):
            return AgentToolOutcome(
                payload: encodePayload(ToolErrorPayload(error: message)),
                attemptedWebAction: false,
                gotResults: false,
                failures: [],
                seenLinks: seenLinks)
        }
    }

    // MARK: - Test Seams
    //
    // Selftest-only stubs replacing the model round and the tool network
    // phase, so the orchestration state machine (zero-search guard, salvage,
    // budget exhaustion, only-failures) can be exercised hermetically.
    // Never set in production.

    private var agentRoundStubForTesting: (@Sendable (_ stage: String, _ toolChoice: String?) async throws -> WebAgentRound)?
    private var toolNetworkStubForTesting: (@Sendable (_ call: WebAgentToolCall) async throws -> AgentToolNetworkResult)?

    func setTestStubs(
        agentRound: (@Sendable (_ stage: String, _ toolChoice: String?) async throws -> WebAgentRound)?,
        toolNetwork: (@Sendable (_ call: WebAgentToolCall) async throws -> AgentToolNetworkResult)?
    ) {
        agentRoundStubForTesting = agentRound
        toolNetworkStubForTesting = toolNetwork
    }

    // MARK: - Tool Execution
    private func executeSearch(queries: [String], atStep: Int, executionID: UUID) async throws -> (context: WebContext, failures: [String]) {
        var seen = Set<String>()
        var results: [WebResult] = []
        var queryRecords: [QueryRecord] = []
        var firstAB: SerperSearchResp.AnswerBox?
        var firstKG: SerperSearchResp.KG?
        var paa: [SerperSearchResp.PAA] = []
        var top: [SerperSearchResp.Top] = []
        var failures: [String] = []

        // The search service for THIS call (KEYLESS_WEB plan A.3), from one
        // configuration value; the Serper path is literally today's.
        let snapshot = try ProviderAccounts.serviceSnapshot()
        let serper = ProviderAccounts.enabled ? snapshot[KeychainHelper.serperApiKeyKey] ?? "" : webConfig.current.serperKey
        let service = KeylessSearchSwitch.resolve(serperKey: serper, snapshot: snapshot)

        // One failed query must not sink its siblings: collect per-query
        // outcomes instead of letting the first error cancel the group.
        await withTaskGroup(of: (query: String, response: SerperSearchResp?, errorText: String?).self) { group in
            for q in queries {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        switch service {
                        case .serper:
                            return (q, try await self.serperSearch(q, apiKey: serper), nil)
                        case .parallelKeyless:
                            return (q, try await self.parallelSearch(q), nil)
                        case .none:
                            // No HTTP request, no health record, no breaker effect.
                            return (q, nil, Self.noSearchServiceMessage)
                        }
                    } catch is CancellationError {
                        return (q, nil, nil)
                    } catch {
                        return (q, nil, error.localizedDescription)
                    }
                }
            }
            for await item in group {
                guard let r = item.response else {
                    if let errorText = item.errorText {
                        failures.append("\(item.query): \(errorText)")
                    }
                    continue
                }
                queryRecords.append(QueryRecord(query: item.query, retrievedAtStep: atStep))
                if firstAB == nil { firstAB = r.answerBox }
                if firstKG == nil { firstKG = r.knowledgeGraph }
                if let p = r.peopleAlsoAsk { paa.append(contentsOf: p.prefix(6)) }
                if let t = r.topStories { top.append(contentsOf: t.prefix(6)) }
                if let org = r.organic {
                    for item in org.prefix(perQueryDepth) {
                        guard let link = item.link, let title = item.title else { continue }
                        let key = normalize(link)
                        if seen.contains(key) { continue }
                        seen.insert(key)
                        results.append(WebResult(title: title, snippet: (item.snippet ?? "").prefixing(460), link: link, source: URL(string: link)?.host?.lowercased() ?? "", date: item.date, retrievedAtStep: atStep))
                    }
                }
            }
        }
        try Task.checkCancellation()

        let context = WebContext(queries_used: queryRecords, results: results, answerBox: firstAB.map(WebAnswerBox.init), knowledgeGraph: firstKG.map(WebKG.init), peopleAlsoAsk: paa.map(WebPAA.init), topStories: top.map(WebTop.init), scraped: []).clamped(to: maxContextBytes)
        return (context, failures)
    }
    
    private func executeScrape(
        requests: [ScrapeRequest],
        atStep: Int,
        mode: ResearchMode,
        executionID: UUID
    ) async throws -> (docs: [ScrapedDoc], failures: [String]) {
        let outcome = await withTaskGroup(of: (url: String, doc: ScrapedDoc?, errorText: String?, usageExhausted: Bool).self) { group in
            for req in requests {
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let doc = try await self.scrapeAndExtract(
                            url: req.url,
                            focus: req.focus,
                            atStep: atStep,
                            mode: mode,
                            executionID: executionID
                        )
                        return (req.url, doc, nil, false)
                    } catch is CancellationError {
                        return (req.url, nil, nil, false)
                    } catch {
                        return (req.url, nil, error.localizedDescription, Self.isUsageExhausted(error))
                    }
                }
            }
            var docs: [ScrapedDoc] = []
            var failures: [String] = []
            var usageExhausted = false
            for await item in group {
                if item.usageExhausted { usageExhausted = true }
                if let doc = item.doc {
                    docs.append(doc)
                } else if let errorText = item.errorText {
                    failures.append("\(item.url): \(errorText)")
                }
            }
            return (docs, failures, usageExhausted)
        }
        // Sibling reads already launched may have completed; the call still
        // fails with the quota error instead of reporting a per-URL failure.
        if outcome.2 { throw SubscriptionEndpoint.usageExhaustedError() }
        return (outcome.0, outcome.1)
    }
    
    // MARK: - API Calls

    /// Per-backend chat-completions body. Shared by the mechanical stages
    /// (via callOpenRouter) and the chat agent rounds (which add tools).
    /// `responseFormat` is attached on openai (enforced) and openrouter
    /// (forwarded) but never on opencode (mimo ignores it — probed
    /// 2026-08-16).
    private func buildChatBody(
        backend: WebSearchBackend,
        stage: String,
        mode: ResearchMode,
        model: String,
        messages: [ORChatReq.Msg],
        reasoning: ORChatReq.Reasoning?,
        provider: ORChatReq.Provider?,
        responseFormat: ORResponseFormat?
    ) -> ORChatReq {
        let resolvedModel = self.resolvedModel(for: backend, requested: model)
        let effortString = reasoning?.effort
        let attachedFormat = backend.supportsResponseFormat ? responseFormat : nil

        let reasoningLabel: String = {
            guard let reasoning else { return "none" }
            if let effort = reasoning.effort, !effort.isEmpty { return effort }
            if let budget = reasoning.max_tokens { return "budget:\(budget)" }
            return "configured"
        }()
        let formatLabel = attachedFormat.map { "rf=\($0.json_schema.name)" } ?? "rf=none"

        switch backend {
        case .openrouter:
            let providerToUse = provider ?? .init(
                order: ProviderSettings.order,
                only: ProviderSettings.only,
                allow_fallbacks: ProviderSettings.allowFallbacks,
                sort: nil
            )
            let providerOrder = providerToUse.order?.joined(separator: ",") ?? "nil"
            let providerOnly = providerToUse.only?.joined(separator: ",") ?? "nil"
            let providerFallbacks = providerToUse.allow_fallbacks.map(String.init) ?? "nil"
            webLog("[WebOrchestrator] OpenRouter request stage=\(stage) mode=\(modeLabel(mode)) model=\(resolvedModel) reasoning=\(reasoningLabel) \(formatLabel) provider_order=\(providerOrder) provider_only=\(providerOnly) provider_allow_fallbacks=\(providerFallbacks) provider_sort=\(providerToUse.sort ?? "nil")\(providerToUse.require_parameters == true ? " require_parameters=true" : "")")
            return ORChatReq(
                model: resolvedModel,
                messages: messages,
                stream: false,
                reasoning: reasoning,
                reasoning_effort: nil,
                provider: providerToUse,
                response_format: attachedFormat
            )
        case .openai, .chatgpt:
            // (.chatgpt never reaches here: callOpenRouter routes it through
            // SubscriptionWebTransport before building a chat body.)
            // OpenAI-native shape: reasoning models take a top-level
            // reasoning_effort, and reject max_tokens and the OpenRouter
            // provider block (no web request sends a temperature).
            webLog("[WebOrchestrator] OpenAI request stage=\(stage) mode=\(modeLabel(mode)) model=\(resolvedModel) reasoning=\(reasoningLabel) \(formatLabel)")
            return ORChatReq(
                model: resolvedModel,
                messages: messages,
                stream: false,
                reasoning: nil,
                reasoning_effort: effortString,
                provider: nil,
                response_format: attachedFormat
            )
        case .opencode:
            // Same per-model effort fold as the main transport (MiMo takes
            // low/medium/high only; GLM 5.3 three tiers; Kimi K2.6/K2.7
            // edges) — the web stages only ever ask medium/high today, the
            // fold is the guarantee for any configured value.
            let openCodeEffort = OpenRouterService.normalizedOpenCodeReasoningEffort(effortString, for: resolvedModel)
            webLog("[WebOrchestrator] OpenCode request stage=\(stage) mode=\(modeLabel(mode)) model=\(resolvedModel) reasoning=\(openCodeEffort ?? reasoningLabel)")
            return ORChatReq(
                model: resolvedModel,
                messages: messages,
                stream: false,
                reasoning: nil,
                reasoning_effort: openCodeEffort,
                provider: nil
            )
        }
    }

    private func callOpenRouter(
        stage: String,
        mode: ResearchMode,
        model: String,
        messages: [ORChatReq.Msg],
        reasoning: ORChatReq.Reasoning? = nil,
        provider: ORChatReq.Provider? = nil,
        timeout: TimeInterval = 120,
        retryTimeouts: Bool = true,
        responseFormat: ORResponseFormat? = nil,
        executionID: UUID
    ) async throws -> String {
        let selection = WebSearchBackend.activeSelection
        var backend = selection.backend
        let route = WebSearchBackend.stageRoute(followsMainOpenRouter: selection.followsMainOpenRouter,
            model: model, reasoning: reasoning, provider: provider, hasResponseFormat: responseFormat != nil)
        let model = route.model, reasoning = route.reasoning, provider = route.provider
        // An operation captured on the SIWC route stays on it whatever the
        // provider is now (SIWC round 2 R5): a later switch never moves its
        // remaining stages to another (possibly paid) backend.
        backend = Self.stageBackend(backend, capture: executionStates[executionID]?.siwc)
        if backend == .chatgpt {
            return try await callSubscriptionStage(
                stage: stage, mode: mode, model: model, messages: messages,
                reasoning: reasoning, timeout: timeout, responseFormat: responseFormat,
                executionID: executionID)
        }
        if backend == .opencode {
            return try await callOpenCodeResponsesStage(
                stage: stage, mode: mode, messages: messages, reasoning: reasoning,
                timeout: timeout, responseFormat: responseFormat, executionID: executionID)
        }
        let resolvedModel = self.stageModel(for: backend, requested: model)
        var body = buildChatBody(
            backend: backend,
            stage: stage,
            mode: mode,
            model: model,
            messages: messages,
            reasoning: reasoning,
            provider: provider,
            responseFormat: responseFormat
        )
        let maxCompletionAttempts = 3
        var completionAttempt = 1
        var failedExtractorHosts: [String] = []
        // Steer the next attempt away from a failed extractor host (OpenRouter
        // follow only); returns the retry note for the log.
        func steerAfterFailure(servedBy host: String?) -> String {
            guard selection.followsMainOpenRouter, let routed = provider else { return "same route" }
            if let slug = WebSearchBackend.extractorHostSlug(servedBy: host), !failedExtractorHosts.contains(slug) {
                failedExtractorHosts.append(slug)
            }
            guard !failedExtractorHosts.isEmpty else { return "same hosts (failing host unknown)" }
            body.provider = WebSearchBackend.steeredProvider(routed, excluding: failedExtractorHosts)
            return "hosts=\(body.provider?.only?.joined(separator: ",") ?? "-") excluded=\(failedExtractorHosts.joined(separator: ","))"
        }
        // The total wall-clock deadline applies to every extractor request
        // (every callOpenRouter caller is an extractor stage) on every
        // backend since v0.2.44 (owner decision 2026-09-30; the OpenRouter
        // follow only before). One deadline per COMPLETION attempt: the
        // response-format fallback below resends within the same attempt and
        // the same deadline, so the envelope is at most 3 deadlines plus the
        // inter-attempt pauses. On a backend billed per request (OpenRouter,
        // OpenAI API key) every send is also spend-gated and written ahead,
        // and an abandoned send becomes an unknown-amount incident.
        func makeDeadline() -> ExtractorDeadline {
            ExtractorDeadline(seconds: WebSearchBackend.extractorDeadline,
                              spendStage: backend.billedPerRequest ? stage : nil,
                              backendLabel: backend.rawValue,
                              readsGenerationHeaders: backend == .openrouter,
                              hostLabel: backend == .openrouter ? nil : backend.displayName)
        }
        var deadline: ExtractorDeadline? = makeDeadline()
        while true {
            let data: Data
            // Paid-request gate and write-ahead (OpenRouter follow) live in
            // ExtractorDeadline.fetch, so they apply to EVERY actual HTTP
            // send — a new stage, chunk, page, completion retry, or a
            // transport retry inside httpDataWithRetry — each under its own
            // charge id; a send whose outcome is unknown becomes an
            // unknown-amount incident before any retry.
            do {
                data = try await httpJSONPostWithRetry(
                    url: backend.endpoint,
                    body: body,
                    headers: try requestHeaders(for: backend, url: backend.endpoint, lane: .ephemeral(executionID)),
                    timeout: timeout,
                    label: "\(backend.rawValue) \(stage)",
                    retryTimeouts: retryTimeouts,
                    fetch: deadline.map { d in { @Sendable request in try await d.fetch(request) } },
                    deadline: deadline, authorization: .model(backend)
                )
            } catch let exceeded as ExtractorDeadlineExceeded {
                // The deadline ended Briglia's wait: a failed attempt. When a
                // request was still open, closing the connection does NOT stop
                // a non-streaming OpenRouter generation or its billing, and no
                // usage arrives: its cost is UNKNOWN. Its write-ahead record
                // becomes an unknown-spend incident (keyed by its generation id
                // when known, for a later cost lookup) that the spend gate and
                // /spend see — never counted as zero, never estimated. When the
                // incident can't be saved yet, the record and a memory entry
                // keep it (an open unknown in every snapshot, retried).
                var costField = "cost=none(no request open)"
                if let chargeId = exceeded.incidentChargeId {
                    costField = "cost=unknown incident=unknown-amount:\(chargeId.uuidString.lowercased())\(exceeded.incidentSaved ? "" : " UNSAVED(kept, retried)")"
                }
                let earlier = exceeded.earlierGenerationIds.isEmpty ? "" : " earlier_gens=\(exceeded.earlierGenerationIds.joined(separator: ","))"
                if !backend.billedPerRequest { costField = "cost=none(flat plan)" }
                webLog("[WebOrchestrator] \(backend.rawValue) stage=\(stage) NO_COMPLETION attempt=\(completionAttempt)/\(maxCompletionAttempts) kind=deadline provider=\(exceeded.provider ?? "-") elapsed_s=\(String(format: "%.1f", exceeded.elapsed)) deadline_s=\(Int(exceeded.seconds.rounded())) gen=\(exceeded.generationId ?? "-") \(costField)\(earlier)")
                // Non-streamed: OpenRouter names the host only in the final
                // body. Its generation record names it (and the tokens and
                // cost) seconds later — looked up in the background, logged.
                CutRequestCostLookup.logAfterFailure(stage: stage, generationId: exceeded.generationId, after: "deadline")
                guard completionAttempt < maxCompletionAttempts else {
                    throw NSError(domain: "WebOrchestrator", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "\(backend.rawValue) returned no completion for stage '\(stage)' (model \(resolvedModel)) after \(maxCompletionAttempts) attempts: deadline from \(exceeded.provider ?? "an unnamed host") — \(exceeded.localizedDescription)"
                    ])
                }
                // The retry passes the paid-request gate at its send (fetch).
                let retryNote = steerAfterFailure(servedBy: exceeded.provider)
                webLog("[WebOrchestrator] \(backend.rawValue) stage=\(stage) retrying (attempt \(completionAttempt + 1)/\(maxCompletionAttempts)) \(retryNote)")
                try await Task.sleep(nanoseconds: UInt64(Double(completionAttempt) * 1_500_000_000))
                completionAttempt += 1
                deadline = makeDeadline()
                continue
            } catch let httpError as HTTPError where httpError.statusCode == 400 && body.response_format != nil {
                // An OpenRouter upstream provider may reject response_format.
                // The prompt already demands the same JSON and the repair pass
                // still guards the decode — drop the format and continue.
                let detail = httpError.localizedDescription.lowercased()
                guard detail.contains("response_format") || detail.contains("json_schema") else { throw httpError }
                webLog("[WebOrchestrator] \(stage) RESPONSE_FORMAT_DROPPED backend=\(backend.rawValue): \(LogText.reason(httpError))")
                body.response_format = nil
                continue
            }

            if let resp = try? JSONDecoder().decode(ORChatResp.self, from: data),
               let choice = resp.choices.first,
               let rawContent = choice.message.content,
               !rawContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let content = rawContent
                addSpend(callSpendUSD(for: backend, model: resolvedModel, usage: resp.usage), executionID: executionID)
                let finish = choice.finish_reason ?? "nil"
                let native = choice.native_finish_reason ?? "nil"
                let promptTok = resp.usage?.promptTokens.map(String.init) ?? "?"
                let completionTok = resp.usage?.completionTokens.map(String.init) ?? "?"
                let served = resp.provider ?? "-"
                webLog("[WebOrchestrator] \(backend.rawValue) response stage=\(stage) mode=\(modeLabel(mode)) chars=\(content.count) finish=\(finish) native=\(native) provider=\(served) tokens=\(promptTok)/\(completionTok)")
                // A finish_reason other than "stop" means the SERVER ended the
                // generation early (output-token cap exhausted — including
                // hidden reasoning — or provider-side cutoff): the content is a
                // truncated prefix even though the HTTP envelope is complete.
                // This is the signature behind mid-JSON truncated agent steps.
                if let finishReason = choice.finish_reason, finishReason != "stop" {
                    webLog("[WebOrchestrator] TRUNCATED_GENERATION stage=\(stage) finish=\(finishReason) native=\(native) provider=\(served) content_chars=\(content.count) completion_tokens=\(completionTok)")
                }
                return content
            }

            // HTTP 2xx without a usable completion: OpenRouter (or the upstream
            // provider) put an error object in the body, or returned an empty
            // choice. Previously this surfaced as an opaque DecodingError
            // ("The data couldn't be read because it is missing") and killed
            // the whole pipeline; these failures are typically transient
            // provider errors, so retry, and name the real cause if we give up.
            if backend == .openrouter {
                // Diagnose the attempt (host, finish reasons, token split,
                // generation id), count it in spend (the host billed it), and
                // on the extractor follow steer the retry away from the host
                // that failed instead of resending the identical request to
                // it. Same 3-attempt ceiling; the output cap stays as is.
                let failure = StageNoCompletion.classify(data)
                addSpend(callSpendUSD(for: backend, model: resolvedModel, usage: failure.usage), executionID: executionID)
                webLog("[WebOrchestrator] openrouter stage=\(stage) NO_COMPLETION attempt=\(completionAttempt)/\(maxCompletionAttempts) \(failure.logFields)")
                CutRequestCostLookup.logAfterFailure(stage: stage, generationId: failure.generationId, after: failure.kind.rawValue)
                guard completionAttempt < maxCompletionAttempts else {
                    throw NSError(domain: "WebOrchestrator", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "openrouter returned no completion for stage '\(stage)' (model \(resolvedModel)) after \(maxCompletionAttempts) attempts: \(failure.kind.rawValue) from \(failure.provider ?? "an unnamed host")\(failure.detail.map { " — \($0.prefix(300))" } ?? "")"
                    ])
                }
                let retryNote = steerAfterFailure(servedBy: failure.provider)
                webLog("[WebOrchestrator] openrouter stage=\(stage) retrying (attempt \(completionAttempt + 1)/\(maxCompletionAttempts)) \(retryNote)")
                try await Task.sleep(nanoseconds: UInt64(Double(completionAttempt) * 1_500_000_000))
                completionAttempt += 1
                deadline = makeDeadline()
                continue
            }
            let detail: String
            if let apiError = try? JSONDecoder().decode(OpenRouterErrorResponse.self, from: data) {
                detail = apiError.error.composedMessage
            } else {
                let snippet = String(data: data.prefix(300), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                detail = snippet.isEmpty ? "empty response body" : "unexpected response: \(snippet)"
            }

            guard completionAttempt < maxCompletionAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "\(backend.rawValue) returned no completion for stage '\(stage)' (model \(resolvedModel)): \(detail)"
                ])
            }
            webLog("[WebOrchestrator] \(backend.rawValue) stage=\(stage) returned no completion (attempt \(completionAttempt)/\(maxCompletionAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(completionAttempt) * 1_500_000_000))
            completionAttempt += 1
            deadline = makeDeadline()
        }
    }
    
    /// One non-agent stage (excerpt extraction, web_fetch compression) over
    /// the ChatGPT subscription: Responses, streamed, strict JSON schema as
    /// `text.format` when the stage asks for one. Spend is $0 (flat
    /// subscription allowance). Empty output retries like the chat path; a
    /// failed response or usage exhaustion throws (no API fallback). Each
    /// completion attempt has the extractor's total deadline (v0.2.44).
    private func callSubscriptionStage(
        stage: String,
        mode: ResearchMode,
        model: String,
        messages: [ORChatReq.Msg],
        reasoning: ORChatReq.Reasoning?,
        timeout: TimeInterval,
        responseFormat: ORResponseFormat?,
        executionID: UUID
    ) async throws -> String {
        let resolvedModel = self.resolvedModel(for: .chatgpt, requested: model)
        let schema = responseFormat.map { (name: $0.json_schema.name, schema: $0.json_schema.schema) }
        let body = SubscriptionWebTransport.stageBody(
            model: resolvedModel,
            messages: messages.map { (role: $0.role, text: $0.content ?? "") },
            effort: reasoning?.effort, jsonSchema: schema)
        webLog("[WebOrchestrator] chatgpt request stage=\(stage) mode=\(modeLabel(mode)) model=\(resolvedModel) api=responses reasoning=\(reasoning?.effort ?? "default") rf=\(schema?.name ?? "none")")
        let maxAttempts = 3
        var attempt = 1
        while true {
            let deadline = ExtractorDeadline(seconds: WebSearchBackend.extractorDeadline, backendLabel: WebSearchBackend.chatgpt.rawValue,
                                             readsGenerationHeaders: false, hostLabel: WebSearchBackend.chatgpt.displayName)
            var detail = "empty response body"
            do {
                let data = try await SubscriptionWebTransport.post(body: body, lane: .ephemeral(executionID), timeout: max(timeout, 120), deadline: deadline,
                                                                   operation: try capturedOperation(executionID))
                if let resp = try? JSONDecoder().decode(OAIResponsesResp.self, from: data) {
                    let text = SubscriptionWebTransport.outputText(resp)
                    webLog("[WebOrchestrator] chatgpt response stage=\(stage) mode=\(modeLabel(mode)) status=\(resp.status ?? "nil") chars=\(text.count) tokens=\(resp.usage?.input_tokens.map(String.init) ?? "?")/\(resp.usage?.output_tokens.map(String.init) ?? "?")")
                    if resp.status == "incomplete" {
                        webLog("[WebOrchestrator] TRUNCATED_GENERATION stage=\(stage) status=incomplete backend=chatgpt content_chars=\(text.count)")
                    }
                    if !text.isEmpty { return text }
                    detail = "no output text (status \(resp.status ?? "nil"))"
                }
            } catch let exceeded as ExtractorDeadlineExceeded {
                logDeadlineCut(backend: .chatgpt, stage: stage, attempt: attempt, of: maxAttempts, exceeded)
                detail = "deadline — \(exceeded.localizedDescription)"
            }
            guard attempt < maxAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "chatgpt returned no completion for stage '\(stage)' (model \(resolvedModel)): \(detail)"
                ])
            }
            webLog("[WebOrchestrator] chatgpt stage=\(stage) returned no completion (attempt \(attempt)/\(maxAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1_500_000_000))
            attempt += 1
        }
    }

    /// One extraction stage (excerpts, web_fetch compression) on OpenCode Go
    /// (v0.2.44): `opencodeExtractorModel` (GPT-6 Luna) over the Go gateway's
    /// Responses route — Luna is not served there on chat completions —
    /// non-streamed, `store:false`, the strict JSON schema as `text.format`
    /// when the stage asks for one, the stage's effort (medium) folded for
    /// Luna. The same 3 completion attempts and total deadline as the other
    /// backends; no spend (flat Go plan) and no model fallback.
    private func callOpenCodeResponsesStage(
        stage: String,
        mode: ResearchMode,
        messages: [ORChatReq.Msg],
        reasoning: ORChatReq.Reasoning?,
        timeout: TimeInterval,
        responseFormat: ORResponseFormat?,
        executionID: UUID
    ) async throws -> String {
        let model = Self.opencodeExtractorModel
        let effort = OpenCodeGo.compatibleEffort(reasoning?.effort, for: model)
        let schema = responseFormat.map { (name: $0.json_schema.name, schema: $0.json_schema.schema) }
        var body = SubscriptionWebTransport.stageBody(
            model: model, messages: messages.map { (role: $0.role, text: $0.content ?? "") },
            effort: effort, jsonSchema: schema)
        body["store"] = .bool(false)
        body["stream"] = .bool(false)
        let url = WebSearchBackend.openCodeResponsesEndpoint
        webLog("[WebOrchestrator] opencode request stage=\(stage) mode=\(modeLabel(mode)) model=\(model) api=responses reasoning=\(effort ?? "default") rf=\(schema?.name ?? "none")")
        let maxAttempts = 3
        var attempt = 1
        while true {
            let deadline = ExtractorDeadline(seconds: WebSearchBackend.extractorDeadline, backendLabel: WebSearchBackend.opencode.rawValue,
                                             readsGenerationHeaders: false, hostLabel: WebSearchBackend.opencode.displayName)
            var detail = "empty response body"
            do {
                let data = try await httpJSONPostWithRetry(
                    url: url, body: JSONValue.object(body),
                    headers: try requestHeaders(for: .opencode, url: url, lane: .ephemeral(executionID)),
                    timeout: timeout, label: "opencode \(stage)",
                    fetch: { @Sendable request in try await deadline.fetch(request) },
                    deadline: deadline, authorization: .model(.opencode))
                if let resp = try? JSONDecoder().decode(OAIResponsesResp.self, from: data) {
                    let text = SubscriptionWebTransport.outputText(resp)
                    webLog("[WebOrchestrator] opencode response stage=\(stage) mode=\(modeLabel(mode)) api=responses status=\(resp.status ?? "nil") chars=\(text.count) tokens=\(resp.usage?.input_tokens.map(String.init) ?? "?")/\(resp.usage?.output_tokens.map(String.init) ?? "?")")
                    if resp.status == "incomplete" {
                        webLog("[WebOrchestrator] TRUNCATED_GENERATION stage=\(stage) status=incomplete backend=opencode content_chars=\(text.count)")
                    }
                    if !text.isEmpty, resp.status == "completed" || resp.status == "incomplete" { return text }
                    detail = "no output text (status \(resp.status ?? "nil"))"
                } else {
                    let snippet = String(data: data.prefix(300), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    detail = snippet.isEmpty ? "empty response body" : "unexpected response: \(snippet)"
                }
            } catch let exceeded as ExtractorDeadlineExceeded {
                logDeadlineCut(backend: .opencode, stage: stage, attempt: attempt, of: maxAttempts, exceeded)
                detail = "deadline — \(exceeded.localizedDescription)"
            }
            guard attempt < maxAttempts else {
                throw NSError(domain: "WebOrchestrator", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "opencode returned no completion for stage '\(stage)' (model \(model)) after \(maxAttempts) attempts: \(detail)"
                ])
            }
            webLog("[WebOrchestrator] opencode stage=\(stage) returned no completion (attempt \(attempt)/\(maxAttempts)): \(LogText.reason(detail)). Retrying...")
            try await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1_500_000_000))
            attempt += 1
        }
    }

    /// The uniform deadline line for the flat-plan backends (same fields as
    /// the chat path's `kind=deadline` line; no per-request charge).
    private func logDeadlineCut(backend: WebSearchBackend, stage: String, attempt: Int, of maxAttempts: Int, _ exceeded: ExtractorDeadlineExceeded) {
        webLog("[WebOrchestrator] \(backend.rawValue) stage=\(stage) NO_COMPLETION attempt=\(attempt)/\(maxAttempts) kind=deadline provider=\(exceeded.provider ?? "-") elapsed_s=\(String(format: "%.1f", exceeded.elapsed)) deadline_s=\(Int(exceeded.seconds.rounded())) gen=- cost=none(flat plan)")
    }

    /// gpt-5.6-luna pricing (verified 2026-08-03 — DOUBLED from the Aug 1
    /// rates): $0.20/M input, $1.20/M output (hidden reasoning bills as
    /// output, so completion_tokens already includes it). Requests whose
    /// input exceeds 272K tokens bill the FULL request at 2x input/1.5x
    /// output — our 800K-char extraction chunks cross that line, so the
    /// estimator must model it. Cached input is cheaper in reality but is
    /// billed here at the full input rate — erring high is the safe
    /// direction for a spend limit. A non-Luna override configured for the
    /// OpenAI backend is also estimated at these rates.
    /// gpt-6-luna (2026-09-23): $0.10/M input, $0.50/M output, same >272K
    /// surcharge (2x input / 1.5x output; OpenRouter's pricing overrides for
    /// the OpenAI endpoint, checked 2026-09-23).
    static func openAIRates(forModel model: String) -> (input: Double, output: Double) {
        let id = model.hasPrefix("openai/") ? String(model.dropFirst("openai/".count)) : model
        if id == "gpt-6-luna" || id.hasPrefix("gpt-6-luna-20") { return (0.10, 0.50) }
        return (0.20, 1.20)
    }
    static let openAILargeRequestInputTokens = 272_000
    static let openAILargeRequestInputMultiplier = 2.0
    static let openAILargeRequestOutputMultiplier = 1.5

    /// OpenRouter reports each call's cost directly. The OpenAI API returns
    /// only token counts, so estimate from published rates — otherwise paid
    /// OpenAI-direct searches would register as $0 and bypass the per-turn/
    /// daily/monthly tool spend limits. OpenCode Go is a flat subscription,
    /// so $0 there is accurate.
    private func callSpendUSD(for backend: WebSearchBackend, model: String, usage: OpenRouterUsage?) -> Double? {
        switch backend {
        case .openrouter:
            let directCost = usage?.cost?.value
            let upstreamInferenceCost = usage?.costDetails?.upstreamInferenceCost?.value
            return [directCost, upstreamInferenceCost]
                .compactMap { $0 }
                .filter { $0.isFinite && $0 >= 0 }
                .max()
        case .openai:
            guard let usage else { return nil }
            return estimatedOpenAISpendUSD(
                model: model,
                promptTokens: usage.promptTokens,
                completionTokens: usage.completionTokens)
        case .opencode, .chatgpt:
            // Flat subscriptions: no per-request dollars.
            return nil
        }
    }

    /// Shared by chat completions (usage.prompt/completion_tokens) and the
    /// Responses API (usage.input/output_tokens).
    nonisolated func estimatedOpenAISpendUSD(model: String, promptTokens: Int?, completionTokens: Int?) -> Double? {
        let prompt = Double(promptTokens ?? 0)
        let completion = Double(completionTokens ?? 0)
        let isLarge = Int(prompt) > Self.openAILargeRequestInputTokens
        let rates = Self.openAIRates(forModel: model)
        let inputRate = rates.input
            * (isLarge ? Self.openAILargeRequestInputMultiplier : 1)
        let outputRate = rates.output
            * (isLarge ? Self.openAILargeRequestOutputMultiplier : 1)
        let estimate = (prompt * inputRate + completion * outputRate) / 1_000_000
        return estimate > 0 ? estimate : nil
    }

    static let noSearchServiceMessage = "No search service is configured. Add a Serper.dev key in briglia menu, or turn free search back on (/freesearch on)."

    /// Parallel keyless search for one query (A.4), mapped to Serper's
    /// `organic[]` shape so every later step is shared.
    private func parallelSearch(_ q: String) async throws -> SerperSearchResp {
        let hits: [ParallelSearchHit]
        do {
            let sessionID = try ParallelSessionStore.idForSearch()
            hits = try await ParallelSearchClient.shared.search(query: q, sessionID: sessionID, depth: perQueryDepth)
        } catch is CancellationError {
            throw CancellationError()
        } catch ParallelSearchError.busy {
            // The breaker is open: the failures that opened it were recorded.
            throw ParallelSearchError.busy
        } catch {
            // A failure that ends a search its caller already cancelled is
            // not charged to health.
            if Task.isCancelled { throw CancellationError() }
            await ToolServiceHealth.shared.recordFailure(.webSearchFree, error: error.localizedDescription, transientOnly: true)
            throw error
        }
        await ToolServiceHealth.shared.recordSuccess(.webSearchFree)
        if hits.isEmpty {
            webLog("[WebPipeline] parallel EMPTY (0 results) query=\(LogText.size(q))")
        } else {
            webLog("[WebPipeline] parallel ok results=\(hits.count) query=\(LogText.size(q))")
        }
        return SerperSearchResp(
            organic: hits.map { SerperSearchResp.Organic(title: $0.title, link: $0.link, snippet: $0.snippet, date: $0.date) },
            peopleAlsoAsk: nil, topStories: nil, answerBox: nil, knowledgeGraph: nil)
    }

    private func serperSearch(_ q: String, apiKey serperApiKey: String) async throws -> SerperSearchResp {
        let req = SerperSearchReq(q: q, num: perQueryDepth)
        let data: Data
        do {
            data = try await httpJSONPostWithRetry(url: Endpoints.serperSearchURL, body: req, headers: ["X-API-KEY": serperApiKey],
                                                   timeout: 60, label: "serper search", authorization: .serper)
        } catch {
            await ToolServiceHealth.shared.recordFailure(.webSearch, error: error.localizedDescription)
            throw error
        }
        await ToolServiceHealth.shared.recordSuccess(.webSearch)
        do {
            let resp = try JSONDecoder().decode(SerperSearchResp.self, from: data)
            let organicCount = resp.organic?.count ?? 0
            if organicCount == 0 {
                // Not retried: some queries genuinely have zero results — but
                // a burst of empties across varied queries in the log is the
                // signature of quota exhaustion, so leave the trail.
                let extras = "answerBox=\(resp.answerBox != nil) knowledgeGraph=\(resp.knowledgeGraph != nil) topStories=\(resp.topStories?.count ?? 0)"
                webLog("[WebPipeline] serper EMPTY (0 organic) query=\(LogText.size(q)) \(extras)")
            } else {
                webLog("[WebPipeline] serper ok organic=\(organicCount) query=\(LogText.size(q))")
            }
            return resp
        } catch {
            let snippet = String(data: data.prefix(200), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "WebOrchestrator", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Serper returned an unexpected response: \(snippet.isEmpty ? "empty body" : snippet)"
            ])
        }
    }
    
    func fetchWithJinaReader(originalURL: String, includeImageCaptions: Bool = false) async throws -> (title: String?, content: String) {
        let target = (originalURL.hasPrefix("http://") || originalURL.hasPrefix("https://")) ? originalURL : "https://\(originalURL)"
        guard let proxyURL = URL(string: Endpoints.jinaReaderBaseURL + target) else { throw URLError(.badURL) }
        // Key, headers and "is this request keyless" are fixed together,
        // before any pacing wait (KEYLESS_WEB plan A.6).
        let jinaApiKey = ProviderAccounts.enabled
            ? (try ProviderAccounts.serviceSnapshot()[KeychainHelper.jinaApiKeyKey] ?? "") : webConfig.current.jinaKey
        let keyless = jinaApiKey.isEmpty
        var req = URLRequest(url: proxyURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 120
        if !keyless {
            req.setValue("Bearer \(jinaApiKey)", forHTTPHeaderField: "Authorization")
        }
        // Enable image captioning for vision model context. Keyless Jina
        // refuses this header (HTTP 401), so it is sent only with a key:
        // keyless pages have no generated image alt text.
        if includeImageCaptions && !keyless {
            req.setValue("true", forHTTPHeaderField: "x-with-generated-alt")
        }
        let data: Data
        do {
            if keyless {
                // Every attempt, retries included, takes a pacing slot.
                let pacer = JinaKeylessPacer.shared
                data = try await httpDataWithRetry(request: req, label: "jina reader (no key)", maxAttempts: 3, fetch: { request in
                    try await pacer.acquire()
                    try WebAuthorization.jina.validate(request)
                    return try await KeyedHTTP.serviceData(for: request)
                })
            } else {
                data = try await httpDataWithRetry(request: req, label: "jina reader", maxAttempts: 3, authorization: .jina)
            }
        } catch {
            if keyless {
                if error is CancellationError { throw error }
                if let blocked = JinaKeylessDomainBlocked.classify(error) {
                    // Jina's shared anonymous block: a per-page message,
                    // neither a health failure nor a success.
                    webLog("[WebPipeline] jina keyless domain block site=\(LogText.site(target))")
                    throw blocked
                }
                if error is JinaKeylessRateLimited { throw error }
                await ToolServiceHealth.shared.recordFailure(.webFetchFree, error: error.localizedDescription, transientOnly: true)
            } else {
                await ToolServiceHealth.shared.recordFailure(.webFetch, error: error.localizedDescription)
            }
            throw error
        }
        await ToolServiceHealth.shared.recordSuccess(keyless ? .webFetchFree : .webFetch)
        let text = String(data: data, encoding: .utf8) ?? ""
        let contentLength = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        if contentLength < 200 {
            // Not retried: a page can genuinely be empty — but the length and
            // URL in the log distinguish paywalls/bot-blocks from real content.
            webLog("[WebPipeline] jina THIN content (\(contentLength) chars) site=\(LogText.site(target))")
        } else {
            webLog("[WebPipeline] jina ok chars=\(text.count) site=\(LogText.site(target))")
        }
        let lines = text.split(separator: "\n", maxSplits: 20, omittingEmptySubsequences: true)
        var title: String? = nil
        for line in lines.prefix(8) {
            if line.hasPrefix("# ") { title = String(line.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines); break }
        }
        return (title, text)
    }
    
    // MARK: - Public URL Reading (for web_fetch tool)

    /// Fetch URL content via Jina Reader, then compress against a user prompt:
    /// mandatory prompt, post-compression cap (~30 KB), two-tier 15-minute LRU
    /// cache (url->markdown, (url,prompt)->excerpt). Pages up to ~100 KB are
    /// compressed in one call; larger pages are chunked with overlap and judged
    /// in parallel, so the tail of a long page is read rather than cut.
    func readUrlContent(url: String, prompt: String, sectionOffset: Int = 0) async throws -> JinaReaderResult {
        try await readUrlContentWithMetadata(url: url, prompt: prompt, sectionOffset: sectionOffset, refresh: false).result
    }

    /// `readUrlContent` plus the cache/source-time metadata of the Web
    /// switch (WEB_SUBAGENT_PLAN §4.2, O12): `fetchedAt` is when the reader
    /// obtained the source bytes (the ORIGINAL time on a cache hit),
    /// `servedFromCache` whether either cache tier answered. `refresh`
    /// evicts both tiers for the URL first and makes a new reader request.
    func readUrlContentWithMetadata(url: String, prompt: String, sectionOffset: Int = 0, refresh: Bool = false)
        async throws -> (result: JinaReaderResult, fetchedAt: Date, servedFromCache: Bool)
    {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            throw NSError(domain: "WebOrchestrator", code: 1, userInfo: [NSLocalizedDescriptionKey: "web_fetch requires a non-empty prompt describing what to extract from the page."])
        }
        let sectionOffset = max(0, sectionOffset)
        // One execution (= one affinity lane) for the whole fetch: the
        // one-shot compression, every parallel chunk and the merge pass
        // share it (Codex round 1). Its state (and the ChatGPT route captured
        // at its start, SIWC round 2 R5) lives until the fetch returns.
        let executionID = UUID()
        executionStates[executionID] = ExecutionState()
        defer { executionStates.removeValue(forKey: executionID) }

        let normalizedURL = normalize(url)

        if refresh {
            markdownCache.removeValue(forKey: normalizedURL)
            for key in excerptCache.keys where key.hasPrefix(normalizedURL + "|") {
                excerptCache.removeValue(forKey: key)
            }
            webLog("[WebOrchestrator] web_fetch refresh: caches evicted site=\(LogText.site(normalizedURL))")
        }

        // Tier 2 cache: exact (url, offset, prompt) hit.
        prunedExcerptCache()
        let excerptKey = "\(normalizedURL)|s\(sectionOffset)|\(trimmedPrompt)"
        if let hit = excerptCache[excerptKey], Date().timeIntervalSince(hit.cachedAt) < webFetchCacheTTL {
            webLog("[WebOrchestrator] web_fetch excerpt cache hit site=\(LogText.site(normalizedURL))")
            return (hit.payload, hit.fetchedAt, true)
        }

        // Tier 1 cache: url -> raw Jina markdown (reused across different prompts).
        prunedMarkdownCache()
        let rawTitle: String?
        let rawMarkdown: String
        let fetchedAt: Date
        var servedFromCache = false
        if let md = markdownCache[normalizedURL], Date().timeIntervalSince(md.cachedAt) < webFetchCacheTTL {
            rawTitle = md.title
            rawMarkdown = md.markdown
            fetchedAt = md.fetchedAt
            servedFromCache = true
            webLog("[WebOrchestrator] web_fetch markdown cache hit site=\(LogText.site(normalizedURL))")
        } else {
            fetchedAt = HarnessClock.now()
            let (title, content) = try await fetchWithJinaReader(originalURL: url, includeImageCaptions: true)
            rawTitle = title
            rawMarkdown = content
            markdownCache[normalizedURL] = CachedMarkdown(title: title, markdown: content, cachedAt: Date(), fetchedAt: fetchedAt)
        }

        // Page-order lists (first 50 links / 20 images), parsed by
        // WebPageLinks (titles not glued onto URLs).
        let (links, images) = WebPageLinks.pageOrder(rawMarkdown)

        // Pages within the single-call budget keep the original one-shot path.
        // Larger pages are chunked and fanned out so the tail of the page is
        // judged for relevance, not amputated.
        let preCap = 100_000
        let postCap = 30_000
        let finalContent: String
        if rawMarkdown.utf8.count <= preCap {
            var excerpt: String
            do {
                excerpt = try await compressPageForPrompt(
                    pageURL: url,
                    pageTitle: rawTitle,
                    markdown: rawMarkdown,
                    prompt: trimmedPrompt,
                    executionID: executionID
                )
            } catch where Self.isUsageExhausted(error) {
                throw error
            } catch {
                webLog("[WebOrchestrator] web_fetch compression failed, returning truncated raw markdown: \(LogText.reason(error))")
                // Fall back to truncated raw markdown so the agent still gets something.
                excerpt = String(rawMarkdown.prefix(postCap))
            }
            if excerpt.count > postCap {
                let endIdx = excerpt.index(excerpt.startIndex, offsetBy: postCap)
                excerpt = String(excerpt[..<endIdx]) + "\n\n[...truncated; response exceeded 30KB...]"
            }
            finalContent = excerpt
        } else {
            finalContent = try await compressLargePageForPrompt(
                pageURL: url,
                pageTitle: rawTitle,
                markdown: rawMarkdown,
                prompt: trimmedPrompt,
                sectionOffset: sectionOffset,
                postCap: postCap,
                executionID: executionID
            )
        }

        let result = JinaReaderResult(
            url: url,
            title: rawTitle,
            content: finalContent,
            links: links,
            images: images
        )

        excerptCache[excerptKey] = CachedExcerpt(payload: result, cachedAt: Date(), fetchedAt: fetchedAt)
        return (result, fetchedAt, servedFromCache)
    }

    /// Small-model compression of a page's markdown against the user's prompt.
    /// Mirrors Claude Code's WebFetch small-model stage.
    func compressPageForPrompt(
        pageURL: String,
        pageTitle: String?,
        markdown: String,
        prompt: String,
        section: (index: Int, total: Int)? = nil,
        executionID: UUID
    ) async throws -> String {
        // Entry point when called alone: own the run state (SIWC round 2 R5).
        let ownsState = executionStates[executionID] == nil
        if ownsState { executionStates[executionID] = ExecutionState() }
        defer { if ownsState { executionStates.removeValue(forKey: executionID) } }
        let titleLine = pageTitle.map { "Page title: \($0)\n" } ?? ""
        var systemMsg = """
        You extract information from a web page to answer the user's specific prompt.

        Rules:
        - Use ONLY the page content below; do not invent facts.
        - Quote verbatim when the user asks for exact text, code, commands, or steps.
        - Preserve code blocks, command examples, tables, and numeric values exactly.
        - Organise the output with short headings or bullets when helpful.
        - If the page does not answer the prompt, say so plainly and mention the closest related content (1–2 sentences).
        - Keep the response under ~25,000 characters. Prefer density over prose.
        - Do not add conversational preambles ("Sure", "Here's what I found"). Start with the answer.
        """
        if let section {
            systemMsg += """


            Note: the content below is section \(section.index) of \(section.total) of a larger page, split for processing. Other sections are handled separately — extract only from this one. If this section contains NOTHING relevant to the user prompt, respond with exactly \(webFetchNoContentSentinel) and nothing else.
            """
        }
        let userMsg = """
        URL: \(pageURL)
        \(titleLine)User prompt: \(prompt)

        --- PAGE CONTENT (markdown) ---
        \(markdown)
        --- END PAGE CONTENT ---

        Extract the information relevant to the user prompt, following the rules above.
        """
        let messages = [
            ORChatReq.Msg(role: "system", content: systemMsg),
            ORChatReq.Msg(role: "user", content: userMsg)
        ]
        return try await callOpenRouter(
            stage: section.map { "web_fetch_compression.chunk\($0.index)" } ?? "web_fetch_compression",
            mode: .webSearch,
            model: ORModel.webFetchCompression,
            messages: messages,
            reasoning: makeReasoning(.medium),
            // Never nil here: callOpenRouter's nil-fallback pins to
            // Groq/Vertex, which don't host Luna.
            provider: providerPreferences(forModel: ORModel.webFetchCompression),
            executionID: executionID
        )
    }

    /// Chunked compression for pages beyond the single-call budget. Splits the
    /// full markdown with overlap, compresses every chunk in parallel against
    /// the same prompt, drops chunks that report nothing relevant, and stitches
    /// the rest in page order. Falls back to truncated raw markdown only when
    /// every chunk fails. The returned text always ends with a coverage line so
    /// the caller knows whether the whole page was judged.
    func compressLargePageForPrompt(
        pageURL: String,
        pageTitle: String?,
        markdown: String,
        prompt: String,
        sectionOffset: Int,
        postCap: Int,
        executionID: UUID
    ) async throws -> String {
        // Entry point when called alone: own the run state (SIWC round 2 R5).
        let ownsState = executionStates[executionID] == nil
        if ownsState { executionStates[executionID] = ExecutionState() }
        defer { if ownsState { executionStates.removeValue(forKey: executionID) } }
        let totalChars = markdown.count
        let step = webFetchChunkChars - chunkOverlapChars
        let totalChunks = totalChars <= webFetchChunkChars
            ? 1
            : 1 + Int(ceil(Double(totalChars - webFetchChunkChars) / Double(step)))

        if sectionOffset >= totalChunks {
            return "[section_offset \(sectionOffset) is past the end of this page: it has \(totalChunks) section(s) (\(totalChars) chars). Valid offsets are 0–\(totalChunks - 1).]"
        }

        var chunks: [String] = []
        for i in sectionOffset..<min(sectionOffset + webFetchMaxChunks, totalChunks) {
            let startOffset = i * step
            let endOffset = min(startOffset + webFetchChunkChars, totalChars)
            let sIdx = markdown.index(markdown.startIndex, offsetBy: startOffset)
            let eIdx = markdown.index(markdown.startIndex, offsetBy: endOffset)
            chunks.append(String(markdown[sIdx..<eIdx]))
        }
        let lastSection = sectionOffset + chunks.count
        let coveredEnd = min(totalChars, (lastSection - 1) * step + webFetchChunkChars)

        struct ChunkOutcome {
            let index: Int
            let text: String?   // nil = extraction failed
            var usageExhausted = false
        }

        var outcomes: [ChunkOutcome] = []
        await withTaskGroup(of: ChunkOutcome.self) { group in
            for (i, chunk) in chunks.enumerated() {
                let absoluteSection = sectionOffset + i + 1
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let out = try await self.compressPageForPrompt(
                            pageURL: pageURL,
                            pageTitle: pageTitle,
                            markdown: chunk,
                            prompt: prompt,
                            section: (index: absoluteSection, total: totalChunks),
                            executionID: executionID
                        )
                        return ChunkOutcome(index: i, text: out)
                    } catch {
                        webLog("[WebOrchestrator] web_fetch chunk \(absoluteSection)/\(totalChunks) failed: \(LogText.reason(error))")
                        return ChunkOutcome(index: i, text: nil, usageExhausted: Self.isUsageExhausted(error))
                    }
                }
            }
            for await outcome in group { outcomes.append(outcome) }
        }
        try Task.checkCancellation()
        // Sections already in flight when the quota hit are done; the read
        // itself fails with the quota error rather than a raw-page fallback.
        if outcomes.contains(where: \.usageExhausted) {
            throw SubscriptionEndpoint.usageExhaustedError()
        }
        outcomes.sort { $0.index < $1.index }

        let failedCount = outcomes.filter { $0.text == nil }.count
        let relevant: [(index: Int, text: String)] = outcomes.compactMap { outcome in
            guard let text = outcome.text else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.uppercased().hasPrefix(webFetchNoContentSentinel) else { return nil }
            return (outcome.index, trimmed)
        }

        // Every chunk failed: keep the same failure shape as the one-shot path,
        // returning raw markdown from the start of the requested window.
        if failedCount == chunks.count {
            let windowStart = markdown.index(markdown.startIndex, offsetBy: sectionOffset * step)
            return String(markdown[windowStart...].prefix(postCap)) + "\n\n[...compression failed for all sections; raw markdown of the requested window truncated at 30KB...]"
        }

        var stitched: String
        if relevant.isEmpty {
            stitched = sectionOffset == 0
                ? "No content relevant to the prompt was found in the judged sections of this page."
                : "No content relevant to the prompt was found in sections \(sectionOffset + 1)–\(lastSection) of this page."
        } else if relevant.count == 1 {
            stitched = relevant[0].text
        } else {
            stitched = relevant
                .map { "— page section \(sectionOffset + $0.index + 1) of \(totalChunks) —\n\($0.text)" }
                .joined(separator: "\n\n")
        }

        // Adaptive merge: only when several dense sections overflow the output
        // cap does a second compression pass fire.
        if stitched.count > postCap {
            do {
                stitched = try await compressPageForPrompt(
                    pageURL: pageURL,
                    pageTitle: pageTitle,
                    markdown: stitched,
                    prompt: prompt,
                    executionID: executionID
                )
            } catch where Self.isUsageExhausted(error) {
                throw error
            } catch {
                webLog("[WebOrchestrator] web_fetch merge pass failed, hard-truncating stitched result: \(LogText.reason(error))")
            }
            if stitched.count > postCap {
                let endIdx = stitched.index(stitched.startIndex, offsetBy: postCap)
                stitched = String(stitched[..<endIdx]) + "\n\n[...truncated; merged sections exceeded 30KB...]"
            }
        }

        var coverage = "[Coverage: page is \(totalChars) chars in \(totalChunks) section(s); judged section(s) \(sectionOffset + 1)–\(lastSection)"
        if sectionOffset == 0 && lastSection == totalChunks {
            coverage += " — the full page"
        }
        if failedCount > 0 {
            coverage += "; \(failedCount) section(s) failed extraction and were skipped"
        }
        if lastSection < totalChunks {
            let pctEnd = Int((Double(coveredEnd) / Double(totalChars)) * 100)
            coverage += ". Sections \(lastSection + 1)–\(totalChunks) (beyond the \(pctEnd)% mark) were NOT read — to judge them, call web_fetch again with the same url and prompt plus section_offset: \(lastSection)"
            let remainderStart = markdown.index(markdown.startIndex, offsetBy: coveredEnd)
            let headings = extractMarkdownHeadings(from: markdown[remainderStart...], limit: 8)
            if !headings.isEmpty {
                coverage += ". Unread portion contains headings: " + headings.map { "'\($0)'" }.joined(separator: ", ")
            }
        }
        coverage += "]"

        return stitched + "\n\n" + coverage
    }

    /// Cheap heading scan of an unread page remainder so the caller can decide
    /// whether paginating further is worth it. No LLM involved.
    private func extractMarkdownHeadings(from text: Substring, limit: Int) -> [String] {
        var out: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else { continue }
            let stripped = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty else { continue }
            out.append(String(stripped.prefix(80)))
            if out.count >= limit { break }
        }
        return out
    }
    
    
    private func scrapeAndExtract(
        url: String,
        focus: String,
        atStep: Int,
        mode: ResearchMode,
        executionID: UUID
    ) async throws -> ScrapedDoc {
        let (maybeTitle, rawContent) = try await fetchWithJinaReader(originalURL: url, includeImageCaptions: true)
        let host = URL(string: url)?.host?.lowercased() ?? ""

        if rawContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ScrapedDoc(url: url, source: host, title: maybeTitle, excerpts: [], links: [], images: [], retrievedAtStep: atStep)
        }

        // Small page: no model call. The raw text, links included, goes to
        // the researcher as is.
        if rawContent.count <= excerptThreshold {
            return ScrapedDoc(url: url, source: host, title: maybeTitle, excerpts: [rawContent], links: [], images: [], retrievedAtStep: atStep)
        }

        // One request per chunk: the model selects numbered blocks and
        // links/images (page-wide numbers, so chunks agree); Briglia copies
        // the blocks verbatim from the original markdown.
        let page = WebPageLinks.annotate(rawContent, pageURL: url)
        let chunks = page.text.count <= chunkSizeChars
            ? [page.text]
            : makeChunks(for: page.text, chunk: chunkSizeChars, maxChunks: maxChunksForExtraction, overlap: chunkOverlapChars)
        var blockPicks: [BlockPick] = [], linkPicks: [PagePick] = [], imagePicks: [PagePick] = []
        var malformed = 0
        for chunk in chunks {
            do {
                let out = try await extractExcerpts(page: chunk, focus: focus, mode: mode, executionID: executionID)
                blockPicks.append(contentsOf: out.blocks)
                linkPicks.append(contentsOf: out.links)
                imagePicks.append(contentsOf: out.images)
                malformed += out.malformed
            } catch is CancellationError { throw CancellationError() }
            catch where Self.isUsageExhausted(error) {
                // Stop issuing sequential requests against a known-exhausted
                // subscription; the quota error reaches the tool boundary.
                throw error
            }
            catch where chunks.count == 1 { throw error }
            catch { /* continue with the other chunks */ }
        }
        let resolved = Self.resolvePicks(page: page, blocks: blockPicks, links: linkPicks, images: imagePicks)
        if resolved.dropped + malformed > 0 {
            webLog("[WebOrchestrator] extract.excerpts picks: dropped \(resolved.dropped + malformed) (out of range or malformed; page has \(page.blocks.count) blocks, \(page.links.count) links, \(page.images.count) images)")
        }
        return ScrapedDoc(
            url: url,
            source: host,
            title: maybeTitle,
            excerpts: resolved.excerpts,
            links: resolved.links,
            images: resolved.images,
            retrievedAtStep: atStep
        )
    }

    /// Block picks to verbatim excerpts (union over chunks; adjacent or
    /// overlapping ranges merge; a range reaching past the last block is
    /// dropped whole), link/image picks to exact URLs (out of range dropped,
    /// duplicates once, pick order, no cap); a link or image whose whole
    /// markup is inside the returned excerpts is not repeated in the lists.
    static func resolvePicks(page: WebPageLinks.Annotated, blocks: [BlockPick], links: [PagePick], images: [PagePick])
        -> (excerpts: [String], links: [ExtractedLink], images: [ExtractedImage], dropped: Int)
    {
        var selected = Set<Int>(), dropped = 0
        for pick in blocks {
            guard pick.first >= 1, pick.last <= page.blocks.count else { dropped += 1; continue }
            selected.formUnion(pick.first...pick.last)
        }
        let l = WebPageLinks.map(links, in: page.links)
        let i = WebPageLinks.map(images, in: page.images)
        let keptLinks = zip(l.items, l.numbers).filter { !page.covered(page.linkSpans[$0.1 - 1], by: selected) }.map(\.0)
        let keptImages = zip(i.items, i.numbers).filter { !page.covered(page.imageSpans[$0.1 - 1], by: selected) }.map(\.0)
        return (page.excerpts(for: selected), keptLinks, keptImages, dropped + l.dropped + i.dropped)
    }

    /// Instructions of the one-pass extraction stage. The model selects by
    /// number and never retypes text (output tokens are the slow part).
    static let excerptSystemPrompt = """
    Select the parts of the provided TEXT that are relevant to the given FOCUS, by number. Never copy text and never write URLs.
    TEXT is split into numbered blocks; each block starts with a marker such as ⟨P12⟩. Inside the blocks every link is marked [text]⟨L7⟩ and every image ![caption]⟨I3⟩. All numbers are page-wide.
    - "blocks": every content block that answers or supports the FOCUS, as single blocks ("P12") or ranges ("P12-P15"). Select all of them, not only the best one; skip navigation and boilerplate.
    - "links": the numbers of pertinent links that are not inside your selected blocks. Any link can be pertinent, including menu or footer links (for example contact, returns, dealers, documentation).
    - "images": the numbers of pertinent images that are not inside your selected blocks.
    OUTPUT STRICT JSON ONLY: { "blocks": ["P12-P15", "P40"], "links": [7, 31], "images": [3] }
    """

    private func extractExcerpts(
        page: String,
        focus: String,
        mode: ResearchMode,
        executionID: UUID
    ) async throws -> BlockPicksOut {
        let msgs: [ORChatReq.Msg] = [
            .init(role: "system", content: Self.excerptSystemPrompt),
            .init(role: "user", content: "FOCUS:\n\(focus)\n\nTEXT:\n\(page.prefix(chunkSizeChars))")
        ]
        let raw = try await callOpenRouter(
            stage: "extract.excerpts",
            mode: mode,
            model: excerptModel(for: mode),
            messages: msgs,
            reasoning: excerptReasoning(for: mode),
            provider: providerPreferences(forModel: excerptModel(for: mode)),
            responseFormat: WebExtractionSchemas.excerpts,
            executionID: executionID
        )
        if let d = extractFirstJSONObjectData(from: raw),
           let out = try? JSONDecoder().decode(BlockPicksOut.self, from: d) {
            return out
        }
        if let repair = repairFirstJSONObjectData(from: raw),
           let out = try? JSONDecoder().decode(BlockPicksOut.self, from: repair.data) {
            webLog("[WebOrchestrator] extract.excerpts REPAIRED_JSON \(repair.note) chars=\(raw.count)")
            return out
        }
        webLog("[WebOrchestrator] extract.excerpts INVALID_JSON chars=\(raw.count)")
        return BlockPicksOut(blocks: [])
    }
    
    private func configuredMainModel() -> String {
        // Dedicated web-search / deep-research model, configurable in Settings →
        // "Ricerca sul web". Falls back to the default when the field is empty.
        let configured = (KeychainHelper.load(key: KeychainHelper.openRouterWebSearchModelKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? ORModel.defaultMainModel : configured
    }

    private func configuredReasoning() -> ORChatReq.Reasoning? {
        let configuredEffort = parseReasoningEffort(
            KeychainHelper.load(key: KeychainHelper.openRouterReasoningEffortKey)
        )
        return makeReasoning(configuredEffort)
    }

    /// mimo-v2.6-flash (v0.2.32; was mimo-v2.5 from 2026-08-01, retired by
    /// the owner on 2026-09-21): chosen for its very high usage limits on
    /// OpenCode Go and 1M context. 2.5 probed 2026-08-01: swallows 312k-token
    /// inputs (so the 800K-char chunks fit), accurate on extraction, ~5-10x
    /// slower than Luna. 2.6 Flash probed 2026-09-21 on this request shape
    /// (temperature 0.1 then — none since 2026-09-29, probed not worse —
    /// reasoning_effort medium/high, a ~250k-token
    /// extraction input; max_tokens 32000 then, no cap since 2026-09-29):
    /// see the v0.2.32 notes.
    /// MiMo accepts reasoning_effort low/medium/high only (400 on the rest),
    /// hence the fold in `buildChatBody`.
    private static let opencodeModel = "mimo-v2.6-flash"
    /// The same pin, for `WebSearchBackend.researchModel`. Since v0.2.44 it
    /// only serves the orchestrator's own agent rounds when no main-agent
    /// service drives them (test harnesses; product research runs on the
    /// main model since 2026-09-25) — no product path sends it.
    static var opencodeResearchModel: String { opencodeModel }

    /// Page extraction and web_fetch compression on OpenCode Go (owner
    /// decision 2026-09-30): GPT-6 Luna at the stage's effort (medium), over
    /// Responses — the Go gateway serves Luna on /responses only. Measured
    /// 2026-09-30 on 16 pages ×3: 6.0 s a page median against 11.7 s for
    /// mimo-v2.6-flash, same facts (84/84) and footer links (6/6), no
    /// errors, ~30% less text to the researcher. No MiMo fallback.
    static let opencodeExtractorModel = "gpt-6-luna"

    private func resolvedModel(for backend: WebSearchBackend, requested: String) -> String {
        WebSearchBackend.researchModel(for: backend, requested: requested).model
    }

    /// The model an extraction stage (excerpts, web_fetch compression)
    /// sends on `backend`: the research resolver, except OpenCode Go, whose
    /// stages run on `opencodeExtractorModel`.
    private func stageModel(for backend: WebSearchBackend, requested: String) -> String {
        backend == .opencode ? Self.opencodeExtractorModel : resolvedModel(for: backend, requested: requested)
    }

    private func apiKey(for backend: WebSearchBackend) -> String {
        // The instance's OpenRouter key wins for that backend (it can carry
        // the BRIGLIA_TEST_OPENROUTER_KEY env override); everything else comes
        // from stored settings via the shared resolver.
        // An empty instance key (never configured in this process) falls back
        // to the stored key: the OpenRouter follow can hold before a reload.
        if backend == .openrouter, !ProviderAccounts.enabled, !openRouterApiKey.isEmpty { return openRouterApiKey }
        return WebSearchBackend.storedKey(for: backend)
    }

    /// Model-request headers for `url`: the backend's credential plus the
    /// affinity decorator's output (User-Agent always; the OpenCode session
    /// header when the URL is OpenCode's — required, so a failed affinity
    /// load throws; OpenRouter's optional session header). One
    /// `.ephemeral(executionID)` lane per web run (plan §7.1 site 8).
    func requestHeaders(for backend: WebSearchBackend, url: URL, lane: AffinityLane) throws -> [String: String] {
        // The subscription never takes a bearer from here: its credential is
        // read per request by SubscriptionWebTransport.
        guard backend != .chatgpt else {
            throw NSError(domain: "WebOrchestrator", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "internal: chatgpt web requests go through SubscriptionWebTransport"])
        }
        let key = apiKey(for: backend)
        if ProviderAccounts.enabled, key.isEmpty { throw ProviderAccounts.Failure() }
        var headers = ["Authorization": "Bearer \(key)"]
        for (name, value) in try SessionAffinity.headers(url: url, apiKey: key, lane: lane) {
            headers[name] = value
        }
        return headers
    }

    private func providerPreferences(forModel model: String) -> ORChatReq.Provider {
        // gpt-oss models: restrict to Groq/Vertex (where they're hosted)
        if model.contains("gpt-oss") {
            return .init(
                order: ProviderSettings.order,
                only: ProviderSettings.only,
                allow_fallbacks: ProviderSettings.allowFallbacks,
                sort: nil
            )
        }

        // All other models (Gemini, user-configured): automatic routing. The
        // /orprovider host pin (`openrouter_providers`) is main-agent only
        // since 0.2.30: the web model differs from the chat model, so a pin
        // that fits one would break the other.
        return .init(
            order: nil,
            only: nil,
            allow_fallbacks: true,
            sort: nil
        )
    }

    private func agentModel(for mode: ResearchMode) -> String {
        _ = mode
        return configuredMainModel()
    }

    private func excerptModel(for mode: ResearchMode) -> String {
        mode == .deepResearch ? ORModel.deepExcerpt : ORModel.webExcerpts
    }

    private func agentReasoning(for mode: ResearchMode) -> ORChatReq.Reasoning? {
        _ = mode
        return configuredReasoning()
    }

    private func excerptReasoning(for mode: ResearchMode) -> ORChatReq.Reasoning? {
        mode == .deepResearch ? makeReasoning(.medium) : makeReasoning(ReasoningSettings.excerpts)
    }

    private func maxSteps(for mode: ResearchMode) -> Int {
        mode == .deepResearch ? maxDeepResearchSteps : maxWebSearchSteps
    }

    private func modeLabel(_ mode: ResearchMode) -> String {
        switch mode {
        case .webSearch: return "web_search"
        case .deepResearch: return "web_research_sweep"
        }
    }
    
    // MARK: - Utilities
    private func normalize(_ link: String) -> String {
        guard var c = URLComponents(string: link) else { return link }
        c.queryItems = c.queryItems?.filter { !["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "gclid", "fbclid", "igshid"].contains($0.name.lowercased()) }
        c.fragment = nil
        return c.string ?? link
    }
    
    private func makeChunks(for s: String, chunk: Int, maxChunks: Int, overlap: Int) -> [String] {
        guard !s.isEmpty, chunk > 0, maxChunks > 0 else { return [] }
        let n = s.count
        var result: [String] = []
        let step = max(1, chunk - max(0, overlap))
        var startOffset = 0
        for _ in 0..<maxChunks {
            if startOffset >= n { break }
            let endOffset = min(startOffset + chunk, n)
            let startIdx = s.index(s.startIndex, offsetBy: startOffset)
            let endIdx = s.index(s.startIndex, offsetBy: endOffset)
            result.append(String(s[startIdx..<endIdx]))
            if endOffset == n { break }
            startOffset += step
        }
        return result
    }
}


extension WebOrchestrator {
    /// The typed subscription quota error (never inferred from message
    /// text). Every generic recovery path in the pipeline — salvage, raw
    /// fallback, skip-and-continue — must let it through: once the
    /// subscription is exhausted, no further model request can succeed.
    nonisolated static func isUsageExhausted(_ error: Error) -> Bool {
        if let failure = error as? SubscriptionError { return failure.usageExhausted }
        if let wrapped = error as? ResearchExecutionError { return isUsageExhausted(wrapped.underlyingError) }
        return false
    }
}
