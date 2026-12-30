import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - What the menu shows

/// A read of everything the overview displays. Cheap reads only; the
/// toolchain doctor (seconds) is loaded separately.
struct MenuSnapshot: Equatable {
    enum ChatGPT: Equatable {
        case signedOut
        case loginRequired
        case signedIn(active: Bool, model: String, effort: String, generation: String)
    }

    /// One non-ChatGPT provider profile as the menu shows it.
    struct Provider: Equatable {
        var configured = false
        var model = ""
        var effort = ""
        var textOnly = false
        var endpoint = ""
        var keyMasked: String?
        /// Custom endpoint only: it speaks the Responses protocol.
        var responses = false
    }

    /// One named server (ProviderServers) as the menu shows it. The key
    /// itself never reaches the snapshot, only its masked form.
    struct Server: Equatable {
        var id = ""
        var name = ""
        var endpoint = ""
        var model = ""
        var effort = ""
        var textOnly = false
        var keyMasked: String?
        var keyed = false
        var responses = false
    }

    var userName = ""
    var assistantName = AssistantName.defaultName
    /// Setup may still ask for the first assistant's name and character.
    var assistantIsNew = false
    var assistantCharacter: String?
    var chatgpt: ChatGPT = .signedOut
    /// Display name of the active main provider when it is NOT ChatGPT.
    var otherProvider: String?
    /// The active provider profile (raw value), nil when none is set.
    var activeProfile: String?
    /// The OpenCode Go, OpenRouter, local and custom-endpoint profiles, by
    /// raw value (the menu's Local lane shows local, or custom when the
    /// server needs an API key).
    var providers: [String: Provider] = [:]
    /// Named servers (the local-server / custom-endpoint profiles carry
    /// them), in saved order; `activeServer` is the one Briglia runs on.
    var servers: [Server] = []
    var activeServer: String?
    /// The non-secret store keys the per-model OpenRouter host rules read
    /// (model, key presence as "set", the per-model map, the legacy pin,
    /// the active profile/provider). Every host display and the routing
    /// basis are derived from it with the same pure functions setup-api uses.
    var orStore: [String: String] = [:]
    /// The current OpenRouter model's stored pin, empty = automatic.
    var openRouterPin: [String] { OpenRouterProviderPin.pinnedSlugs(store: orStore) }
    var openRouterBasis: OpenRouterPinMap.RoutingBasis { OpenRouterPinMap.RoutingBasis.of(orStore) }
    /// `settingsDigest` of this snapshot: the page's full applicable
    /// OpenRouter settings basis, enforced inside setup-api's locked write.
    var openRouterSettings: String { OpenRouterProviderPin.settingsDigest(orStore) }

    /// The same projection setup-api digests for `expected_basis.settings`
    /// (effort and both vision slots included, the key only as "set").
    static func orStore(from store: [String: String]) -> [String: String] {
        OpenRouterProviderPin.settingsProjection(store)
    }
    /// The saved server list doesn't decode (every server action refuses).
    var serversDamaged = false
    var telegramConfigured = false
    var telegramChatId = ""
    var serperMasked: String?
    var jinaMasked: String?
    /// Free keyless search (KEYLESS_WEB plan A.7): effective state, and why
    /// it can't be switched on here (withdrawn / forced off by environment).
    var freeSearchOn = true
    var freeSearchLocked: String?
    var openAIMasked: String?
    /// The image backend that serves a request now (MediaRouting), nil when
    /// none has its key: the replies say "images" only when they do go
    /// through OpenRouter.
    var imageVia: MediaRouting.ImageBackend?
    /// The OCR route now (MediaRouting.ocrRoute), nil when it has no key.
    var ocrVia: MediaRouting.OCRRoute?
    var emailProvider = "none"
    var agentMailMasked: String?
    var agentMailInbox = ""
    var agentMailCLIInstalled = false
    // This computer
    var fdaGranted = true           // macOS only
    /// The Briglia app runs the assistant (or opened this page while it is
    /// off): the access is the app's, and Telegram is one way among others.
    var underApp = false
    var terminalApp = "your terminal"
    var keepAwakeOK = true
    var keepAwakeSummary = ""
    var keepAwakeGnomeFixable = false
    var keepAwakeMaskable = false
    var ubuntuTouch = false
    var setupComplete = false

