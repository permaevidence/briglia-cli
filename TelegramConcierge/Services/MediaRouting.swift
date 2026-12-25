import Foundation

/// Which backend serves voice transcription, image generation and OCR.
///
/// Owner decisions 2026-09-25 (the OpenRouter lane needs only the OpenRouter
/// key) and 2026-12-08 (any saved OpenRouter key serves these on every lane,
/// so a ChatGPT user with an OpenRouter key needs no OpenAI key). The rule,
/// decided at call time from ONE settings snapshot:
///
/// 1. An OpenAI API key is configured for the capability → exactly the
///    OpenAI behavior (byte-identical requests, GPT Image 2.5 schema, OpenAI
///    OCR). A Google key with the Gemini image provider stays on Gemini.
/// 2. Otherwise, an OpenRouter key is saved → OpenRouter, whatever the main
///    provider (`openai/gpt-transcribe`, GPT Image 2.5 through OpenRouter's
///    Image API, `openai/gpt-6-luna` OCR).
/// 3. Otherwise → the keyless behavior (and its "no key" errors).
///
/// Web page reading is not decided here: it follows the main provider
/// (`WebSearchBackend`), and the OpenCode Go and server lanes read pages
/// with the OpenAI key.
enum MediaRouting {

    enum TranscriptionRoute: Equatable {
        case openAI(key: String)
        case openRouter(key: String)

        var key: String {
            switch self {
            case .openAI(let key), .openRouter(let key): return key
            }
        }
        var viaOpenRouter: Bool { if case .openRouter = self { return true }; return false }
    }

    /// The image backend the tool schema and the executor both use.
    enum ImageBackend: String, Equatable {
        case gemini, openAI, openRouter
    }

