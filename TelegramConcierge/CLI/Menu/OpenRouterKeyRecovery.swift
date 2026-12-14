import Foundation

/// A fallback verifies the key only. Neither its model nor its vision
/// setting is ever handed to the settings writer.
enum OpenRouterKeyRecovery {
    enum Decision: String {
        case saved, keyRejected = "key_rejected", temporary, tryDefault = "try_default"
    }

    static func decision(ok: Bool, status: Int?) -> Decision {
        if ok { return .saved }
        guard let status else { return .temporary }
        switch status {
        case 401, 403: return .keyRejected
        case 402, 408, 429, 500...599: return .temporary
        default: return .tryDefault
        }
    }

    struct Probe {
        let decision: Decision
        let status: Int?
        let reason: String

        init(_ reply: [String: Any]) {
            let detail = MenuWorkflow.probeReason(reply)
            reason = detail
            // Probes.httpFailure supplies this header. Read only the leading
            // status token, never the redacted, possibly truncated excerpt.
            let prefix = "endpoint returned HTTP "
            if detail.hasPrefix(prefix) {
                let code = detail.dropFirst(prefix.count).prefix(while: { $0 != " " })
                status = code.count == 3 ? Int(code) : nil
            } else {
                status = nil
            }
            decision = OpenRouterKeyRecovery.decision(ok: reply["ok"] as? Bool == true, status: status)
        }

        func message(lang: String) -> String {
            if decision == .keyRejected {
                return lang == "it"
                    ? "OpenRouter ha rifiutato questa chiave. Controlla di averla copiata tutta, poi incollala di nuovo."
                    : "OpenRouter refused this key. Make sure you copied the whole key, then paste it again."
            }
            let retry = decision == .temporary ? (lang == "it" ? " Riprova più tardi." : " Try again later.") : ""
            return (lang == "it" ? "Verifica OpenRouter non riuscita: " : "OpenRouter check failed: ") + reason + retry
        }
    }

    enum Result {
        case verified, unavailable, failed(Probe)
    }

    @MainActor
    static func verify(model: String, key: String, restoring: Bool,
                       probe: ([String: Any]) async -> [String: Any],
                       checkpoint: () throws -> Void) async throws -> Result {
        func check(_ candidate: String) async throws -> Probe {
            let reply = await probe(["kind": "openrouter", "api_key": key, "model": candidate])
            try checkpoint()
            return Probe(reply)
        }

        let first = try await check(model)
        if first.decision == .saved { return .verified }
        guard restoring, first.decision == .tryDefault else { return .failed(first) }

        let fallback = try await check(ProviderProfiles.openRouterSetupDefaultModel)
        if fallback.decision == .saved { return .unavailable }
        let last = OpenRouterPresets.dsflash1017.id
        guard fallback.status == 404 || fallback.status == 410, model != last else { return .failed(fallback) }

        let final = try await check(last)
        return final.decision == .saved ? .unavailable : .failed(final)
    }
}
