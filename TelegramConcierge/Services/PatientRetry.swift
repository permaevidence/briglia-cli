import Foundation

/// Phone polish plan v3 §4 (C9): one patient attempt for the main agent's
/// conversational model request only, after the ordinary schedule ended on
/// an HTTP 429 that is not a quota or billing refusal. Default off: only the
/// main conversational rounds of `generateResponseWithTools` set it, on the
/// request (`PreparedConversation.patientRetry`), never on a context, so a
/// prune summary, a compaction, a subagent, the Web researcher, the archive
/// or a probe never gets it. Not on the ChatGPT subscription or Sign in with
/// ChatGPT routes (their plan-limit handling is unchanged).
///
/// The same encoded request is sent again: nothing is rebuilt, and tools run
/// only after a successful decoded response, so no tool runs twice. A 429 is
/// normally refused before the model runs; a duplicate charge cannot be
/// ruled out in general (the ordinary retries carry the same risk).
struct PatientRetry: Sendable {
    /// Read just before the patient send, after the wait: the spend-pause
    /// text when paid work is paused (or accounting cannot be verified),
    /// nil to go on.
    let admission: @Sendable () async -> String?

    static let floorSeconds: TimeInterval = 20
    static let capSeconds: TimeInterval = 60

    /// The wait: at least 20 s, the provider's Retry-After when longer, at
    /// most 60 s.
    static func delay(rawRetryAfter: TimeInterval?) -> TimeInterval {
        min(capSeconds, max(floorSeconds, rawRetryAfter ?? 0))
    }

    /// Development builds: scales the real wait (selftests).
    nonisolated(unsafe) static var sleepScaleForTesting: Double = 1

    /// Development builds: told the unscaled patient wait (selftests).
    nonisolated(unsafe) static var waitObserverForTesting: (@Sendable (TimeInterval) -> Void)?

    static func sleep(_ seconds: TimeInterval) async throws {
        if adaCLIVersion.hasSuffix("-dev") { waitObserverForTesting?(seconds) }
        var effective = seconds
        if adaCLIVersion.hasSuffix("-dev") { effective *= sleepScaleForTesting }
        guard effective > 0 else { try Task.checkCancellation(); return }
        try await Task.sleep(nanoseconds: UInt64(effective * 1_000_000_000))
        try Task.checkCancellation()
    }

    /// Retry-After as sent, seconds or an HTTP date, without a cap; nil when
    /// absent or unreadable. Each decision applies its own cap.
    static func rawRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return seconds.isFinite ? max(0, seconds) : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    static let quotaCodes: Set<String> = [
        "insufficient_quota", "quota_exceeded", "billing_hard_limit_reached", "billing_not_active",
        "payment_required", "insufficient_credits", "credits_exhausted", "usage_limit_reached",
    ]
    static let quotaWords = ["quota", "credit", "insufficient", "billing", "per-day", "per day", "daily limit", "free-models-per-day"]

    /// A 429 (or any refusal) that says the account is out of allowance:
    /// structured codes first (OpenAI `insufficient_quota`, OpenRouter's
    /// error code, type and metadata), then a bounded case-insensitive look
    /// at the first 4 KB of the body. It only withholds the patient attempt;
    /// it never by itself makes the "no credits" text.
    static func isQuota(body: Data?) -> Bool {
        guard let body, !body.isEmpty else { return false }
        let head = body.prefix(4_096)
        if let object = try? JSONSerialization.jsonObject(with: head) as? [String: Any] {
            let error = object["error"] as? [String: Any] ?? object
            for key in ["code", "type"] {
                if let text = (error[key] as? String)?.lowercased(), quotaCodes.contains(text) { return true }
            }
            if let metadata = error["metadata"] as? [String: Any], let raw = metadata["raw"] as? String,
               quotaWords.contains(where: { raw.lowercased().contains($0) }) {
                return true
            }
        }
        let text = String(decoding: head, as: UTF8.self).lowercased()
        return quotaWords.contains { text.contains($0) }
    }
}

/// The patient attempt found paid work paused just before it would send:
/// its own outcome, with the pause text, never "provider busy".
struct PatientRetrySpendPause: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The main conversational request still met a rate limit (not quota) after
/// the ordinary schedule and the patient attempt. The description is the
/// technical one, unchanged; the turn maps the type to a short sentence.
struct ProviderRateLimited: LocalizedError {
    let status: Int
    let attempts: Int
    let technical: String
    var errorDescription: String? { technical }
}

/// The provider refused for payment (HTTP 402): typed so the turn can say
/// so; the description is the technical text it always was.
struct ProviderPaymentRequired: LocalizedError {
    let technical: String
    var errorDescription: String? { technical }
}
