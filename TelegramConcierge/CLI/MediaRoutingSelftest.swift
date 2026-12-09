import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `briglia __media-routing-selftest` — voice transcription, image
/// generation and OCR through OpenRouter without an OpenAI key (owner
/// decisions 2026-09-25 and 2026-12-08): they route to OpenRouter when no
/// OpenAI key is configured for them and an OpenRouter key is saved,
/// whatever the main provider; with an OpenAI key everything (requests and
/// tool schemas) is exactly as before.
/// Every request goes to an injected recording transport: no live key, no
/// network. Storage is isolated under a temp XDG root.
struct MediaRoutingSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "__media-routing-selftest", shouldDisplay: false)

    /// Live mode (manual, never in CI): one transcription of this audio file
    /// and one fast image through OpenRouter with BRIGLIA_TEST_OPENROUTER_KEY.
    @Option(name: .customLong("live-audio")) var liveAudio: String?
    /// Live mode (manual, never in CI): ONE Flare low-quality 1024x1024
    /// image through OpenRouter's Image API with BRIGLIA_TEST_OPENROUTER_KEY.
    @Flag(name: .customLong("live-image")) var liveImage = false

    func run() async throws {
        if liveImage {
            guard let key = ProcessInfo.processInfo.environment["BRIGLIA_TEST_OPENROUTER_KEY"], !key.isEmpty else {
                throw ValidationError("set BRIGLIA_TEST_OPENROUTER_KEY")
            }
            let image = try await OpenRouterImageService().generateImage(apiKey: key, prompt: "A tiny green leaf icon on white, flat.",
                sourceImageData: nil, sourceMimeType: nil, engine: "fast", quality: "low", background: nil, size: "1024x1024")
            print("live image: \(image.mimeType) \(image.data.count) bytes, \(image.actualSize ?? "?"), model \(image.options.model), byok \(image.byok), spend \(image.spendUSD.map { String($0) } ?? "nil"), notes \(image.options.notes)")
            return
        }
        if let liveAudio {
            guard let key = ProcessInfo.processInfo.environment["BRIGLIA_TEST_OPENROUTER_KEY"], !key.isEmpty else {
                throw ValidationError("set BRIGLIA_TEST_OPENROUTER_KEY")
            }
            let url = URL(fileURLWithPath: liveAudio)
            let text = try await OpenAITranscriptionService().transcribeAudioFile(url: url, apiKey: key,
                prompt: TranscriptionVocabulary.chatHint(assistantName: nil, userName: nil), endpoint: .openRouter)
            print("live transcript: \(text)")
            let srt = try await OpenAITranscriptionService().transcribeAudioFileSRT(url: url, apiKey: key, endpoint: .openRouter)
            print("live srt:\n\(srt)")
            let image = try await OpenRouterImageService().generateImage(apiKey: key, prompt: "A tiny green leaf icon on white, flat.",
                sourceImageData: nil, sourceMimeType: nil, engine: "fast", quality: "low", background: nil, size: "1024x1024")
            print("live image: \(image.mimeType) \(image.data.count) bytes, model \(image.options.model), spend \(image.spendUSD.map { String($0) } ?? "nil")")
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-media-routing-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (key, dir) in [("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache")] {
            setenv(key, root.appendingPathComponent(dir).path, 1)
        }
        setenv("TMPDIR", root.path + "/", 1)
        defer { try? FileManager.default.removeItem(at: root) }
        StoragePaths.ensureRoots()

        let c = ResponsesSelftest.Checks()
        try await Self.routing(c)
        try await Self.matrix(c)
        try await Self.schemas(c)
        try await Self.transcription(c, root: root)
        try await Self.images(c)
        try await Self.ocr(c)
        try await Self.wording(c)
        print("Media routing selftest: \(c.total - c.failures)/\(c.total)")
        if c.failures > 0 { throw ValidationError("Media routing checks failed") }
    }

    // MARK: Fixtures (synthetic key shapes only)

    static let openAIKey = "sk-synthetic-openai-0123456789"
    static let openRouterKey = "sk-or-synthetic-0123456789"
    static let geminiKey = "synthetic-gemini-0123456789"

    /// Replace every setting this suite reads with exactly `values`.
    static func set(_ values: [String: String]) throws {
        let keys = [KeychainHelper.llmProviderKey, KeychainHelper.openRouterApiKeyKey,
                    KeychainHelper.openAITranscriptionApiKeyKey, KeychainHelper.openAIImageApiKeyKey,
                    KeychainHelper.webSearchOpenAIApiKeyKey, KeychainHelper.imageGenerationProviderKey,
                    KeychainHelper.geminiApiKeyKey, KeychainHelper.visionPreprocessorBackendKey,
                    KeychainHelper.voiceTranscriptionProviderKey, ProviderProfiles.activeProfileKey,
                    KeychainHelper.openAICompatibleApiKeyKey, ChatGPTRoute.routeKey, WebSearchBackend.secretsSelectionKey]
        var batch: [String: String?] = [:]
        for key in keys { batch[key] = values[key].map { Optional($0) } ?? String?.none }
        try KeychainHelper.saveBatch(batch)
    }

    static let orLane: [String: String] = [KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue,
                                            KeychainHelper.openRouterApiKeyKey: openRouterKey]
    static let openAIKeys: [String: String] = [KeychainHelper.openAITranscriptionApiKeyKey: openAIKey,
                                                KeychainHelper.openAIImageApiKeyKey: openAIKey,
                                                KeychainHelper.webSearchOpenAIApiKeyKey: openAIKey,
                                                KeychainHelper.imageGenerationProviderKey: "openai",
                                                KeychainHelper.visionPreprocessorBackendKey: "openai"]
    /// What "remove the OpenAI key" leaves behind: the provider selections.
    static let openAIRemoved: [String: String] = [KeychainHelper.imageGenerationProviderKey: "openai",
                                                   KeychainHelper.visionPreprocessorBackendKey: "openai"]

    // MARK: 1. The rule

    static func routing(_ c: ResponsesSelftest.Checks) async throws {
        let both = orLane.merging(openAIKeys) { a, _ in a }
        c.check("rule: OpenAI key + OpenRouter lane → voice on OpenAI (unchanged)",
                MediaRouting.transcription(stored: both) == .openAI(key: openAIKey))
        c.check("rule: OpenAI key + OpenRouter lane → images on OpenAI (unchanged)",
                MediaRouting.imageBackend(stored: both) == .openAI)
        c.check("rule: OpenAI key with the default (Gemini) provider stays Gemini, even on OpenRouter",
                MediaRouting.imageBackend(stored: orLane.merging([KeychainHelper.openAIImageApiKeyKey: openAIKey]) { a, _ in a }) == .gemini)
        c.check("rule: no OpenAI key + OpenRouter lane → voice via OpenRouter with its key",
                MediaRouting.transcription(stored: orLane) == .openRouter(key: openRouterKey))
        c.check("rule: no OpenAI key + OpenRouter lane → images via OpenRouter",
                MediaRouting.imageBackend(stored: orLane) == .openRouter)
        c.check("rule: a removed OpenAI key (stored provider 'openai' left) → OpenRouter on its lane",
                MediaRouting.imageBackend(stored: orLane.merging(openAIRemoved) { a, _ in a }) == .openRouter
                && MediaRouting.transcription(stored: orLane.merging(openAIRemoved) { a, _ in a }).viaOpenRouter)
        c.check("rule: a configured Google key with the Gemini provider stays on Gemini",
                MediaRouting.imageBackend(stored: orLane.merging([KeychainHelper.geminiApiKeyKey: geminiKey]) { a, _ in a }) == .gemini)
        var otherProvider = orLane
        otherProvider[KeychainHelper.llmProviderKey] = LLMProvider.openAICompatible.rawValue
        c.check("rule: another main provider with an OpenRouter key → voice and images via OpenRouter (0.2.76)",
                MediaRouting.transcription(stored: otherProvider) == .openRouter(key: openRouterKey)
                && MediaRouting.imageBackend(stored: otherProvider) == .openRouter)
        c.check("rule: OpenRouter selected but no OpenRouter key → current behavior",
                MediaRouting.transcription(stored: [KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue]) == .openAI(key: "")
                && MediaRouting.imageBackend(stored: [KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue, KeychainHelper.imageGenerationProviderKey: "openai"]) == .openAI)
        c.check("rule: whitespace-only keys count as absent",
                MediaRouting.transcription(stored: orLane.merging([KeychainHelper.openAITranscriptionApiKeyKey: "  "]) { a, _ in a }).viaOpenRouter)
        var noKeys = otherProvider
        noKeys.removeValue(forKey: KeychainHelper.openRouterApiKeyKey)
        c.check("rule: status wording — openai / openrouter / nothing",
                MediaRouting.voiceAndImagesVia(stored: both) == "openai" && MediaRouting.voiceAndImagesVia(stored: orLane) == "openrouter"
                && MediaRouting.voiceAndImagesVia(stored: otherProvider) == "openrouter" && MediaRouting.voiceAndImagesVia(stored: noKeys) == nil)
        // Decided at call time: the stored-settings accessor follows a change
        // of the keys (a provider switch alone no longer changes the route).
        try set(otherProvider)
        let first = MediaRouting.transcription.viaOpenRouter && MediaRouting.imageBackend == .openRouter
        try set(noKeys)
        c.check("rule: decided at call time (removing the OpenRouter key is followed immediately)",
                first && !MediaRouting.transcription.viaOpenRouter && MediaRouting.imageBackend == .gemini)
    }

    // MARK: 1b. Every lane × key state (0.2.76, follow-up 19)

    /// The main provider as each lane stores it. The rule must not read it.
    static let lanes: [(String, [String: String])] = [
        ("ChatGPT (legacy login)", [ProviderProfiles.activeProfileKey: "chatgpt", KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
                                    KeychainHelper.openAICompatibleApiKeyKey: "synthetic-subscription-token"]),
        ("ChatGPT (Sign in with ChatGPT)", [ProviderProfiles.activeProfileKey: "chatgpt", KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
                                            ChatGPTRoute.routeKey: "siwc"]),
        ("OpenCode Go", [ProviderProfiles.activeProfileKey: "opencode", KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue]),
        ("a server", [ProviderProfiles.activeProfileKey: "custom", KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue]),
        ("LM Studio", [ProviderProfiles.activeProfileKey: "local", KeychainHelper.llmProviderKey: LLMProvider.lmStudio.rawValue]),
        ("the OpenAI Platform", [ProviderProfiles.activeProfileKey: "openai", KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue]),
        ("OpenRouter", [ProviderProfiles.activeProfileKey: "openrouter", KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue]),
    ]

    static func matrix(_ c: ResponsesSelftest.Checks) async throws {
        let orKey = [KeychainHelper.openRouterApiKeyKey: openRouterKey]
        let google = [KeychainHelper.geminiApiKeyKey: geminiKey, KeychainHelper.imageGenerationProviderKey: "gemini"]
        func merged(_ parts: [String: String]...) -> [String: String] { parts.reduce([:]) { $0.merging($1) { _, new in new } } }
        var failures: [String] = []
        for (name, lane) in lanes {
            // (keys, voice, image, OCR route, status, OpenRouter serves media)
            let rows: [(String, [String: String], MediaRouting.TranscriptionRoute, MediaRouting.ImageBackend, MediaRouting.OCRRoute?, String?, Bool)] = [
                ("no key", lane, .openAI(key: ""), .gemini, nil, nil, false),
                ("OpenRouter only", merged(lane, orKey), .openRouter(key: openRouterKey), .openRouter, .openRouter, "openrouter", true),
                ("OpenAI only", merged(lane, openAIKeys), .openAI(key: openAIKey), .openAI, .openAI, "openai", false),
                ("OpenAI and OpenRouter", merged(lane, openAIKeys, orKey), .openAI(key: openAIKey), .openAI, .openAI, "openai", true),
                ("Google with Gemini and OpenRouter", merged(lane, google, orKey), .openRouter(key: openRouterKey), .gemini, .openRouter, "openrouter", true),
            ]
            for (keys, stored, voice, image, ocr, via, serves) in rows {
                let snapshot = RouteSnapshot.of(stored: stored, subscription: .absent, switches: SettingsToolSwitches(subagents: true, webSubagent: true))
                // r:ocr is the stored choice, then whether a keyless "openai" choice follows the OpenRouter key.
                let ocrField = (stored[KeychainHelper.visionPreprocessorBackendKey] ?? "") + "|"
                    + String(MediaRouting.openAIKey(stored: stored).isEmpty && serves)
                // setup-api's media section, read back through the store.
                try set(stored)
                let media = await SetupAPICore.status()["media"] as? [String: Any] ?? [:]
                let ok = MediaRouting.transcription(stored: stored) == voice && MediaRouting.imageBackend(stored: stored) == image
                    && MediaRouting.ocrRoute(stored: stored) == ocr && MediaRouting.voiceAndImagesVia(stored: stored) == via
                    && MediaRouting.servesMedia(stored: stored) == serves
                    && snapshot.fields["r:transcription"] == (voice.viaOpenRouter ? "openrouter" : (voice.key.isEmpty ? "openai-unconfigured" : "openai"))
                    && snapshot.fields["r:image"] == String(describing: image)
                    && snapshot.fields["r:ocr"] == ocrField
                    && media["openai_key_optional"] as? Bool == serves && media["via"] as? String == via
                    && media["image_backend"] as? String == image.rawValue
                if !ok { failures.append("\(name) / \(keys)") }
            }
        }
        c.check("matrix: on every lane (ChatGPT both routes, OpenCode Go, a server, LM Studio, the OpenAI Platform, OpenRouter) the keys alone decide voice, images, OCR, the status word, the route snapshot and setup-api's media section",
                failures.isEmpty, failures.joined(separator: "; "))

        // Capability slots filled one at a time (with an OpenRouter key saved).
        let chatgpt = lanes[0].1
        let voiceOnly = merged(chatgpt, orKey, [KeychainHelper.openAITranscriptionApiKeyKey: openAIKey])
        c.check("slots: a voice-only OpenAI key keeps voice and OCR on OpenAI; images go through OpenRouter",
                MediaRouting.transcription(stored: voiceOnly) == .openAI(key: openAIKey) && MediaRouting.imageBackend(stored: voiceOnly) == .openRouter
                && MediaRouting.ocrRoute(stored: voiceOnly) == .openAI)
        let imageOnly = merged(chatgpt, orKey, [KeychainHelper.openAIImageApiKeyKey: openAIKey, KeychainHelper.imageGenerationProviderKey: "openai",
                                                KeychainHelper.visionPreprocessorBackendKey: "openai"])
        c.check("slots: an image-only OpenAI key keeps images and OCR on OpenAI; voice goes through OpenRouter",
                MediaRouting.transcription(stored: imageOnly) == .openRouter(key: openRouterKey) && MediaRouting.imageBackend(stored: imageOnly) == .openAI
                && MediaRouting.ocrRoute(stored: imageOnly) == .openAI && MediaRouting.openAIKey(stored: imageOnly) == openAIKey)
        let imageOnlySnapshot = RouteSnapshot.of(stored: imageOnly, subscription: .absent, switches: SettingsToolSwitches(subagents: true, webSubagent: true))
        c.check("slots: the route snapshot reads the image-only key for OCR like the request path (no OpenRouter follow)",
                imageOnlySnapshot.fields["r:ocr"] == "openai|false")
        let webOnly = merged(chatgpt, orKey, [KeychainHelper.webSearchOpenAIApiKeyKey: openAIKey])
        c.check("slots: a web-only OpenAI key serves OCR; voice and images go through OpenRouter",
                MediaRouting.ocrRoute(stored: webOnly) == .openAI && MediaRouting.transcription(stored: webOnly).viaOpenRouter
                && MediaRouting.imageBackend(stored: webOnly) == .openRouter)
        let blankWeb = merged(chatgpt, orKey, [KeychainHelper.webSearchOpenAIApiKeyKey: "  ", KeychainHelper.openAITranscriptionApiKeyKey: openAIKey,
                                               KeychainHelper.visionPreprocessorBackendKey: "openai"])
        let blankWebSnapshot = RouteSnapshot.of(stored: blankWeb, subscription: .absent, switches: SettingsToolSwitches(subagents: true, webSubagent: true))
        c.check("slots: a blank web slot over a filled voice slot reads the voice key (request path and route snapshot alike)",
                MediaRouting.openAIKey(stored: blankWeb) == openAIKey && MediaRouting.ocrRoute(stored: blankWeb) == .openAI
                && blankWebSnapshot.fields["r:ocr"] == "openai|false")

        // setup-api's media section, on the ChatGPT lane.
        try set(merged(chatgpt, orKey))
        let withKey = await SetupAPICore.status()["media"] as? [String: Any] ?? [:]
        try set(chatgpt)
        let without = await SetupAPICore.status()["media"] as? [String: Any] ?? [:]
        c.check("setup-api: on ChatGPT an OpenRouter key makes the OpenAI key optional, via openrouter, image backend openrouter",
                withKey["openai_key_optional"] as? Bool == true && withKey["via"] as? String == "openrouter" && withKey["image_backend"] as? String == "openRouter"
                && without["openai_key_optional"] as? Bool == false && without["via"] == nil && without["image_backend"] as? String == "gemini",
                "\(withKey) \(without)")
    }

    // MARK: 2. Tool schemas

    static func encode(_ tool: ToolDefinition) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(tool)
    }

    static func schemas(_ c: ResponsesSelftest.Checks) async throws {
        // Reference: an OpenAI setup that is not on the OpenRouter lane.
        try set(openAIKeys)
        let openAIImage = try encode(AvailableTools.generateImage)
        let openAITranscribe = try encode(AvailableTools.transcribeMedia)
        try set(openAIKeys.merging(orLane) { a, _ in a })
        c.check("schema: with an OpenAI key the image schema is byte-identical on the OpenRouter lane",
                try encode(AvailableTools.generateImage) == openAIImage)
        c.check("schema: with an OpenAI key transcribe_media is byte-identical on the OpenRouter lane",
                try encode(AvailableTools.transcribeMedia) == openAITranscribe)
        c.check("schema: the OpenAI image schema still carries GPT Image 2.5 options",
                AvailableTools.generateImage.function.parameters.properties["quality"] != nil
                && AvailableTools.generateImage.function.description.contains("GPT Image 2.5"))
        // The default (Gemini) schema, no keys, not on the lane.
        try set([:])
        let gemini = try encode(AvailableTools.generateImage)
        let plainTranscribe = try encode(AvailableTools.transcribeMedia)
        c.check("schema: with no keys and no OpenRouter lane the Gemini schema is unchanged",
                AvailableTools.generateImage.function.description.contains("using Gemini")
                && plainTranscribe == openAITranscribe)
        try set(orLane)
        let orImage = try encode(AvailableTools.generateImage)
        let orTranscribe = try encode(AvailableTools.transcribeMedia)
        var failures: [String] = []
        for (name, lane) in lanes {
            try set(lane.merging([KeychainHelper.openRouterApiKeyKey: openRouterKey]) { _, new in new })
            if try encode(AvailableTools.generateImage) != orImage || encode(AvailableTools.transcribeMedia) != orTranscribe { failures.append(name) }
        }
        c.check("schema: an OpenRouter key on any lane gives the OpenRouter lane's schemas, byte for byte (0.2.76)",
                failures.isEmpty && orImage != gemini && orTranscribe != openAITranscribe, failures.joined(separator: ", "))
        failures = []
        for (name, lane) in lanes {
            try set(lane.merging(openAIKeys) { _, new in new })
            let image = try encode(AvailableTools.generateImage), transcribe = try encode(AvailableTools.transcribeMedia)
            try set(lane.merging(openAIKeys) { _, new in new }.merging([KeychainHelper.openRouterApiKeyKey: openRouterKey]) { _, new in new })
            if try encode(AvailableTools.generateImage) != image || encode(AvailableTools.transcribeMedia) != transcribe
                || image != openAIImage || transcribe != openAITranscribe { failures.append(name) }
        }
        c.check("schema: with an OpenAI key, on every lane, an OpenRouter key changes no byte of either tool",
                failures.isEmpty, failures.joined(separator: ", "))

        try set(orLane)
        let tool = AvailableTools.generateImage.function
        let props = tool.parameters.properties
        c.check("schema: OpenRouter lane without OpenAI → GPT-Image-2.5-via-OpenRouter schema, same tool name",
                tool.name == "generate_image" && tool.description.contains("GPT Image 2.5 through OpenRouter") && tool.parameters.required == ["prompt"])
        c.check("schema: OpenRouter image parameters are the OpenAI-style subset the Image API honours",
                Set(props.keys) == ["prompt", "source_image", "source_image_role", "engine", "size", "quality", "background"]
                && props["engine"]?.enumValues == ["fast", "precise"])
        c.check("schema: no unsupported GPT Image options leak into the OpenRouter schema",
                props["output_format"] == nil && props["moderation"] == nil && props["output_compression"] == nil && props["aspect_ratio"] == nil)
        c.check("schema: transcribe_media says OpenRouter on the lane, OpenAI otherwise",
                AvailableTools.transcribeMedia.function.description.contains("through OpenRouter")
                && !AvailableTools.transcribeMedia.function.description.contains("requires the OpenAI key"))
        c.check("schema: the OpenRouter tool is in the main inventory",
                AvailableTools.coreTools(webSearchAvailable: false).contains { $0.function.name == "generate_image" && $0.function.description.contains("GPT Image 2.5 through OpenRouter") })
        let args = try JSONDecoder().decode(GenerateImageArguments.self, from: Data(#"{"prompt":"p","engine":"fast","aspect_ratio":"16:9","size":"2K"}"#.utf8))
        c.check("schema: tool arguments decode aspect_ratio", args.aspectRatio == "16:9" && args.engine == "fast" && args.size == "2K")
    }

    // MARK: 3. Transcription requests

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        var respond: (URLRequest) -> (Int, Data)
        init(_ respond: @escaping (URLRequest) -> (Int, Data)) { self.respond = respond }
        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
        var transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) {
            { [self] request in
                lock.lock(); _requests.append(request); lock.unlock()
                let (status, body) = respond(request)
                return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }
    }

    static func formFields(_ request: URLRequest) -> [String: String] {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        var out: [String: String] = [:]
        for part in body.components(separatedBy: "Content-Disposition: form-data; name=\"").dropFirst() {
            guard let nameEnd = part.firstIndex(of: "\"") else { continue }
            let name = String(part[..<nameEnd])
            guard let valueStart = part.range(of: "\r\n\r\n")?.upperBound else { continue }
            let rest = part[valueStart...]
            out[name] = String(rest[..<(rest.range(of: "\r\n")?.lowerBound ?? rest.endIndex)])
        }
        return out
    }

    static func transcription(_ c: ResponsesSelftest.Checks, root: URL) async throws {
        let audio = root.appendingPathComponent("note.m4a")
        try Data("fake-audio".utf8).write(to: audio)
        let recorder = Recorder { request in
            let fields = formFields(request)
            if fields["response_format"] == "verbose_json" {
                return (200, Data(#"{"text":"Hi Bree. Bye.","segments":[{"start":0,"end":1.25,"text":" Hi Bree."},{"start":1.25,"end":3661.5,"text":" Bye."},{"start":4,"end":5,"text":"  "}],"usage":{"seconds":4,"cost":0}}"#.utf8))
            }
            if fields["response_format"] == "srt" { return (200, Data("1\n00:00:00,000 --> 00:00:01,000\nHi".utf8)) }
            return (200, Data(#"{"text":"Hello Bree","usage":{"seconds":4,"cost":0}}"#.utf8))
        }
        let service = OpenAITranscriptionService(transport: recorder.transport)
        _ = try await service.transcribeAudioFile(url: audio, apiKey: openAIKey, prompt: "Names: Bree (the assistant).")
        var r = recorder.requests.last!
        var f = formFields(r)
        c.check("voice: OpenAI request unchanged (api.openai.com, gpt-transcribe, prompt, Bearer)",
                r.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions" && f["model"] == "gpt-transcribe"
                && f["prompt"] == "Names: Bree (the assistant)." && r.value(forHTTPHeaderField: "Authorization") == "Bearer \(openAIKey)")
        let text = try await service.transcribeAudioFile(url: audio, apiKey: openRouterKey, prompt: "Names: Bree (the assistant).", endpoint: .openRouter)
        r = recorder.requests.last!; f = formFields(r)
        c.check("voice: OpenRouter request (openrouter.ai, openai/gpt-transcribe, same prompt hint, OpenRouter key)",
                text == "Hello Bree" && r.url?.absoluteString == "https://openrouter.ai/api/v1/audio/transcriptions"
                && f["model"] == "openai/gpt-transcribe" && f["prompt"] == "Names: Bree (the assistant)."
                && r.value(forHTTPHeaderField: "Authorization") == "Bearer \(openRouterKey)" && f["response_format"] == nil)
        _ = try await service.transcribeAudioFileSRT(url: audio, apiKey: openAIKey)
        f = formFields(recorder.requests.last!)
        c.check("voice: OpenAI SRT unchanged (whisper-1, srt)", f["model"] == "whisper-1" && f["response_format"] == "srt")
        let srt = (try? await service.transcribeAudioFileSRT(url: audio, apiKey: openRouterKey, language: "en", endpoint: .openRouter)) ?? "<threw>"
        r = recorder.requests.last!; f = formFields(r)
        c.check("voice: OpenRouter SRT asks whisper-1 for verbose_json (OpenRouter serves no srt)",
                r.url?.host == "openrouter.ai" && f["model"] == "openai/whisper-1" && f["response_format"] == "verbose_json" && f["language"] == "en")
        c.check("voice: SRT is built locally from the segments (blank cues skipped, hours rendered)",
                srt == "1\n00:00:00,000 --> 00:00:01,250\nHi Bree.\n\n2\n00:00:01,250 --> 01:01:01,500\nBye.")
        recorder.respond = { _ in (401, Data(#"{"error":{"message":"No auth credentials found","code":401}}"#.utf8)) }
        do {
            _ = try await service.transcribeAudioFile(url: audio, apiKey: openRouterKey, endpoint: .openRouter)
            c.check("voice: an OpenRouter error surfaces with its status and message", false)
        } catch { c.check("voice: an OpenRouter error surfaces with its status and message", error.localizedDescription == "HTTP 401: No auth credentials found") }
        do {
            _ = try await service.transcribeAudioFile(url: audio, apiKey: " ", endpoint: .openRouter)
            c.check("voice: an empty key names the right service", false)
        } catch { c.check("voice: an empty key names the right service", error.localizedDescription.contains("OpenRouter")) }

        // The transcribe_media tool picks the route at call time.
        recorder.respond = { _ in (200, Data(#"{"text":"Tool transcript"}"#.utf8)) }
        OpenAITranscriptionService.overrideForTesting = service
        defer { OpenAITranscriptionService.overrideForTesting = nil }
        let executor = ToolExecutor(outputMode: .subagent)
        func runTool() async throws -> String {
            let call = ToolCall(id: "t1", type: "function", function: FunctionCall(name: "transcribe_media", arguments: #"{"path":"\#(audio.path)"}"#))
            return try await executor.execute(call).content
        }
        try set(orLane)
        var out = try await runTool()
        c.check("voice: transcribe_media on the OpenRouter lane goes to OpenRouter",
                recorder.requests.last?.url?.host == "openrouter.ai" && out.contains("openrouter/openai/gpt-transcribe") && out.contains("Tool transcript"))
        try set(orLane.merging(openAIKeys) { a, _ in a })
        out = try await runTool()
        c.check("voice: with an OpenAI key transcribe_media stays on OpenAI",
                recorder.requests.last?.url?.host == "api.openai.com" && out.contains("\"openai/gpt-transcribe\""))
        try set([:])
        let before = recorder.requests.count
        out = try await runTool()
        c.check("voice: neither key → no request, and the error names both keys", recorder.requests.count == before
                && out.contains("No key for voice transcription: add an OpenRouter or OpenAI key in briglia menu (Voice & images)."))
        try set(lanes[0].1.merging([KeychainHelper.openRouterApiKeyKey: openRouterKey]) { _, new in new })
        out = try await runTool()
        c.check("voice: on ChatGPT with an OpenRouter key, transcribe_media goes to OpenRouter with that key",
                recorder.requests.last?.url?.host == "openrouter.ai" && recorder.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer \(openRouterKey)"
                && out.contains("openrouter/openai/gpt-transcribe"))
    }

    // MARK: 4. Images

    static let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a6z8AAAAASUVORK5CYII="

    /// Requests, errors, spend and the executor path are covered in depth by
    /// `__or-image-selftest`; this keeps the routing-level check.
    static func images(_ c: ResponsesSelftest.Checks) async throws {
        let ok = #"{"data":[{"b64_json":"\#(pngBase64)","media_type":"image/png"}],"usage":{"cost":0.0042}}"#
        let recorder = Recorder { _ in (200, Data(ok.utf8)) }
        ToolExecutor.openRouterImageServiceOverrideForTesting = OpenRouterImageService(transport: recorder.transport)
        defer { ToolExecutor.openRouterImageServiceOverrideForTesting = nil }
        try set(orLane)
        try PrivateStorage.ensureDirectory(StoragePaths.dataRoot.appendingPathComponent("images", isDirectory: true))
        let executor = ToolExecutor(outputMode: .subagent)
        let call = ToolCall(id: "img1", type: "function", function: FunctionCall(name: "generate_image",
            arguments: #"{"prompt":"A red bicycle","engine":"fast","size":"1536x1024"}"#))
        let toolResult = try await executor.execute(call)
        let request = recorder.requests.last
        let sent = request.flatMap { try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as? [String: Any] } ?? [:]
        c.check("image tool: OpenRouter lane → one OpenRouter Image API request (Flare) with the OpenRouter key",
                recorder.requests.count == 1 && request?.url?.absoluteString == "https://openrouter.ai/api/v1/images"
                && request?.value(forHTTPHeaderField: "Authorization") == "Bearer \(openRouterKey)"
                && sent["model"] as? String == "openai/gpt-image-2.5-flare" && sent["size"] as? String == "1536x1024")
        c.check("image tool: the image is attached for the model and spend is recorded",
                toolResult.fileAttachments.first?.mimeType == "image/png" && toolResult.spendUSD == 0.0042)
        try set(openAIKeys.merging(orLane) { a, _ in a })
        c.check("image tool: with an OpenAI key the executor takes the OpenAI path (backend decision shared with the schema)",
                MediaRouting.imageBackend == .openAI)
        // The ChatGPT lane with only an OpenRouter key renders the same way.
        try set(lanes[0].1.merging([KeychainHelper.openRouterApiKeyKey: openRouterKey]) { _, new in new })
        let before = recorder.requests.count
        let chatgptResult = try await executor.execute(ToolCall(id: "img2", type: "function", function: FunctionCall(name: "generate_image",
            arguments: #"{"prompt":"A blue kite","engine":"fast"}"#)))
        c.check("image tool: ChatGPT lane + OpenRouter key → one OpenRouter Image API request with that key, spend recorded",
                recorder.requests.count == before + 1 && recorder.requests.last?.url?.absoluteString == "https://openrouter.ai/api/v1/images"
                && recorder.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer \(openRouterKey)" && chatgptResult.spendUSD == 0.0042)
        // No key at all: one error naming both keys, no request.
        try set(lanes[0].1)
        let noKey = try await executor.execute(ToolCall(id: "img3", type: "function", function: FunctionCall(name: "generate_image",
            arguments: #"{"prompt":"A blue kite"}"#)))
        c.check("image tool: no key → no request, and the error names both keys",
                recorder.requests.count == before + 1 && noKey.content.contains("No key for image generation: add an OpenRouter or OpenAI key in briglia menu (Voice & images)."))
        // An OpenAI image key with Gemini selected keeps Gemini: only a Google key helps, and the error says so.
        try set(lanes[0].1.merging([KeychainHelper.openAIImageApiKeyKey: openAIKey, KeychainHelper.imageGenerationProviderKey: "gemini",
                                    KeychainHelper.openRouterApiKeyKey: openRouterKey]) { _, new in new })
        let geminiNoKey = try await executor.execute(ToolCall(id: "img4", type: "function", function: FunctionCall(name: "generate_image",
            arguments: #"{"prompt":"A blue kite"}"#)))
        c.check("image tool: an OpenAI image key with Gemini selected and no Google key keeps the Gemini error (an OpenRouter key would not help)",
                MediaRouting.imageBackend == .gemini && recorder.requests.count == before + 1
                && geminiNoKey.content.contains("Gemini API key is not configured. Please add your Google API key in Settings."))
    }

    // MARK: 5. OCR

    static func ocr(_ c: ResponsesSelftest.Checks) async throws {
        let service = OpenRouterService()
        try set(orLane.merging(openAIRemoved) { a, _ in a })
        var backend = await service.resolvedVisionBackend()
        c.check("ocr: stored 'openai' without its key → OpenRouter on its lane (GPT-6 Luna, ZDR)",
                backend?.url == "https://openrouter.ai/api/v1/chat/completions" && backend?.bearer == openRouterKey
                && backend?.model == "openai/gpt-6-luna" && backend?.provider?.zdr == true && backend?.label == "OpenRouter")
        try set(orLane.merging(openAIKeys) { a, _ in a })
        backend = await service.resolvedVisionBackend()
        c.check("ocr: with an OpenAI key OCR stays on OpenAI", backend?.url == "https://api.openai.com/v1/chat/completions" && backend?.bearer == openAIKey)
        var leftover = orLane.merging(openAIRemoved) { a, _ in a }
        leftover[KeychainHelper.llmProviderKey] = LLMProvider.openAICompatible.rawValue
        leftover[ProviderProfiles.activeProfileKey] = "chatgpt"
        try set(leftover)
        backend = await service.resolvedVisionBackend()
        c.check("ocr: on another lane a keyless 'openai' choice follows the saved OpenRouter key (0.2.76)",
                backend?.url == "https://openrouter.ai/api/v1/chat/completions" && backend?.bearer == openRouterKey && backend?.provider?.zdr == true)
        leftover.removeValue(forKey: KeychainHelper.openRouterApiKeyKey)
        try set(leftover)
        backend = await service.resolvedVisionBackend()
        c.check("ocr: with neither key there is no OCR backend", backend == nil)
        try set(lanes[0].1.merging([KeychainHelper.openAIImageApiKeyKey: openAIKey, KeychainHelper.openRouterApiKeyKey: openRouterKey]) { _, new in new })
        backend = await service.resolvedVisionBackend()
        c.check("ocr: an image-only OpenAI key serves OCR (first non-blank of the web, voice and image slots)",
                backend?.url == "https://api.openai.com/v1/chat/completions" && backend?.bearer == openAIKey)
    }

    // MARK: 6. Wording: doctor, the wizard (0.2.76, follow-up 19)

    static func wording(_ c: ResponsesSelftest.Checks) async throws {
        let orKey = [KeychainHelper.openRouterApiKeyKey: openRouterKey]
        func merged(_ parts: [String: String]...) -> [String: String] { parts.reduce([:]) { $0.merging($1) { _, new in new } } }
        let chatgpt = lanes[0].1, siwc = lanes[1].1, opencode = lanes[2].1, server = lanes[3].1
        let openrouter = merged(lanes[6].1, orKey)
        func line(_ stored: [String: String]) -> Doctor.OpenAIKeyLine {
            Doctor.openAIKeyLine(stored: stored, pageReading: WebSearchBackend.selection(stored: stored).backend)
        }
        c.check("doctor: the OpenAI key is optional on ChatGPT (both routes) and OpenRouter, with or without an OpenRouter key",
                line(chatgpt) == .optional && line(merged(chatgpt, orKey)) == .optional && line(siwc) == .optional && line(openrouter) == .optional)
        let explicitOpenAI = [WebSearchBackend.secretsSelectionKey: "openai"]
        c.check("doctor: needed where pages are read with OpenAI and no slot holds a key; present with a voice key or a page-reading key",
                line(merged(opencode, explicitOpenAI)) == .needed && line(merged(server, explicitOpenAI, orKey)) == .needed
                && line(merged(opencode, explicitOpenAI, [KeychainHelper.openAITranscriptionApiKeyKey: openAIKey])) == .present
                && line(merged(server, explicitOpenAI, [KeychainHelper.webSearchOpenAIApiKeyKey: openAIKey])) == .present)
        let voiceOR = "voice & images: via OpenRouter (openai/gpt-transcribe; images GPT Image 2.5 \(OpenRouterImageService.fastModel), precise \(OpenRouterImageService.preciseModel))"
        let geminiOR = merged(chatgpt, orKey, [KeychainHelper.geminiApiKeyKey: geminiKey, KeychainHelper.imageGenerationProviderKey: "gemini"])
        c.check("doctor: the voice and images line names each route (both OpenRouter; nothing; voice OpenRouter with images on Gemini)",
                Doctor.voiceAndImagesLine(stored: merged(chatgpt, orKey)) == voiceOR
                && Doctor.voiceAndImagesLine(stored: chatgpt) == "voice & images: not configured (add an OpenRouter or OpenAI key in briglia menu)"
                && Doctor.voiceAndImagesLine(stored: geminiOR) == "voice: via OpenRouter (openai/gpt-transcribe); images: via Gemini (Google key)"
                && Doctor.voiceAndImagesLine(stored: merged(chatgpt, openAIKeys)) == "voice & images: via OpenAI (image backend: openAI)",
                Doctor.voiceAndImagesLine(stored: geminiOR))
        c.check("wizard: step 2 is optional on ChatGPT (both routes, saying whether an OpenRouter key covers voice and images) and on OpenRouter",
                SetupWizard.openAIStepMode(stored: chatgpt) == .optionalChatGPT(openRouterKey: false)
                && SetupWizard.openAIStepMode(stored: merged(chatgpt, orKey)) == .optionalChatGPT(openRouterKey: true)
                && SetupWizard.openAIStepMode(stored: siwc) == .optionalChatGPT(openRouterKey: false)
                && SetupWizard.openAIStepMode(stored: merged(lanes[6].1, orKey, [KeychainHelper.llmProviderKey: LLMProvider.openRouter.rawValue])) == .optionalOpenRouterLane)
        c.check("wizard: step 2 stays mandatory on a server or OpenCode Go, also with an inferred or explicit OpenRouter web choice, and once an OpenAI key is saved",
                SetupWizard.openAIStepMode(stored: merged(server, orKey)) == .required
                && SetupWizard.openAIStepMode(stored: merged(server, orKey, [WebSearchBackend.secretsSelectionKey: "openrouter"])) == .required
                && SetupWizard.openAIStepMode(stored: opencode) == .required
                && SetupWizard.openAIStepMode(stored: merged(chatgpt, openAIKeys)) == .required)
        let googleVoiceOpenAI = merged(chatgpt, [KeychainHelper.openAITranscriptionApiKeyKey: openAIKey,
                                                 KeychainHelper.geminiApiKeyKey: geminiKey, KeychainHelper.imageGenerationProviderKey: "gemini"])
        c.check("doctor: OpenAI voice with images on Gemini is a split line, not \"via OpenAI\"",
                Doctor.voiceAndImagesLine(stored: googleVoiceOpenAI) == "voice: via OpenAI; images: via Gemini (Google key)",
                Doctor.voiceAndImagesLine(stored: googleVoiceOpenAI))
        let blankVoice = merged(chatgpt, [KeychainHelper.openAITranscriptionApiKeyKey: "   "])
        c.check("doctor and wizard: a whitespace-only voice slot is no OpenAI key",
                Doctor.openAIKeyLine(stored: blankVoice, pageReading: WebSearchBackend.selection(stored: blankVoice).backend) == .optional
                && SetupWizard.openAIStepMode(stored: blankVoice) == .optionalChatGPT(openRouterKey: false))
        let geminiAndOR = merged(chatgpt, orKey, [KeychainHelper.geminiApiKeyKey: geminiKey, KeychainHelper.imageGenerationProviderKey: "gemini"])
        let onlyGoogle = merged(chatgpt, [KeychainHelper.geminiApiKeyKey: geminiKey, KeychainHelper.imageGenerationProviderKey: "gemini"])
        c.check("wizard: the ChatGPT texts name each route (Gemini keeps images with a Google key; nothing is off that is served)",
                SetupWizard.mediaRouteLines(stored: geminiAndOR) == "  • voice message transcription: gpt-transcribe via OpenRouter\n  • image generation: Gemini, with your Google key\n  • OCR of scanned documents: GPT-6 Luna via OpenRouter"
                && SetupWizard.mediaRouteLines(stored: onlyGoogle) == "  • voice message transcription: off\n  • image generation: Gemini, with your Google key\n  • OCR of scanned documents: off"
                && SetupWizard.mediaRouteLines(stored: merged(chatgpt, orKey)).contains("image generation: GPT Image 2.5 via OpenRouter"))
        c.check("wizard: the summary names the OCR route",
                SetupWizard.ocrSummary(stored: merged(chatgpt, orKey)) == "OCR via OpenRouter" && SetupWizard.ocrSummary(stored: merged(chatgpt, openAIKeys)) == "OCR via OpenAI"
                && SetupWizard.ocrSummary(stored: chatgpt) == "OCR: no key")
    }
}

extension ResponsesSelftest.Checks {
    /// A check whose failure also prints what was seen.
    func check(_ name: String, _ value: Bool, _ detail: String) {
        check(name, value)
        if !value, !detail.isEmpty { print("    → \(detail)") }
    }
}
