import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ResponsesAdapter {
    let context: ProviderExecutionContext
    /// Documented tail items at the end of `input` (tail system/user
    /// message, ambient status), for CacheDiagnostics only.
    var diagnosticsTailCount = 0
    /// Role of the ambient-status item, when the request carries one (diagnostics only).
    var diagnosticsAmbientRole: String?
    /// The typed main prompt (SIWC only, §4.2 single owner): becomes
    /// `instructions` byte-for-byte. Ignored by every other route.
    var typedPrompt: String?
    /// Phone polish §4: the main conversational request's one patient
    /// attempt (set by `generateResponses` for that request only; never on
    /// the subscription or Sign in with ChatGPT). nil everywhere else.
    var patientRetry: PatientRetry?
    /// The main conversational request only, on every route: wait for the
    /// network instead of failing the turn. nil everywhere else.
    var networkWait: NetworkWait?

    init(context: ProviderExecutionContext) { self.context = context }

    /// The subscription models Briglia documents (owner list, 2026-09-06;
    /// GPT-6 Sol/Luna added 2026-09-23, verified live on the subscription
    /// backend: vision, tools, encrypted reasoning replay, effort
    /// none/low/medium/high/xhigh/max, minimal rejected). GPT-6.1 Sol added
    /// 2026-09-30 (verified live on the subscription: text, tools, vision,
    /// encrypted reasoning replay — a corrupted item is refused with
    /// invalid_encrypted_content — effort low/medium/high/xhigh/max; none and
    /// minimal rejected with 400) and is the default for NEW subscription
    /// profiles; an existing profile keeps its stored model. One source for the Telegram /model buttons,
    /// the `briglia subscription` hint and — drift-checked by the
    /// telegram-menu selftest — the two browser pages' model pickers.
    ///
    /// GPT-6.2 Sol and GPT-6.2 Astra added 2026-11-17 (0.2.71, owner
    /// decision; released by OpenAI that day). GPT-6.2 Sol is the default for
    /// NEW subscription profiles from 0.2.71; an existing profile keeps its
    /// stored model, effort and route. Probed live that day with an OpenAI
    /// API key on api.openai.com/v1/responses (the endpoint Sign in with
    /// ChatGPT also uses) and on OpenRouter: text, function tools, the
    /// freeform patch tool, image input, encrypted reasoning replay before
    /// and after a tool call and across turns (a corrupted item is refused
    /// with invalid_encrypted_content), effort low/medium/high/xhigh/max;
    /// none and minimal rejected with 400 unsupported_value. Probed the same
    /// day on Sign in with ChatGPT too (a personal plan, the stored token used
    /// as stored): the same results, tools and the freeform patch tool inside
    /// the `briglia` namespace. NOT probed on the legacy ChatGPT route (no
    /// stored login on the probing Mac); there the two ids rest on OpenAI's
    /// statement that both models are available in Codex on supported plans
    /// (private-docs docs/research/GPT_62_PROBE_2026-11-17.md, section 9).
    ///
    /// 0.2.80 (owner, 2026-12-12): the list shows the latest model of each
    /// family only. GPT-6.3 Astra and GPT-6.1 Terra added; checked that day
    /// on the subscription through Codex (Briglia's legacy ChatGPT route):
    /// both answer at low…max, call a tool and read an image. GPT-6.3 Astra
    /// refuses `none` ("Supported values are: 'low', 'medium', 'high',
    /// 'xhigh', and 'max'"); GPT-6.1 Terra answers at `none` and refuses
    /// `minimal` (`allowedEfforts`). The older models are retired from the list only
    /// (`subscriptionRetiredModels`): a saved one keeps working, shows, and
    /// `/model <id>` still takes it.
    static let subscriptionModelChoices: [(id: String, label: String)] = [
        ("gpt-6.2-sol", "GPT-6.2 Sol"),
        ("gpt-6.3-astra", "GPT-6.3 Astra"),
        ("gpt-6.1-terra", "GPT-6.1 Terra"),
        ("gpt-6-luna", "GPT-6 Luna"),
    ]

    /// Models Briglia still knows (labels, efforts, a saved choice kept) but
    /// no longer lists: an older model of a family the list shows.
    static let subscriptionRetiredModels: [(id: String, label: String)] = [
        ("gpt-6.2-astra", "GPT-6.2 Astra"),
        ("gpt-6.1-sol", "GPT-6.1 Sol"),
        ("gpt-6-sol", "GPT-6 Sol"),
        ("gpt-6-astra", "GPT-6 Astra"),
        ("gpt-5.6-luna", "GPT-5.6 Luna"),
        ("gpt-5.6-terra", "GPT-5.6 Terra"),
        ("gpt-5.6-sol", "GPT-5.6 Sol"),
    ]

    /// Listed and retired: what a label, a validation or a kept saved
    /// choice is looked up in.
    static var subscriptionKnownModels: [(id: String, label: String)] { subscriptionModelChoices + subscriptionRetiredModels }

    static func subscriptionLabel(_ id: String) -> String? { subscriptionKnownModels.first { $0.id == id }?.label }

    /// The list a picker shows, with `saved` appended when it is a retired
    /// model, so a saved older choice is shown (and never replaced silently).
    static func subscriptionPickerChoices(saved: String?) -> [(id: String, label: String)] {
        guard let saved, !subscriptionModelChoices.contains(where: { $0.id == saved }),
              let retired = subscriptionRetiredModels.first(where: { $0.id == saved }) else { return subscriptionModelChoices }
        return subscriptionModelChoices + [retired]
    }

    /// Default model for a new ChatGPT subscription profile.
    static let subscriptionDefaultModel = "gpt-6.2-sol"

    /// Documented model capabilities, separate from Codex subscription settings.
    /// Unknown models retain the common API enum; max is opt-in for documented models.
    static func allowedEfforts(model: String) -> [String] {
        // No none/minimal: GPT-6 Astra, GPT-6.1 Sol, and GPT-6.2 Sol / Astra
        // (api.openai.com 2026-11-17: "Supported values are: 'low',
        // 'medium', 'high', 'xhigh', and 'max'"), and GPT-6.3 Astra (0.2.80:
        // the subscription backend's refusal of `none` lists exactly these;
        // OpenAI's Astra page lists the same five). Codex's own `ultra` and
        // `persistent` are not `reasoning.effort` values.
        // GPT-6.1 Terra (0.2.80) is in the next row, with `none`: it answers
        // at `none` on the subscription, and the backend's refusal of
        // `minimal` lists "'none', 'low', 'medium', 'high', 'xhigh', and 'max'".
        if ["gpt-6-astra", "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra"].contains(where: {
            model == $0 || model.hasPrefix($0 + "-20")
        }) {
            return ["low", "medium", "high", "xhigh", "max"]
        }
        if ["gpt-6-sol", "gpt-6-luna", "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-6.1-terra"].contains(where: {
            model == $0 || model.hasPrefix($0 + "-20")
        }) {
            return ["none", "low", "medium", "high", "xhigh", "max"]
        }
        return ["none", "minimal", "low", "medium", "high", "xhigh"]
    }

    /// A stored effort for `model` after a model switch: kept when the model
    /// accepts it; `none`/`minimal` (below the model's lowest level) become
    /// `low` when the model has it; anything else unsupported is dropped
    /// (nil = endpoint default). Stored settings are rewritten visibly by
    /// `/model`; nothing is rewritten silently.
    static func compatibleEffort(_ effort: String, model: String) -> String? {
        let raw = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = allowedEfforts(model: model)
        if allowed.contains(raw) { return raw }
        if ["none", "minimal"].contains(raw), allowed.contains("low") { return "low" }
        if raw == "max", allowed.contains("xhigh") { return "xhigh" }
        return nil
    }

    static func probeEffort(model: String) -> String? {
        // Pro models have narrower ranges; non-reasoning models omit the field.
        if model == "gpt-5-pro" || model.hasPrefix("gpt-5-pro-20") { return "high" }
        if ["gpt-5.4-pro", "gpt-5.5-pro"].contains(where: { model == $0 || model.hasPrefix($0 + "-20") }) { return "medium" }
        if model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") || model.hasPrefix("o3") || model.hasPrefix("o4") { return "low" }
        return nil
    }

    /// Independent normalizer; the legacy Chat Completions normalizer is frozen.
    static func endpoint(_ base: String) throws -> String {
        guard var url = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
              (scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host))),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw ResponsesFailure.malformed("Responses requires an HTTPS base URL (HTTP only for loopback), without credentials/query/fragment")
        }
        while url.path.hasSuffix("/") { url.path.removeLast() }
        if !url.path.hasSuffix("/responses") { url.path += "/responses" }
        guard let result = url.url?.absoluteString else { throw ResponsesFailure.malformed("Responses URL") }
        return result
    }

    func request(input: [JSONValue], tools: [ToolDefinition]?, stream: Bool = true,
                 maxOutputTokens: Int? = nil) throws -> URLRequest {
        if isSIWC { return try siwcRequest(input: input, tools: tools) }
        if let error = context.configurationError { throw ResponsesFailure.malformed(error) }
        var body: [String: JSONValue] = [
            "model": .string(context.model), "input": .array(input), "store": .bool(false),
            "stream": .bool(stream), "truncation": .string("disabled"),
            "include": .array([.string("reasoning.encrypted_content")])
        ]
        if let effort = context.reasoningEffort ?? context.reasoning?.effort {
            guard Self.allowedEfforts(model: context.model).contains(effort) else {
                throw ResponsesFailure.unsupported("reasoning effort \(effort) for \(context.model); use /effort off or a supported value")
            }
            body["reasoning"] = .object(["effort": .string(effort)])
        }
        if let maxOutputTokens, context.subscriptionGeneration == nil { body["max_output_tokens"] = .int(maxOutputTokens) }
        if let tools {
            guard Set(tools.map { $0.function.name }).count == tools.count else {
                throw ResponsesFailure.malformed("duplicate exposed tool name")
            }
            body["tools"] = .array(try tools.map { tool in
                // GPT_APPLY_PATCH_PLAN §5.2: the freeform form puts Codex's
                // grammar tool in apply_patch's slot (verified routes only).
                if context.editing.form == .freeform, tool.function.name == "apply_patch" { return GPTFreeform.customToolEntry() }
                let parameters = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool.function.parameters))
                return .object(["type": .string("function"), "name": .string(tool.function.name),
                    "description": .string(MarkerNeutralizer.escape(tool.function.description)),
                    "parameters": Self.filterSchema(parameters), "strict": .bool(false)])
            })
        }
        if context.subscriptionGeneration != nil {
            guard context.endpoint == SubscriptionEndpoint.inference else {
                throw SubscriptionError("Subscription credentials cannot be routed to a custom endpoint")
            }
            body.removeValue(forKey: "truncation")
            body["stream"] = .bool(true)
            var remaining = input
            if let first = remaining.first?.responsesObject, first["role"]?.responsesString == "system" {
                let text = (first["content"]?.responsesArray ?? []).compactMap { $0.responsesObject?["text"]?.responsesString }.joined(separator: "\n")
                body["instructions"] = .string(text)
                remaining.removeFirst()
            } else { body["instructions"] = .string("You are Briglia, the user's assistant.") }
            body["input"] = .array(remaining)
            let affinity = try SessionAffinity.wireId(state: SessionAffinity.loadState(),
                apiKey: "briglia-subscription-v1:" + context.affinityKey, lane: context.lane)
            body["prompt_cache_key"] = .string(affinity)
        }
        let normalized = try Self.endpoint(context.endpoint)
        var request = URLRequest(url: URL(string: normalized)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if context.subscriptionGeneration == nil {
            request.setValue(context.authorization, forHTTPHeaderField: "Authorization")
        } else {
            request.setValue("briglia", forHTTPHeaderField: "originator")
            request.setValue(body["prompt_cache_key"]?.responsesString, forHTTPHeaderField: "session_id")
        }
        try SessionAffinity.decorate(&request, apiKey: context.affinityKey, lane: context.lane)
        request.timeoutInterval = ModelSilenceTimeout.requestTimeout(customEndpoint: context.usingCustomEndpoint)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        request.httpBody = try encoder.encode(JSONValue.object(body))
        guard request.httpBody!.count <= ResponsesLimits.roundBytes else { throw ResponsesFailure.overflow }
        return request
    }

    private static func filterSchema(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let s): return .string(MarkerNeutralizer.escape(s))
        case .object(let o): return .object(o.mapValues(filterSchema))
        case .array(let a): return .array(a.map(filterSchema))
        default: return value
        }
    }

    func send(input: [JSONValue], tools: [ToolDefinition]?, receipt: PreparedRequestReceipt,
              maxOutputTokens: Int? = nil) async throws -> LLMResponse {
        if isSIWC { return try await siwcSend(input: input, tools: tools, receipt: receipt) }
        defer { if Task.isCancelled { context.responsesTurn.close() } }
        var request = try request(input: input, tools: tools, maxOutputTokens: maxOutputTokens)
        // Cache diagnosis (off by default): reads the final body, never changes it.
        CacheDiagnostics.observe(context: context, protocolName: "responses", body: request.httpBody, tailCount: diagnosticsTailCount,
                                ambientRole: diagnosticsAmbientRole)
        try WireInterceptForTesting.check("responses", request.httpBody)
        let allowed = Set((tools ?? []).map { $0.function.name })
        var usedAccess: String?, rejectedAccess: String?
        var didRefreshAfter401 = false
        var attempt = 0
        var dispatch = 0
        var silenceTimeouts = 0
        // Several assistants (§25.4): the login generation is resolved ONCE
        // per request — the same account re-signed in elsewhere rebinds this
        // assistant; a different account is refused until chosen again (D18).
        var subscriptionGeneration = context.subscriptionGeneration
        // One store for the whole request (resolution, credential, refresh,
        // settlement, requireLogin): a later scope change never splits it.
        let authStore = SubscriptionAuthStore()
        var subscriptionLogin = SubscriptionLogin()
        subscriptionLogin.store = authStore
        if let captured = subscriptionGeneration {
            subscriptionGeneration = try await SubscriptionSharing.resolveGeneration(captured, store: authStore)
        }
        var patientUsed = false
        var networkWait = networkWait
        var lastTransport: ResponsesHTTPTransport?
        while attempt < 4 || (patientUsed && attempt == 4) {
            try Task.checkCancellation()
            do {
                if let generation = subscriptionGeneration {
                    let login = subscriptionLogin
                    // Budgeted (maintenance) contexts: no refresh when no send is left.
                    try context.sendBudget?.requireCapacity()
                    let credential = try await login.store.credential(generation: generation, rejectedAccess: rejectedAccess, refresh: Self.refresher(login, context.authBudget))
                    rejectedAccess = nil
                    try Task.checkCancellation()
                    try login.store.validate(generation: generation)
                    request.setValue("Bearer " + credential.access, forHTTPHeaderField: "Authorization")
                    request.setValue(credential.account, forHTTPHeaderField: "ChatGPT-Account-Id")
                    usedAccess = credential.access
                }
                request.setValue(context.subscriptionGeneration == nil ? nil : context.responsesTurn.value(for: context.responsesScope),
                    forHTTPHeaderField: ResponsesTurn.header)
                // Budgeted contexts count every send here: the first, any
                // internal retry and the post-401 resend. nil = no budget.
                try context.sendBudget?.consume()
                dispatch += 1
                let transport = ResponsesHTTPTransport(routingContext: context)
                lastTransport = transport
                let usage = ResponsesUsageStore()
                let started = ProcessInfo.processInfo.systemUptime
                let ticket: ResponsesUsageStore.Ticket?
                do { ticket = try usage.begin(context: context, requestID: receipt.requestID,
                    attempt: dispatch, sentRoutingState: request.value(forHTTPHeaderField: ResponsesTurn.header) != nil) }
                catch { ticket = nil; ResponsesUsageStore.warn() }
                var counts = ResponsesUsageCounts()
                var completed = false
                defer {
                    if Task.isCancelled { context.responsesTurn.close() }
                    if let ticket {
                        do { try usage.finish(ticket, outcome: completed ? .completed : (Task.isCancelled ? .cancelled : .failed),
                            status: transport.usageStatus, durationMs: Int((ProcessInfo.processInfo.systemUptime - started) * 1000),
                            counts: counts, receivedRoutingState: transport.receivedRoutingState) }
                        catch { ResponsesUsageStore.warn() }
                    }
                }
                let bytes = try await transport.send(request, overallTimeout: request.timeoutInterval,
                    connectTimeout: Self.hostedIdleTimeout(request), idleTimeout: Self.hostedIdleTimeout(request),
                    subscription: context.subscriptionGeneration != nil)
                counts = ResponsesUsageCounts.parse(bytes)
                try Task.checkCancellation()
                let round = try Self.decodeRound(bytes, request: request, context: context, receipt: receipt, allowed: allowed,
                                                 requiredNamespace: nil, streamedOutput: transport.streamedOutput)
                completed = true
                DebugTelemetry.log(.info, summary: "Responses usage",
                    detail: "input=\(round.inputTokens.map(String.init) ?? "unknown") output=\(round.outputTokens.map(String.init) ?? "unknown") cached_input=\(round.metadata.cachedInputTokens.map(String.init) ?? "unknown") reasoning_output_subset=\(round.metadata.reasoningTokens.map(String.init) ?? "unknown")")
                if !round.calls.isEmpty {
                    var assistant = AssistantToolCallMessage(content: round.text, toolCalls: round.calls,
                        producedByModel: context.provenance)
                    assistant.responsesReplay = round.metadata.envelope
                    assistant.responsesReceipt = receipt
                    return .toolCalls(assistantMessage: assistant, calls: round.calls,
                        promptTokens: round.inputTokens, completionTokens: round.outputTokens, spendUSD: nil)
                }
                return .text(round.text ?? "", reasoning: nil, reasoningDetails: nil,
                    promptTokens: round.inputTokens, completionTokens: round.outputTokens,
                    spendUSD: nil, responses: round.metadata)
            } catch {
                try Task.checkCancellation()
                if case ResponsesFailure.http(401, _) = error, let generation = subscriptionGeneration {
                    guard !didRefreshAfter401 else {
                        try await authStore.requireLogin(generation: generation, rejectedAccess: usedAccess)
                        throw SubscriptionError(SubscriptionSharing.decorateRevocation("ChatGPT rejected the refreshed login; sign in again"))
                    }
                    // The next pass renews (budgeted contexts only with a send
                    // left), so an outage that hits the renewal is retried too.
                    didRefreshAfter401 = true
                    rejectedAccess = usedAccess
                    continue
                }
                if context.adapterRetries == .standard,
                   try await networkWait?.waited(after: error, provider: context.providerLabel, model: context.model) == true { continue }
                var delay = Double(1 << attempt)
                let retry: Bool
                if case ResponsesFailure.http(let code, let after) = error {
                    retry = [408, 409, 429, 500, 502, 503, 504].contains(code)
                    if let after { delay = after }
                } else { retry = ModelRetry.isTransport(error) }
                // Researcher rounds only (WEB_OFFLINE_HANG): a silence timeout
                // is retried at most `silenceTimeoutRetryLimit` times; the
                // schedule itself is untouched.
                if let limit = context.silenceTimeoutRetryLimit, ModelSilenceTimeout.isSilence(error) {
                    silenceTimeouts += 1
                    if silenceTimeouts > limit || !(attempt < 3 && context.adapterRetries == .standard) {
                        print("[ResponsesAdapter] \(context.providerLabel) request for \(context.model) timed out on silence \(silenceTimeouts) time(s); research round stopped")
                        throw ModelSilenceTimeout.exhausted(error, attempts: silenceTimeouts, timeout: Self.hostedIdleTimeout(request) ?? request.timeoutInterval)
                    }
                }
                if retry, attempt < 3, context.adapterRetries == .standard {
                    Self.noteRetry(error, context: context, attempt: attempt, delay: delay)
                    try await Task.sleep(nanoseconds: UInt64(min(30, max(0, delay)) * 1_000_000_000))
                    attempt += 1
                    continue
                }
                // Phone polish §4/§5: the main conversational request only
                // (never the subscription or Sign in with ChatGPT).
                if let patient = patientRetry, subscriptionGeneration == nil, context.adapterRetries == .standard,
                   case ResponsesFailure.http(let code, _) = error, code == 429 || code == 402 {
                    let detail = lastTransport?.failureDetail
                    let quota = PatientRetry.isQuota(body: detail?.body)
                    if code == 429, !quota, !patientUsed {
                        patientUsed = true
                        let wait = PatientRetry.delay(rawRetryAfter: detail?.rawRetryAfter)
                        print("[ResponsesAdapter] \(context.providerLabel) request still rate limited for \(context.model) after \(dispatch) attempts; one more in \(Int(wait))s")
                        try await PatientRetry.sleep(wait)
                        if let pause = await patient.admission() { throw PatientRetrySpendPause(message: pause) }
                        try Task.checkCancellation()
                        attempt += 1
                        continue
                    }
                    if code == 429, !quota { throw ProviderRateLimited(status: 429, attempts: dispatch, technical: error.localizedDescription) }
                    if code == 402 { throw ProviderPaymentRequired(technical: error.localizedDescription) }
                }
                throw error
            }
        }
        throw ResponsesFailure.disconnected
    }

    /// One log line per retry: a turn that fails in the end must leave its
    /// reason somewhere.
    static func noteRetry(_ error: Error, context: ProviderExecutionContext, attempt: Int, delay: TimeInterval) {
        print("[ResponsesAdapter] \(context.providerLabel) request for \(context.model) failed (attempt \(attempt + 1)/4): \(LogText.reason(error)). Retrying in \(String(format: "%.0f", min(30, max(0, delay))))s")
    }

    /// The login-refresh closure: the plain `login.refresh` unless a refresh
    /// budget is set, in which case one unit is consumed immediately before
    /// the token-endpoint request (only when a network refresh happens).
    static func refresher(_ login: SubscriptionLogin, _ budget: SendBudget?) -> (String) async throws -> SubscriptionCredential {
        guard let budget else { return login.refresh }
        return { token in
            try budget.consume()
            return try await login.refresh(token)
        }
    }

    /// The ChatGPT subscription and the OpenAI API are hosted endpoints even
    /// though their profiles count as custom (the 1200 s budget meant for local
    /// servers). There, six minutes without a byte (before or after the response
    /// headers) is a stalled response: the connect and
    /// idle clocks drop to 360 s so the retry starts sooner, while the 1200 s
    /// overall bound still lets a long, actively streaming answer finish.
    /// Local and other custom endpoints are unchanged (idle = overall).
    static let hostedIdleSeconds: TimeInterval = 360
    static func hostedIdleTimeout(_ request: URLRequest) -> TimeInterval? {
        guard let host = request.url?.host?.lowercased(), ["chatgpt.com", "api.openai.com"].contains(host),
              request.timeoutInterval > hostedIdleSeconds else { return nil }
        return hostedIdleSeconds
    }

    static func message(role: String, text: String) -> JSONValue {
        .object(["role": .string(role), "content": .array([
            .object(["type": .string(role == "assistant" ? "output_text" : "input_text"), "text": .string(text)])])])
    }

    /// Returns nil for invalid/foreign optional metadata. Canonical history then
    /// supplies semantic replay; no raw persisted object is forwarded.
    static func nativeItems(envelope: ResponsesReplayEnvelope?, scope: ResponsesScope,
                            text: String?, calls: [ToolCall], freeformPatch: Bool = false) -> [JSONValue]? {
        guard let envelope, envelope.matches(scope: scope, text: text, calls: calls) else { return nil }
        let bytes = Array((text ?? "").utf8)
        var offset = 0, seenCalls = Set<Int>(), seenIDs = Set<String>(), output: [JSONValue] = []
        for entry in envelope.entries {
            if let id = entry.id {
                guard !id.isEmpty, id.utf8.count < 512, seenIDs.insert(id).inserted else { return nil }
            }
            var item: [String: JSONValue] = ["type": .string(entry.type)]
            if let id = entry.id { item["id"] = .string(id) }
            switch entry.type {
            case "reasoning":
                guard let encrypted = entry.encryptedContent, !encrypted.isEmpty, entry.id != nil else { return nil }
                item["encrypted_content"] = .string(encrypted)
                item["summary"] = .array((entry.summary ?? []).map {
                    .object(["type": .string("summary_text"), "text": .string(MarkerNeutralizer.escape($0))])
                })
            case "function_call":
                guard let index = entry.callIndex, index >= 0, index < calls.count,
                      seenCalls.insert(index).inserted else { return nil }
                let call = calls[index]
                item["call_id"] = .string(call.id)
                item["name"] = .string(call.function.name)
                item["arguments"] = .string(MarkerNeutralizer.escape(call.function.arguments))
                item["status"] = .string("completed")
            case "custom_tool_call":
                // GPT_APPLY_PATCH_PLAN §5.5: a native freeform call replays
                // natively only while this request exposes the freeform
                // apply_patch; otherwise the whole round goes semantic.
                guard freeformPatch, let index = entry.callIndex, index >= 0, index < calls.count,
                      seenCalls.insert(index).inserted, let input = GPTFreeform.patchInput(calls[index]) else { return nil }
                let call = calls[index]
                item["call_id"] = .string(call.id)
                item["name"] = .string("apply_patch")
                item["input"] = .string(MarkerNeutralizer.escape(input))
                item["status"] = .string("completed")
            case "message":
                guard let lengths = entry.textParts, let refusals = entry.refusalParts,
                      lengths.count == refusals.count else { return nil }
                var content: [JSONValue] = []
                for (length, refusal) in zip(lengths, refusals) {
                    guard length >= 0, length <= bytes.count - offset,
                          let part = String(bytes: bytes[offset..<(offset + length)], encoding: .utf8) else { return nil }
                    offset += length
                    var value: [String: JSONValue] = ["type": .string(refusal ? "refusal" : "output_text"),
                        refusal ? "refusal" : "text": .string(MarkerNeutralizer.escape(part))]
                    if !refusal { value["annotations"] = .array([]) }
                    content.append(.object(value))
                }
                item["role"] = .string("assistant"); item["status"] = .string("completed")
                item["content"] = .array(content)
            default: return nil
            }
            output.append(.object(item))
        }
        guard offset == bytes.count, seenCalls.count == calls.count else { return nil }
        return output
    }
}

