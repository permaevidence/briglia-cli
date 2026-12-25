import Foundation
import BrigliaLink

/// Translation between the settings writer's complete, per-assistant view
/// and the two physical stores. The main store owns the computer accounts.
/// No operation on an extra (including a wipe) writes a computer account.
/// A credential entered in an extra is a private override. Removing it
/// disables that binding, never implicitly selecting a different payer.
enum ProviderAccounts {
    typealias Store = [String: String]
    typealias Server = ProviderServers.Server
    typealias Profile = ProviderProfiles.Profile
    static let bindingKey = "provider_account_bindings_v1"
    static let backendMigrated = "computer_web_backend_migrated"
    static let webFallback = "web_borrowed_account"
    static let fixed = CredentialCatalog.entries.filter(\.modelAccount).map(\.key)
    static let unavailable = "Briglia can't read the saved keys and accounts right now. Try again in a moment. / Al momento Briglia non riesce a leggere le chiavi e gli account salvati. Riprova tra poco."
    static let missingServer = "The selected server is no longer available. Choose a provider again."
    static let endpointChange = "The saved key belongs to another server address. Enter the key for this one. / La chiave salvata è di un altro indirizzo server. Inserisci la chiave per questo."
    static let badAddress = "That address doesn't look right. It looks like http://localhost:1234/v1. / Questo indirizzo non sembra giusto. Somiglia a http://localhost:1234/v1."
    static let unsafeAddress = "To send an API key, the address must start with https:// (plain http only works for this computer or your home network). / Per inviare una chiave API l'indirizzo deve iniziare con https:// (http semplice funziona solo per questo computer o la rete di casa)."

    struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
        init(_ text: String = ProviderAccounts.unavailable) { description = text }
    }

    enum Scope: String, Codable { case shared, privateOverride, disabled }

    /// The choices survive a rotation, including an explicit nil effort.
    /// The two fingerprints tell a server that moved, or got a new key,
    /// from a different server that was saved under the same id.
    struct Choice: Codable {
        var account: String
        var address: String
        var key: String?
        var keyed: Bool
        var name: String
        var model: String
        var effort: String?
        var textOnly: Bool
        var wireProtocol: String?
        var nativeToolMedia: Bool?

        init(_ server: Server, account: String) {
            self.account = account
            address = SettingsDigest.of(server.baseURL)
            key = Self.fingerprint(server)
            keyed = server.keyed
            name = server.name
            model = server.model
            effort = server.effort
            textOnly = server.textOnly
            wireProtocol = server.wireProtocol
            nativeToolMedia = server.nativeToolMedia
        }

        private static func fingerprint(_ server: Server) -> String {
            server.keyed ? SettingsDigest.of(server.apiKey) : SettingsDigest.absent
        }

        func resolve(id: String, in servers: [Server]) -> Server? {
            guard let source = servers.first(where: { $0.id == account }), source.keyed == keyed,
                  address == SettingsDigest.of(source.baseURL) || key == Self.fingerprint(source) else { return nil }
            return server(id: id, address: source.baseURL, key: source.apiKey)
        }

        func server(id: String, address: String, key: String?) -> Server {
            Server(id: id, name: name, baseURL: address, apiKey: key,
                   model: model, effort: effort, textOnly: textOnly,
                   wireProtocol: wireProtocol, nativeToolMedia: nativeToolMedia)
        }
    }

    struct Bindings: Codable {
        var fixedAccounts: [String: Scope] = [:]
        var servers: [String: Choice] = [:]
        var privateServers: [String] = []
        var order: [String] = []
        var hidden: [String] = []
        var runtime: Scope = .disabled
        /// The servers in use, by pointer. 0.2.86 removes a pointer from
        /// the file when the server's address isn't there as well.
        var pointers: [String: String]?
        // The explicit CLI copy option can leave a bootstrap copy until
        // first use. Its value is never authority for a shared binding.
        var bootstrap = false
        // Both absent only in the original provider-only format.
        var serviceVersion: Int?
        var services: [String: ServiceBinding]?
        var fallback: WebFallback?
    }

    static func encoded<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.utf8.elementsEqual(b.utf8)
    }

    static func sameAccount(_ a: Server, _ b: Server) -> Bool {
        same(a.baseURL, b.baseURL) && same(a.apiKey, b.apiKey)
    }

    /// Reading never judges an address: one that an older version accepted
    /// must not take every other key with it. prepare() checks new ones.
    static func servers(_ store: Store) throws -> [Server] {
        if let text = store[ProviderServers.listKey] {
            guard case .array? = try? LinkJSON.parse(bytes: Array(text.utf8), maximumBytes: text.utf8.count) else {
                throw Failure()
            }
        }
        guard let list = ProviderServers.decode(store), Set(list.map(\.id)).count == list.count,
              list.allSatisfy({ !$0.id.isEmpty && !$0.model.isEmpty && !$0.baseURL.isEmpty
                  && (!$0.keyed || $0.apiKey?.contains(where: { $0.isNewline }) == false)
              }) else { throw Failure() }
        return list
    }

    /// The old carrier slots are authoritative on an upgrade, but a missing
    /// named record must never be recreated from a stale slot. Reuse the
    /// picker's deterministic, write-free pre-profile and server migration.
    static func normalized(_ raw: Store) throws -> Store {
        guard raw[bindingKey] == nil, raw[webFallback] == nil else { throw Failure() }
        try validateServices(raw)
        let list = try servers(raw)
        for profile in [Profile.custom, .local] {
            guard let id = raw[ProviderServers.bindingKey(profile)] else { continue }
            guard let saved = list.first(where: { $0.id == id }),
                  let carrier = ProviderServers.carrierState(profile, raw),
                  same(saved.baseURL, carrier.baseURL), carrier.keyed == saved.keyed else { throw Failure() }
        }
        let store = RoutePicker.projectedStore(raw)
        _ = try servers(store)
        if let source = source(store), store[slot] != nil,
           !same(store[base], source.address) { throw Failure(endpointChange) }
        return store
    }

    private static let slot = KeychainHelper.openAICompatibleApiKeyKey
    private static let base = KeychainHelper.openAICompatibleBaseURLKey
    private static let active = ProviderProfiles.activeProfileKey
    private static let custom = ProviderProfiles.customApiKeyKey

    /// A runtime key is derived only for the exact endpoint of its profile.
    /// Legacy divergent runtime credentials remain local until reactivation.
    static func source(_ store: Store) -> (key: String, address: String)? {
        guard store[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue else { return nil }
        switch store[active].flatMap(Profile.init(rawValue:)) {
        case .openai: return (ProviderProfiles.openaiApiKeyKey, "https://api.openai.com/v1")
        case .opencode: return (ProviderProfiles.opencodeApiKeyKey, OpenCodeGo.baseURL)
        case .custom:
            guard let address = store[ProviderProfiles.customBaseURLKey] else { return nil }
            return (custom, address)
        default: return nil
        }
    }

    /// Called on proposed settings before the writer starts any durable
    /// effects, and again for direct and conditional store mutations.
    static func prepare(_ proposed: Store, from before: Store) throws -> Store {
        guard proposed[bindingKey] == nil, proposed[backendMigrated] == before[backendMigrated],
              proposed[webFallback] == before[webFallback] else { throw Failure() }
        try validateServices(proposed)
        var next = proposed
        let oldList = try servers(before)
        let proposedList = try servers(next)
        for profile in [Profile.custom, .local] {
            let binding = ProviderServers.bindingKey(profile)
            guard let id = next[binding] else { continue }
            // A manual list edit must not be silently undone by the old
            // carrier. A disappearing record must not be resurrected.
            guard let edited = proposedList.first(where: { $0.id == id }), edited.carrier == profile else {
                throw Failure(missingServer)
            }
            let carrier = ProviderServers.carrierState(profile, next)
            if before[binding] != id {
                // A pointer alone cannot overwrite a different account.
                guard let carrier, sameAccount(edited, carrier) else { throw Failure() }
            } else if let old = oldList.first(where: { $0.id == id }), edited != old {
                if carrier == ProviderServers.carrierState(profile, before) {
                    ProviderServers.writeCarrier(edited, &next)
                } else {
                    guard let carrier, sameAccount(edited, carrier) else { throw Failure() }
                }
            }
        }
        // A single-field rotation updates a matching live mirror too. Do
        // not replace a different, independently billed runtime credential.
        if let old = source(before), let new = source(next), old.key == new.key,
           same(before[base], old.address), same(before[slot], before[old.key]),
           same(next[slot], before[slot]), same(next[base], before[base]) {
            next[slot] = next[new.key]
            next[base] = new.address
        }
        if next[active] == Profile.custom.rawValue, next[slot] != nil,
           next[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue,
           next[ProviderProfiles.customBaseURLKey] == nil { throw Failure(missingServer) }
        if let source = source(next), next[slot] != nil {
            guard same(next[base], source.address) else { throw Failure(endpointChange) }
            // Field edits may rotate the active runtime mirror instead of
            // the profile field. Only a previously synchronized pair can
            // carry that rotation back to the saved account.
            if before[active] == next[active], same(before[base], next[base]),
               before[slot] != nil, same(before[slot], before[source.key]),
               same(before[source.key], next[source.key]), !same(before[slot], next[slot]) {
                next[source.key] = next[slot]
            }
        }
        next = RoutePicker.projectedServers(next)
        // Discard a dormant mirror when its saved account has gone away
        // or rotated. The mirror may also contain a ChatGPT generation.
        if next[active] != Profile.chatgpt.rawValue,
           next[KeychainHelper.llmProviderKey] != LLMProvider.openAICompatible.rawValue,
           let key = before[slot], let address = before[base],
           same(next[slot], key), same(next[base], address),
           mirrors(key, address, in: before, servers: oldList) {
            next[slot] = nil
            next[base] = nil
        }
        for server in try servers(next) where !oldList.contains(where: { sameAccount($0, server) }) {
            guard ProviderServers.normalizeBase(server.baseURL) != nil else { throw Failure(badAddress) }
            guard !server.keyed || ProviderServers.keySafe(server.baseURL) else { throw Failure(unsafeAddress) }
        }
        for profile in [Profile.custom, .local] where next[ProviderServers.bindingKey(profile)] != nil {
            guard ProviderServers.carrierState(profile, next) != nil else { throw Failure() }
        }
        return next
    }

    /// For edits of single fields in the file (SettingsAgentEdit). Every
    /// other way of saving has the key typed for its address, or uses an
    /// address and key that were saved together. Here a saved key must not
    /// follow an address that changed without it.
    static func checkKeyAddresses(_ next: Store, from before: Store) throws {
        let oldList = try servers(before)
        // A list edit can also rename an id. Check the endpoint of the
        // actual credential independently of the id used for the edit.
        func checkAddress(_ address: String?, key: String?) throws {
            guard let address, let key else { return }
            let previous = oldList.filter { same($0.apiKey, key) }
            if !previous.isEmpty && !previous.contains(where: { same($0.baseURL, address) }) {
                throw Failure(endpointChange)
            }
        }
        for server in try servers(next) where server.keyed { try checkAddress(server.baseURL, key: server.apiKey) }
        for (address, key) in [(ProviderProfiles.customBaseURLKey, custom), (base, slot)] {
            if before[address] != nil, !same(before[address], next[address]),
               next[key] != nil, same(before[key], next[key]) { throw Failure(endpointChange) }
        }
        try checkAddress(next[ProviderProfiles.customBaseURLKey], key: next[custom])
        if next[active] == Profile.custom.rawValue,
           next[KeychainHelper.llmProviderKey] == LLMProvider.openAICompatible.rawValue {
            try checkAddress(next[ProviderProfiles.customBaseURLKey], key: next[slot])
        }
    }

    private static func mirrors(_ key: String, _ address: String, in store: Store, servers: [Server]) -> Bool {
        (same(address, OpenCodeGo.baseURL) && same(key, store[ProviderProfiles.opencodeApiKeyKey]))
            || (same(address, "https://api.openai.com/v1") && same(key, store[ProviderProfiles.openaiApiKeyKey]))
            || servers.contains { same($0.baseURL, address) && same($0.apiKey, key) }
    }

    /// Bind legacy copies exactly once, against the pre-change main store.
    /// Missing legacy credentials stay absent (web routing also depends
    /// on key presence). An existing private override stays private even
    /// when a later computer rotation happens to make the two values equal.
    static func compact(_ store: Store, main: Store, previous: Bindings? = nil,
                        priorStore: Store? = nil, inherit: Bool = false, bootstrap: Bool = false) throws -> Store {
        var raw = store
        var bindings = Bindings()
        bindings.bootstrap = bootstrap
        try bindServices(&raw, main: main, bindings: &bindings, previous: previous, inherit: inherit)
        for key in fixed {
            let scope: Scope
            if store[key] == nil {
                scope = inherit || (previous?.fixedAccounts[key] == .shared && main[key] == nil) ? .shared : .disabled
            } else if previous?.fixedAccounts[key] != .privateOverride && same(store[key], main[key]) {
                scope = .shared
            } else {
                scope = .privateOverride
            }
            bindings.fixedAccounts[key] = scope
            if scope == .shared && !bootstrap { raw[key] = nil }
        }

        let accounts = try servers(main)
        let localList = try servers(store)
        var privateList: [Server] = []
        bindings.order = localList.map(\.id)
        for server in localList {
            let old = previous?.servers[server.id]
            let identity = accounts.first { $0.id == (old?.account ?? server.id) }
            let matching = accounts.filter { sameAccount(server, $0) }
            // Independently assigned legacy ids may differ. Never let a
            // coincidentally equal second account override an id conflict.
            let account: Server?
            if let identity {
                account = sameAccount(identity, server) ? identity : nil
            } else {
                account = previous == nil && matching.count == 1 ? matching.first : nil
            }
            if let account, previous?.privateServers.contains(server.id) != true {
                bindings.servers[server.id] = Choice(server, account: account.id)
                if store[ProviderServers.bindingKey(server.carrier)] == server.id {
                    raw[ProviderServers.baseKey(server.carrier)] = nil
                    if server.keyed { raw[custom] = nil }
                }
            } else {
                bindings.privateServers.append(server.id)
                privateList.append(server)
            }
        }
        // Keep unavailable choices through unrelated writes. Only their
        // id and local preferences survive, never an old address or key.
        if let previous {
            for id in previous.order where !bindings.order.contains(id) {
                guard let choice = previous.servers[id], choice.resolve(id: id, in: accounts) == nil else { continue }
                bindings.servers[id] = choice
                bindings.order.append(id)
            }
        }
        let visible = Set(bindings.servers.values.map(\.account))
        bindings.hidden = accounts.map(\.id).filter { !visible.contains($0) }.sorted()
        raw[ProviderServers.listKey] = privateList.isEmpty ? nil : ProviderServers.encode(privateList)
        if let source = source(store) {
            guard same(source.address, store[base]) else { throw Failure(endpointChange) }
            let keepPrivate = previous?.runtime == .privateOverride && priorStore?[active] == store[active]
                && same(priorStore?[base], store[base]) && same(priorStore?[slot], store[slot])
            if !keepPrivate && same(store[source.key], store[slot]) {
                bindings.runtime = .shared
                raw[slot] = nil
                raw[base] = nil
            } else {
                guard !inherit else { throw Failure() }
                bindings.runtime = .privateOverride
            }
        } else if inherit && store[active] != Profile.chatgpt.rawValue {
            guard store[KeychainHelper.llmProviderKey] != LLMProvider.openAICompatible.rawValue else { throw Failure() }
            raw[slot] = nil
            raw[base] = nil
        } else if store[active] != Profile.chatgpt.rawValue,
                  store[KeychainHelper.llmProviderKey] != LLMProvider.openAICompatible.rawValue {
            // A dormant mirror must not keep an old shared credential.
            if let key = store[slot], let address = store[base],
               mirrors(key, address, in: store, servers: localList) {
                raw[slot] = nil
                raw[base] = nil
            }
        }
        bindings.pointers = store.filter { [ProviderServers.customBindingKey, ProviderServers.localBindingKey].contains($0.key) }
        raw[bindingKey] = try encoded(bindings)
        return raw
    }

    struct View {
        var store: Store
        var bindings: Bindings? = nil
        var main: Store? = nil
        var needsMigration = false
        var solo = false

        /// A server got a new key, and now a new address. The note is from
        /// before both, so it would take this for a different server. Make
        /// it again in between. Only then: rewriting a running assistant's
        /// file also makes its proof for the phone's list out of date.
        func losesServer(in next: Store) throws -> Bool {
            guard let main, let bindings else { return false }
            let now = try servers(main), new = try servers(next)
            return bindings.servers.contains { id, choice in
                guard let server = choice.resolve(id: id, in: now), choice.resolve(id: id, in: new) == nil else { return false }
                return Choice(server, account: choice.account).resolve(id: id, in: new) != nil
            }
        }

        // A registered main can run a route inferred from the old runtime
        // slots. Keep its original selection (including absence) alongside
        // that projection, without retaining another copy of the account file.
        var storedMainProfile: String?

        var storeWithStoredProfile: Store {
            guard !solo, main == nil, store[active] != storedMainProfile else { return store }
            var result = store
            result[active] = storedMainProfile
            return result
        }

        /// Non-secret scope for future account selectors. The private
        /// server list and fixed overrides use the same label.
        func scope(for profile: Profile) -> Scope? {
            guard let bindings else { return nil }
            if bindings.runtime == .privateOverride, store[ProviderProfiles.activeProfileKey] == profile.rawValue {
                return .privateOverride
            }
            switch profile {
            case .chatgpt: return nil
            case .openai: return bindings.fixedAccounts[ProviderProfiles.openaiApiKeyKey]
            case .opencode: return bindings.fixedAccounts[ProviderProfiles.opencodeApiKeyKey]
            case .openrouter: return bindings.fixedAccounts[KeychainHelper.openRouterApiKeyKey]
            case .local, .custom:
                guard let id = store[ProviderServers.bindingKey(profile)] else { return .disabled }
                return bindings.privateServers.contains(id) ? .privateOverride : .shared
            }
        }

        func prepared(_ next: Store) throws -> Store {
            if solo { return next }
            return try ProviderAccounts.prepare(next, from: store)
        }

        func physical(_ next: Store) throws -> Store {
            if solo { return next }
            return try ProviderAccounts.physical(next, view: self)
        }

        func afterWrite(_ next: Store, physical: Store) throws -> View {
            if let main { return try ProviderAccounts.extra(physical, main: main) }
            return View(store: next, solo: solo, storedMainProfile: physical[active])
        }
    }

    /// 0.2.86 doesn't know the note about shared accounts and writes what a
    /// person enters straight into the file. That is this assistant's own
    /// account then: what is in the file wins, and the note is made again.
    static func extra(_ local: Store, main: Store, rebound: Bool = false,
                      legacyBackend: () throws -> String? = { nil }) throws -> View {
        // Only catalogued accounts, service settings and the server directory
        // cross the profile boundary, including in the write capability.
        guard local[backendMigrated] == nil, local[webFallback] == nil else { throw Failure() }
        let main = main.filter { fixed.contains($0.key) || serviceKeys.contains($0.key) || $0.key == ProviderServers.listKey }
        try validateServices(main)
        let legacy = local[bindingKey] == nil
        var raw = local
        var bindings = try local[bindingKey].map(decodeBindings)
        let upgrade = bindings?.services == nil
        if upgrade, raw[WebSearchBackend.secretsSelectionKey] == nil {
            raw[WebSearchBackend.secretsSelectionKey] = try legacyBackend()
        }
        if legacy {
            raw = try compact(normalized(raw), main: main)
            bindings = try raw[bindingKey].map(decodeBindings)
        }
        guard var bindings else { throw Failure() }
        if bindings.services == nil {
            // In a provider-only bootstrap, service fields were local and
            // authoritative. Compare them before discarding any copies.
            try bindServices(&raw, main: main, bindings: &bindings, previous: nil, inherit: false)
        }
        var changed = false
        for profile in [Profile.custom, .local] {
            let pointer = ProviderServers.bindingKey(profile)
            guard let id = bindings.pointers?[pointer], bindings.servers[id] != nil,
                  raw[pointer] == nil, raw[ProviderServers.baseKey(profile)] == nil else { continue }
            raw[pointer] = id
            changed = true
        }
        var store = raw
        store[bindingKey] = nil
        if try resolveServices(&store, main: main, bindings: bindings) { changed = true }
        for key in fixed {
            switch bindings.fixedAccounts[key] {
            case .shared where bindings.bootstrap || raw[key] == nil: store[key] = main[key]
            case .shared: changed = true
            case .privateOverride: if raw[key] == nil { changed = true }
            case .disabled: if raw[key] != nil { changed = true }
            case nil: throw Failure()
            }
        }
        var list = try servers(raw)
        let own = Set(list.map(\.id))
        if own != Set(bindings.privateServers) { changed = true }
        let ids = Set(bindings.privateServers).union(bindings.servers.keys)
        guard Set(bindings.privateServers).isDisjoint(with: bindings.servers.keys),
              Set(bindings.order) == ids, bindings.order.count == ids.count else { throw Failure() }
        let accounts = try servers(main)
        for (id, choice) in bindings.servers where !own.contains(id) {
            if let server = choice.resolve(id: id, in: accounts) { list.append(server) }
        }
        let byID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        list = bindings.order.compactMap { byID[$0] } + list.filter { !ids.contains($0.id) }
        // New accounts can be selected. A disappeared/replaced account
        // cannot be substituted by name, address, carrier, or list order.
        let reserved = Set(bindings.servers.values.map(\.account) + bindings.hidden + bindings.privateServers)
        for account in accounts where !reserved.contains(account.id) && bindings.servers[account.id] == nil {
            var server = account
            server.name = ProviderServers.uniqueName(account.name, in: list)
            list.append(server)
        }
        for profile in [Profile.custom, .local] {
            let key = ProviderServers.bindingKey(profile)
            guard let id = store[key] else { continue }
            if own.contains(id) {
                guard let saved = list.first(where: { $0.id == id && $0.carrier == profile }),
                      let carrier = ProviderServers.carrierState(profile, store),
                      sameAccount(saved, carrier) else { throw Failure() }
                continue
            }
            guard let choice = bindings.servers[id], raw[ProviderServers.baseKey(profile)] == nil,
                  profile != .custom || raw[custom] == nil else { throw Failure() }
            // This assistant uses a key of its own for that server. When the
            // first assistant moves or removes the server, it stays as it
            // was, as this assistant's own: nobody entered the key for
            // another address.
            if bindings.runtime == .privateOverride, profile == .custom, store[active] == profile.rawValue,
               let address = raw[base], let key = raw[slot],
               !list.contains(where: { $0.id == id && same($0.baseURL, address) }) {
                list.removeAll { $0.id == id }
                list.append(choice.server(id: id, address: address, key: key))
                changed = true
            }
            guard let server = list.first(where: { $0.id == id && $0.carrier == profile }) else {
                ProviderServers.clearCarrier(profile, &store)
                if store[active] == profile.rawValue {
                    store[slot] = nil
                    store[base] = nil
                    if profile == .local { store[KeychainHelper.lmStudioModelKey] = nil }
                }
                continue
            }
            store[ProviderServers.baseKey(profile)] = server.baseURL
            if server.keyed { store[custom] = server.apiKey }
        }
        store[ProviderServers.listKey] = list.isEmpty ? nil : ProviderServers.encode(list)
        if bindings.runtime == .shared, let source = source(store) {
            if raw[base] == nil, raw[slot] == nil {
                store[base] = source.address
                store[slot] = store[source.key]
            } else { changed = true }
        }
        if let source = source(store), store[slot] != nil,
           !same(store[base], source.address) { throw Failure(endpointChange) }
        guard changed else {
            return View(store: store, bindings: bindings, main: main, needsMigration: upgrade || bindings.bootstrap)
        }
        guard !rebound, !bindings.bootstrap else { throw Failure() }
        let again = try compact(store, main: main, previous: bindings, priorStore: store)
        var view = try extra(again, main: main, rebound: true)
        view.needsMigration = true
        return view
    }
}
