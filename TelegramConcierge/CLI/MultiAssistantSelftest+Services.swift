import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only these fixed labels may cross from a failed rotation probe into the
/// parent log. Record the step before a throwing call, even during setup.
struct ServiceProbeFailure: Error {
    enum Phase: String { case setup, initial, rotated, stale, removed, restore, cold }
    enum Step: String {
        case executable, scratch, configRoot, dataRoot, mainRoot, suite, profile
        case readMain, settings, audio, images, documents, prepare, readLocal
        case readinessSeam, unreadyHeaders, unexpectedSend, replace, backend, headers, webKey
        case query, reader, voice, searchResult, transcript, attachment, requestCount
        case searchKey, readerKey, voiceKey, imageKey, imageBody, model, quality, moderation
        case commitState, commitCode, localUnchanged, staleVoice, staleSearch, searchOff, staleImage
        case view, searchStatus, voiceStatus, imageStatus, storedKey
    }

    var phase: Phase = .setup
    var step: Step = .executable

    static func tracks(_ task: String?) -> Bool { task == "consumers" || task == "new" }

    mutating func check(_ step: Step, _ passed: Bool) -> Bool {
        self.step = step
        return passed
    }

    var reply: [String: Any] { ["ok": false, "phase": phase.rawValue, "step": step.rawValue] }

    static func detail(_ reply: [String: Any], cold: Bool) -> String {
        guard let p = reply["phase"] as? String, let phase = Phase(rawValue: p),
              let s = reply["step"] as? String, let step = Step(rawValue: s),
              (phase == .cold) == cold else { return cold ? "cold child" : "hot child" }
        return phase.rawValue + " " + step.rawValue
    }
}

/// Scratch-child fixture. Neither credentials nor requests leave the child.
private enum ServiceFixture {
    typealias K = KeychainHelper
    typealias Store = ProviderAccounts.Store

    static func settings(_ tag: String) -> Store {
        [
            WebSearchBackend.secretsSelectionKey: "openai",
            K.webSearchOpenAIApiKeyKey: "web-" + tag,
            K.webSearchOpenCodeApiKeyKey: "go-" + tag,
            K.openRouterWebSearchModelKey: "web/model-" + tag,
            K.serperApiKeyKey: "search-" + tag, K.jinaApiKeyKey: "reader-" + tag,
            K.keylessSearchKey: "false",
            K.voiceTranscriptionProviderKey: "openai", K.openAITranscriptionApiKeyKey: "voice-" + tag,
            K.imageGenerationProviderKey: "openai", K.openAIImageApiKeyKey: "image-" + tag,
            K.openAIImageModelKey: "fast-" + tag, K.openAIImagePreciseModelKey: "precise-" + tag,
            K.openAIImageQualityKey: tag == "old" ? "low" : "high",
            K.openAIImageOutputFormatKey: "png", K.openAIImageModerationKey: "low",
            K.geminiApiKeyKey: "gemini-" + tag, K.geminiImageModelKey: "drawing-" + tag,
            K.geminiImageInputCostPerMillionTokensUSDKey: "2",
            K.geminiImageOutputTextCostPerMillionTokensUSDKey: "8",
            K.geminiImageOutputImageCostPerMillionTokensUSDKey: "80"
        ]
    }

    static func services(_ store: Store) -> Store {
        store.filter { ProviderAccounts.serviceKeys.contains($0.key) }
    }

    static func replace(_ values: Store, in root: URL) throws {
        try PrivateStorage.writeAtomically(JSONEncoder().encode(values),
                                           to: root.appendingPathComponent("secrets.json"), mode: 0o600)
    }

    static func privateSettings() -> Store {
        var settings = Self.settings("old")
        settings[K.webSearchOpenAIApiKeyKey] = "private-web"
        settings[K.jinaApiKeyKey] = nil
        settings[K.serperApiKeyKey] = nil
        settings[K.openAITranscriptionApiKeyKey] = nil
        settings[K.imageGenerationProviderKey] = "gemini"
        settings[K.geminiApiKeyKey] = nil
        return settings
    }

