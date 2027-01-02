import Foundation

/// One row of the menu. Order = the guided first-run order. `.ai` is the
/// main AI provider, whichever lane the user picked (its title follows the
/// lane: `MenuWorkflow.stepTitle`).
enum MenuItem: String, CaseIterable {
    case name, ai, telegram, serper, jina, openai, email, computer, tools

    var title: String {
        switch self {
        case .name: return "Your name"
        case .ai: return "AI model"
        case .telegram: return "Telegram"
        case .serper: return "Web search"
        case .jina: return "Reading web pages"
        case .openai: return "Voice & images"
        case .email: return "Email"
        case .computer: return "This computer"
        case .tools: return "Document & media tools"
        }
    }

    func title(_ lang: String) -> String {
        guard lang == "it" else { return title }
        switch self {
        case .name: return "Il tuo nome"
        case .ai: return "Modello AI"
        case .telegram: return "Telegram"
        case .serper: return "Ricerca web"
        case .jina: return "Lettura pagine web"
        case .openai: return "Voce e immagini"
        case .email: return "Email"
        case .computer: return "Questo computer"
        case .tools: return "Strumenti documenti e media"
        }
    }
}

/// The four kinds of AI lane the menu offers. The server kind is a list:
/// any number of named servers (`ProviderServers`), local or online, each
/// its own card; the other three are one each. ChatGPT is the default
/// and the easiest. OpenCode Go and the local/other-server lane need an
/// OpenAI API key too, because web pages are read with OpenAI there (owner,
/// 2026-09-24: only OpenAI models are fast enough for page extraction).
/// OpenRouter needs no OpenAI key (owner, 2026-09-25): page reading,
/// voice, images and OCR all go through the OpenRouter key
/// (MediaRouting, WebSearchBackend's OpenRouter follow).
enum MenuLane: String, CaseIterable {
    case chatgpt, opencode, openrouter, local

    var profile: ProviderProfiles.Profile {
        switch self {
        case .chatgpt: return .chatgpt
        case .opencode: return .opencode
        case .openrouter: return .openrouter
        case .local: return .local
        }
    }

    /// Web page reading needs the OpenAI key on this lane. Optional with the
    /// subscription (it powers reading itself) and with OpenRouter (reading,
    /// voice, images and OCR follow the OpenRouter key).
    var needsOpenAI: Bool { self == .opencode || self == .local }

    func title(_ lang: String) -> String {
        switch self {
        case .chatgpt: return "ChatGPT"
        case .opencode: return "OpenCode Go"
        case .openrouter: return "OpenRouter"
        case .local: return lang == "it" ? "Server (locale o online)" : "Server (local or online)"
        }
    }
}

/// Which menu operations may still write. Every action takes a ticket:
/// the link generation that authorized it, the menu epoch (bumped by Close,
/// link rotation and shutdown), and — for actions that change one setting —
/// that setting's revision (bumped by every later action on the same
/// setting: a newer key, Remove, Telegram reset, sign-out…). A ticket is
/// checked right before every write, including inside setup-api's and the
/// subscription store's own checkpoints, so a late probe or sign-in whose
/// ticket was voided writes nothing. Lock-based: those checkpoints run off
/// the main actor.
final class MenuValidity: @unchecked Sendable {
    struct Ticket: Sendable {
        let generation: Int
        let epoch: Int
        let slot: String?
        let revision: Int
    }
    /// Why a ticket stopped being valid.
    enum Voided: Error, Equatable {
        /// The link was replaced, the page closed or the menu is shutting
        /// down: the request gets no answer (HTTP 404, like the quick setup).
        case revoked
        /// A newer action on the same setting replaced this one.
        case superseded
    }

    private let lock = NSLock()
    private var epoch = 0
    private var revisions: [String: Int] = [:]
    /// The authorizer's generation check (the quick setup's checkpointSync).
    var authCheck: (@Sendable (Int) throws -> Void)?

    /// A ticket for a new action; `claim` makes it the newest on `slot`,
    /// voiding every earlier ticket on that slot.
    func ticket(generation: Int, slot: String?, claim: Bool) -> Ticket {
        lock.lock(); defer { lock.unlock() }
        var rev = 0
        if let slot {
            rev = revisions[slot, default: 0] + (claim ? 1 : 0)
            revisions[slot] = rev
        }
        return Ticket(generation: generation, epoch: epoch, slot: slot, revision: rev)
    }

    /// Voids every outstanding ticket (Close, link rotation, shutdown).
    func revokeAll() {
        lock.lock(); epoch += 1; lock.unlock()
    }

    func check(_ t: Ticket) throws {
        do { try authCheck?(t.generation) } catch { throw Voided.revoked }
        lock.lock(); defer { lock.unlock() }
        guard t.epoch == epoch else { throw Voided.revoked }
        if let slot = t.slot, revisions[slot, default: 0] != t.revision { throw Voided.superseded }
    }

    func isValid(_ t: Ticket) -> Bool { (try? check(t)) != nil }
}

/// The saved AI settings a menu write is based on (`MenuWorkflow.aiState`).
struct MenuAIState: Equatable {
    var active: String?
    var chatgpt: String
    var providers: [String: String]
    var openAIKey: Bool
}

/// The server side of the `briglia menu` page (menu.html/menu.js): every
/// page action is one call that checks AND saves (no separate verify step),
/// and `status()` is the whole page state. Side effects go through
/// `MenuEnvironment`, so the selftest drives the real flows with fakes.
@MainActor
final class MenuWorkflow {
    let env: MenuEnvironment
    let runner: SetupJobRunner
    /// Linux: the background service was running when the menu opened (it
    /// was paused and comes back when the menu closes).
    let serviceWasRunning: Bool
    /// Clock seam for the selftest's polling rows.
    var now: () -> Date = { Date() }
    /// Page language, "en" or "it" (the page's flag switch; first guess from
    /// the system language).
    private(set) var lang: String

    /// Localized text: English or Italian.
    func L(_ en: String, _ it: String) -> String { lang == "it" ? it : en }
    /// This page is served by a Briglia that the Briglia app started: its
    /// words name the app, never a Terminal command.
    var underApp: Bool { env.live?.mode == "app" }

    private(set) var snapshot = MenuSnapshot()

    /// Who asks (stage S8 of the phone channel): "menu" for the page, as
    /// always; "phone" for a phone's route change, which runs the page's
    /// own actions (`PhoneRoutes`). Recorded with a waiting change.
    var origin = "menu"
    /// A Sign in with ChatGPT route edit that was saved but waits.
    var siwcEditPending = false

    /// Set by a write whose change was staged (see init).
    final class PendingBox: @unchecked Sendable {
        var pending = false
        /// This request's settings change was saved (`ok` from the save).
        var committed = false
        /// A restored OpenRouter key needs a new model before setup can continue.
        var unavailableModel: String?
        var retryLater = false
        /// (0.2.80) This request's paste's own final outcome, for its
        /// response (`siwc_outcome`): never a field another request can take.
        var pasteOutcome: SIWCFlow.Status?
        // Only the admitted request may ask for the private card or open
        // the attempt it started. Never cache account data on the workflow.
        var wantsSIWCAccount = false
        var siwcStart: MenuSIWCStart?
    }

    /// Stage S8 (Codex round 1, R4): what one phone request carries into
    /// the page's step, per request (never a field shared by concurrent
    /// requests). `authority` (the phone request's validity, R2) is checked
    /// with the action's own checkpoint, before every write and after every
    /// probe and wait. `basis` (its `expect` against the store as it is
    /// then) is checked at the step's decision point, inside the settings
    /// barrier right before the write, where the page compares its own
    /// basis (after a write the store is the new one: not compared then).
    /// `pending` records that THIS request's change was staged.
    final class RequestScope: @unchecked Sendable {
        private let lock = NSLock()
        private let authority: @Sendable () -> String?
        /// The request's `expect` against a store (the code of a refusal).
        private let basis: @Sendable ([String: String]) -> String?
        private var failed: String?
        private var staged = false
        /// (Host picker plan §8.6) A named host's own refusal, as a closed
        /// word the phone shows its own words for.
        private var refusal: String?
        private(set) var basisChecks = 0
        init(authority: @escaping @Sendable () -> String?, basis: @escaping @Sendable ([String: String]) -> String?) {
            self.authority = authority; self.basis = basis
        }
        private func fail(_ why: String) throws -> Never {
            lock.lock(); if failed == nil { failed = why }; lock.unlock()
            throw MenuValidity.Voided.revoked
        }
        /// Throws (and remembers why: a code for the phone's result) when
        /// the request may no longer write.
        func check() throws {
            if let why = authority() { try fail(why) }
        }
        /// The decision point: authority, then the request's `expect`
        /// against the store as it is now.
        func checkBasis() throws { try checkBasis(against: KeychainHelper.loadSnapshot()) }
        /// The same against a snapshot the caller holds (Codex round 2, C4:
        /// the snapshot a Sign in with ChatGPT activation was prepared from).
        func checkBasis(against store: [String: String]) throws {
            try check()
            lock.lock(); basisChecks += 1; lock.unlock()
            if let why = basis(store) { try fail(why) }
        }
        var failure: String? { lock.lock(); defer { lock.unlock() }; return failed }
        func markPending() { lock.lock(); staged = true; lock.unlock() }
        var pending: Bool { lock.lock(); defer { lock.unlock() }; return staged }
        func refuse(_ code: String) { lock.lock(); refusal = code; lock.unlock() }
        var refusalCode: String? { lock.lock(); defer { lock.unlock() }; return refusal }
    }
    @TaskLocal static var requestScope: RequestScope?
    /// Selftests only: runs after an action's step returned, before its
    /// reply is made (stage S8, Codex round 2, the pending-text note).
    nonisolated(unsafe) static var afterPerformForTesting: (@MainActor (String) async -> Void)?
    /// This request's own "saved as waiting" flag (Codex round 2, the
    /// pending-text note: never a field shared by concurrent requests).
    @TaskLocal static var requestPending: PendingBox?
    var pendingNote: String {
        L("Saved. Briglia is busy with a task, so this change applies when it finishes \u{2014} the page shows it as waiting until then.",
          "Salvato. Briglia sta lavorando a un compito, quindi questa modifica si applica quando finisce: fino ad allora la pagina la mostra in attesa.")
    }
    /// Handover (plan B.10): the running Briglia's own menu link, once a
    /// Briglia started while this offline page was open.
    private(set) var handoverLink: String?
    private(set) var handoverServedAt: Date?
    /// Bumped when the Telegram pairing step ends: a late confirm of the old
    /// step writes nothing.
    private var pairingGeneration = 0
    private var scanTask: Task<Void, Never>?
    /// The Security note, re-read at most every `securityRefresh` seconds
    /// (the page polls often; the note's sources change slowly).
    private var security: (at: Date, value: [String: Any])?
    static let securityRefresh: TimeInterval = 30
    private(set) var toolchain: ToolchainService.DesktopStatus?
    private var toolchainTask: Task<Void, Never>?
    private(set) var closing: String?

    // ChatGPT sign-in in progress.
    struct Login { var kind: String; var state: String; var url: String?; var code: String?; var message: String? }
    private(set) var login: Login?
    /// Sign in with ChatGPT sign-in of the process serving this page (SIWC plan §3.10).
    var siwcFlow: SIWCFlow = .shared
    // Rotated before starting. An old card cannot be replayed after cancel.
    var siwcCardNonce = UUID()
    // Only attempt IDs, never the card or approval. A poll cannot publish
    // the link ahead of the start reply's checks, and rotating this menu
    // may cancel only the shared switch it owns.
    var siwcOpening: String?
    var siwcMenuSwitch: String?
    private var loginTask: Task<Void, Never>?
    private var loginAttempt: UUID?

    /// The lane being set up when it isn't the running provider: the first
    /// run before any provider is saved, or "Switch or add a provider" on a
    /// lane that isn't configured yet. Cleared once a provider is saved or
    /// switched to.
    private(set) var plannedLane: MenuLane?
    /// The planned lane was opened from the Voice & images step (an
    /// OpenRouter key for voice and images): saving it never switches the
    /// AI Briglia thinks with, even when nothing runs yet (0.2.76, follow-up 19).
    private(set) var plannedForMedia = false
    /// A local server's model list (the page's "Find models").
    /// A server's model listing. `apiKey` is the key it was listed with
    /// (typed on the page or the saved one); it stays here, never on the page.
    struct LocalListing { var base: String; var state: String; var models: [String] = []; var message: String?; var apiKey: String? = nil; var serverId: String? = nil }
    private(set) var localListing: LocalListing?
    /// (Host picker plan §10.3) The companies serving the OpenRouter model
    /// in use, as the page's "Choose another company" list shows them:
    /// the phone's rows, from a fresh listing.
    struct HostCompanies { var model: String; var state: String; var rows: [OpenRouterHostRows.Row] = []; var total = 0 }
    private(set) var hostCompanies: HostCompanies?

    // Telegram pairing in progress (the token never leaves the server).
    struct TelegramPending { var token: String; var bot: String; var state: String; var name: String?; var chatId: String?; var since: Date; var lastScan: Date; var rejected: Set<String> = [] }
    private(set) var telegram: TelegramPending?
    private var scanInFlight = false

    // Background work (tools install, email tool, never-sleep).
    private(set) var busy: String?
    private(set) var jobLines: [String] = []
    private(set) var jobLabel = ""
    private(set) var toolsError: String?
    private var pending: [Task<Void, Never>] = []
    /// Linux "Start Briglia": the service is installed and started while the
    /// page is still open, and the page only says it runs once the service
    /// passed the quick setup's health check (active, starts at boot, its
    /// socket answers, stable). A failure stays on the page with Retry.
    struct Startup { var state: String; var step: String; var message: String? }
    private(set) var startup: Startup?
    private var startupTask: Task<Void, Never>?
    /// The instance lease was handed to the running service: the command must
    /// neither release it again nor restart a paused service.
    private(set) var leaseHandedOff = false

    /// Page requests still executing; `revoke()` cancels them (so a probe
    /// waiting on the network returns at once) and waits for them.
    private var inFlight = 0
    private var requestTasks: [UUID: Task<(Bool, String?), Error>] = [:]
    let validity = MenuValidity()

    // Assistants page (§28.3): each extra's bot/model as its own setup-api
    // status reported it (refreshed in the background), and the add in progress.
    struct AssistantDetail { var botUsername: String?; var model: String? }
    var assistantDetails: [String: AssistantDetail] = [:]
    var assistantDetailsAt: Date?
    var assistantDetailsTask: Task<Void, Never>?
    var assistantsBusy: String?
    /// Turned on from this page, until it is on; and being turned off now.
    var assistantTurnedOnAt: [String: Date] = [:]
    var assistantTurningOff: String?
    /// Phone app card (experimental phone channel, stage S6): the pairing
    /// code this page is showing, until it is used, cancelled or expired.
    var phoneCode: MenuPhoneCode?

    init(env: MenuEnvironment, runner: SetupJobRunner, serviceWasRunning: Bool = false) {
        // Observe "pending" answers (plan B.5: a route change while Briglia is
        // busy is staged and applies at the next idle point): the action that
        // caused it says so instead of claiming the change is in use.
        var env = env
        let apply = env.apply, subscription = env.subscription
        env.apply = { request, checkpoint in
            let scope = MenuWorkflow.requestScope, box = MenuWorkflow.requestPending
            let reply = await apply(request, checkpoint)
            if reply["state"] as? String == "pending" { box?.pending = true; scope?.markPending() }
            if reply["ok"] as? Bool == true { box?.committed = true }
            return reply
        }
        env.subscription = { request, checkpoint in
            let scope = MenuWorkflow.requestScope, box = MenuWorkflow.requestPending
            let reply = await subscription(request, checkpoint)
            if reply["state"] as? String == "pending" { box?.pending = true; scope?.markPending() }
            if reply["ok"] as? Bool == true { box?.committed = true }
            return reply
        }
        self.env = env
        self.runner = runner
        self.serviceWasRunning = serviceWasRunning
        self.lang = env.language
        runner.onLine = { [weak self] line in Task { @MainActor [weak self] in self?.appendJobLine(line) } }
    }

    func start() async {
        await reload()
        refreshToolchain()
    }

    func reload() async {
        snapshotEpoch &+= 1
        snapshot = await env.snapshot()
        markCompleteIfReady()
    }
    /// Bumped by every reload: a background refresh that started before a
    /// newer reload doesn't overwrite it with older settings.
    private var snapshotEpoch = 0
    private var liveRefreshInFlight = false
    private var lastLiveRefresh = Date.distantPast
    /// Seconds between re-reads of the settings while Briglia runs, so a
    /// /model, /provider or /effort sent on Telegram shows on the open page.
    static let liveRefreshInterval: TimeInterval = 3

    func refreshToolchain() {
        toolchain = nil
        toolchainTask?.cancel()
        toolchainTask = Task { [weak self] in
            guard let self else { return }
            let status = await self.env.toolchainStatus()
            guard !Task.isCancelled else { return }
            self.toolchain = status
            self.markCompleteIfReady()
        }
    }

    /// Waits for every background operation (selftest).
    func settle() async {
        await toolchainTask?.value
        await loginTask?.value
        while !pending.isEmpty { let p = pending; pending = []; for t in p { await t.value } }
    }

    /// Link rotation, Close and shutdown: void every ticket, cancel sign-in
    /// and background work, and wait (bounded) until requests and tasks have
    /// unwound, so nothing of the old session writes after this returns.
    /// Idempotent. `cancelJob` also stops a running installer (shutdown; a
    /// rotation's authorizer already cancels the shared job runner).
    func revoke(cancelJob: Bool = false) async {
        validity.revokeAll()
        loginTask?.cancel()
        loginAttempt = nil
        login = nil
        if let attempt = siwcMenuSwitch {
            siwcMenuSwitch = nil
            _ = await siwcFlow.cancelAttempt(attempt)
        }
        await endPairing()
        for t in pending { t.cancel() }
        for t in requestTasks.values { t.cancel() }
        if cancelJob { _ = await runner.cancelRunning() }
        if let t = loginTask { await t.value }
        loginTask = nil
        if let t = startupTask { await t.value }
        while !pending.isEmpty { let p = pending; pending = []; for t in p { await t.value } }
        var waited = 0
        while inFlight > 0, waited < 600 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
    }

    func shutdown() async {
        toolchainTask?.cancel()
        await revoke(cancelJob: true)
    }

    // MARK: Status

    // MARK: Lanes

    /// Whether a lane is set up and usable as the main provider (for the
    /// server kind: at least one named server is saved).
    func laneReady(_ lane: MenuLane) -> Bool {
        switch lane {
        case .chatgpt: return snapshot.chatgptReady
        case .local: return !snapshot.servers.isEmpty
        default: return stored(lane).configured
        }
    }

    /// The running provider as a lane. Nil when nothing is set up, or when
    /// the active profile is one the menu shows but doesn't edit (the OpenAI
    /// API, set up with briglia setup). A named server is the server lane.
    var activeLane: MenuLane? {
        if snapshot.chatgptReady { return .chatgpt }
        guard let raw = snapshot.activeProfile else { return nil }
        if raw == ProviderProfiles.Profile.custom.rawValue || raw == ProviderProfiles.Profile.local.rawValue {
            return activeServer != nil ? .local : nil
        }
        guard let lane = MenuLane(rawValue: raw), lane != .chatgpt, laneReady(lane) else { return nil }
        return lane
    }

