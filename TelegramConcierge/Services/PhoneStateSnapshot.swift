import BrigliaLink
import Foundation

// MARK: - The app's Status and Settings pages (experimental phone channel, stage S8: plan §3.8 `state_get` → `state`)
//
// One closed, versioned document, read-only: it starts no turn, writes
// nothing (no migration, no consumed one-time line of `/status`), is not
// history and does not move the latest channel. A projection of the sources
// `/status` and `setup-api status` read; the text of `/status` is not
// touched. (The spend pause line of `/status` is not read: its first read
// initialises the spend ledger's preference keys, a write. The Spending page
// runs `/spend`.) Since stage S9a (plan §3.9) `providers` and `servers`
// also carry, per entry, its opaque revision, whether a key is set, its last
// four characters (never more; nothing for a key shorter than eight) and
// whether a change to it waits for idle: what `key_replace` and a server
// edit name in `expect`. No other key material. The version stays 1 (the
// members are added). Since stage S9b the ChatGPT entry also lists its
// logins (`official` with its registration fingerprint, `computer`), each
// with its login generation as a number, its state and the plan state, and
// a sign-in in progress with its attempt id: what the sign-in requests name
// in `expect` (never a token). Integers and text only (the wire's JSON has no
// fractions). A section that does not fit the one wrap a `state` travels
// in is replaced by `{"omitted": "too_large"}`.

enum PhoneStateSnapshot {
    static let version: Int64 = 1
    /// What the sections may take together (a wrap holds about 60 kB, and
    /// its text is escaped twice on the way).
    static var maximumBytes: Int { maximumBytesForTesting ?? 24_000 }
    /// Selftests only (host picker CH3: the size budget's fallback).
    nonisolated(unsafe) static var maximumBytesForTesting: Int?

    @MainActor
    static func build(_ manager: ConversationManager, request: ControlMessage, context: PhoneRequestContext) async -> ControlMessage? {
        guard let id = request.requestID, let asked = request.value("sections")?.arrayValue else { return nil }
        let names = asked.compactMap(\.stringValue)
        var sections: [LinkJSON.Member] = []
        var total = 0
        let listing = isListingForm(request)
        for name in names where !sections.contains(where: { $0.name == name }) {
            let value: LinkJSON
            switch name {
            case "hosts" where listing:
                // (Host picker) The priced listing: nil when the request
                // lost its authority or was cancelled meanwhile.
                guard let made = await hostsListing(context: context) else { return nil }
                value = made
            case "status": value = await status(manager)
            case "settings": value = settings(manager)
            case "providers": value = providers()
            case "servers": value = servers()
            case "models": value = models(provider: request.text("provider"), server: request.text("server"))
            case "hosts": value = hosts()
            case "assistants":
                let lines = manager.multiAssistantStatusLines(includeUpdates: !manager.phoneShowsUpdates(context))
                value = .object([.init("lines", strings(lines))])
            case "phones": value = phones(manager, context: context)
            default: continue
            }
            let size = value.encoded().utf8.count
            if total + size > maximumBytes {
                sections.append(.init(name, .object([.init("omitted", .string("too_large"))])))
            } else {
                sections.append(.init(name, value))
                total += size
            }
        }
        // Budget every legacy section first. Even a later section has
        // priority over the optional update card.
        if sections.contains(where: { $0.name == "status" }),
           let updates = UpgradeStatus(now: manager.upgradeClock(), blocked: manager.isRestoringMind).phone {
            addUpdates(updates, to: &sections, budget: maximumBytes)
        }
        return try? ControlMessage(.state, [
            .init("id", .string(id)), .init("v", .integer(version)), .init("sections", .object(sections)),
        ])
    }

    static func addUpdates(_ updates: LinkJSON, to sections: inout [LinkJSON.Member], budget: Int) {
        guard !sections.contains(where: { $0.value.member("omitted") != nil }),
              let index = sections.firstIndex(where: { $0.name == "status" }),
              case .object(var fields) = sections[index].value,
              updates.encoded().utf8.count <= 768 else { return }
        let otherBytes = sections.filter { $0.name != "status" }.reduce(0) { $0 + $1.value.encoded().utf8.count }
        fields.append(.init("updates", updates))
        let status = LinkJSON.object(fields)
        if otherBytes + status.encoded().utf8.count <= budget {
            sections[index] = .init("status", status)
        }
    }

