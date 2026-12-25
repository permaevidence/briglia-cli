import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// setup-api Sign in with ChatGPT actions (SIWC plan §3.10): `siwc_start`,
// `siwc_paste`, `siwc_status`, `siwc_cancel` on the `subscription` verb,
// beside the legacy device-code actions (unchanged).
//
// - A daemon runs: every action is forwarded to it (it owns the attempt,
//   its verifier and its listener).
// - No daemon: `siwc_start` with `"wait": true` makes THIS process the
//   owner. Nothing is held while the human waits (no transaction, share,
//   auth or replacement lock, no instance lease); one flushed progress event
//   goes to stderr first, the usual single JSON object to stdout at the end.
//   SIGTERM/SIGINT cancel. Other actions answer `no_owner`.
// - A pasted address never reaches stdout, stderr or a log: only the fixed
//   reply does.

/// Wait mode's signal record (main actor): a signal seen, and the attempt
/// it cancels once there is one.
@MainActor
final class WaitSignalLatch {
    var signalled = false
    var pending: String?
}

enum SIWCSetupAPI {
    static let actions: Set<String> = ["siwc_start", "siwc_paste", "siwc_status", "siwc_cancel", "siwc_failed",
                                       "siwc_cancel_attempt", "siwc_failed_attempt", "siwc_paste_attempt"]
    /// (0.2.80) The actions that name an attempt (`pending` required), and
    /// the owner actions they are forwarded as. A binary from before 0.2.80
    /// refuses these names ("Unknown subscription action") before acting.
    static let namedActions: [String: String] = [
        "siwc_cancel_attempt": "cancel_attempt", "siwc_failed_attempt": "failed_attempt", "siwc_paste_attempt": "paste_attempt",
    ]

    /// Selftest seam: the stderr progress line.
    /// Answers whether the line was written (a closed stderr is false).
    nonisolated(unsafe) static var progressForTesting: ((String) -> Bool)?
    /// (0.2.80) setup-api started with descriptor 2 closed: no progress
    /// channel (the event cannot reach anyone).
    nonisolated(unsafe) static var progressChannelClosedAtStart = false
    /// (0.2.80) How long an upgrade barrier waits for wait mode's answer.
    nonisolated(unsafe) static var barrierBound: Double = 15
    /// (0.2.80) Wait mode's return when the barrier decided before it
    /// registered: it started nothing, and nothing is answered (internal;
    /// never written).
    static let barrierEndingKey = "briglia.internal.barrier_ending"

    static let otherAttemptMessage = "That ChatGPT sign-in is not the current one, so nothing was done to the current one."
    static let invalidPendingMessage = "pending must be the sign-in's id as Briglia gave it (a string of 1 to 200 characters)."

