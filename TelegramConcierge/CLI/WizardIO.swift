import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Terminal input helpers for the wizard and doctor: plain prompts, yes/no,
/// and no-echo secret entry with a masked preview (`sk-…3k9f`) so the user
/// can verify what was pasted without it ever appearing on screen.
enum WizardIO {
    /// The next line, for a thread that may still wait for one when the
    /// program ends. On Linux `exit()` waits for the lock of stdin, and
    /// `readLine()` holds it until a line comes: so wait without it first.
    static func nextLine() -> String? {
        #if os(Linux)
        if let input = stdin, input.pointee._IO_read_ptr == input.pointee._IO_read_end {
            var waiting = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            while poll(&waiting, 1, -1) < 0, errno == EINTR {}
        }
        #endif
        return readLine(strippingNewline: true)
    }

    /// Script the same prompt, default and validation loops in offline tests.
    struct Terminal {
        var read: (_ hidden: Bool) -> String? = { _ in WizardIO.nextLine() }
        var write: (String) -> Void = { print($0, terminator: ""); fflush(stdout) }
        var echo = Echo()
        func say(_ line: String) { write(line + "\n") }

        func readHidden(_ prompt: String) throws -> String? {
            try echo.readHidden(prompt, write: write) { read(true) }
        }

        /// EOF and terminal errors must stop before any default is accepted.
        /// Exit only after the terminal has been restored (exit skips defers).
        func line(_ prompt: String, hidden: Bool = false) -> String {
            do {
                let answer: String?
                if hidden { answer = try readHidden(prompt) }
                else { write(prompt); answer = read(false) }
                if let answer { return answer }
                say("\nInput closed — stopping here. Finished steps stay saved; run `briglia setup` to continue.")
            } catch {
                say(Echo.failureMessage)
            }
            Foundation.exit(1)
        }
    }

    static func ask(_ prompt: String, default defaultValue: String? = nil, io: Terminal = Terminal()) -> String {
        let line = io.line("\(prompt): ").trimmingCharacters(in: .whitespaces)
        if line.isEmpty, let defaultValue { return defaultValue }
        return line
    }

    /// A misplaced key must never be echoed. Preserve whitespace for validation.
    static func askModelID(default saved: String?, io: Terminal) -> String {
        let hint = saved.map { " [\($0)]" } ?? ""
        let raw = io.line("Model ID\(hint) (input hidden): ", hidden: true)
        return raw.isEmpty ? (saved ?? "") : raw
    }

    static func askNonEmpty(_ prompt: String) -> String {
        while true {
            let value = ask(prompt)
            if !value.isEmpty { return value }
            print("  A value is required.")
        }
    }

    static func askYesNo(_ prompt: String, default defaultValue: Bool, io: Terminal = Terminal()) -> Bool {
        let hint = defaultValue ? "[Y/n]" : "[y/N]"
        while true {
            let answer = ask("\(prompt) \(hint)", io: io).lowercased()
            if answer.isEmpty { return defaultValue }
            if ["y", "yes"].contains(answer) { return true }
            if ["n", "no"].contains(answer) { return false }
            io.say("  Please answer y or n.")
        }
    }