    /// The named server Briglia runs on, if one does.
    var activeServer: MenuSnapshot.Server? {
        snapshot.activeServer.flatMap { id in snapshot.servers.first { $0.id == id } }
    }

    func server(_ id: String) -> MenuSnapshot.Server? { snapshot.servers.first { $0.id == id } }

    // MARK: Which lane may run (Round 4)

    var openAIKeySaved: Bool { snapshot.openAIMasked != nil }

    /// A fresh setup: no provider runs yet, so the first lane saved becomes
    /// the one in use. Otherwise adding or editing a lane never switches:
    /// the "Briglia is using" selector does.
    var nothingActive: Bool { snapshot.noLaneActive }

    /// Why `lane` can't become the one in use now, nil when it can. OpenCode
    /// Go and servers read web pages with the OpenAI key (owner rule), so
    /// they need it saved first.
    func activationBlocked(_ lane: MenuLane) -> String? {
        guard lane.needsOpenAI, !openAIKeySaved else { return nil }
        return L("This AI provider needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it.",
                 "Questo fornitore richiede una chiave API di OpenAI (Briglia la usa per leggere le pagine web). Aggiungi prima la chiave, poi sceglilo.")
    }

    /// Whether saving a lane (added or edited) also makes it the one in use:
    /// it already is, or nothing runs yet and it's allowed to.
    func activatesOnSave(_ lane: MenuLane, isActive: Bool) -> Bool {
        isActive || (nothingActive && activationBlocked(lane) == nil && !(plannedForMedia && plannedLane == lane))
    }

    /// The reply after saving a lane that didn't become the one in use.
    func savedNotInUse(_ lane: MenuLane) -> String {
        if nothingActive, activationBlocked(lane) != nil {
            return L("Saved. Add the OpenAI key below: Briglia starts using it as soon as the key is in.",
                     "Salvato. Aggiungi qui sotto la chiave OpenAI: Briglia inizia a usarlo appena la chiave è salvata.")
        }
        // A saved OpenRouter key serves voice and images on every lane when
        // no OpenAI key is saved (MediaRouting).
        if lane == .openrouter, mediaViaOpenRouter {
            return snapshot.imageVia == .openRouter
                ? L("Saved. Voice messages and images now go through it. To think with it too, choose it in \u{201C}Briglia is using\u{201D} at the top.",
                    "Salvato. Ora messaggi vocali e immagini passano da OpenRouter. Per ragionare anche con OpenRouter, sceglilo in \u{201C}Briglia sta usando\u{201D} in alto.")
                : L("Saved. Voice messages now go through it. To think with it too, choose it in \u{201C}Briglia is using\u{201D} at the top.",
                    "Salvato. Ora i messaggi vocali passano da OpenRouter. Per ragionare anche con OpenRouter, sceglilo in \u{201C}Briglia sta usando\u{201D} in alto.")
        }
        return L("Saved. To use it, choose it in \u{201C}Briglia is using\u{201D} at the top.",
                 "Salvato. Per usarlo, sceglilo in \u{201C}Briglia sta usando\u{201D} in alto.")
    }

    /// The saved profile a lane edits (the server lane: the active server's
    /// carrier).
    func profile(for lane: MenuLane) -> ProviderProfiles.Profile {
        guard lane == .local else { return lane.profile }
        return activeServer?.keyed == true ? .custom : .local
    }

    /// A lane's saved setup, as the snapshot read it (the server lane: the
    /// active server).
    func stored(_ lane: MenuLane) -> MenuSnapshot.Provider {
        guard lane == .local else { return snapshot.providers[lane.rawValue] ?? MenuSnapshot.Provider() }
        guard let s = activeServer else { return MenuSnapshot.Provider() }
        return MenuSnapshot.Provider(configured: true, model: s.model, effort: s.effort, textOnly: s.textOnly,
                                     endpoint: s.endpoint, keyMasked: s.keyMasked, responses: s.responses)
    }

    /// The lane the AI screen shows.
    var lane: MenuLane { plannedLane ?? activeLane ?? fallbackLane }

    /// The lane a new user is steered to (owner 2026-10-15): OpenRouter
    /// (DeepSeek V4.1 Flash 1214, pinned to Fireworks) on a fresh install —
    /// nothing active, no provider set up by `briglia setup`, never signed
    /// in to ChatGPT. Every existing setup keeps the old ChatGPT fallback.
    var fallbackLane: MenuLane {
        snapshot.activeProfile == nil && snapshot.otherProvider == nil && snapshot.chatgpt == .signedOut ? .openrouter : .chatgpt
    }

    /// Whether the OpenAI key is required: always once a non-ChatGPT
    /// provider runs; before that, when the lane being set up needs it.
    var openAIRequired: Bool {
        if let active = activeLane { return active.needsOpenAI }
        if snapshot.otherProvider != nil { return true }
        return plannedLane?.needsOpenAI ?? false
    }

    /// Voice, images and OCR run through OpenRouter: an OpenRouter key is
    /// saved and no OpenAI key is, whatever lane runs (MediaRouting's rule,
    /// as the page sees it; 0.2.76, follow-up 19).
    var mediaViaOpenRouter: Bool {
        snapshot.openAIMasked == nil && snapshot.orStore[KeychainHelper.openRouterApiKeyKey] == "set"
    }

    /// "openrouter" / "openai" / "gemini", or null when nothing serves it.
    static func routeWord(_ image: MediaRouting.ImageBackend?) -> Any {
        switch image {
        case .openRouter?: return "openrouter"
        case .openAI?: return "openai"
        case .gemini?: return "gemini"
        case nil: return NSNull()
        }
    }

    static func routeWord(_ ocr: MediaRouting.OCRRoute?) -> Any {
        switch ocr {
        case .openRouter?: return "openrouter"
        case .openAI?: return "openai"
        case nil: return NSNull()
        }
    }

    /// The OpenAI row counts as done: the key is saved, or (only where the
    /// key is not required) an OpenRouter key serves voice and images. On
    /// OpenCode Go and a server the key reads web pages, so an OpenRouter key
    /// never completes the row there (v0.2.75's requirement stands).
    var openAIRowDone: Bool { openAIKeySaved || (!openAIRequired && mediaViaOpenRouter) }

    /// "openai" / "openrouter" / nil: what serves voice and images now.
    var mediaVia: String? {
        if snapshot.openAIMasked != nil { return "openai" }
        return mediaViaOpenRouter ? "openrouter" : nil
    }

    /// Rows a host treats as optional on top of the page's own rules: the
    /// terminal quick setup lets the user skip Full Disk Access and the
    /// media tools (spec: "Enter without enabling it = skip", `--no-tools`,
    /// no Homebrew → continue), so setup can complete without them. Empty
    /// for the menu page, whose rules are unchanged.
    var optionalItems: Set<MenuItem> = []

    func isRequired(_ item: MenuItem) -> Bool {
        if optionalItems.contains(item) { return false }
        switch item {
        // Optional like email (KEYLESS_WEB plan A.8): without a key Briglia
        // searches with Parallel and reads pages with Jina, both keyless.
        case .email, .serper, .jina: return false
        // The app's own setup asks for none of these: it has its own chat
        // (and an iPhone is a way too), and Briglia starts without the key and
        // the name.
        case .openai: return openAIRequired && !snapshot.underApp
        case .name: return !snapshot.underApp
        case .telegram: return !snapshot.underApp
        default: return true
        }
    }

    /// Step titles: the AI row is named after its lane ("ChatGPT",
    /// "OpenCode Go"…), the rest are fixed.
    func stepTitle(_ item: MenuItem) -> String {
        if item == .openai && openAIRequired { return L("OpenAI key", "Chiave OpenAI") }
        guard item == .ai else { return item.title(lang) }
        if activeLane == .local, let s = activeServer { return s.name }
        if let active = activeLane { return active.title(lang) }
        if let other = snapshot.otherProvider { return other }
        return lane.title(lang)
    }

    /// The reasoning levels the menu offers for one model: Light, Balanced,
    /// Deep, plus Deepest where the model takes xhigh (and, for ChatGPT,
    /// Maximum where it takes max). Local servers take
    /// none (Briglia sends no effort to them).
    func effortChoices(_ lane: MenuLane, model: String) -> [String] {
        effortChoicesFor(lane, model: model)
    }

    private func effortChoicesFor(_ lane: MenuLane, model: String) -> [String] {
        let base = ["low", "medium", "high"]
        switch lane {
        case .local:
            // Only a server with an API key (the custom-endpoint carrier)
            // takes a thinking level; a keyless one gets none.
            guard let s = activeServer, s.keyed, s.model == model else { return [] }
            guard s.responses else { return base }
            let allowed = ResponsesAdapter.allowedEfforts(model: model)
            return (base + ["xhigh"]).filter(allowed.contains)
        case .openrouter: return base + ["max"]  // D11: OpenRouter takes max
        case .chatgpt:
            // 0.2.68 (owner): ChatGPT also offers Maximum (`max`) where the
            // model takes it (ResponsesAdapter.allowedEfforts: GPT-6 Sol /
            // Luna / Astra, GPT-6.1 Sol, GPT-6.2 Sol / Astra, GPT-5.6), on
            // both sign-in routes.
            // Sent verbatim as `reasoning.effort`, like OpenRouter's D11.
            let allowed = ResponsesAdapter.allowedEfforts(model: model)
            return (base + ["xhigh", "max"]).filter(allowed.contains)
        case .opencode:
            guard OpenCodeGo.usesResponses(model) else { return base }
            let allowed = ResponsesAdapter.allowedEfforts(model: model)
            return (base + ["xhigh"]).filter(allowed.contains)
        }
    }

    static let openRouterDefaultModel = ProviderProfiles.openRouterSetupDefaultModel
    /// Plain name of the setup default model for the page text.
    static let openRouterDefaultLabel = OpenRouterPresets.preset(forModel: openRouterDefaultModel)?.label ?? openRouterDefaultModel

    static func modelLabel(_ lane: MenuLane, _ id: String) -> String {
        switch lane {
        case .chatgpt: return modelLabel(id)
        case .opencode: return OpenCodeGo.catalogEntry(for: id)?.label ?? id
        case .openrouter: return OpenRouterPresets.preset(forModel: id)?.label ?? id
        case .local: return id
        }
    }

    func isDone(_ item: MenuItem) -> Bool {
        let s = snapshot
        switch item {
        case .name: return !s.userName.isEmpty
        case .ai: return activeLane != nil || s.otherProvider != nil
        case .telegram: return s.telegramConfigured
        case .serper: return s.serperMasked != nil || s.freeSearchOn
        case .jina: return true  // a key, or keyless Jina
        case .openai: return openAIRowDone
        case .email: return s.emailProvider == "agentmail" && s.agentMailMasked != nil
        case .computer: return (env.isLinux || s.fdaGranted) && s.keepAwakeOK
        case .tools: return toolchain?.complete == true
        }
    }

    /// The Briglia app opened this page while the assistant is off.
    var offInApp: Bool { env.live == nil && env.appAccess() != nil }

    var missingRequired: [MenuItem] { MenuItem.allCases.filter { isRequired($0) && !isDone($0) } }

    private var markCompleteInFlight = false
    /// The page marks setup complete by itself as soon as the required rows
    /// are done. The terminal quick setup turns this off and writes the
    /// completion itself at its finish (with its resume marker), so an
    /// interrupted run isn't "already set up" before its remaining steps.
    var autoComplete = true
    private func markCompleteIfReady() {
        guard autoComplete, !snapshot.setupComplete, toolchain != nil, missingRequired.isEmpty, !markCompleteInFlight else { return }
        markCompleteInFlight = true
        let t = Task { @MainActor [weak self] in
            guard let self else { return }
            if await self.env.markComplete() { self.snapshot.setupComplete = true }
            self.markCompleteInFlight = false
        }
        pending.append(t)
    }

    static func modelLabel(_ id: String) -> String {
        ResponsesAdapter.subscriptionLabel(id) ?? id
    }

    func summary(_ item: MenuItem) -> String {
        let s = snapshot
        switch item {
        case .name: return s.userName.isEmpty ? L("Not set", "Da impostare") : s.userName
        case .ai:
            if let active = activeLane {
                let model = active == .chatgpt ? (currentModel ?? "") : stored(active).model
                return Self.modelLabel(active, model)
            }
            if let other = s.otherProvider { return other }
            guard lane == .chatgpt else { return L("Not set up", "Da configurare") }
            switch s.chatgpt {
            case .signedIn: return L("Signed in, not in use", "Accesso fatto, non in uso")
            case .loginRequired: return L("Sign in again", "Accedi di nuovo")
            case .signedOut: return L("Not signed in", "Accesso non fatto")
            }
        case .telegram: return s.telegramConfigured ? L("Connected", "Collegato") : L("Not connected", "Non collegato")
        case .serper: return s.serperMasked.map { L("Key", "Chiave") + " \($0)" }
            ?? (s.freeSearchOn ? L("Free (Parallel)", "Gratis (Parallel)") : L("Off", "Disattivata"))
        case .jina: return s.jinaMasked.map { L("Key", "Chiave") + " \($0)" } ?? L("Free (no key)", "Gratis (senza chiave)")
        case .openai:
            if let masked = s.openAIMasked { return L("Key", "Chiave") + " \(masked)" }
            return !openAIRequired && mediaViaOpenRouter ? L("Via OpenRouter", "Tramite OpenRouter") : L("Not set", "Non impostata")
        case .email:
            if isDone(.email) { return s.agentMailInbox.isEmpty ? L("On", "Attiva") : s.agentMailInbox }
            return L("Off", "Disattivata")
        case .computer:
            if !env.isLinux && !s.fdaGranted { return L("Needs Full Disk Access", "Serve l\u{2019}Accesso completo al disco") }
            return s.keepAwakeOK ? L("Ready", "Pronto") : L("May go to sleep", "Potrebbe andare in sospensione")
        case .tools:
            guard let t = toolchain else { return L("Checking…", "Controllo…") }
            if t.complete { return L("Installed", "Installati") }
            return L("\(missingTools(t).count) missing", "\(missingTools(t).count) mancanti")
        }
    }

    private func missingTools(_ t: ToolchainService.DesktopStatus) -> [String] {
        t.allMissing
    }

    /// The whole page state. Polling side effects live here: re-checking Full
    /// Disk Access and scanning Telegram for the user's first message.
    func status(generation g: Int = 0) -> [String: Any] {
        pollOutsideWorld(g)
        let s = snapshot
        let steps: [[String: Any]] = MenuItem.allCases.map {
            ["id": $0.rawValue, "title": stepTitle($0), "required": isRequired($0), "done": isDone($0), "summary": summary($0)]
        }
        var savedChatGPTModel: String?
        if case .signedIn(_, let model, _, _) = s.chatgpt { savedChatGPTModel = model }
        var chatgpt: [String: Any] = ["models": ResponsesAdapter.subscriptionPickerChoices(saved: savedChatGPTModel).map {
            ["id": $0.id, "label": $0.label, "recommended": $0.id == ResponsesAdapter.subscriptionDefaultModel] as [String: Any]
        }]
        switch s.chatgpt {
        case .signedIn(let active, let model, let effort, _):
            chatgpt["state"] = "signed_in"; chatgpt["active"] = active; chatgpt["model"] = model
            chatgpt["model_label"] = Self.modelLabel(model); chatgpt["effort"] = effort
        case .loginRequired: chatgpt["state"] = "login_required"
        case .signedOut: chatgpt["state"] = "signed_out"
        }
        if let other = s.otherProvider { chatgpt["other_provider"] = other }
        chatgpt["siwc"] = siwcPayload()
        if let login {
            var l: [String: Any] = ["kind": login.kind, "state": login.state]
            if let u = login.url { l["url"] = u }
            if let c = login.code { l["code"] = c }
            if let m = login.message { l["message"] = m }
            chatgpt["login"] = l
        }
        var tg: [String: Any] = ["configured": s.telegramConfigured, "chat_id": s.telegramChatId]
        if let b = telegramBot { tg["bot"] = b }
        if let e = lastTelegramError { tg["error"] = e }
        if let p = telegram {
            var d: [String: Any] = ["bot": p.bot, "state": p.state]
            if let n = p.name { d["name"] = n }
            if let c = p.chatId { d["chat_id"] = c }
            tg["pending"] = d
        }
        var keys: [String: Any] = [:]
        for (k, v) in [("serper", s.serperMasked), ("jina", s.jinaMasked), ("openai", s.openAIMasked), ("agentmail", s.agentMailMasked)] {
            keys[k] = v ?? NSNull()
        }
        let web: [String: Any] = ["free_search": s.freeSearchOn, "free_search_locked": s.freeSearchLocked ?? NSNull()]
        var tools: [String: Any] = ["checking": toolchain == nil, "installing": busy == "tools", "label": jobLabel, "lines": Array(jobLines.suffix(60))]
        if let t = toolchain { tools["complete"] = t.complete; tools["missing"] = missingTools(t) }
        if let e = toolsError { tools["error"] = e }
        var out: [String: Any] = [
            "platform": env.isLinux ? "linux" : "macos",
            "lang": lang,
            "complete": snapshot.setupComplete || (toolchain != nil && missingRequired.isEmpty),
            "steps": steps, "name": s.userName, "assistant": ["name": s.assistantName, "is_new": s.assistantIsNew, "character": s.assistantCharacter ?? ""] as [String: Any], "chatgpt": chatgpt, "ai": aiStatus(), "telegram": tg, "keys": keys, "web": web,
            "email": ["on": isDone(.email), "inbox": s.agentMailInbox, "tool_installed": s.agentMailCLIInstalled] as [String: Any],
            "computer": ["fda": s.fdaGranted, "terminal_app": s.terminalApp, "for_app": s.underApp, "keep_awake_ok": s.keepAwakeOK,
                         "keep_awake_summary": env.isLinux ? s.keepAwakeSummary : L("Briglia keeps this Mac awake while it runs (a closed lid or a manual sleep still stops it).", "Briglia tiene sveglio questo Mac mentre è in funzione (chiudere il coperchio o mettere in stop lo ferma comunque)."), "can_fix_gnome": s.keepAwakeGnomeFixable,
                         "can_mask": s.keepAwakeMaskable] as [String: Any],
            "tools": tools,
            "service_was_running": serviceWasRunning,
            "running": env.live != nil,
            "run_mode": env.live?.mode ?? NSNull(),
            "from_app": offInApp,
            "browser_likely": env.browserLikely,
        ]
        if let startup {
            var d: [String: Any] = ["state": startup.state, "step": startup.step]
            if let m = startup.message { d["message"] = m }
            out["startup"] = d
        } else { out["startup"] = NSNull() }
        out["busy"] = busy ?? NSNull()
        out["closing"] = closing ?? NSNull()
        out["security"] = securityNote()
        // Several assistants (§28.3): absent otherwise, so the page is unchanged.
        if let assistants = assistantsStatus() { out["assistants"] = assistants }
        // Phone app (PHONE_MENU_DEFAULT_ON_PLAN §3.3): always present, except
        // on another assistant's settings page (a pointer there).
        if let phone = phoneStatus() { out["phone"] = phone }
        if env.otherAssistant {
            out["menu_child"] = true
            out["assistant_name"] = AssistantName.current()
        }
        // Plan Part B: waiting/recent settings results; the pairing step
        // keeps Briglia off; the handover link of a Briglia that started.
        out["settings_pending"] = env.pendingLines(lang)
        out["pairing_holds_off"] = env.live == nil && env.pairing.held
        if let handoverLink { out["redirect"] = handoverLink; if handoverServedAt == nil { handoverServedAt = now() } }
        return out
    }

