import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// `briglia setup-api telegram-pair`: the offline menu's Telegram pairing
/// step as one child process that talks JSON lines on stdin and stdout, for
/// a managing program's own window.
///
///   → {"op":"token","operation":"<id>","token":"…"}
///   ← {"ok":true,"bot":"@name"}            and the `menu-pairing` lease is held
///     {"ok":false,"code":"running"}        a Briglia holds the lease
///     {"ok":false,"code":…,"message":…}    the token was not accepted
///   → {"op":"wait"}
///   ← {"event":"candidate","name":…,"user":"<chat id>"}  |  {"event":"timeout"}
///     (a second `wait` after a candidate means "not this one")
///   → {"op":"confirm"}
///   ← {"ok":true,"paired":true}            saved with its receipt; exit 0
///   → {"op":"cancel"}   (or end of input, or SIGTERM)
///     the scan is drained, the lease released, nothing is paired.
///
/// The steps are the menu's own: the token probe, the lease that keeps
/// Briglia off while a bot is being connected, the scan for the person who
/// wrote to the bot, the chat probe, and one settings commit.
///
/// **The receipt.** The confirmation saves the bot and the chat in one
/// atomic batch of the settings store, and the same batch carries this
/// session's operation id. "Telegram is configured" alone proves nothing
/// about this attempt; the receipt does, and it is on disk exactly when the
/// pairing is (read it with `setup-api discover`, never from whether an
/// answer arrived). The token travels on stdin only; this child never
/// starts Briglia; end of input cancels, so a caller that dies takes the
/// session with it and the lease is never left held.
@MainActor
final class TelegramPairSession {
    struct Seams {
        var probe: ([String: Any]) async -> [String: Any]
        var scan: (_ token: String, _ since: Date) async -> MenuTelegramScan
        var chatProbe: (_ token: String, _ chatId: String) async -> SetupAPICore.TelegramChatProbe
        var apply: ([String: Any]) async -> [String: Any]
        var leaseBegin: () -> Bool
        var leaseEnd: () -> Void
        var leaseHeld: () -> Bool
        /// Seconds one `wait` lasts, and between two scans.
        var waitSeconds: Double = 300
        var scanEverySeconds: Double = 2

        @MainActor
        static func live() -> Seams {
            let env = MenuEnvironment()
            let pairing = env.pairing
            // Development builds only: a stand-in for Telegram, so the
            // child process can be exercised without the network.
            if RuntimeSeams.isDev, ProcessInfo.processInfo.environment[fakeKey] == "1" {
                return Seams(
                    probe: { _ in ["ok": true, "bot_username": "fake_bot"] },
                    scan: { _, _ in .found(chatId: "4242", name: "Tester") },
                    chatProbe: { _, _ in SetupAPICore.TelegramChatProbe() },
                    apply: { await MenuSettings.apply($0, checkpoint: {}, origin: "telegram-pair") },
                    leaseBegin: { pairing.begin() }, leaseEnd: { pairing.end() }, leaseHeld: { pairing.held },
                    waitSeconds: 5, scanEverySeconds: 0.2)
            }
            return Seams(
                probe: env.probe, scan: env.telegramScan, chatProbe: env.telegramChatProbe,
                apply: { await MenuSettings.apply($0, checkpoint: {}, origin: "telegram-pair") },
                leaseBegin: { pairing.begin() }, leaseEnd: { pairing.end() }, leaseHeld: { pairing.held })
        }
    }

    nonisolated static let fakeKey = "BRIGLIA_TEST_TELEGRAM_PAIR_FAKE"

    nonisolated static func validOperation(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= 128 && bytes.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }

    private let seams: Seams
    private let emit: ([String: Any]) -> Void
    private var operation: String?
    private var token: String?
    private var since = Date()
    private var candidate: (chatId: String, name: String)?
    private var rejected = Set<String>()
    private var waiting: Task<Void, Never>?
    /// Set once: the session is over (paired, cancelled, input closed).
    private(set) var finished = false
    private(set) var paired = false

    init(seams: Seams, emit: @escaping ([String: Any]) -> Void) {
        self.seams = seams
        self.emit = emit
    }

    private func refuse(_ code: String, _ message: String? = nil) {
        var out: [String: Any] = ["ok": false, "code": code]
        if let message { out["message"] = message }
        emit(out)
    }

