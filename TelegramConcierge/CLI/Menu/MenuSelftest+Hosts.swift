import Foundation

/// Host picker plan §10.3: the browser page's company list for the
/// OpenRouter model in use ("Choose another company…") and a pick from it
/// (`provider_host {model, choice: "pin", host}`): the phone's rows and the
/// phone's named-host branch, over the fake world.
@MainActor
extension MenuSelftestContext {
    func hostPicker() async {
        let ds1017 = MenuWorkflow.openRouterDefaultModel
        let w = world()
        orLane(w, model: ds1017)
        w.orHosts[ds1017] = ["together", "deepinfra/fp8", "novita/fp8", "default"]
        let wf = await make(w)
        func companies() -> [String: Any] { ai(wf)["openrouter_companies"] as? [String: Any] ?? [:] }
        func slugs() -> [String] { (companies()["rows"] as? [[String: Any]] ?? []).compactMap { $0["slug"] as? String } }

        // MH1: the list, asked afresh, with the phone's rows.
        w.orHostAsks = []
        w.orUncachedAsks = []
        var r = await act(wf, ["action": "provider_hosts", "model": ds1017])
        let rows = companies()["rows"] as? [[String: Any]] ?? []
        check("host-picker MH1: \u{201C}Choose another company\u{201D} lists one row per company serving the model in use (OpenRouter's order, the reserved-word company left out, the preset flagged) through the uncached listing only",
              ok(r) && companies()["state"] as? String == "ok" && slugs() == ["together", "deepinfra", "novita"]
                && rows.first?["preset"] as? Bool == true && companies()["total"] as? Int == 3
                && w.orUncachedAsks == [ds1017] && w.orHostAsks.isEmpty, "\(companies()) uncached \(w.orUncachedAsks) cached \(w.orHostAsks)")

        // MH2: a pick is checked again (fresh) and saved as the user's choice.
        let requests0 = w.orPinRequests.count
        r = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "deepinfra"])
        check("host-picker MH2: a company picked from the list is checked against a fresh listing and saved as the user's pin for the model in use (one guarded write with the page's basis), and the page says where the model runs",
              ok(r) && orEntry(w, ds1017)?.hosts == ["deepinfra"] && orEntry(w, ds1017)?.by == .user
                && w.orPinRequests.count == requests0 + 1 && (w.orPinRequests.last?["expected_basis"] as? [String: Any]) != nil
                && w.orUncachedAsks.count == 2 && msg(r).contains("now runs on") && msg(r).contains("(your choice)"), msg(r))

        // MH3: a pick for a model that is not the one in use (an old page).
        let other = "x-ai/grok-5"
        r = await act(wf, ["action": "provider_host", "model": other, "choice": "pin", "host": "deepinfra"])
        check("host-picker MH3: a pick naming a model that is not the one in use is refused as stale and writes nothing for either model",
              !ok(r) && msg(r) == wf.staleMessage && orEntry(w, other) == nil && orEntry(w, ds1017)?.hosts == ["deepinfra"]
                && w.orPinRequests.count == requests0 + 1, msg(r))

        // MH4: not served, unverified, the check fails, a reserved word.
        w.orHosts[ds1017] = ["together", "deepinfra/fp8", "acme/flex"]
        let notServed = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "fireworks"])
        let unverified = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "acme"])
        let word = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "off"])
        w.orHostsFail = true
        let failed = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "together"])
        w.orHostsFail = false
        check("host-picker MH4: a company the fresh listing doesn't show serving the model, one served only through a service tier, a failed check and a reserved word each write nothing, with their own sentence",
              !ok(notServed) && msg(notServed).contains("doesn\u{2019}t run this model") && !ok(unverified) && msg(unverified).contains("can\u{2019}t confirm")
                && !ok(failed) && msg(failed).contains("Couldn\u{2019}t check with OpenRouter") && !ok(word) && msg(word) == "Unknown choice."
                && w.orPinRequests.count == requests0 + 1 && orEntry(w, ds1017)?.hosts == ["deepinfra"],
              "\(msg(notServed)) | \(msg(unverified)) | \(msg(failed)) | \(msg(word))")

        // MH5: an unreadable map is backed up and replaced, and said so.
        w.snap.orStore[OpenRouterPinMap.storageKey] = "{broken"
        await wf.reload()
        r = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "together"])
        check("host-picker MH5: a pick over unreadable saved hosts is applied and the page says they were backed up and replaced",
              ok(r) && orEntry(w, ds1017)?.hosts == ["together"] && orEntry(w, ds1017)?.by == .user
                && msg(r).hasSuffix("Saved hosts were unreadable; they were backed up and replaced."), msg(r))

        // MH6: the list in Italian, and a failed list.
        _ = await act(wf, ["action": "lang", "lang": "it"])
        w.orHostsFail = true
        r = await act(wf, ["action": "provider_hosts", "model": ds1017])
        w.orHostsFail = false
        let failedState = companies()["state"] as? String
        w.orHosts[ds1017] = ["together", "deepinfra/fp8"]
        let pickIt = await act(wf, ["action": "provider_host", "model": ds1017, "choice": "pin", "host": "deepinfra"])
        check("host-picker MH6: a failed list says so (Italian) and shows no rows; a pick in Italian says where the model runs",
              !ok(r) && msg(r).contains("Non è stato possibile avere l\u{2019}elenco") && failedState == "error" && slugs().isEmpty
                && ok(pickIt) && msg(pickIt).contains("ora gira su") && msg(pickIt).contains("(scelto da te)"), "\(msg(r)) | \(msg(pickIt))")

        // MH7: a full map: the page's own sentence, nothing evicted.
        let full = world()
        orLane(full, model: "x-ai/grok-5-fast")
        full.orHosts["x-ai/grok-5-fast"] = ["deepinfra"]
        var map = OpenRouterPinMap.Map.fresh(iid: "mh7")
        for index in 0..<OpenRouterPinMap.maxNonCatalogRemembered {
            map.models["acme/model-\(index)"] = .init(hosts: ["deepinfra"], by: .user, at: "2026-12-01T00:00:00Z")
        }
        full.snap.orStore[OpenRouterPinMap.storageKey] = OpenRouterPinMap.encode(map)
        let fullWF = await make(full)
        let before = full.snap.orStore[OpenRouterPinMap.storageKey]
        r = await act(fullWF, ["action": "provider_host", "model": "x-ai/grok-5-fast", "choice": "pin", "host": "deepinfra"])
        check("host-picker MH7: with 256 other models remembered, a pick is refused with the page's sentence about too many models and nothing is evicted",
              !ok(r) && msg(r).contains("too many models") && full.snap.orStore[OpenRouterPinMap.storageKey] == before, msg(r))
    }
}
