import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Facts about this install read from stored state only, for `setup-api
/// discover` and (where the running assistant cannot say more) for
/// `host_status`. Every function here is a pure read: nothing is created,
/// migrated or written, no program is run, and no lock is held longer than
/// one probe. A value that cannot be read is `.notKnown`, never zero, false
/// or empty.
enum HostStoredState {
    /// The JSON word for a value that could not be read.
    static let notKnown = "not_known"

    static func json<T>(_ stored: HostStored<T>, absent: Any) -> Any {
        switch stored {
        case .value(let v): return v
        case .absent: return absent
        case .notKnown: return notKnown
        }
    }

    /// The settings store's file.
    static var settingsFile: URL { StoragePaths.configRoot.appendingPathComponent("secrets.json") }

    /// One read of the settings store with the three outcomes kept apart:
    /// only a confirmed "no such file" is an empty store; a folder that
    /// cannot be searched, a file that cannot be read and a file that does
    /// not decode are all not known.
    static func settings() -> HostStored<[String: String]> {
        if ProviderAccounts.enabled {
            guard let store = try? ProviderAccounts.view().storeWithStoredProfile else { return .notKnown }
            return .value(store)
        }
        switch HostFiles.read(settingsFile) {
        case .absent: return .value([:])
        case .notKnown: return .notKnown
        case .value(let data):
            guard let store = try? JSONDecoder().decode([String: String].self, from: data) else { return .notKnown }
            return .value(store)
        }
    }

