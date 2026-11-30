import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Phone polish plan v4 §4–§5 (C9): the main conversational request's one
/// patient attempt after a rate limit, and the typed failures. Real request
/// builders against the loopback capture servers of `ChatRetrySelftest`.
extension ChatRetrySelftest {
    final class Admission: @unchecked Sendable {
        private let lock = NSLock()
        private var pause: String?
        private(set) var asked = 0
        func set(_ value: String?) { lock.lock(); pause = value; lock.unlock() }
        func read() -> String? { lock.lock(); defer { lock.unlock() }; asked += 1; return pause }
    }

    static func patientChecks(service: OpenRouterService, conversation: PreparedConversation, server: CaptureServer,
                              context: ProviderExecutionContext, record: @escaping (Int, Int, TimeInterval) -> Void,
                              take: @escaping () -> [(status: Int, attempt: Int, delay: TimeInterval)],
                              check: (String, Bool, String) -> Void) async {
        let ok = #"{"choices":[{"message":{"role":"assistant","content":"Visible answer"},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2}}"#
        let limited = #"{"error":{"message":"Provider returned error","code":429,"metadata":{"raw":"together: rate limited upstream, retry shortly"}}}"#
        let quota = #"{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}"#
        let payment = #"{"error":{"message":"Insufficient credits","code":402}}"#
        let unavailable = #"{"error":{"message":"injected 503"}}"#
        let admission = Admission()
        let patient = PatientRetry(admission: { admission.read() })
        PatientRetry.sleepScaleForTesting = 0.01
        defer { PatientRetry.sleepScaleForTesting = 1 }

        func drive(_ bodies: [String], _ statuses: [Int], patient: PatientRetry?) async -> (text: String?, error: Error?) {
            server.clear()
            _ = take()
            server.script(bodies, statuses: statuses)
            var prepared = conversation
            prepared.patientRetry = patient
            do {
                let answer = try await service.generateChatCompletion(prepared, context: context)
                if case .text(let text, _, _, _, _, _, _, _) = answer { return (text, nil) }
                return (nil, nil)
            } catch { return (nil, error) }
        }
        let n429 = Array(repeating: limited, count: 4)

        print("\n6. Patient attempt (main conversational request only)")
        var result = await drive(n429 + [ok], [429, 429, 429, 429, 200], patient: patient)
        var rows = take()
        let sent = server.completeRequests.map(\.body)
        check("6.1 429 ×4 then 200 with the patient option: the answer on attempt 5, five requests, all byte-identical",
              result.text == "Visible answer" && sent.count == 5 && Set(sent).count == 1, "\(result) \(sent.count)")
        check("6.2 three ordinary waits, then one patient wait of 20 s (floor) after attempt 4; the spend gate read once, after the wait",
              rows.map(\.status) == [429, 429, 429, 429] && rows.map(\.attempt) == [1, 2, 3, 4] && rows.last?.delay == 20 && admission.asked == 1,
              "\(rows) asked \(admission.asked)")
        result = await drive(n429 + [limited, ok], [429, 429, 429, 429, 429, 200], patient: patient)
        let limitedError = result.error as? ProviderRateLimited
        check("6.3 429 ×5: no sixth request; a typed rate-limit failure naming 5 attempts, with the technical text unchanged",
              server.completeRequests.count == 5 && server.remainingResponses == 1 && limitedError?.attempts == 5
                  && limitedError?.localizedDescription.hasPrefix("API error: HTTP 429: ") == true,
              "\(String(describing: result.error)) \(server.completeRequests.count)")
        result = await drive(n429 + [ok], [429, 429, 429, 429, 200], patient: nil)
        check("6.4 without the option (every other request: prune, compaction, subagent, Web, archive): four requests and today's error",
              server.completeRequests.count == 4 && (result.error as? OpenRouterError).map { "\($0.localizedDescription)" }?.hasPrefix("API error: HTTP 429: ") == true,
              "\(String(describing: result.error))")
        result = await drive(Array(repeating: quota, count: 4) + [ok], [429, 429, 429, 429, 200], patient: patient)
        check("6.5 a quota 429 (insufficient_quota): today's short retries only, no patient attempt, today's error type",
              server.completeRequests.count == 4 && result.error is OpenRouterError, "\(String(describing: result.error)) \(server.completeRequests.count)")
        result = await drive(Array(repeating: unavailable, count: 4) + [ok], [503, 503, 503, 503, 200], patient: patient)
        check("6.6 503 gets no patient attempt (a 503 may follow a billed run): four requests",
              server.completeRequests.count == 4 && result.error is OpenRouterError, "\(server.completeRequests.count)")
        result = await drive([payment], [402], patient: patient)
        check("6.7 402 with the option: one request, a typed payment failure with today's technical text",
              server.completeRequests.count == 1 && (result.error as? ProviderPaymentRequired)?.localizedDescription.hasPrefix("API error: HTTP 402: ") == true,
              "\(String(describing: result.error))")
        result = await drive([payment], [402], patient: nil)
        check("6.8 402 without the option: today's error", result.error is OpenRouterError, "\(String(describing: result.error))")
        admission.set("Spending paused: the daily limit is reached.")
        result = await drive(n429 + [ok], [429, 429, 429, 429, 200], patient: patient)
        admission.set(nil)
        check("6.9 a spend pause found just before the patient send: its own outcome with the pause text, and no fifth request",
              (result.error as? PatientRetrySpendPause)?.message == "Spending paused: the daily limit is reached." && server.completeRequests.count == 4,
              "\(String(describing: result.error)) \(server.completeRequests.count)")

        PatientRetry.sleepScaleForTesting = 1
        server.clear(); _ = take()
        server.script(n429 + [ok], statuses: [429, 429, 429, 429, 200])
        var prepared = conversation
        prepared.patientRetry = patient
        let stopped = Task { () -> Bool in
            do { _ = try await service.generateChatCompletion(prepared, context: context); return false }
            catch is CancellationError { return true } catch { return false }
        }
        let deadline = Date().addingTimeInterval(15)
        while server.completeRequests.count < 4 && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        try? await Task.sleep(nanoseconds: 200_000_000)
        stopped.cancel()
        let wasStopped = await stopped.value
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("6.10 /stop during the patient wait: CancellationError at once, no fifth request",
              wasStopped && server.completeRequests.count == 4, "stopped \(wasStopped) requests \(server.completeRequests.count)")
        PatientRetry.sleepScaleForTesting = 0.01

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        let dated = PatientRetry.rawRetryAfter(formatter.string(from: now.addingTimeInterval(120)), now: now)
        check("6.11 Retry-After raw (seconds or HTTP date, no cap); the patient wait is max(Retry-After, 20 s) capped at 60 s",
              PatientRetry.rawRetryAfter("90") == 90 && dated.map { abs($0 - 120) < 1 } == true && PatientRetry.rawRetryAfter("soon") == nil
                  && PatientRetry.delay(rawRetryAfter: nil) == 20 && PatientRetry.delay(rawRetryAfter: 45) == 45 && PatientRetry.delay(rawRetryAfter: 300) == 60,
              "\(String(describing: dated))")
        check("6.12 quota detection: structured codes first, then bounded text; a plain upstream rate limit is not quota",
              PatientRetry.isQuota(body: Data(quota.utf8)) && PatientRetry.isQuota(body: Data(#"{"error":{"message":"Rate limit exceeded: free-models-per-day"}}"#.utf8))
                  && !PatientRetry.isQuota(body: Data(limited.utf8)) && !PatientRetry.isQuota(body: nil), "")

        print("\n7. Friendly turn failures (typed only)")
        let busy = ConversationManager.turnFailureText(ProviderRateLimited(status: 429, attempts: 5, technical: "API error: HTTP 429: x"))
        let broke = ConversationManager.turnFailureText(ProviderPaymentRequired(technical: "API error: HTTP 402: x"))
        let paused = ConversationManager.turnFailureText(PatientRetrySpendPause(message: "Spending paused."))
        let other = ConversationManager.turnFailureText(OpenRouterError.apiError("HTTP 429: Provider returned error"))
        check("7.1 a typed rate limit: busy, the real number of tries, a pointer to /status",
              busy.hasPrefix("⏳ The AI provider is busy right now") && busy.contains("after 5 tries") && busy.hasSuffix("Details: /status"), busy)
        check("7.2 a typed 402: no credits, a pointer to /status", broke.hasPrefix("💳 ") && broke.hasSuffix("Details: /status"), broke)
        check("7.3 a spend pause keeps its own text", paused == "Spending paused.", paused)
        check("7.4 anything untyped (here a plain 429 text) keeps today's sentence",
              other == "❌ Something went wrong: API error: HTTP 429: Provider returned error. Send another message to retry.", other)
    }

    /// The same rules over the Responses adapter (an API-key route; never
    /// the subscription or Sign in with ChatGPT).
    static func patientResponsesChecks(server: CaptureServer, check: (String, Bool, String) -> Void) async {
        let ok = WebFixtureServer.responsesBody("Visible answer", id: "resp_patient")
        let limited = #"{"error":{"message":"Rate limit reached, try again shortly","type":"requests","code":"rate_limit_exceeded"}}"#
        let quota = #"{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}"#
        let admission = Admission()
        PatientRetry.sleepScaleForTesting = 0.01
        defer { PatientRetry.sleepScaleForTesting = 1 }
        let context = ProviderExecutionContext.responsesAPI(baseURL: "http://127.0.0.1:\(server.port)/v1", key: "synthetic-responses-key",
                                                            model: "gpt-patient", lane: .main)
        func drive(_ bodies: [String], _ statuses: [Int], patient: Bool) async -> (text: String?, error: Error?) {
            server.clear()
            server.script(bodies, statuses: statuses)
            var adapter = ResponsesAdapter(context: context)
            if patient { adapter.patientRetry = PatientRetry(admission: { admission.read() }) }
            let receipt = PreparedRequestReceipt(requestID: UUID(), historyFingerprint: "patient", deliveryNonces: [])
            do {
                let answer = try await adapter.send(input: [ResponsesAdapter.message(role: "user", text: "hi")], tools: nil, receipt: receipt)
                if case .text(let text, _, _, _, _, _, _, _) = answer { return (text, nil) }
                return (nil, nil)
            } catch { return (nil, error) }
        }
        print("\n8. Patient attempt over Responses")
        var result = await drive(Array(repeating: limited, count: 4) + [ok], [429, 429, 429, 429, 200], patient: true)
        let bodies = server.completeRequests.map(\.body)
        check("8.1 Responses 429 ×4 then 200 with the option: answer on attempt 5, bodies identical",
              result.text == "Visible answer" && bodies.count == 5 && Set(bodies).count == 1, "\(result) \(bodies.count)")
        result = await drive(Array(repeating: limited, count: 6), [429, 429, 429, 429, 429, 429], patient: true)
        check("8.2 Responses 429 ×5: no sixth request, typed rate-limit failure",
              server.completeRequests.count == 5 && (result.error as? ProviderRateLimited)?.attempts == 5,
              "\(String(describing: result.error)) \(server.completeRequests.count)")
        result = await drive(Array(repeating: limited, count: 4) + [ok], [429, 429, 429, 429, 200], patient: false)
        check("8.3 Responses without the option: four requests, today's error",
              server.completeRequests.count == 4 && result.error is ResponsesFailure, "\(String(describing: result.error))")
        result = await drive(Array(repeating: quota, count: 4) + [ok], [429, 429, 429, 429, 200], patient: true)
        check("8.4 Responses quota 429: no patient attempt", server.completeRequests.count == 4 && result.error is ResponsesFailure,
              "\(String(describing: result.error)) \(server.completeRequests.count)")
    }
}
