import BrigliaLink
import Foundation

// MARK: - A phone's route change (experimental phone channel, stage S8: plan §3.8 `route_set`)
//
// `/provider`, `/model`, `/effort` and `/orprovider` refuse while a turn runs,
// so the app's route changes are not commands: each is prepared with the
// browser menu's own preparation rules (this file drives the page's actions
// on a `MenuWorkflow` of its own) and committed through this assistant's
// settings writer with pending accepted, exactly as the live hub does
// (`MenuHost.wireLive`, origin "phone"): applied at once when Briglia is
// idle, staged until it is otherwise. Before that, the request's `expect`
// is compared with the store as it is when the preparation starts; the
// menu's own guard compares again at its barrier.
//
// One change per request (provider, server, model, effort, or the
// OpenRouter host: Briglia's choice, OpenRouter's, or, since the host
// picker, one named company the phone's listing offered, checked against a
// fresh listing before it is saved). Full-tag variants, several hosts at
// once, a server's model and the OpenAI API profile's settings are not
// offered here (stage S9a, Telegram/terminal `/orprovider`).

/// The route Briglia runs on, as the app shows it and names it back in
/// `expect`. Read from the secret store only (nothing is written, no
/// migration runs).
struct PhoneRoute: Equatable {
    /// `chatgpt`, `opencode`, `openrouter`, `openai`, `server`; nil when
    /// nothing is set up.
    var provider: String?
    var server: String?
    /// For ChatGPT: `siwc` (Sign in with ChatGPT) or `legacy`.
    var route: String?
    var model: String?
    var effort: String?
    /// For OpenRouter: a digest of the per-model host map, the legacy pin
    /// and the model (what the menu's `expected_basis` compares).
    var basis: String?

