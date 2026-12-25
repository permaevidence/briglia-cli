import ArgumentParser
import BrigliaLink
import Foundation

// MARK: - `briglia setup`

struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Interactive setup wizard: providers, keys, permissions, channels."
    )

    @Flag(name: .customLong("quick"), help: "Run the quick setup instead: OpenRouter, Telegram and free web search (same as `briglia quicksetup`).")
    var quick = false

    func run() async throws {
        AdaCLI.prepareIO()
        try IdentityMigration.gateMutatingEntry()
        IdentityMigration.warnLegacyEnvironment()
        if quick {
            try await QuickSetup.runTerminal(QuickSetupOptions())
            return
        }
        try await SetupWizard().run()
    }
}

/// The CLI setup wizard. Follows Ada.app's onboarding step order with the
/// CLI-specific changes agreed on 2026-08-03: OpenCode
/// Go or any OpenAI-compatible endpoint for the main agent; ONE OpenAI key
/// covering web research, transcription, image generation and OCR; Serper;
/// Jina; the user's name (assistant is always Briglia); keep-awake + Full Disk
/// Access; optional toolchain; optional Telegram. English throughout.
///
/// UX borrows from the proven claude-plugins wizard: numbered steps, inline
/// validation probes on entry, masked key previews, and a section-jump menu
/// on reruns. Values are saved as each step succeeds, and the step in
/// progress is tracked, so an interrupted first run (Ctrl-C, or the terminal
/// relaunch macOS forces after granting Full Disk Access) offers to resume
/// where it stopped instead of starting over.
@MainActor
struct SetupWizard {
    /// Other accepts retired presets too, with their vision and host rules.
    nonisolated static func typedIsPreset(_ typed: String) -> Bool { OpenRouterPresets.isCatalogModel(typed) }

    /// An empty choice means Enter keeps a retired preset directly. The
    /// numbered Other choice still offers the saved ID as its default.
    static func openRouterSelection(store: [String: String]) -> (presets: [OpenRouterPresets.Preset], current: String?, choice: String, other: String?) {
        let presets = OpenRouterPresets.picker
        guard let current = OpenRouterPinMap.effectiveORModel(store) else { return (presets, nil, "1", nil) }
        if let index = presets.firstIndex(where: { $0.id == current }) {
            return (presets, current, String(index + 1), nil)
        }
        let other = String(presets.count + 1)
        guard OpenRouterPinMap.isValidModelID(current), !CredentialCatalog.unsafeModelInput(current, store: store) else {
            return (presets, nil, other, nil)
        }
        return (presets, current, typedIsPreset(current) ? "" : other, current)
    }

    // Setup state lives in the same file-backed store as the values it gates
    // (secrets.json, XDG-aware), not UserDefaults: macOS UserDefaults ignores
    // a HOME override, so file storage is what keeps scripted test runs from
    // touching a real installation. Installs configured before this existed
    // only have the legacy UserDefaults flag, which is still honored.
    // Shared with `briglia setup-api` (SetupAPICommand.swift) — the GUI setup
    // surface reads and writes the same completion state. nonisolated: the
    // wizard type is @MainActor, but these touch only KeychainHelper (its
    // own lock) and UserDefaults.
    nonisolated static let completeKey = "cli_setup_complete"
    nonisolated static let progressKey = "cli_setup_step_in_progress"
    private nonisolated static let legacyCompleteFlag = "ada.cli.setupComplete"

    /// `legacyDefaults` is a seam for setup-api's selftest — production
    /// callers use the machine's real defaults for the legacy flag.
    nonisolated static func setupComplete(legacyDefaults: UserDefaults = Prefs.store) -> Bool {
        if KeychainHelper.load(key: completeKey) == "true" { return true }
        if ProcessInfo.processInfo.environment["BRIGLIA_IGNORE_LEGACY_SETUP_FLAG"] != nil { return false }
        return legacyDefaults.bool(forKey: legacyCompleteFlag)
    }

    #if os(macOS)
    private static let permissionsStepTitle = "Permissions (keep-awake, Full Disk Access)"
    #else
    private static let permissionsStepTitle = "Permissions (keep-awake)"
    #endif

    private let steps: [(title: String, run: (SetupWizard) async -> Void)] = {
        var list: [(title: String, run: (SetupWizard) async -> Void)] = [
            ("Main agent model", { await $0.stepMainAgent() }),
            ("OpenAI key (research, voice, images, OCR)", { await $0.stepOpenAI() }),
            ("Serper key (web search, optional)", { await $0.stepSerper() }),
            ("Jina key (page reading, optional)", { await $0.stepJina() }),
            ("Your name", { await $0.stepName() }),
            (SetupWizard.permissionsStepTitle, { await $0.stepPermissions() }),
            ("Briglia's toolchain (optional)", { await $0.stepToolchain() }),
            ("Telegram (optional)", { await $0.stepTelegram() }),
        ]
        #if os(Linux)
        // Last on purpose: the service runs `briglia daemon`, which needs the
        // Telegram step already done.
        list.append(("Always-on background service (optional)", { await $0.stepService() }))
        #endif
        return list
    }()

    func run() async throws {
        // The intake stop across processes (Codex stage-3 S3-R15-1) and the
        // single settings writer (KEYLESS_WEB_AND_LIVE_MENU plan B.4b, B.8):
        // a wizard started during a replacement waits (bounded) and then
        // refuses before reading anything. Every step is prepared against an
        // overlay and committed through the settings writer (forwarded to a
        // running Briglia, or under a short lease); the shared replacement
        // lock is held only for the local preparation, never while waiting on
        // Briglia. The replacement epoch is pinned at the wizard's start, so
        // a /deleteuserdata or Mind import while the wizard is open refuses
        // every later save (values shown from before it are never written back).
        switch MemoryReplacementLock.shared(waitSeconds: MemoryReplacementLock.standaloneWaitSeconds) {
        case .admitted(let lock): lock.release()
        case .busy:
            print("✖ " + MemoryReplacementLock.busyMessage)
            throw ExitCode(75)
        case .failed(let why):
            print("✖ \(why)")
            throw ExitCode(1)
        }
        do { Self.pinnedEpoch = try ReplacementEpoch.read() } catch {
            print("✖ \(error)")
            throw ExitCode(1)
        }
        if Self.setupComplete() {
            await rerunMenu()
            return
        }

        var startIndex = 0
        if let saved = KeychainHelper.load(key: Self.progressKey),
           let interrupted = Int(saved), (1..<steps.count).contains(interrupted) {
            print("""

            A previous setup run stopped at step \(interrupted + 1) of \(steps.count)
            (\(steps[interrupted].title)) — everything before it is saved.
            """)
            if WizardIO.askYesNo("Resume from step \(interrupted + 1)?", default: true) {
                startIndex = interrupted
            }
        }

        if startIndex == 0 {
            print("""

            ── Briglia CLI setup ─────────────────────────────────────────
            \(steps.count) steps, about 5 minutes. Keys are validated as you paste
            them and stored in \(StoragePaths.configRootDisplay)/secrets.json (owner-only
            permissions). Press Ctrl-C to abort at any time; finished
            steps stay saved.
            """)
        }
        for index in startIndex..<steps.count {
            // Marked before the step runs, so dying mid-step re-offers
            // exactly this step on the next `briglia setup`.
            await Self.committing("Setup progress") { save(Self.progressKey, String(index)) }
            printHeader(index: index + 1, total: steps.count, title: steps[index].title)
            let step = steps[index]
            await Self.committing(step.title) { await step.run(self) }
        }
        await Self.committing("Setup") {
            try? KeychainHelper.delete(key: Self.progressKey)
            save(Self.completeKey, "true")
        }
        printSummary()
        print("\nSetup complete. Start chatting with `briglia`, or run `briglia daemon` for Telegram-only mode.")
    }

    private func rerunMenu() async {
        print("\nBriglia is already configured. Pick a section to change (Enter to exit):\n")
        for (index, step) in steps.enumerated() {
            print("  \(index + 1). \(step.title)")
        }
        let summaryChoice = steps.count + 1
        print("  \(summaryChoice). Show current configuration")
        while true {
            let choice = WizardIO.ask("\nSection [1-\(summaryChoice)]")
            guard !choice.isEmpty else { return }
            if choice == String(summaryChoice) { printSummary(); continue }
            guard let number = Int(choice), (1...steps.count).contains(number) else {
                print("  Please enter a number from 1 to \(summaryChoice).")
                continue
            }
            let step = steps[number - 1]
            printHeader(index: number, total: steps.count, title: step.title)
            await Self.committing(step.title) { await step.run(self) }
        }
    }

    // MARK: Settings writer (KEYLESS_WEB_AND_LIVE_MENU plan B.6)

    /// The replacement epoch read when the wizard started (see run()).
    static var pinnedEpoch: Int?

    /// Runs `body` (prompts, probes and the step's writes) against an overlay
    /// of the store and commits what it wrote as ONE prepared change through
    /// the settings writer. Nested calls commit their own change at once
    /// (a ChatGPT sign-in before the selection that needs it).
    static func committing(_ label: String, _ body: () async -> Void) async {
        let prepared: (change: PreparedChange, value: Void)
        do {
            prepared = try await SettingsCapture.prepareThrowing(origin: "wizard", label: label, acceptPending: true) { await body() }
        } catch {
            print("  ✖ \(label): not saved (\(error.localizedDescription))")
            return
        }
        var change = prepared.change
        if let pinnedEpoch { change.epoch = min(change.epoch, pinnedEpoch) }
        guard !change.isNoop else { return }
        let result = await SettingsClient.commit(change)
        switch result.state {
        case .applied: break
        case .pending:
            print("  ⏳ Saved. Briglia is busy with a task, so this applies when it finishes.")
        default:
            print("  ✖ \(label): not saved — \(result.message ?? result.state.rawValue)")
        }
    }

