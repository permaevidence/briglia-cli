import Foundation

extension SIWCSelftest {
    /// Drive the real private page router in memory. No HTTP listener,
    /// browser, tool scan, child process, or provider transport.
    @MainActor
    private final class AccountBrowser {
        let menu: MenuWorkflow
        let auth: PageAuthorizer
        let router: QuickSetupRouter
        var cookie = ""
        let read: [String: Any] = ["action": "siwc_account"]

        init(_ flow: SIWCFlow, root: URL) throws {
            var env = MenuEnvironment()
            env.browserLikely = true
            env.language = "en"
            env.snapshot = { MenuSnapshot() }
            env.assistants.enabled = { false }
            env.phone.enabled = { false }
            env.security = { [:] }
            env.pendingLines = { _ in [] }
            let runner = SetupJobRunner(secrets: [:])
            menu = MenuWorkflow(env: env, runner: runner)
            menu.siwcFlow = flow
            auth = try PageAuthorizer(runner: runner)
            router = QuickSetupRouter(workflow: auth, pageDirectory: root) { 4242 }
            router.menu = menu
        }

        func connect() async throws {
            let token = await auth.launchToken
            guard let value = await auth.exchange(token: token) else { throw SIWCSharedSwitch.refusal }
            cookie = value
        }

        func response(_ body: [String: Any]?, header: Bool = true) async throws -> QuickSetupRouter.Response {
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            var headers = ["host": "127.0.0.1:4242", "origin": "http://127.0.0.1:4242", "content-type": "application/json"]
            if header { headers["x-briglia-quick-setup"] = "1" }
            return await router.handle(.init(method: body == nil ? "GET" : "POST",
                path: body == nil ? "/api/menu/status" : "/api/menu", query: nil, headers: headers,
                body: data, cookieBQS: cookie, contentLength: data.count))
        }

        func post(_ body: [String: Any]) async throws -> [String: Any] {
            let r = try await response(body)
            guard r.status == 200, let result = try JSONSerialization.jsonObject(with: r.body) as? [String: Any]
            else { throw SIWCSharedSwitch.refusal }
            return result
        }

        func card() async throws -> [String: Any] {
            let reply = try await post(read)
            guard reply["ok"] as? Bool == true, reply["status"] == nil,
                  let card = reply["siwc_account"] as? [String: Any], card["basis"] is String else { throw SIWCSharedSwitch.refusal }
            return card
        }

        func start(_ card: [String: Any], fresh: Bool = true) -> [String: Any] {
            var body: [String: Any] = ["action": "siwc_continue"]
            body["account_basis"] = card["basis"]
            if fresh {
                body["new"] = true
                body["switch_confirmation"] = card["switch_confirmation"]
            }
            return body
        }

        func cancel() async throws {
            guard let pending = menu.siwcFlow.status.pending else { throw SIWCSharedSwitch.refusal }
            _ = try await post(["action": "siwc_cancel", "pending": pending])
        }

        func finish(_ id: String) async throws -> [String: Any] {
            let status = menu.siwcFlow.status
            guard let pending = status.pending else { throw SIWCSharedSwitch.refusal }
            return try await post(["action": "siwc_paste", "text": SIWCSelftest.callbackURL(status, issued: id), "pending": pending])
        }
    }

