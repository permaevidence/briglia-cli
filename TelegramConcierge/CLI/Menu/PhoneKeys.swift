import BrigliaLink
import Foundation

// MARK: - API keys and servers from the phone (experimental phone channel, stage S9a: plan §3.9)
//
// `key_add`, `key_replace`, `server_save` and `server_check`, each answered
// by one `provider_result {id, ok, code, status?, state?}`. Behind
// `BRIGLIA_EXPERIMENTAL_PHONE=1` like every phone file: nothing here runs
// without a phone link.
//
// Check, then save only if it works, as one operation: the provider is asked
// once with the key (`SetupAPICore.probe`, the menu's probes), and only when
// it answers is the change prepared (`SettingsCapture`, the setup-api section
// the menu prepares for that key) and committed through this assistant's
// settings writer with pending accepted (origin "phone"). A failed check
// saves nothing. Adding a key never makes the provider the one in use (that
// is a `route_set`); a new key for the provider in use reaches its runtime
// slots, as the menu's save of the lane in use does.
//
// Freshness (plan §3.9 "expect"): `key_add` is create-only, `key_replace`
// names the provider's revision, a server edit names the server's revision
// and address. Each is compared INSIDE the preparation, against the very
// store the preparation captured, so the keys it read become the change's
// preconditions: the writer validates them again at the commit, also when
// the change waited for idle, and a write to them meanwhile drops a waiting
// change (the writer's existing rules; no new writer policy).
//
// Errors never carry provider text: a failed check is reduced to a closed
// reason code here, before anything is recorded or sent, and a result has
// no free text at all. The request, its key and the prepared change are
// never printed or logged.

/// The answer to a provider request. `state` is the entry as it is now
/// (masked), or the check's protocol and models.
struct PhoneProviderResult: Equatable {
    var ok: Bool
    var code: String
    /// `applied` or `pending` for a save that went through.
    var status: String?
    var state: LinkJSON?

    static func refused(_ code: String) -> PhoneProviderResult { PhoneProviderResult(ok: false, code: code) }
}

/// The closed reason codes of a failed check (plan §3.9 "Errors never
/// carry provider text"), from a status number or a transport word only.
enum PhoneKeyReason {
    static let codes = ["key_refused", "no_credit", "unreachable", "timed_out", "model_unavailable", "other"]

    /// A setup-api probe's failure (`{"ok": false, "reason": …}` or an
    /// error object) → its code. Only the HTTP status number and the words
    /// the probe itself adds ("unreachable", "timed out") are looked at.
    static func code(fromProbe payload: [String: Any]) -> String {
        // The key rule's typed refusals (setup-api probes).
        if let typed = (payload["error"] as? [String: Any])?["code"] as? String,
           typed == "insecure_address" || typed == "insecure_redirect" { return "insecure_address" }
        let reason = (payload["reason"] as? String) ?? ((payload["error"] as? [String: Any])?["message"] as? String) ?? ""
        return code(fromText: reason)
    }

    static func code(fromText reason: String) -> String {
        // The key rule refused the address or a redirect: the key was not
        // sent (the phone knows this as `insecure_address`).
        if reason.hasPrefix(KeyedHTTP.addressRefusalPrefix) || reason.hasPrefix(KeyedHTTP.redirectRefusalPrefix) { return "insecure_address" }
        if let status = httpStatus(reason) { return code(status: status) }
        let lower = reason.lowercased()
        if lower.contains("timed out") || lower.contains("timeout") { return "timed_out" }
        if lower.contains("unreachable") || lower.contains("could not connect") || lower.contains("no http response")
            || lower.contains("offline") || lower.contains("connection") { return "unreachable" }
        return "other"
    }

    static func code(status: Int) -> String {
        switch status {
        case 401, 403: return "key_refused"
        case 402, 429: return "no_credit"
        case 404: return "model_unavailable"
        default: return "other"
        }
    }

    static func code(listing error: MenuLocalModelsError) -> String {
        switch error {
        case .badAddress: return "bad_request"
        case .unreachable: return "unreachable"
        case .http(let status): return code(status: status)
        case .noModels: return "model_unavailable"
        // The phone knows `insecure_address` (its own address check); a
        // refused redirect is the same promise: the key was not sent.
        case .insecureAddress, .insecureRedirect: return "insecure_address"
        }
    }