    // MARK: Handover (plan B.10)

    /// A Briglia started while this offline page was open: its mutating
    /// tickets and jobs are revoked, the page keeps its state endpoint and is
    /// sent to the running Briglia's own menu.
    func beginHandover(link: String) async {
        guard handoverLink == nil, env.live == nil else { return }
        closing = "handover"
        validity.revokeAll()
        loginTask?.cancel()
        await endPairing()
        handoverLink = link
    }

    /// True once the page received the redirect.
    var handoverDone: Bool {
        guard handoverLink != nil, let served = handoverServedAt else { return false }
        return now().timeIntervalSince(served) >= 1
    }

    /// Ends the Telegram pairing step: invalidates its pending commits, then
    /// cancels and drains an in-flight getUpdates scan, then releases the
    /// lease (plan B.9).
    func endPairing() async {
        pairingGeneration &+= 1
        telegram = nil
        if let scanTask { scanTask.cancel(); await scanTask.value }
        scanTask = nil
        scanInFlight = false
        env.pairing.end()
    }

    private func securityNote() -> [String: Any] {
        if let security, now().timeIntervalSince(security.at) < Self.securityRefresh { return security.value }
        let value = env.security()
        security = (now(), value)
        return value
    }

    /// The AI provider part of the page state: the lane shown, what runs,
    /// every lane's saved setup, and the choices the page offers.
    func aiStatus() -> [String: Any] {
        var providers: [String: Any] = [:]
        var chat: [String: Any] = ["configured": laneReady(.chatgpt) || { if case .signedIn = snapshot.chatgpt { return true }; return false }(),
                                   "active": activeLane == .chatgpt]
        if let m = currentModel { chat["model"] = m; chat["model_label"] = Self.modelLabel(m); chat["effort"] = currentEffort ?? "high"
            chat["efforts"] = effortChoices(.chatgpt, model: m) }
        providers["chatgpt"] = chat
        for lane in [MenuLane.opencode, .openrouter] {
            let p = stored(lane)
            var d: [String: Any] = ["configured": p.configured, "active": activeLane == lane, "model": p.model,
                                    "model_label": p.model.isEmpty ? "" : Self.modelLabel(lane, p.model),
                                    "effort": p.effort.isEmpty ? "high" : p.effort, "text_only": p.textOnly,
                                    "efforts": effortChoices(lane, model: p.model)]
            if let k = p.keyMasked { d["key"] = k }
            providers[lane.rawValue] = d
        }
        // The OpenAI API profile (set up with briglia setup): shown as a lane
        // card the menu can switch to or remove, but not edit.
        if let p = snapshot.providers[ProviderProfiles.Profile.openai.rawValue], p.configured {
            var d: [String: Any] = ["configured": true, "active": snapshot.activeProfile == ProviderProfiles.Profile.openai.rawValue,
                                    "model": p.model, "model_label": p.model, "effort": p.effort]
            if let k = p.keyMasked { d["key"] = k }
            providers["openai"] = d
        }
        let savedOR = stored(.openrouter)
        let running = activeServer?.id
        let servers: [[String: Any]] = snapshot.servers.map { s in
            var d: [String: Any] = ["id": s.id, "name": s.name, "endpoint": s.endpoint, "model": s.model, "model_label": s.model,
                                    "effort": s.keyed ? (s.effort.isEmpty ? "high" : s.effort) : "", "text_only": s.textOnly,
                                    "keyed": s.keyed, "active": s.id == running,
                                    "efforts": s.id == running ? effortChoices(.local, model: s.model) : [String]()]
            if let k = s.keyMasked { d["key"] = k }
            return d
        }
        var out: [String: Any] = [
            "lane": lane.rawValue, "active": activeLane?.rawValue ?? NSNull(), "planned": plannedLane?.rawValue ?? NSNull(),
            "ready": isDone(.ai), "openai_required": openAIRequired, "media_via": mediaVia ?? NSNull(), "providers": providers,
            // The routes images and OCR take now (MediaRouting), for the Voice & images wording.
            "image_via": Self.routeWord(snapshot.imageVia), "ocr_via": Self.routeWord(snapshot.ocrVia),
            "servers": servers, "active_server": running ?? NSNull(), "max_servers": ProviderServers.maxServers,
            "servers_damaged": snapshot.serversDamaged,
            // Round 4: the "Briglia is using" selector disables the lanes that
            // need the OpenAI key while none is saved.
            "openai_key": openAIKeySaved, "needs_openai": MenuLane.allCases.filter(\.needsOpenAI).map(\.rawValue),
            "nothing_active": nothingActive,
            "opencode_models": OpenCodeGo.choices.map { ["id": $0.id, "label": $0.label, "recommended": $0.id == OpenCodeGo.defaultModel] as [String: Any] },
            "openrouter_default": Self.openRouterDefaultModel,
            "openrouter_default_label": Self.openRouterDefaultLabel,
            "openrouter_default_host": OpenRouterProviderPin.setupDefaultHostName,
            "openrouter_pin": snapshot.openRouterPin,
            // Recognition includes retired presets, while the buttons include
            // only the two current presets and a saved retired choice.
            "openrouter_known": OpenRouterPresets.known.map { preset -> [String: Any] in
                ["id": preset.id, "label": preset.label, "vision": true, "auto_host": preset.autoHostName ?? NSNull()]
            },
            "openrouter_presets": OpenRouterPresets.choices(saved: savedOR.configured ? savedOR.model : nil).map { preset -> [String: Any] in
                let status = OpenRouterPresets.hostStatus(model: preset.id, store: snapshot.orStore)
                return ["key": preset.key, "id": preset.id, "label": preset.label, "auto_host": preset.autoHostName ?? NSNull(),
                        "host_state": status.state.rawValue, "hosts": status.hosts.map(OpenRouterPresets.hostName)]
            },
            "openrouter_current_host": currentORHost(),
            "recommended_lane": MenuLane.openrouter.rawValue,
        ]
        // A model can outlive its key. Match saveProviderKey's precedence
        // even when the unconfigured profile has no display model.
        if !savedOR.configured, let model = OpenRouterPinMap.effectiveORModel(snapshot.orStore) {
            out["openrouter_stored_label"] = Self.modelLabel(.openrouter, model)
        }
        if activeLane == nil, let other = snapshot.otherProvider { out["other"] = other }
        if let c = hostCompanies, c.model == OpenRouterPinMap.effectiveORModel(snapshot.orStore) {
            out["openrouter_companies"] = ["model": c.model, "state": c.state, "rows": c.rows.map(OpenRouterHostRows.plain), "total": c.total,
                                           "pinned": OpenRouterProviderPin.pinnedSlugs(for: c.model, store: snapshot.orStore)] as [String: Any]
        }
        if let l = localListing {
            var d: [String: Any] = ["base": l.base, "state": l.state, "models": l.models, "server_id": l.serverId ?? NSNull(), "keyed": l.apiKey != nil]
            if let m = l.message { d["message"] = m }
            out["local"] = d
        }
        return out
    }