    private static func menuJSON(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private static func cleanMenuReply(_ text: String) -> Bool {
        !["example.invalid", "synthetic-", "synthetic.id.", "id_token_hint", "login_hint", "switch_confirmation",
          "siwc_account", "account_basis", "CODE-1"].contains { text.contains($0) }
    }

    /// Direct only, in the selftest runner's fresh temporary roots.
    @MainActor
    static func menuAccountTests(_ root: URL, _ c: Checks) async throws {
        try SelftestFolders.use(root.deletingLastPathComponent())
        let scratch = root.deletingLastPathComponent().standardizedFileURL.path + "/"
        guard AssistantProfile.isDefault, !MenuChild.active, SIWCDevIssuer.state() == .unset,
              StoragePaths.configRoot.standardizedFileURL.path == scratch + "config/briglia",
              StoragePaths.dataRoot.standardizedFileURL.path == scratch + "data/briglia",
              MachinePaths.defaultConfigRoot().standardizedFileURL.path == scratch + "config/briglia",
              AssistantRegistry.Paths.live.root.standardizedFileURL.path.hasPrefix(scratch),
              AssistantProfile.extraConfigRoot("work").standardizedFileURL.path.hasPrefix(scratch) else { throw SIWCSharedSwitch.refusal }
        let transport = OwnerSocket.transportForTesting
        let hook = MenuWorkflow.afterPerformForTesting
        defer { OwnerSocket.transportForTesting = transport; MenuWorkflow.afterPerformForTesting = hook }
        OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.lost }
        try resetLive()
        let owner = FakeSettingsOwner()
        defer { withExtendedLifetime(owner) {} }
        let flow = flowFixture(owner, fake: FakeAuth(), sub: "new-menu-user")
        let page = try AccountBrowser(flow, root: root)
        let denied = try await page.response(page.read)
        try await page.connect()
        let csrf = try await page.response(page.read, header: false)
        c.check("MA01 card uses menu cookie and POST checks", denied.status == 404 && csrf.status == 403)
        try KeychainHelper.save(key: ProviderProfiles.activeProfileKey, value: "chatgpt")
        let legacy = try await page.post(page.read)
        c.check("MA02 legacy stays on its own route without a card", legacy["siwc_account"] == nil &&
                page.menu.siwcPayload()["route"] as? String == "legacy" && signInClean())
        try KeychainHelper.save(key: SIWCSurface.optInKey, value: "1")
        let first = try await page.post(["action": "siwc_continue"])
        let firstText = try menuJSON(first)
        c.check("MA03 first use still starts directly", first["ok"] as? Bool == true && flow.status.mode == .browser &&
                query(flow.status.url)["client_id"] == SIWCEndpoint.dynamicClient && cleanMenuReply(firstText))
        try await page.cancel()
        let (source, _) = try await liveSelection(clientId: "oaiappMenuOld")
        let store = source.store
        try await store.requireLogin(source.clientId, generation: source.generation)
        let expired = try await page.card()
        c.check("MA04 expired account on the private card only", expired["login"] as? String == "sign_in_required" &&
                expired["email"] as? String == "user@example.invalid" && expired["switch_required"] as? Bool == false)
        let status = try await page.response(nil)
        let text = String(decoding: status.body, as: UTF8.self) + (try menuJSON(page.menu.status()))
        c.check("MA05 GET and ordinary status have no private details", cleanMenuReply(text) && !text.contains("urn:uuid:") &&
                !text.contains(expired["basis"] as? String ?? ""))
        let reuse = try await page.post(page.start(expired, fresh: false))
        let reuseText = try menuJSON(reuse)
        c.check("MA06 ordinary renewal opens only this attempt and the plain URL",
                reuse["siwc_started"] as? String == flow.status.pending && flow.isWaiting &&
                query(flow.status.url)["client_id"] == source.clientId && cleanMenuReply(reuseText))
        let otherCancel = try await page.post(["action": "siwc_cancel", "pending": "another-attempt"])
        c.check("MA07 late cancel cannot end a newer attempt", otherCancel["ok"] as? Bool == false && flow.isWaiting)
        try await page.cancel()
        _ = try await store.tombstone(source.clientId)
        let signedOut = try await page.card()
        let cardText = try menuJSON(signedOut)
        c.check("MA08 signed out keeps email without client, host or credential",
                signedOut["login"] as? String == "signed_out" && signedOut["email"] as? String == "user@example.invalid" &&
                !cardText.contains(source.clientId) && !cardText.contains("urn:uuid:") && !cardText.contains("synthetic"))
        let solo = page.start(signedOut)
        let start = try await page.post(solo)
        c.check("MA09 solo different account is fresh without a confirmation", start["ok"] as? Bool == true &&
                signedOut["switch_confirmation"] == nil && query(flow.status.url)["client_id"] == SIWCEndpoint.dynamicClient)
        try await page.cancel()
        let replay = try await page.post(solo)
        c.check("MA10 cancelled card cannot be replayed", replay["ok"] as? Bool == false && signInClean())
        try await menuSharedAccount(page, source, c)
    }

