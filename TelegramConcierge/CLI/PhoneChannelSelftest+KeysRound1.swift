import BrigliaLink
import Foundation

// Stage S9a, correction round 1 (Codex round 1, C1 and C2), in the groups
// `manager-keys` and `manager-servers`.
//
// C1: a key replacement decided "switch to this provider" from the store it
// read before its check; a route changed meanwhile was undone (KC1), or a
// provider activated meanwhile kept its old key in the runtime slot while the
// phone was told `applied` (KC2). KC3 keeps the route change after the
// preparation (the writer refuses), KC0 is the plain control.
// C2: the check that a key is not also typed into a text field covered only
// the key the request carried, not the key already saved for the entry: a
// keyless server edit could send and save the saved key as its model (KS1)
// or name (KS2); an OpenAI key replacement could save the OLD key as its model
// (KS3). KS0 is the control (an ordinary keyless edit is saved).

extension PhoneManagerLab {
    /// The local test model as the keyed server "Loop" (in use), and an
    /// OpenAI key (web reading), as the menu requires for these lanes.
    func kcLoop(_ saved: [String: String]) async -> ProviderServers.Server? {
        _ = await SetupAPICore.apply(["openai": ["api_key": kpKey("good")] as [String: Any]], ownsLease: true)
        _ = await SetupAPICore.apply(["server": ["action": "save", "name": "Loop",
                                                 "base_url": saved[KeychainHelper.openAICompatibleBaseURLKey] ?? "",
                                                 "api_key": kpKey("loop"),
                                                 "model": saved[KeychainHelper.openAICompatibleModelKey] ?? "glm-5.3",
                                                 "protocol": ProviderWireProtocol.chatCompletions.rawValue, "activate": true] as [String: Any]],
                                     ownsLease: true)
        guard let loop = (ProviderServers.list() ?? []).first(where: { $0.name == "Loop" }), rsLocalModel() else { return nil }
        return loop
    }

    func kcRuntime() -> String? { KeychainHelper.load(key: KeychainHelper.openAICompatibleApiKeyKey) }