    @MainActor
    static func createAssistants() async throws -> Bool {
        guard AssistantProfile.isDefault else { return false }
        typealias Request = AssistantControl.CreateRequest
        let standard = Request(profile: "standard", displayName: "Standard")
        let copy = Request(profile: "legacy", displayName: "Legacy", botToken: S4FakeBotAPI.token(8103), copyKeys: true)
        let disabled = Request(profile: "disabled", displayName: "Disabled", inheritance: .disabled)
        let optOut = Request(profile: "optout", displayName: "Optout", copyKeys: false)
        guard standard.copyKeys, copy.copyKeys, !disabled.copyKeys, !optOut.copyKeys else { return false }
        for request in [standard, copy, disabled, optOut] {
            try await AssistantControl.create(request)
        }

        let api = S4FakeBotAPI()
        api.tokens[8104] = S4FakeBotAPI.token(8104)
        api.tokens[8105] = S4FakeBotAPI.token(8105)
        let oldTransport = TelegramBotService.transportOverrideForTesting
        let oldStart = AssistantControl.startOverride
        TelegramBotService.transportOverrideForTesting = { api.handle($0) }
        AssistantControl.startOverride = { _ in "started" }
        defer {
            TelegramBotService.transportOverrideForTesting = oldTransport
            AssistantControl.startOverride = oldStart
        }
        var env = MenuEnvironment()
        env.assistants.cards = { _ in [] }
        let menu = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
        let on = try await menu.performAssistantAction("assistant_add",
            ["name": "Browser", "copy_keys": true, "token": S4FakeBotAPI.token(8104)], checkpoint: {})
        let off = try await menu.performAssistantAction("assistant_add",
            ["name": "Unchecked", "copy_keys": false], checkpoint: {})
        guard on?.0 == true, off?.0 == true else { return false }

        let manager = ConversationManager()
        try ManagedBots.savePending(.init(requestId: 1, managerBotId: api.managerId, ownerId: 424242,
            name: "Managed", profileId: "managed", suggestedUsername: "managed_bot",
            createdAt: Date(timeIntervalSince1970: 1_790_000_000), phase: .claimed, botId: 8105, botUsername: "managed_bot"))
        guard manager.startManagedBotCreationIfPossible(), let task = manager.managedBotCreationTask else { return false }
        await task.value
        return ManagedBots.loadPending() == nil && ManagedBots.loadKnown().bots["8105"]?.profile == "managed"
    }

    // A bootstrap may include only the bot reserved by this provisional add.
    static func rejectsInvalidBot() throws -> Bool {
        guard AssistantProfile.isDefault else { return false }
        let pending = try ProfileProvisioning.beginAdd(name: "probe", displayName: "Probe",
                                                      homeFolder: LandingZone.defaultExtraHome("probe"))
        defer { pending.rollback() }
        let main = try K.strictSnapshot()
        let choices = ProfileProvisioning.copyableSecrets(from: main, bootstrap: true)
        var secrets = try ProviderAccounts.compact(choices, main: main, inherit: true, bootstrap: true)
        secrets[K.assistantNameKey] = "Probe"
        let token = S4FakeBotAPI.token(8106)
        func refused(_ bot: Store) -> Bool {
            let payload: [String: Any] = ["account_basis": SettingsDigest.ofStore(main), "secrets": secrets, "reserved_bot": bot]
            do {
                try pending.initialize(payload, executable: AssistantControl.executable)
                return false
            } catch {
                let file = AssistantProfile.extraConfigRoot("probe").appendingPathComponent("secrets.json")
                return !FileManager.default.fileExists(atPath: file.path)
            }
        }
        guard refused([K.telegramBotTokenKey: token]) else { return false }
        let tx = try AssistantRegistry.begin(profile: "probe", kind: .bot, rawValue: token, provisioningOp: pending.op)
        defer { tx.abort() }
        return refused([K.telegramBotTokenKey: S4FakeBotAPI.token(8107)])
            && refused([K.telegramBotTokenKey: token, K.assistantNameKey: "Other"])
    }