    var chatgptReady: Bool {
        if case .signedIn(let active, _, _, _) = chatgpt { return active }
        return false
    }
    /// No lane is in use yet (a fresh setup).
    var noLaneActive: Bool { activeProfile == nil && !chatgptReady }
}

/// A saved server's key as it may be used for one outbound request.
enum MenuServerCredential: Equatable {
    /// The stored record is at the expected address; its key (nil = none).
    case key(String?)
    /// The record moved to another address or was removed since the page
    /// loaded: send nothing.
    case moved

    static func resolve(_ record: ProviderServers.Server?, expectedBase: String) -> MenuServerCredential {
        guard let record, let stored = ProviderServers.normalizeBase(record.baseURL),
              let expected = ProviderServers.normalizeBase(expectedBase), stored == expected else { return .moved }
        return .key(record.keyed ? record.apiKey : nil)
    }
}

/// Why a local server's model list couldn't be read.
enum MenuLocalModelsError: Error, Equatable {
    case badAddress
    case unreachable
    case http(Int)
    case noModels
    /// The key rule (KeyedHTTP): the address is not https and not on the
    /// user's network, so the key was not sent.
    case insecureAddress
    /// The server redirected where the key rule does not let the key go.
    case insecureRedirect
}

/// Outcome of looking for the user's first message to a fresh bot.
enum MenuTelegramScan: Equatable {
    case found(chatId: String, name: String)
    case waiting
    case failed(String)
}

// MARK: - Side effects (every one behind a closure, for the selftest)

/// Why a ChatGPT sign-in is refused.
enum MenuLoginBlock: Equatable {
    /// ChatGPT is the active provider with a working login: replacing it
    /// under the running agent would leave it on a stale login.
    case activeLogin
    /// A /subscription login started from Telegram is still waiting.
    case telegramLogin
}

/// Set while the current task holds the live settings barrier, so the
/// writes it makes don't try to take it again.
enum MenuBarrier {
    @TaskLocal static var held = false
}

/// The menu served by a RUNNING Briglia (the live hub): saves go through
/// the agent's idle gate and reload its settings (wired into `apply` and
/// `subscription` by `MenuHost`); Stop ends the running agent.
struct MenuLive {
    /// "service" (the Linux background service) or "terminal" (a Briglia
    /// running in a terminal window).
    var mode: String
    /// Stops the running Briglia once the page said goodbye. Linux service:
    /// stopped and off at boot; terminal: a graceful shutdown.
    var stop: @Sendable () -> Void
    /// Under a host only (nil otherwise): decides the Stop now, in the
    /// page's own action, by recording the durable intent. Anything but
    /// `stopping`: it was not recorded, and the page stays open with the
    /// reason. `stop` then only carries the accepted shutdown out.
    var hostedStop: (@MainActor @Sendable () -> HostedStop)? = nil

    enum HostedStop: Equatable, Sendable {
        /// The stop is recorded (by this press or before it).
        case stopping
        /// The intent could not be written: Briglia keeps running.
        case notSaved
        /// Briglia is already closing for another reason and this press
        /// came too late to be recorded.
        case closing
    }
}

struct MenuEnvironment {
    /// Set when the page is served by the running Briglia.
    var live: MenuLive?
    /// (Phone polish Part B, R6 sweep) The running Briglia's switch admission
    /// for menu work that writes what the setup → full switch reads (the
    /// email tool install). Offline there is no switch: always admitted.
    var switchAdmit: () async -> Bool = { true }
    var switchRelease: () async -> Void = {}
    var isLinux: Bool = {
        #if os(Linux)
        return true
        #else
        return false
        #endif
    }()
    /// Whether a browser on THIS machine can complete the ChatGPT callback
    /// (a desktop session, not SSH). Decides which sign-in option is first.
    var browserLikely: Bool = MenuEnvironment.defaultBrowserLikely()
    /// The Briglia app's own access to files, on a page the app opened in
    /// Terminal while the assistant is off. nil: not such a page.
    var appAccess: () -> Bool? = { MenuAppAccess.full() }
    /// The page has no Start and Stop, and says where they are.
    var otherAssistant = MenuChild.ofAnother
    /// First guess for the page language ("it" or "en"); the page's flag
    /// switch changes it.
    var language: String = MenuEnvironment.defaultLanguage()
    /// The dashboard's read-only Security note (security plan Phase 0):
    /// pins and pending OS updates, never a child process on this call (the
    /// host check runs in the background, at most every 6 h).
    var security: () -> [String: Any] = { SecurityStatusCache.shared.menuPayload() }
    /// The update-check switch (security plan v8 §5.6).
    var setUpdateCheck: (Bool) throws -> Void = { try UpdateNoticeStore.setEnabled($0, paths: .live, now: Date()) }