    private var lastFDACheck = Date.distantPast
    private func pollOutsideWorld(_ g: Int) {
        if env.live != nil, !liveRefreshInFlight, now().timeIntervalSince(lastLiveRefresh) >= Self.liveRefreshInterval {
            lastLiveRefresh = now()
            liveRefreshInFlight = true
            let epoch = snapshotEpoch
            let t = Task { @MainActor [weak self] in
                guard let self else { return }
                let fresh = await self.env.snapshot()
                self.liveRefreshInFlight = false
                guard self.snapshotEpoch == epoch, self.closing == nil else { return }
                self.snapshotEpoch &+= 1
                self.snapshot = fresh
                self.markCompleteIfReady()
            }
            pending.append(t)
        }
        if !env.isLinux, !snapshot.fdaGranted, now().timeIntervalSince(lastFDACheck) >= 1.5 {
            lastFDACheck = now()
            if env.appAccess() ?? env.quick.fullDiskAccessGranted() { snapshot.fdaGranted = true; markCompleteIfReady() }
        }
        guard var p = telegram, p.state == "waiting", !scanInFlight, now().timeIntervalSince(p.lastScan) >= 2 else { return }
        p.lastScan = now()
        telegram = p
        scanInFlight = true
        let token = p.token, since = p.since
        let ticket = validity.ticket(generation: g, slot: "telegram", claim: false)
        let t = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.env.telegramScan(token, since)
            self.scanInFlight = false
            guard !Task.isCancelled else { return }
            guard self.validity.isValid(ticket), var current = self.telegram, current.token == token, current.state == "waiting" else { return }
            switch result {
            case .waiting: break
            case .found(let chatId, _) where current.rejected.contains(chatId):
                break   // the person said "not me": keep waiting for someone else
            case .found(let chatId, let name):
                current.state = "found"; current.chatId = chatId; current.name = name
                self.telegram = current
            case .failed(let why):
                self.lastTelegramError = self.telegramScanFailure(why)
                self.scanTask = nil
                await self.endPairing()
            }
        }
        scanTask = t
        pending.append(t)
    }
    /// A scan failure surfaces on the next action's reply (and in status).
    private(set) var lastTelegramError: String?

    // MARK: Actions

    /// One page action → `{ok, message?, status}`, or nil when the action's
    /// link was revoked (the router answers 404). An action replaced by a
    /// newer one on the same setting answers `{ok: false, superseded: true}`
    /// with nothing written.
    func handle(_ body: [String: Any], generation g: Int = 0, scope: RequestScope? = nil) async -> [String: Any]? {
        if let scope { return await Self.$requestScope.withValue(scope) { await self.handle(body, generation: g) } }
        // The ticket this request was admitted under. It travels with the
        // request into the task below (`perform` reads it for the phone
        // actions): a ticket taken when that task runs would carry the
        // epoch of that later moment, after a revocation in between.
        let admission = validity.ticket(generation: g, slot: nil, claim: false)
        guard validity.isValid(admission) else { return nil }
        inFlight += 1
        defer { inFlight -= 1 }
        let action = body["action"] as? String ?? ""
        let id = UUID()
        let pending = PendingBox()
        let work = Self.$requestPending.withValue(pending) {
            Task { @MainActor in try await self.perform(action, body, g, admission) }
        }
        requestTasks[id] = work
        defer { requestTasks[id] = nil }
        siwcEditPending = false
        var result: (Bool, String?)
        do {
            result = try await work.value
            if let hook = Self.afterPerformForTesting { await hook(action) }
        } catch MenuValidity.Voided.superseded {
            return ["ok": false, "superseded": true, "status": status(generation: g)]
        } catch {
            // Under a host, Stop (pressed in another tab) voids this request
            // after its change was saved: the save keeps its answer. The
            // process ends after that answer is out (it is owed), and the
            // page must not read a saved change as lost. Any other voided
            // request gets no answer, as ever.
            if hostedStopTaken, pending.committed, case .revoked? = error as? MenuValidity.Voided {
                var out: [String: Any] = ["ok": true, "status": status(generation: g)]
                if pending.pending { out["message"] = pendingNote }
                return out
            }
            return nil
        }
        if action == "siwc_account" {
            // Read only at delivery, after any suspension. This response
            // deliberately has no general settings or masked keys.
            guard validity.isValid(admission) else { return nil }
            guard pending.wantsSIWCAccount, let card = try? siwcAccountCard(admission) else { return ["ok": false] }
            guard validity.isValid(admission) else { return nil }
            return ["ok": true, "siwc_account": card.json]
        }
        if let start = pending.siwcStart {
            if !validity.isValid(admission) || !siwcCanOpen(start, confirmation: body["switch_confirmation"] as? String) {
                _ = await siwcFlow.cancelAttempt(start.pending)
                result = (false, siwcAccountRefusal)
            }
            if siwcOpening == start.pending { siwcOpening = nil }
        }
        if action == "siwc_continue", !validity.isValid(admission) { return nil }
        var out: [String: Any] = ["ok": result.0, "status": status(generation: g)]
        if result.0, let start = pending.siwcStart { out["siwc_started"] = start.pending }
        if pending.retryLater { out["retry_later"] = true }
        if result.0, let model = pending.unavailableModel {
            out["unavailable_model"] = model
            let notice = Self.unavailableModelMessage(model, lang: lang, terminal: false)
            result.1 = pending.pending ? pendingNote + " " + notice : notice
        } else if result.0, pending.pending { result.1 = pendingNote }
        // (0.2.80) This request's paste's own final outcome, for the page to
        // show when what it renders does not (`pasteOutcomeJSON`).
        if let own = pending.pasteOutcome { out["siwc_outcome"] = pasteOutcomeJSON(own) }
        if let message = result.1 { out["message"] = MenuEnvironment.oneLanguage(message, lang) }
        return out
    }

    func str(_ body: [String: Any], _ key: String) -> String {
        ((body[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The setting an action changes: a newer action on it voids older ones.
    static func slot(_ action: String, _ body: [String: Any]) -> String? {
        switch action {
        case "name": return "name"
        case "key", "key_remove":
            let kind = (body["kind"] as? String) ?? ""
            return kind == "agentmail" ? "email" : "key:\(kind)"
        case "freesearch": return "key:serper"
        case "email_off": return "email"
        // One slot for everything that changes which AI runs or how: a newer
        // choice (another lane, a sign-out, a new key) voids an older one
        // still checking, so a late check can't switch the provider back.
        case "chatgpt_browser", "chatgpt_code", "chatgpt_cancel", "chatgpt_logout", "chatgpt_model", "chatgpt_use",
             "lane", "provider_key", "provider_model", "provider_host", "provider_use", "effort",
             "server_save", "server_use", "lane_remove", "lane_select": return "ai"
        case "telegram_token", "telegram_wait", "telegram_manual", "telegram_reset", "telegram_confirm": return "telegram"
        case "assistant_add": return "assistant_add"
        case "assistant_start", "assistant_stop", "assistant_rename", "assistant_delete":
            return "assistant:" + ((body["profile"] as? String) ?? "")
        case "phone_pair", "phone_pair_cancel", "phone_remove", "phone_reset", "phone_relay_add", "phone_relay_reset": return "phone"
        default: return nil
        }
    }

    private func perform(_ action: String, _ body: [String: Any], _ g: Int, _ admission: MenuValidity.Ticket) async throws -> (Bool, String?) {
        guard closing == nil else { return (false, L("This page is closing.", "Questa pagina si sta chiudendo.")) }
        if startup?.state == "running", action != "lang" {
            return (false, L("Briglia is starting \u{2014} one moment.", "Briglia si sta avviando: un momento."))
        }
        if env.live != nil, let refusal = liveRefusal(action, body) { return (false, refusal) }
        let ticket = validity.ticket(generation: g, slot: Self.slot(action, body), claim: true)
        let validity = self.validity
        /// Checked before every write; handed to setup-api / the subscription
        /// store, which call it again right before their own writes.
        // (Stage S8, R4: a phone request's scope, captured here, is checked
        // with it at every write.)
        let scope = Self.requestScope
        let checkpoint: @Sendable () throws -> Void = { try validity.check(ticket); try scope?.check() }
        if let result = try await performAssistantAction(action, body, checkpoint: checkpoint) { return result }
        // The phone actions change the running assistant in the call
        // itself (no setup-api, no settings writer behind them to check
        // again), so each is preceded by this check: the request as it was
        // admitted is still valid (the link was not replaced and the page
        // not closed since, although this task ran later), and no newer
        // phone action replaced it.
        if let result = try performPhoneAction(action, body, checkpoint: {
            try validity.check(admission)
            try checkpoint()
        }) { return result }
        if Self.siwcActions.contains(action) {
            try validity.check(admission)
            return await performSIWC(action, body, admission)
        }
        // On the Sign in with ChatGPT route the legacy ChatGPT writes would
        // switch the route back; model/effort go through an SIWC activation.
        if let handled = await performSIWCRouteEdit(action, body) { return handled }
        // A settings page opened for another assistant (§28.3) has no Start
        // or Stop: that assistant is started and stopped from the first
        // assistant's Assistants page.
        if env.otherAssistant, action == "finish", ["start", "stop"].contains((body["what"] as? String) ?? "") {
            return (false, L("Start and stop this assistant from your first assistant\u{2019}s menu (Assistants).",
                             "Avvia e ferma questo assistente dal menu del tuo primo assistente (Assistenti)."))
        }
        /// The AI settings this action was chosen against: its write is
        /// refused if they changed before it (see `guardedAIWrite`).
        let basis = Self.aiState(snapshot)
        switch action {
        case "lang":
            let value = str(body, "lang")
            guard value == "en" || value == "it" else { return (false, nil) }
            lang = value
            return (true, nil)

        case "name":
            let name = str(body, "name")
            guard !name.isEmpty, name.count <= 100 else { return (false, L("Type your name first.", "Scrivi prima il tuo nome.")) }
            var request: [String: Any] = ["identity": ["user_name": name]]
            // The first assistant, chosen in the same step of a new installation.
            let assistant = str(body, "assistant_name"), character = str(body, "character")
            if !assistant.isEmpty {
                request["assistant"] = character.isEmpty ? ["name": assistant] : ["name": assistant, "character": character]
            }
            try checkpoint()
            let result = await env.apply(request, checkpoint)
            try checkpoint()
            await reload()
            return result["ok"] as? Bool == true ? (true, L("Nice to meet you, \(name)!", "Piacere di conoscerti, \(name)!")) : (false, applyError(result))

        case "key":
            return try await saveKey(kind: str(body, "kind"), key: str(body, "key"), checkpoint: checkpoint)

        case "key_remove" where ["serper", "jina"].contains(str(body, "kind")):
            // Optional keys (KEYLESS_WEB plan A.8): removing one returns to
            // the free keyless service.
            let kind = str(body, "kind")
            try checkpoint()
            let result = await env.apply([kind: ["remove": true]], checkpoint)
            try checkpoint()
            await reload()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            if kind == "jina" {
                return (true, L("Key removed. Briglia reads web pages with Jina without a key.", "Chiave rimossa. Briglia legge le pagine web con Jina senza chiave."))
            }
            return snapshot.freeSearchOn
                ? (true, L("Key removed. Briglia searches for free with Parallel.", "Chiave rimossa. Briglia cerca gratis con Parallel."))
                : (true, L("Key removed. Web search is off (free search is switched off).", "Chiave rimossa. La ricerca web è disattivata (la ricerca gratuita è spenta)."))

        case "phone_switch":
            // PHONE_MENU_DEFAULT_ON_PLAN §3.3: the saved choice, through the
            // settings writer like free search. It takes effect at the next
            // start of Briglia; the page says how.
            guard env.phone.enabled(), let on = body["on"] as? Bool else { return (false, nil) }
            try checkpoint()
            let result = await env.apply(["phone_app": ["enabled": on]], checkpoint)
            try checkpoint()
            await reload()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            return (true, nil)

        case "freesearch":
            let on = body["on"] as? Bool ?? true
            if on, let locked = snapshot.freeSearchLocked {
                return (false, locked == "withdrawn"
                    ? L("Free search isn\u{2019}t available in this version of Briglia. Add a Serper.dev key instead.", "La ricerca gratuita non è disponibile in questa versione di Briglia. Aggiungi una chiave Serper.dev.")
                    : L("Free search is forced off by BRIGLIA_KEYLESS_SEARCH=0 in Briglia\u{2019}s environment.", "La ricerca gratuita è forzata a spenta da BRIGLIA_KEYLESS_SEARCH=0 nell\u{2019}ambiente di Briglia."))
            }
            try checkpoint()
            let result = await env.apply(["web": ["keyless_search": on]], checkpoint)
            try checkpoint()
            await reload()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            return (true, on
                ? L("Free search is on: without a Serper key, Briglia searches with Parallel.", "Ricerca gratuita attiva: senza chiave Serper, Briglia cerca con Parallel.")
                : L("Free search is off: without a Serper key, Briglia doesn\u{2019}t search the web.", "Ricerca gratuita disattivata: senza chiave Serper, Briglia non cerca sul web."))

        case "key_remove":
            guard str(body, "kind") == "openai" else { return (false, L("Only the optional OpenAI key can be removed.", "Si può rimuovere solo la chiave OpenAI, che è facoltativa.")) }
            guard !openAIRequired else {
                return (false, L("With \(stepTitle(.ai)), Briglia reads web pages with this key, so it can\u{2019}t be removed. Paste a new key instead.",
                                 "Con \(stepTitle(.ai)) Briglia legge le pagine web con questa chiave, quindi non si può rimuovere. Incollane una nuova."))
            }
            try checkpoint()
            let result = await env.apply(["openai": ["remove": true]], checkpoint)
            try checkpoint()
            await reload()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            if mediaViaOpenRouter, snapshot.imageVia != .openRouter {
                return (true, L("Key removed. Voice messages now go through OpenRouter.", "Chiave rimossa. I messaggi vocali ora passano da OpenRouter."))
            }
            return mediaViaOpenRouter
                ? (true, L("Key removed. Voice messages and images now go through OpenRouter.", "Chiave rimossa. Messaggi vocali e immagini ora passano da OpenRouter."))
                : (true, L("Key removed. Voice messages and image creation are off.", "Chiave rimossa. Messaggi vocali e creazione di immagini sono disattivati."))

        case "email_off":
            try checkpoint()
            let result = await env.apply(["email_calendar": ["provider": "none"]], checkpoint)
            try checkpoint()
            await reload()
            return result["ok"] as? Bool == true ? (true, L("Email is off. Your key is kept, so you can turn it back on any time.", "Email disattivata. La chiave resta salvata, così puoi riattivarla quando vuoi.")) : (false, applyError(result))

        case "email_tool":
            guard busy == nil else { return (false, L("Please wait for the current installation to finish.", "Aspetta che finisca l\u{2019}installazione in corso.")) }
            startEmailToolInstall(checkpoint)
            return (true, nil)

        case "chatgpt_browser", "chatgpt_code":
            return await startSignIn(browser: action == "chatgpt_browser", checkpoint: checkpoint)

        case "chatgpt_cancel":
            loginTask?.cancel(); loginTask = nil; loginAttempt = nil; login = nil
            return (true, L("Sign-in cancelled.", "Accesso annullato."))

        case "chatgpt_logout":
            let again = body["again"] as? Bool == true
            // Sign-out supersedes a sign-in still in progress.
            loginTask?.cancel(); loginTask = nil; loginAttempt = nil; login = nil
            try checkpoint()
            let result = await env.subscription(["action": "logout"], checkpoint)
            try checkpoint()
            await reload()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            return (true, again ? L("Signed out. Now sign in with the account you want.", "Disconnesso. Ora accedi con l\u{2019}account che vuoi usare.") : L("Signed out. Briglia can\u{2019}t answer until you sign in again.", "Disconnesso. Briglia non può rispondere finché non accedi di nuovo."))

        case "chatgpt_model":
            let model = str(body, "model")
            guard ResponsesAdapter.subscriptionKnownModels.contains(where: { $0.id == model }) else { return (false, L("Unknown model.", "Modello sconosciuto.")) }
            try checkpoint()
            // (Phone route changes, stage S8: the stored effort repaired by
            // the Telegram command's rule, when it differs. The page never
            // sends `effort` here.)
            let effort = requestedEffort(body, model: model) ?? compatibleEffort(currentEffort ?? "high", model: model)
            guard let result = try await guardedAIWrite(basis, { await self.env.subscription(["action": "select", "model": model, "effort": effort], checkpoint) }) else {
                return (false, staleMessage)
            }
            try checkpoint()
            await reload()
            return result["ok"] as? Bool == true ? (true, L("Briglia now thinks with \(Self.modelLabel(model)).", "Ora Briglia ragiona con \(Self.modelLabel(model)).")) : (false, applyError(result))

        case "chatgpt_use":
            return try await selectAndProbe(basis: basis, checkpoint)

        case "lane":
            let raw = str(body, "lane")
            if raw.isEmpty { plannedLane = nil; return (true, nil) }
            guard let chosen = MenuLane(rawValue: raw) else { return (false, L("Unknown choice.", "Scelta sconosciuta.")) }
            plannedLane = chosen == activeLane ? nil : chosen
            plannedForMedia = str(body, "purpose") == "media" && chosen == .openrouter && plannedLane == .openrouter
            return (true, nil)

        case "provider_key":
            return try await saveProviderKey(profile: str(body, "profile"), key: str(body, "key"), model: str(body, "model"), basis: basis, checkpoint: checkpoint)

        case "provider_model":
            return try await changeProviderModel(body, basis: basis, checkpoint: checkpoint)

        case "provider_host":
            return try await setProviderHost(body, basis: basis, checkpoint: checkpoint)

        case "provider_use":
            return try await useLane(str(body, "profile"), basis: basis, checkpoint: checkpoint)

        case "provider_hosts":
            return await listHostCompanies(model: str(body, "model"), generation: g)

        case "local_models":
            return await listLocalModels(str(body, "base_url"), typedKey: str(body, "api_key"), serverId: str(body, "server_id"), generation: g)

        case "server_save":
            return try await saveServer(body, basis: basis, checkpoint: checkpoint)

        case "server_use":
            return try await useServer(str(body, "id"), basis: basis, checkpoint: checkpoint)

        case "lane_remove":
            return try await removeLane(body, basis: basis, checkpoint: checkpoint)

        case "lane_select":
            // The "Briglia is using" selector: one entry per saved lane.
            let lane = str(body, "lane")
            // A pick made on a page older than a switch elsewhere (Telegram
            // /provider, another page) is refused and the page refreshed,
            // even when it names the lane the old page showed in use.
            if Self.aiState(await env.snapshot()) != basis { await reload(); return (false, staleMessage) }
            if lane == "server" { return try await useServer(str(body, "id"), basis: basis, checkpoint: checkpoint) }
            guard ["chatgpt", "opencode", "openrouter", "openai"].contains(lane) else { return (false, L("Unknown provider.", "Fornitore sconosciuto.")) }
            if lane == "chatgpt", snapshot.chatgptReady { return (true, nil) }
            if lane != "chatgpt", snapshot.activeProfile == lane { return (true, nil) }
            return try await useLane(lane, basis: basis, checkpoint: checkpoint)

        case "effort":
            return try await changeEffort(str(body, "effort"), basis: basis, checkpoint: checkpoint)

        case "telegram_token":
            let token = str(body, "token")
            guard !token.isEmpty else { return (false, L("Paste the token from @BotFather first.", "Incolla prima il token di @BotFather.")) }
            guard token.contains(":"), token.count <= 200 else {
                return (false, L("That doesn\u{2019}t look like a bot token. It looks like 123456789:AAE\u{2026} \u{2014} copy the whole line from BotFather.", "Questo non sembra il token di un bot. Somiglia a 123456789:AAE\u{2026}: copia l\u{2019}intera riga da BotFather."))
            }
            let probe = await env.probe(["kind": "telegram", "token": token])
            try checkpoint()
            guard probe["ok"] as? Bool == true else {
                return (false, L("Telegram didn\u{2019}t accept this token. Copy it again from @BotFather (the whole line, like 123456789:AAE\u{2026}).", "Telegram non ha accettato questo token. Copialo di nuovo da @BotFather (l\u{2019}intera riga, tipo 123456789:AAE\u{2026})."))
            }
            lastTelegramError = nil
            // The pairing step holds the instance lease while it is open
            // (plan B.9): no Briglia can start polling this bot meanwhile.
            if env.live == nil, !env.pairing.begin() {
                return (false, L("Briglia is running right now, so this page can\u{2019}t connect a bot. Send /switchbot to Briglia on Telegram, or stop Briglia and try again.",
                                 "Briglia è in funzione, quindi questa pagina non può collegare un bot. Invia /switchbot a Briglia su Telegram, oppure ferma Briglia e riprova."))
            }
            // `manual`: the chat ID is already known (quick setup's
            // --telegram-chat-id), so the step opens in the "type your ID"
            // state and never scans the bot.
            telegram = TelegramPending(token: token, bot: probe["bot_username"] as? String ?? "your_bot",
                                       state: body["manual"] as? Bool == true ? "manual" : "waiting",
                                       since: now(), lastScan: .distantPast)
            return (true, nil)

        case "telegram_wait":
            guard var p = telegram else { return (false, L("Paste your bot token first.", "Incolla prima il token del bot.")) }
            if p.state == "found", let rejected = p.chatId { p.rejected.insert(rejected) }
            p.state = "waiting"; p.name = nil; p.chatId = nil; p.since = now(); p.lastScan = .distantPast
            telegram = p
            return (true, nil)

        case "telegram_manual":
            guard var p = telegram else { return (false, L("Paste your bot token first.", "Incolla prima il token del bot.")) }
            p.state = "manual"; telegram = p
            return (true, nil)

        case "telegram_reset":
            await endPairing()
            return (true, nil)

        case "telegram_confirm":
            return try await confirmTelegram(chatId: str(body, "chat_id"), checkpoint: checkpoint)

        case "fda_open":
            env.quick.openSettingsPane()
            return (true, L("System Settings is open. Turn on \(snapshot.terminalApp) in the list \u{2014} this page notices by itself.", "Impostazioni di Sistema è aperto. Attiva \(snapshot.terminalApp) nell\u{2019}elenco: questa pagina se ne accorge da sola."))

        case "keepawake":
            return try await fixKeepAwake(how: str(body, "how"), checkpoint: checkpoint)

        case "upgradecheck":
            // Security plan v8 §5.6: the same serialized setting write as
            // /upgradecheck and `briglia upgradecheck` (a running checker
            // re-reads it under the lock; OFF stops automatic requests).
            let on = body["on"] as? Bool ?? true
            try checkpoint()
            do {
                try env.setUpdateCheck(on)
            } catch {
                return (false, L("Could not save the update-check setting: \(error.localizedDescription)",
                                 "Impossibile salvare l\u{2019}impostazione del controllo aggiornamenti: \(error.localizedDescription)"))
            }
            security = nil
            return (true, on
                ? L("Update checks are on: every 6 hours Briglia looks for a new version and tells you once. This check never installs anything by itself.",
                    "Controllo aggiornamenti attivo: ogni 6 ore Briglia cerca una nuova versione e te lo dice una volta. Questo controllo non installa mai nulla da solo.")
                : L("Automatic checks are off. Briglia sends no automatic update requests or notices. Use /upgrade check to request a check or /upgrade to update.",
                    "Controlli automatici disattivati. Briglia non invia richieste o avvisi automatici di aggiornamento. Usa /upgrade check per richiedere un controllo o /upgrade per aggiornare."))

        case "recheck":
            await reload()
            refreshToolchain()
            return (true, nil)

        case "tools_install":
            return installTools(checkpoint)

        case "finish":
            let what = str(body, "what")
            // start: run Briglia; stop: close and keep it off (Linux: also
            // off at boot); quit: close, leaving things as they were.
            guard ["start", "stop", "quit"].contains(what) else { return (false, L("Unknown choice.", "Scelta sconosciuta.")) }
            if env.live != nil {
                // The live hub: Briglia already runs. Stop ends it once the
                // page has its answer; Close only closes the page.
                guard what != "start" else { return (false, L("Briglia is already running.", "Briglia è già in funzione.")) }
                // Under a host the Stop is decided here, before the page is
                // told anything: a stop that cannot be recorded leaves the
                // page open with the reason, and Briglia running.
                if what == "stop", let decide = env.live?.hostedStop {
                    switch decide() {
                    case .stopping: hostedStopTaken = true
                    case .notSaved:
                        return (false, L("Briglia could not save the stop on this computer\u{2019}s disk, so it keeps running. Check the disk, then press Stop again.",
                                         "Briglia non è riuscito a salvare l\u{2019}arresto sul disco di questo computer, quindi resta acceso. Controlla il disco, poi premi di nuovo Ferma."))
                    case .closing:
                        return (false, L("Briglia is closing right now, so this Stop was not saved. If it comes back, press Stop again.",
                                         "Briglia si sta chiudendo proprio ora, quindi questo arresto non è stato salvato. Se torna acceso, premi di nuovo Ferma."))
                    }
                }
                closing = what
                validity.revokeAll()
                loginTask?.cancel()
                if what == "stop" { stopRequested = true }
                return (true, nil)
            }
            if what == "start", offInApp {
                // Started here it would run in this Terminal window, beside the app.
                return (false, L("Turn Briglia on in the Briglia app.", "Accendi Briglia dall\u{2019}app Briglia."))
            }
            if what == "start" {
                let missing = missingRequired
                if toolchain == nil && missing == [.tools] { return (false, L("Still checking the document tools \u{2014} try again in a moment.", "Sto ancora controllando gli strumenti per i documenti: riprova tra un attimo.")) }
                guard missing.isEmpty else { return (false, L("Finish these first: ", "Prima completa: ") + missing.map { stepTitle($0) }.joined(separator: ", ") + ".") }
            }
            guard busy == nil else { return (false, L("Please wait for the current installation to finish.", "Aspetta che finisca l\u{2019}installazione in corso.")) }
            if what == "start" && env.isLinux {
                // Close only once the service really runs (see Startup).
                beginStartup(checkpoint)
                return (true, nil)
            }
            startup = nil
            closing = what
            // Close voids every other ticket at once: a check still running
            // cannot save after the page said goodbye. `revoke()` (at
            // shutdown) cancels and waits for the rest.
            validity.revokeAll()
            loginTask?.cancel()
            return (true, nil)

        default:
            return (false, L("Unknown action.", "Azione sconosciuta."))
        }
    }

    // MARK: Live hub

    /// Stop was chosen on the live hub: the host stops Briglia after the
    /// page received its answer.
    private(set) var stopRequested = false
    /// Stop under a host was decided in this page (the process ends).
    private(set) var hostedStopTaken = false

    /// Actions the live hub can't do while Briglia runs, with why. The bot
    /// Briglia is polling can't be swapped under it (and scanning it would
    /// collide with Briglia's own polling); jobs that ask for a password
    /// need the terminal, which a running Briglia doesn't have.
    private func liveRefusal(_ action: String, _ body: [String: Any]) -> String? {
        /// This page has no Stop for another assistant.
        let wholeComputer = L("This applies to the whole computer. Do it in your first assistant\u{2019}s menu.",
                              "Questo vale per tutto il computer. Fallo nel menu del tuo primo assistente.")
        switch action {
        case "telegram_token", "telegram_wait", "telegram_manual", "telegram_confirm":
            if underApp {
                return L("Briglia is running, and meanwhile a Telegram bot can\u{2019}t be connected or changed on this page. To change the bot, send /switchbot to Briglia on Telegram. Telegram is set up before the Briglia app takes over, or while Briglia is off.",
                         "Briglia è in funzione, e intanto da questa pagina non si può collegare né cambiare un bot Telegram. Per cambiare bot, invia /switchbot a Briglia su Telegram. Telegram si configura prima che l\u{2019}app Briglia ne prenda il controllo, oppure mentre Briglia non è in funzione.")
            }
            if env.otherAssistant {
                return L("This assistant is on, and meanwhile its Telegram bot can\u{2019}t be connected or changed here. Turn it off in your first assistant\u{2019}s menu (Assistants), then open its settings again. If it already has a bot, you can also send it /switchbot on Telegram.",
                         "Questo assistente è acceso, e intanto da qui non si può collegare né cambiare il suo bot Telegram. Spegnilo nel menu del tuo primo assistente (Assistenti), poi riapri le sue impostazioni. Se ha già un bot, puoi anche inviargli /switchbot su Telegram.")
            }
            return L("Briglia is using this Telegram bot right now. To connect a different one, press Stop, then open briglia menu again \u{2014} or send /switchbot to Briglia on Telegram.",
                     "Briglia sta usando questo bot Telegram. Per collegarne un altro premi Ferma, poi riapri briglia menu, oppure invia /switchbot a Briglia su Telegram.")
        case "keepawake" where str(body, "how") == "mask":
            if env.otherAssistant { return wholeComputer }
            return L("This asks for your password in the terminal. Press Stop, then open briglia menu again to do it.",
                     "Questo chiede la password nel terminale. Premi Ferma, poi riapri briglia menu per farlo.")
        case "tools_install":
            #if os(Linux)
            if let status = toolchain, env.quick.toolchainJobs(status).contains(where: { $0.mode == .terminalHandoff }) {
                if env.otherAssistant { return wholeComputer }
                return L("Installing these asks for your password in the terminal. Press Stop, then open briglia menu again to install them.",
                         "L\u{2019}installazione chiede la password nel terminale. Premi Ferma, poi riapri briglia menu per installarli.")
            }
            #endif
            // macOS: every tools job is detached (brew asks for no password),
            // so the planner — which probes for a usable Python — runs once,
            // in installTools (Codex plan review r1, Q3).
            return nil
        default:
            return nil
        }
    }

    // MARK: Linux start

    private func beginStartup(_ checkpoint: @escaping @Sendable () throws -> Void) {
        startup = Startup(state: "running", step: L("Checking this computer\u{2026}", "Controllo questo computer\u{2026}"), message: nil)
        busy = "starting"
        startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStartup(checkpoint)
            self.startupTask = nil
        }
    }

    private func runStartup(_ checkpoint: @escaping @Sendable () throws -> Void) async {
        func step(_ en: String, _ it: String) { startup?.step = L(en, it) }
        func fail(_ message: String) {
            busy = nil
            startup = Startup(state: "failed", step: "", message: message)
        }
        guard env.systemdSessionAvailable() else {
            fail(L("This computer can\u{2019}t run Briglia as a background service (there is no systemd user session). Close this page and type briglia setup in the terminal, or run briglia daemon in a terminal window.",
                   "Questo computer non può far funzionare Briglia in background (manca la sessione utente di systemd). Chiudi questa pagina e scrivi briglia setup nel terminale, oppure avvia briglia daemon in una finestra del terminale."))
            return
        }
        step("Installing the background service\u{2026}", "Installo il servizio in background\u{2026}")
        do { try env.quick.installUnit() } catch {
            fail(L("The background service couldn\u{2019}t be installed: \(error.localizedDescription)", "Non è stato possibile installare il servizio in background: \(error.localizedDescription)"))
            return
        }
        guard (try? checkpoint()) != nil else { fail(L("Cancelled.", "Annullato.")); return }
        // The service's daemon needs the instance lease the menu holds.
        env.quick.releaseLease()
        leaseHandedOff = true
        step("Starting Briglia\u{2026}", "Avvio Briglia\u{2026}")
        var failure = await env.quick.enableService(runner)
        if failure == nil {
            step("Checking that Briglia is running (usually under a minute)\u{2026}", "Controllo che Briglia sia in funzione (di solito meno di un minuto)\u{2026}")
            let evidence = await env.quick.serviceEvidence()
            if !evidence.ok { failure = evidence.detail }
        }
        if let failure {
            // Take the settings back so Retry (or closing) works from a clean state.
            _ = env.quick.stopService()
            let back = env.quick.reacquireLease()
            if back { leaseHandedOff = false }
            fail(L("Briglia didn\u{2019}t start: \(failure).", "Briglia non si è avviato: \(failure).")
                 + (back ? "" : L(" Close this page and type briglia menu again.", " Chiudi questa pagina e scrivi di nuovo briglia menu.")))
            return
        }
        busy = nil
        startup = nil
        closing = "start"
        validity.revokeAll()
    }

    // MARK: Keys

    static func validKeyFormat(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 4096 && !key.contains(where: { $0.isNewline })
    }

    private func saveKey(kind: String, key: String, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard ["serper", "jina", "openai", "agentmail"].contains(kind) else { return (false, L("Unknown key.", "Chiave sconosciuta.")) }
        guard Self.validKeyFormat(key) else { return (false, L("Paste your key first.", "Incolla prima la chiave.")) }
        let item: MenuItem = kind == "agentmail" ? .email : MenuItem(rawValue: kind)!
        let probe = await env.probe(["kind": kind, "api_key": key])
        try checkpoint()
        guard probe["ok"] as? Bool == true else { return (false, keyError(item, Self.probeReason(probe))) }
        let payload: [String: Any] = kind == "agentmail"
            ? ["email_calendar": ["provider": "agentmail", "api_key": key, "install_cli": false] as [String: Any]]
            : [kind: ["api_key": key]]
        let result = await env.apply(payload, checkpoint)
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        if kind == "openai", nothingActive, let pending = pendingLaneNeedingKey() {
            // A fresh setup whose first lane was waiting for this key: it
            // becomes the one in use now.
            let (activated, message) = try await activatePending(pending, checkpoint: checkpoint)
            if activated { return (true, L("Key saved. ", "Chiave salvata. ") + (message ?? "")) }
        }
        if kind == "agentmail" {
            let inbox = (probe["inboxes"] as? [String])?.first.map { self.L(" Briglia\u{2019}s address: \($0).", " Indirizzo di Briglia: \($0).") } ?? ""
            if !snapshot.agentMailCLIInstalled && busy == nil { startEmailToolInstall(checkpoint) }
            return (true, L("Email connected.\(inbox)", "Email collegata.\(inbox)"))
        }
        return (true, keySavedMessage(item))
    }

    private func startEmailToolInstall(_ checkpoint: @escaping @Sendable () throws -> Void) {
        busy = "email_tool"
        jobLines = []
        let t = Task { @MainActor [weak self] in
            guard let self else { return }
            // (Phone polish Part B, R6 sweep) the install writes the email
            // tool's runtime selection, which the setup → full switch reads
            // when it starts email: admitted for the whole install, never
            // started while the switch runs.
            guard await self.env.switchAdmit() else {
                self.busy = nil
                self.toolsError = ConversationManager.startingRefusal
                return
            }
            let failure = await self.env.quick.installAgentMail({ line in
                Task { @MainActor [weak self] in self?.appendJobLine(line) }
            }, { try checkpoint(); try Task.checkCancellation() }, self.runner)
            await self.env.switchRelease()
            await self.reload()
            self.busy = nil
            if let failure { self.toolsError = self.L("The email tool didn\u{2019}t install: \(failure)", "Lo strumento email non si è installato: \(failure)") }
        }
        pending.append(t)
    }

    // MARK: ChatGPT

    private var currentModel: String? {
        if case .signedIn(_, let m, _, _) = snapshot.chatgpt { return m }
        return nil
    }
    private var currentEffort: String? {
        if case .signedIn(_, _, let e, _) = snapshot.chatgpt { return e }
        return nil
    }
    private func compatibleEffort(_ effort: String, model: String) -> String {
        ResponsesAdapter.allowedEfforts(model: model).contains(effort) ? effort : "high"
    }

    /// An `effort` member of a ChatGPT model change (phone route changes
    /// only), when it is one the model takes.
    func requestedEffort(_ body: [String: Any], model: String) -> String? {
        guard let effort = body["effort"] as? String, ResponsesAdapter.allowedEfforts(model: model).contains(effort) else { return nil }
        return effort
    }

    private func startSignIn(browser: Bool, checkpoint: @escaping @Sendable () throws -> Void) async -> (Bool, String?) {
        // The server enforces what the signed-in page only offers: a working
        // active login is signed out before another account signs in.
        if let block = await env.loginBlock() { return (false, loginBlockMessage(block)) }
        loginTask?.cancel()
        let attempt = UUID()
        loginAttempt = attempt
        login = Login(kind: browser ? "browser" : "code", state: "starting")
        let openURL = env.openURL
        let loginEnv = env
        let commit: SubscriptionLogin.CommitHook = { [weak self] write in
            guard let self else { throw CancellationError() }
            return try await self.commitSignIn(write, attempt: attempt, browser: browser, checkpoint: checkpoint)
        }
        loginTask = Task { @MainActor [weak self] in
            do {
                if browser {
                    try await loginEnv.browserLogin({ url in
                        openURL(url)
                        Task { @MainActor [weak self] in
                            guard let self, self.loginAttempt == attempt else { return }
                            self.login = Login(kind: "browser", state: "waiting", url: url)
                        }
                    }, commit)
                } else {
                    try await loginEnv.deviceLogin({ url, code in
                        Task { @MainActor [weak self] in
                            guard let self, self.loginAttempt == attempt else { return }
                            self.login = Login(kind: "code", state: "waiting", url: url, code: code)
                        }
                    }, commit)
                }
                guard let self, self.loginAttempt == attempt, !Task.isCancelled else { return }
                let selection = self.signInSelection ?? (false, nil)
                self.signInSelection = nil
                var (ok, message) = selection
                let saveOnly = self.signInSaveOnly
                self.signInSaveOnly = false
                if ok && !saveOnly { (ok, message) = try await self.probeChatGPT(checkpoint) }
                guard self.loginAttempt == attempt else { return }
                self.loginAttempt = nil
                self.login = ok ? nil : Login(kind: browser ? "browser" : "code", state: "error", message: message)
            } catch is MenuValidity.Voided {
                // A newer ChatGPT action or the end of the session replaced
                // this sign-in: nothing more is written; clear its spinner.
                guard let self, self.loginAttempt == attempt else { return }
                self.loginAttempt = nil
                self.login = nil
            } catch let refused as MenuSignInRefused {
                guard let self, self.loginAttempt == attempt else { return }
                self.loginAttempt = nil
                self.login = Login(kind: browser ? "browser" : "code", state: "error", message: self.signInRefusedMessage(refused))
            } catch {
                guard let self, self.loginAttempt == attempt, !Task.isCancelled else { return }
                self.loginAttempt = nil
                self.login = Login(kind: browser ? "browser" : "code", state: "error", message: loginError(error.localizedDescription, browser: browser))
            }
        }
        // Give the flow a moment to produce the link or code, so the page can
        // show it in the same reply.
        for _ in 0..<100 {
            if let l = login, l.state != "starting" { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if let l = login, l.state == "error" { return (false, l.message) }
        return (true, nil)
    }

    /// Why the final step of a sign-in wrote nothing.
    enum MenuSignInRefused: Error { case busy, activeLogin }
    /// How long the final sign-in step waits for the running Briglia to be
    /// idle (it holds the new login only in memory meanwhile).
    static var signInCommitWait: Double = 120
    /// The switch made together with a sign-in's commit, read by the sign-in
    /// task once the login returns.
    private var signInSelection: (Bool, String?)?
    /// The sign-in was saved without switching (another lane runs).
    private var signInSaveOnly = false

    /// The last step of a sign-in: the human wait is over and the new login
    /// is only in memory. Under the live barrier (the agent idle, up to
    /// `signInCommitWait` for a turn to finish), re-check that the action is
    /// still current and that no working active login would be replaced,
    /// write the credential, and switch Briglia to it. Nothing is written
    /// when the barrier isn't reached, so the running agent keeps a
    /// coherent login either way.
    private func commitSignIn(_ write: SubscriptionLogin.Commit, attempt: UUID, browser: Bool,
                              checkpoint: @escaping @Sendable () throws -> Void) async throws -> String {
        if loginAttempt == attempt { login = Login(kind: browser ? "browser" : "code", state: "finishing") }
        var generation = ""
        var selection: (Bool, String?) = (false, nil)
        let entered = try await env.barrier(Self.signInCommitWait) {
            try checkpoint()
            if await self.env.loginBlock() == .activeLogin { throw MenuSignInRefused.activeLogin }
            // The store waits for its cross-process lock before writing;
            // the ticket is checked again under that lock, so a newer action
            // taken meanwhile leaves the saved credential untouched.
            // Whether to switch is decided from the settings as saved NOW,
            // read under the barrier: a lane chosen elsewhere (Telegram
            // /provider, another menu page) while the human part ran is
            // newer than this page's snapshot and must stay in use.
            let current = await self.env.snapshot()
            let wasInUse = current.activeProfile == ProviderProfiles.Profile.chatgpt.rawValue
            let fresh = current.noLaneActive
            // The publication is a settings commit (plan B.5): the running
            // Briglia (or this process, offline) re-checks the login and the
            // active-login guard at its decision point. Staged while busy
            // when it changes the route (ChatGPT in use): it applies at idle.
            switch try await self.env.publishLogin(write, checkpoint) {
            case .applied(let published): generation = published
            case .pending(let message):
                await self.reload()
                self.signInSaveOnly = true
                selection = (true, message ?? self.pendingNote)
                return
            }
            await self.reload()
            // Adding ChatGPT while another lane runs only saves the sign-in;
            // the selector switches. A fresh setup, or signing in again to
            // the lane in use, switches to it as before.
            if wasInUse || fresh {
                selection = try await self.selectChatGPT(checkpoint)
            } else {
                self.signInSaveOnly = true
                selection = (true, nil)
            }
        }
        guard entered else { throw MenuSignInRefused.busy }
        signInSelection = selection
        return generation
    }

    /// After a successful login, or "use ChatGPT": save + activate the
    /// profile (keeping a previously chosen model), then one real request to
    /// prove it answers.
    private func selectAndProbe(basis: MenuAIState, _ checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        var selection: (Bool, String?) = (false, nil)
        let scope = Self.requestScope
        let entered = try await env.barrier(0) {
            guard Self.aiState(await self.env.snapshot()) == basis else { selection = (false, nil); return }
            try scope?.checkBasis()
            selection = try await self.selectChatGPT(checkpoint)
            if selection == (false, nil) { selection = (false, self.applyError(MenuHost.busyAnswer)) }
        }
        guard entered else { return (false, applyError(MenuHost.busyAnswer)) }
        if selection == (false, nil) { await reload(); return (false, staleMessage) }
        guard selection.0 else { return selection }
        return try await probeChatGPT(checkpoint)
    }

    /// Saves and activates the ChatGPT profile from the current snapshot.
    private func selectChatGPT(_ checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let model = currentModel ?? ProviderProfiles.configuredModel(.chatgpt) ?? ResponsesAdapter.subscriptionDefaultModel
        let effort = compatibleEffort(currentEffort ?? ProviderProfiles.configuredEffort(.chatgpt) ?? "high", model: model)
        try checkpoint()
        let selected = await env.subscription(["action": "select", "model": model, "effort": effort], checkpoint)
        try checkpoint()
        await reload()
        guard selected["ok"] as? Bool == true else {
            return (false, L("Signed in, but Briglia couldn\u{2019}t switch to ChatGPT: ", "Accesso fatto, ma Briglia non è riuscito a passare a ChatGPT: ") + applyError(selected))
        }
        return (true, nil)
    }

    /// One real request with the selected model (a read: no barrier).
    private func probeChatGPT(_ checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let model = currentModel ?? ProviderProfiles.configuredModel(.chatgpt) ?? ResponsesAdapter.subscriptionDefaultModel
        let effort = compatibleEffort(currentEffort ?? ProviderProfiles.configuredEffort(.chatgpt) ?? "high", model: model)
        let probe = await env.subscription(["action": "probe", "model": model, "effort": effort], checkpoint)
        try checkpoint()
        guard probe["ok"] as? Bool == true else {
            return (false, L("Signed in, but ChatGPT didn\u{2019}t answer with \(Self.modelLabel(model)): \(applyError(probe)). Your plan may not include this model \u{2014} pick another one below.", "Accesso fatto, ma ChatGPT non ha risposto con \(Self.modelLabel(model)): \(applyError(probe)). Il tuo piano potrebbe non includere questo modello: scegline un altro qui sotto."))
        }
        plannedLane = nil
        return (true, L("Signed in! Briglia now thinks with \(Self.modelLabel(model)).", "Accesso fatto! Ora Briglia ragiona con \(Self.modelLabel(model))."))
    }

    // MARK: Stale settings

    /// The saved AI settings a write depends on: which provider runs, and
    /// each profile's model, thinking level and image mode.
    static func aiState(_ s: MenuSnapshot) -> MenuAIState {
        var chatgpt = "signed_out"
        switch s.chatgpt {
        case .signedIn(let active, let model, let effort, _): chatgpt = "signed_in|\(active)|\(model)|\(effort)"
        case .loginRequired: chatgpt = "login_required"
        case .signedOut: break
        }
        var providers: [String: String] = [:]
        for (id, p) in s.providers {
            providers[id] = "\(p.configured)|\(p.model)|\(p.effort)|\(p.textOnly)|\(p.endpoint)"
        }
        // Every named server, so an edit elsewhere (a /model or /effort on
        // the running server, a server added or removed) refuses a stale save.
        for server in s.servers {
            providers["server:" + server.id] = "\(server.name)|\(server.endpoint)|\(server.model)|\(server.effort)|\(server.textOnly)|\(server.keyMasked ?? "")|\(server.responses)"
        }
        if s.serversDamaged { providers["servers"] = "damaged" }
        // Any per-model host write elsewhere (/orprovider, another page, the
        // upgrade pass) bumps the map revision, so a stale save is refused;
        // absent / corrupt states and the legacy pin are part of it too.
        let orBasis = s.openRouterBasis
        providers["openrouter_map"] = orBasis.mapTag + "|" + (orBasis.legacyRaw ?? "")
        let active = s.activeProfile.map { raw in s.activeServer.map { raw + "#" + $0 } ?? raw }
        return MenuAIState(active: active, chatgpt: chatgpt, providers: providers, openAIKey: s.openAIMasked != nil)
    }

    /// Runs an AI-settings write only while the saved settings are still the
    /// ones the action was chosen against (`basis`), compared inside the
    /// running agent's settings barrier (Telegram commands are refused
    /// there) and after any probe the action awaited. nil = they changed
    /// (a /model, /provider or /effort from Telegram, the settings page…):
    /// nothing is written and the page is refreshed.
    private func guardedAIWrite(_ basis: MenuAIState, _ write: @escaping () async -> [String: Any]) async throws -> [String: Any]? {
        var result = MenuHost.busyAnswer
        var stale = false
        let scope = Self.requestScope
        let entered = try await env.barrier(0) {
            guard Self.aiState(await self.env.snapshot()) == basis else { stale = true; return }
            try scope?.checkBasis()
            result = await write()
        }
        guard entered else { return MenuHost.busyAnswer }
        if stale { await reload(); return nil }
        return result
    }

    var staleMessage: String {
        L("Your settings were changed elsewhere (for example from Telegram) while this page was open, so nothing was saved. The page now shows the current settings \u{2014} check them and try again.",
          "Le impostazioni sono state cambiate altrove (per esempio da Telegram) mentre questa pagina era aperta, quindi non ho salvato nulla. Ora la pagina mostra quelle attuali: controllale e riprova.")
    }

    func loginBlockMessage(_ block: MenuLoginBlock) -> String {
        switch block {
        case .activeLogin:
            return L("Briglia is using this ChatGPT login right now. To sign in with another account, sign out first.",
                     "Briglia sta usando questo accesso ChatGPT. Per entrare con un altro account, prima esci.")
        case .telegramLogin:
            return L("A ChatGPT sign-in started from Telegram is still waiting. Finish it there, or send /subscription cancel, then try again.",
                     "C\u{2019}è ancora un accesso a ChatGPT avviato da Telegram in attesa. Completalo lì, oppure invia /subscription cancel, poi riprova.")
        }
    }

    func signInRefusedMessage(_ refused: MenuSignInRefused) -> String {
        switch refused {
        case .activeLogin: return loginBlockMessage(.activeLogin)
        case .busy:
            return L("Briglia stayed busy answering, so the new sign-in wasn\u{2019}t saved. Sign in again when it has answered.",
                     "Briglia è rimasto occupato a rispondere, quindi il nuovo accesso non è stato salvato. Accedi di nuovo quando ha risposto.")
        }
    }

    // MARK: OpenCode Go, OpenRouter, local

    private var modelKeyWarning: String {
        L("That looks like a key, not a model name.", "Sembra una chiave, non il nome di un modello.")
    }

    static func unavailableModelMessage(_ model: String, lang: String, terminal: Bool) -> String {
        if lang == "it" {
            return "La tua chiave funziona, ma \(model) non è più disponibile. "
                + (terminal ? "Esegui `briglia setup` per scegliere un altro modello." : "Scegli un altro modello.")
        }
        return "Your key works, but \(model) isn't available any more. "
            + (terminal ? "Run `briglia setup` to choose another model." : "Choose another model.")
    }

    /// A new OpenCode Go or OpenRouter key: checked against the service,
    /// then saved with the lane's current (or default) model and switched
    /// to. The key never goes back to the page.
    private func saveProviderKey(profile: String, key: String, model requested: String, basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard let lane = MenuLane(rawValue: profile), lane == .opencode || lane == .openrouter else { return (false, L("Unknown provider.", "Fornitore sconosciuto.")) }
        guard Self.validKeyFormat(key) else { return (false, L("Paste your key first.", "Incolla prima la chiave.")) }
        let stored = stored(lane)
        // Replacing a key (including a resumed quick setup) keeps the
        // effective model. A model change has its own provider_model action.
        let savedOR = lane == .openrouter ? OpenRouterPinMap.effectiveORModel(snapshot.orStore) : nil
        let model: String
        if let saved = savedOR {
            model = saved
        } else if !requested.isEmpty {
            model = requested
        } else if !stored.model.isEmpty {
            model = stored.model
        } else {
            model = lane == .opencode ? OpenCodeGo.defaultModel : Self.openRouterDefaultModel
        }
        if lane == .openrouter, CredentialCatalog.unsafeModelInput(model, store: env.modelInputStore(), apiKey: key) {
            return (false, modelKeyWarning)
        }
        var unavailable = false
        if lane == .openrouter {
            let restoring = savedOR != nil && snapshot.orStore[KeychainHelper.openRouterApiKeyKey] == nil
            switch try await OpenRouterKeyRecovery.verify(model: model, key: key, restoring: restoring,
                                                          probe: env.probe, checkpoint: checkpoint) {
            case .verified: break
            case .unavailable: unavailable = true
            case .failed(let failure):
                // A service error cannot be fixed by asking for the same key again.
                Self.requestPending?.retryLater = restoring && failure.decision != .keyRejected
                return (false, failure.message(lang: lang))
            }
        } else {
            let probe = await env.probe(["kind": "opencode", "api_key": key])
            try checkpoint()
            guard probe["ok"] as? Bool == true else {
                return (false, keyError(service: lane.title(lang), Self.probeReason(probe)))
            }
        }
        // OpenRouter: the host pin is decided by setup-api's one model/pin
        // rule (OpenRouterProviderPin.reconcile) inside the same locked
        // write as the profile. A NEW setup on the default model asks for
        // the default host (Fireworks). The host list is read here, before
        // the settings barrier, and handed over.
        var extra: [String: Any] = [:]
        if lane == .openrouter {
            extra = try await openRouterPinFields(model: model, apiKey: key, checkpoint: checkpoint)
        }
        // A missing key hides the profile's display model, but its vision
        // setting still belongs to the saved OpenRouter model.
        let keepVision = savedOR != nil || (stored.configured && model == stored.model)
        let result = try await saveProvider(lane, apiKey: key, model: model, baseURL: nil,
                                            textOnly: keepVision ? stored.textOnly : nil,
                                            effort: stored.effort.isEmpty ? nil : stored.effort,
                                            activate: activatesOnSave(lane, isActive: activeLane == lane), extra: extra, basis: basis, checkpoint: checkpoint)
        if result.0, unavailable { Self.requestPending?.unavailableModel = model }
        return result
    }

    /// The provider-section fields for an OpenRouter save: whether to ask
    /// for the new-setup default host, and the host list (or "skip" when the
    /// page's snapshot says none is needed — setup-api then never fetches
    /// inside the barrier; a state changed meanwhile is decided
    /// conservatively under the lock).
    private func openRouterPinFields(model: String, apiKey: String,
                                     checkpoint: @escaping @Sendable () throws -> Void) async throws -> [String: Any] {
        var fields: [String: Any] = ["preset_host_pin": true, "expected_basis": orSaveBasis()]
        if OpenRouterProviderPin.listingNeeded(store: snapshot.orStore, newModel: model, presetHostPin: true) {
            // Cancellation propagates: the action aborts before any write.
            let listing = try await OpenRouterProviderPin.hostListing(model: model, apiKey: apiKey, fetch: { m, k in
                try await self.env.openRouterHosts(m, k).get()
            })
            try checkpoint()
            fields["host_listing"] = listing.json
        } else {
            fields["host_listing"] = ["skip": true]
        }
        return fields
    }

    /// The basis an OpenRouter PROFILE save carries (§13.4): the routing
    /// basis plus the page's full applicable settings (effort, both vision
    /// slots), all compared inside setup-api's locked write, so an edit made
    /// elsewhere after the barrier is refused, never overwritten.
    private func orSaveBasis() -> [String: Any] {
        SetupAPICore.basisJSON(snapshot.openRouterBasis, settings: OpenRouterPinMap.broken(30) ? nil : snapshot.openRouterSettings)
    }

    /// The current OpenRouter model's host state for the page.
    func currentORHost() -> [String: Any] {
        guard let model = OpenRouterPinMap.effectiveORModel(snapshot.orStore) else { return [:] }
        let status = OpenRouterPresets.hostStatus(model: model, store: snapshot.orStore)
        let preset = OpenRouterPresets.preset(forModel: model)
        return ["model": model, "host_state": status.state.rawValue, "hosts": status.hosts.map(OpenRouterPresets.hostName),
                "preset_host": preset?.autoHostName ?? NSNull(), "label": preset?.label ?? model]
    }

    /// The sentence added to a save confirmation for what happened to the
    /// OpenRouter host pin (setup-api `openrouter_host_pin`), "" for nothing.
    func hostPinNote(_ reply: [String: Any]?) -> String {
        guard let reply, let result = reply["result"] as? String else { return "" }
        let host = (reply["host_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? OpenRouterProviderPin.setupDefaultHostName
        let pins = (reply["pins"] as? [String] ?? []).joined(separator: ", ")
        let reason = reply["reason"] as? String ?? ""
        switch result {
        case "pinned_default", "pinned_preset":
            return L(" It runs on \(host) (host pinned automatically; change it below or with /orprovider on Telegram).",
                     " Gira su \(host) (host fissato in automatico; lo cambi qui sotto o con /orprovider su Telegram).")
        case "default_skipped", "preset_skipped":
            return L(" \(host) couldn\u{2019}t be selected (\(reason)), so no host is pinned and OpenRouter chooses the host. \u{201C}Briglia\u{2019}s host\u{201D} below retries.",
                     " Non è stato possibile scegliere \(host) (\(reason)), quindi nessun host è fissato e l\u{2019}host lo sceglie OpenRouter. \u{201C}Host di Briglia\u{201D} qui sotto riprova.")
        case "released":
            return L(" The host pin (\(pins)) was released: that host doesn\u{2019}t serve this model, so OpenRouter now chooses the host.",
                     " L\u{2019}host fissato (\(pins)) è stato tolto: quell\u{2019}host non offre questo modello, quindi ora l\u{2019}host lo sceglie OpenRouter.")
        case "kept_unverified":
            return L(" Couldn\u{2019}t check that your pinned host (\(pins)) serves this model (\(reason)); if replies fail, choose \u{201C}Let OpenRouter choose\u{201D} below.",
                     " Non ho potuto verificare che l\u{2019}host fissato (\(pins)) offra questo modello (\(reason)); se le risposte falliscono, scegli \u{201C}Lascia scegliere a OpenRouter\u{201D} qui sotto.")
        case "hosts_unreadable":
            return L(" Saved OpenRouter hosts are unreadable, so routing is automatic until you choose a host again.",
                     " Gli host salvati di OpenRouter non sono leggibili, quindi l\u{2019}instradamento è automatico finché non scegli di nuovo un host.")
        default:
            return ""
        }
    }

    /// The per-model host toggle (D5): "Briglia's host" (= /orprovider
    /// default) or "Let OpenRouter choose" (= /orprovider off) for the
    /// OpenRouter model in use, one guarded write with the page's basis.
    private func setProviderHost(_ body: [String: Any], basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let model = str(body, "model"), choice = str(body, "choice")
        guard let current = OpenRouterPinMap.effectiveORModel(snapshot.orStore), current == model else {
            return (false, staleMessage)
        }
        if choice == "pin" { return try await pinNamedHost(model: model, host: str(body, "host"), basis: basis, checkpoint: checkpoint) }
        guard choice == "default" || choice == "automatic" else { return (false, L("Unknown choice.", "Scelta sconosciuta.")) }
        let preset = OpenRouterPresets.preset(forModel: model)
        if choice == "default", preset?.autoHost == nil { return (false, L("Unknown choice.", "Scelta sconosciuta.")) }
        var section: [String: Any] = ["model": model, "choice": choice == "default" ? "reset_default" : "automatic",
                                      "expected_basis": SetupAPICore.basisJSON(snapshot.openRouterBasis)]
        if choice == "default" {
            guard let key = env.providerKey(.openrouter) else { return (false, L("Paste your OpenRouter key first.", "Incolla prima la chiave OpenRouter.")) }
            let listing = try await OpenRouterProviderPin.hostListing(model: model, apiKey: key, fetch: { m, k in
                try await self.env.openRouterHosts(m, k).get()
            })
            try checkpoint()
            section["host_listing"] = listing.json
        }
        let apply = env.apply
        guard let result = try await guardedAIWrite(basis, { await apply(["openrouter_pin": section], checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else {
            if (result["error"] as? [String: Any])?["code"] as? String == "stale" { return (false, staleMessage) }
            return (false, applyError(result))
        }
        // Render the COMMITTED outcome, never the request.
        let status = OpenRouterPresets.hostStatus(model: model, store: snapshot.orStore)
        let names = status.hosts.map(OpenRouterPresets.hostName).joined(separator: ", ")
        switch status.state {
        case .autoPinned:
            return (true, L("\(preset?.label ?? model) now runs on \(names) (Briglia\u{2019}s host).", "\(preset?.label ?? model) ora gira su \(names) (host di Briglia)."))
        case .userAutomatic:
            return (true, L("OpenRouter now chooses the host for \(preset?.label ?? model).", "Ora l\u{2019}host di \(preset?.label ?? model) lo sceglie OpenRouter."))
        default:
            let host = preset?.autoHostName ?? ""
            return (true, L("\(host) couldn\u{2019}t be pinned right now (OpenRouter didn\u{2019}t confirm it), so OpenRouter chooses the host. Try again later.",
                            "Non è stato possibile fissare \(host) adesso (OpenRouter non l\u{2019}ha confermato), quindi l\u{2019}host lo sceglie OpenRouter. Riprova più tardi."))
        }
    }

    /// (Host picker plan §10.3) The page's company list for the OpenRouter
    /// model in use: read-only, from a fresh listing; a pick is the named
    /// host branch below (checked again against a fresh listing).
    private func listHostCompanies(model: String, generation g: Int) async -> (Bool, String?) {
        guard let current = OpenRouterPinMap.effectiveORModel(snapshot.orStore), current == model else { return (false, staleMessage) }
        guard let key = env.providerKey(.openrouter) else { return (false, L("Paste your OpenRouter key first.", "Incolla prima la chiave OpenRouter.")) }
        let ticket = validity.ticket(generation: g, slot: "ai", claim: false)
        hostCompanies = HostCompanies(model: model, state: "checking")
        let result = await env.openRouterHostsUncached(model, key)
        guard validity.isValid(ticket), hostCompanies?.model == model else { return (true, nil) }
        switch result {
        case .success(let endpoints):
            let pinned = OpenRouterProviderPin.pinnedSlugs(for: model, store: snapshot.orStore)
            let made = OpenRouterHostRows.rows(endpoints, pinned: pinned, presetSlug: OpenRouterPresets.preset(forModel: model)?.autoHost)
            hostCompanies = HostCompanies(model: model, state: "ok", rows: made.rows, total: made.total)
            return (true, nil)
        case .failure:
            hostCompanies = HostCompanies(model: model, state: "error")
            return (false, L("Couldn\u{2019}t get the list from OpenRouter. Try again.", "Non è stato possibile avere l\u{2019}elenco da OpenRouter. Riprova."))
        }
    }

    /// (Host picker plan §2.2, §8.6) One named company for the OpenRouter
    /// model in use, from the phone's listing or the page's company list:
    /// checked against a FRESH listing (never a cached one) and saved only
    /// when OpenRouter shows that company serving the model (no "save
    /// anyway", unlike `/orprovider <slug>`), through the same guarded
    /// `openrouter_pin` write as the other host choices. Each refusal
    /// carries its code for the phone; every line is a fixed sentence.
    private func pinNamedHost(model: String, host: String, basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let scope = Self.requestScope
        guard OpenRouterHostRows.isOfferable(host) else { return (false, L("Unknown choice.", "Scelta sconosciuta.")) }
        guard let key = env.providerKey(.openrouter) else { return (false, L("Paste your OpenRouter key first.", "Incolla prima la chiave OpenRouter.")) }
        let fetched = await env.openRouterHostsUncached(model, key)
        if Task.isCancelled { throw CancellationError() }
        try checkpoint()
        let endpoints: [OpenRouterProviderPin.Endpoint]
        switch fetched {
        case .success(let list): endpoints = list
        case .failure(let error):
            if OpenRouterProviderPin.isCancellation(error) { throw CancellationError() }
            scope?.refuse("listing_failed")
            return (false, L("Couldn\u{2019}t check with OpenRouter, so nothing was changed. Try again.",
                             "Non è stato possibile verificare con OpenRouter, quindi non è cambiato nulla. Riprova."))
        }
        let served: OpenRouterProviderPin.Endpoint
        switch OpenRouterProviderPin.validate(pin: host, endpoints: endpoints) {
        case .served(let hits): served = hits[0]
        case .uncertain:
            scope?.refuse("host_unverified")
            return (false, L("OpenRouter can\u{2019}t confirm that company for this model, so nothing was changed.",
                             "OpenRouter non conferma quell\u{2019}azienda per questo modello, quindi non è cambiato nulla."))
        case .notServed:
            scope?.refuse("host_not_served")
            return (false, L("That company doesn\u{2019}t run this model any more, so nothing was changed.",
                             "Quell\u{2019}azienda non fa più girare questo modello, quindi non è cambiato nulla."))
        }
        let section: [String: Any] = ["model": model, "choice": "pin", "hosts": [host],
                                      "expected_basis": SetupAPICore.basisJSON(snapshot.openRouterBasis)]
        let apply = env.apply
        guard let result = try await guardedAIWrite(basis, { await apply(["openrouter_pin": section], checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else {
            let error = result["error"] as? [String: Any]
            if error?["code"] as? String == "stale" { return (false, staleMessage) }
            if error?["detail"] as? String == "hosts_full" {
                scope?.refuse("hosts_full")
                return (false, L("Your computer remembers a choice for too many models. Forget one on the computer (/orprovider forget), then try again.",
                                 "Il computer ricorda una scelta per troppi modelli. Fanne dimenticare una sul computer (/orprovider forget), poi riprova."))
            }
            return (false, applyError(result))
        }
        // Render the COMMITTED outcome, never the request.
        let label = OpenRouterPresets.preset(forModel: model)?.label ?? model
        let name = OpenRouterHostRows.bounded(served.providerName.isEmpty ? host : served.providerName)
        let status = OpenRouterPresets.hostStatus(model: model, store: snapshot.orStore)
        var line: String
        if status.state == .userHost, status.hosts == [host] {
            line = L("\(label) now runs on \(name) (your choice).", "\(label) ora gira su \(name) (scelto da te).")
        } else {
            // Saved as waiting (the pending note replaces this line), or
            // something else changed it right after.
            line = L("\(name) was chosen for \(label).", "\(name) è stato scelto per \(label).")
        }
        if result["openrouter_pin_recovered"] as? Bool == true {
            line += L(" Saved hosts were unreadable; they were backed up and replaced.", " Gli host salvati non erano leggibili: ne è stata fatta una copia e sono stati sostituiti.")
        }
        return (true, line)
    }

    /// A different model (OpenCode Go catalog, an OpenRouter id, or a local
    /// server's model with its address): one real request with the saved key
    /// first, so a model the account can't use is refused before it's saved.
    private func changeProviderModel(_ body: [String: Any], basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard let lane = MenuLane(rawValue: str(body, "profile")), lane != .chatgpt else { return (false, L("Unknown provider.", "Fornitore sconosciuto.")) }
        let model = str(body, "model")
        guard !model.isEmpty else {
            return (false, L("Type the model name first.", "Scrivi prima il nome del modello."))
        }
        let savedKey = env.providerKey(lane.profile)
        guard !CredentialCatalog.unsafeModelInput(model, store: env.modelInputStore(), apiKey: savedKey) else {
            return (false, modelKeyWarning)
        }
        if let raw = body["text_only"], !(raw is Bool) || !BashTools.isJSONBoolean(raw) { return (false, L("Unknown option.", "Opzione sconosciuta.")) }
        let textOnly = body["text_only"] as? Bool
        let stored = stored(lane)
        let probe: [String: Any]
        var orKey: String?
        switch lane {
        case .opencode:
            guard OpenCodeGo.choices.contains(where: { $0.id == model }) else { return (false, L("Unknown model.", "Modello sconosciuto.")) }
            guard let key = savedKey else { return (false, L("Paste your OpenCode key first.", "Incolla prima la chiave OpenCode.")) }
            probe = await env.probe(["kind": OpenCodeGo.usesResponses(model) ? "responses" : "custom", "base_url": OpenCodeGo.baseURL, "api_key": key, "model": model])
        case .openrouter:
            guard let key = savedKey else { return (false, L("Paste your OpenRouter key first.", "Incolla prima la chiave OpenRouter.")) }
            probe = await env.probe(["kind": "openrouter", "api_key": key, "model": model])
            orKey = key
        case .local:
            // Named servers are saved with server_save (name, address, key, model).
            return (false, L("Unknown provider.", "Fornitore sconosciuto."))
        case .chatgpt:
            return (false, nil)
        }
        try checkpoint()
        guard probe["ok"] as? Bool == true else {
            let reason = Self.probeReason(probe)
            return (false, L("\(lane.title(lang)) didn\u{2019}t answer with \(model): \(reason).", "\(lane.title(lang)) non ha risposto con \(model): \(reason)."))
        }
        // OpenCode takes the vision state from its catalog; the others keep
        // theirs unless the page says otherwise (a new id defaults to vision).
        let vision: Bool? = lane == .opencode ? nil
            : (lane == .openrouter && OpenRouterPresets.isCatalogModel(model)) ? false  // presets all accept images
            : (textOnly ?? (model == stored.model ? stored.textOnly : false))
        // A stored host pin is model-scoped and HARD (provider.only, no
        // fallbacks): setup-api re-checks it against the new model's host
        // list (read here) and keeps, releases or keeps-with-warning it in
        // the same write as the model.
        var extra: [String: Any] = [:]
        if let orKey {
            extra = try await openRouterPinFields(model: model, apiKey: orKey, checkpoint: checkpoint)
        }
        // (Phone route changes, stage S8: an OpenCode effort repaired by the
        // Telegram command's rule, when it is one the new model takes. The
        // page never sends `effort` here.)
        var effort: String? = stored.effort.isEmpty ? nil : stored.effort
        if lane == .opencode, let wanted = body["effort"] as? String, OpenCodeGo.compatibleEffort(wanted, for: model) == wanted {
            effort = wanted
        }
        return try await saveProvider(lane, profile: lane.profile, apiKey: nil, model: model, baseURL: nil, textOnly: vision,
                                      effort: effort,
                                      activate: activatesOnSave(lane, isActive: activeLane == lane), extra: extra, basis: basis, checkpoint: checkpoint)
    }

    /// Saves one provider profile through setup-api and makes it the one
    /// Briglia uses. Web research then runs on the OpenAI key (the owner's
    /// rule for every lane but ChatGPT), so the stored research backend is
    /// set to OpenAI whenever that key is there.
    private func saveProvider(_ lane: MenuLane, profile: ProviderProfiles.Profile? = nil, apiKey: String?, model: String, baseURL: String?, textOnly: Bool?, effort: String?,
                              activate: Bool = true, extra: [String: Any] = [:], basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let profile = profile ?? lane.profile
        // Switching TO a lane that needs the OpenAI key needs it saved; the
        // lane already in use (an older install without the key) can still
        // change its model or level.
        if activate, activeLane != lane, let blocked = activationBlocked(lane) { return (false, blocked) }
        var section: [String: Any] = ["profile": profile.rawValue, "model": model, "activate": activate]
        if let apiKey { section["api_key"] = apiKey }
        if let baseURL { section["base_url"] = baseURL }
        if let textOnly { section["text_only"] = textOnly }
        if profile != .local { section["effort"] = effort ?? "high" }
        section.merge(extra) { _, new in new }
        // Every OpenRouter save hands setup-api a host list or an explicit
        // skip (same model: nothing to check), so setup-api never fetches
        // inside the settings barrier (Codex round 2, answer 1).
        if profile == .openrouter, section["host_listing"] == nil { section["host_listing"] = ["skip": true] }
        if profile == .openrouter, section["expected_basis"] == nil { section["expected_basis"] = orSaveBasis() }
        var payload: [String: Any] = ["provider": section]
        if snapshot.openAIMasked != nil { payload["web_search_backend"] = WebSearchBackend.openai.rawValue }
        try checkpoint()
        let apply = env.apply
        guard let result = try await guardedAIWrite(basis, { await apply(payload, checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        let pinNote = hostPinNote(result["openrouter_host_pin"] as? [String: Any])
        guard activate else { return (true, savedNotInUse(lane) + pinNote) }
        plannedLane = nil
        let label = Self.modelLabel(lane, model)
        return (true, L("Briglia now thinks with \(label) on \(lane.title(lang)).", "Ora Briglia ragiona con \(label) su \(lane.title(lang)).") + pinNote)
    }

    /// Switch to a saved built-in lane (the selector, the old Use button).
    private func useLane(_ raw: String, basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        if raw == ProviderProfiles.Profile.openai.rawValue { return try await useOpenAIProfile(basis: basis, checkpoint: checkpoint) }
        guard let chosen = MenuLane(rawValue: raw), chosen != .local else { return (false, L("Unknown provider.", "Fornitore sconosciuto.")) }
        if chosen == .chatgpt {
            guard case .signedIn = snapshot.chatgpt else { return (false, L("Sign in to ChatGPT first.", "Prima accedi a ChatGPT.")) }
            return try await selectAndProbe(basis: basis, checkpoint)
        }
        if let blocked = activationBlocked(chosen) { return (false, blocked) }
        let p = stored(chosen)
        guard p.configured else {
            return (false, L("Set up \(chosen.title(lang)) first.", "Prima configura \(chosen.title(lang))."))
        }
        return try await saveProvider(chosen, profile: chosen.profile, apiKey: nil, model: p.model, baseURL: nil, textOnly: p.textOnly,
                                      effort: p.effort.isEmpty ? nil : p.effort, basis: basis, checkpoint: checkpoint)
    }

    /// Switch to a saved named server.
    private func useServer(_ id: String, basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard let target = server(id) else { return (false, L("That server was removed. The page now shows your current AI providers.", "Quel server è stato rimosso. Ora la pagina mostra le tue AI attuali.")) }
        if activeServer?.id == id { return (true, nil) }
        if let blocked = activationBlocked(.local) { return (false, blocked) }
        try checkpoint()
        let apply = env.apply
        var payload: [String: Any] = ["server": ["action": "use", "id": id]]
        if snapshot.openAIMasked != nil { payload["web_search_backend"] = WebSearchBackend.openai.rawValue }
        guard let result = try await guardedAIWrite(basis, { await apply(payload, checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        plannedLane = nil
        return (true, L("Briglia now thinks with \(target.model) on \(target.name).", "Ora Briglia ragiona con \(target.model) su \(target.name)."))
    }

    /// The saved lane a fresh setup is waiting to run once the OpenAI key is
    /// in: the lane being set up, else OpenCode Go, else the first server.
    private func pendingLaneNeedingKey() -> (lane: MenuLane, server: String?)? {
        if plannedLane == .opencode, stored(.opencode).configured { return (.opencode, nil) }
        if plannedLane == .local, let s = snapshot.servers.first { return (.local, s.id) }
        if stored(.opencode).configured { return (.opencode, nil) }
        if let s = snapshot.servers.first { return (.local, s.id) }
        return nil
    }

    private func activatePending(_ pending: (lane: MenuLane, server: String?), checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let basis = Self.aiState(snapshot)
        if let id = pending.server { return try await useServer(id, basis: basis, checkpoint: checkpoint) }
        let p = stored(.opencode)
        return try await saveProvider(.opencode, profile: .opencode, apiKey: nil, model: p.model, baseURL: nil, textOnly: p.textOnly,
                                      effort: p.effort.isEmpty ? nil : p.effort, basis: basis, checkpoint: checkpoint)
    }

    // MARK: Named servers

    /// Add a server, or edit one (`id`): name, address, API key, model,
    /// vision. The key comes from the page's "Find models" listing for this
    /// address (it stays on the server side), or — editing, same address,
    /// nothing typed — is the saved one; it never reaches the page. A new or
    /// changed address/model/key gets one real request first. Adding makes
    /// the new server the one Briglia uses; editing the running server
    /// applies at once; editing another one changes only its record.
    private func saveServer(_ body: [String: Any], basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard !snapshot.serversDamaged else { return (false, L(ProviderServers.Failure.damaged.message, "L\u{2019}elenco dei server salvati non si legge (provider_servers in secrets.json è danneggiato). Correggilo o rimuovilo, poi riprova.")) }
        let id = str(body, "id")
        let existing = id.isEmpty ? nil : server(id)
        if !id.isEmpty && existing == nil { return (false, L("That server was removed. The page now shows your current AI providers.", "Quel server è stato rimosso. Ora la pagina mostra le tue AI attuali.")) }
        if existing == nil && snapshot.servers.count >= ProviderServers.maxServers {
            return (false, L("You can save up to \(ProviderServers.maxServers) servers. Remove one first.", "Puoi salvare al massimo \(ProviderServers.maxServers) server. Rimuovine prima uno."))
        }
        let name = str(body, "name")
        let records = snapshot.servers.map { ProviderServers.Server(id: $0.id, name: $0.name, baseURL: $0.endpoint, apiKey: nil, model: $0.model, effort: nil, textOnly: $0.textOnly, wireProtocol: nil, nativeToolMedia: nil) }
        if let why = ProviderServers.nameProblem(name, in: records, excluding: existing?.id) { return (false, nameMessage(why, name)) }
        guard let base = MenuEnvironment.localBase(str(body, "base_url")) else {
            return (false, L("That address doesn\u{2019}t look right. It looks like http://localhost:1234/v1.", "Questo indirizzo non sembra giusto. Somiglia a http://localhost:1234/v1."))
        }
        let model = str(body, "model")
        guard !model.isEmpty, model.count <= 300, !model.contains(where: { $0.isWhitespace }) else {
            return (false, L("Find the server\u{2019}s models and pick one first.", "Prima trova i modelli del server e scegline uno."))
        }
        if let raw = body["text_only"], !(raw is Bool) || !BashTools.isJSONBoolean(raw) { return (false, L("Unknown option.", "Opzione sconosciuta.")) }
        let textOnly = body["text_only"] as? Bool ?? existing?.textOnly ?? false
        // The key: this address's listing (for this form), else the saved
        // one when the address is unchanged, else none.
        let listing = localListing.flatMap { $0.base == base && $0.state == "ok" && $0.serverId == existing?.id ? $0 : nil }
        let keyForSave: String?          // nil = keep the saved key
        let effectiveKey: String?
        if let listing {
            keyForSave = listing.apiKey ?? ""
            effectiveKey = listing.apiKey
        } else if let existing, existing.endpoint == base {
            keyForSave = nil
            // The saved key only ever goes to the address it was saved with:
            // address and key are read together from the stored record, and
            // a record moved or removed elsewhere since the page loaded
            // sends nothing.
            guard case .key(let saved) = env.serverCredential(existing.id, base) else { return await serverMoved() }
            effectiveKey = saved
        } else if existing == nil {
            return (false, L("Press Find models first, then pick a model.", "Premi prima Trova i modelli, poi scegli un modello."))
        } else {
            keyForSave = ""
            effectiveKey = nil
        }
        if effectiveKey != nil, !MenuEnvironment.keySafe(base) {
            return (false, L("To send an API key, the address must start with https:// (plain http only works for this computer or your home network).",
                             "Per inviare una chiave API l\u{2019}indirizzo deve iniziare con https:// (http semplice funziona solo per questo computer o la rete di casa)."))
        }
        // The protocol saved is exactly the one checked: a keyed server
        // keeps its saved protocol (Responses or Chat Completions); on a new
        // address a Responses server is tried with Responses first and, if
        // that host doesn't answer it, with Chat Completions — and whichever
        // answered is written explicitly with the record.
        var verifiedProtocol: ProviderWireProtocol?
        // A fresh listing may carry a new key: check again then too.
        if existing == nil || existing?.endpoint != base || existing?.model != model || listing != nil {
            let savedResponses = effectiveKey != nil && existing?.responses == true
            let attempts: [ProviderWireProtocol?] = effectiveKey == nil ? [nil]
                : savedResponses ? (existing?.endpoint == base ? [.responses] : [.responses, .chatCompletions])
                : [.chatCompletions]
            var probe: [String: Any] = [:]
            for attempt in attempts {
                probe = await env.probe(attempt.map { ["kind": $0 == .responses ? "responses" : "custom", "base_url": base, "api_key": effectiveKey!, "model": model] }
                    ?? ["kind": "local", "base_url": base, "model": model])
                try checkpoint()
                if probe["ok"] as? Bool == true { verifiedProtocol = attempt; break }
            }
            guard probe["ok"] as? Bool == true else {
                let reason = Self.probeReason(probe)
                return (false, L("The server at \(base) didn\u{2019}t answer with \(model): \(reason). Check that the model is loaded, then try again.",
                                 "Il server \(base) non ha risposto con \(model): \(reason). Controlla che il modello sia caricato, poi riprova."))
            }
        }
        let activateNew = existing == nil && activatesOnSave(.local, isActive: false)
        var section: [String: Any] = ["action": "save", "name": name, "base_url": base, "model": model, "text_only": textOnly,
                                      "activate": activateNew]
        if let existing { section["id"] = existing.id }
        if let keyForSave { section["api_key"] = keyForSave }
        if let verifiedProtocol { section["protocol"] = verifiedProtocol.rawValue }
        var payload: [String: Any] = ["server": section]
        if existing == nil, snapshot.openAIMasked != nil { payload["web_search_backend"] = WebSearchBackend.openai.rawValue }
        try checkpoint()
        let apply = env.apply
        guard let result = try await guardedAIWrite(basis, { await apply(payload, checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        localListing = nil
        if existing == nil {
            guard activateNew else { return (true, L("Added \(name). ", "Aggiunto \(name). ") + savedNotInUse(.local)) }
            plannedLane = nil
            return (true, L("Added \(name). Briglia now thinks with \(model) on it.", "Aggiunto \(name). Ora Briglia ragiona con \(model) su questo server."))
        }
        return (true, activeServer?.id == existing?.id
            ? L("Saved. It applies from the next message.", "Salvato. Vale dal prossimo messaggio.")
            : L("Saved.", "Salvato."))
    }

    /// A saved server changed address or was removed elsewhere since the
    /// page loaded: nothing was sent; the page refreshes and says why.
    private func serverMoved() async -> (Bool, String?) {
        await reload()
        localListing = nil
        return (false, L("That server was changed or removed elsewhere, so nothing was sent. The page now shows its current settings.",
                         "Quel server è stato modificato o rimosso altrove, quindi non è stato inviato nulla. Ora la pagina mostra le impostazioni attuali."))
    }

    private func nameMessage(_ why: String, _ name: String) -> String {
        guard lang == "it" else { return why }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Dai un nome al server." }
        if why.hasPrefix("Keep the name") { return "Il nome deve avere al massimo \(ProviderServers.maxNameLength) caratteri." }
        if why.contains("line breaks") { return "Il nome non può contenere a capo." }
        if why.contains("reserved") { return "\u{201C}\(trimmed)\u{201D} è un nome riservato. Scegline un altro." }
        return "Hai già un server chiamato \u{201C}\(trimmed)\u{201D}."
    }

    /// Remove a lane: a named server, or a built-in profile's saved setup
    /// (ChatGPT: sign out). The lane Briglia runs on can't be removed.
    private func removeLane(_ body: [String: Any], basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        let lane = str(body, "lane")
        let refusal = L("Briglia is using this one right now. Switch to another first, then remove it.",
                        "Briglia lo sta usando adesso. Passa prima a un altro, poi rimuovilo.")
        let payload: [String: Any]
        let label: String
        switch lane {
        case "server":
            let id = str(body, "id")
            guard let target = server(id) else { return (false, L("That server was already removed.", "Quel server era già stato rimosso.")) }
            guard activeServer?.id != id else { return (false, refusal) }
            payload = ["server": ["action": "remove", "id": id]]
            label = target.name
        case "opencode", "openrouter", "openai":
            guard snapshot.providers[lane]?.configured == true else { return (false, L("Nothing to remove.", "Niente da rimuovere.")) }
            guard snapshot.activeProfile != lane else { return (false, refusal) }
            payload = ["provider": ["profile": lane, "remove": true]]
            label = ProviderProfiles.Profile(rawValue: lane)?.displayName ?? lane
        case "chatgpt":
            guard !snapshot.chatgptReady else { return (false, refusal) }
            guard case .signedIn = snapshot.chatgpt else { return (false, L("Nothing to remove.", "Niente da rimuovere.")) }
            try checkpoint()
            let env = self.env
            guard let result = try await guardedAIWrite(basis, { await env.subscription(["action": "logout"], checkpoint) }) else { return (false, staleMessage) }
            try checkpoint()
            await reload()
            guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
            return (true, L("ChatGPT removed (signed out).", "ChatGPT rimosso (disconnesso)."))
        default:
            return (false, L("Unknown provider.", "Fornitore sconosciuto."))
        }
        try checkpoint()
        let apply = env.apply
        guard let result = try await guardedAIWrite(basis, { await apply(payload, checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        return (true, L("\(label) removed.", "\(label) rimosso."))
    }

    /// Switch to the OpenAI API profile (set up with briglia setup) with its
    /// saved model, key and level.
    private func useOpenAIProfile(basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard let p = snapshot.providers[ProviderProfiles.Profile.openai.rawValue], p.configured else {
            return (false, L("The OpenAI API isn\u{2019}t set up. Set it up with briglia setup.", "L\u{2019}API di OpenAI non è configurata. Configurala con briglia setup."))
        }
        var section: [String: Any] = ["profile": "openai", "model": p.model, "text_only": p.textOnly, "activate": true]
        if !p.effort.isEmpty { section["effort"] = p.effort }
        try checkpoint()
        let apply = env.apply
        guard let result = try await guardedAIWrite(basis, { await apply(["provider": section], checkpoint) }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        plannedLane = nil
        return (true, L("Briglia now thinks with \(p.model) on the OpenAI API.", "Ora Briglia ragiona con \(p.model) sull\u{2019}API di OpenAI."))
    }

    /// The reasoning level of the running provider.
    private func changeEffort(_ effort: String, basis: MenuAIState, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard let active = activeLane else { return (false, L("Set up an AI provider first.", "Prima configura un fornitore AI.")) }
        let model = active == .chatgpt ? (currentModel ?? "") : stored(active).model
        guard effortChoices(active, model: model).contains(effort) else { return (false, L("Unknown thinking level.", "Livello di ragionamento sconosciuto.")) }
        try checkpoint()
        let request: [String: Any]
        let viaSubscription = active == .chatgpt
        if viaSubscription {
            request = ["action": "select", "model": model, "effort": effort]
        } else if active == .local, let s = activeServer {
            // The running server keeps its name, address, key and model.
            request = ["server": ["action": "save", "id": s.id, "name": s.name, "base_url": s.endpoint, "model": s.model,
                                  "text_only": s.textOnly, "effort": effort] as [String: Any]]
        } else {
            let p = stored(active)
            var section: [String: Any] = ["profile": profile(for: active).rawValue, "model": p.model, "effort": effort,
                                          "text_only": p.textOnly, "activate": true]
            // Same model: no host list to check; never fetched inside the barrier.
            if active == .openrouter {
                section["host_listing"] = ["skip": true]
                section["expected_basis"] = orSaveBasis()
            }
            request = ["provider": section]
        }
        // Rebuilt from the snapshot above, so only written while the saved
        // model/provider are still the ones the page showed: an effort
        // change never restores a model or provider switched elsewhere.
        let env = self.env
        guard let result = try await guardedAIWrite(basis, {
            viaSubscription ? await env.subscription(request, checkpoint) : await env.apply(request, checkpoint)
        }) else { return (false, staleMessage) }
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        return (true, L("Saved. It applies from the next message.", "Salvato. Vale dal prossimo messaggio."))
    }

    /// Asks a local server for its models. Read-only; the answer shows on
    /// the page only while no newer AI choice replaced this one.
    private func listLocalModels(_ raw: String, typedKey: String, serverId: String, generation g: Int) async -> (Bool, String?) {
        guard let base = MenuEnvironment.localBase(raw) else {
            return (false, L("That address doesn\u{2019}t look right. It looks like http://localhost:1234/v1.", "Questo indirizzo non sembra giusto. Somiglia a http://localhost:1234/v1."))
        }
        guard typedKey.count <= 4096, !typedKey.contains(where: { $0.isNewline }) else { return (false, L("That key doesn\u{2019}t look right.", "Questa chiave non sembra giusta.")) }
        // A typed key wins; with none, the edited server's saved key is
        // reused for its own address only, so changing its model needs no
        // retyping and a saved key never goes to a different host.
        let saved = serverId.isEmpty ? nil : server(serverId)
        var key: String? = typedKey.isEmpty ? nil : typedKey
        if key == nil, let saved, saved.keyed, saved.endpoint == base {
            // Address and key from one fresh read of the stored record; a
            // server moved or removed elsewhere sends nothing.
            guard case .key(let stored) = env.serverCredential(saved.id, base) else { return await serverMoved() }
            key = stored
        }
        if key != nil, !MenuEnvironment.keySafe(base) {
            return (false, L("To send an API key, the address must start with https:// (plain http only works for this computer or your home network).",
                             "Per inviare una chiave API l\u{2019}indirizzo deve iniziare con https:// (http semplice funziona solo per questo computer o la rete di casa)."))
        }
        let ticket = validity.ticket(generation: g, slot: "ai", claim: false)
        let owner: String? = serverId.isEmpty ? nil : serverId
        localListing = LocalListing(base: base, state: "checking", serverId: owner)
        let result = await env.localModels(base, key)
        guard validity.isValid(ticket), localListing?.base == base, localListing?.serverId == owner else { return (true, nil) }
        switch result {
        case .success(let models):
            localListing = LocalListing(base: base, state: "ok", models: models, apiKey: key, serverId: owner)
            return (true, nil)
        case .failure(let why):
            let message: String
            switch why {
            case .badAddress: message = L("That address doesn\u{2019}t look right.", "Questo indirizzo non sembra giusto.")
            case .unreachable: message = L("Nothing answered at \(base). Is the model server running (LM Studio: Developer → Start server; Ollama: ollama serve)?", "Nessuna risposta da \(base). Il server del modello è acceso (LM Studio: Developer → Start server; Ollama: ollama serve)?")
            case .http(let code) where code == 401 || code == 403:
                message = key == nil ? L("This server needs an API key. Paste it in the key field, then try again.", "Questo server richiede una chiave API. Incollala nel campo della chiave, poi riprova.")
                    : L("The server refused this API key (HTTP \(code)). Check it and try again.", "Il server ha rifiutato questa chiave API (HTTP \(code)). Controllala e riprova.")
            case .http(let code): message = L("The server answered with an error (HTTP \(code)). Check the address — it usually ends in /v1.", "Il server ha risposto con un errore (HTTP \(code)). Controlla l\u{2019}indirizzo: di solito finisce con /v1.")
            case .noModels: message = L("The server is running but has no model loaded. Load one, then try again.", "Il server è acceso ma non ha nessun modello caricato. Caricane uno, poi riprova.")
            case .insecureAddress: message = L("This address is not https and not on your network, so the key was not sent.", "Questo indirizzo non è https e non è nella tua rete, quindi la chiave non è stata inviata.")
            case .insecureRedirect: message = L("The server redirected to another address, so the key was not sent there. Use the address it redirects to.", "Il server ha rimandato a un altro indirizzo, quindi la chiave non è stata inviata lì. Usa l\u{2019}indirizzo a cui rimanda.")
            }
            localListing = LocalListing(base: base, state: "error", message: message, serverId: owner)
            return (false, message)
        }
    }

    // MARK: Telegram

    private func confirmTelegram(chatId: String, checkpoint: @escaping @Sendable () throws -> Void) async throws -> (Bool, String?) {
        guard let p = telegram else { return (false, L("Paste your bot token first.", "Incolla prima il token del bot.")) }
        let step = pairingGeneration
        switch TelegramPairing.parseChatId(chatId) {
        case .success: break
        case .failure(.notNumeric): return (false, L("Your Telegram ID is a number, like 123456789. Get it from @userinfobot.", "Il tuo ID Telegram è un numero, tipo 123456789. Lo trovi con @userinfobot."))
        case .failure(.notPrivate): return (false, L(TelegramPairing.privateChatExplanation, "Briglia risponde solo a una chat privata con te: usa il tuo ID personale, non quello di un gruppo o di un canale."))
        }
        let check = await env.telegramChatProbe(p.token, chatId)
        try checkpoint()
        if let failure = check.failure {
            if var again = telegram, again.state == "found" { again.state = "waiting"; again.since = now(); again.lastScan = .distantPast; telegram = again }
            return (false, telegramChatFailure(failure, bot: p.bot))
        }
        // A pairing commit rechecks the step is still open (and its lease held).
        guard step == pairingGeneration, env.live != nil || env.pairing.held else {
            return (false, L("The Telegram step was closed. Paste the bot token again.", "Il passaggio Telegram è stato chiuso. Incolla di nuovo il token del bot."))
        }
        let result = await env.apply(["telegram": ["token": p.token, "chat_id": chatId]], checkpoint)
        try checkpoint()
        await reload()
        guard result["ok"] as? Bool == true else { return (false, applyError(result)) }
        await endPairing()
        telegramBot = p.bot
        return (true, L("Telegram connected! Your messages to @\(p.bot) reach Briglia while it\u{2019}s running.", "Telegram collegato! I tuoi messaggi a @\(p.bot) arrivano a Briglia mentre è in funzione."))
    }
    /// The last connected bot's name, for the page's "Connected" line.
    private(set) var telegramBot: String?

    // MARK: This computer + tools

    private func fixKeepAwake(how: String, checkpoint: @Sendable () throws -> Void) async throws -> (Bool, String?) {
        switch how {
        case "gnome":
            try checkpoint()
            let ok = env.quick.disableGnomeAutoSuspend()
            await reload()
            return ok && snapshot.keepAwakeOK ? (true, L("Done \u{2014} this computer won\u{2019}t suspend by itself.", "Fatto: questo computer non andrà più in sospensione da solo."))
                : (false, L("That didn\u{2019}t work. Turn off automatic suspend in your system\u{2019}s power settings, then choose Check again.", "Non ha funzionato. Disattiva la sospensione automatica nelle impostazioni di alimentazione, poi scegli Ricontrolla."))
        case "mask":
            guard let spec = env.quick.maskSleepTargetsJob() else { return (false, L("sudo or systemctl is missing on this system.", "Su questo sistema mancano sudo o systemctl.")) }
            guard busy == nil else { return (false, L("Please wait for the current installation to finish.", "Aspetta che finisca l\u{2019}installazione in corso.")) }
            try checkpoint()
            busy = "keepawake"
            let r = await runner.run(spec)
            busy = nil
            await reload()
            return r.ok && snapshot.keepAwakeOK ? (true, L("Done \u{2014} this computer will never go to sleep by itself.", "Fatto: questo computer non andrà mai in sospensione da solo."))
                : (false, L("That didn\u{2019}t work (\(r.failureReason ?? "password not accepted in the terminal?")).", "Non ha funzionato (\(r.failureReason ?? "password non accettata nel terminale?"))."))
        default:
            return (false, L("Unknown fix.", "Correzione sconosciuta."))
        }
    }

    /// The failures a best-effort step may be passed over for.
    static func ordinaryFailure(_ outcome: SetupJobRunner.Outcome) -> Bool {
        switch outcome {
        case .exited(let code): return code != 0
        case .timedOut, .failedToStart: return true
        case .signaled, .cancelled: return false
        }
    }

    private func installTools(_ checkpoint: @escaping @Sendable () throws -> Void) -> (Bool, String?) {
        guard busy == nil else { return (false, L("Please wait for the current installation to finish.", "Aspetta che finisca l\u{2019}installazione in corso.")) }
        guard let status = toolchain else { return (false, L("Still checking what\u{2019}s installed \u{2014} try again in a moment.", "Sto ancora controllando cosa è installato: riprova tra un attimo.")) }
        let jobs = env.quick.toolchainJobs(status)
        if jobs.isEmpty {
            if !status.doctorRan { return (false, L("Python 3 is needed first, and Briglia cannot install its own Python on this computer. Install Python 3, then choose Check again.", "Serve prima Python 3, e Briglia non può installare il suo Python su questo computer. Installa Python 3, poi scegli Ricontrolla.")) }
            if !env.isLinux { return (false, L("Homebrew is needed to install these tools. Install it from https://brew.sh, then choose Check again.", "Per installare questi strumenti serve Homebrew. Installalo da https://brew.sh, poi scegli Ricontrolla.")) }
            return (false, L("No package installer was found on this system for: ", "Su questo sistema non c\u{2019}è un gestore di pacchetti per: ") + status.mandatoryMissing.joined(separator: ", ") + ".")
        }
        #if os(macOS)
        // This install starts with Homebrew's Python because the tools check
        // could not run (QuickSetupEnvironment.defaultToolchainJobs).
        let pythonBootstrap = !status.doctorRan && jobs.contains { $0.command.last == PythonRuntime.homebrewPythonFormula }
        #endif
        busy = "tools"
        jobLines = []
        toolsError = nil
        let t = Task { @MainActor [weak self] in
            guard let self else { return }
            var failure: String?
            // A best-effort step that failed (apt-get's package-list refresh):
            // the next steps still run; its reason joins a later failure.
            var bestEffortFailure: String?
            for (index, job) in jobs.enumerated() {
                // A revoked session (new link, Close, shutdown) starts no further step.
                if (try? checkpoint()) == nil || Task.isCancelled { failure = self.L("stopped", "interrotta"); break }
                self.jobLabel = self.L("Step \(index + 1) of \(jobs.count): \(job.label)", "Passo \(index + 1) di \(jobs.count): \(job.label)")
                self.appendJobLine("\u{25B6} \(job.label)")
                let r = await self.runner.run(job)
                if !r.ok {
                    let why = "\(job.label): \(r.failureReason ?? "failed")"
                    for line in r.excerpt { self.appendJobLine(line) }
                    // A best-effort step killed by a signal (Ctrl-C in the
                    // terminal, SIGTERM, SIGKILL) is an interrupt: the run
                    // ends and nothing after it starts (Codex round 1, P2).
                    if job.bestEffort, case .signaled(let sig) = r.outcome {
                        let label = LinuxPackageMap.signalLabel(sig)
                        failure = self.L("\(job.label) was interrupted (signal \(label)), so nothing was installed",
                                         "\(job.label) è stato interrotto (segnale \(label)), quindi non è stato installato nulla")
                        break
                    }
                    // Only an ordinary failure (non-zero exit, timeout, could
                    // not start) is passed over: never a stop or a signal,
                    // nor processes the runner could not confirm gone.
                    if job.bestEffort, r.survivors == nil, !r.enumerationFailed, Self.ordinaryFailure(r.outcome) {
                        bestEffortFailure = why
                        self.appendJobLine(self.L("\u{26A0} Could not refresh the package lists (\(why)); installing anyway.",
                                                  "\u{26A0} Non è stato possibile aggiornare l\u{2019}elenco dei pacchetti (\(why)); installo comunque."))
                        continue
                    }
                    failure = why
                    if let bestEffortFailure {
                        failure = why + self.L(" (refreshing the package lists before it also failed: \(bestEffortFailure))",
                                               " (anche l\u{2019}aggiornamento dell\u{2019}elenco dei pacchetti prima non era riuscito: \(bestEffortFailure))")
                    }
                    break
                }
            }
            self.jobLabel = ""
            let after = await self.env.toolchainStatus()
            #if os(macOS)
            // Python bootstrap (owner, 2026-11-10; Codex plan review r1): the
            // tools check could not run before this install (no working
            // Python 3); now it can, so install what it reports — once, in
            // the same run.
            if failure == nil, !status.doctorRan, after.doctorRan, !after.complete {
                await self.installToolsAfterPythonBootstrap(after, checkpoint)
                return
            }
            if failure == nil, pythonBootstrap, !after.doctorRan {
                // brew said yes, yet no working Python 3 appeared (e.g. not
                // linked): say so instead of an empty "Still missing".
                let f = PythonRuntime.homebrewPythonFormula
                self.toolchain = after
                self.busy = nil
                self.toolsError = self.underApp
                    ? self.L("Homebrew installed \(f), but the tools check still can\u{2019}t run Python. Choose Check again. If it still fails, ask Briglia to run brew link \(f) on this Mac, then choose Check again.",
                             "Homebrew ha installato \(f), ma il controllo degli strumenti non riesce ancora a usare Python. Scegli Ricontrolla. Se non funziona ancora, chiedi a Briglia di eseguire brew link \(f) su questo Mac, poi scegli Ricontrolla.")
                    : self.L("Homebrew installed \(f), but the tools check still can\u{2019}t run Python. If Homebrew says it isn\u{2019}t linked, run brew link \(f) in the terminal, then choose Check again.",
                             "Homebrew ha installato \(f), ma il controllo degli strumenti non riesce ancora a usare Python. Se Homebrew dice che non è collegato, esegui brew link \(f) nel terminale, poi scegli Ricontrolla.")
                self.markCompleteIfReady()
                return
            }
            #endif
            self.toolchain = after
            self.busy = nil
            if let failure { self.toolsError = self.L("Installation stopped \u{2014} \(failure).", "Installazione interrotta: \(failure).") }
            else if !after.complete { self.toolsError = self.L("Still missing: ", "Mancano ancora: ") + self.missingTools(after).joined(separator: ", ") + "." }
            self.markCompleteIfReady()
        }
        pending.append(t)
        return (true, nil)
    }

    #if os(macOS)
    /// The second (last) round of a tools install that began with Homebrew's
    /// Python: the jobs the tools check now plans, then the usual outcome.
    private func installToolsAfterPythonBootstrap(_ status: ToolchainService.DesktopStatus, _ checkpoint: @escaping @Sendable () throws -> Void) async {
        let jobs = env.quick.toolchainJobs(status)
        var failure: String?
        for (index, job) in jobs.enumerated() {
            if (try? checkpoint()) == nil || Task.isCancelled { failure = L("stopped", "interrotta"); break }
            jobLabel = L("Step \(index + 1) of \(jobs.count): \(job.label)", "Passo \(index + 1) di \(jobs.count): \(job.label)")
            appendJobLine("\u{25B6} \(job.label)")
            let r = await runner.run(job)
            if !r.ok {
                failure = "\(job.label): \(r.failureReason ?? "failed")"
                for line in r.excerpt { appendJobLine(line) }
                break
            }
        }
        jobLabel = ""
        let after = await env.toolchainStatus()
        toolchain = after
        busy = nil
        if let failure { toolsError = L("Installation stopped \u{2014} \(failure).", "Installazione interrotta: \(failure).") }
        else if !after.complete { toolsError = L("Still missing: ", "Mancano ancora: ") + missingTools(after).joined(separator: ", ") + "." }
        markCompleteIfReady()
    }
    #endif

    func appendJobLine(_ line: String) {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        jobLines.append(String(clean.prefix(400)))
        if jobLines.count > 300 { jobLines.removeFirst(jobLines.count - 300) }
    }

    // MARK: Messages

    nonisolated static func probeReason(_ payload: [String: Any]) -> String {
        (payload["reason"] as? String) ?? ((payload["error"] as? [String: Any])?["message"] as? String) ?? "the check failed"
    }

    func applyError(_ payload: [String: Any]) -> String {
        if (payload["error"] as? [String: Any])?["code"] as? String == "agent_busy" {
            return L("Briglia is busy with a message right now. Try again when it has answered.", "Briglia sta rispondendo a un messaggio. Riprova quando ha finito.")
        }
        return ((payload["error"] as? [String: Any])?["message"] as? String) ?? L("something went wrong while saving", "qualcosa è andato storto durante il salvataggio")
    }

    /// Telegram getChat failures from setup-api (English) in page language.
    func telegramChatFailure(_ failure: String, bot: String) -> String {
        if failure.lowercased().contains("chat not found") {
            return L("Your bot can\u{2019}t see this chat yet: open @\(bot) in Telegram, send /start, then try again.",
                     "Il bot non vede ancora questa chat: apri @\(bot) su Telegram, invia /start e riprova.")
        }
        return failure
    }

    /// Telegram scan failures (MenuEnvironment, English) in page language.
    func telegramScanFailure(_ why: String) -> String {
        guard lang == "it" else { return why }
        if why.contains("webhook") { return "Questo bot è collegato a un altro servizio (un webhook), quindi Briglia non può leggerlo. Crea un nuovo bot con @BotFather e usa quello." }
        if why.contains("Another program") { return "Un altro programma sta usando questo bot (forse Briglia su un altro computer). Fermalo, oppure crea un nuovo bot." }
        if why.contains("BotFather") { return "Telegram non accetta più questo token. Controllalo con @BotFather." }
        if why.contains("reach Telegram") { return "Impossibile contattare Telegram. Controlla la connessione a internet." }
        return "Telegram ha risposto con un errore. Riprova tra poco."
    }

    func keyError(_ item: MenuItem, _ reason: String) -> String {
        let service: String
        switch item {
        case .serper: service = "Serper"
        case .jina: service = "Jina"
        case .openai: service = "OpenAI"
        case .email: service = "AgentMail"
        default: service = "The service"
        }
        return keyError(service: service, reason)
    }

    func keyError(service: String, _ reason: String) -> String {
        let lower = reason.lowercased()
        if reason.contains("HTTP 401") || reason.contains("HTTP 403") || lower.contains("unauthorized") || lower.contains("invalid") {
            return L("\(service) refused this key. Make sure you copied the whole key, then paste it again.", "\(service) ha rifiutato questa chiave. Controlla di averla copiata tutta, poi incollala di nuovo.")
        }
        if reason.contains("HTTP 429") || lower.contains("quota") || lower.contains("insufficient") {
            return L("\(service) accepted the key but says the account is out of credit or over its limit. Check your \(service) account.", "\(service) ha accettato la chiave, ma l\u{2019}account ha finito il credito o superato il limite. Controlla il tuo account \(service).")
        }
        if lower.contains("unreachable") { return L("Couldn\u{2019}t reach \(service). Check the internet connection and try again.", "Impossibile contattare \(service). Controlla la connessione a internet e riprova.") }
        return L("\(service) didn\u{2019}t accept this key: \(reason)", "\(service) non ha accettato questa chiave: \(reason)")
    }

    func keySavedMessage(_ item: MenuItem) -> String {
        switch item {
        case .serper: return L("Web search is on.", "Ricerca web attiva.")
        case .jina: return L("Briglia can now read web pages.", "Ora Briglia può leggere le pagine web.")
        case .openai: return openAIRequired
            ? L("Web research, voice messages and image creation are on.", "Ricerche web, messaggi vocali e creazione di immagini attivi.")
            : L("Voice messages and image creation are on.", "Messaggi vocali e creazione di immagini attivi.")
        default: return L("Saved.", "Salvato.")
        }
    }

    func loginError(_ message: String, browser: Bool) -> String {
        let lower = message.lowercased()
        if !browser && lower.contains("device login") {
            return L("ChatGPT refused sign-in with a code. In ChatGPT (in the browser) open Settings \u{2192} Security and Login and turn on \u{201C}Enable device code authorization for Codex\u{201D}, then try again \u{2014} or use Sign in with ChatGPT, which doesn\u{2019}t need it.", "ChatGPT ha rifiutato l\u{2019}accesso con codice. In ChatGPT (nel browser) apri Impostazioni \u{2192} Sicurezza e accesso e attiva \u{201C}Enable device code authorization for Codex\u{201D}, poi riprova, oppure usa Accedi con ChatGPT, che non lo richiede.")
        }
        if browser && (lower.contains("address already in use") || lower.contains("bind")) {
            return L("Another sign-in is already waiting on this computer (maybe Codex). Close it, or use a code instead.", "C\u{2019}è già un altro accesso in attesa su questo computer (forse Codex). Chiudilo, oppure usa un codice.")
        }
        if lower.contains("expired") { return L("The sign-in took too long and expired. Try again.", "L\u{2019}accesso ha impiegato troppo ed è scaduto. Riprova.") }
        if lower.contains("declined") || lower.contains("denied") { return L("Sign-in was declined. Try again when you\u{2019}re ready.", "L\u{2019}accesso è stato rifiutato. Riprova quando sei pronto.") }
        return L("Sign-in didn\u{2019}t finish: \(message)", "L\u{2019}accesso non è andato a buon fine: \(message)")
    }
}
