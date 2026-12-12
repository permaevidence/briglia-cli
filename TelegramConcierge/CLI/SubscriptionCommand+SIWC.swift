import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// `briglia subscription … --official` (SIWC plan §3.10): Sign in with
// ChatGPT from a terminal. While a daemon runs it owns the attempt and its
// listener (every action is forwarded); otherwise this process owns it and
// publishes through a short offline commit. A pasted address is read from
// standard input, handed to the one paste parser and never printed.

enum SIWCTerminal {
    /// Selftests only: what the wait's ending prints goes here instead of
    /// stdout (the cancel's own message and `report`'s lines).
    nonisolated(unsafe) static var printForTesting: ((String) -> Void)?
    static func say(_ line: String) {
        if let seam = printForTesting { seam(line) } else { print(line) }
    }
    /// One owner, whichever it is.
    struct Owner {
        var start: (SIWCFlow.Mode) async -> [String: Any]
        var paste: (String) async -> [String: Any]
        var status: () async -> [String: Any]
        var cancel: (_ failed: Bool) async -> [String: Any]
        /// (0.2.80) The final answer to report for the attempt `pending`:
        /// this process's own attempt only once its cleanup has completed
        /// (a final status is visible while cleanup runs, and this process
        /// exits after reporting); a daemon's answer as it came.
        var settle: (_ pending: String?, _ reported: [String: Any]) async -> [String: Any] = { _, reported in reported }
    }

    @MainActor
    static var local: Owner { localOwner(.shared) }

    @MainActor
    static func localOwner(_ flow: SIWCFlow) -> Owner {
        Owner(start: { await flow.start(mode: $0).json },
              paste: { text in
                  // The status of the attempt the paste acted on (0.2.80).
                  let result = await flow.pasteResult(text)
                  var r = result.status.json
                  r["reply"] = result.reply
                  return r
              },
              status: { flow.status.json },
              cancel: { await flow.cancel(browserFailed: $0).json },
              settle: { pending, reported in
                  guard let pending else { return reported }
                  return await flow.waitForEnd(pending: pending).json
              })
    }

    static var remote: Owner {
        func send(_ o: [String: Any]) async -> [String: Any] {
            switch await SIWCRemote.forward(o) {
            case .reply(let r): return r
            case .noOwner: return ["state": "failed", "message": "Briglia stopped while you were signing in; nothing was saved."]
            case .unsupported: return ["state": "failed", "message": SettingsClient.unsupportedMessage]
            case .lost: return ["state": "failed", "message": "The connection to Briglia was lost; check ChatGPT in briglia menu."]
            }
        }
        return Owner(start: { await send(["action": "start", "mode": $0.rawValue]) },
                     paste: { await send(["action": "paste", "text": $0]) },
                     status: { await send(["action": "status"]) },
                     cancel: { await send(["action": $0 ? "failed" : "cancel"]) })
    }

    /// Whether a daemon owns sign-ins right now.
    static func daemonOwner() async -> SIWCRemote.ClientResult {
        await SIWCRemote.forward(["action": "status"], timeout: 5)
    }

    /// Read lines from stdin off the main actor (a blocked read never holds
    /// the actor); each line is handed over once, never printed.
    final class LineReader: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func start() {
            let thread = Thread { [weak self] in
                while let line = readLine(strippingNewline: true) { self?.push(line) }
            }
            thread.start()
        }
        private func push(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        func take() -> String? { lock.lock(); defer { lock.unlock() }; return lines.isEmpty ? nil : lines.removeFirst() }
    }

    /// `subscription login --official`. Returns the process exit code.
    @MainActor
    static func login() async -> Int32 {
        let owner: Owner
        switch await daemonOwner() {
        case .reply: owner = remote
        case .unsupported: print("✖ " + SettingsClient.unsupportedMessage); return 1
        case .noOwner, .lost: owner = local
        }
        let ssh = ProcessInfo.processInfo.environment["SSH_CONNECTION"] != nil || ProcessInfo.processInfo.environment["SSH_TTY"] != nil
        return await runLogin(owner: owner, mode: ssh ? .paste : .browser)
    }

    /// The sign-in from its start to its settled answer. (0.2.80) Ctrl-C is
    /// armed before the start (the source registered, A.4's latch): an
    /// interrupt while the start runs, or right after the link is printed,
    /// cancels exactly the attempt it returned and joins its cleanup.
    /// SIGINT's disposition is restored afterwards. `lines`/`report`:
    /// selftest seams (stdin and the printed report otherwise).
    @MainActor
    static func runLogin(owner: Owner, mode: SIWCFlow.Mode, lines: (() -> String?)? = nil,
                         report reporter: (([String: Any]) -> Int32)? = nil) async -> Int32 {
        let latch = WaitSignalLatch()
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { MainActor.assumeIsolated { latch.signalled = true } }
        await withCheckedContinuation { (registered: CheckedContinuation<Void, Never>) in
            interrupt.setRegistrationHandler { registered.resume() }
            interrupt.resume()
        }
        defer { interrupt.cancel(); signal(SIGINT, SIG_DFL) }
        let started = await owner.start(mode)
        guard started["state"] as? String == "waiting", let url = started["url"] as? String else {
            print("✖ " + (started["message"] as? String ?? "ChatGPT sign-in could not start.")); return 1
        }
        print("Sign in to ChatGPT (\(SIWCSurface.label)). Open this link in a browser:\n\n  \(url)\n")
        print("If the browser is on this computer, Briglia finishes on its own. If it is on another device, after you approve copy the address the browser ends on (a page that can't load) and paste it here. \(SIWCFlow.pasteHint)")
        print("Type `failed` if ChatGPT shows an error, `cancel` to stop. The link expires in 10 minutes.")
        let take: () -> String?
        if let lines { take = lines } else {
            let reader = LineReader()
            reader.start()
            take = { reader.take() }
        }
        return await waitLoop(owner: owner, pending: started["pending"] as? String,
                              take: take, interrupted: { latch.signalled }, report: reporter ?? { report($0) })
    }