    var snapshot: () async -> MenuSnapshot = { await MenuEnvironment.liveSnapshot() }
    var toolchainStatus: () async -> ToolchainService.DesktopStatus = {
        await Task.detached(priority: .userInitiated) { ToolchainService.desktopStatus() }.value
    }
    /// setup-api probe (same request/response shape).
    var probe: ([String: Any]) async -> [String: Any] = { await SetupAPICore.probe($0) }
    /// setup-api apply, prepared here and committed by the one settings
    /// writer (KEYLESS_WEB_AND_LIVE_MENU plan Part B): the running Briglia,
    /// or — when none runs — this process under the instance lease for the
    /// commit only. The checkpoint is the operation's ticket: it is called
    /// during preparation and right before the commit, so a revoked or
    /// superseded action writes nothing. A route change while Briglia is
    /// busy comes back `state: "pending"` (it applies at the next idle point).
    var apply: ([String: Any], @escaping () throws -> Void) async -> [String: Any] = {
        await MenuSettings.apply($0, checkpoint: $1)
    }
    /// Subscription setup actions (status/select/probe/logout), same checkpoint.
    var subscription: ([String: Any], @escaping () throws -> Void) async -> [String: Any] = {
        await MenuSettings.subscription($0, checkpoint: $1)
    }
    /// A finished sign-in's publication (a settings commit, plan B.5).
    var publishLogin: (_ write: SubscriptionLogin.Commit, _ checkpoint: @escaping @Sendable () throws -> Void) async throws -> MenuSettings.Published = {
        try await MenuSettings.publishLogin($0, checkpoint: $1)
    }
    /// The offline menu's Telegram pairing step holds the instance lease
    /// (plan B.9); the live hub never pairs.
    var pairing = MenuPairingLease()
    /// Waiting and recent settings results for the page.
    var pendingLines: (_ lang: String) -> [String] = { MenuSettings.pendingLines(lang: $0) }
    /// ChatGPT sign-in. `commit` wraps the final credential write (see
    /// `SubscriptionLogin.commitHook`): the menu checks the action is still
    /// valid, refuses to replace a working active login, and on the live
    /// hub holds the agent's settings barrier across the commit and the
    /// switch to it.
    var browserLogin: (_ show: @escaping @Sendable (String) -> Void, _ commit: @escaping SubscriptionLogin.CommitHook) async throws -> Void = { show, commit in
        var login = SubscriptionLogin(); login.commitHook = commit
        _ = try await login.browser { show($0) }
    }
    var deviceLogin: (_ show: @escaping @Sendable (String, String) -> Void, _ commit: @escaping SubscriptionLogin.CommitHook) async throws -> Void = { show, commit in
        var login = SubscriptionLogin(); login.commitHook = commit
        _ = try await login.device { show($0, $1) }
    }
    /// Why a ChatGPT sign-in can't start (or commit) right now, nil when it
    /// can. The live hub adds a Telegram /subscription login in progress.
    var loginBlock: () async -> MenuLoginBlock? = {
        (try? SubscriptionSetup.checkLoginReplacement()) == nil ? .activeLogin : nil
    }
    /// Groups a stale check with the write that depends on it. Since the
    /// live menu (plan Part B) the settings writer admits every write itself
    /// (a key replacement now, a route change at an idle point), so this no
    /// longer waits for an idle agent; it only runs `body`.
    var barrier: (_ wait: Double, _ body: () async throws -> Void) async throws -> Bool = { _, body in
        try await MenuBarrier.$held.withValue(true) { try await body() }
        return true
    }
    /// The model ids a local OpenAI-compatible server offers (GET /models),
    /// or why it couldn't be asked.
    var localModels: (_ baseURL: String, _ apiKey: String?) async -> Result<[String], MenuLocalModelsError> = { await MenuEnvironment.listLocalModels(baseURL: $0, apiKey: $1) }
    /// A named server's saved API key, bound to the address it was saved
    /// with (never sent to the page; reused to list its models or check a
    /// new model on the same address). Address and key come from ONE fresh
    /// read of the stored record: when that record's address is no longer
    /// `expectedBase` (edited elsewhere) or it was removed, the answer is
    /// `.moved` and nothing may be sent.
    var serverCredential: (_ id: String, _ expectedBase: String) -> MenuServerCredential = { id, expectedBase in
        MenuServerCredential.resolve(ProviderServers.list()?.first { $0.id == id }, expectedBase: expectedBase)
    }
    /// Full store only for the input check. The page snapshot masks credentials.
    var modelInputStore: () -> [String: String] = { KeychainHelper.loadSnapshot() }
    /// The saved API key of a provider profile (never sent to the page;
    /// used to check a new model before switching to it).
    var providerKey: (ProviderProfiles.Profile) -> String? = { profile in
        let name: String
        switch profile {
        case .opencode: name = ProviderProfiles.opencodeApiKeyKey
        case .openrouter: name = KeychainHelper.openRouterApiKeyKey
        case .custom: name = ProviderProfiles.customApiKeyKey
        default: return nil
        }
        guard let v = KeychainHelper.load(key: name)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }
    /// OpenRouter's host list for a model (`GET /models/{id}/endpoints`,
    /// the listing `/orprovider` validates against). Used for the new-setup
    /// default host and to re-check a stored pin when the model changes.
    var openRouterHosts: (_ model: String, _ apiKey: String) async -> Result<[OpenRouterProviderPin.Endpoint], Error> = {
        await OpenRouterProviderPin.listing(model: $0, apiKey: $1)
    }
    /// The same listing asked afresh, never answered from a cache (host
    /// picker plan §8.4): the company list and the check before a named
    /// company is pinned.
    var openRouterHostsUncached: (_ model: String, _ apiKey: String) async -> Result<[OpenRouterProviderPin.Endpoint], Error> = { model, key in
        do { return .success(try await OpenRouterProviderPin.fetchEndpoints(model: model, apiKey: key, cachePolicy: .reloadIgnoringLocalCacheData)) }
        catch { return .failure(error) }
    }
    var telegramScan: (_ token: String, _ since: Date) async -> MenuTelegramScan = { await MenuEnvironment.scanTelegram(token: $0, since: $1) }
    var telegramChatProbe: (_ token: String, _ chatId: String) async -> SetupAPICore.TelegramChatProbe = {
        await SetupAPICore.telegramChatProbe(token: $0, chatId: $1)
    }
    var openURL: (String) -> Void = { QuickSetupSession.openBrowser($0) }
    var markComplete: () async -> Bool = { await MenuSettings.markComplete() }
    /// Linux: whether a systemd user session can run the background service
    /// (the quick setup's preflight check).
    var systemdSessionAvailable: () -> Bool = {
        #if os(Linux)
        return AgentServiceSupport.systemdUserSessionAvailable()
        #else
        return true
        #endif
    }
    /// The quick setup's system-step seams (Full Disk Access pane, keep-awake
    /// fixes, toolchain installers, AgentMail CLI) — reused as-is so both
    /// setups install exactly the same things.
    var quick = QuickSetupEnvironment()
    /// The Assistants page (§28.3).
    var assistants = MenuAssistantsEnvironment()
    /// Phone app card (experimental phone channel, stage S6).
    var phone = MenuPhoneEnvironment()