    @MainActor
    static func consumers(_ failure: inout ServiceProbeFailure) async throws -> Bool {
        guard failure.check(.profile, AssistantProfile.selectedName == "fresh") else { return false }
        let main = ProviderAccounts.mainRoot
        failure.step = .readMain
        let original = try ProviderAccounts.read(main)
        guard failure.check(.settings, services(original) == settings("new")) else { return false }
        let audio = StoragePaths.dataRoot.appendingPathComponent("fixture.m4a")
        failure.step = .audio
        try Data("audio".utf8).write(to: audio)
        for dir in ["images", "documents"] {
            failure.step = dir == "images" ? .images : .documents
            try PrivateStorage.ensureDirectory(StoragePaths.dataRoot.appendingPathComponent(dir, isDirectory: true))
        }
        let recorder = MediaRoutingSelftest.Recorder { request in
            switch request.url?.path {
            case "/search": return (200, Data(#"{"organic":[]}"#.utf8))
            case "/v1/audio/transcriptions": return (200, Data(#"{"text":"fixture transcript"}"#.utf8))
            case "/v1/images/generations":
                return (200, Data(#"{"data":[{"b64_json":"\#(MediaRoutingSelftest.pngBase64)"}]}"#.utf8))
            default: return (200, Data("page".utf8))
            }
        }
        let executor = ToolExecutor(outputMode: .subagent)
        let web = executor.webOrchestrator
        await web.configure(openRouterKey: "stale", serperKey: "stale", jinaKey: "stale")
        await OpenAIImageService.shared.configure(apiKey: "stale", model: "stale")
        let voice = ToolCall(id: "voice", type: "function", function: FunctionCall(
            name: "transcribe_media", arguments: #"{"path":"\#(audio.path)"}"#))
        let draw = ToolCall(id: "draw", type: "function", function: FunctionCall(
            name: "generate_image", arguments: #"{"prompt":"fixture","engine":"precise"}"#))
        failure.step = .prepare
        let prepared = try await SettingsCapture.prepareThrowing(origin: "wizard", label: "image option") {
            try K.save(key: K.openAIImageModerationKey, value: "auto")
        }.change
        failure.step = .readLocal
        let before = try ProviderAccounts.read(StoragePaths.configRoot)
        return try await KeyedHTTP.$serviceTransportForTesting.withValue(recorder.transport) {
            // Service keys alone do not configure a main model. The ordinary
            // ephemeral lane must still refuse this profile before dispatch.
            guard failure.check(.readinessSeam, ProviderReadiness.backstopSettingsForTesting == nil) else { return false }
            failure.step = .unreadyHeaders
            do {
                _ = try await web.requestHeaders(for: .openai, url: Endpoints.openaiResponses, lane: .ephemeral(UUID()))
                return false
            } catch is ProviderNotReady {}
            guard failure.check(.unexpectedSend, recorder.requests.isEmpty) else { return false }

            for tag in ["new", "next"] {
                failure.phase = tag == "new" ? .initial : .rotated
                if tag == "next" {
                    // Simulate another process replacing the computer store
                    // while this executor, its children and actor caches live.
                    failure.step = .replace
                    try replace(original.merging(settings(tag)) { _, v in v }, in: main)
                }
                let offset = recorder.requests.count
                guard failure.check(.backend, WebSearchBackend.active == .openai) else { return false }
                let headers: [String: String]
                do {
                    // Supply a keyless local model only to the readiness check.
                    // Web credentials still come from the current profile view.
                    ASFixtures.ensureReadyStore()
                    defer { ProviderReadiness.backstopSettingsForTesting = nil }
                    failure.step = .headers
                    headers = try await web.requestHeaders(for: .openai, url: Endpoints.openaiResponses, lane: .ephemeral(UUID()))
                }
                guard failure.check(.webKey, headers["Authorization"] == "Bearer web-" + tag) else { return false }
                guard failure.check(.readinessSeam, ProviderReadiness.backstopSettingsForTesting == nil) else { return false }
                failure.step = .query
                let search = try await web.executeWebQuery(queries: ["fixture"])
                failure.step = .reader
                _ = try await web.fetchWithJinaReader(originalURL: "https://example.invalid/page")
                failure.step = .voice
                let transcript = try await executor.execute(voice)
                let image = await executor.executeGenerateImage(draw)
                let sent = Array(recorder.requests.dropFirst(offset))
                guard failure.check(.searchResult, search.failures.isEmpty),
                      failure.check(.transcript, transcript.content.contains("fixture transcript")),
                      failure.check(.attachment, !image.fileAttachments.isEmpty),
                      failure.check(.requestCount, sent.count == 4),
                      failure.check(.searchKey, sent[0].value(forHTTPHeaderField: "X-API-KEY") == "search-" + tag),
                      failure.check(.readerKey, sent[1].value(forHTTPHeaderField: "Authorization") == "Bearer reader-" + tag),
                      failure.check(.voiceKey, sent[2].value(forHTTPHeaderField: "Authorization") == "Bearer voice-" + tag),
                      failure.check(.imageKey, sent[3].value(forHTTPHeaderField: "Authorization") == "Bearer image-" + tag)
                else { return false }
                failure.step = .imageBody
                guard let body = try JSONSerialization.jsonObject(with: sent[3].httpBody ?? Data()) as? [String: Any],
                      failure.check(.model, body["model"] as? String == "precise-" + tag),
                      failure.check(.quality, body["quality"] as? String == "high"),
                      failure.check(.moderation, body["moderation"] as? String == "low") else { return false }
            }
            failure.phase = .stale
            let host = OfflineAgentEditHost()
            let writer = SettingsWriter(host: host)
            let result = await writer.commit(prepared, policy: .immediate)
            withExtendedLifetime(host) {}
            guard failure.check(.commitState, result.state == .refused),
                  failure.check(.commitCode, result.code == "conflict") else { return false }
            failure.step = .readLocal
            let after = try ProviderAccounts.read(StoragePaths.configRoot)
            guard failure.check(.localUnchanged, after == before) else { return false }

            let count = recorder.requests.count
            let stale = try? await OpenAITranscriptionService.shared.transcribeAudioFile(url: audio, apiKey: "voice-new")
            guard failure.check(.staleVoice, stale == nil),
                  failure.check(.staleSearch, (try? WebAuthorization.serper.validate(recorder.requests[0])) == nil)
            else { return false }
            failure.phase = .removed
            var removed = original.filter { !ProviderAccounts.serviceKeys.contains($0.key) }
            removed[K.keylessSearchKey] = "false"
            failure.step = .replace
            try replace(removed, in: main)
            guard failure.check(.searchOff, KeylessSearchSwitch.current() == .none) else { return false }
            _ = try? await web.executeWebQuery(queries: ["disabled"])
            _ = try? await executor.execute(voice)
            _ = await executor.executeGenerateImage(draw)
            let staleImage = try? await OpenAIImageService.shared.generateImage(prompt: "disabled")
            guard failure.check(.staleImage, staleImage == nil),
                  failure.check(.requestCount, recorder.requests.count == count) else { return false }
            failure.phase = .restore
            failure.step = .replace
            try replace(original, in: main)
            return failure.check(.settings, services(K.loadSnapshot()) == settings("new"))
        }
    }
}

extension SharedLoginProbeCommand {
    @MainActor
    static func servicesProbe(_ task: String) async throws -> Bool {
        var failure = ServiceProbeFailure()
        guard ServiceProbeFailure.tracks(task) else {
            return try await servicesProbe(task, failure: &failure)
        }
        if task == "new" { failure.phase = .cold }
        // A throw and a failed comparison both fail the same parent check.
        // Discard the underlying error here, before the command can print it.
        guard (try? await servicesProbe(task, failure: &failure)) == true else { throw failure }
        return true
    }

    @MainActor
    private static func servicesProbe(_ task: String, failure: inout ServiceProbeFailure) async throws -> Bool {
        typealias K = KeychainHelper
        typealias F = ServiceFixture
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        let root = executable.deletingLastPathComponent()
        guard failure.check(.executable, executable.lastPathComponent == ProfileHarness.exeName),
              failure.check(.scratch, root.lastPathComponent.hasPrefix("briglia-pst-")),
              failure.check(.configRoot, StoragePaths.configRoot.path.hasPrefix(root.path + "/")),
              failure.check(.dataRoot, StoragePaths.dataRoot.path.hasPrefix(root.path + "/")),
              failure.check(.mainRoot, ProviderAccounts.mainRoot.path.hasPrefix(root.path + "/")),
              failure.check(.suite, ProcessInfo.processInfo.environment[Prefs.testSuitePrefixKey] == ProfileHarness.suitePrefix)
        else { return false }
        switch task {
        case "solo":
            let status = try ProviderAccounts.serviceStatus(.voice)
            return !ProviderAccounts.enabled && status.scope == .standalone && F.services(K.loadSnapshot()) == F.settings("old")
        case "create":
            try await AssistantControl.create(.init(profile: "fresh", displayName: "Fresh"))
            return true
        case "creation-modes": return try await F.createAssistants()
        case "invalid-bot": return try F.rejectsInvalidBot()
        case "old", "new":
            failure.step = .view
            let view = try ProviderAccounts.view()
            guard failure.check(.settings, F.services(view.store) == F.settings(task)),
                  CredentialCatalog.Service.allCases.allSatisfy({ service in
                      let step: ServiceProbeFailure.Step
                      switch service {
                      case .search: step = .searchStatus
                      case .voice: step = .voiceStatus
                      case .images: step = .imageStatus
                      }
                      return failure.check(step, view.status(for: service) == .init(scope: .inherited, readiness: .configured))
                  }) else { return false }
            return failure.check(.storedKey, WebSearchBackend.storedKey(for: .opencode) == "go-" + task)
        case "disabled":
            let view = try ProviderAccounts.view()
            return F.services(view.store).isEmpty && CredentialCatalog.Service.allCases.allSatisfy {
                view.status(for: $0).scope == .disabled
            }
        case "free-search":
            KeylessSearchSwitch.environmentOverrideForTesting = [:]
            defer { KeylessSearchSwitch.environmentOverrideForTesting = nil }
            guard try ProviderAccounts.serviceStatus(.search).scope == .computer else { return false }
            try K.saveBatch([K.serperApiKeyKey: nil, K.keylessSearchKey: "true"])
            return KeylessSearchSwitch.current() == .parallelKeyless
        case "free-inherited", "free-private":
            KeylessSearchSwitch.environmentOverrideForTesting = [:]
            defer { KeylessSearchSwitch.environmentOverrideForTesting = nil }
            let status = try ProviderAccounts.serviceStatus(.search)
            if task == "free-private" { return status.scope == .privateOverride && KeylessSearchSwitch.current() == .none }
            return status.scope == .inherited && KeylessSearchSwitch.current() == .parallelKeyless
        case "private":
            let view = try ProviderAccounts.view()
            return F.services(view.store) == F.privateSettings()
                && CredentialCatalog.Service.allCases.allSatisfy {
                    view.status(for: $0) == .init(scope: .privateOverride, readiness: .unavailable)
                } && KeylessSearchSwitch.current() == .none
        case "legacy-pref":
            Prefs.store.set("opencode", forKey: WebSearchBackend.selectionKey)
            return Prefs.store.synchronize()
        case "pref":
            let status = try ProviderAccounts.serviceStatus(.search)
            return status.scope == .privateOverride && WebSearchBackend.configured == .opencode
                && WebSearchBackend.storedKey(for: .opencode) == "go-old"
                && MediaRouting.transcription.key == "voice-new"
        case "rotate", "interrupt", "fail":
            if task == "interrupt" {
                PrivateStorage.failPostRenameBarrierForTesting = { $0.hasSuffix("/equal/secrets.json") }
            }
            K._testFailWrites = task == "fail"
            defer { K._testFailWrites = false; PrivateStorage.failPostRenameBarrierForTesting = nil }
            do {
                try K.transaction { $0.merge(F.settings(task == "fail" ? "lost" : "new")) { _, v in v } }
                return task == "rotate"
            } catch {
                return task != "rotate" && K.load(key: K.openAIImageApiKeyKey) == (task == "fail" ? "image-new" : "image-old")
            }
        case "broken":
            guard (try? ProviderAccounts.serviceStatus(.images)) == nil,
                  F.services(K.loadSnapshot()).isEmpty, KeylessSearchSwitch.current() == .none,
                  MediaRouting.transcription.key.isEmpty else { return false }
            do { try K.save(key: K.serperApiKeyKey, value: "lost"); return false }
            catch { return true }
        case "consumers": return try await F.consumers(&failure)
        case "override":
            try K.save(key: K.openAIImageApiKeyKey, value: "private-image")
            return try ProviderAccounts.serviceStatus(.images).scope == .privateOverride
        case "edit":
            let raw = try ProviderAccounts.read(StoragePaths.configRoot)
            var edited = raw
            edited[K.imageGenerationProviderKey] = "gemini"
            edited[K.geminiApiKeyKey] = "changed"
            edited[K.webSearchOpenAIApiKeyKey] = "rotated"
            edited[K.openAITranscriptionApiKeyKey] = nil
            let applied = await SettingsAgentEdit.commit(originalText: try ProviderAccounts.encoded(raw),
                                                         updatedText: try ProviderAccounts.encoded(edited))
            guard case .applied = applied else { return false }
            var stale = raw
            stale[K.openAIImageQualityKey] = "medium"
            let attempt = await SettingsAgentEdit.commit(originalText: try ProviderAccounts.encoded(raw),
                                                         updatedText: try ProviderAccounts.encoded(stale))
            guard case .refused = attempt else { return false }
            return true
        case "edited":
            return MediaRouting.imageBackend == .openAI && K.load(key: K.openAIImageApiKeyKey) == "private-image"
                && K.load(key: K.geminiApiKeyKey) == "gemini-new" && MediaRouting.transcription.key.isEmpty
                && WebSearchBackend.storedKey(for: .openai) == "rotated"
        case "gemini":
            let recorder = MediaRoutingSelftest.Recorder { _ in
                (200, Data(#"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"AQ=="}}]}}]}"#.utf8))
            }
            await GeminiImageService.shared.configure(apiKey: "stale")
            return try await KeyedHTTP.$serviceTransportForTesting.withValue(recorder.transport) {
                let image = try await GeminiImageService.shared.generateImage(prompt: "fixture")
                guard let url = recorder.requests.first?.url else { return false }
                return image.data == Data([1]) && url.path.contains("drawing-new")
                    && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "changed"
            }
        default: return false
        }
    }
}

extension ProfileHarness {
    func servicesSection() throws {
        typealias F = ServiceFixture
        typealias K = KeychainHelper
        var rotationFailure = ""
        func probe(_ name: String?, _ task: String) -> Bool {
            let reply = sharedProbe(name, "services", task, extraEnv: [KeylessSearchSwitch.environmentKey: "0"])
            let ok = reply["ok"] as? Bool == true
            if !ok, ServiceProbeFailure.tracks(task) {
                rotationFailure = ServiceProbeFailure.detail(reply, cold: task == "new")
            }
            return ok
        }
        func folder(_ name: String) -> URL { AssistantProfile.extraConfigRoot(name, environment: env) }
        let old = F.settings("old")
        check("catalogue includes every service setting", ProviderAccounts.serviceKeys == Set(old.keys))
        var borrowing = old
        borrowing[K.webSearchOpenAIApiKeyKey] = nil
        borrowing[K.serperApiKeyKey] = "private"
        let borrowed = try ProviderAccounts.compact(borrowing, main: old)
        var rotatedVoice = old
        rotatedVoice[K.openAITranscriptionApiKeyKey] = "replacement"
        let following = try ProviderAccounts.extra(borrowed, main: rotatedVoice)
        check("private web selection follows a rotation of its original borrowed account",
              WebSearchBackend.storedKey(for: .openai, snapshot: following.store) == "replacement")
        rotatedVoice[K.openAITranscriptionApiKeyKey] = nil
        let unavailable = try ProviderAccounts.extra(borrowed, main: rotatedVoice)
        check("losing that account does not select the image or main web key",
              WebSearchBackend.storedKey(for: .openai, snapshot: unavailable.store).isEmpty)
        let privateRaw = try ProviderAccounts.compact(F.privateSettings(), main: old)
        let privateView = try ProviderAccounts.extra(privateRaw, main: F.privateSettings())
        let saved = try privateView.physical(privateView.store)
        let stillPrivate = try ProviderAccounts.extra(saved, main: old)
        check("a temporarily identical payer cannot erase a private override", F.services(stillPrivate.store) == F.privateSettings())
        let blank = try ProviderAccounts.compact([:], main: [:], inherit: true)
        let later = try ProviderAccounts.extra(blank, main: old)
        check("first configuration reaches workers created while unconfigured", F.services(later.store) == old)
        let noCopy = try ProviderAccounts.compact([:], main: old)
        let disabled = try ProviderAccounts.extra(noCopy, main: old)
        check("disabled service bindings ignore additions", F.services(disabled.store).isEmpty)
        // 0.2.86 writes a typed key straight into the file. Before, that
        // made the whole file unreadable for this version, for good.
        var typed = blank
        typed[K.openAIImageApiKeyKey] = "typed"
        let ownImages = try ProviderAccounts.extra(typed, main: old)
        check("a key in the assistant's own file is its own", ownImages.needsMigration
              && ownImages.store[K.openAIImageApiKeyKey] == "typed" && ownImages.status(for: .images).scope == .privateOverride
              && ownImages.status(for: .voice).scope == .inherited)
        var bootstrapRaw = try ProviderAccounts.compact(old, main: old, inherit: true, bootstrap: true)
        bootstrapRaw[K.openAIImageApiKeyKey] = "stale"
        let bootView = try ProviderAccounts.extra(bootstrapRaw, main: F.settings("next"))
        check("bootstrap fields are never authority", bootView.needsMigration && F.services(bootView.store) == F.settings("next"))
        var main = old
        main[K.assistantNameKey] = "First"
        main[K.openRouterToolSpendLimitDailyUSDKey] = "5"
        main[K.agentMailApiKeyKey] = "mail"
        main[K.phoneLinkKeyKey] = "link"
        main[K.phoneAppEnabledKey] = "true"
        main[K.serviceKeyPrefix + "TEST"] = "deployment"
        main[K.structuredUserContextKey] = "personal"
        try writeDefaultSecrets(main)
        check("standalone has no new binding or mutation", probe(nil, "solo") && (try? ProviderAccounts.read(machineStoreDir)) == main)
        guard probe(nil, "create") else { check("fresh creation", false); return }
        let fresh = extraSecrets("fresh")
        check("new worker inherits the full service set without storing it", probe("fresh", "old")
              && fresh[ProviderAccounts.bindingKey] != nil && F.services(fresh).isEmpty
              && Set(fresh.keys).isDisjoint(with: Set(main.keys).subtracting([K.assistantNameKey])))
        check("no-copy remains disabled", ensureExtra("off", display: "Off") && probe("off", "disabled"))
        guard ensureExtra("equal", display: "Equal"), ensureExtra("different", display: "Different"),
              ensureExtra("prior", display: "Prior"), ensureExtra("pref", display: "Pref") else {
            check("legacy profiles", false); return
        }
        try F.replace(old, in: folder("equal"))
        try F.replace(F.privateSettings(), in: folder("different"))
        var withPref = old
        withPref[WebSearchBackend.secretsSelectionKey] = nil
        try F.replace(withPref, in: folder("pref"))
        check("store the legacy backend only in its own suite", probe("pref", "legacy-pref"))

        // Construct the exact pre-service layout, including local keys.
        var prior = old
        let key = ProviderAccounts.bindingKey
        guard let encoded = fresh[key] else { check("binding present", false); return }
        var originalBindings = try ProviderAccounts.decodeBindings(encoded)
        originalBindings.services = nil
        originalBindings.serviceVersion = nil
        originalBindings.fallback = nil
        prior[key] = try ProviderAccounts.encoded(originalBindings)
        try F.replace(prior, in: folder("prior"))
        check("provider-only store projects before conversion", probe("prior", "old"))
        let bootstrap = run(["profiles", "add", "copy", "--name", "Copy", "--copy-keys",
                             "--home", root.appendingPathComponent("home-copy").path])
        check("explicit copy retains a nonauthoritative bootstrap", bootstrap.status == 0
              && F.services(extraSecrets("copy")) == old && probe("copy", "old"))
        let originalMain = try ProviderAccounts.read(machineStoreDir)
        for bad in [encoded.replacingOccurrences(of: "\"services\"", with: "\"unknown\""),
                    encoded.replacingOccurrences(of: "\"serviceVersion\"", with: "\"otherVersion\""),
                    encoded.replacingOccurrences(of: "\"voice\"", with: "\"unknown\""),
                    encoded.replacingOccurrences(of: "\"scope\"", with: "\"unrecognized\""),
                    #"{"services":null}"#, "{"] {
            var damaged = fresh
            damaged[key] = bad
            try F.replace(damaged, in: folder("prior"))
            check("invalid bindings refuse migration and edits, and the file stays as it is",
                  probe("prior", "broken") && extraSecrets("prior") == damaged
                  && (try? ProviderAccounts.read(machineStoreDir)) == originalMain)
        }
        // Before, one such file kept the first assistant from saving any
        // key. Now only its own assistant waits.
        let files = ["equal", "different", "pref", "copy"].map { ($0, extraSecrets($0)) }
        check("the others don't wait for it", probe(nil, "rotate") && probe("equal", "new")
              && extraSecrets("prior")[key] == "{")
        // The next checks start from the files as they were.
        try F.replace(originalMain, in: machineStoreDir)
        for (name, values) in files { try F.replace(values, in: folder(name)) }
        try F.replace(prior, in: folder("prior"))
        check("interrupted conversion cannot publish the new payer", probe(nil, "interrupt")
              && probe("equal", "old") && probe("different", "private"))
        check("retry migrates offline legacy and provider-only peers before rotation", probe(nil, "rotate")
              && probe("equal", "new") && probe("prior", "new") && probe("fresh", "new")
              && probe("copy", "new") && probe("different", "private") && probe("pref", "pref")
              && probe("off", "disabled"))
        for name in ["equal", "prior", "fresh", "copy"] {
            check("no local service material remains for " + name, F.services(extraSecrets(name)).isEmpty)
        }
        let rotated = try ProviderAccounts.read(machineStoreDir)
        let different = extraSecrets("different")
        var damaged = different
        damaged[K.webSearchOpenAIApiKeyKey] = nil
        try F.replace(damaged, in: folder("different"))
        // 0.2.86 can remove a key without touching the note.
        let lost = try ProviderAccounts.extra(damaged, main: rotated)
        check("a removed private key never falls back to the first assistant's",
              WebSearchBackend.storedKey(for: .openai, snapshot: lost.store).isEmpty)
        try F.replace(different, in: folder("different"))
        damaged = rotated
        damaged[K.keylessSearchKey] = "invalid"
        try F.replace(damaged, in: machineStoreDir)
        check("malformed main blocks shared and private dispatch", probe("fresh", "broken") && probe("different", "broken"))
        try F.replace(rotated, in: machineStoreDir)
        check("failed saves leave main and local files unchanged",
              probe(nil, "fail") && probe("fresh", "fail") && (try? ProviderAccounts.read(machineStoreDir)) == rotated
              && extraSecrets("fresh") == fresh)
        check("hot executor and cold reader see rotation, stale mutations and removed credentials",
              probe("fresh", "consumers") && probe("fresh", "new"), rotationFailure)
        check("private image edit pins sibling options and other services keep following",
              probe("fresh", "override") && probe(nil, "edit") && probe("fresh", "edited")
              && probe("equal", "gemini") && probe("different", "private"))
        let beforeDeletion = try ProviderAccounts.read(machineStoreDir)
        check("deleting an override keeps computer services",
              run(["profiles", "remove", "fresh", "--yes", "--no-export"]).status == 0
              && (try? ProviderAccounts.read(machineStoreDir)) == beforeDeletion && probe("equal", "gemini"))
        check("removing Serper and enabling free search respects an old explicit opt-out",
              probe(nil, "free-search") && probe("equal", "free-inherited") && probe("different", "free-private"))
        try creationModes()
    }

    private func creationModes() throws {
        typealias F = ServiceFixture
        typealias K = KeychainHelper
        let h = try ProfileHarness(only: "services")
        defer { h.cleanup() }
        defer { h.purgeProfileDomains() }
        // The manager installs its balance monitor. Use only accounts
        // without balance polling and keep the phone transport off.
        var old = F.settings("old")
        old[K.serperApiKeyKey] = nil
        old[K.jinaApiKeyKey] = nil
        var main = old
        main[K.assistantNameKey] = "First"
        let account = ProviderProfiles.openaiApiKeyKey
        let model = ProviderProfiles.openaiModelKey
        main[account] = "original-account"
        main[model] = "vendor/model"
        main[K.telegramBotTokenKey] = S4FakeBotAPI.token(7_000_000_001)
        main[K.telegramChatIdKey] = "424242"
        main[K.phoneLinkKeyKey] = "personal-link"
        main[K.agentMailApiKeyKey] = "personal-mail"
        main[K.agentMailInboxAddressKey] = "first@example.invalid"
        main[K.structuredUserContextKey] = "personal-context"
        try h.writeDefaultSecrets(main)
        check("bootstrap refuses an unreserved bot, a different bot and non-bot fields",
              h.sharedProbe(nil, "services", "invalid-bot")["ok"] as? Bool == true
              && !FileManager.default.fileExists(atPath: AssistantProfile.extraConfigRoot("probe", environment: h.env).path))
        let offline = [PhoneExperiment.key: "0", "BRIGLIA_TELEGRAM_API_BASE": "http://127.0.0.1:9/bot"]
        check("creation modes preserve the copyKeys projection and finish managed setup",
              h.sharedProbe(nil, "services", "creation-modes", extraEnv: offline)["ok"] as? Bool == true)

        var rotated = main.merging(F.settings("next")) { _, value in value }
        rotated[account] = "next-account"
        func matches(_ name: String, inherit: Bool, bootstrap: Bool = false) -> Bool {
            let raw = h.extraSecrets(name)
            guard let view = try? ProviderAccounts.extra(raw, main: rotated),
                  raw[ProviderAccounts.bindingKey] != nil, view.bindings?.bootstrap == bootstrap,
                  view.needsMigration == bootstrap, h.registryDoc()?.record(name)?.state == "active",
                  F.services(raw) == (bootstrap ? old : [:]),
                  raw[account] == (bootstrap ? "original-account" : nil),
                  raw[model] == (inherit ? "vendor/model" : nil),
                  view.store[account] == (inherit ? "next-account" : nil),
                  F.services(view.store) == (inherit ? F.settings("next") : [:]) else { return false }
            return CredentialCatalog.Service.allCases.allSatisfy {
                view.status(for: $0).scope == (inherit ? .inherited : .disabled)
            }
        }
        check("default creation follows rotations without local keys", matches("standard", inherit: true))
        check("explicit copy with a bot keeps only a nonauthoritative bootstrap",
              matches("legacy", inherit: true, bootstrap: true)
              && h.extraSecrets("legacy")[K.telegramBotTokenKey] == S4FakeBotAPI.token(8103))
        check("disabled and explicit false leave accounts and services off",
              matches("disabled", inherit: false) && matches("optout", inherit: false))
        check("browser copy_keys inherits without copies and respects opt-out",
              matches("browser", inherit: true) && matches("unchecked", inherit: false)
              && h.extraSecrets("browser")[K.telegramBotTokenKey] == S4FakeBotAPI.token(8104)
              && h.extraSecrets("browser")[K.telegramChatIdKey] == "424242")
        let managed = h.extraSecrets("managed")
        check("managed creation inherits without copies and pairs its own bot",
              matches("managed", inherit: true) && managed[K.telegramBotTokenKey] == S4FakeBotAPI.token(8105)
              && managed[K.telegramChatIdKey] == "424242" && managed[K.telegramBotUsernameKey] == "managed_bot"
              && managed[K.assistantGreetingPendingKey] == "true")
        let rows = h.registryDoc()?.records ?? []
        let first = rows.first { $0.name == AssistantProfile.defaultName }
        let separate = rows.filter { $0.name != AssistantProfile.defaultName }.allSatisfy { row in
            let raw = h.extraSecrets(row.name)
            let paired = row.name == "browser" || row.name == "managed"
            return raw[K.assistantNameKey] == row.displayName && raw[K.phoneLinkKeyKey] == nil
                && raw[K.agentMailApiKeyKey] == nil && raw[K.agentMailInboxAddressKey] == nil
                && raw[K.structuredUserContextKey] == nil && raw[K.telegramBotTokenKey] != main[K.telegramBotTokenKey]
                && raw[K.telegramChatIdKey] == (paired ? "424242" : nil) && row.inbox.current == nil
        }
        check("creation preserves the first store and keeps personal identities separate",
              (try? ProviderAccounts.read(h.machineStoreDir)) == main && rows.count == 8 && separate
              && first?.bot.current == AssistantRegistry.digest(.bot, main[K.telegramBotTokenKey] ?? "")
              && first?.inbox.current == AssistantRegistry.digest(.inbox, main[K.agentMailInboxAddressKey] ?? ""))
        let partial = [ProviderProfiles.customApiKeyKey: "unfinished"]
        check("inheritance leaves an unbound endpoint key behind",
              ProfileProvisioning.copyableSecrets(from: partial)[ProviderProfiles.customApiKeyKey] == nil)
    }
}
