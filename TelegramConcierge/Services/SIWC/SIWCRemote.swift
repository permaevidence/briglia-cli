import Foundation

// Sign in with ChatGPT requests between processes (SIWC plan §3.10): while a
// daemon runs, it owns the attempt, its verifier and its 127.0.0.1 listener;
// the terminal command and setup-api forward every action to it over the
// owner socket (peer-UID verified). A pasted address travels only inside
// that request and is never echoed, logged or stored on either side.

enum SIWCRemote {
    /// The owner side: one request, answered with a status object.
    @MainActor
    static func handle(_ object: [String: Any], flow: SIWCFlow = .shared) async -> [String: Any] {
        let action = object["action"] as? String ?? ""
        var reply: [String: Any] = [:]
        // (0.2.80) The plain actions never take `pending`: a caller that
        // means one attempt uses the attempt-named action (an older owner
        // refuses that instead of acting on whichever attempt is current).
        if ["cancel", "failed", "paste"].contains(action), object["pending"] != nil {
            return ["state": "failed", "refused": "invalid_value", "message": "pending goes with \(action)_attempt, not \(action).", "owner": "daemon"]
        }
        switch action {
        case "start":
            let mode = SIWCFlow.Mode(rawValue: object["mode"] as? String ?? "browser") ?? .browser
            let status = await flow.start(mode: mode, consent: object["consent"] as? Bool ?? false,
                                          newRegistration: object["new"] as? Bool ?? false)
            if status.state == "waiting" { _ = await SIWCSurface.setOptIn(true, origin: "siwc") }
            reply = status.json
        case "paste":
            // (0.2.80) The status of the attempt this paste acted on, not a
            // merge of the statuses read before and after it (a later start
            // could otherwise supply another attempt's fields).
            let result = await flow.pasteResult(object["text"] as? String ?? "")
            reply = result.status.json
            reply["reply"] = result.reply
        case "status": reply = flow.status.json
        case "cancel": reply = await flow.cancel().json
        case "failed": reply = await flow.cancel(browserFailed: true).json
        // (0.2.80) The same three, naming the attempt they are for. An owner
        // from before 0.2.80 answers these with its unknown-action reply and
        // acts on nothing; this one marks every answer `attempt_checked`.
        case "cancel_attempt", "failed_attempt", "paste_attempt":
            // Every answer is marked, a refused `pending` included: the mark
            // is what tells a caller this owner knows the named actions.
            if let pending = object["pending"] as? String, SIWCSetupAPI.validPending(pending) {
                let answer: SIWCFlow.AttemptAnswer
                var pasteReply: String?
                if action == "paste_attempt" {
                    (answer, pasteReply) = await flow.pasteAttempt(pending, object["text"] as? String ?? "")
                } else {
                    answer = await flow.cancelAttempt(pending, browserFailed: action == "failed_attempt")
                }
                switch answer {
                case .otherAttempt: reply = ["refused": "other_attempt", "message": SIWCSetupAPI.otherAttemptMessage]
                case .answer(let status):
                    reply = status.json
                    if let pasteReply { reply["reply"] = pasteReply }
                }
            } else {
                reply = ["refused": "invalid_value", "message": SIWCSetupAPI.invalidPendingMessage]
            }
            reply["attempt_checked"] = true
        case "logout":
            let r = await SIWCSurface.logout()
            reply = ["state": r.ok ? "done" : "failed", "message": r.message]
        case "use":
            switch await flow.activate(origin: "siwc") {
            case .success(let applied): reply = ["state": "done", "outcome": applied ? "signed_in" : "pending",
                "message": applied ? "Briglia now uses ChatGPT (Sign in with ChatGPT)." : "Saved; Briglia switches when its current task finishes."]
            case .failure(let why): reply = ["state": "failed", "message": why]
            }
        default:
            reply = ["state": "failed", "message": "unknown Sign in with ChatGPT action"]
        }
        reply["owner"] = "daemon"
        return reply
    }

    /// The client side: forward to the running owner, nil when none runs
    /// (the caller then owns the attempt itself). `unsupported` = an older
    /// daemon without this request type.
    enum ClientResult { case reply([String: Any]), noOwner, unsupported, lost }

    static func forward(_ object: [String: Any], timeout: Double = 30) async -> ClientResult {
        var body = object
        body["type"] = "siwc"
        let request = body
        do {
            let reply = try await Task.detached { try OwnerSocket.request(request, timeout: timeout) }.value
            return .reply(reply)
        } catch OwnerSocket.Failure.unavailable {
            return .noOwner
        } catch OwnerSocket.Failure.nack(let why) {
            return why.contains("unknown request type") ? .unsupported : .reply(["state": "failed", "message": why])
        } catch {
            return .lost
        }
    }
}