extension ResponsesAdapter {
    /// GPT_APPLY_PATCH_PLAN §10 bounded repair: the only unexposed names a
    /// round may contain as NON-executable calls (blocked by the run with
    /// a hint naming this model's edit tool). Every other decoder check
    /// still applies; these names never reach an executable allowlist.
    static func blockedForeignNames(_ editing: EditingConfig, exposed: Set<String>) -> Set<String> {
        let foreign: Set<String> = editing.isGPT ? ["edit_file", "write_file"] : ["apply_patch"]
        return foreign.subtracting(exposed)
    }
}

extension ResponsesAdapter {
    /// Decodes one round of either Responses route (API/subscription or SIWC)
    /// with the editing configuration's freeform set and bounded foreign-call
    /// repair. A terminal `failed` answer that is a genuine refusal of the
    /// freeform patch tool's grammar (GPT_APPLY_PATCH_PLAN §5.6, stage 3
    /// streamed shape) is rethrown as `GPTCustomToolRejection.Rejected`, so
    /// the run's one freeform → JSON transition applies; every other decode
    /// error is unchanged.
    static func decodeRound(_ bytes: Data, request: URLRequest, context: ProviderExecutionContext,
                            receipt: PreparedRequestReceipt, allowed: Set<String>, requiredNamespace: String?,
                            streamedOutput: Bool) throws -> ResponsesRound {
        do {
            return try ResponsesRoundDecoder.decode(bytes, scope: context.responsesScope, receipt: receipt, allowedTools: allowed,
                                                    requiredNamespace: requiredNamespace,
                                                    blockedForeignNames: blockedForeignNames(context.editing, exposed: allowed),
                                                    freeformTools: freeformTools(context, exposed: allowed))
        } catch {
            if let refusal = GPTCustomToolRejection.classifyTerminal(bytes, requestBody: request.httpBody,
                                                                     streamedOutput: streamedOutput, underlying: error) {
                throw refusal
            }
            throw error
        }
    }

    /// The names a round may return as `custom_tool_call` (§5.3): the
    /// exposed apply_patch in a freeform request; none otherwise.
    static func freeformTools(_ context: ProviderExecutionContext, exposed: Set<String>) -> Set<String> {
        context.editing.form == .freeform && exposed.contains("apply_patch") ? ["apply_patch"] : []
    }
}
