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
/// Cancel, end of input and SIGTERM are seen at once, also while a step is
/// waiting on Telegram or preparing the save: nothing that was not already
/// being written is written afterwards.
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
/// Set from any thread when the session is cancelled (a `cancel` line, the
/// end of input, SIGTERM). The cancel and the start of the save's durable
/// phase are one ordered decision under this lock: a cancel that is set
/// when the settings writer takes its last look saves nothing; once that
/// look has let the durable phase begin, a later cancel finds the batch
/// being written and the pairing is reported as made.
final class TelegramPairCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var durable = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
    /// The writer's last look: false when a cancel was seen (nothing is
    /// written).
    func enterDurable() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value { return false }
        durable = true
        return true
    }
    /// The save's durable phase has begun.
    var durableBegun: Bool { lock.lock(); defer { lock.unlock() }; return durable }
}

@MainActor
final class TelegramPairSession {
    enum Lease: Equatable {
        case held
        /// A Briglia (or another pairing step) holds the lease now.
        case running
        /// The lock could not be taken for another reason.
        case storage(String)
    }

    struct Seams {
        var probe: ([String: Any]) async -> [String: Any]
        var scan: (_ token: String, _ since: Date) async -> MenuTelegramScan
        var chatProbe: (_ token: String, _ chatId: String) async -> SetupAPICore.TelegramChatProbe
        /// The settings request, this attempt's receipt (saved in the same
        /// batch) and the checkpoint (called while the change is prepared
        /// and right before it is committed).
        var apply: ([String: Any], String, @escaping @Sendable () throws -> Void) async -> [String: Any]
        /// The storage roots, as a command that writes prepares them. nil: ready.
        var prepareStorage: () -> String?
        var leaseBegin: () -> Lease
        var leaseEnd: () -> Void
        var leaseHeld: () -> Bool
        /// Seconds one `wait` lasts, and between two scans.
        var waitSeconds: Double = 300
        var scanEverySeconds: Double = 2

        static func prepareRoots() -> String? {
            if let refusal = SetupAPICore.migrationRefusal() {
                return ((refusal["error"] as? [String: Any])?["message"] as? String) ?? "this install must be migrated first"
            }
            do { try StoragePaths.ensureRootsChecked(); return nil } catch { return "\(error)" }
        }

        /// The `menu-pairing` lease: `running` only when another process is
        /// shown to hold it.
        static func begin(_ pairing: MenuPairingLease) -> Lease {
            if pairing.begin() { return .held }
            if pairing.plainFileOnly, let failure = pairing.lastFailure {
                // Another process holds the lock (the acquisition's own
                // descriptor said so): `running`, decided without opening
                // the file again.
                if failure.contended { return .running }
                // Any other failure of its own attempt (a lock file the
                // session does not use: a link, a file with another name or
                // of another kind; an open or lock error): `storage`, and the
                // file is not opened again to look at it.
                return .storage(failure.description)
            }
            if adaCLIVersion.hasSuffix("-dev") { beforeProbeForTesting?() }
            switch UnleasedInstances.probe(StoragePaths.dataRoot) {
            case .held: return .running
            case .free: return pairing.begin() ? .held : .storage("the instance lock could not be taken")
            case .unknown(let why): return .storage(why)
            }
        }

        /// Development builds only: runs right before `begin` looks at the
        /// lock by its path (the selftest records that the look happened).
        nonisolated(unsafe) static var beforeProbeForTesting: (() -> Void)?

        @MainActor
        static func live() -> Seams {
            let env = MenuEnvironment()
            let pairing = env.pairing
            // (Its lock file is written only when it is a plain file of its own.)
            pairing.plainFileOnly = true
            var seams = Seams(
                probe: env.probe, scan: env.telegramScan, chatProbe: env.telegramChatProbe,
                apply: { request, receipt, checkpoint in
                    await MenuSettings.apply(request, checkpoint: checkpoint, origin: "telegram-pair", pairingReceipt: receipt)
                },
                prepareStorage: { prepareRoots() },
                leaseBegin: { begin(pairing) }, leaseEnd: { pairing.end() }, leaseHeld: { pairing.held })
            // Development builds only: a stand-in for Telegram, so the
            // child process can be exercised without the network. `slow`:
            // the chat probe takes three seconds.
            if RuntimeSeams.isDev, let fake = ProcessInfo.processInfo.environment[fakeKey], !fake.isEmpty {
                seams.probe = { _ in ["ok": true, "bot_username": "fake_bot"] }
                seams.scan = { _, _ in .found(chatId: "4242", name: "Tester") }
                seams.chatProbe = { _, _ in
                    if fake == "slow" { try? await Task.sleep(nanoseconds: 3_000_000_000) }
                    return SetupAPICore.TelegramChatProbe()
                }
                seams.waitSeconds = 5
                seams.scanEverySeconds = 0.2
            }
            return seams
        }
    }

    nonisolated static let fakeKey = "BRIGLIA_TEST_TELEGRAM_PAIR_FAKE"

    nonisolated static func validOperation(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= 128 && bytes.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }

    /// `text` without the token, whole or its secret half, however a
    /// service echoed it back (an error body can quote the request).
    nonisolated static func scrub(_ text: String, token: String) -> String {
        var out = text
        let secret = token.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        for piece in [token, secret] where piece.count >= 8 { out = out.replacingOccurrences(of: piece, with: "•••") }
        return out
    }