    private func printHeader(index: Int, total: Int, title: String) {
        print("\n[\(index)/\(total)] \(title)")
        print(String(repeating: "─", count: 58))
    }

    // MARK: Step 1 — main agent (provider profiles)

    private func stepMainAgent() async {
        ProviderProfiles.ensureMigrated()
        // A resumed or re-run setup with a working main agent shouldn't force
        // re-entering it — offer to keep what's saved.
        if Self.mainAgentConfigured(),
           WizardIO.askYesNo("Main agent already configured: \(currentMainAgentDescription()). Keep it?", default: true) {
            print("  ✔ keeping the current main agent")
            return
        }
        // Loop until a main agent is actually persisted: Briglia cannot run
        // without one, and a declined "Save anyway?" on the custom-endpoint
        // path must not let setup fall through to "Setup complete."
        while true {
            await runProviderMenu()
            if Self.mainAgentConfigured() { return }
            print("\n  Briglia cannot run without a main model — let's try again (Ctrl-C aborts setup).")
        }
    }

    private func currentMainAgentDescription() -> String {
        guard let active = ProviderProfiles.activeProfile() else { return "?" }
        let model = ProviderProfiles.configuredModel(active) ?? "?"
        return active == .opencode ? "\(model) on OpenCode Go"
            : "\(model) via \(active.displayName)"
    }

    /// True when a usable main-agent configuration is persisted.
    static func mainAgentConfigured() -> Bool {
        if let active = ProviderProfiles.activeProfile() {
            return ProviderProfiles.isConfigured(active)
        }
        // Pre-profile installs that somehow dodged migration: honor the
        // legacy runtime slots so an upgrade never claims "unconfigured".
        guard let provider = KeychainHelper.load(key: KeychainHelper.llmProviderKey),
              !provider.isEmpty else { return false }
        let modelKey = provider == LLMProvider.lmStudio.rawValue
            ? KeychainHelper.lmStudioModelKey
            : KeychainHelper.openAICompatibleModelKey
        return !(KeychainHelper.load(key: modelKey) ?? "").isEmpty
    }

    /// Multi-provider menu: configure any subset of the four providers, then
    /// pick which one is active. Hop later anytime with /provider.
    // Inject only terminal input and network work in the offline wizard test;
    // lease ownership, profile persistence and activation use the real path.
    func configureSubscription(login: SubscriptionLogin = SubscriptionLogin(),
        ask: (String, String?) -> String = { WizardIO.ask($0, default: $1) },
        probeRequest: (([String: Any]) async -> [String: Any])? = nil) async -> Bool {
        print("ChatGPT subscription runs the main agent. Web search, voice and image tools retain separate API billing.")
        let setup = SubscriptionSetup()
        do {
            let state = try SubscriptionAuthStore().read()
            let signedIn = state?.credential != nil && state?.requiresLogin != true
            print(signedIn ? "ChatGPT: signed in (quota unknown)." : "ChatGPT: sign-in required.")
            let action = ask("Account action: keep, login, or logout", signedIn ? "keep" : "login").lowercased()
            if action == "logout" {
                var failure: Error?
                await Self.committing("ChatGPT sign-out") {
                    do { try await SubscriptionAuthStore().logout() } catch { failure = error }
                }
                if let failure { throw failure }
                print("ChatGPT signed out locally. Your subscription is unchanged.")
                return false
            }
            guard action == "keep" || action == "login" else { print("Unknown account action."); return false }
            if !signedIn || action == "login" {
                // The publication is its own commit (the selection below
                // needs the new login on disk).
                var failure: Error?
                await Self.committing("ChatGPT sign-in") {
                    do {
                        _ = try await login.device { url, code in
                            print("Open \(url) and enter code: \(code). Enable device login in ChatGPT security settings if needed.")
                        }
                    } catch { failure = error }
                }
                if let failure { throw failure }
            }
            let model = ask("Model", ProviderProfiles.configuredModel(.chatgpt) ?? ResponsesAdapter.subscriptionDefaultModel)
            let effort = ask("Reasoning effort", ProviderProfiles.configuredEffort(.chatgpt) ?? "high")
            let request: [String: Any] = ["action": "probe", "model": model, "effort": effort]
            let probe: [String: Any]
            if let probeRequest { probe = await probeRequest(request) }
            else { probe = await setup.perform(request, ownsLease: true) }
            guard probe["ok"] as? Bool == true else { print("Connection check failed: \(probe["error"] ?? "unknown error")"); return false }
            let saved = await setup.perform(["action": "select", "model": model, "effort": effort,
                "generation": probe["generation"] ?? "", "activate": false], ownsLease: true)
            guard saved["ok"] as? Bool == true else { print("Could not save ChatGPT: \(saved["error"] ?? "unknown error")"); return false }
            activateAfterConfiguring(.chatgpt)
            return true
        } catch { print("ChatGPT login failed: \(error.localizedDescription)"); return false }
    }

    static func openRouterIntroduction(store: [String: String]) -> String {
        if let current = openRouterSelection(store: store).current {
            return "Briglia will keep using \(MenuWorkflow.modelLabel(.openrouter, current))."
        }
        return "Briglia starts with \(MenuWorkflow.openRouterDefaultLabel), suggested host \(OpenRouterProviderPin.setupDefaultHostName) (if available)."
    }

    private func runProviderMenu() async {
        while true {
            print("""

            Briglia's main brain. You can configure SEVERAL providers and hop
            between them anytime with the /provider command. Recommended:
            OpenRouter — pay as you go, one key for everything.
            \(Self.openRouterIntroduction(store: KeychainHelper.loadSnapshot()))
            """)
            // OpenRouter first (1, the Enter default), ChatGPT second, then the
            // rest in their usual order (owner decision 2026-10-30).
            let profiles = Self.providerMenuOrder
            for (index, profile) in profiles.enumerated() {
                let hint: String
                switch profile {
                case .opencode: hint = "OpenCode Go (subscription, many models)"
                case .openrouter: hint = "OpenRouter (recommended: pay-per-token, any model)"
                case .custom: hint = "Custom OpenAI-compatible endpoint (with API key)"
                case .chatgpt: hint = "ChatGPT subscription — sign in with your account"
                case .openai: hint = "OpenAI Platform API — Responses (separate API billing)"
                case .local: hint = "Local server — vLLM, Ollama, LM Studio (no key)"
                }
                let status: String
                if ProviderProfiles.isConfigured(profile) {
                    let model = ProviderProfiles.configuredModel(profile) ?? "?"
                    let active = ProviderProfiles.activeProfile() == profile ? " [active]" : ""
                    status = " — configured: \(model)\(active)"
                } else {
                    status = ""
                }
                print("  \(index + 1). \(hint)\(status)")
            }
            let recommended = "1"
            let choice = WizardIO.ask("Configure which? [\(recommended)]", default: recommended)
            guard let number = Int(choice), profiles.indices.contains(number - 1) else {
                print("  Please enter a number from 1 to \(profiles.count).")
                continue
            }
            let profile = profiles[number - 1]
            let saved: Bool
            switch profile {
            case .opencode: saved = await configureOpenCode()
            case .openrouter: saved = await configureOpenRouter()
            case .custom: saved = await configureCustomEndpoint()
            case .chatgpt: saved = await configureSubscription()
            case .openai: saved = await configureOpenAIResponses()
            case .local: saved = await configureLocalEndpoint()
            }
            if saved && profile != .chatgpt { activateAfterConfiguring(profile) }

            let anotherDefault = !Self.mainAgentConfigured()
            if !WizardIO.askYesNo("Configure another provider?", default: anotherDefault) { break }
        }
        offerActiveProviderChoice()
    }

    /// The main-provider list of `briglia setup`: OpenRouter, ChatGPT, then
    /// every other profile in declaration order.
    nonisolated static var providerMenuOrder: [ProviderProfiles.Profile] {
        [.openrouter, .chatgpt] + ProviderProfiles.Profile.allCases.filter { $0 != .openrouter && $0 != .chatgpt }
    }

    /// A freshly configured profile becomes active automatically when nothing
    /// else is; otherwise the user chooses whether to switch to it now.
    private func activateAfterConfiguring(_ profile: ProviderProfiles.Profile) {
        let current = ProviderProfiles.activeProfile()
        let makeActive = current == nil || current == profile
            || WizardIO.askYesNo("Make \(profile.displayName) the ACTIVE provider now?", default: true)
        guard makeActive else { return }
        do {
            try ProviderProfiles.activate(profile)
            print("  ✔ Active provider: \(profile.displayName)")
        } catch {
            print("  ✖ Could not activate \(profile.displayName): \(ProviderProfiles.describeActivationError(error))")
        }
    }

