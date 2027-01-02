import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sign in with ChatGPT: an answer that breaks off and a computer that is
/// offline (2026-12-30), including a login renewal that falls into an outage.
extension SIWCSelftest {
    static func networkTests(_ root: URL, _ c: Checks) async throws {
        PatientRetry.sleepScaleForTesting = 0.01
        let waits = ChatRetrySelftest.Waits()
        PatientRetry.waitObserverForTesting = { waits.add($0) }
        // The Web researcher looks up the plan's model list before its request.
        let listBefore = SIWCModels.fetchOverride
        SIWCModels.fetchOverride = { _ in (Data(#"{"models":[{"slug":"gpt-6-luna","visibility":"list"}]}"#.utf8), 200) }
        defer { PatientRetry.sleepScaleForTesting = 1; PatientRetry.waitObserverForTesting = nil; SIWCModels.fetchOverride = listBefore }
        let webBody: [String: JSONValue] = ["model": .string("gpt-6-luna"), "input": .array([]), "stream": .bool(true)]
        let main = PatientRetry(admission: { nil })
        let wire = Wire(); wire.install()
        func send(_ source: SIWCCredentialSource, main isMain: Bool, _ replies: [Result<Data, Error>]) async -> (text: String?, error: Error?, sends: Int) {
            let context = ProviderExecutionContext.siwcContext(source: source, model: "gpt-6.1-sol", effort: nil, lane: .main,
                                                               textOnly: false, nativeToolMedia: false)
            var adapter = ResponsesAdapter(context: context)
            if isMain { adapter.networkWait = NetworkWait(main, endpoint: context.endpoint) }
            let before = wire.count
            wire.replies = replies; _ = waits.take()
            do {
                let answer = try await adapter.send(input: [user("x")], tools: [readTool], receipt: receipt())
                if case .text(let text, _, _, _, _, _, _, _) = answer { return (text, nil, wire.count - before) }
                return ("(tool calls)", nil, wire.count - before)
            } catch { return (nil, error, wire.count - before) }
        }
        let cut = Result<Data, Error>.failure(ResponsesFailure.disconnected)
        let noName = Result<Data, Error>.failure(URLError(.cannotFindHost))
        let (source, _) = try await liveSelection(clientId: "oaiappNetwork")

        var result = await send(source, main: true, [cut, .success(completed())])
        c.check("network: an answer that breaks off is asked for again", result.text == "OK" && result.sends == 2 && waits.take().isEmpty)
        result = await send(source, main: true, [cut, cut, cut, cut, .success(completed())])
        c.check("network: it breaks off four times → that failure, no fifth send",
                { if case ResponsesFailure.disconnected? = result.error { return true }; return false }() && result.sends == 4)
        result = await send(source, main: true, Array(repeating: noName, count: 5) + [.success(completed())])
        c.check("network: the main request waits out an outage", result.text == "OK" && result.sends == 6 && waits.take() == [1, 2, 4, 8, 15])
        result = await send(source, main: true, Array(repeating: noName, count: 12))
        c.check("network: after about two minutes it gives up in plain words", result.error is ProviderUnreachable && result.sends == 9)
        result = await send(source, main: false, Array(repeating: noName, count: 12))
        c.check("network: every other request keeps its four tries", (result.error as? URLError)?.code == .cannotFindHost && result.sends == 4)
        c.check("network: an outage opens no plan episode (background work is not paused)", (try? SIWCPlanState.admit(source, userTurn: false)) != nil)

        // The renewal is due and the outage hits it: SIX unsent tries.
        var unsent = SubscriptionError("Authentication network request failed; retry login"); unsent.notSent = true
        let offline = unsent
        final class Token: @unchecked Sendable {
            let lock = NSLock(); var tried = 0; var failures: Int
            init(_ failures: Int) { self.failures = failures }
            func fails() -> Bool { lock.lock(); defer { lock.unlock() }; tried += 1; failures -= 1; return failures >= 0 }
        }
        let (due, _) = try await liveSelection(clientId: "oaiappNetworkDue", sub: "user-sub-D", tokens: tokens("due", expiresIn: 10))
        let fake = FakeAuth(); fake.tokenReplies = [tokenReply("renewed", idToken: nil)]
        let real = fake.client.send, token = Token(6)
        SIWCAuthClient.sendOverride = { request, deadline in
            if token.fails() { throw offline }
            return try await real(request, deadline)
        }
        result = await send(due, main: true, [.success(completed())])
        let record = due.store.readTokens_unsafe(due.clientId)
        c.check("network: a renewal that falls into an outage is waited out, then done once",
                result.text == "OK" && result.sends == 1 && token.tried == 7 && fake.tokenCount() == 1 && waits.take() == [1, 2, 4, 8, 15, 30])
        c.check("network: the login is renewed and carries no trace of the outage",
                record?.tokens?.refresh == "synthetic-refresh-renewed" && record?.refreshOp == nil && record?.refreshRecovery == nil)

        // The provider refuses the token and the outage hits THAT renewal.
        func refused(_ client: String, offline failures: Int, main isMain: Bool, _ replies: [Result<Data, Error>])
            async throws -> (text: String?, error: Error?, sends: Int, renewals: Int, waits: [TimeInterval], access: String?) {
            let (s, _) = try await liveSelection(clientId: client, sub: "sub-" + client)
            let auth = FakeAuth(); auth.tokenReplies = [tokenReply(client, idToken: nil)]
            let answer = auth.client.send, token = Token(failures)
            SIWCAuthClient.sendOverride = { request, deadline in
                if token.fails() { throw offline }
                return try await answer(request, deadline)
            }
            let r = await send(s, main: isMain, replies)
            return (r.text, r.error, r.sends, auth.tokenCount(), waits.take(), wire.requests.last?.value(forHTTPHeaderField: "Authorization"))
        }
        let no = Result<Data, Error>.failure(ResponsesFailure.http(401, nil))
        var renewal = try await refused("oaiappNet401a", offline: 3, main: true, [no, .success(completed())])
        c.check("network: refused token, then an outage: renewed once when it is over, resent once with the new token",
                renewal.text == "OK" && renewal.sends == 2 && renewal.renewals == 1 && renewal.waits == [1, 2, 4]
                && renewal.access == "Bearer synthetic-access-oaiappNet401a")
        renewal = try await refused("oaiappNet401b", offline: 1, main: true, [no, no, .success(completed())])
        c.check("network: refused again after that renewal → sign in again, no third send",
                (renewal.error as? SIWCError)?.kind == .signInRequired && renewal.sends == 2 && renewal.renewals == 1)
        let (web, _) = try await liveSelection(clientId: "oaiappNet401w", sub: "sub-w")
        let webAuth = FakeAuth(); webAuth.tokenReplies = [tokenReply("web", idToken: nil)]
        let webAnswer = webAuth.client.send, webToken = Token(1)
        SIWCAuthClient.sendOverride = { request, deadline in
            if webToken.fails() { throw offline }
            return try await webAnswer(request, deadline)
        }
        var webBefore = wire.count
        wire.replies = [no, .success(completed())]
        let stage = try? await SubscriptionWebTransport.postSIWC(body: webBody, source: web,
                                                                 lane: .ephemeral(UUID()), timeout: 30, deadline: nil)
        webBefore = wire.count - webBefore
        c.check("network: the Web researcher's request survives it too, with an ordinary retry", stage != nil && webBefore == 2 && webAuth.tokenCount() == 1)

        // The login server fails, or its keys do after the token reply: whether
        // the old token still works is unknown. One try, nothing sent again,
        // and the one recovery is left for a later request, which then works.
        final class Down: @unchecked Sendable { var keys = false }
        func unsettled(_ client: String, web: Bool, due: Bool = false, keys: Bool = false) async throws -> String {
            let (s, _) = try await liveSelection(clientId: client, sub: "sub-" + client, tokens: due ? tokens("live-" + client, expiresIn: 10) : nil)
            let auth = FakeAuth(), down = Down(); down.keys = keys
            auth.tokenReplies = [keys ? tokenReply("lost") : (Data("{}".utf8), 503), tokenReply("later-" + client, idToken: nil)]
            let answer = auth.client.send
            SIWCAuthClient.sendOverride = { request, deadline in
                if down.keys, request.url?.absoluteString == SIWCEndpoint.discoveryURL { return (Data("{}".utf8), 503) }
                return try await answer(request, deadline)
            }
            let replies: [Result<Data, Error>] = due ? [.success(completed())] : [no, .success(completed())]
            func ask() async -> (Error?, Int) {
                guard web else { let r = await send(s, main: true, replies); return (r.error, r.sends) }
                let before = wire.count
                wire.replies = replies
                do {
                    _ = try await SubscriptionWebTransport.postSIWC(body: webBody, source: s,
                                                                    lane: .ephemeral(UUID()), timeout: 30, deadline: nil)
                    return (nil, wire.count - before)
                } catch { return (error, wire.count - before) }
            }
            let first = await ask(), renewals = auth.tokenCount(), record = s.store.readTokens_unsafe(client)
            down.keys = false
            let later = await ask()
            return "\((first.0 as? SIWCError)?.kind == .transient) sends \(first.1) renewals \(renewals) \(record?.refreshOp?.state ?? "-") recovery \(record?.refreshRecovery?.state ?? "unused")"
                + " | later \(later.0 == nil) sends \(later.1) renewals \(auth.tokenCount())"
        }
        let kept = "true sends 1 renewals 1 ambiguous recovery unused | later true sends 2 renewals 2"
        for (name, client, isWeb) in [("the main request", "oaiappNetU", false), ("the Web researcher", "oaiappNetW", true)] {
            var seen = try await unsettled(client + "503", web: isWeb)
            c.check("network: refused token, renewal answered with 503: one try, the recovery is kept (\(name))", seen == kept, seen)
            seen = try await unsettled(client + "keys", web: isWeb, keys: true)
            c.check("network: refused token, keys unavailable after the renewal: one try, the recovery is kept (\(name))", seen == kept, seen)
            seen = try await unsettled(client + "due", web: isWeb, due: true)
            c.check("network: a due renewal answered with 503: one try, the recovery is kept (\(name))",
                    seen == "true sends 0 renewals 1 ambiguous recovery unused | later true sends 1 renewals 2", seen)
            seen = try await unsettled(client + "duekeys", web: isWeb, due: true, keys: true)
            c.check("network: a due renewal, keys unavailable after it: one try, the recovery is kept (\(name))",
                    seen == "true sends 0 renewals 1 ambiguous recovery unused | later true sends 1 renewals 2", seen)
        }
        // The lookup of the model list meets an outage or a list that is down:
        // the web request goes on, and renews the login itself if needed.
        for down in ["offline", "list"] {
            let client = "oaiappNetList" + down
            let (s, _) = try await liveSelection(clientId: client, sub: "sub-" + client, tokens: down == "offline" ? tokens("live-" + client, expiresIn: 10) : nil)
            let auth = FakeAuth(), token = Token(down == "offline" ? 1 : 0); auth.tokenReplies = [tokenReply(client, idToken: nil)]
            let answer = auth.client.send, list = SIWCModels.fetchOverride
            SIWCAuthClient.sendOverride = { request, deadline in
                if token.fails() { throw offline }
                return try await answer(request, deadline)
            }
            if down == "list" { SIWCModels.fetchOverride = { _ in (Data(), 502) } }
            let before = wire.count
            wire.replies = [.success(completed())]
            let page = try? await SubscriptionWebTransport.postSIWC(body: webBody, source: s, lane: .ephemeral(UUID()), timeout: 30, deadline: nil)
            SIWCModels.fetchOverride = list
            c.check("network: the model list can't be had (\(down)): the web request goes on",
                    page != nil && wire.count == before + 1 && auth.tokenCount() == (down == "offline" ? 1 : 0), "\(wire.count - before) \(auth.tokenCount())")
        }
        // The new login may carry the SAME access token: renewed is renewed.
        for isWeb in [false, true] {
            let client = isWeb ? "oaiappNetSameW" : "oaiappNetSame"
            let (s, _) = try await liveSelection(clientId: client, sub: "sub-" + client)
            let auth = FakeAuth(); auth.tokenReplies = [tokenReply("live-" + client, idToken: nil, extra: ["refresh_token": "synthetic-refresh-second"])]
            let answer = auth.client.send
            SIWCAuthClient.sendOverride = { try await answer($0, $1) }
            var ok = false
            if isWeb {
                wire.replies = [no, cut, .success(completed())]
                ok = (try? await SubscriptionWebTransport.postSIWC(body: webBody, source: s,
                                                                   lane: .ephemeral(UUID()), timeout: 30, deadline: nil)) != nil
            } else { ok = await send(s, main: true, [no, cut, .success(completed())]).text == "OK" }
            c.check("network: renewed with an unchanged access token, then a broken answer: no second renewal (\(isWeb ? "web" : "main"))",
                    ok && auth.tokenCount() == 1, "\(ok) \(auth.tokenCount())")
        }

        // A paused plan lets a user turn send once. That send breaks off: the
        // user reads that, not "nothing was sent".
        let (paused, _) = try await liveSelection(clientId: "oaiappNetPaused", sub: "sub-p")
        _ = SIWCPlanState.observe(try SIWCPlanState.admit(paused, userTurn: false), .failure(SIWCError(.limitReached, SIWCError.limitMessage)))
        let job = try SIWCFence.shared.registerCurrentTask(paused, userTurn: true)
        result = await send(paused, main: true, [cut, .success(completed())])
        SIWCFence.shared.unregisterJob(job)
        c.check("network: a paused plan still allows one send only, and its real failure is reported",
                { if case ResponsesFailure.disconnected? = result.error { return true }; return false }() && result.sends == 1)
        let brokenJob = try SIWCFence.shared.registerCurrentTask(paused, userTurn: true)
        result = await send(paused, main: true, [.failure(ResponsesFailure.http(500, 0)), .success(completed())])
        SIWCFence.shared.unregisterJob(brokenJob)
        c.check("network: the same when that one send meets a server error",
                { if case ResponsesFailure.http(500, _)? = result.error { return true }; return false }() && result.sends == 1, "\(String(describing: result.error))")
        // That one send meets a refused token: the login is renewed although
        // the plan gate refuses the resend, so the next turn gets through.
        let (room, _) = try await liveSelection(clientId: "oaiappNetRoom", sub: "sub-r")
        _ = SIWCPlanState.observe(try SIWCPlanState.admit(room, userTurn: false), .failure(SIWCError(.limitReached, SIWCError.limitMessage)))
        let roomAuth = FakeAuth(); roomAuth.tokenReplies = [tokenReply("room", idToken: nil)]
        let roomAnswer = roomAuth.client.send
        SIWCAuthClient.sendOverride = { try await roomAnswer($0, $1) }
        let firstJob = try SIWCFence.shared.registerCurrentTask(room, userTurn: true)
        result = await send(room, main: true, [no, .success(completed())])
        SIWCFence.shared.unregisterJob(firstJob)
        let nextJob = try SIWCFence.shared.registerCurrentTask(room, userTurn: true)
        let next = await send(room, main: true, [.success(completed())])
        SIWCFence.shared.unregisterJob(nextJob)
        c.check("network: a paused plan and a refused token: one send, the login is renewed, the next turn gets through with it",
                (result.error as? SIWCError)?.message == SIWCError.renewedMessage && result.sends == 1 && next.text == "OK" && next.sends == 1
                && roomAuth.tokenCount() == 1 && wire.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-access-room",
                "\(String(describing: result.error)) \(result.sends) \(next) \(roomAuth.tokenCount())")
        // A pause that begins after the broken answer speaks for itself.
        let (other, _) = try await liveSelection(clientId: "oaiappNetOther", sub: "sub-o")
        ResponsesAdapter.siwcSendOverride = { _ in
            _ = SIWCPlanState.observe(try SIWCPlanState.admit(other, userTurn: false), .failure(SIWCError(.limitReached, SIWCError.limitMessage)))
            throw ResponsesFailure.disconnected
        }
        result = await send(other, main: true, [])
        wire.install()
        c.check("network: a pause that began after the broken answer is what the user reads",
                (result.error as? SIWCError)?.message == SIWCPlanState.pausedLimitMessage, "\(String(describing: result.error))")

        // After the token reply nothing counts as "not sent" any more: the old
        // token is already replaced, so the outage is an ambiguous outcome.
        let (late, _, g) = try await activeStore(root, clientId: SIWCSelftestVectors.clientId, tokens: tokens("late", expiresIn: 10))
        let lateAuth = FakeAuth(); lateAuth.tokenReplies = [tokenReply("late-new")]
        let lateReal = lateAuth.client.send
        let client = SIWCAuthClient(send: { request, deadline in
            if request.url?.absoluteString == SIWCEndpoint.discoveryURL { throw offline }
            return try await lateReal(request, deadline)
        })
        do {
            _ = try await late.credential(clientId: SIWCSelftestVectors.clientId, generation: g,
                refresh: SIWCSignIn.refresher(auth: client, clientId: SIWCSelftestVectors.clientId, previousScopes: SIWCEndpoint.fullScopes))
            c.check("network: an outage after the token reply is an unknown outcome, never \"not sent\"", false)
        } catch {
            c.check("network: an outage after the token reply is an unknown outcome, never \"not sent\"",
                    (error as? SubscriptionError)?.notSent == false && lateAuth.tokenCount() == 1
                    && late.readTokens_unsafe(SIWCSelftestVectors.clientId)?.refreshOp?.state == "ambiguous")
        }
        // Signed out while waiting: nothing more is sent with that login.
        let before = wire.count
        PatientRetry.sleepScaleForTesting = 0.5
        let key = source.fenceKey
        let signOut = Task { try? await Task.sleep(nanoseconds: 150_000_000); SIWCFence.shared.fenceAndBump(key) }
        result = await send(source, main: true, [noName, .success(completed())])
        await signOut.value
        PatientRetry.sleepScaleForTesting = 0.01
        c.check("network: a sign-out during the wait stops the request", (result.error as? SIWCError)?.kind == .signedOut && wire.count == before + 1)
        SIWCFence.shared.unfence(key)
    }
}
