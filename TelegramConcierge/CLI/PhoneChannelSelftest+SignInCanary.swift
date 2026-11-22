import BrigliaLink
import Foundation

// Stage S9b, `manager-signin-canary` (plan §3.9 "Where a key may exist",
// "Delivery of secret-bearing requests"; §14.1 row S9b): two canaries.
//
// - The sign-in address: a phone's `siwc finish` carries the address the
//   browser ended on, whose code is a canary. It must reach the sign-in
//   (positive control: the fake code exchange received exactly that code,
//   once) and be nowhere else: no file under the config and data roots or
//   the private TMPDIR (the secret store included: the saved login is the
//   tokens the exchange returned, never the code), not the conversation,
//   not a model request, not the phone channel's own files (the request
//   record keeps the id, the type and the outcome), not anything the phone
//   or Telegram was shown. A planted copy of the marker in the data root is
//   found by the same scan (the scan's positive control).
// - A key removed from the phone: added with `key_add` (in the secret store
//   only), then the provider removed with the phone's `remove`, idle; then
//   a server key whose server is in use, removed while a turn runs (one
//   waiting change, applied at idle). After each removal's cleanup the
//   canary is nowhere, the secret store included.
//
// Neither canary is ever printed: `scripts/phone_keys_canary_test.py` runs
// this group too and fails when the marker appears in its output.

extension PhoneManagerLab {
    static var signInCanaryMarker: String { "s9b" + "canary" }