    /// After the configure loop: if several profiles exist, confirm which one
    /// is active so the user leaves the step knowing exactly what runs.
    private func offerActiveProviderChoice() {
        let configured = ProviderProfiles.Profile.allCases.filter { ProviderProfiles.isConfigured($0) }
        guard configured.count > 1, let current = ProviderProfiles.activeProfile() else { return }
        print("\nConfigured providers:")
        for line in ProviderProfiles.statusLines() { print("  \(line)") }
        let names = configured.map(\.rawValue).joined(separator: "|")
        let answer = WizardIO.ask("Active provider (\(names)) [\(current.rawValue)]", default: current.rawValue)
        guard answer != current.rawValue,
              let chosen = ProviderProfiles.Profile(rawValue: answer.lowercased()) else { return }
        do {
            try ProviderProfiles.activate(chosen)
            print("  ✔ Active provider: \(chosen.displayName)")
        } catch {
            print("  ✖ \(ProviderProfiles.describeActivationError(error))")
        }
    }

    /// Returns true when the profile was saved.
    private func configureOpenCode() async -> Bool {
        let key = await WizardIO.askSecretValidated(
            "OpenCode Go API key",
            current: KeychainHelper.load(key: ProviderProfiles.opencodeApiKeyKey),
            probe: { await Probes.chatCompletion(baseURL: OpenCodeGo.baseURL, apiKey: $0,
                                                 model: OpenCodeGo.defaultModel,
                                                 fallbackModels: OpenCodeGo.probeFallbacks) }
        )
        print("\nModel (all included in the subscription):")
        for (index, model) in OpenCodeGo.choices.enumerated() {
            let marks = [
                model.id == OpenCodeGo.defaultModel ? "default" : nil,
                model.textOnly ? "text-only" : "vision",
                OpenCodeGo.usesResponses(model.id) ? "Responses API" : nil,
            ].compactMap { $0 }.joined(separator: ", ")
            print("  \(index + 1). \(model.label) (\(marks))")
        }
        let modelChoice = WizardIO.ask("Model [1]", default: "1")
        let selected = Int(modelChoice).flatMap { OpenCodeGo.choices.indices.contains($0 - 1) ? OpenCodeGo.choices[$0 - 1] : nil }
            ?? OpenCodeGo.choices[0]
        saveProfile(.opencode, apiKey: key, baseURL: nil, model: selected.id,
                    effort: "high", textOnly: selected.textOnly)
        print("  ✔ OpenCode Go: \(selected.label)")
        return true
    }

    /// Returns true when the profile was saved.
    func configureOpenRouter(
        io: WizardIO.Terminal = .init(),
        probe: (String, String) async -> String? = {
            await Probes.chatCompletion(baseURL: "https://openrouter.ai/api/v1", apiKey: $0, model: $1)
        }
    ) async -> Bool {
        io.say("""
        OpenRouter routes to any model on openrouter.ai, billed per token.
        Create a key at https://openrouter.ai/keys
        """)
        let snapshot = KeychainHelper.loadSnapshot()
        let selection = Self.openRouterSelection(store: snapshot)
        let presets = selection.presets
        io.say("  Model:")
        for (index, preset) in presets.enumerated() {
            let status = OpenRouterPresets.hostStatus(model: preset.id, store: snapshot)
            let current = preset.id == selection.current ? "  ← current" : ""
            io.say("   \(index + 1). \(preset.label)\(index == 0 && selection.current == nil ? " (default)" : "") — \(preset.id)\(current)\n      \(OpenRouterPresets.hostClause(status))")
        }
        io.say("   \(presets.count + 1). Other model… (type any OpenRouter model ID, e.g. moonshotai/kimi-k3). \(OpenRouterPresets.typedModelHelp)")
        let hint = selection.choice.isEmpty ? "Enter keeps \(selection.current ?? "")" : selection.choice
        var model = ""
        while model.isEmpty {
            let pick = WizardIO.ask("Choose 1–\(presets.count + 1) [\(hint)]", default: selection.choice, io: io)
            if pick.isEmpty, let current = selection.current {
                model = current
            } else if let n = Int(pick), n >= 1, n <= presets.count {
                model = presets[n - 1].id
            } else if Int(pick) == presets.count + 1 {
                while model.isEmpty {
                    let typed = WizardIO.askModelID(default: selection.other, io: io)
                    if CredentialCatalog.unsafeModelInput(typed, store: snapshot) {
                        io.say("  ✖ That looks like a key, not a model name.")
                    } else if OpenRouterPinMap.isValidModelID(typed) {
                        model = typed
                    } else {
                        io.say("  ✖ Type an OpenRouter model id such as vendor/model.")
                    }
                }
            } else {
                io.say("  ✖ Type a number from 1 to \(presets.count + 1).")
            }
        }
        let key = await WizardIO.askSecretValidated(
            "OpenRouter API key",
            current: KeychainHelper.load(key: KeychainHelper.openRouterApiKeyKey),
            io: io, probe: { await probe($0, model) }
        )
        // Presets all accept images; another model asks.
        let textOnly = Self.typedIsPreset(model) ? false : !WizardIO.askYesNo("Can this model see images (vision)?", default: true, io: io)
        if textOnly {
            io.say("""
              ⚠ Text-only model: images and scanned PDFs will need the OCR
                preprocessor, which runs on your OpenAI key or, without one,
                on your OpenRouter key.
            """)
        }
        // The host list is read now, outside any lock; the model and the
        // pin then commit in one locked write, checked against the basis
        // read BEFORE the listing (an older listing never releases a newer
        // choice, §13.2).
        let listing: OpenRouterProviderPin.HostListing?
        let before = KeychainHelper.loadSnapshot()
        let listingBasis = OpenRouterPinMap.RoutingBasis.of(before)
        do {
            listing = try await OpenRouterProviderPin.listingIfNeeded(store: before, newModel: model,
                                                                      apiKey: key, presetHostPin: true)
        } catch {
            io.say("  ✖ Cancelled — nothing saved.")
            return false
        }
        let outcome: OpenRouterProviderPin.PinOutcome
        do {
            outcome = try OpenRouterProviderPin.saveOpenRouterProfile(apiKey: key, model: model, effort: "high", textOnly: textOnly,
                                                                     listing: listing, presetHostPin: true, activate: false,
                                                                     listingBasis: listingBasis).outcome
        } catch let refusal as OpenRouterProviderPin.PendingLegacyRefusal {
            io.say("  ✖ \(refusal.localizedDescription)")
            return false
        } catch let stale as OpenRouterProviderPin.StaleBasis {
            io.say("  ✖ \(stale.reason) — nothing saved. Run setup again.")
            return false
        } catch is CancellationError {
            io.say("  ✖ Cancelled — nothing saved.")
            return false
        } catch {
            reportFatalSaveFailure(error)
        }
        io.say("  ✔ OpenRouter: \(model)")
        if let line = outcome.terminalLine { io.say(line) }
        return true
    }

    /// Returns true when the profile was saved.
    private func configureOpenAIResponses() async -> Bool {
        let model = WizardIO.askNonEmpty("OpenAI model ID")
        let key = await WizardIO.askSecretValidated("OpenAI Platform API key",
            current: KeychainHelper.load(key: ProviderProfiles.openaiApiKeyKey),
            probe: { await Probes.responses(baseURL: "https://api.openai.com/v1", apiKey: $0, model: model) })
        let textOnly = !WizardIO.askYesNo("Can this model see images (vision)?", default: true)
        saveProfile(.openai, apiKey: key, baseURL: nil, model: model, effort: nil, textOnly: textOnly)
        return true
    }

    private func configureCustomEndpoint() async -> Bool {
        let baseURL = WizardIO.askNonEmpty("Base URL (e.g. https://api.example.com/v1)")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let model = WizardIO.askNonEmpty("Model ID (as the endpoint expects it)")
        let protocolChoice: ProviderWireProtocol = WizardIO.askYesNo(
            "Use the Responses protocol? (No uses Chat Completions)",
            default: ProviderProfiles.wireProtocol(.custom) == .responses) ? .responses : .chatCompletions
        print("This provider needs an API key — for a keyless local server use the Local option instead.")
        let key = await WizardIO.askSecretValidated(
            "API key",
            current: {
                let saved = KeychainHelper.loadSnapshot()
                return ProviderAccounts.same(saved[ProviderProfiles.customBaseURLKey], baseURL)
                    ? saved[ProviderProfiles.customApiKeyKey] : nil
            }(),
            probe: { key in
                if protocolChoice == .responses { return await Probes.responses(baseURL: baseURL, apiKey: key, model: model) }
                return await Probes.chatCompletion(baseURL: baseURL, apiKey: key, model: model)
            }
        )
        // With several assistants a save checks a new address. Say so here,
        // because a failed save ends the whole setup.
        let saved = KeychainHelper.loadSnapshot()
        if ProviderAccounts.enabled, !ProviderServers.keySafe(baseURL),
           !(ProviderAccounts.same(saved[ProviderProfiles.customBaseURLKey], baseURL)
             && ProviderAccounts.same(saved[ProviderProfiles.customApiKeyKey], key)) {
            print("  ✖ \(ProviderAccounts.unsafeAddress)")
            return false
        }
        let textOnly = !WizardIO.askYesNo("Can this model see images (vision)?", default: true)
        if textOnly { printTextOnlyWarning() }
        saveProfile(.custom, apiKey: key, baseURL: baseURL, model: model,
                    effort: protocolChoice == .responses ? nil : "high", textOnly: textOnly, wireProtocol: protocolChoice)
        print("  ✔ Custom endpoint: \(model) at \(baseURL)")
        return true
    }