    @MainActor
    private static func menuSharedAccount(_ page: AccountBrowser, _ source: SIWCCredentialSource, _ c: Checks) async throws {
        let store = source.store, flow = page.menu.siwcFlow
        guard let generation = try store.readTokens()?.record(source.clientId)?.generation else { throw SIWCSharedSwitch.refusal }
        let choice = SIWCSelection.Choice(clientId: source.clientId, sub: "user-sub-A", generation: generation,
                                         model: "gpt-6.1-sol", effort: "medium", textOnly: false)
        let delta = SIWCSelection.activationDelta(choice)
        try KeychainHelper.saveBatch(delta)
        let work = AssistantProfile.extraConfigRoot("work")
        try PrivateStorage.ensureDirectory(work)
        let file = work.appendingPathComponent("secrets.json")
        let peer = try SIWCStore.encode(delta.compactMapValues { $0 })
        try PrivateStorage.writeAtomically(peer, to: file)
        let paths = AssistantRegistry.Paths.live
        try PrivateStorage.ensureDirectory(paths.root)
        let roster = AssistantRegistry.Document(version: 1, records: [
            AssistantRegistry.newRecord(name: "default", displayName: "Main"),
            AssistantRegistry.newRecord(name: "work", displayName: "<Work> & 🐼")
        ])
        try AssistantRegistry.write(roster, paths)
        var renamed = roster
        renamed.records[1].displayName = "Office"
        let initial = try await page.card()
        let proposal = try SIWCSharedSwitch.proposal()
        c.check("MA11 private browser card carries the complete proposal", initial["name_count"] as? Int == 2 &&
                initial["names"] as? [String] == ["Main", "<Work> & 🐼"] && initial["switch_required"] as? Bool == true &&
                initial["switch_confirmation"] as? String == proposal.confirmation)
        let scope = MenuWorkflow.RequestScope(authority: { nil }, basis: { _ in nil })
        let generationID = await page.auth.generation
        let spoof: [String: Any] = ["action": "siwc_account", "scope": "menu", "generation": generationID]
        let phone = await page.menu.handle(spoof, generation: generationID, scope: scope)
        let local = MenuWorkflow(env: page.menu.env, runner: SetupJobRunner(secrets: [:]))
        let terminal = await local.handle(spoof)
        let unattached = await local.handle(spoof, generation: generationID)
        c.check("MA12 a body cannot grant browser scope", phone?["ok"] as? Bool == false && terminal?["ok"] as? Bool == false &&
                phone?["siwc_account"] == nil && terminal?["siwc_account"] == nil && unattached?["siwc_account"] == nil)
        MenuWorkflow.afterPerformForTesting = { action in
            if action == "siwc_account" { page.menu.validity.revokeAll() }
        }
        let revoked = try await page.response(page.read)
        MenuWorkflow.afterPerformForTesting = nil
        c.check("MA13 revoked admission suppresses a late private reply", revoked.status == 404 && revoked.body.isEmpty)
        let old = try await page.card()
        _ = await page.auth.rotate()
        try await page.connect()
        let stale = try await page.post(page.start(old))
        c.check("MA14 new cookie cannot redeem old generation evidence", stale["ok"] as? Bool == false && signInClean())
        let current = try await page.card()
        let approved = page.start(current)
        var missing = approved
        missing["switch_confirmation"] = nil
        let unconfirmed = try await page.post(missing)
        c.check("MA15 fresh registration requires confirmation", unconfirmed["ok"] as? Bool == false && signInClean())
        var malformed = approved
        malformed["new"] = 1
        let number = try await page.post(malformed)
        malformed["new"] = nil
        let omitted = try await page.post(malformed)
        c.check("MA16 confirmation requires explicit JSON true", number["ok"] as? Bool == false && omitted["ok"] as? Bool == false && signInClean())
        try AssistantRegistry.write(renamed, paths)
        let changed = try await page.post(approved)
        c.check("MA17 changed display invalidates the click", changed["ok"] as? Bool == false && signInClean())
        try AssistantRegistry.write(roster, paths)
        try PrivateStorage.writeAtomically(Data("{".utf8), to: file)
        let partial = try await page.card()
        let uncertain = try await page.post(page.start(partial))
        c.check("MA18 incomplete evidence never implies solo", partial["switch_required"] as? Bool == true &&
                partial["names"] == nil && partial["switch_confirmation"] == nil && uncertain["ok"] as? Bool == false && signInClean())
        try PrivateStorage.writeAtomically(peer, to: file)
        MenuWorkflow.afterPerformForTesting = { action in
            if action == "siwc_continue" { try? AssistantRegistry.write(renamed, paths) }
        }
        let late = try await page.post(approved)
        MenuWorkflow.afterPerformForTesting = nil
        c.check("MA19 rename after start prevents browser opening and releases the marker",
                late["ok"] as? Bool == false && late["siwc_started"] == nil && flow.status.state == "cancelled" && signInClean())
        try AssistantRegistry.write(roster, paths)
        let card = try await page.card()
        let waiting = try await page.post(page.start(card))
        try AssistantRegistry.write(renamed, paths)
        _ = try await page.finish("oaiappMenuObsolete")
        c.check("MA20 renamed while waiting cannot activate the saved login", waiting["ok"] as? Bool == true &&
                flow.status.outcome == "saved" && (try? store.readRegistrations())?.active == source.clientId && signInClean())
        try rewriteBound(store, source.clientId) { $0.invalidClient = true }
        let broken = try await page.card()
        let implicit = try await page.post(page.start(broken, fresh: false))
        let noFlag = try await page.post(["action": "siwc_continue"])
        c.check("MA21 invalid client cannot implicitly start fresh", broken["login"] as? String == "invalid_client" &&
                broken["email"] == nil && implicit["ok"] as? Bool == false && noFlag["ok"] as? Bool == false && signInClean())
        let request = page.start(broken)
        let started = try await page.post(request)
        let startedText = try menuJSON(started)
        let duplicate = try await page.post(request)
        c.check("MA22 one approved fresh attempt with no hint or echoed approval", started["ok"] as? Bool == true &&
                query(flow.status.url)["client_id"] == SIWCEndpoint.dynamicClient && started["siwc_started"] as? String == flow.status.pending &&
                duplicate["ok"] as? Bool == false && cleanMenuReply(startedText) && !startedText.contains(broken["switch_confirmation"] as? String ?? ""))
        let finished = try await page.finish("oaiappMenuApproved")
        let active = try store.readRegistrations()
        c.check("MA23 paste activates the approved shared switch", flow.status.outcome == "signed_in" &&
                active?.active == "oaiappMenuApproved" && active?.sharedSwitch?.members.count == 2 && signInClean())
        let finalText = try menuJSON(finished) + menuJSON(page.menu.status()) + secretsText()
        c.check("MA24 final response and settings keep account card and proof private",
                cleanMenuReply(finalText) && !finalText.contains(broken["switch_confirmation"] as? String ?? "") &&
                !finalText.contains(broken["basis"] as? String ?? "") && (try? Data(contentsOf: file)) == peer)
        let next = try await page.card()
        var wrong = page.start(next)
        wrong["switch_confirmation"] = proposal.confirmation
        let foreign = try await page.post(wrong)
        c.check("MA25 current card cannot carry another proposal", foreign["ok"] as? Bool == false && signInClean())
        var hidden = false
        MenuWorkflow.afterPerformForTesting = { action in
            if action == "siwc_continue" {
                let early = page.menu.siwcPayload()["flow"] as? [String: Any]
                hidden = early?["state"] as? String == "starting" && early?["url"] == nil
                page.menu.validity.revokeAll()
            }
        }
        let lost = try await page.response(page.start(next))
        MenuWorkflow.afterPerformForTesting = nil
        c.check("MA26 neither a poll nor a revoked reply opens an unverified attempt", hidden && lost.status == 404 && signInClean())
        let refreshed = try await page.card()
        let opened = try await page.post(page.start(refreshed))
        _ = await page.auth.rotate()
        c.check("MA27 rotating the menu cancels its own waiting switch", opened["ok"] as? Bool == true &&
                flow.status.state == "cancelled" && signInClean())
        let other = await flow.start(mode: .paste)
        _ = await page.auth.rotate()
        c.check("MA28 another surface's waiting sign-in survives rotation",
                other.state == "waiting" && flow.isWaiting && flow.status.pending == other.pending)
        _ = await flow.cancel()
    }
}
