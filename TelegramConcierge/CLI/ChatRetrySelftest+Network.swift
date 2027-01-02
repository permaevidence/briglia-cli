import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An answer that breaks off and a computer that is offline (2026-12-30:
/// the main conversation gave up at once on both). Real senders; the broken
/// answers come from a loopback server, the outage from
/// `ModelRetry.failSendForTesting`. The ChatGPT route is in `__siwc-selftest`
/// ("network") and, as a whole turn, in the mid-turn selftest.
extension ChatRetrySelftest {
    /// The next `count` sends fail with `error`; `tried` counts all of them.
    final class Outage: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        private let error: Error
        private(set) var tried = 0
        init(_ count: Int, _ error: Error = URLError(.cannotFindHost)) { left = count; self.error = error }
        func install() { ModelRetry.failSendForTesting = { [self] in next() } }
        private func next() -> Error? {
            lock.lock(); defer { lock.unlock() }
            tried += 1
            guard left > 0 else { return nil }
            left -= 1
            return error
        }
    }

    static func sse(_ events: [[String: Any]]) -> String {
        events.map { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: .sortedKeys), as: UTF8.self) + "\n\n" }.joined()
    }

    static func networkChecks(service: OpenRouterService, conversation: PreparedConversation, chatServer: CaptureServer,
                              chatContext: ProviderExecutionContext, check: (String, Bool, String) -> Void) async throws {
        PatientRetry.sleepScaleForTesting = 0.01
        let waits = Waits()
        PatientRetry.waitObserverForTesting = { waits.add($0) }
        defer {
            PatientRetry.sleepScaleForTesting = 1
            PatientRetry.waitObserverForTesting = nil
            ModelRetry.failSendForTesting = nil
        }
        let admission = Admission()
        let main = PatientRetry(admission: { admission.read() })

        print("\n9. Which failures are sent again")
        var unsent = SubscriptionError("offline"); unsent.notSent = true
        check("9.1 an outage: offline, name not found, a login renewal that never left the computer",
              [URLError(.notConnectedToInternet), URLError(.cannotFindHost), URLError(.dnsLookupFailed), unsent as Error].allSatisfy(ModelRetry.isOffline), "")
        check("9.2 not an outage: refused or lost connection, timeout, broken answer, any other login failure",
              ![URLError(.cannotConnectToHost), URLError(.networkConnectionLost), URLError(.timedOut), ResponsesFailure.disconnected,
                SubscriptionError("ChatGPT requires a new login")].contains(where: ModelRetry.isOffline), "")
        check("9.3 sent again: a broken-off answer, an outage, a lost or refused connection, a timeout",
              [ResponsesFailure.disconnected, URLError(.cannotFindHost), URLError(.networkConnectionLost), URLError(.cannotConnectToHost),
               URLError(.timedOut)].allSatisfy(ModelRetry.isTransport), "")
        check("9.4 never sent again: a stop, a bad certificate, an invalid or refused answer",
              ![CancellationError(), URLError(.cancelled), URLError(.serverCertificateUntrusted), ResponsesFailure.malformed("x"),
                ResponsesFailure.failed("x"), ResponsesFailure.http(400, nil), ResponsesFailure.overflow].contains(where: ModelRetry.isTransport), "")
        check("9.5 only the main request waits for the network, and not for a server at home",
              NetworkWait(main, endpoint: "https://api.openai.com/v1") != nil && NetworkWait(nil, endpoint: "https://api.openai.com/v1") == nil
                  && NetworkWait(main, endpoint: "http://localhost:1234/v1") == nil && NetworkWait(main, endpoint: "http://studio.local:1234/v1") == nil, "")
        check("9.6 the wait is about two minutes", NetworkWait.delays.reduce(0, +) == 120, "\(NetworkWait.delays)")

        // ---- Responses against a real server.
        let server = try WebFixtureServer()
        defer { server.stop() }
        let started: [String: Any] = ["type": "response.created", "sequence_number": 0, "response": ["id": "resp_cut", "status": "in_progress"]]
        let call: [String: Any] = ["type": "response.output_item.done", "sequence_number": 2, "output_index": 1,
                                   "item": ["type": "function_call", "id": "fc_cut", "call_id": "call_cut", "status": "completed",
                                            "name": "read_file", "arguments": "{}"]]
        let words: [String: Any] = ["type": "response.output_text.delta", "sequence_number": 1, "item_id": "msg_cut", "output_index": 0,
                                    "content_index": 0, "delta": "HALF AN ANSWER"]
        let cut = sse([started, words, call])
        final class Script: @unchecked Sendable {
            private let lock = NSLock(); private var rows: [WebFixtureServer.Response] = []
            func set(_ value: [WebFixtureServer.Response]) { lock.lock(); rows = value; lock.unlock() }
            func next() -> WebFixtureServer.Response {
                lock.lock(); defer { lock.unlock() }
                return rows.isEmpty ? .init(status: 400, body: #"{"error":{"message":"script is empty"}}"#) : rows.removeFirst()
            }
        }
        let script = Script()
        server.route = { _ in script.next() }
        // Ends cleanly (the case of 2026-12-30) / dies in the middle.
        let ended = WebFixtureServer.Response(contentType: "text/event-stream", body: "", chunks: [(cut, nil)])
        let died = WebFixtureServer.Response(contentType: "text/event-stream", body: cut, disconnectAfterHeaders: true)
        let good = WebFixtureServer.Response(body: WebFixtureServer.responsesBody("Visible answer", id: "whole"))
        let context = ProviderExecutionContext.responsesAPI(baseURL: "http://127.0.0.1:\(server.port)/v1", key: "synthetic-responses-key",
                                                            model: "gpt-network", lane: .main)
        func drive(_ rows: [WebFixtureServer.Response], wait: Bool = false, outage: Outage? = nil,
                   change: (inout ProviderExecutionContext) -> Void = { _ in }) async -> (text: String?, error: Error?) {
            server.clear(); script.set(rows); _ = waits.take()
            if let outage { outage.install() } else { ModelRetry.failSendForTesting = nil }
            defer { ModelRetry.failSendForTesting = nil }
            var used = context; change(&used)
            var adapter = ResponsesAdapter(context: used)
            if wait { adapter.networkWait = NetworkWait(main, endpoint: "https://api.openai.com/v1") }
            let receipt = PreparedRequestReceipt(requestID: UUID(), historyFingerprint: "network", deliveryNonces: [])
            do {
                let answer = try await adapter.send(input: [ResponsesAdapter.message(role: "user", text: "hi")], tools: [SIWCSelftest.readTool], receipt: receipt)
                if case .text(let text, _, _, _, _, _, _, _) = answer { return (text, nil) }
                if case .toolCalls(let message, let calls, _, _, _) = answer { return ("\(message.content ?? "") \(calls.map(\.id))", nil) }
                return (nil, nil)
            } catch { return (nil, error) }
        }
        func broken(_ error: Error?) -> Bool { if case ResponsesFailure.disconnected? = error { return true }; return false }

        print("\n10. Responses: the answer breaks off")
        var result = await drive([ended, good])
        check("10.1 the stream ends without its end: sent again, identical, and only the whole answer counts (its tool call never does)",
              result.text == "Visible answer" && server.requests.count == 2 && Set(server.requests.map(\.body)).count == 1,
              "\(result) \(server.requests.count)")
        result = await drive([died, good])
        check("10.2 the connection dies in the middle of the answer: sent again on every platform",
              result.text == "Visible answer" && server.requests.count == 2, "\(result) \(server.requests.count)")
        let work = WebFixtureServer.Response(body: WebFixtureServer.responsesBody("Whole.", id: "second", calls: [("read_file", #"{"path":"/x"}"#)]))
        result = await drive([died, ended, work])
        check("10.2b two broken answers with half a text and a finished tool call, then a whole one: only its text and its one call exist",
              result.text == #"Whole. ["call_second_0"]"# && server.requests.count == 3, "\(result) \(server.requests.count)")
        result = await drive(Array(repeating: ended, count: 6))
        check("10.3 it breaks off every time: four requests, then the failure", broken(result.error) && server.requests.count == 4,
              "\(String(describing: result.error)) \(server.requests.count)")
        result = await drive([ended, good]) { $0.adapterRetries = .none }
        check("10.4 a request without retries stays without", broken(result.error) && server.requests.count == 1,
              "\(String(describing: result.error)) \(server.requests.count)")

        let after = { (code: URLError.Code, status: Int?) -> Error in ResponsesHTTPTransport.brokenOff(URLError(code), status: status) }
        check("10.5 only Linux's unnamed error after the answer began becomes \"broke off\"", broken(after(.unknown, 200)), "")
        check("10.6 every error with a name of its own stays what it is, and so does an unnamed one before the answer",
              ([.serverCertificateUntrusted, .secureConnectionFailed, .cannotDecodeContentData, .timedOut, .cancelled, .networkConnectionLost] as [URLError.Code])
                  .allSatisfy { (after($0, 200) as? URLError)?.code == $0 } && !broken(after(.unknown, nil)) && !broken(after(.unknown, 502)), "")

        print("\n11. Responses: offline")
        var outage = Outage(5)
        result = await drive([good], wait: true, outage: outage)
        check("11.1 the main request waits for the network, longer each time, then sends once",
              result.text == "Visible answer" && server.requests.count == 1 && waits.take() == [1, 2, 4, 8, 15], "\(result) \(server.requests.count)")
        outage = Outage(.max)
        result = await drive([good], wait: true, outage: outage)
        check("11.2 after about two minutes it says so, and nothing was sent",
              result.error is ProviderUnreachable && server.requests.isEmpty && outage.tried == 9 && waits.take() == NetworkWait.delays,
              "\(String(describing: result.error)) \(outage.tried)")
        result = await drive([ended, ended, ended, good], wait: true, outage: Outage(4, URLError(.notConnectedToInternet)))
        check("11.3 an outage uses up none of the ordinary retries", result.text == "Visible answer" && server.requests.count == 4,
              "\(result) \(server.requests.count)")
        outage = Outage(.max)
        result = await drive([good], outage: outage)
        check("11.4 every other request: the ordinary four tries, no long wait",
              (result.error as? URLError)?.code == .cannotFindHost && outage.tried == 4 && waits.take().isEmpty,
              "\(String(describing: result.error)) \(outage.tried)")
        outage = Outage(.max)
        result = await drive([good], wait: true, outage: outage) { $0.adapterRetries = .none }
        check("11.5 a request without retries does not wait either", (result.error as? URLError)?.code == .cannotFindHost && outage.tried == 1,
              "\(String(describing: result.error)) \(outage.tried)")
        admission.set("Spending paused: the daily limit is reached.")
        result = await drive([good], wait: true, outage: Outage(1))
        admission.set(nil)
        check("11.6 paid work paused during the wait: nothing is sent", result.error is PatientRetrySpendPause && server.requests.isEmpty,
              "\(String(describing: result.error)) \(server.requests.count)")
        PatientRetry.sleepScaleForTesting = 20
        script.set([good]); server.clear()
        Outage(.max).install()
        var waiting = ResponsesAdapter(context: context)
        waiting.networkWait = NetworkWait(main, endpoint: "https://api.openai.com/v1")
        let waitingAdapter = waiting
        _ = waits.take()
        let stopped = Task { () -> Bool in
            let receipt = PreparedRequestReceipt(requestID: UUID(), historyFingerprint: "network-stop", deliveryNonces: [])
            do { _ = try await waitingAdapter.send(input: [ResponsesAdapter.message(role: "user", text: "hi")], tools: nil, receipt: receipt); return false }
            catch is CancellationError { return true } catch { return false }
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        let stoppedAt = Date()
        stopped.cancel()
        let wasStopped = await stopped.value
        ModelRetry.failSendForTesting = nil
        PatientRetry.sleepScaleForTesting = 0.01
        check("11.7 /stop ends the wait at once", wasStopped && Date().timeIntervalSince(stoppedAt) < 3 && server.requests.isEmpty && waits.take() == [1],
              "stopped \(wasStopped)")

        // ---- Through the request builders, as the main turn sends them.
        print("\n12. The main request of each route")
        let ok = #"{"choices":[{"message":{"role":"assistant","content":"Visible answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2}}"#
        func turn(main isMain: Bool, chat: Bool, outage: Outage) async -> (text: String?, error: Error?) {
            chatServer.clear(); chatServer.script([ok], statuses: [200])
            server.clear(); script.set([good]); _ = waits.take()
            outage.install(); defer { ModelRetry.failSendForTesting = nil }
            var prepared = conversation
            prepared.patientRetry = isMain ? main : nil
            do {
                let answer = chat ? try await service.generateChatCompletion(prepared, context: chatContext)
                    : try await service.generateResponses(prepared, context: context)
                if case .text(let text, _, _, _, _, _, _, _) = answer { return (text, nil) }
                return (nil, nil)
            } catch { return (nil, error) }
        }
        for chat in [true, false] {
            let name = chat ? "Chat Completions" : "Responses"
            result = await turn(main: true, chat: chat, outage: Outage(6))
            check("12.1 \(name): the main turn survives an outage of six tries", result.text == "Visible answer" && waits.take() == [1, 2, 4, 8, 15, 30],
                  "\(result)")
            outage = Outage(.max)
            result = await turn(main: true, chat: chat, outage: outage)
            check("12.2 \(name): the main turn gives up after about two minutes", result.error is ProviderUnreachable && outage.tried == 9,
                  "\(String(describing: result.error)) \(outage.tried)")
            outage = Outage(.max)
            result = await turn(main: false, chat: chat, outage: outage)
            check("12.3 \(name): any other request keeps its four tries", (result.error as? URLError)?.code == .cannotFindHost && outage.tried == 4 && waits.take().isEmpty,
                  "\(String(describing: result.error)) \(outage.tried)")
        }

        print("\n13. What the user reads")
        let unreachable = ConversationManager.turnFailureText(ProviderUnreachable(technical: "A server with the specified hostname could not be found."))
        let halfway = ConversationManager.turnFailureText(ResponsesFailure.disconnected)
        check("13.1 offline and broken off: plain sentences without technical words, a pointer to /status",
              unreachable.hasPrefix("📡 ") && halfway.hasPrefix("❌ ") && [unreachable, halfway].allSatisfy {
                  $0.hasSuffix("Details: /status") && !$0.contains("hostname") && !$0.contains("Responses") && !$0.contains("terminal") },
              unreachable + " | " + halfway)

        try await renewalChecks(check: check)
    }

    /// The login renewal during an outage. Its token works once, so only a
    /// renewal that certainly never left the computer may be tried freely.
    static func renewalChecks(check: (String, Bool, String) -> Void) async throws {
        print("\n14. A login renewal during an outage")
        func attempt(_ url: String) async -> (error: SubscriptionError?, began: Bool?) {
            var request = URLRequest(url: URL(string: url)!)
            request.httpMethod = "POST"; request.httpBody = Data("grant_type=refresh_token".utf8)
            let http = SubscriptionAuthHTTP(deadline: 20)
            do { _ = try await http.perform(request); return (nil, http.requestStarted) }
            catch { return (error as? SubscriptionError, http.requestStarted) }
        }
        #if canImport(FoundationNetworking)
        let yes: Bool? = nil, never: Bool? = nil      // Linux doesn't say
        #else
        let yes: Bool? = true, never: Bool? = false
        #endif
        let noName = await attempt("https://briglia-selftest.invalid/oauth/token")
        check("14.1 a name that does not resolve: certainly not sent, and the system says the request never began",
              noName.error?.notSent == true && noName.began == never, "\(noName)")
        let server = try WebFixtureServer()
        defer { server.stop() }
        server.route = { _ in .init(body: "{", disconnectAfterHeaders: true) }
        let lost = await attempt("http://127.0.0.1:\(server.port)/oauth/token")
        check("14.2 a connection lost after the request arrived: not certain",
              lost.error != nil && lost.error?.notSent == false && lost.began == yes && server.requests.count == 1, "\(lost) \(server.requests.count)")
        server.clear(); server.route = { _ in .init(body: "", closeWithoutReply: true) }
        let silent = await attempt("http://127.0.0.1:\(server.port)/oauth/token")
        check("14.2b the request arrived and no reply came at all: not certain, and the system says it began",
              silent.error != nil && silent.error?.notSent == false && silent.began == yes && server.requests.count == 1, "\(silent) \(server.requests.count)")
        let proof = SubscriptionAuthHTTP.provesNotSent
        check("14.2c certain: no lookup result, or offline when the system says the request never began",
              proof(URLError(.cannotFindHost), 0, nil) && proof(URLError(.dnsLookupFailed), 0, false) && proof(URLError(.notConnectedToInternet), 0, false), "")
        check("14.2d never certain: the request began, a reply began, offline without that knowledge, any other error",
              !proof(URLError(.cannotFindHost), 0, true) && !proof(URLError(.notConnectedToInternet), 0, true) && !proof(URLError(.notConnectedToInternet), 0, nil)
                  && !proof(URLError(.cannotFindHost), 200, false) && !proof(URLError(.networkConnectionLost), 0, false)
                  && !proof(URLError(.timedOut), 0, false) && !proof(CancellationError(), 0, false), "")

        // The older ChatGPT login (its file on disk, the real renewal code).
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-renewal-\(UUID().uuidString)")
        try PrivateStorage.ensureDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        var offline = SubscriptionError("Authentication network request failed; retry login"); offline.notSent = true
        let unsent = offline
        let harness = RefreshSettleSelftest.Harness(root: root)
        let s = try await harness.scenario("outage")
        for _ in 0..<5 {
            _ = try? await s.store.credential(generation: s.generation, rejectedAccess: nil, refresh: { _ in throw unsent })
        }
        let disk = RefreshSettleSelftest.disk(s.store)
        check("14.3 five renewals that were never sent leave no trace in the login", disk["refreshOp"] == nil && disk["refreshRecovery"] == nil,
              "\(disk.keys.sorted())")
        let after = await RefreshSettleSelftest.outcome(s)
        check("14.4 when the network is back the login renews as if nothing had happened", after == "ok:" + s.server.current() && s.server.sends() == 1, after)
        // An unsent try after an ambiguous one keeps the one recovery.
        let r = try await harness.scenario("outage-in-recovery", script: ["timeout"])
        _ = await RefreshSettleSelftest.outcome(r)
        _ = try? await r.store.credential(generation: r.generation, rejectedAccess: nil, refresh: { _ in throw unsent })
        let recovered = await RefreshSettleSelftest.outcome(r)
        check("14.5 an unsent try does not use up the one recovery", recovered == "ok:" + r.server.current() && r.server.sends() == 2, recovered)

        // The older ChatGPT login, renewed because the provider refused its
        // token. `login`: what each renewal meets (0 = offline, else a status).
        final class Steps: @unchecked Sendable {
            let lock = NSLock(); var answers: [Error]; var login: [Int]; var sends = 0; var renewals = 0
            init(_ answers: [Error], login: [Int]) { self.answers = answers; self.login = login }
            func send() -> Error? { lock.lock(); defer { lock.unlock() }; sends += 1; return answers.isEmpty ? ResponsesFailure.failed("no more") : answers.removeFirst() }
            func renew() -> Int { lock.lock(); defer { lock.unlock() }; renewals += 1; return login.isEmpty ? 500 : login.removeFirst() }
        }
        let store = SubscriptionAuthStore()
        let renewed = try SubscriptionSelftest.tokenData()
        defer { ModelRetry.failSendForTesting = nil; SubscriptionLogin.postOverrideForTesting = nil }
        func refused(access: String = "synthetic-access", _ answers: [Error], login: [Int]) async throws -> (ended: String, steps: Steps, refresh: String?) {
            let generation = try await store.commitLogin(SubscriptionSelftest.credential(access), pending: try await store.beginLogin())
            var context = ProviderExecutionContext.responsesAPI(baseURL: SubscriptionEndpoint.inference, key: "", model: "gpt-6.1-sol", lane: .main)
            context.subscriptionGeneration = generation
            let steps = Steps(answers, login: login)
            ModelRetry.failSendForTesting = { steps.send() }
            SubscriptionLogin.postOverrideForTesting = { _, _, _ in
                let status = steps.renew()
                guard status != 0 else { throw unsent }
                return (status == 200 ? renewed : Data("{}".utf8), status)
            }
            var adapter = ResponsesAdapter(context: context)
            adapter.networkWait = NetworkWait(PatientRetry(admission: { nil }), endpoint: context.endpoint)
            var ended = "no error"
            do {
                _ = try await adapter.send(input: [ResponsesAdapter.message(role: "user", text: "hi")], tools: nil,
                                           receipt: PreparedRequestReceipt(requestID: UUID(), historyFingerprint: "renewal", deliveryNonces: []))
            } catch { ended = "\(error)" }
            return (ended, steps, try? await store.credential(generation: generation, refresh: { _ in throw unsent }).refresh)
        }
        let no = ResponsesFailure.http(401, nil), end = ResponsesFailure.failed("the end")
        var r401 = try await refused([no, end], login: [0, 0, 200])
        check("14.6 refused token, then offline twice: the renewal is waited out and done once, and the request goes out again with the new token",
              r401.ended.contains("the end") && r401.steps.sends == 2 && r401.steps.renewals == 3 && r401.refresh == "refresh-fixture",
              "\(r401.ended) \(r401.steps.sends) \(r401.steps.renewals)")
        r401 = try await refused([no, end], login: [503, 200])
        check("14.7 refused token, renewal answered with 503: one try, nothing sent again, the old login is kept, and nobody is told to sign in",
              r401.ended.contains("temporarily unavailable") && !r401.ended.contains("sign in again") && r401.steps.sends == 1 && r401.steps.renewals == 1 && r401.refresh == "synthetic-refresh", "\(r401.ended) \(r401.steps.sends) \(r401.steps.renewals)")
        r401 = try await refused(access: SubscriptionLogin.token(renewed).access, [no, ResponsesFailure.disconnected, end], login: [200])
        check("14.8 renewed with an unchanged access token, then a broken answer: no second renewal",
              r401.ended.contains("the end") && r401.steps.sends == 3 && r401.steps.renewals == 1, "\(r401.ended) \(r401.steps.sends) \(r401.steps.renewals)")
    }
}