    /// Read a secret without echoing it, then show a masked preview.
    static func askSecret(_ prompt: String, io: Terminal = Terminal()) -> String {
        let secret = io.line("\(prompt) (input hidden): ", hidden: true)
        io.say(secret.isEmpty ? "(empty)" : masked(secret))
        return secret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Secret entry + inline probe loop: re-asks until the probe passes or the
    /// user explicitly keeps a failing value. When a `current` value is
    /// already saved (wizard rerun or resumed setup), Enter keeps it without
    /// re-probing — it was validated when it was stored.
    static func askSecretValidated(
        _ prompt: String,
        current: String? = nil,
        io: Terminal = Terminal(),
        probe: (String) async -> String?
    ) async -> String {
        await askSecretValidated(prompt, current: current, optional: false, io: io, probe: probe) ?? ""
    }

    /// `optional: true`: Enter with nothing saved skips the step (returns nil).
    static func askSecretValidated(
        _ prompt: String,
        current: String?,
        optional: Bool,
        io: Terminal = Terminal(),
        probe: (String) async -> String?
    ) async -> String? {
        let saved = current.flatMap { $0.isEmpty ? nil : $0 }
        if let saved {
            io.say("  Saved key \(masked(saved)) found — press Enter to keep it.")
        }
        while true {
            let secret = askSecret(prompt, io: io)
            if secret.isEmpty {
                if let saved {
                    io.say("  ✔ keeping the saved key")
                    return saved
                }
                if optional { return nil }
                io.say("  A key is required here.")
                continue
            }
            io.write("  validating… ")
            if let failure = await probe(secret) {
                io.say("✖ \(failure)")
                if askYesNo("Keep this key anyway?", default: false, io: io) { return secret }
                continue
            }
            io.say("✔")
            return secret
        }
    }

    static func masked(_ value: String) -> String {
        guard value.count > 10 else { return "•••" }
        return "\(value.prefix(5))…\(value.suffix(4))"
    }

    struct TerminalOperations {
        var isTTY: () -> Bool = { isatty(STDIN_FILENO) == 1 }
        var get: () -> termios? = {
            var state = termios()
            return tcgetattr(STDIN_FILENO, &state) == 0 ? state : nil
        }
        var set: (termios) -> Bool = { state in
            var target = state
            return tcsetattr(STDIN_FILENO, TCSAFLUSH, &target) == 0
        }
    }

    /// Keep verification and prompt output together under the lock, then
    /// release it so a signal can restore stdin during the blocking read.
    final class Echo {
        static let failureMessage = "Couldn't hide your typing here; run setup in a normal terminal."
        struct Unavailable: Error {}
        private let operations: TerminalOperations
        private let signals: [Int32]
        private let language: String
        private let lock = NSLock()
        private var original: termios?
        private var interrupted = false

        init(operations: TerminalOperations = .init(), signals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGQUIT],
             language: String = MenuEnvironment.defaultLanguage()) {
            self.operations = operations
            self.signals = signals
            self.language = language
        }

        private func restoreLocked(write: (String) -> Void) -> Bool {
            guard let original else { return true }
            self.original = nil
            if operations.set(original) { return true }
            // Retry a failed restore, but discard the answer on any failure.
            if !operations.set(original) {
                interrupted = true
                write(language == "it"
                      ? "\nIl terminale potrebbe non mostrare ciò che scrivi. Digita `stty sane` e premi Invio.\n"
                      : "\nYour terminal may not show what you type. Type `stty sane` and press Return.\n")
            }
            return false
        }

        func interrupt(write: (String) -> Void = { print($0, terminator: ""); fflush(stdout) }) {
            lock.withLock {
                interrupted = true
                _ = restoreLocked(write: write)
            }
        }

        func readHidden(_ prompt: String, write: @escaping (String) -> Void, read: () -> String?) throws -> String? {
            guard operations.isTTY() else { write(prompt); return read() }
            // Dispatch handlers run outside signal context. Quick setup
            // supplies its own SIGINT handler to shut down the menu too.
            let cancel = signals.map { number -> () -> Void in
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                let previous = signal(number, SIG_IGN)
                source.setEventHandler {
                    self.interrupt(write: write)
                    _exit(128 + number)
                }
                source.resume()
                return { source.cancel(); signal(number, previous) }
            }
            defer { for stop in cancel { stop() } }
            try lock.withLock {
                guard !interrupted, var hidden = operations.get() else { throw Unavailable() }
                original = hidden
                hidden.c_lflag &= ~tcflag_t(ECHO)
                guard operations.set(hidden), let actual = operations.get(), actual.c_lflag & tcflag_t(ECHO) == 0 else {
                    _ = restoreLocked(write: write)
                    throw Unavailable()
                }
                write(prompt)
            }
            let answer = read()
            guard lock.withLock({ restoreLocked(write: write) && !interrupted }) else { throw Unavailable() }
            write("\n")
            return answer
        }
    }
}

