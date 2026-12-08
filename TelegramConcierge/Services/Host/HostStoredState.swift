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

    /// One strict read of the settings store: no file is an empty store, a
    /// file that cannot be read or decoded is not known.
    static func settings() -> HostStored<[String: String]> {
        guard let store = try? KeychainHelper.strictSnapshot() else { return .notKnown }
        return .value(store)
    }

    static func nonEmpty(_ store: [String: String], _ key: String) -> String? {
        guard let v = store[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    static func telegramConfigured(_ store: [String: String]) -> Bool {
        nonEmpty(store, KeychainHelper.telegramBotTokenKey) != nil && nonEmpty(store, KeychainHelper.telegramChatIdKey) != nil
    }

    /// The active provider profile, when it is set up. A store that still
    /// names a provider only in the form older versions wrote is not known
    /// (telling needs the migration, which a read does not run).
    static func provider(_ store: [String: String]) -> HostStored<ProviderProfiles.Profile> {
        if let raw = nonEmpty(store, ProviderProfiles.activeProfileKey) {
            guard let profile = ProviderProfiles.Profile(rawValue: raw) else { return .notKnown }
            return ProviderProfiles.isConfigured(profile) ? .value(profile) : .absent
        }
        return nonEmpty(store, KeychainHelper.llmProviderKey) == nil ? .absent : .notKnown
    }

    /// The model's name as the menu shows it (the same catalogs the menu's
    /// own label reads).
    static func modelLabel(_ profile: ProviderProfiles.Profile, _ id: String) -> String {
        switch profile {
        case .chatgpt: return ResponsesAdapter.subscriptionModelChoices.first { $0.id == id }?.label ?? id
        case .opencode: return OpenCodeGo.catalogEntry(for: id)?.label ?? id
        case .openrouter: return OpenRouterPresets.preset(forModel: id)?.label ?? id
        case .custom, .local, .openai: return id
        }
    }

    /// The paired phones' names, in stored order, from the phone link's
    /// pairings file. No phone key or no file: none.
    static func pairedPhoneNames(_ store: [String: String]) -> HostStored<[String]> {
        guard nonEmpty(store, KeychainHelper.phoneLinkKeyKey) != nil else { return .value([]) }
        switch HostFiles.read(StoragePaths.dataRoot.appendingPathComponent("phone-link.json")) {
        case .absent: return .value([])
        case .notKnown: return .notKnown
        case .value(let data):
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let devices = object["devices"] as? [[String: Any]] else { return .notKnown }
            var names: [String] = []
            for device in devices {
                guard let name = device["name"] as? String else { return .notKnown }
                names.append(ConversationManager.phoneDisplayName(name))
            }
            return .value(names)
        }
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

    /// Whether an assistants registry exists on this computer.
    static func registryPresent() -> HostStored<Bool> {
        var info = stat()
        if lstat(AssistantRegistry.Paths.live.registry.path, &info) != 0 { return errno == ENOENT ? .value(false) : .notKnown }
        return .value(true)
    }

    /// Whether a supervisor for other assistants holds its lock: a shared,
    /// non-blocking probe released at once (the file is never created).
    static func supervisorRunning() -> HostStored<Bool> {
        let path = AssistantRegistry.Paths.live.root.appendingPathComponent("supervisor.lock").path
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { return errno == ENOENT ? .value(false) : .notKnown }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return .value(false) }
        return errno == EWOULDBLOCK ? .value(true) : .notKnown
    }

    /// The read-only block a window shows: the assistant's name, the
    /// provider and model in the menu's words, the bot's handle, the paired
    /// phones' names. No key or token is in it.
    static func display(settings: HostStored<[String: String]>, phones: HostStored<[String]>) -> [String: Any] {
        guard let store = settings.value else {
            return ["assistant_name": notKnown, "provider": notKnown, "model": notKnown, "telegram_bot": notKnown,
                    "phones": json(phones, absent: [String]())]
        }
        var out: [String: Any] = ["assistant_name": AssistantName.current(load: { store[$0] })]
        switch provider(store) {
        case .value(let profile):
            out["provider"] = profile.displayName
            out["model"] = ProviderProfiles.configuredModel(profile).map { modelLabel(profile, $0) } ?? notKnown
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