    /// The wait for the attempt `pending` (its owner's final answer), with
    /// pastes and `cancel` / `failed` read from `take`. (0.2.80) A paste
    /// rejected while the attempt is finishing or cancelling does not end
    /// the command; the final answer is reported once settled (`Owner.settle`).
    @MainActor
    static func waitLoop(owner: Owner, pending: String?, take: () -> String?, interrupted: () -> Bool,
                         report: ([String: Any]) -> Int32, pollNanos: UInt64 = 300_000_000) async -> Int32 {
        let live: Set<String> = ["waiting", "finishing", "cancelling"]
        // Every exit after a successful start reports the settled final:
        // this process's own attempt only once its cleanup has completed
        // (an unnamed cancel during that cleanup answers `idle`).
        func cancelled(_ failed: Bool) async -> Int32 {
            let r = await owner.cancel(failed)
            let settled = await owner.settle(pending, r)
            // The cancel (or `failed`) that won prints its message, as before,
            // and exits 1. One that lost to another final (a sign-in that had
            // already succeeded, an expiry, a failure) reports that final
            // through `report` itself, whose predicate decides the exit
            // status (it tells done/saved from cancelled/saved).
            let won = settled["state"] as? String == "cancelled"
                || (failed && settled["outcome"] as? String == "browser_failed")
                || !["done", "failed"].contains(settled["state"] as? String ?? "")
            if !won { return report(settled) }
            say(settled["message"] as? String ?? r["message"] as? String ?? "Cancelled.")
            return 1
        }
        while true {
            if interrupted() { return await cancelled(false) }
            if let line = take() {
                let word = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if word == "cancel" || word == "failed" { return await cancelled(word == "failed") }
                if !word.isEmpty {
                    let r = await owner.paste(line)
                    let state = r["state"] as? String ?? "failed"
                    if state == "waiting" { print(r["reply"] as? String ?? CallbackPaste.Rejection.notSignInAddress.rawValue); continue }
                    if live.contains(state) { continue }
                    return report(await owner.settle(pending, r))
                }
            }
            let s = await owner.status()
            if !live.contains(s["state"] as? String ?? "failed") { return report(await owner.settle(pending, s)) }
            try? await Task.sleep(nanoseconds: pollNanos)
        }
    }

    static func report(_ r: [String: Any]) -> Int32 {
        let ok = r["state"] as? String == "done" && r["outcome"] as? String != "plan_usage_off"
        say((ok ? "" : "✖ ") + (r["message"] as? String ?? "ChatGPT sign-in finished."))
        if r["first_use"] as? Bool == true, ok { say(SIWCFlow.firstUseNotice) }
        if r["legacy_login_kept"] as? Bool == true, ok {
            say("Your legacy ChatGPT login is still saved on this computer. To remove it: briglia subscription logout --legacy.")
        }
        if r["outcome"] as? String == "plan_usage_off" { say("Run `briglia subscription login --official` again and allow plan usage.") }
        return ok ? 0 : 1
    }

    /// logout / cancel / use / status on the SIWC route.
    @MainActor
    static func simple(_ action: String) async -> Int32 {
        switch await daemonOwner() {
        case .reply:
            if action == "status" { printStatus(); return 0 }
            switch await SIWCRemote.forward(["action": action], timeout: 60) {
            case .reply(let r):
                print((r["state"] as? String == "failed" ? "✖ " : "") + (r["message"] as? String ?? "Done."))
                return r["state"] as? String == "failed" ? 1 : 0
            default: print("✖ The connection to Briglia was lost; check ChatGPT in briglia menu."); return 1
            }
        case .unsupported: print("✖ " + SettingsClient.unsupportedMessage); return 1
        case .noOwner, .lost: break
        }
        switch action {
        case "status": printStatus(); return 0
        case "logout":
            let r = await SIWCSurface.logout()
            print((r.ok ? "" : "✖ ") + r.message); return r.ok ? 0 : 1
        case "use":
            switch await SIWCFlow.shared.activate(origin: "subscription") {
            case .success: print("Briglia now uses \(SIWCSurface.label)."); return 0
            case .failure(let why): print("✖ Not switched: " + why); return 1
            }
        default:
            print("No ChatGPT sign-in is waiting in this terminal."); return 0
        }
    }

    static func printStatus() {
        let lines = SIWCSurface.statusLines()
        print(lines.isEmpty ? "\(SIWCSurface.label): not signed in." : lines.joined(separator: "\n"))
    }
}