    /// KC0–KC3 (C1): the activation decision comes from the store the
    /// preparation captures, on OpenCode Go (no settings digest of its own,
    /// as KR6: nothing else masks a missing guard there).
    func kcActivation(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KC0 a phone paired", false); return }
        guard let loop = await kcLoop(saved) else { log.check("KC0 the local test model runs as the server Loop", false); return }
        let loopProfile = KeychainHelper.load(key: ProviderProfiles.activeProfileKey)
        let a = kpKey("good"), b = kpKey("good"), c = kpKey("good"), d = kpKey("good"), e = kpKey("good")
        await kpSend(phone, kpKeyAdd("kc0a", "opencode", a, model: OpenCodeGo.defaultModel))
        let added = await kpAwait(phone, "kc0a")
        await sgRoute(phone, "kc0b", [.init("provider", .string("opencode"))])
        let used = await sgAwaitResult(phone, "kc0b")

        // KC0: control. OpenCode in use, nothing moves during the request.
        var r = await kpProviderState(phone, "kc0s", "opencode")
        if case .string(let rev)? = r["revision"] { await kpSend(phone, kpKeyReplace("kc0", "opencode", b, revision: rev, model: OpenCodeGo.defaultModel)) }
        let plain = await kpAwait(phone, "kc0")
        log.check("KC0 (control) replacing the key of the provider in use with nothing changing meanwhile: `applied`, OpenCode stays in use and its runtime slot holds the new key",
                  added?.code == "applied" && used?.code == "applied" && plain?.code == "applied" && kpOpenCode() == b && kcRuntime() == b
                    && ProviderProfiles.activeProfile() == .opencode,
                  "add \(String(describing: added)) route \(String(describing: used)) replace \(String(describing: plain)) runtime \(kcRuntime() == b ? "new" : "other")")

        // KC1: OpenCode in use; the replacement is held after its check; the
        // owner switches to Loop meanwhile; released: Loop must stay in use.
        r = await kpProviderState(phone, "kc1s", "opencode")
        var held1 = false, routed1: PhoneManagerLab.KPResult? = nil, switched1 = false
        if case .string(let rev)? = r["revision"] {
            let hold = kpHold("kc1")
            await kpSend(phone, kpKeyReplace("kc1", "opencode", c, revision: rev, model: OpenCodeGo.defaultModel))
            held1 = await transportEventually(10) { hold.entered }
            await sgRoute(phone, "kc1r", [.init("server", .string(loop.id))])
            let route = await sgAwaitResult(phone, "kc1r")
            switched1 = route?.code == "applied" && rsLocalModel()
            hold.released = true
            routed1 = await kpAwait(phone, "kc1")
            PhoneKeys.afterCheckForTesting = nil
        }
        let keptLoop = rsLocalModel() && KeychainHelper.load(key: ProviderProfiles.activeProfileKey) == loopProfile
        log.check("KC1 (C1) a key replacement for the provider in use, held after its check while the owner switches to another server: when it goes on it does NOT switch back (the newer route stays); it is saved without switching (`applied`, the key in OpenCode's entry only) or refused `stale`",
                  held1 && switched1 && keptLoop
                    && ((routed1?.code == "applied" && kpOpenCode() == c) || (routed1?.code == "stale" && kpOpenCode() == b)),
                  "held \(held1) switched \(switched1) result \(String(describing: routed1)) local model in use \(rsLocalModel()) active \(KeychainHelper.load(key: ProviderProfiles.activeProfileKey) ?? "none")")

        // KC2: OpenCode not in use; the replacement is held after its check;
        // the owner switches to OpenCode meanwhile; released: the runtime
        // slot must hold the new key, or the phone must be told `stale`.
        // (Loop in use first, whatever KC1 left: on the code before the fix
        // KC1 switched back to OpenCode.)
        await sgRoute(phone, "kc2l", [.init("server", .string(loop.id))])
        let notInUse2 = await sgAwaitResult(phone, "kc2l")?.code == "applied" && rsLocalModel()
        r = await kpProviderState(phone, "kc2s", "opencode")
        let before2 = kpOpenCode()
        // (Another client switches with the plain activation, as `/provider`
        // does: it copies the entry into the runtime slots and leaves the
        // entry, so its revision, unchanged. The phone's own `route_set`
        // also saves the entry's settings, which moves the revision and
        // refuses the held replacement `stale` for another reason.)
        var held2 = false, routed2: PhoneManagerLab.KPResult? = nil, switched2 = false, sameRevision2 = false
        if case .string(let rev)? = r["revision"] {
            PhoneKeys.afterCheckForTesting = { id in
                guard id == "kc2" else { return }
                held2 = true
                try? ProviderProfiles.activate(.opencode)
                switched2 = ProviderProfiles.activeProfile() == .opencode && self.kcRuntime() == before2
                sameRevision2 = PhoneProviderEntry.revision(.opencode, store: KeychainHelper.loadSnapshot()) == rev
            }
            await kpSend(phone, kpKeyReplace("kc2", "opencode", d, revision: rev, model: OpenCodeGo.defaultModel))
            routed2 = await kpAwait(phone, "kc2")
            PhoneKeys.afterCheckForTesting = nil
        }
        let runtime2 = kcRuntime()
        log.check("KC2 (C1) a key replacement for a provider NOT in use, held after its check while the owner switches to that provider: when it goes on, either it is `applied` and the runtime slot holds the new key, or it is refused `stale` and nothing changed; never `applied` with the old key still in use",
                  notInUse2 && held2 && switched2 && sameRevision2 && ProviderProfiles.activeProfile() == .opencode
                    && ((routed2?.code == "applied" && kpOpenCode() == d && runtime2 == d)
                        || (routed2?.code == "stale" && kpOpenCode() == before2 && runtime2 == before2)),
                  "Loop in use first \(notInUse2) held \(held2) switched \(switched2) same revision \(sameRevision2) result \(String(describing: routed2)) entry \(kpOpenCode() == d ? "new" : "old") runtime \(runtime2 == d ? "new" : runtime2 == before2 ? "old" : "other")")

        // KC3: OpenCode in use; the route moves after the preparation, before
        // the commit (another client writes the route): the writer refuses.
        r = await kpProviderState(phone, "kc3s", "opencode")
        let before3 = kpOpenCode()
        if case .string(let rev)? = r["revision"], let loopProfile {
            PhoneKeys.beforeCommitForTesting = { id in
                if id == "kc3" { try? KeychainHelper.save(key: ProviderProfiles.activeProfileKey, value: loopProfile) }
            }
            await kpSend(phone, kpKeyReplace("kc3", "opencode", e, revision: rev, model: OpenCodeGo.defaultModel))
        }
        let routed3 = await kpAwait(phone, "kc3")
        PhoneKeys.beforeCommitForTesting = nil
        log.check("KC3 (C1) the route moves after the replacement was prepared and before its commit: the writer refuses it as `stale`; the other client's route and the stored key stay",
                  routed3?.code == "stale" && KeychainHelper.load(key: ProviderProfiles.activeProfileKey) == loopProfile && kpOpenCode() == before3,
                  "\(String(describing: routed3)) active \(KeychainHelper.load(key: ProviderProfiles.activeProfileKey) ?? "none")")
        await sgRestore(saved)
    }