    /// The number after "HTTP " (the probes' own wording), or nil.
    static func httpStatus(_ text: String) -> Int? {
        guard let range = text.range(of: #"HTTP ?([1-5][0-9][0-9])"#, options: .regularExpression) else { return nil }
        let digits = text[range].filter(\.isNumber)
        return Int(digits)
    }
}

/// The provider entries the app names (plan §3.9 "Identifiers", revisions).
enum PhoneProviderEntry {
    static let keyed: [ProviderProfiles.Profile] = [.openrouter, .opencode, .openai]

    /// The secret-store keys that make up a provider's entry: the ones
    /// setup-api's removal of that provider deletes.
    static func keys(_ profile: ProviderProfiles.Profile) -> [String] {
        switch profile {
        case .openrouter:
            return [KeychainHelper.openRouterApiKeyKey, KeychainHelper.openRouterModelKey, KeychainHelper.openRouterReasoningEffortKey,
                    ProviderProfiles.openrouterTextOnlyKey, OpenRouterPinMap.storageKey, OpenRouterPinMap.legacyKey,
                    OpenRouterPinMap.corruptBackupKey]
        case .opencode:
            return [ProviderProfiles.opencodeApiKeyKey, ProviderProfiles.opencodeModelKey, ProviderProfiles.opencodeReasoningEffortKey,
                    ProviderProfiles.opencodeTextOnlyKey]
        case .openai:
            return [ProviderProfiles.openaiApiKeyKey, ProviderProfiles.openaiModelKey, ProviderProfiles.openaiEffortKey,
                    ProviderProfiles.openaiTextOnlyKey]
        default:
            return []
        }
    }

    static func credentialKey(_ profile: ProviderProfiles.Profile) -> String? {
        switch profile {
        case .openrouter: return KeychainHelper.openRouterApiKeyKey
        case .opencode: return ProviderProfiles.opencodeApiKeyKey
        case .openai: return ProviderProfiles.openaiApiKeyKey
        default: return nil
        }
    }

    /// Opaque; changes whenever the entry's key or configuration changes.
    /// A digest of digests (the settings writer's digests), never the key.
    static func revision(_ profile: ProviderProfiles.Profile, store: [String: String]) -> String {
        var pairs: [String: String] = [:]
        for key in keys(profile) { if let value = store[key] { pairs[key] = value } }
        return "r1-" + SettingsDigest.of("briglia-phone-revision-v1\u{0}" + profile.rawValue + "\u{0}" + SettingsDigest.of(pairs: pairs))
    }

    static func revision(_ server: ProviderServers.Server) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = (try? encoder.encode(server)).map { String(decoding: $0, as: UTF8.self) } ?? server.id
        return "r1-" + SettingsDigest.of("briglia-phone-server-revision-v1\u{0}" + SettingsDigest.of(body))
    }

