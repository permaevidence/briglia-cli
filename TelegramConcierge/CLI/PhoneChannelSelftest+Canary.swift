import BrigliaLink
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Stage S9a, `manager-canary` (plan §14.1 row S9a, §15.1 "Keys"): two
// synthetic keys followed through their whole life. The provider canary
// (OpenCode) is added from the phone, switched to with `route_set` while
// idle and while a turn runs, then removed; the server canary is saved
// with a new server, switched to while a turn runs, its server edited
// (idle and while a turn runs), then removed. Removal is the computer's
// (the menu's setup-api removal through the same settings writer): the
// phone's `remove` is stage S9b.
//
// After every step: neither canary is in any file under the config and
// data roots or the private TMPDIR except the secret store and the settings
// writer's staging storage; never in the conversation, a model request,
// the phone channel's own files or anything the phone was shown; at the
// fake provider only in the authentication header of a check. The test
// tells apart a change whose cleanup succeeded (its record's values are
// gone from the staging storage) from injected faults where the writer
// keeps its recovery evidence (a failed cleanup; a superseded waiting
// change whose drop could not be written, named by an invalidation
// tombstone), which is gone after the next recovery or flush. At the end
// both canaries are nowhere.
//
// Neither canary is ever printed: `scripts/phone_keys_canary_test.py` runs
// this group and fails when the marker every canary carries appears in its
// output. Every turn runs on the "Loop" server: the local test model.

extension PhoneManagerLab {
    /// Every canary carries this marker (and the labels never do).
    static var canaryMarker: String { "s9a" + "canary" }