/// Inline network validation probes. Each returns nil on success or a short
/// human-readable failure reason.
/// Dev-build-only redirection of every setup probe to a local mock server
/// (`BRIGLIA_DEV_PROBE_BASE=http://127.0.0.1:port`), for the quick-setup
/// headless smoke and browser tests. Release builds (no `-dev` suffix)
/// ignore the variable entirely.
enum DevProbeOverride {
    static let base: String? = {
        guard adaCLIVersion.hasSuffix("-dev"),
              let raw = ProcessInfo.processInfo.environment["BRIGLIA_DEV_PROBE_BASE"], !raw.isEmpty else { return nil }
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }()
    static func url(_ production: String, dev path: String) -> String {
        guard let base else { return production }
        return base + path
    }
    static func chatBase(_ production: String, service: String) -> String {
        guard let base else { return production }
        return "\(base)/\(service)/v1"
    }
}

enum Probes {
    /// How a failed probe should steer the retry loop: auth failures are
    /// terminal for the key, server-side failures say nothing about the key
    /// (the gateway authenticated it before routing), anything else is a
    /// plain refusal.
    enum FailureClass {
        case auth, serverSide, other
    }

    static func classifyFailure(_ failure: String) -> FailureClass {
        if failure.contains(" returned HTTP 401") || failure.contains(" returned HTTP 403") {
            return .auth
        }
        if failure.contains(" returned HTTP 5") { return .serverSide }
        return .other
    }

    /// Key probe with fallback models: a single model's upstream being down
    /// (503 from the gateway) must not brick setup, so on a server-side
    /// failure the next candidate is tried. Auth failures return immediately
    /// — no model choice can fix a bad key.
    static func chatCompletion(
        baseURL: String, apiKey: String?, model: String, fallbackModels: [String]
    ) async -> String? {
        var lastFailure: String?
        // One probe lane for the whole operation, shared by every fallback
        // candidate (plan §3.1).
        let lane = AffinityLane.probe(UUID())
        for candidate in [model] + fallbackModels {
            let failure = await chatCompletion(baseURL: baseURL, apiKey: apiKey, model: candidate, lane: lane)
            guard let failure else {
                if candidate != model {
                    print("(\(model) endpoint is down — validated with \(candidate) instead)",
                          terminator: " ")
                }
                return nil
            }
            lastFailure = failure
            switch classifyFailure(failure) {
            case .serverSide: continue
            case .auth, .other: return failure
            }
        }
        return (lastFailure ?? "server error")
            + " — the key itself authenticated; the model endpoints look temporarily down. Retry in a few minutes, or keep the key."
    }

