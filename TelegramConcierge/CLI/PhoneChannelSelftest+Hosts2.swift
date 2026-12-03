import BrigliaLink
import Foundation

// `manager-hosts2` (see `+Hosts.swift`): a named host from the phone
// (`route_set host:<slug>`), checked against a fresh listing and saved
// through the page's guarded `openrouter_pin` write. Busy is reported by the
// route barrier's test seam (no turn runs, no model is asked anything).

extension PhoneManagerLab {
    func s12Hosts2() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        PhoneRoutes.environmentForTesting = { env in env.probe = { _ in ["ok": true] } }
        defer { hsCleanup() }
        if hsWant("CH6") { await hsApplied(saved); await sgRestore(saved) }
        if hsWant("CH7") { await hsStaged(saved, change: false); await sgRestore(saved) }
        if hsWant("CH7b") { await hsStaged(saved, change: true); await sgRestore(saved) }
        if hsWant("CH8c") { await hsStagedMapChange(saved); await sgRestore(saved) }
        if hsWant("CH8") { await hsStale(saved); await sgRestore(saved) }
        if hsWant("CH8b") { await hsHeldThen(saved, "CH8b"); await sgRestore(saved) }
        if hsWant("CH8d") { await hsHeldThen(saved, "CH8d"); await sgRestore(saved) }
        if hsWant("CH4b") { await hsHeldThen(saved, "CH4b"); await sgRestore(saved) }
        if hsWant("CH8e") { await hsHeldThen(saved, "CH8e"); await sgRestore(saved) }
        if hsWant("CH9") { await hsRefusals(saved); await sgRestore(saved) }
        if hsWant("CH10") { await hsWords(saved); await sgRestore(saved) }
        if hsWant("CH11") { await hsPreset(saved); await sgRestore(saved) }
        if hsWant("CH12") { await hsRecovered(saved); await sgRestore(saved) }
        if hsWant("CH13") { await hsOwnKey(saved); await sgRestore(saved) }
        if hsWant("CH17") { await hsMarkerKept(saved); await sgRestore(saved) }
        if hsWant("CH18") { await hsFull(saved); await sgRestore(saved) }
    }

    /// CH6: idle, applied; the entry is the effective model's alone, and
    /// `/status` shows it.
    private func hsApplied(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH6", fetches) else { return }

        let (manager, phone) = made
        hsWriteMap { $0.models["x-ai/grok-5"] = self.hsEntry(["parasail"], .user) }
        let other = hsStored("x-ai/grok-5")
        let requests0 = requests
        let result = await hsPick(phone, "ch6", "deepinfra")
        let entry = hsStored()
        let status = OpenRouterProviderPin.statusLine(store: KeychainHelper.loadSnapshot()) ?? ""
        log.check("CH6 `route_set host: deepinfra` with Briglia idle is applied: the effective model's entry is `{[deepinfra], user}`, another model's entry is untouched, `/status` shows the pin as the user's choice, the line names the company, and no model was asked anything",
                  result?.ok == true && result?.code == "applied" && entry?.hosts == ["deepinfra"] && entry?.by == .user
                    && hsStored("x-ai/grok-5") == other && status.contains("deepinfra (your choice")
                    && result?.lines == ["DeepSeek V4.1 Flash 1017 now runs on DeepInfra (your choice)."]
                    && requests == requests0 && !manager._testIsActive,
                  "\(String(describing: result)) entry \(String(describing: entry)) status \(status)")
    }

    /// CH7: busy → staged (`pending`); at idle, applied, or (CH7b) refused
    /// because the model changed meanwhile.
    private func hsStaged(_ saved: [String: String], change: Bool) async {
        let label = change ? "CH7b" : "CH7"
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup(label, fetches) else { return }

        let (manager, phone) = made
        rsOwner(manager)
        let control = BarrierControl()
        control.busy = true
        control.install()
        let result = await hsPick(phone, label.lowercased(), "deepinfra")
        let during = hsStored()
        if change { _ = try? KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: "x-ai/grok-5-fast"]) }
        BarrierControl.remove()
        await manager.applyPendingSettingsIfAdmissible()
        await transportPause(0.3)
        let after = hsStored()
        if change {
            log.check("CH7b a named host saved as waiting, then the model changed by another writer before Briglia was idle: at idle the waiting pin is refused as stale and no entry is written for either model",
                      result?.code == "pending" && during?.hosts != ["deepinfra"] && after?.hosts != ["deepinfra"]
                        && hsStored("x-ai/grok-5-fast") == nil,
                      "\(String(describing: result)) after \(String(describing: after))")
        } else {
            log.check("CH7 a named host chosen while Briglia is busy is checked now, saved as waiting (`pending`, the waiting note), not in use until idle, and applied at idle",
                      result?.ok == true && result?.code == "pending" && during?.hosts != ["deepinfra"] && after?.hosts == ["deepinfra"]
                        && after?.by == .user && fetches.count == 1,
                      "\(String(describing: result)) during \(String(describing: during)) after \(String(describing: after)) lookups \(fetches.count)")
        }
    }

    /// CH8c: a map-only change (same model) before idle refuses the staged
    /// pin at idle.
    private func hsStagedMapChange(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH8c", fetches) else { return }

        let (manager, phone) = made
        rsOwner(manager)
        let control = BarrierControl()
        control.busy = true
        control.install()
        let result = await hsPick(phone, "ch8c", "deepinfra")
        let edited = await r2HostEdit(manager)
        BarrierControl.remove()
        await manager.applyPendingSettingsIfAdmissible()
        await transportPause(0.3)
        log.check("CH8c a named host saved as waiting, then only the host map changed (another writer, same model) before idle: at idle the waiting pin is refused and the other writer's choice stays",
                  result?.code == "pending" && edited && hsStored()?.hosts == ["parasail"],
                  "\(String(describing: result)) edited \(edited) entry \(String(describing: hsStored()))")
    }

    /// CH8: a stale `expect`.
    private func hsStale(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH8", fetches) else { return }

        let (manager, phone) = made
        let shown = PhoneRoute.current()
        _ = await r2HostEdit(manager)
        let map = KeychainHelper.load(key: OpenRouterPinMap.storageKey)
        await sgRoute(phone, "ch8a", [.init("host", .string("deepinfra"))], expect: shown.json)
        let first = await sgAwaitResult(phone, "ch8a")
        var other = PhoneRoute.current()
        other.model = "x-ai/grok-5"
        await sgRoute(phone, "ch8b", [.init("host", .string("deepinfra"))], expect: other.json)
        let second = await sgAwaitResult(phone, "ch8b")
        var bare = PhoneRoute.current()
        bare.basis = nil
        await sgRoute(phone, "ch8c", [.init("host", .string("deepinfra"))], expect: bare.json)
        let third = await sgAwaitResult(phone, "ch8c")
        log.check("CH8 a named host chosen against a basis another writer has since moved, or against another model, is refused `stale`; one that names no basis is `bad_request`; the map is unchanged and nothing was looked up",
                  first?.code == "stale" && second?.code == "stale" && third?.code == "bad_request"
                    && KeychainHelper.load(key: OpenRouterPinMap.storageKey) == map && fetches.count == 0,
                  "\(String(describing: first)) \(String(describing: second)) \(String(describing: third)) lookups \(fetches.count)")
    }

    /// CH8b, CH8d, CH4b: the check before the pin is held; meanwhile the
    /// map moves (CH8b), the model changes (CH8d) or the phone is removed
    /// (CH4b).
    private func hsHeldThen(_ saved: [String: String], _ label: String) async {
        let fetches = HSFetches()
        guard let made = await hsSetup(label, fetches) else { return }

        let (manager, phone) = made
        let gate = LifeGate()
        fetches.set(hsStandard(), hold: gate)
        let writes0 = KeychainHelper._testWriteCount
        // (CH8e: a company the listing doesn't show, so the page refuses it
        // with its own code while the basis has moved: `stale` wins.)
        await sgRoute(phone, label.lowercased(), [.init("host", .string(label == "CH8e" ? "fireworks" : "deepinfra"))])
        let held = await transportEventually(10) { gate.hasEntered }
        var moved = true
        switch label {
        case "CH8b", "CH8e": moved = await r2HostEdit(manager)
        case "CH8d": try? KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: "x-ai/grok-5-fast"])
        default: moved = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        }
        let writes1 = KeychainHelper._testWriteCount
        gate.release()
        let result = await sgAwaitResult(phone, label.lowercased(), label == "CH4b" ? 3 : 25)
        await transportPause(0.4)
        let entry = hsStored()
        switch label {
        case "CH8b":
            log.check("CH8b the host map moved by another writer while the check before the pin was held: refused `stale`; the other writer's choice stays",
                      held && moved && result?.code == "stale" && entry?.hosts == ["parasail"], "\(String(describing: result)) entry \(String(describing: entry))")
        case "CH8e":
            log.check("CH8e a company not served, refused while another writer moved the host map during the held check: the phone gets `stale` (the basis it chose against is gone), not the page's own code",
                      held && moved && result?.code == "stale" && entry?.hosts == ["parasail"], "\(String(describing: result)) entry \(String(describing: entry))")
        case "CH8d":
            log.check("CH8d the model changed while the check before the pin was held: refused `stale`; no entry for either model",
                      held && result?.code == "stale" && entry == nil && hsStored("x-ai/grok-5-fast") == nil,
                      "\(String(describing: result)) entry \(String(describing: entry))")
        default:
            log.check("CH4b the phone removed while the check before its pin was held: nothing is written after the release and no result is shown",
                      held && moved && result == nil && entry?.hosts != ["deepinfra"] && KeychainHelper._testWriteCount == writes1 && writes1 >= writes0,
                      "\(String(describing: result)) entry \(String(describing: entry)) writes \(writes1)→\(KeychainHelper._testWriteCount)")
        }
    }

    /// CH9: not served, unverified, the check fails: each its own code,
    /// nothing written.
    private func hsRefusals(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsListing([hsEndpoint("together", "Together"), hsEndpoint("deepinfra", "DeepInfra"),
                               hsEndpoint("acme/flex", "Acme", tier: "flex")]))
        guard let made = await hsSetup("CH9", fetches) else { return }

        let (_, phone) = made
        let writes = KeychainHelper._testWriteCount
        let map = KeychainHelper.load(key: OpenRouterPinMap.storageKey)
        let notServed = await hsPick(phone, "ch9a", "fireworks")
        let unverified = await hsPick(phone, "ch9b", "acme")
        fetches.set(error: OpenRouterProviderPin.FetchError(description: "OpenRouter answered HTTP 503", kind: .serverError))
        let failed = await hsPick(phone, "ch9c", "deepinfra")
        log.check("CH9 a company the fresh listing doesn't show serving the model is refused `host_not_served`, one served only through a service tier `host_unverified`, and a failed check `listing_failed` (no save anyway); each wire code is its own, its line a fixed sentence, and nothing was written",
                  notServed?.code == "host_not_served" && unverified?.code == "host_unverified" && failed?.code == "listing_failed"
                    && [notServed, unverified, failed].allSatisfy { $0?.ok == false && $0?.lines.count == 1 }
                    && KeychainHelper._testWriteCount == writes && KeychainHelper.load(key: OpenRouterPinMap.storageKey) == map,
                  "\(String(describing: notServed)) \(String(describing: unverified)) \(String(describing: failed)) writes \(writes)→\(KeychainHelper._testWriteCount)")
    }

    /// CH10: words that are not a company slug; `default` and `automatic`
    /// as before.
    private func hsWords(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsListing([hsEndpoint("together", "Together"), hsEndpoint("deepinfra", "DeepInfra"), hsEndpoint("off", "Off Inc")]))
        guard let made = await hsSetup("CH10", fetches) else { return }

        let (_, phone) = made
        let map = KeychainHelper.load(key: OpenRouterPinMap.storageKey)
        var bad: [String] = []
        let words = ["off", "auto", "none", "clear", "remembered", "forget", "deepinfra/turbo", "DeepInfra", "deep!infra", "{\"a\":1}", "a/", "default/x"]
        for (index, word) in words.enumerated() {
            let result = await hsPick(phone, "ch10-\(index)", word)
            if result?.ok != false || result?.code != "refused" { bad.append("\(word): \(String(describing: result))") }
        }
        let refusedClean = KeychainHelper.load(key: OpenRouterPinMap.storageKey) == map && fetches.count == 0
        let reset = await hsPick(phone, "ch10d", "default")
        let afterReset = hsStored()
        let automatic = await hsPick(phone, "ch10a", "automatic")
        let afterAuto = hsStored()
        log.check("CH10 reserved words, a full tag, uppercase, punctuation, JSON-like and malformed slugs are refused (`refused`, nothing looked up or written); `default` pins the preset host (`preset` provenance) and `automatic` lets OpenRouter choose, as before",
                  bad.isEmpty && refusedClean && reset?.code == "applied" && afterReset?.hosts == ["together"] && afterReset?.by == .preset
                    && automatic?.code == "applied" && afterAuto?.hosts == [] && afterAuto?.by == .user,
                  "bad \(bad) clean \(refusedClean) reset \(String(describing: reset)) \(String(describing: afterReset)) auto \(String(describing: automatic)) \(String(describing: afterAuto))")
    }

    /// CH11: the preset company as a named pin stays the user's choice;
    /// `default` gives `preset` provenance; any choice clears D10.
    private func hsPreset(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH11", fetches) else { return }

        let (_, phone) = made
        let named = await hsPick(phone, "ch11a", "together")
        let asUser = hsStored()
        let reset = await hsPick(phone, "ch11b", "default")
        let asPreset = hsStored()
        hsWriteMap { $0.models[Self.hsModel] = nil; $0.upgrade = .init(model: Self.hsModel, state: "pending") }
        let pending = OpenRouterPresets.hostStatus(model: Self.hsModel, store: KeychainHelper.loadSnapshot()).state
        let pick = await hsPick(phone, "ch11c", "deepinfra")
        let marker = OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map?.upgrade
        log.check("CH11 the preset company picked by name is a user pin (`{[together], user}`, `user_host`); `default` then records `preset` provenance; with the D10 marker pending, a successful named pin clears it",
                  named?.code == "applied" && asUser?.hosts == ["together"] && asUser?.by == .user
                    && reset?.code == "applied" && asPreset?.by == .preset && pending == .upgradePending
                    && pick?.code == "applied" && marker == nil && hsStored()?.hosts == ["deepinfra"],
                  "\(String(describing: asUser)) \(String(describing: asPreset)) pending \(pending.rawValue) marker \(String(describing: marker))")
    }

    /// CH12: an unreadable map, a named pin: backed up, recreated, said so.
    private func hsRecovered(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH12", fetches) else { return }

        let (_, phone) = made
        try? KeychainHelper.save(key: OpenRouterPinMap.storageKey, value: "{broken")
        let result = await hsPick(phone, "ch12", "deepinfra")
        let store = KeychainHelper.loadSnapshot()
        log.check("CH12 a named pin on an unreadable host map: applied, the old value backed up, the map recreated with the pin, and the result line says the saved hosts were backed up and replaced (from setup-api's reply)",
                  result?.code == "applied" && store[OpenRouterPinMap.corruptBackupKey] == "{broken" && hsStored()?.hosts == ["deepinfra"]
                    && (result?.lines.first?.hasSuffix("Saved hosts were unreadable; they were backed up and replaced.") ?? false),
                  "\(String(describing: result)) backup \(store[OpenRouterPinMap.corruptBackupKey] ?? "none")")
    }

    /// CH13: the lookups use this assistant's own stored key (each
    /// assistant has its own store; this battery runs one assistant, so
    /// the check is that the key comes from the store at the time asked).
    private func hsOwnKey(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH13", fetches) else { return }

        let (_, phone) = made
        await hsAsk(phone, "ch13a")
        _ = await sgAwaitState(phone, "ch13a")
        let other = "sk-or-v1-s8otherkey00000000000000000000000000"
        try? KeychainHelper.saveBatch([KeychainHelper.openRouterApiKeyKey: other])
        await hsAsk(phone, "ch13b")
        _ = await sgAwaitState(phone, "ch13b")
        _ = await hsPick(phone, "ch13c", "deepinfra")
        log.check("CH13 the listing and the check before a pin ask with the key saved in this assistant's store at the time (the old key, then the new one)",
                  fetches.keys == [Self.hsKey, other, other], "keys \(fetches.keys.map { String($0.suffix(10)) })")
    }

    /// CH17: the D10 marker survives a refused pin, a stale refusal and a
    /// listing.
    private func hsMarkerKept(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH17", fetches) else { return }

        let (manager, phone) = made
        hsWriteMap { $0.upgrade = .init(model: Self.hsModel, state: "pending") }
        let refused = await hsPick(phone, "ch17a", "fireworks")
        await hsAsk(phone, "ch17b")
        _ = await sgAwaitState(phone, "ch17b")
        let shown = PhoneRoute.current()
        guard let token = await manager.settingsWriter.gate.acquire() else { log.check("CH17 the settings token", false); return }
        hsWriteMap { $0.models["x-ai/grok-5"] = self.hsEntry(["parasail"], .user) }
        manager.settingsWriter.gate.release(token)
        await sgRoute(phone, "ch17c", [.init("host", .string("deepinfra"))], expect: shown.json)
        let stale = await sgAwaitResult(phone, "ch17c")
        let marker = OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map?.upgrade
        log.check("CH17 with the D10 marker pending, a refused named pin (`host_not_served`), a listing and a stale refusal each leave it in place",
                  refused?.code == "host_not_served" && stale?.code == "stale" && marker?.model == Self.hsModel,
                  "\(String(describing: refused)) \(String(describing: stale)) marker \(String(describing: marker))")
    }

    /// CH18: the map is full: `hosts_full`, end to end, nothing evicted.
    private func hsFull(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH18", fetches, model: "x-ai/grok-5-fast") else { return }

        let (_, phone) = made
        hsWriteMap { map in
            for index in 0..<OpenRouterPinMap.maxNonCatalogRemembered {
                map.models["acme/model-\(index)"] = self.hsEntry(["deepinfra"], .user)
            }
        }
        let before = KeychainHelper.load(key: OpenRouterPinMap.storageKey)
        let result = await hsPick(phone, "ch18", "deepinfra")
        log.check("CH18 a named pin for a model when 256 others are remembered: setup-api refuses for capacity with `detail: hosts_full`, the phone gets `hosts_full` (its own code, a fixed line), and no remembered entry is evicted",
                  before != nil && result?.code == "hosts_full" && result?.lines.count == 1
                    && KeychainHelper.load(key: OpenRouterPinMap.storageKey) == before && hsStored("x-ai/grok-5-fast") == nil,
                  "\(String(describing: result))")
    }
}