    /// A `pending` a caller may name: 1–200 characters, no control characters.
    static func validPending(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 200 && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    static func noOwner() -> [String: Any] {
        SetupAPICore.errorResponse(code: "no_owner", message: "No Briglia owns a ChatGPT sign-in right now. Start one with siwc_start and \"wait\": true, or paste in the terminal or Telegram.")
    }

    /// Reject duplicate members before a dictionary can hide an ambiguous
    /// account choice. Keep the original parser for legacy requests.
    static func validEnvelope(_ request: [String: Any], data: Data) -> Bool {
        guard ["new", "opens_link", "switch_confirmation"].contains(where: { request[$0] != nil }) else { return true }
        return request["action"] as? String == "siwc_start" &&
            (try? LinkJSON.parse(bytes: Array(data), maximumBytes: data.count)) != nil
    }

    @MainActor
    static func perform(_ request: [String: Any], forward: ([String: Any]) async -> SIWCRemote.ClientResult = { await SIWCRemote.forward($0) },
                        flow: SIWCFlow = .shared,
                        wait: @MainActor (SIWCRemote.Start, SIWCFlow) async -> [String: Any] = { await waitMode($0, flow: $1) }) async -> [String: Any] {
        let action = request["action"] as? String ?? ""
        let remoteAction: [String: String] = ["siwc_start": "start", "siwc_paste": "paste", "siwc_status": "status",
                                              "siwc_cancel": "cancel", "siwc_failed": "failed"]
        let named = namedActions[action] != nil
        // The plain actions never take `pending` (0.2.80): a caller that
        // means one attempt uses the named action, which an older Briglia
        // refuses instead of acting on whichever attempt is current.
        if !named, request["pending"] != nil, ["siwc_cancel", "siwc_failed", "siwc_paste"].contains(action) {
            return SetupAPICore.errorResponse(code: "invalid_value", message: "pending goes with \(action)_attempt, not \(action).")
        }
        var body: [String: Any] = ["action": namedActions[action] ?? remoteAction[action] ?? "status"]
        var start: SIWCRemote.Start?
        if action == "siwc_start" {
            guard let parsed = SIWCRemote.Start(request) else {
                return SetupAPICore.errorResponse(code: "invalid_value", message: SIWCRemote.invalidStart)
            }
            start = parsed
            body = parsed.body
        }
        // A named action's attempt first: its missing or invalid `pending`
        // is `invalid_value` whatever else is missing.
        if named {
            guard let pending = request["pending"] as? String, validPending(pending) else {
                return SetupAPICore.errorResponse(code: "invalid_value", message: invalidPendingMessage)
            }
            body["pending"] = pending
        }
        if action == "siwc_paste" || action == "siwc_paste_attempt" {
            guard let text = request["text"] as? String else { return SetupAPICore.errorResponse(code: "invalid_request", message: "\(action) needs \"text\".") }
            body["text"] = text
        }
        switch await forward(body) {
        case .reply(let reply):
            var out = reply
            if start?.new == true {
                guard let checked = out.removeValue(forKey: "account_checked"), BashTools.isJSONBoolean(checked),
                      checked as? Bool == true else {
                    return SetupAPICore.errorResponse(code: "owner_protocol_unsupported", message: SettingsClient.unsupportedMessage)
                }
            }
            if named {
                guard out.removeValue(forKey: "attempt_checked") as? Bool == true else {
                    return SetupAPICore.errorResponse(code: "owner_protocol_unsupported", message: SettingsClient.unsupportedMessage)
                }
                if let refused = out["refused"] as? String {
                    var r = SetupAPICore.errorResponse(code: refused, message: out["message"] as? String ?? otherAttemptMessage)
                    r["owner"] = "daemon"
                    return r
                }
            }
            out["ok"] = (reply["state"] as? String) != "failed"
            out["schema"] = SetupAPICore.schemaVersion
            out["owner"] = "daemon"
            return out
        case .unsupported:
            return SetupAPICore.errorResponse(code: "owner_protocol_unsupported", message: SettingsClient.unsupportedMessage)
        case .lost:
            return SetupAPICore.errorResponse(code: "uncertain", message: "The connection to Briglia was lost; check siwc_status.")
        case .noOwner: break
        }
        guard let start, request["wait"] as? Bool == true else { return noOwner() }
        return await wait(start, flow)
    }

    /// Offline wait mode: this process owns the attempt until callback,
    /// cancel (signal) or the 10-minute expiry.
    ///
    /// (0.2.80) The guarantee that a signal ends the attempt cleanly, with a
    /// final answer naming it, begins when the handlers below are armed,
    /// before the attempt exists. A signal before then (start-up, the owner
    /// lookup) ends the process with no answer; nothing exists to clean up.
    @MainActor
    static func waitMode(_ start: SIWCRemote.Start, flow: SIWCFlow) async -> [String: Any] {
        // SIGTERM / SIGINT: the attempt, its pending marker and its host
        // reservation are cleared; the answer is {"state":"cancelled"}. The
        // handler runs on the main queue and sets the latch there, at once;
        // the attempt's pending is recorded, and the latch read, in the same
        // main-actor step that writes the authorize event.
        let latch = WaitSignalLatch()
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    latch.signalled = true
                    if let pending = latch.pending { Task { @MainActor in _ = await flow.cancelAttempt(pending) } }
                }
            }
            // Armed means registered with the kernel, not merely resumed.
            await withCheckedContinuation { (registered: CheckedContinuation<Void, Never>) in
                source.setRegistrationHandler { registered.resume() }
                source.resume()
            }
            sources.append(source)
        }
        defer { for s in sources { s.cancel() } }
        if adaCLIVersion.hasSuffix("-dev"), let ms = Double(ProcessInfo.processInfo.environment["BRIGLIA_TEST_WAIT_REGISTER_PAUSE_MS"] ?? ""), ms > 0 {
            try? await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))   // dev-only seam: a barrier before registration
        }
        // (0.2.80) A coordinated upgrade ends this wait through its answer,
        // decided with the session's barrier watcher in one place
        // (`SessionExitGate`). Registered before anything starts: refused
        // when the watcher already decided (nothing is started or
        // answered). The handshake runs on the watcher's thread: it asks
        // for exactly this attempt's cancellation (or latches it while the
        // start runs; a fixed final is only joined), then waits at most
        // `barrierBound` seconds on the gate for the answer to be written;
        // the gate then makes that answer exit 75.
        let gate = SessionExitGate.shared
        let bound = barrierBound
        let registered = gate.register {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    latch.signalled = true
                    if let pending = latch.pending { Task { @MainActor in _ = await flow.cancelAttempt(pending) } }
                }
            }
            return gate.waitAnswered(seconds: bound)
        }
        guard registered else { return [barrierEndingKey: true] }
        return await waitForSignIn(start, flow: flow, latch: latch)
    }

    /// Kept separate from signal and barrier registration for offline tests.
    @MainActor
    static func waitForSignIn(_ start: SIWCRemote.Start, flow: SIWCFlow, latch: WaitSignalLatch) async -> [String: Any] {
        let started = await start.run(flow)
        guard started.state == "waiting", let url = started.url, let pending = started.pending else {
            return SetupAPICore.errorResponse(code: "refused", message: started.message ?? "ChatGPT sign-in could not start.")
        }
        // One main-actor step: the latch read, the pending recorded, the
        // event written.
        latch.pending = pending
        if latch.signalled {
            // A signal before the event: no event; the attempt is cancelled.
            Task { @MainActor in _ = await flow.cancelAttempt(pending) }
        } else if !writeAuthorizeEvent(url: url, expiresAt: started.expiresAt ?? 0, pending: pending) {
            // Nobody reads the event (stderr closed): nothing is left behind.
            Task { @MainActor in _ = await flow.cancelAttempt(pending) }
        }
        // The attempt's final answer, after its cleanup has completed.
        let final = await flow.waitForEnd(pending: pending)
        var out = final.json
        out["ok"] = final.state == "done" && final.outcome != "plan_usage_off"
        out["schema"] = SetupAPICore.schemaVersion
        out["owner"] = "this_process"
        if final.state == "cancelled" { out["state"] = "cancelled" }
        return out
    }

    /// The one stderr progress line; false when it could not be written.
    @MainActor
    private static func writeAuthorizeEvent(url: String, expiresAt: Int, pending: String) -> Bool {
        let event: [String: Any] = ["event": "siwc_authorize", "url": url, "expires_at": expiresAt, "pending": pending]
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return false }
        if progressChannelClosedAtStart { return false }
        if let progressForTesting { return progressForTesting(line) }
        do {
            try FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
            return true
        } catch {
            return false
        }
    }

    /// The `status` verb's Sign in with ChatGPT fields.
    static func statusFields(stored: [String: String] = KeychainHelper.loadSnapshot()) -> [String: Any] {
        var out: [String: Any] = [:]
        out["chatgpt_route"] = SIWCSurface.route(stored) ?? NSNull()
        let store = SIWCStore(directory: SubscriptionSharing.storeDirectory(stored: stored))
        let info = SIWCSurface.info(stored: stored, store: store)
        out["chatgpt_plan_state"] = info.selected ? (info.login == "signed_in" ? (info.planState?.rawValue ?? "ok") : info.login) : NSNull()
        out["siwc_opt_in"] = SIWCSurface.optedIn(stored)
        let choice = SIWCSurface.accountChoice(store: store)
        out["siwc_account_v1"] = true
        out["chatgpt_account"] = choice.email ?? NSNull()
        out["chatgpt_switch_required"] = choice.switchRequired
        out["chatgpt_shared_with"] = choice.proposal?.names ?? []
        out["chatgpt_switch_confirmation"] = choice.proposal?.confirmation ?? NSNull()
        return out
    }
}