    // MARK: Live implementations

    static func defaultLanguage() -> String {
        let env = ProcessInfo.processInfo.environment
        let candidates = Locale.preferredLanguages + [env["LC_ALL"] ?? "", env["LANG"] ?? ""]
        return candidates.contains { $0.lowercased().hasPrefix("it") } ? "it" : "en"
    }

    /// Texts that also go to a chat carry both languages: "English. / Italiano."
    /// Where the reader's language is known, only that half. A text that
    /// can't be split for certain stays whole.
    static func oneLanguage(_ text: String, _ language: String) -> String {
        let halves = text.components(separatedBy: ". / ")
        guard halves.count == 2 else { return text }
        return language == "it" ? halves[1] : halves[0] + "."
    }

    static func defaultBrowserLikely() -> Bool {
        #if os(macOS)
        return ProcessInfo.processInfo.environment["SSH_CONNECTION"] == nil
        #else
        let env = ProcessInfo.processInfo.environment
        if env["SSH_CONNECTION"] != nil { return false }
        return (env["DISPLAY"].map { !$0.isEmpty } ?? false) || (env["WAYLAND_DISPLAY"].map { !$0.isEmpty } ?? false)
        #endif
    }

    static func liveSnapshot() async -> MenuSnapshot {
        ProviderProfiles.ensureMigrated()
        var s = MenuSnapshot()
        s.userName = KeychainHelper.load(key: KeychainHelper.userNameKey) ?? ""
        s.assistantName = AssistantName.current()
        let first = MachineDirectory().firstAssistant()
        s.assistantIsNew = first?.isNew == true
        s.assistantCharacter = first?.character.rawValue
        let active = ProviderProfiles.activeProfile()
        let siwcStored = KeychainHelper.loadSnapshot()
        if SIWCSurface.route(siwcStored) == "siwc" {
            // Sign in with ChatGPT selected (SIWC plan §3.10): its own login
            // and model keys; the legacy login does not decide this lane.
            switch SIWCSurface.info(stored: siwcStored).login {
            case "signed_in":
                s.chatgpt = .signedIn(active: active == .chatgpt,
                                      model: siwcStored[ChatGPTRoute.siwcModelKey] ?? ResponsesAdapter.subscriptionDefaultModel,
                                      effort: siwcStored[ChatGPTRoute.siwcEffortKey] ?? "high",
                                      generation: siwcStored[ChatGPTRoute.siwcGenerationKey] ?? "")
            case "signed_out", "none": s.chatgpt = .signedOut
            default: s.chatgpt = .loginRequired
            }
        } else {
        let status = await SubscriptionSetup().perform(["action": "status"])
        switch status["state"] as? String {
        case "signed_in":
            s.chatgpt = .signedIn(active: active == .chatgpt,
                                  model: status["model"] as? String ?? ResponsesAdapter.subscriptionDefaultModel,
                                  effort: status["effort"] as? String ?? "high",
                                  generation: status["generation"] as? String ?? "")
        case "login_required": s.chatgpt = .loginRequired
        default: s.chatgpt = .signedOut
        }
        }
        if let active, active != .chatgpt, ProviderProfiles.isConfigured(active) {
            s.otherProvider = active.displayName
        }
        s.activeProfile = active?.rawValue
        for profile in [ProviderProfiles.Profile.opencode, .openrouter, .openai] {
            var p = MenuSnapshot.Provider()
            p.configured = ProviderProfiles.isConfigured(profile)
            p.model = ProviderProfiles.configuredModel(profile) ?? ""
            p.effort = ProviderProfiles.configuredEffort(profile) ?? ""
            p.textOnly = ProviderProfiles.textOnly(profile) ?? false
            p.keyMasked = ProviderProfiles.maskedKey(profile)
            s.providers[profile.rawValue] = p
        }
        let store = KeychainHelper.loadSnapshot()
        if let servers = ProviderServers.list(store) {
            s.servers = servers.map { MenuSnapshot.Server(server: $0) }
            s.activeServer = ProviderServers.activeServer(store)?.id
        } else {
            s.serversDamaged = true
        }
        s.orStore = MenuSnapshot.orStore(from: store)
        s.telegramConfigured = TelegramConfig.isConfigured
        s.telegramChatId = KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? ""
        func masked(_ key: String) -> String? {
            guard let v = KeychainHelper.load(key: key), !v.isEmpty else { return nil }
            return WizardIO.masked(v)
        }
        s.serperMasked = masked(KeychainHelper.serperApiKeyKey)
        s.jinaMasked = masked(KeychainHelper.jinaApiKeyKey)
        s.freeSearchOn = KeylessSearchSwitch.keylessEnabled(store)
        s.freeSearchLocked = KeylessSearchSwitch.effectiveHardDisabled ? "withdrawn"
            : (KeylessSearchSwitch.environmentForcesOff ? "environment" : nil)
        s.openAIMasked = masked(KeychainHelper.openAITranscriptionApiKeyKey)
        s.imageVia = MediaRouting.servedImageBackend(stored: store)
        s.ocrVia = MediaRouting.ocrRoute(stored: store)
        s.emailProvider = EmailCalendarProvider.current.rawValue
        s.agentMailMasked = masked(KeychainHelper.agentMailApiKeyKey)
        s.agentMailInbox = EmailCalendarProvider.agentMailInboxAddress
        s.agentMailCLIInstalled = AgentMailService.agentMailBrokerInstalled()
        s.setupComplete = SetupWizard.setupComplete()
        #if os(macOS)
        let app = MenuAppAccess.full()
        s.underApp = HostContext.isHosted || app != nil
        s.fdaGranted = app ?? PermissionsService.fullDiskAccessGranted()
        // Under the Briglia app (host contract) the access belongs to that
        // app: the user must find "Briglia" in System Settings, not a
        // terminal program.
        s.terminalApp = s.underApp ? "Briglia" : QuickSetupEvidence.terminalAppName()
        s.keepAwakeOK = true
        s.keepAwakeSummary = "Briglia keeps this Mac awake while it runs (a closed lid or a manual sleep still stops it)"
        #else
        s.ubuntuTouch = AgentServiceSupport.isUbuntuTouch()
        if s.ubuntuTouch {
            s.keepAwakeOK = true
            s.keepAwakeSummary = "handled when Briglia starts as a service (phone keep-awake)"
        } else {
            let verdict = PermissionsService.autoSuspendVerdict()
            s.keepAwakeOK = verdict.isOK
            s.keepAwakeSummary = verdict.summary
            if case .maySuspend(let reason) = verdict {
                s.keepAwakeGnomeFixable = reason.hasPrefix("GNOME auto-suspend is on")
                s.keepAwakeMaskable = PlatformBinary.find("sudo") != nil && PlatformBinary.find("systemctl") != nil
            }
        }
        #endif
        return s
    }