    static func strings(_ lines: [String]) -> LinkJSON { .array(lines.map { .string($0) }) }

    // MARK: Sections

    @MainActor
    static func status(_ manager: ConversationManager) async -> LinkJSON {
        let working = manager.activeRunId != nil
        let steps = manager.currentTurnLogIsActive ? manager.currentTurnToolLog.suffix(30).map(\.label) : []
        let background = await manager.backgroundStatusSection()?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? []
        return .object([
            .init("activity", .string(working ? "working" : "idle")),
            .init("steps", strings(steps)),
            .init("background", strings(background)),
            .init("stopping", strings(manager.stoppedRunStatusLines())),
            .init("waiting_settings", strings(manager.settingsPendingStatusLines())),
            .init("memory", .string(manager.formatContextGaugeLine())),
            .init("route", PhoneRoute.current().json),
            .init("version", .string(adaCLIVersion)),
            .init("update", .string(UpdateNoticeService.liveStatus().part)),
        ])
    }

    @MainActor
    static func settings(_ manager: ConversationManager) -> LinkJSON {
        let store = KeychainHelper.loadSnapshot()
        let keep: String
        switch KeepSummariesSetting.current() {
        case .all: keep = "all"
        case .count(let n): keep = String(n)
        }
        return .object([
            .init("keep_summaries", .string(keep)),
            .init("prune_background", .bool(manager.backgroundPruneSwitchOn)),
            .init("archive_inline", .bool(manager.archiveInlineEnabled)),
            .init("gpt_patch", .bool(GPTPatchSwitch.isOn)),
            .init("web_reading", .string(WebSearchBackend.configured.rawValue)),
            .init("free_search", .bool(KeylessSearchSwitch.keylessEnabled(store))),
            .init("web_researcher", .bool(AvailableTools.webSubagentEnabled)),
            .init("helpers", .bool(AvailableTools.subagentsEnabled)),
            .init("voice", .string(manager.currentVoiceTranscriptionProvider().rawValue)),
            .init("update_check", .bool(UpdateNoticeStore.snapshot().0.enabled)),
            .init("your_name", .string(store[KeychainHelper.userNameKey] ?? "")),
            .init("assistant_name", .string(store[KeychainHelper.assistantNameKey] ?? "")),
            .init("route", PhoneRoute.current(store).json),
        ])
    }

    @MainActor
    static func providers() -> LinkJSON {
        let stored = KeychainHelper.loadSnapshot()
        let route = PhoneRoute.current(stored)
        let lanes: [ProviderProfiles.Profile] = [.chatgpt, .opencode, .openrouter, .openai]
        let list: [LinkJSON] = lanes.map { profile in
            var members: [LinkJSON.Member] = [
                .init("id", .string(profile.rawValue)),
                .init("configured", .bool(ProviderProfiles.isConfigured(profile))),
                .init("active", .bool(route.provider == profile.rawValue)),
            ]
            if let model = ProviderProfiles.configuredModel(profile) { members.append(.init("model", .string(model))) }
            // (ChatGPT on Sign in with ChatGPT, in use or saved, keeps the
            // route's own effort: Codex round 1 note.)
            let effort = profile == .chatgpt && SIWCSelection.selectsSIWC(stored) ? stored[ChatGPTRoute.siwcEffortKey]
                : ProviderProfiles.configuredEffort(profile)
            if let effort { members.append(.init("effort", .string(effort))) }
            // (Stage S9a) the keyed providers' revision, key and waiting
            // state (`PhoneProviderEntry`).
            if PhoneProviderEntry.keyed.contains(profile), case .object(let extra) = PhoneProviderEntry.json(profile, store: stored, active: false) {
                for member in extra where ["name", "revision", "key_set", "key_last4", "pending"].contains(member.name) {
                    members.append(member)
                }
            }
            // (Stage S9b) ChatGPT's logins (route, registration, login
            // generation, plan state) and a sign-in in progress: what the
            // sign-in requests name in `expect`.
            if profile == .chatgpt { members.append(contentsOf: PhoneSignInState.members(stored: stored, flow: SIWCFlow.shared.status)) }
            return .object(members)
        }
        return .object([.init("list", .array(list))])
    }

    static func servers() -> LinkJSON {
        let route = PhoneRoute.current()
        guard let list = ProviderServers.list() else { return .object([.init("unreadable", .bool(true))]) }
        // (Stage S9a) address, protocol, revision, key set, last four,
        // waiting state (`PhoneProviderEntry`).
        return .object([.init("list", .array(list.map { server in
            PhoneProviderEntry.json(server, active: route.provider == "server" && route.server == server.id)
        }))])
    }

