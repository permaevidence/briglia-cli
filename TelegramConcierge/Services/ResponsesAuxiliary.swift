import Foundation

extension Probes {
    /// Why a Responses probe failed, typed: a redirect is known from the
    /// answer's status itself, never from text a server chose.
    enum ResponsesProbeFailure: Equatable {
        /// The key rule refused the address (nothing was sent), or the
        /// address is not one; the text says which.
        case refused(String)
        /// The server answered with this 3xx status. The Responses transport
        /// never follows a redirect, so the key went nowhere else.
        case redirect(Int)
        /// Any other failure; the key, if the server echoed it, says [key].
        case failed(String)
    }

    static func responsesProbe(baseURL: String, apiKey: String, model: String,
                               lane: AffinityLane = .probe(UUID())) async -> ResponsesProbeFailure? {
        // The key rule (KeyedHTTP): checked before anything is sent; the
        // Responses transport itself never follows a redirect.
        guard let url = URL(string: baseURL), url.host != nil else { return .refused("invalid base URL") }
        guard KeyedHTTP.allows(url) else { return .refused(KeyedHTTP.Refusal.insecureAddress.description) }
        do {
            let context = ProviderExecutionContext.responsesAPI(baseURL: baseURL, key: apiKey, model: model, lane: lane,
                effort: ResponsesAdapter.probeEffort(model: model))
            _ = try await ResponsesAuxiliary.text(context: context,
                messages: [("user", "Reply OK.")])
            return nil
        } catch {
            let underlying = ProviderImageRejection.unwrap(error)
            if case ResponsesFailure.http(let status, _) = underlying, (300..<400).contains(status) {
                return .redirect(status)
            }
            // A partial answer is cut at 2,000 characters before it gets
            // here, so a key it echoes could survive the cut in part, where
            // no redaction recognizes it: a probe never shows the partial
            // answer, only the reason (carried apart from it).
            if case ResponsesFailure.incomplete(let incomplete) = underlying {
                let reasonOnly = ResponsesFailure.incomplete(.init(reason: incomplete.reason))
                return .failed(redacting(apiKey, in: reasonOnly.localizedDescription))
            }
            // A failure's text can carry what the server sent (an error
            // code): never the key it was sent.
            return .failed(redacting(apiKey, in: error.localizedDescription))
        }
    }

    /// The same probe as text, for the wizard and the menu (a redirect reads
    /// as before: "Responses HTTP 3xx").
    static func responses(baseURL: String, apiKey: String, model: String,
                          lane: AffinityLane = .probe(UUID())) async -> String? {
        switch await responsesProbe(baseURL: baseURL, apiKey: apiKey, model: model, lane: lane) {
        case nil: return nil
        case .refused(let text)?, .failed(let text)?: return text
        case .redirect(let status)?: return ResponsesFailure.http(status, nil).localizedDescription
        }
    }
}

extension ProviderExecutionContext {
    static func responsesAPI(baseURL: String, key: String, model: String,
                             lane: AffinityLane, effort: String? = nil) -> ProviderExecutionContext {
        var context = ProviderExecutionContext(provider: .openAICompatible, model: model, endpoint: baseURL,
            authorization: "Bearer \(key)", affinityKey: key, lane: lane, provenance: model + "#responses",
            providerPreferences: nil, reasoning: nil, reasoningEffort: effort, thinkingType: nil,
            useReasoningContent: false, textOnly: false,
            anthropicCacheControl: false, renderPDFAsImages: true, wireProtocol: .responses,
            profileIdentity: "explicit-api")
        switch lane {
        case .archive: context.responsesOperation = .archive
        case .probe: context.responsesOperation = .probe
        default: break
        }
        return context
    }
}