    /// One tiny completion against any OpenAI-compatible /chat/completions.
    /// `lane` defaults to a fresh probe lane for single-shot callers.
    static func chatCompletion(baseURL rawBase: String, apiKey: String?, model: String,
                               lane: AffinityLane = .probe(UUID())) async -> String? {
        var baseURL = rawBase
        if DevProbeOverride.base != nil {
            if rawBase == OpenCodeGo.baseURL { baseURL = DevProbeOverride.chatBase(rawBase, service: "opencode") }
            else if rawBase == "https://openrouter.ai/api/v1" { baseURL = DevProbeOverride.chatBase(rawBase, service: "openrouter") }
        }
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmedBase)/chat/completions") else { return "invalid base URL" }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        do {
            try SessionAffinity.decorate(&request, apiKey: apiKey ?? "", lane: lane)
        } catch {
            return "session affinity state unavailable: \(error)"
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": [["role": "user", "content": "Reply with OK"]],
            // No output cap (owner rule 2026-09-29): a reasoning model can
            // spend a 10-token cap before answering and fail the probe.
        ])
        // A request with a key goes out under the key rule: never to an
        // address it refuses, and never on through a redirect it refuses.
        if let apiKey, !apiKey.isEmpty { return await expectHTTP200Keyed(request, service: "endpoint") }
        return await expectHTTP200(request, service: "endpoint")
    }

    static func openAI(apiKey: String) async -> String? {
        var request = URLRequest(url: URL(string: DevProbeOverride.url("https://api.openai.com/v1/models", dev: "/openai/v1/models"))!)
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return await expectHTTP200(request, service: "OpenAI", secret: apiKey)
    }

    static func serper(apiKey: String) async -> String? {
        var request = URLRequest(url: URL(string: DevProbeOverride.url("https://google.serper.dev/search", dev: "/serper/search"))!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(apiKey, forHTTPHeaderField: "X-API-KEY")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["q": "ping", "num": 1])
        return await expectHTTP200(request, service: "Serper", secret: apiKey)
    }

    /// `briglia doctor --online` without a Serper key: one fixed query
    /// ("briglia doctor probe") to Parallel under this profile's existing
    /// search session (never minted here).
    static func parallelKeyless() async -> String? {
        guard case .valid(let session) = ParallelSessionStore.state() else { return "no search session yet (created on the first free search)" }
        do {
            _ = try await ParallelSearchClient.shared.search(query: "briglia doctor probe", sessionID: session, depth: 1)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func jina(apiKey: String) async -> String? {
        var request = URLRequest(url: URL(string: DevProbeOverride.url("https://r.jina.ai/https://example.com/", dev: "/jina/https://example.com/"))!)
        request.timeoutInterval = 45
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return await expectHTTP200(request, service: "Jina", secret: apiKey)
    }

    static func telegram(token: String) async -> String? {
        guard let url = URL(string: DevProbeOverride.url("https://api.telegram.org/bot\(token)/getMe", dev: "/telegram/bot\(token)/getMe")) else {
            return "invalid token format"
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        return await expectHTTP200(request, service: "Telegram", secret: token)
    }

    /// `secret`: the credential the request carries. A failure never
    /// repeats it (a server can echo it in an error body).
    private static func expectHTTP200(_ request: URLRequest, service: String, secret: String? = nil) async -> String? {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return httpFailure(data: data, response: response, service: service, secret: secret)
        } catch {
            return redacting(secret, in: "\(service) unreachable: \(error.localizedDescription)")
        }
    }

    /// The same check for a request that carries a key, sent through
    /// `KeyedHTTP`: a refused address or redirect is answered with the
    /// rule's own words, and nothing went there.
    private static func expectHTTP200Keyed(_ request: URLRequest, service: String) async -> String? {
        do {
            // A probe reads only the status and an excerpt: a long answer is
            // cut, never a failure (as before the key rule).
            let key = bearerKey(of: request)
            let (data, response) = try await KeyedHTTP.send(request, failOnOverflow: false)
            // An answer cut at the limit can end inside an echoed key, which
            // no redaction recognizes in part: its excerpt is not shown.
            return httpFailure(data: data, response: response, service: service, secret: key,
                               cut: data.count >= KeyedHTTP.maxBodyBytes)
        } catch let refusal as KeyedHTTP.Refusal {
            return refusal.description
        } catch {
            return redacting(bearerKey(of: request), in: "\(service) unreachable: \(error.localizedDescription)")
        }
    }

    private static func bearerKey(of request: URLRequest) -> String? {
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else { return nil }
        return String(header.dropFirst("Bearer ".count))
    }

    /// Every copy of `key` in `text` replaced by "[key]".
    static func redacting(_ key: String?, in text: String) -> String {
        guard let key, !key.isEmpty else { return text }
        return text.replacingOccurrences(of: key, with: "[key]")
    }

    /// The whole body is redacted BEFORE its excerpt is cut, so a key that
    /// crosses the cut never shows in part.
    static func httpFailure(data: Data, response: URLResponse, service: String, secret: String?,
                            cut: Bool = false) -> String? {
        guard let http = response as? HTTPURLResponse else { return "no HTTP response" }
        guard http.statusCode == 200 else {
            if cut { return "\(service) returned HTTP \(http.statusCode) — (an answer too long to show)" }
            let body = String(data: data, encoding: .utf8)
                .map { redacting(secret, in: $0) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(140)
            let detail = (body?.isEmpty == false) ? " — \(body!)" : ""
            return "\(service) returned HTTP \(http.statusCode)\(detail)"
        }
        return nil
    }
}