    /// Read from `store` only (stage S8, Codex round 2, C4: the basis a
    /// Sign in with ChatGPT activation is checked against is the very
    /// snapshot it was prepared from). Same values as the profile readers.
    static func current(_ store: [String: String] = KeychainHelper.loadSnapshot()) -> PhoneRoute {
        func value(_ key: String) -> String? {
            let trimmed = store[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
        var out = PhoneRoute()
        guard let active = value(ProviderProfiles.activeProfileKey).flatMap(ProviderProfiles.Profile.init(rawValue:)) else { return out }
        switch active {
        case .chatgpt:
            out.provider = "chatgpt"
            let siwc = SIWCSurface.route(store) == "siwc"
            out.route = siwc ? "siwc" : "legacy"
            out.model = value(ChatGPTRoute.routeKey) == "siwc" ? value(ChatGPTRoute.siwcModelKey) : value(ProviderProfiles.subscriptionModelKey)
            out.effort = siwc ? store[ChatGPTRoute.siwcEffortKey] : value(ProviderProfiles.subscriptionEffortKey)
        case .custom, .local:
            out.provider = "server"
            out.server = ProviderServers.activeServerID(store)
            let server = out.server.flatMap { id in ProviderServers.list(store)?.first { $0.id == id } }
            out.model = server?.model
            out.effort = server?.effort
        case .openai:
            out.provider = active.rawValue
            out.model = value(ProviderProfiles.openaiModelKey)
            out.effort = value(ProviderProfiles.openaiEffortKey)
        case .opencode:
            out.provider = active.rawValue
            out.model = value(ProviderProfiles.opencodeModelKey)
            out.effort = value(ProviderProfiles.opencodeReasoningEffortKey)
        case .openrouter:
            out.provider = active.rawValue
            // (As `ProviderProfiles.configuredModel(.openrouter)`: only with
            // a key, then its runtime default when no model is saved.)
            out.model = value(KeychainHelper.openRouterApiKeyKey) == nil ? nil
                : (value(KeychainHelper.openRouterModelKey) ?? OpenRouterPinMap.implicitDefaultModel)
            out.effort = value(KeychainHelper.openRouterReasoningEffortKey)
        }
        if active == .openrouter {
            let basis = OpenRouterPinMap.RoutingBasis.of(MenuSnapshot.orStore(from: store))
            out.basis = "or-" + Self.digest("\(basis.mapTag)|\(basis.legacyRaw ?? "")|\(basis.effectiveModel ?? "")")
        }
        return out
    }

    /// FNV-1a, 64 bits, as hex: a change detector for the basis (the menu
    /// compares the full basis again at its barrier).
    static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    var json: LinkJSON {
        var members: [LinkJSON.Member] = []
        func add(_ name: String, _ value: String?) { if let value, !value.isEmpty { members.append(.init(name, .string(value))) } }
        add("provider", provider)
        add("server", server)
        add("route", route)
        add("model", model)
        add("effort", effort)
        add("basis", basis)
        return .object(members)
    }
}

@MainActor
final class PhoneRoutes {
    private weak var manager: ConversationManager?
    private var workflow: MenuWorkflow?

    /// Selftests only: changes the menu environment after the live wiring
    /// (fake probes and host listings: no test reaches a provider).
    nonisolated(unsafe) static var environmentForTesting: ((inout MenuEnvironment) -> Void)?

    static let changes = ["provider", "server", "model", "effort", "host"]

    init(manager: ConversationManager) {
        self.manager = manager
    }

    /// The page's state machine, wired to this assistant's writer.
    private func menu() async -> MenuWorkflow? {
        if let workflow { return workflow }
        guard let manager else { return nil }
        var env = MenuEnvironment()
        env.live = MenuLive(mode: "phone", stop: {})
        MenuHost.wireLive(&env, manager: manager, origin: "phone")
        Self.environmentForTesting?(&env)
        let made = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
        made.origin = "phone"
        // The result's lines are English (the app shows its own words for
        // the codes; the lines are the computer's detail).
        _ = await made.handle(["action": "lang", "lang": "en"])
        workflow = made
        return made
    }

    /// Selftests only: runs after the page step was prepared and before it
    /// is handed to the page (a delayed preparation, Codex round 1 R2).
    nonisolated(unsafe) static var beforeStepForTesting: (@MainActor () async -> Void)?

    /// Selftests only: the page made and loaded, as a first request makes
    /// it (its load may settle a legacy local endpoint into a named server).
    func prepareForTesting() async { if let menu = await menu() { await menu.reload() } }

    func apply(_ request: ControlMessage, validity: PhoneRequestValidity) async -> PhoneRequestResult {
        let named = Self.changes.filter { request.has($0) }
        guard named.count == 1, let change = named.first, let value = request.text(change), !value.isEmpty else {
            return Self.refused("bad_request", "One change per request: a provider, a server, a model, a thinking effort or the host.")
        }
        guard validity.isValid, let menu = await menu() else { return Self.refused("error", "Briglia has stopped; nothing was saved.") }
        // The basis the page showed, against the store as it is now.
        await menu.reload()
        guard validity.isValid else { return Self.refused("revoked", "") }
        let current = PhoneRoute.current()
        if let refusal = Self.checkExpect(request, current: current, change: change) { return refusal }
        guard let body = Self.action(change, value, current: current) else {
            return Self.refused("unsupported", "This change can't be made from the phone for the provider in use.")
        }
        if let hook = Self.beforeStepForTesting { await hook() }
        // (Codex round 1, R4) The request's authority and its `expect` go
        // into the page's step with it, per request: checked at the step's
        // own checkpoints and decision point, after its probe and waits.
        let scope = MenuWorkflow.RequestScope(
            authority: { validity.isValid ? nil : "revoked" },
            basis: { store in Self.checkExpect(request, current: PhoneRoute.current(store), change: change)?.code })
        let reply = await menu.handle(body, scope: scope)
        if let failure = scope.failure {
            return failure == "revoked" ? Self.refused("revoked", "")
                : Self.refused(failure, failure == "stale" ? Self.staleLine : "Nothing was saved.")
        }
        guard let reply else { return Self.refused("error", "Nothing was saved.") }
        let message = reply["message"] as? String
        if reply["ok"] as? Bool == true {
            return PhoneRequestResult(ok: true, code: scope.pending ? "pending" : "applied", lines: message.map { [$0] } ?? [])
        }
        if reply["superseded"] as? Bool == true { return Self.refused("superseded", "A newer change replaced this one; nothing was saved.") }
        if message == menu.staleMessage { return Self.refused("stale", message ?? "") }
        // (Codex round 2, C4) Refused while the settings it was chosen
        // against are no longer the stored ones (the writer found the route
        // changed after the basis was checked): `stale`, as before the step.
        if Self.checkExpect(request, current: PhoneRoute.current(), change: change) != nil { return Self.refused("stale", Self.staleLine) }
        // (Host picker plan §8.6, §9.2) A named host's own refusals carry
        // their code; checked after every branch above, right before the
        // generic one. The line is the page's fixed sentence.
        if let code = scope.refusalCode { return Self.refused(code, message ?? "Nothing was saved.") }
        return Self.refused("refused", message ?? "Nothing was saved.")
    }

    nonisolated static let staleLine = "Your settings were changed elsewhere since the app showed them, so nothing was saved. Read them again and try once more."

    nonisolated static func refused(_ code: String, _ line: String) -> PhoneRequestResult {
        PhoneRequestResult(ok: false, code: code, lines: line.isEmpty ? [] : [line])
    }

    /// `expect` must name the route the change was chosen against: the
    /// provider (and the server, when a server runs), the model, the ChatGPT
    /// route on ChatGPT, the effort for an effort change and the basis for a
    /// host change. Every member it names must be the stored value.
    nonisolated static func checkExpect(_ request: ControlMessage, current: PhoneRoute, change: String) -> PhoneRequestResult? {
        guard let expect = request.value("expect"), let members = expect.members else {
            return refused("bad_request", "The request does not say which settings it was chosen against.")
        }
        let stored: [String: String?] = ["provider": current.provider, "server": current.server, "route": current.route,
                                         "model": current.model, "effort": current.effort, "basis": current.basis]
        // (A member is required only when the store has a value for it; a
        // member the request names for a value the store does not have is
        // stale below.)
        var required = ["provider", "model", "server", "route"]
        if change == "effort" { required.append("effort") }
        if change == "host" { required.append("basis") }
        let names = members.map(\.name)
        for name in required where (stored[name] ?? nil) != nil && !names.contains(name) {
            return refused("bad_request", "The request does not say which \(name) it was chosen against.")
        }
        for member in members {
            guard let wanted = member.value.stringValue, let have = stored[member.name] ?? nil, LinkText.same(wanted, have) else {
                return refused("stale", staleLine)
            }
        }
        return nil
    }

    /// The page action for one change.
    static func action(_ change: String, _ value: String, current: PhoneRoute) -> [String: Any]? {
        switch change {
        case "provider":
            guard ["chatgpt", "opencode", "openrouter", "openai"].contains(value) else { return nil }
            // (Codex round 1, R3) ChatGPT whose saved selection is Sign in
            // with ChatGPT takes that route, not the legacy login's.
            if value == "chatgpt", SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()) {
                return ["action": "chatgpt_use", "route": "siwc"]
            }
            return ["action": "lane_select", "lane": value]
        case "server":
            return ["action": "lane_select", "lane": "server", "id": value]
        case "effort":
            return ["action": "effort", "effort": value]
        case "host":
            guard current.provider == "openrouter", let model = current.model else { return nil }
            if value == "default" || value == "automatic" { return ["action": "provider_host", "model": model, "choice": value] }
            // (Host picker) One company by its base slug: the page's step
            // refuses anything not in its normalized form, a full tag and a
            // reserved word (`Unknown choice.`, `refused`), and pins only a
            // company a fresh listing shows serving the model in use.
            return ["action": "provider_host", "model": model, "choice": "pin", "host": value]
        case "model":
            switch current.provider {
            case "chatgpt":
                var body: [String: Any] = ["action": "chatgpt_model", "model": value]
                // The Telegram command's repair of a stored effort the new
                // model does not take (`+ModelCommands`): the page's own
                // repair would fall back to `high`.
                if let effort = current.effort, let repaired = ResponsesAdapter.compatibleEffort(effort, model: value), repaired != effort {
                    body["effort"] = repaired
                }
                return body
            case "opencode":
                var body: [String: Any] = ["action": "provider_model", "profile": "opencode", "model": value]
                if let effort = current.effort, let repaired = OpenCodeGo.compatibleEffort(effort, for: value), repaired != effort {
                    body["effort"] = repaired
                }
                return body
            case "openrouter":
                return ["action": "provider_model", "profile": "openrouter", "model": value]
            default:
                return nil
            }
        default:
            return nil
        }
    }
}