enum ResponsesAuxiliary {
    static func inheritedSnapshot(lane: AffinityLane, effortOverride: String? = nil,
                                  snapshot: [String: String]? = nil) -> ProviderExecutionContext? {
        let stored = snapshot ?? KeychainHelper.loadSnapshot()
        guard stored[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue,
              let wire = ProviderProfiles.runtimeProtocolValue(stored: stored, model: nil), !wire.isEmpty, wire != "chatCompletions" else { return nil }
        let model = stored[KeychainHelper.openAICompatibleModelKey] ?? ""
        let rawEffort = effortOverride ?? stored[KeychainHelper.openAICompatibleReasoningEffortKey]
        var context = ProviderExecutionContext.responsesAPI(
            baseURL: stored[KeychainHelper.openAICompatibleBaseURLKey] ?? "",
            key: stored[KeychainHelper.openAICompatibleApiKeyKey] ?? "",
            model: model, lane: lane,
            // OpenCode: resolved against the main model's transport (Codex R1).
            effort: ProviderProfiles.isOpenCodeRuntime(stored: stored) ? OpenCodeGo.compatibleEffort(rawEffort, for: model) : rawEffort)
        if stored[ProviderProfiles.activeProfileKey] == ProviderProfiles.Profile.opencode.rawValue {
            // Same scope identity the main-agent context carries (v0.2.31).
            context.profileIdentity = ProviderProfiles.Profile.opencode.rawValue
        }
        if let siwc = ProviderExecutionContext.siwcFromStored(stored, model: model, effort: rawEffort, lane: lane, textOnly: false) {
            var siwc = siwc
            siwc.nativeToolMedia = false
            siwc.configurationError = siwc.configurationError ?? (wire == "responses" ? nil : "unsupported explicit provider protocol")
            return siwc
        }
        if stored[ProviderProfiles.activeProfileKey] == "chatgpt" {
            context.profileIdentity = "chatgpt"
            context.subscriptionGeneration = stored[KeychainHelper.openAICompatibleApiKeyKey] ?? ""
            context.nativeToolMedia = false
        }
        context.configurationError = wire == "responses" ? nil : "unsupported explicit provider protocol"
        return context
    }

    /// SIWC only (§4.2 single owner): a leading system message is the typed
    /// prompt, as the escaped text the input carries. Other routes ignore it.
    static func siwcTypedPrompt(_ messages: [(String, String)]) -> String? {
        guard let first = messages.first, first.0 == "system" else { return nil }
        return MarkerNeutralizer.escape(first.1)
    }

    static func text(context: ProviderExecutionContext, messages: [(String, String)],
                     maxOutputTokens: Int? = nil) async throws -> String {
        defer { context.responsesTurn.close() }
        let input = messages.map { ResponsesAdapter.message(role: $0.0, text: MarkerNeutralizer.escape($0.1)) }
        let receipt = PreparedRequestReceipt(requestID: UUID(),
            historyFingerprint: ResponsesReplayEnvelope.hash(try JSONEncoder().encode(input)), deliveryNonces: [])
        var adapter = ResponsesAdapter(context: context)
        adapter.typedPrompt = Self.siwcTypedPrompt(messages)
        let response = try await adapter.send(input: input, tools: nil,
            receipt: receipt, maxOutputTokens: maxOutputTokens)
        guard case .text(let text, _, _, _, _, _, _, _) = response else { throw ResponsesFailure.malformed("auxiliary request returned tools") }
        return text
    }

    /// User-profile maintenance: the same request as `text`, also reporting
    /// token counts. The caller's context carries its send/refresh budgets
    /// and retry policy (USER_CONTEXT_EDIT_OPS_PLAN §7.5). A cut-off reply
    /// surfaces as `ResponsesFailure.incomplete` from the decoder.
    static func detailed(context: ProviderExecutionContext, messages: [(String, String)])
        async throws -> (text: String, promptTokens: Int?, completionTokens: Int?) {
        defer { context.responsesTurn.close() }
        let input = messages.map { ResponsesAdapter.message(role: $0.0, text: MarkerNeutralizer.escape($0.1)) }
        let receipt = PreparedRequestReceipt(requestID: UUID(),
            historyFingerprint: ResponsesReplayEnvelope.hash(try JSONEncoder().encode(input)), deliveryNonces: [])
        var adapter = ResponsesAdapter(context: context)
        adapter.typedPrompt = Self.siwcTypedPrompt(messages)
        let response = try await adapter.send(input: input, tools: nil,
            receipt: receipt, maxOutputTokens: nil)
        guard case .text(let text, _, _, let prompt, let completion, _, _, _) = response else {
            throw ResponsesFailure.malformed("auxiliary request returned tools")
        }
        return (text, prompt, completion)
    }
}