    static func nonEmpty(_ store: [String: String], _ key: String) -> String? {
        guard let v = store[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    static func telegramConfigured(_ store: [String: String]) -> Bool {
        nonEmpty(store, KeychainHelper.telegramBotTokenKey) != nil && nonEmpty(store, KeychainHelper.telegramChatIdKey) != nil
    }

    /// The active provider profile, when it is set up, decided from `store`
    /// alone (the one snapshot the caller read) and the sign-in files; no
    /// second read of the settings is behind it. A store that still names
    /// a provider only in the form older versions wrote is not known
    /// (telling needs the migration, which a read does not run).
    static func provider(_ store: [String: String]) -> HostStored<ProviderProfiles.Profile> {
        if let raw = nonEmpty(store, ProviderProfiles.activeProfileKey) {
            guard let profile = ProviderProfiles.Profile(rawValue: raw) else { return .notKnown }
            // The ChatGPT sign-in lives in files of its own, on either
            // route: files that cannot be read say nothing about whether
            // the user is signed in. Each is read once, and the answer is
            // made of that read.
            if profile == .chatgpt {
                let value: (String) -> String? = { nonEmpty(store, $0) }
                // Which sign-in files are this assistant's (the computer's,
                // or an extra assistant's own) is in the same snapshot.
                let directory = SubscriptionSharing.storeDirectory(stored: store)
                do {
                    let configured: Bool
                    if nonEmpty(store, ChatGPTRoute.routeKey) == "siwc" {
                        configured = try SIWCSelection.configuredOrThrow(SIWCSelection.selectionSnapshot(load: value),
                                                                         store: SIWCStore(directory: directory))
                    } else {
                        let login = try SubscriptionAuthStore(directory: directory).read()
                        // Whether several assistants are set up can decide
                        // it: read once, here, as this reply reports it.
                        // When it cannot be read, an answer that depends
                        // on it is not known.
                        let single = ProviderProfiles.chatgptLoginConfigured(login, value: value, stored: store, multi: false)
                        let several = ProviderProfiles.chatgptLoginConfigured(login, value: value, stored: store, multi: true)
                        if single == several {
                            configured = single
                        } else {
                            switch registryPresent() {
                            case .value(let present): configured = present ? several : single
                            case .absent, .notKnown: return .notKnown
                            }
                        }
                    }
                    return configured ? .value(profile) : .absent
                } catch {
                    return .notKnown
                }
            }
            return ProviderProfiles.keysConfigured(profile, value: { nonEmpty(store, $0) }) ? .value(profile) : .absent
        }
        return nonEmpty(store, KeychainHelper.llmProviderKey) == nil ? .absent : .notKnown
    }

    /// Validate the active runtime against the profile on one snapshot.
    /// Both the picker and host display use this after checking the profile.
    /// Never re-read login files, reconcile servers or probe an endpoint here.
    static func effectiveModel(_ profile: ProviderProfiles.Profile, _ store: [String: String],
                               server: ProviderServers.Server? = nil) -> String? {
        let raw = store[KeychainHelper.llmProviderKey]
        let model: String
        switch profile {
        case .openrouter:
            // Older stored installs can name just the native profile. Its
            // single model slot is unambiguous absent a competing runtime.
            guard LLMProvider.fromStoredValue(raw) == .openRouter ||
                    (raw == nil && nonEmpty(store, KeychainHelper.lmStudioModelKey) == nil),
                  nonEmpty(store, KeychainHelper.openRouterApiKeyKey) != nil else { return nil }
            model = store[KeychainHelper.openRouterModelKey] ?? OpenRouterPinMap.implicitDefaultModel
            guard OpenRouterPinMap.isValidModelID(model) else { return nil }
        case .local:
            guard LLMProvider.fromStoredValue(raw) == .lmStudio, let local = store[KeychainHelper.lmStudioModelKey] else { return nil }
            model = local
        case .openai, .opencode, .custom, .chatgpt:
            guard raw == LLMProvider.openAICompatible.rawValue, ProviderReadiness.isReady(store),
                  let runtime = store[KeychainHelper.openAICompatibleModelKey],
                  let base = store[KeychainHelper.openAICompatibleBaseURLKey].flatMap(ProviderServers.normalizeBase)
            else { return nil }
            model = runtime
            let expected: String
            let responses: Bool
            switch profile {
            case .custom:
                guard let carrier = server ?? ProviderServers.carrierState(.custom, store) else { return nil }
                expected = carrier.baseURL
                responses = carrier.responses
            case .chatgpt:
                if SIWCSelection.selectsSIWC(store) {
                    guard case .siwc = ChatGPTRoute.resolve(stored: store) else { return nil }
                    expected = SIWCEndpoint.apiBase
                } else {
                    guard store[ChatGPTRoute.routeKey] == nil,
                          store[KeychainHelper.openAICompatibleApiKeyKey] == store[ProviderProfiles.subscriptionGenerationKey]
                    else { return nil }
                    expected = SubscriptionEndpoint.inference
                }
                responses = true
            case .opencode, .openai:
                expected = profile == .opencode ? OpenCodeGo.baseURL : "https://api.openai.com/v1"
                responses = ProviderProfiles.wireProtocol(profile, model: runtime) == .responses
            default: return nil
            }
            let wire = ProviderProfiles.runtimeProtocolValue(stored: store, model: nil)
            guard base == ProviderServers.normalizeBase(expected),
                  responses ? wire == "responses" : (wire == nil || wire == "" || wire == "chatCompletions")
            else { return nil }
        }
        return RoutePicker.validID(model) ? model : nil
    }

    /// The model's name as the menu shows it (the same catalogs the menu's
    /// own label reads).
    static func modelLabel(_ profile: ProviderProfiles.Profile, _ id: String) -> String {
        switch profile {
        case .chatgpt: return ResponsesAdapter.subscriptionLabel(id) ?? id
        case .opencode: return OpenCodeGo.catalogEntry(for: id)?.label ?? id
        case .openrouter: return OpenRouterPresets.preset(forModel: id)?.label ?? id
        case .custom, .local, .openai: return id
        }
    }

    /// The phone link's files, for reading only: a save is refused, so
    /// loading them through the link's own code can never repair or write.
    struct ReadOnlyLinkFiles: LinkStorage {
        func load(_ file: LinkFile) -> LinkStored {
            switch HostFiles.read(StoragePaths.dataRoot.appendingPathComponent(file.rawValue)) {
            case .absent: return .absent
            case .notKnown: return .unreadable
            case .value(let data): return .bytes(Array(data))
            }
        }

        mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    /// The paired phones' names, in stored order, as the phone link itself
    /// would load them: its own decoders and rules decide what is a paired
    /// phone (the key, the document version, every record). No phone key:
    /// none. A key or a file the link would not accept, or files it could
    /// only use after repairing them: not known.
    static func pairedPhoneNames(_ store: [String: String]) -> HostStored<[String]> {
        guard let hex = nonEmpty(store, KeychainHelper.phoneLinkKeyKey) else { return .value([]) }
        guard let secret = try? LinkSecretKey(hex: hex) else { return .notKnown }
        var link = AssistantLink(assistant: secret.publicKey, storage: ReadOnlyLinkFiles())
        _ = link.beginRecovery()
        if case .paused = link.currentPhase { return .notKnown }
        return .value(link.devices.map { ConversationManager.phoneDisplayName($0.name) })
    }

    static func connectedPhones() -> HostStored<[String]> {
        settings().value.map(pairedPhoneNames) ?? .notKnown
    }

    /// The email settings a window shows: the provider, the last four
    /// characters of the saved AgentMail key (never the key), the inbox
    /// address.
    static func email(_ settings: HostStored<[String: String]>) -> [String: Any] {
        guard let store = settings.value else {
            return ["provider": notKnown, "agentmail_key_last4": notKnown, "agentmail_inbox": notKnown]
        }
        let provider = nonEmpty(store, KeychainHelper.emailCalendarProviderKey) == EmailCalendarProvider.agentmail.rawValue
            ? EmailCalendarProvider.agentmail.rawValue : EmailCalendarProvider.none.rawValue
        let key = nonEmpty(store, KeychainHelper.agentMailApiKeyKey)
        return [
            "provider": provider,
            // As `setup-api status` masks a key: one of ten characters or
            // fewer shows none of itself.
            "agentmail_key_last4": key.map { ($0.count > 10 ? String($0.suffix(4)) : "•••") as Any } ?? NSNull(),
            "agentmail_inbox": nonEmpty(store, KeychainHelper.agentMailInboxAddressKey).map { $0 as Any } ?? NSNull(),
        ]
    }

    /// Discovery remains spawn-free and takes no supervisor or registry lock.
    /// `supervisor` is somebody who may run the first assistant too. Our own
    /// runner for the others is told as `own_runner` instead.
    static func assistants() -> [String: Any] {
        let present = registryPresent()
        var facts: [String: Any] = [
            "registry": json(present, absent: false),
            "supervisor": json(supervisorRunning(), absent: false)
        ]
        if AssistantProfile.isDefault {
            ExtrasRunner.addFacts(to: &facts, presence: present, paths: .live)
        }
        return facts
    }

    /// Whether an assistants registry exists on this computer.
    static func registryPresent() -> HostStored<Bool> {
        var info = stat()
        if lstat(AssistantRegistry.Paths.live.registry.path, &info) != 0 { return errno == ENOENT ? .value(false) : .notKnown }
        return .value(true)
    }

    /// Whether a supervisor for other assistants runs for this user, from
    /// the process table (`SupervisorScan.supervisorRuns`). Its lock is
    /// not looked at: a look, however brief, can collide with the
    /// assistants page's own look at a Start (which would then take the
    /// look for a running supervisor) and with a supervisor that starts.
    static func supervisorRunning() -> HostStored<Bool> {
        guard let runs = SupervisorScan.supervisorRuns() else { return .notKnown }
        return .value(runs)
    }

    /// The read-only block a window shows: the assistant's name and (when
    /// readable) its character, the provider and model in the menu's words, the bot's handle, the paired
    /// phones' names. No key or token is in it. `decided`: the provider
    /// decision the caller already made from these settings, so one reply
    /// never carries two (nil: made here).
    static func display(settings: HostStored<[String: String]>, phones: HostStored<[String]>,
                        provider decided: HostStored<ProviderProfiles.Profile>? = nil) -> [String: Any] {
        guard let store = settings.value else {
            return ["assistant_name": notKnown, "provider": notKnown, "model": notKnown, "telegram_bot": notKnown,
                    "phones": json(phones, absent: [String]())]
        }
        var out: [String: Any] = ["assistant_name": AssistantName.current(load: { store[$0] })]
        if let first = MachineDirectory().firstAssistant() { out["assistant_character"] = first.character.rawValue }
        switch decided ?? provider(store) {
        case .value(let profile):
            out["provider"] = profile.displayName
            out["model"] = effectiveModel(profile, store).map { modelLabel(profile, $0) } ?? notKnown
        case .absent:
            out["provider"] = NSNull()
            out["model"] = NSNull()
        case .notKnown:
            out["provider"] = notKnown
            out["model"] = notKnown
        }
        if telegramConfigured(store) {
            out["telegram_bot"] = nonEmpty(store, KeychainHelper.telegramBotUsernameKey).map { $0.hasPrefix("@") ? $0 : "@" + $0 } ?? notKnown
        } else {
            out["telegram_bot"] = NSNull()
        }
        out["phones"] = json(phones, absent: [String]())
        return out
    }
}