    /// Asks a server which models it serves, with its API key when it needs
    /// one. Short timeout: the page offers the answer as a list to pick from.
    /// A model list asked WITH a key goes through `KeyedHTTP`: the key rule
    /// before the request and every redirect, on a transport that keeps no
    /// URL cache, so neither the request nor a reply that repeats the key is
    /// kept by the process's shared cache (S9a round 1, Codex note; CN14).
    static func listLocalModels(baseURL: String, apiKey: String?) async -> Result<[String], MenuLocalModelsError> {
        guard let base = MenuEnvironment.localBase(baseURL), let url = URL(string: base + "/models") else { return .failure(.badAddress) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let apiKey else {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                return interpretModels(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
            } catch {
                return .failure(.unreachable)
            }
        }
        // With a key: the key rule before the request and every redirect,
        // on a transport that keeps no cache (KeyedHTTP; CN14).
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await KeyedHTTP.send(request)
            return interpretModels(data: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch KeyedHTTP.Refusal.insecureAddress {
            return .failure(.insecureAddress)
        } catch KeyedHTTP.Refusal.insecureRedirect {
            return .failure(.insecureRedirect)
        } catch {
            return .failure(.unreachable)
        }
    }

    /// Pure: the /models reply → model ids (OpenAI shape `data[].id`;
    /// Ollama's `models[].name` too), sorted, de-duplicated, at most 200.
    static func interpretModels(data: Data, status: Int) -> Result<[String], MenuLocalModelsError> {
        guard status == 200 else { return .failure(.http(status)) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        var ids: [String] = []
        for item in (json?["data"] as? [[String: Any]]) ?? [] { if let id = item["id"] as? String { ids.append(id) } }
        for item in (json?["models"] as? [[String: Any]]) ?? [] { if let id = (item["name"] as? String) ?? (item["model"] as? String) { ids.append(id) } }
        let clean = Array(Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0.count <= 300 })).sorted().prefix(200)
        return clean.isEmpty ? .failure(.noModels) : .success(Array(clean))
    }

    /// A usable server base URL (ProviderServers' rule).
    static func localBase(_ raw: String) -> String? { ProviderServers.normalizeBase(raw) }

    /// Whether an API key may be sent to this address (ProviderServers' rule).
    static func keySafe(_ base: String) -> Bool { ProviderServers.keySafe(base) }

    /// Looks for the user's message to the bot, without consuming updates
    /// (no offset): the daemon still receives it later and answers — the
    /// user's first "hello" gets a reply instead of vanishing.
    static func scanTelegram(token: String, since: Date) async -> MenuTelegramScan {
        // A bot another assistant holds is never polled (getUpdates competes
        // with its poller; MULTI_ASSISTANT_PLAN §5.6). No registry → unchanged.
        // Default also holds machine/identity-tx.lock for the request, so a
        // first `profiles add` cannot reserve this bot in the meantime.
        let identityLock: ProfileFileLock?
        switch BotSwitchDiscovery.admit(token: token) {
        case .refused(let refusal): return .failed(refusal)
        case .admitted(let lock): identityLock = lock
        }
        defer { withExtendedLifetime(identityLock) {} }
        guard let url = URL(string: DevProbeOverride.url("https://api.telegram.org/bot\(token)/getUpdates?timeout=0&limit=100",
                                                         dev: "/telegram/bot\(token)/getUpdates")) else {
            return .failed("That token doesn't look right.")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return interpretUpdates(data: data, status: status, since: since)
        } catch {
            return .failed("Can't reach Telegram right now (\(error.localizedDescription)). Check the internet connection.")
        }
    }

    /// Pure: the getUpdates reply → a verdict. Only a PRIVATE chat whose
    /// sender is the chat itself counts (the pairing rule), newest first,
    /// sent after the waiting screen opened (minus a little clock slack).
    static func interpretUpdates(data: Data, status: Int, since: Date) -> MenuTelegramScan {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, json?["ok"] as? Bool == true else {
            let description = (json?["description"] as? String ?? "").lowercased()
            if description.contains("webhook") {
                return .failed("This bot is connected to another service (a webhook), so Briglia can't read it. Create a new bot with @BotFather and use that one.")
            }
            if description.contains("terminated by other getupdates") || status == 409 {
                return .failed("Another program is using this bot right now (maybe Briglia on another computer). Stop it, or create a new bot for this one.")
            }
            if status == 401 || status == 404 {
                return .failed("Telegram doesn't accept this token any more. Check it with @BotFather.")
            }
            return .failed("Telegram answered with an error (HTTP \(status)). Try again in a moment.")
        }
        let updates = json?["result"] as? [[String: Any]] ?? []
        let cutoff = since.timeIntervalSince1970 - 30
        var best: (id: String, name: String, date: Double)?
        for update in updates {
            guard let message = update["message"] as? [String: Any],
                  let chat = message["chat"] as? [String: Any],
                  chat["type"] as? String == "private",
                  let chatNumber = (chat["id"] as? NSNumber)?.int64Value, chatNumber > 0,
                  let from = message["from"] as? [String: Any],
                  (from["id"] as? NSNumber)?.int64Value == chatNumber,
                  from["is_bot"] as? Bool != true,
                  let date = (message["date"] as? NSNumber)?.doubleValue, date >= cutoff else { continue }
            let first = from["first_name"] as? String ?? ""
            let last = from["last_name"] as? String ?? ""
            var name = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
            if let username = from["username"] as? String, !username.isEmpty {
                name += name.isEmpty ? "@\(username)" : " (@\(username))"
            }
            if best == nil || date >= best!.date {
                best = (String(chatNumber), name.isEmpty ? "you" : name, date)
            }
        }
        if let best { return .found(chatId: best.id, name: best.name) }
        return .waiting
    }
}

extension MenuSnapshot.Server {
    init(server: ProviderServers.Server) {
        self.init(id: server.id, name: server.name, endpoint: server.baseURL, model: server.model, effort: server.effort ?? "",
                  textOnly: server.textOnly, keyMasked: server.maskedKey, keyed: server.keyed, responses: server.responses)
    }
}