    /// The last four characters of a key, and nothing for a key shorter than
    /// eight (four would be half of it).
    static func lastFour(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), key.count >= 8 else { return nil }
        return String(key.suffix(4))
    }

    /// The categories of waiting or applying settings changes whose writes
    /// touch these keys (nil when the waiting store can't be read).
    static func waiting(touching keys: Set<String>) -> Bool? {
        guard let doc = try? SettingsPendingStore.read() else { return nil }
        for slot in doc.slots.values {
            for change in [slot.staged?.change, slot.active?.change].compactMap({ $0 }) where !change.touchedKeys.isDisjoint(with: keys) {
                return true
            }
        }
        return false
    }

    /// Whether a waiting or applying change rewrites this server's record.
    static func serverWaiting(_ server: ProviderServers.Server) -> Bool? {
        guard let doc = try? SettingsPendingStore.read() else { return nil }
        for slot in doc.slots.values {
            for change in [slot.staged?.change, slot.active?.change].compactMap({ $0 }) {
                if change.deletes.contains(ProviderServers.listKey) { return true }
                guard let written = change.writes[ProviderServers.listKey] else { continue }
                let list = ProviderServers.decode([ProviderServers.listKey: written]) ?? []
                if list.first(where: { $0.id == server.id }) != server { return true }
            }
        }
        return false
    }

    /// One provider as the app's `state.providers` lists it (masked).
    static func json(_ profile: ProviderProfiles.Profile, store: [String: String], active: Bool) -> LinkJSON {
        var members: [LinkJSON.Member] = [
            .init("id", .string(profile.rawValue)), .init("name", .string(profile.displayName)),
            .init("revision", .string(revision(profile, store: store))),
            .init("key_set", .bool(credentialKey(profile).map { !(store[$0] ?? "").isEmpty } ?? false)),
            .init("active", .bool(active)),
        ]
        if let last = lastFour(credentialKey(profile).flatMap { store[$0] }) { members.append(.init("key_last4", .string(last))) }
        if let waiting = waiting(touching: Set(keys(profile))) { members.append(.init("pending", .bool(waiting))) }
        return .object(members)
    }

    /// One server as the app's `state.servers` lists it (masked).
    static func json(_ server: ProviderServers.Server, active: Bool) -> LinkJSON {
        var members: [LinkJSON.Member] = [
            .init("id", .string(server.id)), .init("name", .string(server.name)), .init("address", .string(server.baseURL)),
            .init("model", .string(server.model)), .init("protocol", .string(server.responses ? "responses" : "chat")),
            .init("key_set", .bool(server.keyed)), .init("revision", .string(revision(server))), .init("active", .bool(active)),
        ]
        if let last = lastFour(server.apiKey) { members.append(.init("key_last4", .string(last))) }
        if let effort = server.effort { members.append(.init("effort", .string(effort))) }
        if let waiting = serverWaiting(server) { members.append(.init("pending", .bool(waiting))) }
        return .object(members)
    }
}

@MainActor
struct PhoneKeys {
    weak var manager: ConversationManager?

    /// Selftests only: changes the environment the handlers use (host
    /// listings; a probe the canary does not replace).
    nonisolated(unsafe) static var environmentForTesting: ((inout MenuEnvironment) -> Void)?
    /// Selftests only: awaited after the check answered and before the
    /// preparation (a request held there is "in progress").
    nonisolated(unsafe) static var afterCheckForTesting: (@MainActor (String) async -> Void)?
    /// Selftests only: awaited after the preparation and before the commit.
    nonisolated(unsafe) static var beforeCommitForTesting: (@MainActor (String) async -> Void)?

    private var env: MenuEnvironment {
        var env = MenuEnvironment()
        Self.environmentForTesting?(&env)
        return env
    }

    // MARK: Requests

    func run(_ request: ControlMessage, validity: PhoneRequestValidity) async -> PhoneProviderResult {
        guard validity.isValid else { return .refused("revoked") }
        switch request.type {
        case .keyAdd: return await saveKey(request, replace: false, validity: validity)
        case .keyReplace: return await saveKey(request, replace: true, validity: validity)
        case .serverSave: return await saveServer(request, validity: validity)
        case .serverCheck: return await checkServer(request, validity: validity)
        default: return .refused(PhoneLinkService.unsupportedCode)
        }
    }

    /// Removes every copy of `secret` from what is sent (a second guard: a
    /// result never carries provider text, but a server's model listing is
    /// text a server chose).
    nonisolated static func scrubbed(_ text: String, _ secret: String?) -> String? {
        guard let secret, !secret.isEmpty else { return text }
        return text.contains(secret) ? nil : text
    }

    /// Whether a text field of a request carries a key already saved for
    /// the entry it changes (Codex S9a round 1, C2): it would be sent as
    /// text in the check and saved and shown as text. A saved key of eight
    /// characters or more is refused anywhere in the field; a shorter one
    /// only as the whole field, so an ordinary name or model is not refused
    /// for containing a short word that happens to be a saved key.
    nonisolated static func carries(_ text: String, _ saved: String?) -> Bool {
        guard let saved, !saved.isEmpty else { return false }
        return saved.count >= 8 ? text.contains(saved) : text == saved
    }

    private static func checkpoint(_ validity: PhoneRequestValidity) -> () throws -> Void {
        { if !validity.isValid { throw SetupAPICore.CheckpointRevoked("the phone request lost its authority") } }
    }

    // MARK: key_add, key_replace