    private static func trimmed(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Main provider = OpenRouter with a key (the same pure rule the web
    /// page-reading follow uses). Only for wording about that lane, which
    /// also reads web pages with the key; media routing uses `servesMedia`.
    static func followsOpenRouter(stored: [String: String]) -> Bool {
        WebSearchBackend.followsOpenRouter(stored: stored)
    }

    static func openRouterKey(stored: [String: String]) -> String {
        trimmed(stored[KeychainHelper.openRouterApiKeyKey])
    }

    /// Rule 2: a saved OpenRouter key serves voice, images and OCR when no
    /// OpenAI key does, whatever the main provider.
    static func servesMedia(stored: [String: String]) -> Bool {
        !openRouterKey(stored: stored).isEmpty
    }

    /// The single OpenAI key OCR and web page reading accept: the first
    /// non-blank of the web, voice and image slots, in the order
    /// `OpenRouterService.resolvedOpenAIKey()` reads them, from ONE snapshot
    /// (so the request path and `RouteSnapshot` read it alike).
    static func openAIKey(stored: [String: String]) -> String {
        for key in [KeychainHelper.webSearchOpenAIApiKeyKey,
                    KeychainHelper.openAITranscriptionApiKeyKey,
                    KeychainHelper.openAIImageApiKeyKey] {
            let value = trimmed(stored[key])
            if !value.isEmpty { return value }
        }
        return ""
    }

    // MARK: Transcription

    static func transcription(stored: [String: String]) -> TranscriptionRoute {
        let openAI = trimmed(stored[KeychainHelper.openAITranscriptionApiKeyKey])
        if !openAI.isEmpty { return .openAI(key: openAI) }
        if servesMedia(stored: stored) { return .openRouter(key: openRouterKey(stored: stored)) }
        return .openAI(key: "")
    }

    static var transcription: TranscriptionRoute { transcription(stored: KeychainHelper.loadSnapshot()) }

    // MARK: Images

    /// Rule 1 is read strictly: any configured OpenAI image key keeps the
    /// stored provider exactly as before. A configured Gemini (Google) key
    /// with the Gemini provider also stays as before. Only when neither
    /// applies does a saved OpenRouter key take over.
    static func imageBackend(stored: [String: String]) -> ImageBackend {
        let provider = ImageGenerationProvider.fromStoredValue(stored[KeychainHelper.imageGenerationProviderKey])
        let legacy: ImageBackend = provider == .openAI ? .openAI : .gemini
        if !trimmed(stored[KeychainHelper.openAIImageApiKeyKey]).isEmpty { return legacy }
        if provider == .gemini, !trimmed(stored[KeychainHelper.geminiApiKeyKey]).isEmpty { return .gemini }
        if servesMedia(stored: stored) { return .openRouter }
        return legacy
    }

    static var imageBackend: ImageBackend { imageBackend(stored: KeychainHelper.loadSnapshot()) }

    /// Multi-assistant image actors take the whole configuration together.
    /// A retry must still belong to that same operation, even after a
    /// reentrant configure call or a settings edit by another process.
    static func imageConfiguration(for backend: ImageBackend) throws -> [String: String]? {
        guard ProviderAccounts.enabled else { return nil }
        let snapshot = try ProviderAccounts.serviceSnapshot()
        guard servedImageBackend(stored: snapshot) == backend else { throw ProviderAccounts.Failure() }
        let keys = Set(CredentialCatalog.Service.images.keys)
        return snapshot.filter { keys.contains($0.key) }
    }

    static func checkImageConfiguration(_ original: [String: String]?, for backend: ImageBackend) throws {
        let current = try imageConfiguration(for: backend)
        guard CredentialCatalog.Service.images.keys.allSatisfy({ ProviderAccounts.same(current?[$0], original?[$0]) })
        else { throw ProviderAccounts.Failure() }
    }

    /// The image backend that serves a request now, or nil when the selected
    /// one has no key (rule 3, or Gemini selected without a Google key) —
    /// for wording that must not claim images work.
    static func servedImageBackend(stored: [String: String]) -> ImageBackend? {
        switch imageBackend(stored: stored) {
        case .openRouter: return .openRouter
        case .openAI: return trimmed(stored[KeychainHelper.openAIImageApiKeyKey]).isEmpty ? nil : .openAI
        case .gemini: return trimmed(stored[KeychainHelper.geminiApiKeyKey]).isEmpty ? nil : .gemini
        }
    }

    // MARK: OCR

    /// Whether the vision preprocessor must use OpenRouter even though the
    /// stored backend says "openai": that key was removed (or never set) and
    /// an OpenRouter key is saved. Without this, a removed OpenAI key left
    /// the stored "openai" choice pointing at nothing.
    static func ocrFollowsOpenRouter(stored: [String: String], openAIKey: String) -> Bool {
        openAIKey.isEmpty && servesMedia(stored: stored)
    }

    enum OCRRoute: Equatable { case openAI, openRouter }

    /// The route the vision preprocessor (OCR) takes on these settings, nil
    /// when that route has no key: the stored choice ("openai"/"openrouter",
    /// empty = OpenAI when its key is saved), a keyless "openai" choice
    /// following a saved OpenRouter key. `resolvedVisionBackend` builds its
    /// request from this decision.
    static func ocrRoute(stored: [String: String]) -> OCRRoute? {
        let choice = trimmed(stored[KeychainHelper.visionPreprocessorBackendKey]).lowercased()
        let openAI = openAIKey(stored: stored)
        var useOpenAI: Bool
        switch choice {
        case "openai": useOpenAI = true
        case "openrouter": useOpenAI = false
        default: useOpenAI = !openAI.isEmpty
        }
        if useOpenAI, ocrFollowsOpenRouter(stored: stored, openAIKey: openAI) { useOpenAI = false }
        if useOpenAI { return openAI.isEmpty ? nil : .openAI }
        return openRouterKey(stored: stored).isEmpty ? nil : .openRouter
    }

    // MARK: Status wording

    /// "openai" / "openrouter" / nil (nothing configured) — for /status,
    /// doctor, setup-api and the menu dashboard.
    static func voiceAndImagesVia(stored: [String: String]) -> String? {
        switch transcription(stored: stored) {
        case .openAI(let key): return key.isEmpty ? nil : "openai"
        case .openRouter: return "openrouter"
        }
    }
}
