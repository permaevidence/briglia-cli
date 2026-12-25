import BrigliaLink
import Foundation

extension ProviderAccounts {
    typealias Service = CredentialCatalog.Service
    static let serviceKeys = Set(CredentialCatalog.entries.filter { $0.service != nil }.map(\.key))

    /// A settings capture may contain proposed credentials. Dispatch always
    /// reads the committed computer and worker stores, including after waits.
    static func serviceSnapshot() throws -> Store {
        if enabled { return try KeychainHelper.strictSnapshot() }
        return KeychainHelper.loadSnapshot()
    }

    /// Record field presence, never values. Losing a private field must not
    /// turn a missing key into a request on a different billing account.
    struct ServiceBinding: Codable {
        let scope: Scope
        let fields: [String]
    }

    /// Old OpenAI page reading can borrow a voice or image account. A
    /// private selection remembers which, including the absence of both.
    /// A rotation of that slot is fine. A different slot is a new payer.
    enum WebFallback: String, Codable {
        case automatic, unavailable, voice, images

        static func borrowed(in store: Store) -> WebFallback {
            if !(store[KeychainHelper.openAITranscriptionApiKeyKey] ?? "").isEmpty { return .voice }
            if !(store[KeychainHelper.openAIImageApiKeyKey] ?? "").isEmpty { return .images }
            return .unavailable
        }
    }

    static func decodeBindings(_ text: String) throws -> Bindings {
        guard case .object(let members)? = try? LinkJSON.parse(text, maximumBytes: text.utf8.count),
              let bindings = try? JSONDecoder().decode(Bindings.self, from: Data(text.utf8)),
              Set(bindings.fixedAccounts.keys) == Set(fixed),
              Set(bindings.privateServers).count == bindings.privateServers.count,
              Set(bindings.hidden).count == bindings.hidden.count,
              case .object(let servers)? = members.first(where: { $0.name == "servers" })?.value,
              servers.count == bindings.servers.count else { throw Failure() }
        let choiceFields: Set<String> = ["account", "address", "key", "keyed", "name", "model", "effort",
                                         "textOnly", "wireProtocol", "nativeToolMedia"]
        for server in servers {
            guard case .object(let fields) = server.value,
                  Set(fields.map(\.name)).isSubset(of: choiceFields),
                  let choice = bindings.servers[server.name],
                  !server.name.isEmpty, !choice.account.isEmpty, !choice.model.isEmpty,
                  choice.address.utf8.count == 32, choice.address.allSatisfy(\.isHexDigit) else { throw Failure() }
        }

        // Never interpret null, a partial extension, or a future format as
        // provider-only data. JSONDecoder alone ignores unknown fields.
        var names: Set<String> = ["fixedAccounts", "servers", "privateServers", "order", "hidden", "runtime", "bootstrap"]
        if bindings.pointers != nil { names.insert("pointers") }
        if let version = bindings.serviceVersion {
            guard version == 2, bindings.fallback != nil, let services = bindings.services,
                  Set(services.keys) == Set(Service.allCases.map(\.rawValue)),
                  case .object(let groups)? = members.first(where: { $0.name == "services" })?.value else {
                throw Failure()
            }
            for group in groups {
                guard case .object(let fields) = group.value,
                      Set(fields.map(\.name)) == ["scope", "fields"] else { throw Failure() }
            }
            names.formUnion(["serviceVersion", "services", "fallback"])
        }
        guard Set(members.map(\.name)) == names else { throw Failure() }
        return bindings
    }