    func s9bSignInCanary() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        PhoneKeys.environmentForTesting = { Self.kpHosts(&$0) }
        defer { PhoneKeys.environmentForTesting = nil }
        guard kpReady("SC0") else { return }
        let saved = KeychainHelper.loadSnapshot()
        await siClean(saved); await scAddress()
        await siClean(saved); await scReplay()
        await siClean(saved); await scRemovedKeys(saved)
        await siClean(saved)
    }

    /// Where a canary is under the roots, besides the allowed places.
    private func scOther(_ value: String) -> [String] { kpFilesHolding(value).other }

    /// SC1–SC3: the sign-in address.
    private func scAddress() async {
        let manager = await fresh()
        let codes = SICodes()
        _ = siFlow(manager, codes)
        let wire = await snTelegram(manager)
        guard let phone = await pair(manager) else { log.check("SC1 a phone paired", false); return }
        let requests0 = requests
        // SC0: the scan finds the marker where it is (positive control).
        let probe = StoragePaths.dataRoot.appendingPathComponent("sc-scan-probe.txt")
        let planted = Self.signInCanaryMarker + "-probe-" + UUID().uuidString
        try? Data(planted.utf8).write(to: probe)
        let found = scOther(planted).contains { $0.hasSuffix("sc-scan-probe.txt") }
        try? FileManager.default.removeItem(at: probe)
        log.check("SC0s the scan finds a canary planted in the data root (its positive control) and nothing after it is removed",
                  found && scOther(planted).isEmpty)

        await kpSend(phone, siSignIn("sc1a", "start"))
        let started = await kpAwait(phone, "sc1a")
        guard let attempt = siState(started, "attempt"), let url = siState(started, "url") else { log.check("SC1 a sign-in started", false); return }
        let code = "SC-" + Self.signInCanaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let address = SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: code)
        await kpSend(phone, siSignIn("sc1", "finish", address: address, attempt: attempt))
        let done = await kpAwait(phone, "sc1", 30)
        _ = await transportEventually(10) { self.kpOutcomes(phone, "sc1").last == "result" }
        await transportPause(0.5)
        log.check("SC1 the sign-in address from the phone reaches the sign-in (positive control: the code exchange received exactly its code, once) and the login is saved",
                  done?.code == "applied" && codes.all == [code], "\(String(describing: done)) codes \(codes.all.count)")

        let shownToPhone = phone.reports.shown.contains { $0.text.contains(code) }
        let inHistory = manager._testMessages.contains { $0.content.contains(code) } || savedHistory().contains { $0.content.contains(code) }
        let toModel = requests != requests0
        let files = kpFilesHolding(code)
        log.check("SC2 the sign-in address is nowhere else: in no file under the config and data roots or the private TMPDIR (the secret store, the phone channel's request record and outgoing log included), not in the conversation, not shown to the phone or sent to Telegram, and no model was asked anything",
                  files.allowed.isEmpty && files.other.isEmpty && !shownToPhone && !inHistory && !toModel
                    && !wire.texts.contains { $0.contains(code) },
                  "allowed \(files.allowed) other \(files.other) phone \(shownToPhone) history \(inHistory) model \(toModel)")

    }

    /// SC3: the answer to a `finish` is lost; the phone sends it again
    /// (from memory): answered from its request record, never run again,
    /// and the record holds no address.
    private func scReplay() async {
        let manager = await fresh()
        let codes = SICodes()
        _ = siFlow(manager, codes)
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("SC3 a phone paired", false); return }
        await kpSend(phone, siSignIn("sc3a", "start"))
        let started = await kpAwait(phone, "sc3a")
        guard let attempt = siState(started, "attempt"), let url = siState(started, "url") else { log.check("SC3 a sign-in started", false); return }
        let code = "SC-" + Self.signInCanaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let hold = siHold("sc3")
        await kpSend(phone, siSignIn("sc3", "finish", address: SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: code), attempt: attempt))
        let held = await transportEventually(10) { hold.entered }
        _ = await relay?.withRelay { $0.faults.loseNext = 1_000 }
        hold.released = true
        let ended = await transportEventually(15) { service.requestsInFlightForTesting == 0 && !SIWCFlow.shared.isWaiting }
        let lost = kpOutcomes(phone, "sc3").isEmpty && kpResults(phone, "sc3").isEmpty
        _ = await relay?.withRelay { $0.faults.loseNext = 0 }
        var answered = false
        for _ in 0..<6 where !answered {
            clock.advance(seconds: 6)
            answered = await transportEventually(4) { self.kpOutcomes(phone, "sc3").contains("result") }
        }
        await transportPause(0.4)
        let files = kpFilesHolding(code)
        log.check("SC3 the answer to a phone's `finish` is lost and the phone sends it again: answered from its request record (`result`), not run again (one exchange); the record and every other file hold no address",
                  held && ended && lost && answered && codes.all == [code] && files.allowed.isEmpty && files.other.isEmpty,
                  "held \(held) ended \(ended) lost \(lost) outcomes \(kpOutcomes(phone, "sc3")) codes \(codes.all.count) files \(files)")
    }

    /// SC4–SC6: keys removed from the phone.
    private func scRemovedKeys(_ saved: [String: String]) async {
        let manager = await fresh()
        let provider = "sk-canary-" + Self.signInCanaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let serverKey = "sk-canary-" + Self.signInCanaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard await rmFixture(saved, openCode: false, loopKey: serverKey) != nil, let phone = await pair(manager) else {
            log.check("SC4 the fixture and a phone", false); return
        }
        await kpSend(phone, kpKeyAdd("sc4a", "opencode", provider, model: OpenCodeGo.defaultModel))
        let added = await kpAwait(phone, "sc4a")
        let before = kpFilesHolding(provider)
        await kpSend(phone, siRemove("sc4", provider: "opencode", revision: rmRevision(.opencode)))
        let removed = await kpAwait(phone, "sc4")
        await transportPause(0.3)
        let after = kpFilesHolding(provider)
        log.check("SC4 a provider key added from the phone is in the secret store only (positive control); the phone's `remove` (idle) takes it out: afterwards it is in no file at all, the secret store included",
                  added?.code == "applied" && before.allowed.contains("secrets.json") && before.other.isEmpty
                    && removed?.code == "applied" && after.allowed.isEmpty && after.other.isEmpty,
                  "added \(String(describing: added)) before \(before) removed \(String(describing: removed)) after \(after)")

        // SC5: the server in use (its key a canary) removed while a turn
        // runs: waiting, then applied; afterwards nowhere.
        guard let loop = (ProviderServers.list() ?? []).first(where: { $0.name == "Loop" }) else { log.check("SC5 the Loop server", false); return }
        let beforeServer = kpFilesHolding(serverKey)
        guard await kpBusyTurn(manager, "SC5") else { return }
        await kpSend(phone, siRemove("sc5", server: loop.id, revision: PhoneProviderEntry.revision(loop)))
        let pending = await kpAwait(phone, "sc5")
        let waiting = kpFilesHolding(serverKey)
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied = await transportEventually(20) { !(ProviderServers.list() ?? []).contains(where: { $0.id == loop.id }) }
        await transportPause(0.5)
        let afterServer = kpFilesHolding(serverKey)
        let slots = KeychainHelper.loadSnapshot().filter { $0.value.contains(serverKey) }.keys.sorted()
        // (Stated, not changed: an activation of OpenRouter does not clear
        // the runtime slot the server in use had filled, at this base as
        // for the menu's switch-then-remove; the secret store is an allowed
        // place, plan §3.9. The removed server's own record is gone.)
        log.check("SC5 the server in use, its key a canary, removed from the phone while a turn runs: `pending`; meanwhile the canary is only where it was (the secret store; the waiting change holds the switch and the server list without it); at idle the change applies, its record is gone from the server list and, after the change's cleanup, from the waiting storage; it is in no file but the secret store, and there only in the runtime slot the earlier activation filled",
                  beforeServer.allowed.contains("secrets.json") && beforeServer.other.isEmpty && pending?.code == "pending"
                    && waiting.other.isEmpty && !kpPendingHolds(serverKey) && applied && afterServer.other.isEmpty
                    && !(KeychainHelper.load(key: ProviderServers.listKey) ?? "").contains(serverKey)
                    && slots.allSatisfy { $0 == KeychainHelper.openAICompatibleApiKeyKey },
                  "before \(beforeServer) pending \(String(describing: pending)) waiting \(waiting) applied \(applied) after \(afterServer) slots \(slots)")

        // (Not vacuous: the phone must have been shown both removals'
        // results, each naming the removed entry, before "no key in them"
        // means anything; old code shows none and fails here.)
        let results = kpResults(phone, "sc4") + kpResults(phone, "sc5")
        let named = siState(removed, "removed") == "opencode" && siState(pending, "removed") == loop.id
        let shown = phone.reports.shown.contains { $0.text.contains(provider) || $0.text.contains(serverKey) }
        let inHistory = manager._testMessages.contains { $0.content.contains(provider) || $0.content.contains(serverKey) }
        log.check("SC6 both removals' results reached the phone and name what was removed, and neither removed key was in them or in anything else the phone was shown, nor in the conversation",
                  results.count == 2 && named && !shown && !inHistory,
                  "results \(results.count) named \(named) shown \(shown) history \(inHistory)")
        await sgRestore(saved)
    }
}