    private func saveKey(_ request: ControlMessage, replace: Bool, validity: PhoneRequestValidity) async -> PhoneProviderResult {
        guard let raw = request.text("provider"), let profile = ProviderProfiles.Profile(rawValue: raw),
              PhoneProviderEntry.keyed.contains(profile), let credentialKey = PhoneProviderEntry.credentialKey(profile),
              let key = request.text("key"), !key.isEmpty else { return .refused("bad_request") }
        let expected = replace ? request.value("expect")?.members?.first(where: { $0.name == "revision" })?.value.stringValue : nil
        if replace, expected == nil { return .refused("bad_request") }
        // The store as it is when the preparation starts (plan §3.9), after
        // the profile migration the menu's snapshot and setup-api run first
        // (a no-op on a running assistant, which migrated at its start).
        ProviderProfiles.ensureMigrated()
        guard let store = try? KeychainHelper.strictSnapshot() else { return .refused("error") }
        guard validity.isValid else { return .refused("revoked") }
        let present = !(store[credentialKey] ?? "").isEmpty
        if !replace, present { return .refused("exists") }
        if replace {
            guard present else { return .refused("not_found") }
            guard PhoneProviderEntry.revision(profile, store: store) == expected else { return .refused("stale") }
        }
        // The model the key is saved with.
        let storedModel: String? = {
            let key: String
            switch profile {
            case .openrouter: key = KeychainHelper.openRouterModelKey
            case .opencode: key = ProviderProfiles.opencodeModelKey
            default: key = ProviderProfiles.openaiModelKey
            }
            let value = store[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }()
        let requested = request.text("model")
        // The key typed into another field would be saved and shown as text;
        // so would the key this one replaces (C2).
        if let requested, requested.contains(key) || Self.carries(requested, store[credentialKey]) { return .refused("bad_request") }
        let model: String
        switch profile {
        case .opencode:
            guard let wanted = requested ?? storedModel, OpenCodeGo.choices.contains(where: { $0.id == wanted }) else { return .refused("bad_request") }
            model = wanted
        case .openai:
            guard let wanted = requested ?? storedModel, !wanted.isEmpty, wanted.count <= 200, !wanted.contains(where: \.isWhitespace) else {
                return .refused("bad_request")
            }
            model = wanted
        default:
            // Phone polish §3d: a FIRST key with no model takes the setup
            // preset (and its preset host, below); replacing the key of an
            // install that had a key but never stored a model keeps the
            // model it ran, the runtime fallback, now written explicitly.
            let wanted = requested ?? storedModel
                ?? (replace ? OpenRouterPinMap.implicitDefaultModel : ProviderProfiles.openRouterSetupDefaultModel)
            guard OpenRouterPinMap.isValidModelID(wanted) else { return .refused("bad_request") }
            model = wanted
        }
        // The check: one real request with this key, to the provider it
        // belongs to (the only place the key leaves this computer).
        let env = self.env
        let probe: [String: Any]
        switch profile {
        case .opencode:
            probe = await env.probe(["kind": "opencode", "api_key": key])
        case .openrouter:
            probe = await env.probe(["kind": "openrouter", "api_key": key, "model": model])
        default:
            probe = await env.probe(["kind": "responses", "api_key": key, "model": model,
                                     "base_url": DevProbeOverride.url("https://api.openai.com/v1", dev: "/openai/v1")])
        }
        guard validity.isValid else { return .refused("revoked") }
        guard probe["ok"] as? Bool == true else { return .refused(PhoneKeyReason.code(fromProbe: probe)) }
        if let hook = Self.afterCheckForTesting { await hook(request.requestID ?? "") }
        guard validity.isValid else { return .refused("revoked") }
        // The section the menu prepares for that key (`saveProviderKey` /
        // `saveProvider`), except that adding a key never switches to it.
        // Whether a replacement re-activates (so the key reaches the runtime
        // slots of the provider in use) is decided inside the preparation,
        // from the store it captures (C1, below), never from this earlier
        // read: the route may have moved during the check. A provider
        // without a key cannot be the one in use (`isConfigured`), so a
        // first key never activates.
        var section: [String: Any] = ["profile": profile.rawValue, "api_key": key, "model": model, "activate": false]
        let storedEffort: String? = {
            let key: String
            switch profile {
            case .openrouter: key = KeychainHelper.openRouterReasoningEffortKey
            case .opencode: key = ProviderProfiles.opencodeReasoningEffortKey
            default: key = ProviderProfiles.openaiEffortKey
            }
            let value = store[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }()
        if profile == .openai {
            if let storedEffort { section["effort"] = storedEffort }
        } else {
            section["effort"] = storedEffort ?? "high"
        }
        // The model it ran before: the stored one, or for OpenRouter the
        // runtime fallback of a key-only install (phone polish §3d).
        let effectiveOldModel = storedModel ?? (profile == .openrouter && replace ? OpenRouterPinMap.implicitDefaultModel : nil)
        if replace, model == effectiveOldModel {
            let textOnlyKey: String
            switch profile {
            case .openrouter: textOnlyKey = ProviderProfiles.openrouterTextOnlyKey
            case .opencode: textOnlyKey = ProviderProfiles.opencodeTextOnlyKey
            default: textOnlyKey = ProviderProfiles.openaiTextOnlyKey
            }
            if let raw = store[textOnlyKey] { section["text_only"] = raw == "true" }
        }
        if profile == .openrouter {
            // The menu's host-pin fields (`openRouterPinFields`): the
            // listing is read here, before the commit, with this key.
            let orStore = MenuSnapshot.orStore(from: store)
            section["preset_host_pin"] = true
            section["expected_basis"] = SetupAPICore.basisJSON(OpenRouterPinMap.RoutingBasis.of(orStore),
                                                               settings: OpenRouterProviderPin.settingsDigest(orStore))
            if OpenRouterProviderPin.listingNeeded(store: orStore, newModel: model, presetHostPin: true) {
                guard let listing = try? await OpenRouterProviderPin.hostListing(model: model, apiKey: key, fetch: { m, k in
                    try await env.openRouterHosts(m, k).get()
                }) else { return .refused("other") }
                section["host_listing"] = listing.json
            } else {
                section["host_listing"] = ["skip": true]
            }
            guard validity.isValid else { return .refused("revoked") }
        }
        let outcome = await commit(label: "AI provider key", validity: validity, request: request) {
            // Against the very store this preparation captured: what it
            // reads here becomes the change's preconditions.
            let now = KeychainHelper.load(key: credentialKey) ?? ""
            if !replace, !now.isEmpty { return SetupAPICore.errorResponse(code: "exists", message: "") }
            var prepared = section
            if replace {
                var entry: [String: String] = [:]
                for name in PhoneProviderEntry.keys(profile) { if let value = KeychainHelper.load(key: name) { entry[name] = value } }
                guard !now.isEmpty else { return SetupAPICore.errorResponse(code: "not_found", message: "") }
                guard PhoneProviderEntry.revision(profile, store: entry) == expected else {
                    return SetupAPICore.errorResponse(code: "stale", message: "")
                }
                // C1: the provider in use, read from the captured store; the
                // read is one of the change's preconditions, so a route that
                // moves after the preparation refuses the change (`stale`)
                // at the writer's commit or when a waiting change applies.
                prepared["activate"] = ProviderProfiles.activeProfile() == profile
            }
            return await SetupAPICore.apply(["provider": prepared], ownsLease: true, checkpoint: Self.checkpoint(validity))
        }
        switch outcome {
        case .failed(let code):
            // A key written by another client meanwhile: the writer refuses
            // the create-only change as a conflict; the newer key stays.
            if code == "conflict" {
                let now = KeychainHelper.load(key: credentialKey) ?? ""
                if !replace, !now.isEmpty { return .refused("exists") }
                return .refused("stale")
            }
            return .refused(code)
        case .saved(let status):
            let after = KeychainHelper.loadSnapshot()
            let state = LinkJSON.object([.init("provider", PhoneProviderEntry.json(
                profile, store: after, active: after[ProviderProfiles.activeProfileKey] == profile.rawValue))])
            return PhoneProviderResult(ok: true, code: status, status: status, state: state)
        }
    }

    // MARK: server_save

    private func saveServer(_ request: ControlMessage, validity: PhoneRequestValidity) async -> PhoneProviderResult {
        guard let name = request.text("name"), let rawAddress = request.text("address"), let model = request.text("model"),
              let wire = request.text("protocol") else { return .refused("bad_request") }
        let editing = request.text("server")
        let expect = request.value("expect")?.members
        let expectedAddress = expect?.first(where: { $0.name == "address" })?.value.stringValue
        let expectedRevision = expect?.first(where: { $0.name == "revision" })?.value.stringValue
        if editing != nil, expectedAddress == nil || expectedRevision == nil { return .refused("bad_request") }
        let typedKey = request.text("key")
        // The key typed into another field would be saved and shown as text.
        if let typedKey, !typedKey.isEmpty, [name, rawAddress, model].contains(where: { $0.contains(typedKey) }) {
            return .refused("bad_request")
        }
        guard let base = MenuEnvironment.localBase(rawAddress) else { return .refused("bad_request") }
        guard !model.isEmpty, model.count <= 300, !model.contains(where: \.isWhitespace) else { return .refused("bad_request") }
        ProviderProfiles.ensureMigrated()
        guard let store = try? KeychainHelper.strictSnapshot() else { return .refused("error") }
        guard validity.isValid else { return .refused("revoked") }
        guard let list = ProviderServers.list(store) else { return .refused("servers_damaged") }
        let existing = editing.flatMap { id in list.first { $0.id == id } }
        if editing != nil {
            guard let existing else { return .refused("not_found") }
            guard existing.baseURL == expectedAddress, PhoneProviderEntry.revision(existing) == expectedRevision else {
                return .refused("stale")
            }
        } else if list.count >= ProviderServers.maxServers {
            return .refused("servers_full")
        }
        // The key saved for the server being edited, typed into a text field
        // (C2): a keyless edit would send it as text in the check and save
        // and show it as text. Checked against the address as typed and as
        // normalised.
        if [name, rawAddress, base, model].contains(where: { Self.carries($0, existing?.apiKey) }) { return .refused("bad_request") }
        if ProviderServers.nameProblem(name, in: list, excluding: existing?.id) != nil { return .refused("bad_name") }
        // The key the check is made with: the typed one, else (an edit to
        // the same address) the saved one, read with its address in the
        // same read: a saved key only ever goes to the address it was saved
        // with.
        let effectiveKey: String? = typedKey ?? (existing.flatMap { $0.baseURL == base ? $0.apiKey : nil })
        let responses = wire == "responses"
        if responses, (effectiveKey ?? "").isEmpty { return .refused("bad_request") }
        if !(effectiveKey ?? "").isEmpty, !MenuEnvironment.keySafe(base) { return .refused("insecure_address") }
        let env = self.env
        let probe: [String: Any]
        if let effectiveKey, !effectiveKey.isEmpty {
            probe = await env.probe(["kind": responses ? "responses" : "custom", "base_url": base, "api_key": effectiveKey, "model": model])
        } else {
            probe = await env.probe(["kind": "local", "base_url": base, "model": model])
        }
        guard validity.isValid else { return .refused("revoked") }
        guard probe["ok"] as? Bool == true else { return .refused(PhoneKeyReason.code(fromProbe: probe)) }
        if let hook = Self.afterCheckForTesting { await hook(request.requestID ?? "") }
        guard validity.isValid else { return .refused("revoked") }
        var section: [String: Any] = ["action": "save", "name": name, "base_url": base, "model": model,
                                      "text_only": existing?.textOnly ?? false, "activate": false]
        if let editing { section["id"] = editing }
        if let typedKey { section["api_key"] = typedKey }
        if !(effectiveKey ?? "").isEmpty {
            section["protocol"] = (responses ? ProviderWireProtocol.responses : ProviderWireProtocol.chatCompletions).rawValue
        }
        let outcome = await commit(label: "AI server", validity: validity, request: request) {
            // Against the very store this preparation captured.
            if let editing {
                guard let now = ProviderServers.list()?.first(where: { $0.id == editing }) else {
                    return SetupAPICore.errorResponse(code: "not_found", message: "")
                }
                guard now.baseURL == expectedAddress, PhoneProviderEntry.revision(now) == expectedRevision else {
                    return SetupAPICore.errorResponse(code: "stale", message: "")
                }
            }
            return await SetupAPICore.apply(["server": section], ownsLease: true, checkpoint: Self.checkpoint(validity))
        }
        switch outcome {
        case .failed(let code):
            return .refused(code == "conflict" ? "stale" : code)
        case .saved(let status):
            let after = KeychainHelper.loadSnapshot()
            let active = ProviderServers.activeServerID(after)
            let saved = ProviderServers.list(after)?.first { server in
                editing.map { server.id == $0 } ?? (server.name.lowercased() == name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
            let state = saved.map { LinkJSON.object([.init("server", PhoneProviderEntry.json($0, active: $0.id == active))]) }
            return PhoneProviderResult(ok: true, code: status, status: status, state: state)
        }
    }

    // MARK: server_check

    /// The menu's "Find models", then one check with the first model:
    /// Responses first when a key is given (where the menu tries it), then
    /// Chat Completions; a server without a key answers Chat Completions.
    /// Saves nothing.
    private func checkServer(_ request: ControlMessage, validity: PhoneRequestValidity) async -> PhoneProviderResult {
        guard let rawAddress = request.text("address"), let base = MenuEnvironment.localBase(rawAddress) else { return .refused("bad_request") }
        let key = request.text("key")
        if let key, !key.isEmpty, rawAddress.contains(key) { return .refused("bad_request") }
        if !(key ?? "").isEmpty, !MenuEnvironment.keySafe(base) { return .refused("insecure_address") }
        let env = self.env
        let listed = await env.localModels(base, (key ?? "").isEmpty ? nil : key)
        guard validity.isValid else { return .refused("revoked") }
        let models: [String]
        switch listed {
        case .failure(let error): return .refused(PhoneKeyReason.code(listing: error))
        case .success(let ids):
            models = ids.compactMap { id in
                guard id.utf8.count <= 200, !id.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
                return Self.scrubbed(id, key)
            }
        }
        guard let first = models.first else { return .refused("model_unavailable") }
        if let hook = Self.afterCheckForTesting { await hook(request.requestID ?? "") }
        guard validity.isValid else { return .refused("revoked") }
        var answered: String?
        var lastFailure: [String: Any] = [:]
        let attempts: [String] = (key ?? "").isEmpty ? ["local"] : ["responses", "custom"]
        for kind in attempts {
            var body: [String: Any] = ["kind": kind, "base_url": base, "model": first]
            if let key, !key.isEmpty { body["api_key"] = key }
            let probe = await env.probe(body)
            guard validity.isValid else { return .refused("revoked") }
            if probe["ok"] as? Bool == true { answered = kind == "responses" ? "responses" : "chat"; break }
            lastFailure = probe
        }
        guard let answered else { return .refused(PhoneKeyReason.code(fromProbe: lastFailure)) }
        let state = LinkJSON.object([.init("protocol", .string(answered)),
                                     .init("models", .array(models.prefix(50).map { .string($0) }))])
        return PhoneProviderResult(ok: true, code: "checked", state: state)
    }

    // MARK: The commit

    private enum Outcome { case saved(String), failed(String) }

    /// Prepares `body` (setup-api code inside the capture) and commits it
    /// through this assistant's writer, with the request's authority as
    /// the writer's own check at its decision point and before staging.
    private func commit(label: String, validity: PhoneRequestValidity, request: ControlMessage,
                        _ body: () async -> [String: Any]) async -> Outcome {
        guard let manager else { return .failed("error") }
        let (change, prepared) = await SettingsCapture.prepare(origin: "phone", label: label, acceptPending: true, body)
        guard let change else {
            let code = (prepared["error"] as? [String: Any])?["code"] as? String ?? "refused"
            switch code {
            case "exists", "stale", "not_found", "servers_full", "servers_damaged": return .failed(code)
            case "superseded", "cancelled": return .failed(validity.isValid ? "refused" : "revoked")
            default: return .failed(validity.isValid ? "refused" : "revoked")
            }
        }
        guard validity.isValid else { return .failed("revoked") }
        if change.isNoop { return .saved("applied") }
        if let hook = Self.beforeCommitForTesting { await hook(request.requestID ?? "") }
        guard validity.isValid else { return .failed("revoked") }
        let checkpoint = Self.checkpoint(validity)
        let still = UncheckedCheckpoint(checkpoint)
        let result = await manager.settingsWriter.commit(change, stillValid: { try still.call() })
        switch result.state {
        case .applied: return .saved("applied")
        case .pending: return .saved("pending")
        case .busy: return .failed("busy")
        case .uncertain: return .failed("uncertain")
        case .partial: return .failed("partial")
        case .refused:
            if result.code == "conflict" { return .failed("conflict") }
            if result.code == "admission" { return .failed(validity.isValid ? "busy" : "revoked") }
            return .failed(validity.isValid ? "refused" : "revoked")
        case .error: return .failed("error")
        }
    }
}