    static func validateServices(_ store: Store) throws {
        if let marker = store[backendMigrated], marker != "1" { throw Failure() }
        if let choice = store[WebSearchBackend.secretsSelectionKey],
           WebSearchBackend.parseSelectable(choice) == nil { throw Failure() }
        if let flag = store[KeychainHelper.keylessSearchKey], flag != "true" && flag != "false" { throw Failure() }
        if let raw = store[KeychainHelper.voiceTranscriptionProviderKey],
           VoiceTranscriptionProvider(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) == nil {
            throw Failure()
        }
        if let raw = store[KeychainHelper.imageGenerationProviderKey],
           ImageGenerationProvider(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) == nil {
            throw Failure()
        }
        for entry in CredentialCatalog.entries where entry.service != nil && entry.treatment == .visible {
            if let value = store[entry.key], value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                throw Failure()
            }
        }
    }

    static func bindServices(_ raw: inout Store, main: Store, bindings: inout Bindings,
                             previous: Bindings?, inherit: Bool) throws {
        try validateServices(raw)
        try validateServices(main)
        raw[webFallback] = nil
        let borrowed = WebFallback.borrowed(in: raw)
        let hasDedicated = !(raw[KeychainHelper.webSearchOpenAIApiKeyKey] ?? "").isEmpty
        let differentFallback = !hasDedicated && (borrowed != WebFallback.borrowed(in: main)
            || !same(MediaRouting.openAIKey(stored: raw), MediaRouting.openAIKey(stored: main)))
        var groups: [String: ServiceBinding] = [:]
        for group in Service.allCases {
            let keys = group.keys
            var matches = keys.allSatisfy { same(raw[$0], main[$0]) }
            if previous == nil, group == .search, differentFallback { matches = false }
            let empty = keys.allSatisfy { raw[$0] == nil }
            let scope: Scope
            if inherit {
                // New assistants also follow services not configured yet.
                scope = .shared
            } else if let previous {
                guard let old = previous.services?[group.rawValue] else { throw Failure() }
                // A coincidental match on a later save cannot change scope.
                scope = old.scope == .shared && matches ? .shared : (empty ? .disabled : .privateOverride)
            } else {
                // Missing in an old assistant is not consent to start using
                // a service later. Preserve empty groups and explicit clears.
                scope = empty ? .disabled : (matches ? .shared : .privateOverride)
            }
            if scope == .shared && !bindings.bootstrap {
                for key in keys { raw[key] = nil }
            }
            groups[group.rawValue] = ServiceBinding(scope: scope, fields: keys.filter { raw[$0] != nil }.sorted())
        }
        if groups[Service.search.rawValue]?.scope == .shared {
            bindings.fallback = .automatic
        } else if hasDedicated {
            bindings.fallback = .unavailable
        } else if let old = previous?.fallback, old != .automatic {
            bindings.fallback = old
        } else {
            bindings.fallback = borrowed
        }
        bindings.serviceVersion = 2
        bindings.services = groups
    }

    /// Returns true if the file no longer matches the note (see `extra`).
    static func resolveServices(_ store: inout Store, main: Store, bindings: Bindings) throws -> Bool {
        guard let fallback = bindings.fallback,
              (fallback == .automatic) == (bindings.services?[Service.search.rawValue]?.scope == .shared)
        else { throw Failure() }
        if fallback != .automatic { store[webFallback] = fallback.rawValue }
        var changed = false
        for group in Service.allCases {
            let keys = group.keys
            guard let binding = bindings.services?[group.rawValue] else { throw Failure() }
            if binding.fields != keys.filter({ store[$0] != nil }).sorted() { changed = true }
            switch binding.scope {
            case .shared:
                guard bindings.bootstrap || binding.fields.isEmpty else { throw Failure() }
                for key in keys where bindings.bootstrap || store[key] == nil { store[key] = main[key] }
            case .disabled:
                guard binding.fields.isEmpty else { throw Failure() }
            case .privateOverride:
                guard !binding.fields.isEmpty else { throw Failure() }
            }
        }
        try validateServices(store)
        return changed
    }

    /// Safe setup projection. Scope describes ownership of the settings.
    /// A disabled binding still allows historical defaults (e.g. free search
    /// or the assistant's own OpenRouter key). Readiness is local configuration
    /// only. A subscription still needs its separate login check.
    struct ServiceStatus: Equatable, Sendable {
        enum Ownership: Equatable, Sendable { case standalone, computer, inherited, privateOverride, disabled }
        enum Readiness: Equatable, Sendable { case configured, unavailable, requiresLoginCheck }
        let scope: Ownership
        let readiness: Readiness
    }

    /// Throws on an unreadable store. A caller must not show it as empty.
    static func serviceStatus(_ service: Service) throws -> ServiceStatus {
        if enabled { return try view().status(for: service) }
        return View(store: try KeychainHelper.strictSnapshot(), solo: true).status(for: service)
    }
}

extension ProviderAccounts.View {
    func status(for service: ProviderAccounts.Service) -> ProviderAccounts.ServiceStatus {
        let scope: ProviderAccounts.ServiceStatus.Ownership
        switch bindings?.services?[service.rawValue]?.scope {
        case .privateOverride: scope = .privateOverride
        case .disabled: scope = .disabled
        case .shared: scope = .inherited
        case nil: scope = solo ? .standalone : .computer
        }
        let ready: Bool
        switch service {
        case .voice:
            ready = !MediaRouting.transcription(stored: store).key.isEmpty
        case .images:
            ready = MediaRouting.servedImageBackend(stored: store) != nil
        case .search:
            guard KeylessSearchSwitch.resolve(snapshot: store) != .none else {
                return .init(scope: scope, readiness: .unavailable)
            }
            let backend = WebSearchBackend.selection(stored: store).backend
            if backend == .chatgpt { return .init(scope: scope, readiness: .requiresLoginCheck) }
            ready = !WebSearchBackend.storedKey(for: backend, snapshot: store).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return .init(scope: scope, readiness: ready ? .configured : .unavailable)
    }
}
