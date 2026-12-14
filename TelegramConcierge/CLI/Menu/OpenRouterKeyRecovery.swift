import Foundation

/// A fallback verifies the key only. Neither its model nor its vision
/// setting is ever handed to the settings writer.
enum OpenRouterKeyRecovery {
    enum Decision: String {
        case saved, keyRejected = "key_rejected", temporary, tryCatalog = "try_catalog"
    }

    static func decision(ok: Bool, status: Int?) -> Decision {
        if ok { return .saved }
        guard let status else { return .temporary }
        switch status {
        case 401: return .keyRejected
        case 402, 408, 429, 500...599: return .temporary
        default: return .tryCatalog
        }
    }

    struct Probe {
        let decision: Decision
        let reason: String

        init(_ reply: [String: Any]) {
            let detail = MenuWorkflow.probeReason(reply)
            reason = detail
            // Probes.httpFailure supplies this header. Read only the leading
            // status token, never the redacted, possibly truncated excerpt.
            let prefix = "endpoint returned HTTP "
            let status: Int?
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

        var result = try await check(model)
        if result.decision == .saved { return .verified }
        guard restoring else { return .failed(result) }

        // A refusal (including 403) can be specific to the model. Only
        // consult the picker, never the older presets kept for saved IDs.
        var tried: Set<String> = [model]
        for preset in OpenRouterPresets.picker {
            guard result.decision == .tryCatalog, tried.count < 3 else { break }
            guard tried.insert(preset.id).inserted else { continue }
            result = try await check(preset.id)
            if result.decision == .saved { return .unavailable }
        }
        return .failed(result)
    }
}