    /// One line of input. Returns when the line is dealt with; a `wait`
    /// returns at once and answers later.
    func handle(line: String) async {
        guard !finished else { return }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let op = object["op"] as? String else { return refuse("malformed", "expected one JSON object with an \"op\"") }
        switch op {
        case "token": await takeToken(object)
        case "wait": startWaiting()
        case "confirm": await confirm()
        case "cancel":
            await end()
            emit(["ok": true, "cancelled": true])
        default: refuse("unknown_op")
        }
    }

    private func takeToken(_ object: [String: Any]) async {
        guard token == nil else { return refuse("already_started") }
        guard let id = object["operation"] as? String, Self.validOperation(id) else { return refuse("invalid_operation") }
        guard let raw = object["token"] as? String, raw.contains(":"), raw.count <= 200 else { return refuse("invalid_token") }
        let probe = await seams.probe(["kind": "telegram", "token": raw])
        guard !finished else { return }
        guard probe["ok"] as? Bool == true else {
            return refuse("token_refused", (probe["reason"] as? String) ?? ((probe["error"] as? [String: Any])?["message"] as? String))
        }
        // The lease keeps every Briglia off this bot while the step is open.
        guard seams.leaseBegin() else { return refuse("running") }
        operation = id
        token = raw
        since = Date()
        let bot = probe["bot_username"] as? String ?? ""
        let handle: Any = bot.isEmpty ? NSNull() : "@" + bot
        emit(["ok": true, "bot": handle])
    }

    private func startWaiting() {
        guard let token, seams.leaseHeld() else { return refuse("no_token") }
        guard waiting == nil else { return refuse("already_waiting") }
        // Asked again after a candidate: that one was not the person.
        if let candidate { rejected.insert(candidate.chatId); self.candidate = nil; since = Date() }
        let deadline = Date().addingTimeInterval(seams.waitSeconds)
        waiting = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, !self.finished {
                let result = await self.seams.scan(token, self.since)
                guard !Task.isCancelled, !self.finished else { return }
                switch result {
                case .found(let chatId, let name) where !self.rejected.contains(chatId):
                    self.candidate = (chatId, name)
                    self.waiting = nil
                    self.emit(["event": "candidate", "name": name, "user": chatId])
                    return
                case .failed(let why):
                    self.waiting = nil
                    await self.end(keepingWait: true)
                    self.refuse("scan_failed", why)
                    return
                case .found, .waiting:
                    break
                }
                if Date() >= deadline {
                    self.waiting = nil
                    self.emit(["event": "timeout"])
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(self.seams.scanEverySeconds * 1_000_000_000))
            }
        }
    }

    private func confirm() async {
        guard let token, let operation, seams.leaseHeld() else { return refuse("no_token") }
        guard let candidate else { return refuse("no_candidate") }
        let check = await seams.chatProbe(token, candidate.chatId)
        guard !finished else { return }
        if let failure = check.failure { return refuse("chat_refused", failure) }
        // The step is still open and its lease still held: one commit, with
        // the receipt in the same batch as the bot and the chat.
        guard seams.leaseHeld() else { return refuse("no_token") }
        let result = await seams.apply(["telegram": ["token": token, "chat_id": candidate.chatId, "operation": operation]])
        guard result["ok"] as? Bool == true else {
            let error = result["error"] as? [String: Any]
            return refuse(error?["code"] as? String ?? "save_failed", error?["message"] as? String)
        }
        paired = true
        await end()
        emit(["ok": true, "paired": true])
    }

    /// Ends the session: the scan is cancelled and drained, then the lease
    /// is released. Idempotent.
    func end(keepingWait: Bool = false) async {
        guard !finished else { return }
        finished = true
        if !keepingWait, let waiting {
            waiting.cancel()
            await waiting.value
        }
        waiting = nil
        seams.leaseEnd()
    }

    // MARK: The child process

    /// Reads lines until the session ends, input closes or a SIGTERM
    /// arrives. Exit status: 0 (paired, cancelled, input closed), 143
    /// (SIGTERM).
    static func runOverStandardStreams(output fd: Int32) async -> Int32 {
        let session = TelegramPairSession(seams: .live()) { SetupAPICore.emit($0, toFileDescriptor: fd) }
        let (lines, continuation) = AsyncStream<String>.makeStream()
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { continuation.yield(line) }
            }
            continuation.finish()
        }
        final class Flag: @unchecked Sendable { var terminated = false }
        let flag = Flag()
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            flag.terminated = true
            continuation.finish()
        }
        source.resume()
        for await line in lines {
            await session.handle(line: line)
            if session.finished { break }
        }
        await session.end()
        source.cancel()
        return flag.terminated ? 143 : 0
    }
}