    /// The models of one provider (the one named, or the one in use): the
    /// lists the pickers show. Nothing is fetched (a server's own listing
    /// needs the network: only its saved model is given).
    static func models(provider: String?, server: String?) -> LinkJSON {
        let route = PhoneRoute.current()
        let which = server != nil ? "server" : (provider ?? route.provider ?? "")
        func entries(_ items: [(String, String)]) -> LinkJSON {
            .array(items.map { .object([.init("id", .string($0.0)), .init("label", .string($0.1))]) })
        }
        let list: LinkJSON
        switch which {
        case "chatgpt":
            // The latest model of each family, plus the ChatGPT profile's
            // saved model when it is a retired one (0.2.80), also while
            // another provider is active, so it is never replaced silently.
            let saved = ProviderProfiles.configuredModel(.chatgpt)
            list = entries(ResponsesAdapter.subscriptionPickerChoices(saved: saved).map { ($0.id, $0.label) })
        case "opencode": list = entries(OpenCodeGo.choices.map { ($0.id, $0.label) })
        case "openrouter":
            let saved = ProviderProfiles.configuredModel(.openrouter)
            list = entries(OpenRouterPresets.choices(saved: saved).map { ($0.id, $0.label) })
        case "server":
            let id = server ?? route.server
            let saved = id.flatMap { id in ProviderServers.list()?.first { $0.id == id } }
            list = entries(saved.map { [($0.model, $0.model)] } ?? [])
        default: list = .array([])
        }
        return .object([.init("provider", .string(which)), .init("list", list), .init("other_allowed", .bool(which == "openrouter"))])
    }

    /// The OpenRouter host of the model in use (Settings › Model › Advanced
    /// › Hosted by): Briglia's choice or OpenRouter's, and the names of the
    /// pinned or preset hosts. No network.
    static func hosts() -> LinkJSON { hosts(store: KeychainHelper.loadSnapshot()) }

    static func hosts(store: [String: String]) -> LinkJSON {
        let route = PhoneRoute.current(store)
        guard route.provider == "openrouter", let model = route.model else { return .object([.init("applies", .bool(false))]) }
        let status = OpenRouterPresets.hostStatus(model: model, store: MenuSnapshot.orStore(from: store))
        let preset = OpenRouterPresets.preset(forModel: model)
        var choices = ["automatic"]
        if preset?.autoHost != nil { choices.insert("default", at: 0) }
        var members: [LinkJSON.Member] = [
            .init("applies", .bool(true)), .init("model", .string(model)), .init("state", .string(status.state.rawValue)),
            .init("hosts", strings(status.hosts.map(OpenRouterPresets.hostName))), .init("choices", strings(choices)),
        ]
        if let name = preset?.autoHostName { members.append(.init("preset_host", .string(name))) }
        if let basis = route.basis { members.append(.init("basis", .string(basis))) }
        return .object(members)
    }

    // MARK: The host picker's listing (host picker plan §1.1, §1.3, §2.3, §8.2–§8.5)

    /// The listing form (rule L1): `sections` exactly `["hosts"]`,
    /// `provider` exactly `openrouter`, no `server`. A shape no shipped app
    /// sends; anything else builds the ordinary section.
    static func isListingForm(_ request: ControlMessage) -> Bool {
        guard let asked = request.value("sections")?.arrayValue, asked.count == 1, asked.first?.stringValue == "hosts" else { return false }
        return request.text("provider") == "openrouter" && request.value("server") == nil
    }

    /// The listing's overall budget (plan §2.3, T1): the phone waits 45 s.
    nonisolated(unsafe) static var listingDeadlineSeconds: Double = 30
    /// Selftests only: listing sections built after a lookup (a request
    /// whose authority ended during its lookup builds none).
    nonisolated(unsafe) static var listingsBuiltForTesting = 0

    enum ListingFetch {
        case ok([OpenRouterProviderPin.Endpoint])
        case failed(String)
        case timeout
    }

