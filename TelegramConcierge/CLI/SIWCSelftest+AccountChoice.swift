import BrigliaLink
import Foundation

extension SIWCSelftest {
    /// Direct only. All stores are under the runner's temporary XDG roots.
    /// No socket, callback listener, browser, signal registration or app.
    @MainActor
    static func accountChoiceTests(_ root: URL, _ c: Checks) async throws {
        try SelftestFolders.use(root.deletingLastPathComponent())
        let scratch = root.deletingLastPathComponent().standardizedFileURL.path + "/"
        guard AssistantProfile.isDefault, StoragePaths.configRoot.standardizedFileURL.path == scratch + "config/briglia",
              StoragePaths.dataRoot.standardizedFileURL.path == scratch + "data/briglia",
              MachinePaths.defaultConfigRoot().standardizedFileURL.path == scratch + "config/briglia",
              AssistantRegistry.Paths.live.root.standardizedFileURL.path.hasPrefix(scratch),
              AssistantProfile.extraConfigRoot("work").standardizedFileURL.path.hasPrefix(scratch),
              SIWCDevIssuer.state() == .unset else { throw SIWCSharedSwitch.refusal }
        let transport = OwnerSocket.transportForTesting
        OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.lost }
        defer { OwnerSocket.transportForTesting = transport }
        try resetLive()
        let owner = FakeSettingsOwner()
        let flow = flowFixture(owner, fake: FakeAuth(), sub: "new-subject")
        defer { withExtendedLifetime(owner) {} }
        try KeychainHelper.save(key: SIWCSurface.optInKey, value: "1")
        try await accountRequests(flow, c)
        try await accountLinks(flow, c)
        try await accountSelection(flow, c)
        try await accountRefresh(root, c)
        try await accountSwitch(flow, c)
    }

    private static func accountText(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func plainAccountText(_ text: String) -> Bool {
        !["id_token_hint", "login_hint", "example.invalid", "synthetic-", "eyJhbG", "switch_confirmation"].contains { text.contains($0) }
    }

    @MainActor
    private static func accountAPI(_ flow: SIWCFlow, _ request: [String: Any]) async -> [String: Any] {
        await SIWCSetupAPI.perform(request, forward: { .reply(await SIWCRemote.handle($0, flow: flow)) }, flow: flow)
    }

    /// Simulate a closed progress reader after capturing its event. This
    /// cancels exactly the attempt it saw, through the real wait path.
    @MainActor
    private static func accountWait(_ flow: SIWCFlow, _ options: [String: Any]) async throws -> (event: [String: Any], final: [String: Any]) {
        var request = options
        request["action"] = "siwc_start"
        request["wait"] = true
        var lines: [String] = []
        let prior = SIWCSetupAPI.progressForTesting
        SIWCSetupAPI.progressForTesting = { lines.append($0); return false }
        defer { SIWCSetupAPI.progressForTesting = prior }
        let final = await SIWCSetupAPI.perform(request, forward: { _ in .noOwner }, flow: flow, wait: {
            await SIWCSetupAPI.waitForSignIn($0, flow: $1, latch: WaitSignalLatch())
        })
        guard lines.count <= 1, let event = try JSONSerialization.jsonObject(with: Data((lines.first ?? "{}").utf8)) as? [String: Any]
        else { throw SIWCSharedSwitch.refusal }
        return (event, final)
    }

    @MainActor
    private static func accountRequests(_ flow: SIWCFlow, _ c: Checks) async throws {
        let empty = SIWCSetupAPI.statusFields()
        c.check("AC01 local feature and empty account", empty["siwc_account_v1"] as? Bool == true &&
                empty["chatgpt_account"] is NSNull && empty["chatgpt_switch_required"] as? Bool == false &&
                empty["chatgpt_shared_with"] as? [String] == [] && empty["chatgpt_switch_confirmation"] is NSNull)
        let proof = String(repeating: "a", count: 64)
        var malformed: [[String: Any]] = [
            ["switch_confirmation": proof], ["new": false, "switch_confirmation": proof],
            ["opens_link": true, "mode": "other"], ["opens_link": true, "mode": 1]
        ]
        for value in [0, 1, "true", NSNull(), [String]()] as [Any] {
            malformed += [["new": value], ["opens_link": value]]
        }
        for value in [proof.uppercased(), proof + " ", String(proof.dropLast()), "", NSNull(), 1] as [Any] {
            malformed.append(["new": true, "switch_confirmation": value])
        }
        var sent = 0, rejected = 0
        for var object in malformed {
            object["action"] = "siwc_start"
            let wire = try JSONSerialization.data(withJSONObject: object)
            guard let parsed = try JSONSerialization.jsonObject(with: wire) as? [String: Any] else { throw SIWCSharedSwitch.refusal }
            let reply = await SIWCSetupAPI.perform(parsed, forward: { _ in sent += 1; return .noOwner }, flow: flow)
            if errorCode(reply) == "invalid_value" { rejected += 1 }
        }
        c.check("AC02 strict flags and canonical proof before forwarding", sent == 0 && rejected == malformed.count)
        let duplicate = Data(#"{"action":"siwc_start","new":false,"new":true}"#.utf8)
        let bad = await SIWCRemote.handle(["action": "start", "opens_link": 1], flow: flow)
        let downgrade = await SIWCRemote.handle(["action": "start", "new": true, "switch_confirmation": proof], flow: flow)
        c.check("AC03 ambiguous input and wrong owner action refused",
                !SIWCSetupAPI.validEnvelope(["action": "siwc_start", "new": true], data: duplicate) &&
                bad["refused"] as? String == "invalid_value" && downgrade["refused"] as? String == "invalid_value" && signInClean())
        var oldBody: [String: Any] = [:]
        let old = await SIWCSetupAPI.perform(["action": "siwc_start"], forward: {
            oldBody = $0
            return .reply(["state": "waiting", "pending": "old"])
        }, flow: flow)
        c.check("AC04 unchanged legacy wire and reply", oldBody as? [String: String] == ["action": "start", "mode": "browser"] &&
                old["pending"] as? String == "old" && old["ok"] as? Bool == true && old["owner"] as? String == "daemon")
        let calls = Sends()
        let prior = OwnerSocket.transportForTesting
        OwnerSocket.transportForTesting = { body in
            guard body["type"] as? String == "siwc", body["action"] as? String == SIWCRemote.accountStart,
                  body["new"] as? Bool == true, body["opens_link"] as? Bool == true,
                  body["switch_confirmation"] as? String == proof, body["wait"] == nil else { throw OwnerSocket.Failure.lost }
            calls.add()
            return ["state": "failed", "message": "unknown Sign in with ChatGPT action"]
        }
        let refused = await SIWCSetupAPI.perform(["action": "siwc_start", "wait": true, "new": true,
                                                  "switch_confirmation": proof, "opens_link": true], flow: flow,
                                                 wait: { _, _ in ["unexpected_wait": true] })
        OwnerSocket.transportForTesting = prior
        c.check("AC05 older owner cannot reinterpret or retry a switch",
                calls.value == 1 && errorCode(refused) == "owner_protocol_unsupported" && signInClean())
        let fresh = await accountAPI(flow, ["action": "siwc_start", "opens_link": true])
        let freshText = try accountText(fresh)
        c.check("AC06 initial registration has no account hint", query(fresh["url"] as? String)["client_id"] == SIWCEndpoint.dynamicClient &&
                plainAccountText(freshText))
        _ = await flow.cancel()
    }

    @MainActor
    private static func accountLinks(_ flow: SIWCFlow, _ c: Checks) async throws {
        let id = SIWCSelftestVectors.clientId
        guard let expired = SIWCSelftestVectors.tokens["expired"] else { throw SIWCSharedSwitch.refusal }
        var original = tokens("account", expiresIn: -10)
        original.idToken = expired
        let (source, _) = try await liveSelection(clientId: id, tokens: original)
        let store = source.store
        let local = SIWCSetupAPI.statusFields()
        let display = try accountText(local)
        c.check("AC07 solo account display without credentials", local["chatgpt_account"] as? String == "user@example.invalid" &&
                local["chatgpt_switch_required"] as? Bool == false && local["chatgpt_switch_confirmation"] is NSNull &&
                !display.contains("synthetic-") && !display.contains(expired) && !display.contains(id))
        let plain = await accountAPI(flow, ["action": "siwc_start"])
        let plainText = try accountText(plain)
        c.check("AC08 ordinary browser stays plain", plainAccountText(plainText) && query(plain["url"] as? String)["client_id"] == id)
        _ = await flow.cancel()
        let open: [String: Any] = ["action": "siwc_start", "mode": "browser", "new": false, "opens_link": true]
        let reply = await accountAPI(flow, open)
        let link = reply["url"] as? String
        let q = query(link)
        c.check("AC09 local opener alone receives the bound expired ID token",
                link?.hasPrefix("https://auth.openai.com/api/accounts/authorize?") == true && q["client_id"] == id &&
                q["id_token_hint"] == expired && q["login_hint"] == nil && q["state"] == query(flow.status.url)["state"])
        let status = await accountAPI(flow, ["action": "siwc_status"])
        let paste = await accountAPI(flow, ["action": "siwc_paste", "text": "x"])
        let terminal = await SIWCTerminal.localOwner(flow).status()
        let phone = PhoneSignIn.attemptJSON(flow.status)?.encoded() ?? ""
        let menu = MenuWorkflow(env: MenuEnvironment(), runner: SetupJobRunner(secrets: [:]))
        menu.siwcFlow = flow
        let outputs = try [status, paste, terminal, menu.siwcPayload(), flow.status.json].map(accountText)
        c.check("AC10 polling, rejected paste, terminal, menu and phone share only the plain URL",
                outputs.allSatisfy(plainAccountText) && phone.contains("url") && plainAccountText(phone) &&
                status["url"] as? String == flow.status.url && flow.status.url != link && flow.isWaiting)
        let cancel = await flow.cancel()
        let done = try accountText(cancel.json)
        c.check("AC11 cancellation never repeats the browser link", plainAccountText(done) && cancel.url == nil && signInClean())
        let pasteStart = await accountAPI(flow, ["action": "siwc_start", "mode": "paste", "opens_link": true])
        let pasteText = try accountText(pasteStart)
        c.check("AC12 paste mode never carries a hint", pasteStart["state"] as? String == "waiting" && plainAccountText(pasteText))
        _ = await flow.cancel()
        let consent = await SIWCRemote.handle(["action": "start", "consent": true], flow: flow)
        let consentText = try accountText(consent)
        c.check("AC13 ordinary owner consent preserved", query(consent["url"] as? String)["prompt"] == "consent" && plainAccountText(consentText))
        _ = await flow.cancel()
        let waiting = try await accountWait(flow, ["opens_link": true])
        let finalText = try accountText(waiting.final)
        c.check("AC14 offline authorize event only, final answer clean",
                waiting.event["event"] as? String == "siwc_authorize" && query(waiting.event["url"] as? String)["id_token_hint"] == expired &&
                waiting.event["pending"] as? String == waiting.final["pending"] as? String && waiting.final["state"] as? String == "cancelled" &&
                waiting.final["owner"] as? String == "this_process" && plainAccountText(finalText) && signInClean())
        let other = try await accountWait(flow, ["new": true, "opens_link": true])
        let otherText = try accountText(other.event)
        c.check("AC15 fresh solo choice bypasses the saved client and hints",
                query(other.event["url"] as? String)["client_id"] == SIWCEndpoint.dynamicClient && plainAccountText(otherText))
        try tamper(store, id) { $0.tokens?.idToken = "synthetic-modified" }
        let damaged = await accountAPI(flow, open)
        c.check("AC16 no ID or fallback hint on a failed binding", plainAccountText(try accountText(damaged)))
        _ = await flow.cancel()
        try rewriteBound(store, id) { $0.tokens = original; $0.invalidClient = true }
        let invalid = await accountAPI(flow, open)
        let invalidText = try accountText(invalid)
        c.check("AC17 broken solo registration starts fresh and has no reusable email",
                SIWCSetupAPI.statusFields()["chatgpt_account"] is NSNull && query(invalid["url"] as? String)["client_id"] == SIWCEndpoint.dynamicClient &&
                plainAccountText(invalidText))
        _ = await flow.cancel()
        try rewriteBound(store, id) { $0.invalidClient = nil }
        _ = try await store.tombstone(id)
        let signedOut = SIWCSetupAPI.statusFields()
        let back = await accountAPI(flow, open)
        let bq = query(back["url"] as? String)
        c.check("AC18 signed-out local opener gets only the saved email", signedOut["chatgpt_account"] as? String == "user@example.invalid" &&
                bq["client_id"] == id && bq["login_hint"] == "user@example.invalid" && bq["id_token_hint"] == nil &&
                plainAccountText(flow.status.url ?? ""))
        _ = await flow.cancel()
        var finish: SIWCFlow.Status?
        let ordinary = await flow.start(mode: .browser, onFinish: { finish = $0 })
        let denied = callbackURL(ordinary).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")
        _ = await flow.paste(denied)
        let callback = try accountText(finish?.json ?? [:])
        c.check("AC19 signed-out default caller and finish callback keep plain output",
                plainAccountText(ordinary.url ?? "") && finish?.outcome == "browser_error" && plainAccountText(callback))
        let devAttempt = SIWCAttempt(id: "example", pending: "fixture", storeDirectory: store.directory, port: 62602,
            state: "state", nonce: "nonce", verifier: "verifier", expectedClientId: id, hostId: "host",
            hostFingerprint: "host", expiresAt: 0, prompt: nil)
        setenv(SIWCDevIssuer.variable, "http://127.0.0.1:8123", 1)
        let dev = SIWCSignIn.authorizeURL(devAttempt, idTokenHint: expired, loginHint: "user@example.invalid")
        unsetenv(SIWCDevIssuer.variable)
        c.check("AC20 development endpoint cannot receive either hint", dev.hasPrefix("http://127.0.0.1:8123/") && plainAccountText(dev))
    }

    @MainActor
    private static func accountSelection(_ flow: SIWCFlow, _ c: Checks) async throws {
        let store = SIWCStore.resolved()
        let latest = "oaiappInactive"
        var noID = tokens("inactive")
        noID.idToken = nil
        try await signIn(store, .live, clientId: latest, sub: "inactive", new: true, tokens: noID)
        guard var regs = try store.readRegistrations(), let index = regs.registrations.firstIndex(where: { $0.clientId == latest })
        else { throw SIWCSharedSwitch.refusal }
        regs.registrations[index].email = "inactive@example.invalid"
        try store.writeRegistrations(regs)
        try rewriteBound(store, latest) { $0.savedAt = store.nowSeconds + 60 }
        let request: [String: Any] = ["action": "siwc_start", "opens_link": true]
        let active = await accountAPI(flow, request)
        c.check("AC21 active signed-out account wins over a newer inactive login",
                SIWCSetupAPI.statusFields()["chatgpt_account"] as? String == "user@example.invalid" &&
                query(active["url"] as? String)["client_id"] == SIWCSelftestVectors.clientId)
        _ = await flow.cancel()
        var inactive = regs
        inactive.active = nil
        try store.writeRegistrations(inactive)
        let saved = await accountAPI(flow, request)
        let savedText = try accountText(saved)
        c.check("AC22 without a pointer display and start use the latest save, a missing ID alone gives no hint",
                SIWCSetupAPI.statusFields()["chatgpt_account"] as? String == "inactive@example.invalid" &&
                query(saved["url"] as? String)["client_id"] == latest && plainAccountText(savedText))
        _ = await flow.cancel()
        try store.writeRegistrations(regs)
    }

    private static func accountRefresh(_ root: URL, _ c: Checks) async throws {
        let id = SIWCSelftestVectors.clientId
        let old = tokens("keep", expiresIn: -1)
        let (store, _, generation) = try await activeStore(root, clientId: id, tokens: old)
        let fake = FakeAuth()
        fake.tokenReplies = [tokenReply("first", idToken: nil), tokenReply("second", idToken: nil), tokenReply("third")]
        let refresh = SIWCSignIn.refresher(auth: fake.client, clientId: id, previousScopes: old.scopes)
        let first = try await store.credential(clientId: id, generation: generation, refresh: refresh)
        c.check("AC23 omitted ID retained while the access and refresh tokens rotate",
                first.idToken == old.idToken && first.refresh == "synthetic-refresh-first" &&
                (try? store.readTokens())?.record(id)?.tokens == first && (try? store.validate(clientId: id, generation: generation)) != nil)
        let writes = WriteCounter()
        var interrupted = store
        interrupted.beforeTokenWrite = {
            writes.count += 1
            if writes.count == 3 { throw SIWCError(.local, "fixture write failure") }
        }
        await c.rejectsKind("AC24 interrupted final refresh write", .transient) {
            _ = try await interrupted.credential(clientId: id, generation: generation, rejectedAccess: first.access, refresh: refresh)
        }
        let checkpoint = try store.readTokens()?.record(id)?.pendingRotation
        let healed = try await store.credential(clientId: id, generation: generation, refresh: refresh)
        c.check("AC25 recovery promotes the sealed hint without another request",
                checkpoint?.tokens.idToken == old.idToken && checkpoint?.tokens == healed && healed.refresh == "synthetic-refresh-second" &&
                fake.tokenCount() == 2 && (try? store.readTokens())?.record(id)?.pendingRotation == nil)
        let verified = SIWCSignIn.refresher(auth: fake.client, clientId: id, previousScopes: old.scopes, clock: { vectorNow })
        let next = try await store.credential(clientId: id, generation: generation, rejectedAccess: healed.access, refresh: verified)
        c.check("AC26 fresh verified ID supersedes the retained one", next.idToken == SIWCSelftestVectors.tokens["good"] &&
                next.idToken != old.idToken && fake.tokenCount() == 3)
        await c.rejectsKind("AC27 old hint cannot authorize a different subject", .signInRequired) {
            _ = try await store.credential(clientId: id, generation: generation, rejectedAccess: next.access) { _ in
                var changed = tokens("wrong")
                changed.idToken = nil
                return SIWCRefreshed(tokens: changed, claims: claims(sub: "different"))
            }
        }
        let blocked = try store.readTokens()?.record(id)
        c.check("AC28 mismatching rotation stays blocked and leaves old credentials intact",
                blocked?.requiresLogin == true && blocked?.tokens == next && blocked?.pendingRotation == nil)
        let foreign = SIWCSurface.accountChoice(store: store)
        c.check("AC29 another store cannot supply the displayed account or a proposal",
                foreign.email == nil && foreign.switchRequired && foreign.proposal == nil)
    }

    @MainActor
    private static func accountSwitch(_ flow: SIWCFlow, _ c: Checks) async throws {
        let store = SIWCStore.resolved()
        let id = SIWCSelftestVectors.clientId
        guard let generation = try store.readTokens()?.record(id)?.generation else { throw SIWCSharedSwitch.refusal }
        let selection = SIWCSelection.activationDelta(.init(clientId: id, sub: SIWCSelftestVectors.sub, generation: generation,
            model: "gpt-6.1-sol", effort: "high", textOnly: false))
        try KeychainHelper.saveBatch(selection)
        let paths = AssistantRegistry.Paths.live
        try PrivateStorage.ensureDirectory(paths.root)
        try PrivateStorage.writeAtomically(Data("{".utf8), to: paths.registry)
        let damaged = SIWCSetupAPI.statusFields()
        let attempted = await accountAPI(flow, ["action": "siwc_start", "new": true])
        c.check("AC30 unreadable registry with no visible peers never implies solo",
                damaged["chatgpt_switch_required"] as? Bool == true && damaged["chatgpt_switch_confirmation"] is NSNull &&
                damaged["chatgpt_shared_with"] as? [String] == [] && attempted["state"] as? String == "failed" && signInClean())
        let work = AssistantProfile.extraConfigRoot("work")
        try PrivateStorage.ensureDirectory(work)
        let file = work.appendingPathComponent("secrets.json")
        let peer = try SIWCStore.encode(selection.compactMapValues { $0 })
        try PrivateStorage.writeAtomically(peer, to: file)
        let roster = AssistantRegistry.Document(version: 1, records: [
            AssistantRegistry.newRecord(name: "default", displayName: "Main"),
            AssistantRegistry.newRecord(name: "work", displayName: "Work")
        ])
        try AssistantRegistry.write(roster, paths)
        let fields = SIWCSetupAPI.statusFields()
        let proposal = try SIWCSharedSwitch.proposal()
        let proof = proposal.confirmation
        c.check("AC31 signed-out shared account shows the complete authentic proposal",
                fields["chatgpt_account"] as? String == "user@example.invalid" && fields["chatgpt_switch_required"] as? Bool == true &&
                fields["chatgpt_shared_with"] as? [String] == ["Main", "Work"] && fields["chatgpt_switch_confirmation"] as? String == proof)
        let request: [String: Any] = ["action": "siwc_start", "new": true, "switch_confirmation": proof, "opens_link": true]
        let missing = await accountAPI(flow, ["action": "siwc_start", "new": true])
        let offline = try await accountWait(flow, ["new": true])
        c.check("AC32 both paths require approval", missing["state"] as? String == "failed" && offline.event.isEmpty &&
                errorCode(offline.final) == "refused" && signInClean())
        var renamed = roster
        renamed.records[1].displayName = "Office"
        try AssistantRegistry.write(renamed, paths)
        let changed = await accountAPI(flow, request)
        c.check("AC33 renamed peer invalidates the displayed approval", changed["state"] as? String == "failed" && signInClean())
        try AssistantRegistry.write(roster, paths)
        try PrivateStorage.writeAtomically(Data("{".utf8), to: file)
        let uncertain = SIWCSetupAPI.statusFields()
        let unreadable = await accountAPI(flow, request)
        c.check("AC34 unreadable peer keeps switching blocked and hides both proposal fields",
                uncertain["chatgpt_switch_required"] as? Bool == true && uncertain["chatgpt_shared_with"] as? [String] == [] &&
                uncertain["chatgpt_switch_confirmation"] is NSNull && unreadable["state"] as? String == "failed" && signInClean())
        try PrivateStorage.writeAtomically(peer, to: file)
        let wait = try await accountWait(flow, request)
        let eventText = try accountText(wait.event)
        c.check("AC35 approved offline choice starts a fresh registration without hints",
                query(wait.event["url"] as? String)["client_id"] == SIWCEndpoint.dynamicClient && plainAccountText(eventText) &&
                !eventText.contains(proof) && wait.final["state"] as? String == "cancelled" && signInClean())
        _ = try await store.beginPending(owner: "work")
        let held = SIWCSetupAPI.statusFields()
        let busy = await accountAPI(flow, request)
        c.check("AC36 another owner's pending attempt cannot be displaced",
                held["chatgpt_switch_required"] as? Bool == true && held["chatgpt_switch_confirmation"] is NSNull &&
                held["chatgpt_shared_with"] as? [String] == [] && busy["state"] as? String == "failed" &&
                (try? store.readTokens())?.pendingLoginBy == "work")
        guard var tokensFile = try store.readTokens() else { throw SIWCSharedSwitch.refusal }
        tokensFile.pendingExpiresAt = 1
        try store.writeTokens(tokensFile)
        let expired = SIWCSetupAPI.statusFields()
        let start = await accountAPI(flow, request)
        flow.clock = { Int.max }
        _ = await flow.paste(callbackURL(flow.status, issued: "oaiappExpired"))
        if let pending = start["pending"] as? String { _ = await flow.waitForEnd(pending: pending) }
        flow.clock = { Int(Date().timeIntervalSince1970) }
        c.check("AC37 expired marker permits a new attempt but an expired callback cannot switch",
                expired["chatgpt_switch_confirmation"] as? String == proof && start["state"] as? String == "waiting" &&
                flow.status.outcome == "expired" && (try? store.readRegistrations())?.active == id && signInClean())
        try rewriteBound(store, id) { $0.invalidClient = true }
        let broken = SIWCSetupAPI.statusFields()
        let unapproved = await accountAPI(flow, ["action": "siwc_start", "opens_link": true])
        c.check("AC38 broken shared registration still offers a confirmed choice and never silently starts fresh",
                broken["chatgpt_account"] is NSNull && broken["chatgpt_switch_required"] as? Bool == true &&
                broken["chatgpt_switch_confirmation"] as? String == proof && broken["chatgpt_shared_with"] as? [String] == proposal.names &&
                unapproved["state"] as? String == "failed" && signInClean())
        let approved = await accountAPI(flow, request)
        let approvedText = try accountText(approved)
        c.check("AC39 forwarded approval starts a fresh registration and stays out of the reply",
                approved["ok"] as? Bool == true && approved["account_checked"] == nil && !approvedText.contains(proof) &&
                plainAccountText(approvedText) && query(approved["url"] as? String)["client_id"] == SIWCEndpoint.dynamicClient)
        _ = await flow.paste(callbackURL(flow.status, issued: "oaiappChosen"))
        let final = try accountText(flow.status.json)
        let active = try store.readRegistrations()
        c.check("AC40 switch activates the new shared account and the final reply has no hint or approval",
                flow.status.outcome == "signed_in" && active?.active == "oaiappChosen" && active?.sharedSwitch?.members.count == 2 &&
                !final.contains(proof) && plainAccountText(final) && signInClean())
        let stale = await accountAPI(flow, request)
        c.check("AC41 obsolete proposal cannot start after activation", stale["state"] as? String == "failed" && signInClean())
        let diagnostic = SIWCSurface.statusLines() + SIWCSurface.doctorLines().map { $0.text + ($0.hint ?? "") }
        let pending = try String(contentsOf: SettingsPendingStore.url, encoding: .utf8)
        let text = diagnostic.joined(separator: "\n") + pending + secretsText()
        c.check("AC42 diagnostic, chat status and pending files contain no account, link or approval",
                plainAccountText(text) && !text.contains(proof) && !text.contains("code_challenge="))
        try KeychainHelper.saveBatch(SIWCSelection.clearDelta(stored: KeychainHelper.strictSnapshot()))
        let initiating = try SIWCSharedSwitch.proposal()
        c.check("AC43 initiator remains named even without a saved selection",
                initiating.names == ["Main", "Work"] && initiating.confirmation != proof &&
                SIWCSetupAPI.statusFields()["chatgpt_switch_confirmation"] as? String == initiating.confirmation)
    }
}