    func s9aCanary() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        PhoneKeys.environmentForTesting = { Self.kpHosts(&$0) }
        defer { PhoneKeys.environmentForTesting = nil }
        guard kpReady("CN0"), let fake else { return }
        let saved = KeychainHelper.loadSnapshot()
        await kpClean(saved)
        SettingsSupersede.install()
        defer { SettingsSupersede.uninstall() }
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("CN0 a phone paired", false); return }
        let provider = "sk-canary-" + Self.canaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let serverKey = "sk-canary-" + Self.canaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

        // The local test model as a named keyed server ("Loop"), so that
        // `route_set` can switch back to it through the product; an OpenAI
        // key (web reading) as the menu requires for these lanes.
        let loopBase = saved[KeychainHelper.openAICompatibleBaseURLKey] ?? ""
        _ = await SetupAPICore.apply(["openai": ["api_key": kpKey("good")] as [String: Any]], ownsLease: true)
        _ = await SetupAPICore.apply(["server": ["action": "save", "name": "Loop", "base_url": loopBase, "api_key": kpKey("loop"),
                                                 "model": saved[KeychainHelper.openAICompatibleModelKey] ?? "glm-5.3",
                                                 "protocol": ProviderWireProtocol.chatCompletions.rawValue, "activate": true] as [String: Any]],
                                     ownsLease: true)
        guard let loop = (ProviderServers.list() ?? []).first(where: { $0.name == "Loop" }), rsLocalModel() else {
            log.check("CN0 the local test model runs as the server Loop", false, "\(ProviderServers.list()?.map(\.name) ?? [])"); return
        }
        let canaries = [("provider", provider), ("server", serverKey)]

        /// Where a canary is: (allowed places, other places) under the roots.
        func clean(_ step: String) -> Bool {
            var fine = true
            for (name, value) in canaries {
                let files = kpFilesHolding(value)
                if !files.other.isEmpty { fine = false; print("  · \(step): the \(name) canary is in \(files.other)") }
            }
            return fine
        }
        func back(_ id: String) async -> Bool {
            await sgRoute(phone, id, [.init("server", .string(loop.id))])
            let result = await sgAwaitResult(phone, id)
            return result?.code == "applied" && rsLocalModel()
        }

        // CN1 add (idle).
        await kpSend(phone, kpKeyAdd("cn1", "opencode", provider, model: OpenCodeGo.defaultModel))
        let added = await kpAwait(phone, "cn1")
        log.check("CN1 the provider canary added from the phone while idle: applied; it is in the secret store and in no other file; the check sent it once, in the authentication header",
                  added?.code == "applied" && kpOpenCode() == provider && clean("CN1") && kpSeen(provider) == (1, 0)
                    && !kpPendingHolds(provider), "\(String(describing: added)) seen \(kpSeen(provider))")

        // CN2 activate (idle), then back.
        await sgRoute(phone, "cn2", [.init("provider", .string("opencode"))])
        let idle = await sgAwaitResult(phone, "cn2")
        let runtime = KeychainHelper.load(key: KeychainHelper.openAICompatibleApiKeyKey) == provider
        let returned2 = await back("cn2b")
        log.check("CN2 switched to with `route_set` while idle (no turn runs on it): applied, the runtime slot holds the canary (the secret store), no other file does; switched back to the local test model",
                  idle?.code == "applied" && runtime && returned2 && clean("CN2") && !kpPendingHolds(provider), "\(String(describing: idle))")

        // CN3 activate while a turn runs: waits, applies at idle; cleanup.
        guard await kpBusyTurn(manager, "CN3") else { return }
        await sgRoute(phone, "cn3", [.init("provider", .string("opencode"))])
        let busy = await sgAwaitResult(phone, "cn3")
        let staged = kpPendingHolds(provider) && clean("CN3 waiting")
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied3 = await transportEventually(20) { ProviderProfiles.activeProfile() == .opencode }
        await transportPause(0.3)
        let cleaned3 = !kpPendingHolds(provider) && clean("CN3 applied")
        let returned3 = await back("cn3b")
        log.check("CN3 switched to while a turn runs: `pending`; while it waits the canary is in the settings writer's waiting storage (allowed) and nowhere else; applied at idle, and after that change's cleanup succeeded its record's values are gone from the waiting storage",
                  busy?.code == "pending" && staged && applied3 && cleaned3 && returned3, "\(String(describing: busy)) staged \(staged) applied \(applied3) cleaned \(cleaned3)")

        // CN4 the server canary: a new server with its key.
        let keyedAddress = fake.base + "/srv-keyed/v1"
        await kpSend(phone, kpServerSave("cn4", name: "Canary", address: keyedAddress, key: serverKey))
        let saved4 = await kpAwait(phone, "cn4")
        guard let canary = (ProviderServers.list() ?? []).first(where: { $0.name == "Canary" }) else {
            log.check("CN4 the server canary saved", false, "\(String(describing: saved4))"); return
        }
        log.check("CN4 the server canary saved with a new server from the phone: applied; in the secret store only; sent once, in the check's authentication header",
                  saved4?.code == "applied" && canary.apiKey == serverKey && clean("CN4") && kpSeen(serverKey) == (1, 0), "\(String(describing: saved4))")

        // CN5 switch to it while a turn runs; applies at idle; back.
        guard await kpBusyTurn(manager, "CN5") else { return }
        await sgRoute(phone, "cn5", [.init("server", .string(canary.id))])
        let busy5 = await sgAwaitResult(phone, "cn5")
        let staged5 = kpPendingHolds(serverKey) && clean("CN5 waiting")
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied5 = await transportEventually(20) { ProviderServers.activeServerID(KeychainHelper.loadSnapshot()) == canary.id }
        await transportPause(0.3)
        let cleaned5 = !kpPendingHolds(serverKey) && clean("CN5 applied")
        let returned5 = await back("cn5b")
        log.check("CN5 the server switched to while a turn runs: `pending`, held in the waiting storage meanwhile, applied at idle, then gone from it after the successful cleanup",
                  busy5?.code == "pending" && staged5 && applied5 && cleaned5 && returned5, "\(String(describing: busy5)) staged \(staged5) applied \(applied5) cleaned \(cleaned5)")

        // CN6 the server edited: idle, then while a turn runs.
        let r6 = PhoneProviderEntry.revision((ProviderServers.list() ?? []).first { $0.id == canary.id } ?? canary)
        await kpSend(phone, kpServerSave("cn6", name: "Canary edited", address: keyedAddress, server: canary.id, expectAddress: keyedAddress, expectRevision: r6))
        let edited = await kpAwait(phone, "cn6")
        guard await kpBusyTurn(manager, "CN6") else { return }
        let r6b = PhoneProviderEntry.revision((ProviderServers.list() ?? []).first { $0.id == canary.id } ?? canary)
        await kpSend(phone, kpServerSave("cn6b", name: "Canary edited twice", address: keyedAddress, server: canary.id,
                                         expectAddress: keyedAddress, expectRevision: r6b))
        let editedBusy = await kpAwait(phone, "cn6b")
        _ = await manager._testAwaitIdle(timeout: 30)
        await transportPause(1.0)
        let now6 = (ProviderServers.list() ?? []).first { $0.id == canary.id }
        log.check("CN6 its server edited from the phone (no key sent: the saved key is kept), while idle and while a turn runs: saved; the key went to the server's own address only, in the checks' authentication header; no file but the secret store holds it and the waiting storage does not",
                  edited?.code == "applied" && ["applied", "pending"].contains(editedBusy?.code ?? "") && now6?.name == "Canary edited twice"
                    && now6?.apiKey == serverKey && kpSeen(serverKey) == (3, 0) && clean("CN6") && !kpPendingHolds(serverKey),
                  "\(String(describing: edited)) \(String(describing: editedBusy)) seen \(kpSeen(serverKey))")

        // CN7 a fault: the cleanup of an applied waiting change fails.
        guard await kpBusyTurn(manager, "CN7") else { return }
        await sgRoute(phone, "cn7", [.init("provider", .string("opencode"))])
        let busy7 = await sgAwaitResult(phone, "cn7")
        SettingsWriter.afterSecretsWriteForTesting = { SettingsPendingStore.failWritesForTesting = true }
        _ = await manager._testAwaitIdle(timeout: 30)
        let applied7 = await transportEventually(20) { ProviderProfiles.activeProfile() == .opencode }
        await transportPause(0.4)
        let retained = kpPendingHolds(provider) && clean("CN7 retained")
        SettingsWriter.afterSecretsWriteForTesting = nil
        SettingsPendingStore.failWritesForTesting = false
        // The startup recovery of the next process (`startSettingsOwner`
        // runs it first).
        let recovered = (try? SettingsRecovery.run()) != nil
        let cleaned7 = !kpPendingHolds(provider) && clean("CN7 recovered")
        let returned7 = await back("cn7b")
        log.check("CN7 (fault) the cleanup after an applied waiting change fails: the record stays in the waiting storage with the canary, as the writer's recovery evidence (expected); the next recovery settles it and the canary is gone from the waiting storage",
                  busy7?.code == "pending" && applied7 && retained && recovered && cleaned7 && returned7,
                  "applied \(applied7) retained \(retained) recovered \(recovered) cleaned \(cleaned7)")

        // CN8 a fault: a waiting change is superseded, its drop can't be written.
        guard await kpBusyTurn(manager, "CN8", seconds: 4) else { return }
        await sgRoute(phone, "cn8", [.init("provider", .string("opencode"))])
        let busy8 = await sgAwaitResult(phone, "cn8")
        SettingsPendingStore.failWritesForTesting = true
        try? KeychainHelper.save(key: ProviderProfiles.opencodeReasoningEffortKey, value: "low")
        SettingsPendingStore.failWritesForTesting = false
        let tombstoned = !SettingsSupersede.tombstonedIds().isEmpty && kpPendingHolds(provider) && clean("CN8 retained")
        let flushed = (try? SettingsSupersede.flushUnflushedInvalidations()) != nil
        let cleaned8 = !kpPendingHolds(provider) && SettingsSupersede.tombstonedIds().isEmpty && clean("CN8 flushed")
        _ = await manager._testAwaitIdle(timeout: 30)
        await transportPause(0.6)
        log.check("CN8 (fault) a waiting switch is superseded by another client's change while its drop can't be written: the record stays, named by an invalidation tombstone (expected evidence); once flushed it is dropped, the canary is gone from the waiting storage and the switch never applies",
                  busy8?.code == "pending" && tombstoned && flushed && cleaned8 && rsLocalModel(),
                  "tombstoned \(tombstoned) flushed \(flushed) cleaned \(cleaned8) local \(rsLocalModel())")

        // CN9 removal, on the computer, through the same settings writer.
        let writer = manager.settingsWriter
        let commit: MenuSettings.Commit = { change, still in await writer.commit(change, stillValid: still) }
        let removedProvider = await MenuSettings.apply(["provider": ["profile": "opencode", "remove": true] as [String: Any]],
                                                       checkpoint: {}, commit: commit)
        let removedServer = await MenuSettings.apply(["server": ["action": "remove", "id": canary.id] as [String: Any]],
                                                     checkpoint: {}, commit: commit)
        await transportPause(0.3)
        var nowhere = true
        for (_, value) in canaries {
            let files = kpFilesHolding(value)
            if !files.allowed.isEmpty || !files.other.isEmpty { nowhere = false }
        }
        log.check("CN9 both removed on the computer (the menu's setup-api removal through this assistant's settings writer): afterwards neither canary is in any file under the config and data roots or the private TMPDIR, the secret store and the waiting storage included",
                  removedProvider["ok"] as? Bool == true && removedServer["ok"] as? Bool == true && nowhere,
                  "provider \(removedProvider["ok"] ?? "?") server \(removedServer["ok"] ?? "?")")

        // CN10 the places that must never hold a key.
        let modelTraffic = h.server.completeRequests.map { String(decoding: $0.body, as: UTF8.self) + $0.headers.values.joined() }.joined()
        let shown = phone.reports.reports.map { "\($0)" }.joined()
        let history = savedHistory().map(\.content).joined() + manager._testMessages.map(\.content).joined()
        let none = canaries.allSatisfy { !modelTraffic.contains($0.1) && !shown.contains($0.1) && !history.contains($0.1) }
        log.check("CN10 never in a model request (body or header), the conversation, or anything the phone was shown; at the fake provider only in the checks' authentication header (the provider canary once, the server canary three times, nothing elsewhere)",
                  none && kpSeen(provider) == (1, 0) && kpSeen(serverKey) == (3, 0),
                  "provider \(kpSeen(provider)) server \(kpSeen(serverKey))")

        // CN11 a provider that echoes the key, under the same scan.
        let echo = "sk-echo-" + Self.canaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        await kpSend(phone, kpKeyAdd("cn11", "openrouter", echo))
        let echoed = await kpAwait(phone, "cn11")
        let files = kpFilesHolding(echo)
        let shownAfter = phone.reports.reports.map { "\($0)" }.joined()
        log.check("CN11 a provider whose refusal repeats the key: only `key_refused` comes back; the key is in no file, nothing the phone was shown, and only in the check's authentication header at the provider",
                  echoed?.code == "key_refused" && files.allowed.isEmpty && files.other.isEmpty && !shownAfter.contains(echo)
                    && kpSeen(echo) == (1, 0), "\(String(describing: echoed)) files \(files)")
        // CN13 an OpenRouter key (the host listing, the preset host pin)
        // added from the phone, then removed on the computer.
        let routerKey = "sk-canary-" + Self.canaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        await kpSend(phone, kpKeyAdd("cn13", "openrouter", routerKey))
        let router = await kpAwait(phone, "cn13")
        let routerFiles = kpFilesHolding(routerKey)
        let removedRouter = await MenuSettings.apply(["provider": ["profile": "openrouter", "remove": true] as [String: Any]],
                                                     checkpoint: {}, commit: commit)
        let afterRouter = kpFilesHolding(routerKey)
        log.check("CN13 an OpenRouter key added from the phone (its host listing and preset host pin decided in the same save): applied, in the secret store and no other file, sent once in the check's header; after its removal on the computer, in no file at all",
                  router?.code == "applied" && routerFiles.other.isEmpty && routerFiles.allowed == ["secrets.json"]
                    && removedRouter["ok"] as? Bool == true && afterRouter.allowed.isEmpty && afterRouter.other.isEmpty && kpSeen(routerKey) == (1, 0),
                  "\(String(describing: router)) files \(routerFiles) after \(afterRouter)")

        // CN12 a check with a key (the server's model list is a GET with
        // the key), under the same scan: the scratch home's caches too.
        let checked = "sk-canary-" + Self.canaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        await kpSend(phone, kpServerCheck("cn12", address: keyedAddress, key: checked))
        let check = await kpAwait(phone, "cn12")
        await transportPause(0.5)
        let files12 = kpFilesHolding(checked)
        log.check("CN12 a `server_check` with a key (the model list asked with it, then one check): answered `checked`; it saved nothing, and the key is in no file of the scratch home (its caches included) or the private TMPDIR, and at the server only in authentication headers",
                  check?.code == "checked" && files12.allowed.isEmpty && files12.other.isEmpty && kpSeen(checked).elsewhere == 0
                    && kpSeen(checked).header >= 2, "\(String(describing: check)) files \(files12) seen \(kpSeen(checked))")

        // CN14 (S9a round 1, Codex note) a `server_check` whose server
        // answers its model list with the key in it, marked cacheable: the
        // key must reach no file, this process's URL cache included (the
        // scan reads it), and not the phone.
        let cached = "sk-canary-" + Self.canaryMarker + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        fake.extraHeaders = { request in
            request.target.hasSuffix("/models") ? "Cache-Control: public, max-age=3600\r\nLast-Modified: Mon, 01 Jan 2024 00:00:00 GMT\r\n" : nil
        }
        await kpSend(phone, kpServerCheck("cn14", address: fake.base + "/srv-echo/v1", key: cached))
        let check14 = await kpAwait(phone, "cn14")
        fake.extraHeaders = nil
        await transportPause(1.5)
        let files14 = kpFilesHolding(cached)
        let cacheRoots = Self.kpProcessCacheRoots()
        let shown14 = phone.reports.reports.map { "\($0)" }.joined()
        let keyedCached = URLCache.shared.cachedResponse(for: URLRequest(url: URL(string: fake.base + "/srv-echo/v1/models")!)) != nil
        // Positive control: the same cacheable reply asked WITHOUT a key
        // (a keyless check of an open server) is kept by the shared cache,
        // so "not kept" above is a real observation.
        fake.extraHeaders = { request in
            request.target.hasSuffix("/models") ? "Cache-Control: public, max-age=3600\r\nLast-Modified: Mon, 01 Jan 2024 00:00:00 GMT\r\n" : nil
        }
        await kpSend(phone, kpServerCheck("cn14o", address: fake.base + "/srv-open/v1"))
        _ = await kpAwait(phone, "cn14o")
        fake.extraHeaders = nil
        let openCached = URLCache.shared.cachedResponse(for: URLRequest(url: URL(string: fake.base + "/srv-open/v1/models")!)) != nil
        // (Linux: corelibs Foundation's shared URL cache kept no cacheable
        // reply in the S9a round-1 probe, the keyless control included, so
        // "not kept" would prove nothing there. CN14 then reports itself as
        // not run instead of passing on an empty observation. Only there,
        // and only when NEITHER reply is cached: a keyed reply that is
        // cached fails on every platform; on Darwin a missing control is a
        // failure, never a skip.)
        var skipped = false
        #if canImport(FoundationNetworking)
        skipped = !openCached && !keyedCached
        #endif
        if skipped {
            print("· CN14 not run on this platform: the shared URL cache kept no cacheable reply, not even the keyless control (keyed reply cached \(keyedCached)); the observation would prove nothing")
        } else {
        log.check("CN14 a `server_check` whose server lists the key as a model in a cacheable reply: answered `checked` without that model; the reply is not kept by the process's URL cache (a keyless cacheable reply is, the control), the key is in no file (this process's cache folders included) and in nothing the phone was shown",
                  check14?.code == "checked" && !keyedCached && openCached && files14.allowed.isEmpty && files14.other.isEmpty && !shown14.contains(cached)
                    && fake.requests.contains { $0.target.hasSuffix("/srv-echo/v1/models") && FakeProviderAnswers.key($0) == cached },
                  "\(String(describing: check14)) keyed reply cached \(keyedCached) keyless control cached \(openCached) files \(files14) cache roots \(cacheRoots.map(\.lastPathComponent))")
        }
        await kpClean(saved)
    }
}