    /// One fresh lookup (never a cached answer), raced against the
    /// deadline. nil = cancelled. The reason is a closed word, never the
    /// error's text (plan §8.2).
    static func fetchListing(model: String, apiKey: String) async -> ListingFetch? {
        let deadline = listingDeadlineSeconds
        let outcome: ListingFetch? = await withTaskGroup(of: ListingFetch?.self) { group in
            group.addTask {
                do {
                    return .ok(try await OpenRouterProviderPin.fetchEndpoints(model: model, apiKey: apiKey, cachePolicy: .reloadIgnoringLocalCacheData))
                } catch {
                    if OpenRouterProviderPin.isCancellation(error) || Task.isCancelled { return nil }
                    return .failed(reason(error))
                }
            }
            group.addTask {
                do { try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000)) } catch { return nil }
                return .timeout
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return Task.isCancelled ? nil : outcome
    }

    static func reason(_ error: Error) -> String {
        guard let fetch = error as? OpenRouterProviderPin.FetchError else { return "network" }
        switch fetch.kind {
        case .unclassified: return "bad_response"
        default: return fetch.kind.rawValue
        }
    }

    /// The `hosts` section in the listing form: the ordinary members, plus
    /// the live ones, all from ONE store snapshot taken after the lookup
    /// returned. nil when the request's authority ended meanwhile (no
    /// answer). Read-only: nothing is written, no turn starts.
    @MainActor
    static func hostsListing(context: PhoneRequestContext) async -> LinkJSON? {
        let asked = KeychainHelper.loadSnapshot()
        let route = PhoneRoute.current(asked)
        guard route.provider == "openrouter", let model = route.model,
              let key = asked[KeychainHelper.openRouterApiKeyKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            return hosts(store: asked)
        }
        guard let fetched = await fetchListing(model: model, apiKey: key) else { return nil }
        guard !Task.isCancelled, context.validity.isValid else { return nil }
        // The final snapshot: the model the rows were fetched for must still
        // be the one in use, or no row is shown.
        let store = KeychainHelper.loadSnapshot()
        let final = PhoneRoute.current(store)
        guard final.provider == "openrouter", let current = final.model, case .object(var members) = hosts(store: store) else {
            return hosts(store: store)
        }
        let orStore = MenuSnapshot.orStore(from: store)
        let status = OpenRouterPresets.hostStatus(model: current, store: orStore)
        let effective = status.state == .pendingLegacy ? status.hosts : OpenRouterProviderPin.pinnedSlugs(for: current, store: orStore)
        let pinned = OpenRouterHostRows.pinnedList(effective)
        var rows: [OpenRouterHostRows.Row] = []
        var total = 0
        var live: [LinkJSON.Member] = []
        switch fetched {
        case _ where current != model:
            live += [.init("listing", .string("failed")), .init("reason", .string("model_changed"))]
        case .ok(let endpoints):
            (rows, total) = OpenRouterHostRows.rows(endpoints, pinned: effective, presetSlug: OpenRouterPresets.preset(forModel: current)?.autoHost)
            live.append(.init("listing", .string("ok")))
        case .failed(let why):
            live += [.init("listing", .string("failed")), .init("reason", .string(why))]
        case .timeout:
            live += [.init("listing", .string("timeout")), .init("reason", .string("timeout"))]
        }
        live += [
            .init("rows", .array(rows.map(OpenRouterHostRows.json))),
            .init("rows_total", .integer(Int64(total))),
            .init("pinned", strings(pinned.list)),
        ]
        if pinned.truncated { live.append(.init("pinned_truncated", .bool(true))) }
        let lanes = [SubagentModelLane.cheapText, .cheapVision].contains { lane in
            !(store[SubagentModelLanes.storageKey(lane, provider: .openRouter)]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        live.append(.init("lanes_bypassed", .bool(lanes)))
        if !rows.isEmpty, let index = members.firstIndex(where: { $0.name == "choices" }), case .array(let choices) = members[index].value {
            members[index] = .init("choices", .array(choices + [.string("pin")]))
        }
        listingsBuiltForTesting += 1
        return .object(members + live)
    }

    @MainActor
    static func phones(_ manager: ConversationManager, context: PhoneRequestContext) -> LinkJSON {
        guard let link = manager.phoneLink else { return .object([.init("list", .array([]))]) }
        let devices = link.snapshot().devices
        return .object([.init("list", .array(devices.map { device in
            .object([
                .init("name", .string(device.name)),
                .init("paired_at", .integer(device.pairedAt)),
                .init("this_phone", .bool(LinkText.same(device.key.hex, context.device.hex))),
                .init("connected", .bool(link.isConnected(device.key))),
            ])
        }))])
    }
}