    /// KS3 (C2): an OpenAI key replacement whose model is the OLD key.
    func ksOpenAIOldKey() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KS3 a phone paired", false); return }
        let old = kpKey("good"), new = kpKey("good")
        await kpSend(phone, kpKeyAdd("ks3a", "openai", old, model: "gpt-6.2-sol"))
        _ = await kpAwait(phone, "ks3a")
        let state = await kpProviderState(phone, "ks3s", "openai")
        guard case .string(let rev)? = state["revision"] else { log.check("KS3 the revision", false, "\(state)"); return }
        let checks = fake?.requests.count ?? -1
        let store = auStore()
        await kpSend(phone, kpKeyReplace("ks3", "openai", new, revision: rev, model: old))
        let result = await kpAwait(phone, "ks3")
        log.check("KS3 (C2) an OpenAI key replacement whose model is the key it replaces: `bad_request` before any check; nothing saved, nothing sent, and the old key in no answer",
                  result?.code == "bad_request" && fake?.requests.count == checks && auStore() == store
                    && kpSeen(old).elsewhere == 0 && !phone.reports.shown.contains { $0.text.contains(old) },
                  "\(String(describing: result)) requests \(checks)→\(fake?.requests.count ?? -1) old key in a request body \(kpSeen(old).elsewhere)")
    }

    /// KS0–KS2 (C2): a keyless edit of a keyed server whose model or name is
    /// the key saved for it.
    func ksStoredKey(_ saved: [String: String]) async {
        guard let fake else { return }
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("KS0 a phone paired", false); return }
        let keyed = fake.base + "/srv-keyed/v1"
        let k = "sk-good-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
        await kpSend(phone, kpServerSave("ks0a", name: "Saved key", address: keyed, key: k))
        _ = await kpAwait(phone, "ks0a")
        guard let server = (ProviderServers.list() ?? []).first(where: { $0.name == "Saved key" }) else {
            log.check("KS0 the keyed server", false); return
        }
        func leaked() -> Bool { phone.reports.shown.contains { $0.text.contains(k) } || kpSeen(k).elsewhere > 0 }

        // KS0: control (first, before anything could leak). An ordinary
        // keyless edit is checked with the saved key and saved.
        let current = server
        await kpSend(phone, kpServerSave("ks0", name: "Saved key two", address: keyed, model: "fake-model-2", server: server.id,
                                         expectAddress: keyed, expectRevision: PhoneProviderEntry.revision(current)))
        let plain = await kpAwait(phone, "ks0")
        let after = (ProviderServers.list() ?? []).first { $0.id == server.id }
        log.check("KS0 (control) an ordinary server edit without a key: checked with the saved key at its own address, saved; the key stays saved and is in no answer",
                  plain?.code == "applied" && after?.name == "Saved key two" && after?.model == "fake-model-2" && after?.apiKey == k && !leaked(),
                  "\(String(describing: plain))")
        // KS1: model = the saved key.
        let before1 = (ProviderServers.list() ?? []).first { $0.id == server.id } ?? server
        var store = auStore()
        var checks = fake.requests.count
        await kpSend(phone, kpServerSave("ks1", name: "Saved key two", address: keyed, model: k, server: server.id,
                                         expectAddress: keyed, expectRevision: PhoneProviderEntry.revision(before1)))
        let model = await kpAwait(phone, "ks1")
        log.check("KS1 (C2) a server edit without a key whose model is the key saved for that server: `bad_request` before any check; nothing saved, the saved key not sent as a model, and not in any answer",
                  model?.code == "bad_request" && fake.requests.count == checks && auStore() == store && !leaked(),
                  "\(String(describing: model)) requests \(checks)→\(fake.requests.count) key in a body \(kpSeen(k).elsewhere) shown \(phone.reports.shown.contains { $0.text.contains(k) })")

        // KS2: name = the saved key.
        let now = (ProviderServers.list() ?? []).first { $0.id == server.id } ?? server
        store = auStore()
        checks = fake.requests.count
        await kpSend(phone, kpServerSave("ks2", name: k, address: keyed, server: server.id,
                                         expectAddress: keyed, expectRevision: PhoneProviderEntry.revision(now)))
        let name = await kpAwait(phone, "ks2")
        log.check("KS2 (C2) a server edit without a key whose name is the key saved for that server: `bad_request` before any check; nothing saved and the key in no answer",
                  name?.code == "bad_request" && fake.requests.count == checks && auStore() == store && !leaked(),
                  "\(String(describing: name)) requests \(checks)→\(fake.requests.count) shown \(phone.reports.shown.contains { $0.text.contains(k) })")

        // KS4: a saved key of 8 characters or more inside a longer field.
        let now4 = (ProviderServers.list() ?? []).first { $0.id == server.id } ?? server
        store = auStore()
        checks = fake.requests.count
        await kpSend(phone, kpServerSave("ks4", name: now4.name, address: keyed, model: "x-" + k + "-q4", server: server.id,
                                         expectAddress: keyed, expectRevision: PhoneProviderEntry.revision(now4)))
        let inside = await kpAwait(phone, "ks4")
        log.check("KS4 (C2, the substring rule) a saved key of 8 characters or more anywhere inside a longer model: `bad_request` before any check; nothing saved and the key in no answer",
                  inside?.code == "bad_request" && fake.requests.count == checks && auStore() == store && !leaked(),
                  "\(String(describing: inside)) requests \(checks)→\(fake.requests.count)")

        // KS5, KS6: a saved key SHORTER than 8 characters (a server that
        // accepts any key: the fake's open path). Refused as the whole field;
        // accepted inside a longer field: the trade-off, on purpose, so an
        // ordinary model or name is not refused for containing a short word
        // that happens to be a saved key.
        let open = fake.base + "/srv-open/v1"
        let short = "ab" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(4))
        await kpSend(phone, kpServerSave("ks5a", name: "Short key", address: open, key: short))
        let savedShort = await kpAwait(phone, "ks5a")
        guard let shortServer = (ProviderServers.list() ?? []).first(where: { $0.name == "Short key" }), shortServer.apiKey == short else {
            log.check("KS5 a server with a short saved key", false, "\(String(describing: savedShort))"); await sgRestore(saved); return
        }
        store = auStore()
        checks = fake.requests.count
        await kpSend(phone, kpServerSave("ks5", name: "Short key", address: open, model: short, server: shortServer.id,
                                         expectAddress: open, expectRevision: PhoneProviderEntry.revision(shortServer)))
        let whole = await kpAwait(phone, "ks5")
        log.check("KS5 (C2, the short-key rule) a saved key shorter than 8 characters as the whole model: `bad_request` before any check; nothing saved",
                  short.count < 8 && whole?.code == "bad_request" && fake.requests.count == checks && auStore() == store,
                  "\(String(describing: whole)) requests \(checks)→\(fake.requests.count)")
        let contained = "llama-" + short + "-q4"
        await kpSend(phone, kpServerSave("ks6", name: "Short key", address: open, model: contained, server: shortServer.id,
                                         expectAddress: open, expectRevision: PhoneProviderEntry.revision(shortServer)))
        let accepted = await kpAwait(phone, "ks6")
        let after6 = (ProviderServers.list() ?? []).first { $0.id == shortServer.id }
        log.check("KS6 (control: the documented trade-off) the same short saved key only inside a longer model: accepted (`applied`, saved with that model), so an ordinary model is not refused for containing a short saved key",
                  accepted?.code == "applied" && after6?.model == contained && after6?.apiKey == short,
                  "\(String(describing: accepted))")
        await sgRestore(saved)
    }
}