    /// Returns true when the profile was saved.
    private func configureLocalEndpoint() async -> Bool {
        let currentURL = KeychainHelper.load(key: KeychainHelper.lmStudioBaseURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let defaultURL = currentURL.isEmpty ? "http://localhost:1234/v1" : currentURL
        let baseURL = WizardIO.ask("Base URL [\(defaultURL)]", default: defaultURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let model = WizardIO.askNonEmpty("Model ID (as the server expects it)")

        print("  probing endpoint…", terminator: " ")
        if let failure = await Probes.chatCompletion(baseURL: baseURL, apiKey: nil, model: model) {
            print("✖ \(failure)")
            guard WizardIO.askYesNo("Save anyway?", default: false) else {
                print("  Not saved — run this section again when the server is reachable.")
                return false
            }
        } else {
            print("✔")
        }
        let textOnly = !WizardIO.askYesNo("Can this model see images (vision)?", default: true)
        if textOnly { printTextOnlyWarning() }
        saveProfile(.local, apiKey: nil, baseURL: baseURL, model: model,
                    effort: nil, textOnly: textOnly)
        print("  ✔ Local server: \(model) at \(baseURL)")
        return true
    }

    private func printTextOnlyWarning() {
        print("""
          ⚠ Text-only model: images and scanned PDFs will need the OCR
            preprocessor, which runs on your OpenAI key or, without one,
            on your OpenRouter key.
        """)
    }

    /// saveProfile with the wizard's fail-fast persistence contract.
    private func saveProfile(
        _ profile: ProviderProfiles.Profile,
        apiKey: String?,
        baseURL: String?,
        model: String,
        effort: String?,
        textOnly: Bool,
        wireProtocol: ProviderWireProtocol? = nil
    ) {
        do {
            try ProviderProfiles.saveProfile(profile, apiKey: apiKey, baseURL: baseURL,
                                             model: model, effort: effort, textOnly: textOnly, wireProtocol: wireProtocol)
        } catch {
            reportFatalSaveFailure(error)
        }
    }

    // MARK: Step 2 — OpenAI

    /// How step 2 asks for the OpenAI key (0.2.76, follow-up 19). It is
    /// needed only where web pages are read with it; with the OpenRouter or
    /// the ChatGPT subscription follow it is optional, and a saved OpenRouter
    /// key serves voice, images and OCR (MediaRouting). An existing OpenAI
    /// key keeps priority and is asked as before.
    enum OpenAIStepMode: Equatable { case required, optionalOpenRouterLane, optionalChatGPT(openRouterKey: Bool) }

    nonisolated static func openAIStepMode(stored: [String: String]) -> OpenAIStepMode {
        guard (stored[KeychainHelper.openAITranscriptionApiKeyKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .required }
        if WebSearchBackend.followsOpenRouter(stored: stored) { return .optionalOpenRouterLane }
        if WebSearchBackend.followsSubscription(stored: stored) {
            return .optionalChatGPT(openRouterKey: MediaRouting.servesMedia(stored: stored))
        }
        return .required
    }

    /// What serves voice, images and OCR on these settings, one line each
    /// (MediaRouting: the transcription route, the image backend that has
    /// its key, the OCR route), for the ChatGPT texts of step 2.
    nonisolated static func mediaRouteLines(stored: [String: String]) -> String {
        let voice = MediaRouting.transcription(stored: stored).viaOpenRouter
            ? "voice message transcription: gpt-transcribe via OpenRouter"
            : (MediaRouting.transcription(stored: stored).key.isEmpty ? "voice message transcription: off" : "voice message transcription: OpenAI")
        let image: String
        switch MediaRouting.servedImageBackend(stored: stored) {
        case .openRouter?: image = "image generation: GPT Image 2.5 via OpenRouter"
        case .gemini?: image = "image generation: Gemini, with your Google key"
        case .openAI?: image = "image generation: OpenAI"
        case nil: image = "image generation: off"
        }
        let ocr: String
        switch MediaRouting.ocrRoute(stored: stored) {
        case .openRouter?: ocr = "OCR of scanned documents: GPT-6 Luna via OpenRouter"
        case .openAI?: ocr = "OCR of scanned documents: OpenAI"
        case nil: ocr = "OCR of scanned documents: off"
        }
        return [voice, image, ocr].map { "  • " + $0 }.joined(separator: "\n")
    }

    /// The OCR route in the summary (MediaRouting.ocrRoute).
    nonisolated static func ocrSummary(stored: [String: String]) -> String {
        switch MediaRouting.ocrRoute(stored: stored) {
        case .openAI: return "OCR via OpenAI"
        case .openRouter: return "OCR via OpenRouter"
        case nil: return "OCR: no key"
        }
    }

    private func stepOpenAI() async {
        switch Self.openAIStepMode(stored: KeychainHelper.loadSnapshot()) {
        case .required:
            break
        case .optionalOpenRouterLane:
            print("""
            With OpenRouter as your main provider, your OpenRouter key also covers:
              • web page reading for research (GPT-6 Luna via OpenRouter)
              • voice message transcription (gpt-transcribe via OpenRouter)
              • image generation (GPT Image 2.5 via OpenRouter)
              • OCR of scanned documents (GPT-6 Luna via OpenRouter)
            An OpenAI API key is optional: if you add one, Briglia uses OpenAI for these instead.
            """)
            guard WizardIO.askYesNo("Add an OpenAI API key anyway?", default: false) else {
                print("  ✔ Voice, images and OCR will go through OpenRouter")
                return
            }
        case .optionalChatGPT(let openRouterKey):
            let routes = Self.mediaRouteLines(stored: KeychainHelper.loadSnapshot())
            if openRouterKey {
                print("""
                With ChatGPT as your main provider, web pages are read with your subscription.
                Without an OpenAI key:
                \(routes)
                An OpenAI API key is optional: if you add one, Briglia uses OpenAI for these instead.
                """)
                guard WizardIO.askYesNo("Add an OpenAI API key anyway?", default: false) else {
                    print("  ✔ No OpenAI key: voice, images and OCR as above")
                    return
                }
            } else {
                print("""
                With ChatGPT as your main provider, web pages are read with your subscription.
                Voice message transcription, image generation and OCR are optional. They need
                an OpenRouter key (add OpenRouter in step 1 without switching to it, or later in
                briglia menu) or an OpenAI API key. Without an OpenAI key:
                \(routes)
                """)
                guard WizardIO.askYesNo("Add an OpenAI API key now?", default: false) else {
                    print("  ✔ No OpenAI key: voice, images and OCR as above")
                    return
                }
            }
        }
        print("""
        One OpenAI API key powers four things:
          • web page reading for research (the research itself runs on your main model)
          • voice message transcription (gpt-transcribe)
          • image generation (GPT Image 2.5)
          • OCR of scanned documents
        Create a key at https://platform.openai.com/api-keys
        """)
        let key = await WizardIO.askSecretValidated(
            "OpenAI API key",
            current: KeychainHelper.load(key: KeychainHelper.openAITranscriptionApiKeyKey),
            probe: { await Probes.openAI(apiKey: $0) }
        )

        save(WebSearchBackend.secretsSelectionKey, WebSearchBackend.openai.rawValue)
        WebSearchBackend.mirrorSelection(WebSearchBackend.openai.rawValue)
        save(KeychainHelper.webSearchOpenAIApiKeyKey, key)
        save(KeychainHelper.voiceTranscriptionProviderKey, VoiceTranscriptionProvider.openAI.rawValue)
        save(KeychainHelper.openAITranscriptionApiKeyKey, key)
        save(KeychainHelper.imageGenerationProviderKey, ImageGenerationProvider.openAI.rawValue)
        save(KeychainHelper.openAIImageApiKeyKey, key)
        save(KeychainHelper.visionPreprocessorBackendKey, "openai")
        print("  ✔ OpenAI configured for research, voice, images and OCR")
    }

    // MARK: Steps 3–4 — Serper & Jina

    // Both optional (KEYLESS_WEB plan A.8): Enter skips; Briglia then uses
    // the free keyless services.
    private func stepSerper() async {
        print("Briglia can search the web for free with Parallel — no account needed. Searches go to Parallel and may be used to train their models.")
        print("For more private, better search, add a Serper.dev key (free tier: 2,500 queries — https://serper.dev). Press Enter to skip.")
        guard let key = await WizardIO.askSecretValidated(
            "Serper API key (optional)",
            current: KeychainHelper.load(key: KeychainHelper.serperApiKeyKey),
            optional: true,
            probe: { await Probes.serper(apiKey: $0) }
        ) else {
            print("  ✔ Web search: free (Parallel, no key)")
            return
        }
        save(KeychainHelper.serperApiKeyKey, key)
        print("  ✔ Web search enabled")
    }

    private func stepJina() async {
        print("Briglia reads web pages for free with Jina. For more reliable, better page reading, add a Jina.ai key (free tier available — https://jina.ai/reader). Press Enter to skip.")
        guard let key = await WizardIO.askSecretValidated(
            "Jina API key (optional)",
            current: KeychainHelper.load(key: KeychainHelper.jinaApiKeyKey),
            optional: true,
            probe: { await Probes.jina(apiKey: $0) }
        ) else {
            print("  ✔ Page reading: Jina without a key")
            return
        }
        save(KeychainHelper.jinaApiKeyKey, key)
        print("  ✔ Page reading enabled")
    }

    // MARK: Step 5 — name

    /// The first assistant of a new installation. Enter twice keeps Bree.
    static func askAssistant(io: WizardIO.Terminal = .init()) -> (name: String, character: AssistantCharacter) {
        let animals: [AssistantCharacter: String] = [.bree: "pony", .ginger: "fox", .tofu: "rabbit", .domino: "panda",
                                                     .rigatoni: "kitten", .hugo: "elephant", .mango: "duckling", .verdi: "turtle"]
        let all = AssistantCharacter.allCases
        io.say("Choose your assistant. You can change the character and the name later.")
        for (index, character) in all.enumerated() {
            io.say("  \(index + 1). \(character.suggestedName) (\(animals[character] ?? ""))")
        }
        var character: AssistantCharacter?
        while character == nil {
            let answer = WizardIO.ask("Character [1]", default: "1", io: io).lowercased()
            character = Int(answer).flatMap { all.indices.contains($0 - 1) ? all[$0 - 1] : nil } ?? AssistantCharacter(rawValue: answer)
            if character == nil { io.say("  Type a number from 1 to \(all.count), or press Enter for Bree.") }
        }
        let suggested = (character ?? .bree).suggestedName
        while true {
            let checked = AssistantName.validate(WizardIO.ask("Its name [\(suggested)]", default: suggested, io: io))
            if case .valid(let name) = checked { return (name, character ?? .bree) }
            io.say("  " + AssistantName.invalidMessage(checked))
        }
    }

    private func stepName() async {
        // Answers from a script were written without these two questions.
        if isatty(STDIN_FILENO) == 1, MachineDirectory().firstAssistant()?.isNew == true {
            let chosen = Self.askAssistant()
            do { try AssistantName.set(chosen.name, character: chosen.character) } catch {
                print("  ✖ \(error.localizedDescription)")
            }
        }
        let current = KeychainHelper.load(key: KeychainHelper.userNameKey) ?? ""
        let prompt = "What should \(AssistantName.current()) call you?" + (current.isEmpty ? "" : " [\(current)]")
        var name = WizardIO.ask(prompt)
        if name.isEmpty { name = current }
        if !name.isEmpty {
            save(KeychainHelper.userNameKey, name)
        }
        // A name chosen for the assistant (menu, /assistantname; §28.6 S4-P6)
        // is never reset to Bree by this step.
        let assistant = AssistantName.current()
        if AssistantProfile.isDefault, !CoordinationMode.multi,
           (KeychainHelper.load(key: KeychainHelper.assistantNameKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            save(KeychainHelper.assistantNameKey, AssistantName.defaultName)
        }
        print("  ✔ Nice to meet you\(name.isEmpty ? "" : ", \(name)")! I'm \(assistant).")
    }

    // MARK: Step 6 — permissions

    #if os(macOS)
    private func stepPermissions() async {
        // Keep-awake: Briglia holds an idle-sleep assertion while it runs
        // (chat, daemon, quick setup), so no Energy Settings change is
        // needed. Display sleep is harmless; a closed lid or a manual sleep
        // still stops it — say so, once.
        print("  ✔ Keep-awake: Briglia prevents idle system sleep while it runs (display may sleep; a closed lid or manual sleep still stops it)")

        // Full Disk Access for the hosting terminal (the CLI inherits it).
        if PermissionsService.fullDiskAccessGranted() {
            print("  ✔ Full Disk Access granted")
        } else {
            print("""
            Briglia needs Full Disk Access to work on your files. Grant it to the
            TERMINAL app you run `briglia` from (Terminal, iTerm, …):
              1. Opening System Settings → Privacy & Security → Full Disk Access…
              2. Add your terminal app and enable it.
              3. macOS asks to relaunch the terminal — do it, then run
                 `briglia setup` again; it offers to resume from this step,
                 keeping everything you already entered.
            """)
            _ = await ProcessRunner.runProcessAsync(
                executable: "/usr/bin/open",
                args: ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"],
                timeoutSeconds: 10
            )
            while !PermissionsService.fullDiskAccessGranted() {
                let answer = WizardIO.ask("Press Enter to re-check (or 's' to skip)")
                if answer.lowercased() == "s" { break }
            }
            print(PermissionsService.fullDiskAccessGranted()
                  ? "  ✔ Full Disk Access granted"
                  : "  ⚠ Skipped — Briglia will fail on protected folders until granted")
        }
    }
    #else
    private func stepPermissions() async {
        // No TCC on Linux — file access is plain Unix permissions.
        print("  ✔ Full Disk Access: not needed on Linux (ordinary file permissions apply)")

        // Ubuntu Touch suspends the whole phone on screen-off through
        // repowerd — desktop sleep settings and systemd sleep targets are
        // the wrong lever there. The keep-awake kernel wakelock is offered
        // in the background-service step instead.
        if AgentServiceSupport.isUbuntuTouch() {
            print("""
              ⚠ Ubuntu Touch: the phone suspends when the screen turns off.
                The final setup step handles this with a keep-awake service —
                nothing to do here.
            """)
            return
        }

        // Keep-awake: automatic suspend is the one thing that silently stops
        // an unattended agent. The verdict is evidence-based (plan §4.6):
        // it never infers safety from missing information, so an unknown
        // desktop says "may suspend" instead of silently passing.
        let verdict = PermissionsService.autoSuspendVerdict()
        if verdict.isOK {
            print("  ✔ \(verdict.summary)")
            return
        }
        print("""
        ⚠ This machine \(verdict.summary).
          A suspended machine stops Briglia completely — reminders, Telegram and
          background tasks all go silent.
        """)

        if case .maySuspend(let reason) = verdict, reason.hasPrefix("GNOME auto-suspend is on") {
            // GNOME with readable gsettings: offer the one-command fix.
            if WizardIO.askYesNo("Disable automatic suspend now (gsettings, no sudo needed)?", default: true) {
                if PermissionsService.disableGnomeAutoSuspend() {
                    let after = PermissionsService.autoSuspendVerdict()
                    print(after.isOK ? "  ✔ \(after.summary)" : "  ✖ still \(after.summary)")
                } else {
                    print("  ✖ gsettings write failed — disable suspend manually in your desktop's power settings.")
                }
                return
            }
        }

        print("""
          Options:
          • Desktop: disable automatic suspend in your power settings.
          • Dedicated/headless box: mask the systemd sleep targets so the
            machine can never suspend (recommended for an always-on Briglia):
              \(AutoSuspendCensus.Verdict.maskCommand)
        """)
        if WizardIO.askYesNo("Mask the systemd sleep targets now (asks for sudo)?", default: false) {
            if PermissionsService.maskLinuxSleepTargets() {
                print("  ✔ Sleep targets masked — this machine will not suspend")
            } else {
                print("  ✖ Masking failed (sudo declined?) — run the command above manually.")
            }
        } else {
            print("  ⚠ Left as-is — Briglia will stop whenever the machine suspends.")
        }
    }
    #endif

    // MARK: Step 9 (Linux) — always-on background service

    #if os(Linux)
    private func stepService() async {
        guard AssistantProfile.isExtra || TelegramConfig.reachable() else {
            print("""
              Skipped — nobody could write to Briglia in the background yet: neither
              Telegram (previous step) nor a phone is connected. Set it up later with:
                \(AssistantProfile.commandPrefix) service install
            """)
            return
        }
        if AssistantProfile.isExtra, let obstacle = AgentServiceSupport.ownServiceObstacle(MenuEnvironment.defaultLanguage()) {
            print("  " + obstacle.text)
            return
        }
        let isUT = AgentServiceSupport.isUbuntuTouch()
        if isUT {
            print("""
              Recommended on Ubuntu Touch: the Terminal app's processes are
              frozen when the screen turns off, so Briglia must run as a systemd
              service to stay reachable over Telegram.
            """)
        } else {
            print("""
              Runs `briglia daemon` as a systemd user service: starts at boot,
              restarts after crashes, keeps working after you log out.
              Ideal for a Raspberry Pi or an always-on box.
            """)
        }
        guard WizardIO.askYesNo("Install and start the service now?", default: isUT) else {
            print("  Skipped — set it up any time with: \(AssistantProfile.commandPrefix) service install")
            return
        }
        guard AssistantProfile.isDefault else {
            let language = MenuEnvironment.defaultLanguage()
            switch AgentServiceSupport.installOwnService(language) {
            case .installed: if let note = AgentServiceSupport.lingerNote(language) { print("  ⚠ " + note) }
            case .kept(let why): print("  " + why)
            case .failed(let why): if let why { print("  ✖ " + why) }
            }
            return
        }
        _ = AgentServiceSupport.installUserService()
        AgentServiceSupport.offerUbuntuTouchKeepAwake()
    }
    #endif

    // MARK: Step 7 — toolchain (optional)

    private func stepToolchain() async {
        #if os(Linux)
        // Not optional on Linux: the media pipeline (PDF reading/OCR, image
        // downscaling) runs on poppler and ImageMagick instead of PDFKit;
        // ffmpeg covers audio extraction for transcription and video work.
        let popplerOK = ["pdfinfo", "pdftotext", "pdftoppm", "pdfseparate", "pdfunite"]
            .allSatisfy { PlatformBinary.find($0) != nil }
        let magickOK = PlatformBinary.find("magick") != nil
            || (PlatformBinary.find("identify") != nil && PlatformBinary.find("convert") != nil)
        let ffmpegOK = PlatformBinary.find("ffmpeg") != nil
            && PlatformBinary.find("ffprobe") != nil
        if AgentServiceSupport.isUbuntuTouch() {
            // Ubuntu Touch: ~3 GB read-only rootfs that apt can fill and
            // OTA updates wipe. The userdata-prefix installer avoids all of
            // that (no sudo, nothing on the rootfs, survives OTA), so the
            // core trio installs AUTOMATICALLY — no question, nothing to
            // approve (the owner's decision 2026-08-29). Optional extras
            // (pandoc, LibreOffice) stay opt-in.
            if popplerOK && magickOK && ffmpegOK {
                print("  ✔ Media pipeline ready (poppler-utils + ImageMagick + ffmpeg)")
            } else {
                print("""
                  Installing Briglia's media tools (PDF reading, images, audio/video for
                  transcription) to the USERDATA partition: no sudo, the tiny
                  read-only rootfs is never touched, and they survive OS updates.
                """)
                let report = await Task.detached(priority: .userInitiated) {
                    UserdataToolchain.installSync(includePandoc: false) {
                        print("  \($0)")
                    }
                }.value
                if report.ok {
                    print("  ✔ Media toolchain ready"
                          + (report.wrappers.isEmpty ? ""
                             : " (\(report.wrappers.count) tools on userdata)"))
                } else {
                    for failure in report.failures { print("  ✖ \(failure)") }
                    print("  Retry any time with: briglia toolchain install")
                }
            }
        } else {
            // Linux Layer 1 (toolchain §3, §4.4; M3): poppler, ImageMagick,
            // ffmpeg, zip, unzip and xz, found by their programs, in one step.
            let missing = LinuxPackageMap.missingLayerOne(find: { PlatformBinary.find($0) })
            if missing.isEmpty {
                print("  ✔ Media pipeline ready (poppler-utils + ImageMagick + ffmpeg + zip/unzip/xz)")
            } else {
                let manager = ToolchainService.linuxPackageManager()
                let needed = missing.map { LinuxPackageMap.package($0, manager: manager?.name ?? "apt-get") }
                print("""
                ⚠ Briglia needs \(needed.joined(separator: ", ")) on Linux — without them
                  it cannot read PDFs, handle images, extract audio for transcription
                  or unpack its own tools.
                """)
                if let manager, WizardIO.askYesNo("Install now via \(manager.name) (asks for sudo)?", default: true) {
                    for pkg in needed {
                        print("  installing \(pkg)…")
                        if let failure = await ToolchainService.installLinuxPackage(pkg) {
                            print("  ✖ \(pkg): \(failure)")
                        } else {
                            print("  ✔ \(pkg)")
                        }
                    }
                } else {
                    print("  ⚠ Skipped — install manually: \(LinuxPackageMap.installLine(tools: missing.flatMap { LinuxPackageMap.layerOneTools[$0]?.first ?? [] }) ?? "sudo apt install " + needed.joined(separator: " "))")
                }
            }
            // Plan §31.7 (D5): once a Chromium need appeared (PDF printing or
            // the Browse fallback), its libraries and, on Ubuntu ≥ 23.10, the
            // AppArmor profile join this same step.
            #if os(Linux)
            let chromium = LinuxChromiumSystem.setupAdditions()
            if !chromium.packages.isEmpty || chromium.profile != nil {
                print("⚠ Briglia's PDF printer and built-in browser need system libraries\(chromium.profile != nil ? " and an AppArmor rule" : "") on this Linux.")
                if WizardIO.askYesNo("Install now (asks for sudo)?", default: true) {
                    for pkg in chromium.packages {
                        print("  installing \(pkg)…")
                        if let failure = await ToolchainService.installLinuxPackage(pkg) { print("  ✖ \(pkg): \(failure)") } else { print("  ✔ \(pkg)") }
                    }
                    if let text = chromium.profile {
                        if let failure = ToolchainService.installChromiumAppArmorProfile(text) { print("  ✖ AppArmor profile: \(failure)") }
                        else { print("  ✔ AppArmor profile \(LinuxChromiumSystem.profilePath(uid: getuid()))") }
                    }
                } else {
                    print("  ⚠ Skipped — \(LinuxChromiumSystem.sandboxUserAction())")
                }
            }
            #endif
        }
        #endif
        await configureEmailCalendar()
        print("""
        Optional helpers for documents and media (PDF/DOCX/XLSX generation,
        video editing). Briglia works without them; install now or any time later.
        """)
        guard WizardIO.askYesNo("Check the toolchain now?", default: false) else {
            print("  Skipped.")
            return
        }
        if PythonPack.applies() {
            // Toolchain §4.2: Briglia's own Python (no Homebrew, no password).
            if PythonPack.readySelection() == nil {
                let mb = (PackPinTable.compiled.platform.flatMap { PackPinTable.compiled.pin(PythonPack.id)?.platform($0) }?
                    .artifacts.reduce(Int64(0)) { $0 + $1.size } ?? 0) / 1_000_000
                print("  Installing Briglia's own Python (about \(mb) MB download)…")
                if case .failed(let why) = await PythonPack.installForSetup(progress: { print("    \($0)") }) { print("  ✖ \(why)") }
            }
        } else {
            #if os(macOS)
            await offerPythonBootstrap()
            #endif
        }
        // Toolchain M3: Briglia's own Layer-1 and setup packs (macOS: ffmpeg
        // with its fonts, ripgrep), no Homebrew and no password.
        for pack in ToolchainService.setupPacksMissing() {
            print("  Installing Briglia's \(pack)…", terminator: " ")
            if let failure = await ToolchainService.installPack(pack) { print("✖ \(failure)") } else { print("✔") }
        }
        guard let report = ToolchainService.runDoctor() else {
            #if os(macOS)
            // A failed Python bootstrap already printed its precise reason.
            if PythonRuntime.homebrewAttemptFailure == nil {
                print("  ⚠ python3 not found — install Xcode Command Line Tools or Homebrew python first.")
            }
            #else
            print("  ⚠ python3 not found — install it first, e.g. sudo apt install python3 python3-pip.")
            #endif
            return
        }
        for entry in report.present { print("  ✔ \(ToolchainService.displayName(for: entry))") }
        for entry in report.missing where !entry.firstUse { print("  ✖ \(ToolchainService.displayName(for: entry)) — \(entry.impact)") }
        for entry in report.missing where entry.firstUse { print("  · \(ToolchainService.displayName(for: entry)) — installed on first use") }
        let installable = ToolchainService.uniqueInstallTargets(report.missing.filter { ToolchainService.autoInstallable($0) })
        if !installable.isEmpty,
           WizardIO.askYesNo("Install the \(installable.count) missing item(s) automatically?", default: true) {
            for entry in installable {
                print("  installing \(ToolchainService.displayName(for: entry))…", terminator: " ")
                if let failure = await ToolchainService.install(entry, pipBreakSystemPackages: true) {
                    print("✖ \(failure)")
                } else {
                    print("✔")
                }
            }
        }
        // A system LibreOffice is no longer a setup item (toolchain plan
        // §33.6): the skills use Briglia's own, installed on first use.
    }

    #if os(macOS)
    /// The formula to offer before the tools check (owner, 2026-11-10; Codex
    /// plan review r1): the check itself needs a working Python 3 and there
    /// is none anywhere, no usable 3.11–3.<max> either, and Homebrew can
    /// install one from this terminal. nil = nothing to offer.
    nonisolated static func pythonBootstrapOffer(workingPython: String?, canInstall: Bool, formulaNeeded: () -> String?) -> String? {
        guard workingPython == nil, canInstall else { return nil }
        return formulaNeeded()
    }

    /// What the bootstrap reports once the user said yes and the attempt is
    /// claimed (pure apart from the closures; Codex plan review r2 note 1): a
    /// failed brew gives its explanation; brew succeeding while no working
    /// Python 3 appears gives the precise reason (with the not-linked hint),
    /// also kept for this process's later calls.
    nonisolated static func pythonBootstrapLines(formula: String, install: () async -> String?,
                                                 workingPythonAfter: () -> String?, kegHint: () -> String) async -> [String] {
        if let why = await install() { return ["  ✖ \(why)"] }
        if workingPythonAfter() != nil { return ["  ✔ \(formula) installed"] }
        let why = "Homebrew installed \(formula), but still no working Python 3 for the tools check" + kegHint()
            + " — fix that, then run the toolchain step again"
        PythonRuntime.recordHomebrewAttemptFailure(why)
        return ["  ✖ \(why)"]
    }

    private func offerPythonBootstrap() async {
        guard let formula = Self.pythonBootstrapOffer(workingPython: ToolchainService.python3Path(),
                                                     canInstall: PythonRuntime.canInstallPythonInteractively(),
                                                     formulaNeeded: { PythonRuntime.homebrewPythonFormulaNeededBlocking() }),
              WizardIO.askYesNo("No working Python 3 was found, and the tools check needs one. Install Homebrew's \(formula) now?", default: true),
              PythonRuntime.claimHomebrewAttempt() else { return }
        let lines = await Self.pythonBootstrapLines(formula: formula,
                                                    install: { await PythonRuntime.installHomebrewPythonOnce(progress: { print("  \($0)") }) },
                                                    workingPythonAfter: { ToolchainService.python3Path() },
                                                    kegHint: { PythonRuntime.homebrewKegHint() })
        for line in lines { print(line) }
    }
    #endif

    /// Optional email + calendar: AgentMail (dedicated agent inbox + Briglia's
    /// local calendar) or none (the default — no email/calendar context,
    /// polling, or tool). Google email via gws was removed on 2026-10-24.
    private func configureEmailCalendar() async {
        let current = EmailCalendarProvider.current
        print("""

        Email & calendar (optional). Briglia can watch an inbox (new-mail alerts,
        unread snapshot in its context) and keep a calendar (daily agenda).
          1) AgentMail — a dedicated inbox for Briglia (recommended, easy):
             sign up at https://agentmail.to, create an inbox + API key,
             paste the key here. Includes Briglia's own calendar tool.
          2) None — no email or calendar context.
          Current: \(current.displayName)
        """)
        let defaultChoice: String
        switch current {
        case .agentmail: defaultChoice = "1"
        case .none: defaultChoice = "2"
        }
        var choice = ""
        while true {
            choice = WizardIO.ask("Choose [1/2]", default: defaultChoice)
            if ["1", "2"].contains(choice) { break }
            print("  Enter 1 or 2.")
        }
        switch choice {
        case "1":
            await configureAgentMail()
        default:
            save(KeychainHelper.emailCalendarProviderKey, EmailCalendarProvider.none.rawValue)
            if current != .none {
                print("  ✔ email/calendar disabled — takes effect the next time Briglia starts")
            } else {
                print("  ✔ no email/calendar — enable any time by rerunning `briglia setup`")
            }
        }
    }

    private func configureAgentMail() async {
        print("""
          AgentMail gives Briglia its own inbox. If you don't have a key yet:
          https://agentmail.to → create an inbox → API keys → create one.
        """)
        let key = await WizardIO.askSecretValidated(
            "AgentMail API key",
            current: KeychainHelper.load(key: KeychainHelper.agentMailApiKeyKey),
            probe: { await AgentMailService.probeKey($0).failure }
        )
        // Re-probe once to capture the inbox address (cheap; also covers the
        // Enter-keeps-saved-key path, which skips the probe).
        let (failure, inboxes) = await AgentMailService.probeKey(key)
        if let failure {
            print("  ⚠ could not list inboxes right now (\(failure)) — continuing; Briglia retries at runtime")
        }
        save(KeychainHelper.agentMailApiKeyKey, key)
        if let inbox = inboxes.first {
            // One inbox per assistant (MULTI_ASSISTANT_PLAN §5.6, D9).
            do {
                try IdentityChange.apply(kind: .inbox, rawValue: inbox) {
                    try KeychainHelper.save(key: KeychainHelper.agentMailInboxAddressKey, value: inbox)
                }
                print("  ✔ Briglia's inbox: \(inbox)")
            } catch let refusal as IdentityChange.Refusal {
                print("  ✖ \(refusal)")
            } catch let refusal as AssistantRegistry.RegistryError {
                print("  ✖ \(refusal)")
            } catch {
                reportFatalSaveFailure(error)
            }
        }
        save(KeychainHelper.emailCalendarProviderKey, EmailCalendarProvider.agentmail.rawValue)

        if AgentMailService.agentMailBrokerInstalled() {
            print("  ✔ agentmail CLI already installed for Briglia")
        } else {
            // Briglia's private copy (security plan v24 §7.8.1): installed
            // under ~/.local/share/briglia/runtime/agentmail and reached
            // through Briglia's own wrapper; nothing in ~/.local/bin is
            // written, replaced or removed.
            if WizardIO.askYesNo("Install the agentmail CLI (~5 MB, lets Briglia read/send email)?", default: true) {
                if let installFailure = await AgentMailService.installAgentMailBinary(progress: { print("  \($0)") }) {
                    print("  ✖ agentmail CLI install failed: \(installFailure)")
                    print("    Inbox alerts and context still work (Briglia polls the API directly);")
                    print("    rerun `briglia setup` later to retry the CLI install.")
                } else {
                    print("  ✔ agentmail CLI \(AgentMailService.pinnedVersion) installed for Briglia (private copy, key broker)")
                }
            } else {
                print("  Skipped the CLI — inbox alerts and context still work; Briglia can use the REST API via curl for actions.")
            }
        }
        for note in AgentMailService.legacyFindings() { print("  note: \(note)") }
        print("  ✔ AgentMail + calendar configured — activates the next time Briglia starts")
    }

    // MARK: Step 8 — Telegram (optional)

    private func stepTelegram() async {
        if TelegramConfig.isConfigured {
            guard WizardIO.askYesNo("Telegram is already configured — change it?", default: false) else {
                print("  ✔ keeping the current Telegram bot")
                return
            }
        }
        print("""
        Optional: talk to Briglia from your phone via a Telegram bot, and run
        `briglia daemon` for a headless always-on Briglia.
          1. In Telegram, message @BotFather → /newbot → copy the token.
          2. Message @userinfobot to get your numeric chat ID.
        """)
        guard WizardIO.askYesNo("Set up Telegram now?", default: false) else {
            print("  Skipped — rerun `briglia setup` any time to add it.")
            return
        }
        let token = await WizardIO.askSecretValidated(
            "Bot token",
            current: KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey),
            probe: { await Probes.telegram(token: $0) }
        )
        var chatId = ""
        let currentChatId = KeychainHelper.load(key: KeychainHelper.telegramChatIdKey) ?? ""
        while true {
            let prompt = currentChatId.isEmpty
                ? "Your numeric chat ID"
                : "Your numeric chat ID [\(currentChatId)]"
            chatId = WizardIO.ask(prompt, default: currentChatId.isEmpty ? nil : currentChatId)
            if chatId.isEmpty {
                print("  A value is required.")
                continue
            }
            switch TelegramPairing.parseChatId(chatId) {
            case .success:
                break
            case .failure(.notNumeric):
                print("  ✖ A Telegram chat ID is a number (e.g. 164130…). Letters mean it's a username — use @userinfobot.")
                continue
            case .failure(.notPrivate):
                print("  ✖ \(TelegramPairing.privateChatExplanation)")
                continue
            }
            break
        }
        do {
            try IdentityChange.apply(kind: .bot, rawValue: token) {
                try KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: token,
                                              KeychainHelper.telegramChatIdKey: chatId])
            }
        } catch let refusal as IdentityChange.Refusal {
            print("  ✖ \(refusal)")
            return
        } catch let refusal as AssistantRegistry.RegistryError {
            print("  ✖ \(refusal)")
            return
        } catch {
            reportFatalSaveFailure(error)
        }
        print("  ✔ Telegram connected — messages to your bot reach Briglia while `briglia` or `briglia daemon` is running")
    }

    // MARK: Summary + helpers

    private func printSummary() { Self.printSummaryStatic() }

    nonisolated static func printSummaryStatic() {
        func mask(_ key: String) -> String {
            guard let value = KeychainHelper.load(key: key), !value.isEmpty else { return "—" }
            return WizardIO.masked(value)
        }
        ProviderProfiles.ensureMigrated()
        let telegram = TelegramConfig.isConfigured ? "configured" : "not configured"
        let providerLines = ProviderProfiles.statusLines()
            .map { "  \($0)" }
            .joined(separator: "\n")
        print("""

        ── Current configuration ─────────────────────────────────
        \(providerLines)
          Text-only mode  \(KeychainHelper.load(key: KeychainHelper.textOnlyModelEnabledKey) == "true" ? "on (\(Self.ocrSummary(stored: KeychainHelper.loadSnapshot())))" : "off (native vision)")
          OpenAI key      \(mask(KeychainHelper.openAITranscriptionApiKeyKey))
          Serper key      \(mask(KeychainHelper.serperApiKeyKey))
          Jina key        \(mask(KeychainHelper.jinaApiKeyKey))
          Your name       \(KeychainHelper.load(key: KeychainHelper.userNameKey) ?? "—")
          Email/calendar  \(EmailCalendarProvider.current.displayName)\(EmailCalendarProvider.current == .agentmail && !EmailCalendarProvider.agentMailInboxAddress.isEmpty ? " (\(EmailCalendarProvider.agentMailInboxAddress))" : "")
          Telegram        \(telegram)
          Data            \(StoragePaths.dataRootDisplay)   Config: \(StoragePaths.configRootDisplay)
        """)
    }

    /// A save that fails means NOTHING can persist (read-only config dir,
    /// full disk) — every later step would silently produce a broken install
    /// that only surfaces after restart. Fail fast and loudly instead.
    private func save(_ key: String, _ value: String) {
        do {
            try KeychainHelper.save(key: key, value: value)
        } catch {
            reportFatalSaveFailure(error)
        }
    }

    private func reportFatalSaveFailure(_ error: Error) -> Never {
        print("""

        ✖ Could not write configuration to \(StoragePaths.configRootDisplay)/secrets.json:
          \(error.localizedDescription)
          Fix the directory permissions (or free disk space) and run `briglia setup` again.
          Nothing from this run was saved.
        """)
        Foundation.exit(1)
    }
}

/// The OpenCode Go catalog (carried over from Ada.app's onboarding, where it
/// lived in OnboardingView).
enum OpenCodeGo {
    static let baseURL = "https://opencode.ai/zen/go/v1"
    /// Default since 2026-08-31 (was kimi-k2.6). The wizard's "Model [1]"
    /// default is choices[0], so the default model MUST stay first in the list.
    static let defaultModel = "glm-5.3-flash"
    /// Key-probe fallbacks when the default model's upstream is down
    /// (observed live 2026-08-17: kimi-k2.6 503 while the rest served fine).
    /// Different upstream providers on purpose (Moonshot, MiniMax — neither is
    /// Zhipu like the default); excludes the China-gated one.
    static let probeFallbacks = ["kimi-k2.6", "minimax-m3"]
    /// Ids OpenCode still serves under a name that has since been renamed.
    /// Installs that selected the model before the rename keep the old id
    /// stored; resolve it for catalog lookups (vision state) and doctor hints.
    static let legacyAliases: [String: String] = [
        // v0.2.17 catalog id → models.dev canonical id (renamed 2026-09-10).
        "deepseek-flash": "deepseek-v4.1-flash",
    ]
    /// Which Go models Briglia talks the Responses API to (v0.2.31).
    /// OpenCode's own client picks the transport per model from models.dev
    /// (a per-model `provider.npm` override → native OpenAI SDK → Responses);
    /// Briglia carries no catalog fetch, so the rule is the id family: every
    /// `gpt-*` id except the open-weights `gpt-oss-*` line, which gateways
    /// serve over chat completions. Legacy aliases resolve first. Everything
    /// else on the Go gateway (GLM, Kimi, DeepSeek, Qwen, MiniMax) stays on
    /// chat completions with the reasoning_content contract.
    static func usesResponses(_ model: String) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canonical = (legacyAliases[trimmed] ?? trimmed).lowercased()
        return canonical.hasPrefix("gpt-") && !canonical.hasPrefix("gpt-oss")
    }
    /// Request-time effort adaptation for one effective Go model (Codex R1,
    /// 2026-09-21). The OpenCode profile stores ONE reasoning effort while its
    /// models split across two transports with different vocabularies, so
    /// every request — main, cheap lane, archive/description work — resolves
    /// the stored value against the model it is about to hit instead of
    /// letting the adapter refuse it (a Luna lane under a GLM main on
    /// `minimal`, an upgraded Luna profile that kept `minimal`, a GLM lane
    /// under a Luna main on `none`). Responses models: an accepted value is
    /// returned untouched, `minimal → low`, `max → xhigh` where that list has
    /// no max, anything else dropped (endpoint default). Chat-completions
    /// models: `none` (a Responses-only value) dropped, everything else
    /// returned untouched for the existing per-model normalizers. Stored
    /// settings are never rewritten here; `/model` does that visibly.
    static func compatibleEffort(_ effort: String?, for model: String) -> String? {
        guard let effort, !effort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let raw = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard usesResponses(model) else { return raw == "none" ? nil : effort }
        let lowered = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = ResponsesAdapter.allowedEfforts(model: legacyAliases[lowered] ?? lowered)
        if allowed.contains(raw) { return effort }
        switch raw {
        case "minimal": return "low"
        case "max": return allowed.contains("xhigh") ? "xhigh" : nil
        default: return nil
        }
    }
    /// Capability entry for an id — curated OR retired — following legacy
    /// aliases (case-insensitive). This is the lookup for anything typed or
    /// stored: `/model <id>` (vision state + canonical id), the vision-lane
    /// refusal in `/subagentmodels`, setup-api `text_only` inference and the
    /// doctor's alias nudge. Pickers render `choices` only (Codex R2,
    /// 2026-09-19: retiring an entry from the picker must not lose what
    /// Briglia knows about the model).
    static func catalogEntry(for id: String) -> (id: String, label: String, textOnly: Bool)? {
        let lowered = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canonical = legacyAliases[lowered] ?? lowered
        return known.first(where: { $0.id.lowercased() == canonical })
    }
    /// Every model Briglia has verified on the Go gateway: the curated
    /// picker plus the retired entries. Never rendered as a menu.
    static var known: [(id: String, label: String, textOnly: Bool)] { choices + retired }
    /// Retired from the picker on 2026-09-19 (owner) but still served by the
    /// gateway and still fully recognized when typed or already stored. The
    /// capability facts are the ones verified when they were curated.
    static let retired: [(id: String, label: String, textOnly: Bool)] = [
        // Zhipu — text-only sibling of the default; images rejected
        // (verified 2026-08-14).
        ("glm-5.3", "GLM 5.3", true),
        // DeepSeek V4 — text-only (images rejected, verified 2026-08-05).
        ("deepseek-v4-pro", "DeepSeek V4 Pro", true),
        // Hosted only in China (RegionError without the workspace opt-in).
        ("deepseek-v4-flash", "DeepSeek V4 Flash (requires China opt-in)", true),
        // Full vision through the Go gateway (verified 2026-08-22).
        ("deepseek-v4-flash-vision-exp", "DeepSeek V4 Flash Vision (experimental)", false),
    ]
    /// Curated picker order (owner, 2026-09-19): the default first (the
    /// wizard's "Model [1]" and the UT app's preselection read choices[0]),
    /// then one block per upstream company, newest version first inside a
    /// block. The Telegram /model buttons, the /model text listing, the
    /// setup-api `opencode_catalog` and the Quick Setup page all render this
    /// array in order, so the grouping lives here only.
    /// Retired from the picker on 2026-09-19 (owner): see `retired`. They
    /// stay selectable by typing the id into /model with their verified
    /// vision state (`catalogEntry(for:)` searches `known`), the reasoning
    /// predicates in OpenRouterService still recognize them, and installs
    /// that keep one stored are untouched (the picker is display only).
    static let choices: [(id: String, label: String, textOnly: Bool)] = [
        // Zhipu — the default. Multimodal sibling of GLM 5.3 with the same
        // reasoning contract: reasoning_content on plain + tool-call turns,
        // replay accepted, implicit prefix caching, reasoning_tokens/
        // cached_tokens in usage, effort restricted to low/high/max.
        // Briglia's 5.3 effort remap and thinking-flag omission match on the
        // "glm-5.3" substring, so both apply automatically. Full vision
        // through the Go gateway (data-URL image parts, layout-describe
        // verified) — verified 2026-08-26.
        ("glm-5.3-flash", "GLM 5.3 Flash", false),
        // Moonshot, newest first.
        ("kimi-k3", "Kimi K3", false),
        ("kimi-k2.7-code", "Kimi K2.7 Code", false),
        ("kimi-k2.6", "Kimi K2.6", false),
        // DeepSeek — only V4.1 Flash is curated (models.dev opencode-go,
        // released 2026-09-10). It first appeared as the unversioned
        // "deepseek-flash"; models.dev renamed the entry to
        // "deepseek-v4.1-flash" later the same day and the gateway serves
        // both ids (verified: same prompt_tokens, reasoning and vision on
        // both). Installs that picked the model before the rename keep
        // "deepseek-flash" stored; the reasoning predicates still recognize
        // it and `briglia doctor` nudges them to re-select. Verified live
        // 2026-09-10 side by side with deepseek-v4-flash-vision-exp:
        // reasoning_content on plain and tool-call turns, replay with/
        // without reasoning_content accepted, all six effort levels
        // unchanged, thinking:{enabled} honored, prefix caching
        // (cached_tokens), full vision through data-URL image parts,
        // reasoning_tokens in usage. $0.15/$0.60 per M tokens, 1M context.
        // Region gating: since 2026-09-15 every DeepSeek id on the Go
        // gateway returns RegionError unless the workspace has the
        // "Chinese models" opt-in.
        ("deepseek-v4.1-flash", "DeepSeek V4.1 Flash", false),
        // Alibaba. Full vision through the Go gateway (unlike Luna),
        // reasoning_content on plain and tool-call turns, replay with/
        // without reasoning, all effort levels accepted unchanged,
        // long-prefix implicit caching — verified 2026-08-11.
        ("qwen3.8-max", "Qwen 3.8 Max", false),
        // Xiaomi, newest first (models.dev opencode-go, released 2026-09-22;
        // served on the Go gateway from 2026-09-21). Verified live 2026-09-21
        // on both ids: reasoning_content on plain and tool-call turns, replay
        // with/without reasoning accepted and READ (own-altered-code, in-turn
        // and across turns), effort low/medium/high only (the MiMo remap in
        // OpenRouterService folds the rest), thinking:{enabled|disabled}
        // honored, prefix caching (cached_tokens), full vision through
        // data-URL image parts, reasoning_tokens in usage; 1M context. A
        // multi-tool loop under Briglia's real prompt + 25 schemas (bug fix,
        // parallel reads, 9–13-round audit with reasoning replayed) passed
        // 9/9 on each with no textual tool-call imitations. Pro $0.435/$0.87,
        // Flash $0.14/$0.28 per M tokens. The Go gateway also keeps a
        // server-side copy of tool-round reasoning keyed by tool_call id
        // (re-injected when a replay omits it; a provided one wins).
        ("mimo-v2.6-pro", "MiMo 2.6 Pro", false),
        ("mimo-v2.6-flash", "MiMo 2.6 Flash", false),
        // MiniMax.
        ("minimax-m3", "MiniMax M3", false),
        // OpenAI. Served over the Responses API (`usesResponses`, v0.2.31):
        // OpenCode's own client resolves Luna through the native OpenAI SDK
        // (models.dev per-model `provider.npm: @ai-sdk/openai`), and the Go
        // gateway's /responses route takes data-URL image parts (also inside
        // tool outputs), function tools, encrypted reasoning replay, prompt
        // caching and streaming; effort none/low/medium/high/xhigh/max,
        // minimal rejected — verified live 2026-09-21. The chat-completions
        // route Briglia used before short-circuited image parts (2026-08-02)
        // and answered 503 "Endpoint is unavailable" on 2026-09-21.
        ("gpt-5.6-luna", "GPT 5.6 Luna", false),
    ]
}
