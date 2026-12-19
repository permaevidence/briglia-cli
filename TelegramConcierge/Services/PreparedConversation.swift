import Foundation

/// Ephemeral harness input, never a second transcript or a wire/persisted object.
/// Message.kind, tool-result ownership, attachments and typed annotations remain
/// intact here. Only the selected adapter renders them into protocol roles.
/// In P1 media stays lazy to preserve the legacy read/OCR order and failure paths.
struct PreparedConversation {
    let systemPrompt: String
    let messages: [Message]
    let imagesDirectory: URL
    let documentsDirectory: URL
    let tools: [ToolDefinition]?
    let toolResultMessages: [ToolInteraction]?
    let tailSystemMessage: String?
    let tailUserMessage: String?
    /// Research-style requests (the Web researcher, R1b plan §14.3) get no
    /// `[Ambient status]` tail: the researcher has neither bash_manage nor
    /// Agent, so the block is useless to it and would leak what the main
    /// agent is running elsewhere. Every other request keeps it.
    var omitAmbientStatus: Bool = false
    /// Filled by the request builders with the images this request actually
    /// transmitted (ImageRejectionRecovery). nil = not recorded.
    var imageLog: TransmittedImageLog? = nil
    /// Phone polish §4: set only on the main agent's conversational rounds
    /// (`generateResponseWithTools`); never on a context, so no copy of a
    /// context carries it elsewhere. nil everywhere else.
    var patientRetry: PatientRetry? = nil
    /// Only the main conversational loop admits live participant copies.
    /// Summarizers can share its lane and tool schema without this identity.
    var roomOwner: AssistantRoom.ID? = nil
}

/// Immutable configuration for one existing generateResponse invocation and all
/// its HTTP retries. This is not yet a whole multi-round operation lease: P2
/// must carry a resolved context through request owners before enabling Responses.
/// Credentials are private in-memory data, never Codable or included in logging.
struct ProviderExecutionContext {
    let provider: LLMProvider
    let model: String
    let endpoint: String
    let authorization: String
    let affinityKey: String
    let lane: AffinityLane
    let provenance: String
    let providerPreferences: ProviderPreferences?
    let reasoning: ReasoningConfig?
    let reasoningEffort: String?
    let thinkingType: String?
    let useReasoningContent: Bool
    let textOnly: Bool
    let anthropicCacheControl: Bool
    let renderPDFAsImages: Bool
    var wireProtocol: ProviderWireProtocol = .chatCompletions
    var profileIdentity: String = "legacy"
    var nativeToolMedia: Bool = true
    var configurationError: String? = nil

    var subscriptionGeneration: String? = nil
    /// Sign in with ChatGPT (SIWC plan §4.1): the captured credential source.
    /// nil for every other route; legacy contexts never set it.
    var siwc: SIWCCredentialSource? = nil
    /// The SIWC route was selected but no source could be captured: the
    /// fixed reason; the adapter refuses before any send.
    var siwcFailure: String? = nil
    var responsesTurn = ResponsesTurn()
    var responsesOperation: ResponsesOperation = .conversation
    /// Lane label recorded by `/cachestats` in place of the affinity lane's
    /// generic name (the Web researcher records "subagent:web",
    /// WEB_SUBAGENT_PLAN §4.4). nil = derive from `lane` as before.
    var usageLaneLabel: String? = nil
    /// User-profile maintenance only (USER_CONTEXT_EDIT_OPS_PLAN §7.5): a
    /// model-send budget consumed before every transport send (first send,
    /// internal retries, post-401 resend), a login-refresh budget consumed
    /// before every token-endpoint request, and no adapter-internal retries.
    /// The defaults reproduce the previous behaviour exactly.
    var sendBudget: SendBudget? = nil
    var authBudget: SendBudget? = nil
    var adapterRetries: AdapterRetryPolicy = .standard
    /// WEB_OFFLINE_HANG (2026-10-18): how many SILENCE timeouts (connect or
    /// idle clock; ModelSilenceTimeout.isSilence) one request may retry
    /// before it throws WebModelSilenceTimeoutError. Set only on the Web
    /// researcher's model rounds (1). nil = the standard schedule, unchanged:
    /// timing, attempt caps and every other retry are never affected.
    var silenceTimeoutRetryLimit: Int? = nil
    /// The run's editing configuration (GPT_APPLY_PATCH_PLAN §3.2): set by
    /// the run's `EditingRun` on every request of a main turn or subagent
    /// run; `.standard` everywhere else. The Responses adapter reads the
    /// patch form from it and the response stamp copies it onto each call.
    var editing: EditingConfig = .standard

    var responsesScope: ResponsesScope {
        ResponsesScope(endpoint: (try? ResponsesAdapter.endpoint(endpoint)) ?? endpoint, profile: profileIdentity, model: model,
            credentialFingerprint: ResponsesReplayEnvelope.hash(Data(("briglia-responses-key-v1:" + affinityKey).utf8)))
    }

    var usingCustomEndpoint: Bool { provider.isCustomEndpoint }
    var providerLabel: String { usingCustomEndpoint ? provider.displayName : "OpenRouter" }
}