    private let seams: Seams
    private let output: ([String: Any]) -> Void
    private var operation: String?
    private var token: String?
    private var since = Date()
    private var candidate: (chatId: String, name: String)?
    private var rejected = Set<String>()
    private var waiting: Task<Void, Never>?
    /// Set as soon as a cancel is seen, whatever step is in flight.
    let cancel = TelegramPairCancel()
    /// Set once: the session is over (paired, cancelled, input closed).
    private(set) var finished = false
    private(set) var paired = false

    init(seams: Seams, emit: @escaping ([String: Any]) -> Void) {
        self.seams = seams
        self.output = emit
    }

    /// Every line this session writes: no token in any text of it.
    private func emit(_ object: [String: Any]) {
        guard let token else { return output(object) }
        output(object.mapValues { ($0 as? String).map { Self.scrub($0, token: token) as Any } ?? $0 })
    }

    private func refuse(_ code: String, _ message: String? = nil) {
        var out: [String: Any] = ["ok": false, "code": code]
        if let message { out["message"] = message }
        emit(out)
    }

    /// A cancel was seen (a `cancel` line, the end of input, a signal):
    /// from here nothing new is started, a wait in flight is cancelled, and
    /// a save that has not reached its last checkpoint is not made.
    func requestCancel() {
        cancel.set()
        waiting?.cancel()
    }

    /// One line of input. Returns when the line is dealt with; a `wait`
    /// returns at once and answers later.
    func handle(line: String) async {
        guard !finished else { return }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let op = object["op"] as? String else { return refuse("malformed", "expected one JSON object with an \"op\"") }
        if op == "cancel" || cancel.isSet {
            requestCancel()
            await end()
            emit(["ok": true, "cancelled": true])
            return
        }
        switch op {
        case "token": await takeToken(object)
        case "wait": startWaiting()
        case "confirm": await confirm()
        default: refuse("unknown_op")
        }
    }

    private func takeToken(_ object: [String: Any]) async {
        guard token == nil else { return refuse("already_started") }
        guard let id = object["operation"] as? String, Self.validOperation(id) else { return refuse("invalid_operation") }
        guard let raw = object["token"] as? String, raw.contains(":"), raw.count <= 200 else { return refuse("invalid_token") }
        let probe = await seams.probe(["kind": "telegram", "token": raw])
        guard !finished, !cancel.isSet else { return }
        guard probe["ok"] as? Bool == true else {
            let reason = (probe["reason"] as? String) ?? ((probe["error"] as? [String: Any])?["message"] as? String)
            return refuse("token_refused", reason.map { Self.scrub($0, token: raw) })
        }
        // As a command that writes: the storage roots first. Then the lease
        // that keeps every Briglia off this bot while the step is open.
        if let problem = seams.prepareStorage() { return refuse("storage", problem) }
        switch seams.leaseBegin() {
        case .held: break
        case .running: return refuse("running")
        case .storage(let why): return refuse("storage", why)
        }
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
            while let self, !Task.isCancelled, !self.finished, !self.cancel.isSet {
                let result = await self.seams.scan(token, self.since)
                guard !Task.isCancelled, !self.finished, !self.cancel.isSet else { return }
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
        // A cancel that arrived while Telegram was asked: nothing is saved.
        guard !finished, !cancel.isSet else { return }
        if let failure = check.failure { return refuse("chat_refused", failure) }
        // The step is still open and its lease still held: one commit, with
        // the receipt in the same batch as the bot and the chat. The cancel
        // is its checkpoint, up to the last moment before the write; once
        // the write has begun the batch is wholly there or not at all.
        guard seams.leaseHeld() else { return refuse("no_token") }
        let cancel = self.cancel
        // This child makes one commit: the writer's last look is the cancel,
        // and only this commit may write the pairing receipt.
        SettingsWriter.lastLookBeforeDurable = { cancel.enterDurable() ? nil : "The pairing was cancelled; nothing was saved." }
        SettingsWriter.pairingReceiptAuthorized = true
        let result = await seams.apply(["telegram": ["token": token, "chat_id": candidate.chatId]], operation) {
            if cancel.isSet { throw CancellationError() }
        }
        SettingsWriter.pairingReceiptAuthorized = false
        SettingsWriter.lastLookBeforeDurable = nil
        guard result["ok"] as? Bool == true else {
            if cancel.isSet { return }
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
    /// arrives. A `cancel` line, the end of input and the signal are acted
    /// on when they arrive, not when the step in flight has finished. Exit
    /// status: 0 (paired, cancelled, input closed), 143 (SIGTERM).
    static func runOverStandardStreams(output fd: Int32) async -> Int32 {
        let session = TelegramPairSession(seams: .live()) { SetupAPICore.emit($0, toFileDescriptor: fd) }
        let cancel = session.cancel
        let (lines, continuation) = AsyncStream<String>.makeStream()
        final class Flag: @unchecked Sendable { var terminated = false }
        let flag = Flag()
        // What ends the session is noticed on its own thread or queue, so a
        // step that is waiting cannot delay it.
        let stop: @Sendable () -> Void = {
            cancel.set()
            continuation.finish()
            Task { @MainActor in session.requestCancel() }
        }
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                let op = ((try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any])?["op"] as? String
                if op == "cancel" {
                    cancel.set()
                    Task { @MainActor in session.requestCancel() }
                }
                continuation.yield(line)
            }
            stop()
        }
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler {
            flag.terminated = true
            stop()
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
