import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Hidden battery for the inbound adapter (phone channel stage S1): the
/// transport-neutral core (`acceptInbound`, `transcribeInboundVoice`,
/// `takeSignInPaste`) and Telegram's unchanged use of it.
///
/// - `core`: the core with a recording transport and an origin that is not
///   Telegram: outcomes, callback points, "nothing starts before the carrier
///   is saved" on and off, and no Telegram request from the core.
/// - `telegram`: the same points through the real Telegram update handler
///   (answered in process): Telegram's behaviour before S1, pinned.
/// - `uncertain`: a write that fails after it replaced the file. The item is
///   taken back out on disk too and the outcome follows what the file holds
///   when read back; what a restart does with an item left in a file.
/// - `voice`, `signin`: the neutral halves send nothing themselves.
/// - `hostile`: a queued item carrying the reserved prefix reaches the
///   provider neutralized.
///
/// Re-executes itself in a private scratch home and preference domain; the
/// model is the scripted loopback server; no network.
struct InboundAdapterSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__inbound-adapter-selftest",
        abstract: "Internal: verify the inbound adapter core and Telegram's unchanged use of it.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var only: String?

    static let linkName = "briglia-mw-inbound"
    static let rootPrefix = "briglia-inbound-adapter-"

    @MainActor func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev") else {
            print("✖ development build required"); throw ExitCode(1)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard child else { try Self.reexecIsolated(only: only); return }
        let h = MidturnHarness(only: only)
        try await h.runInboundAdapter()
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) inbound adapter check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) inbound adapter checks passed")
    }

    static func reexecIsolated(only: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(rootPrefix + UUID().uuidString)
        for sub in ["home", "home/.config", "home/.local/share", "tmp"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home").path
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        env["CFFIXED_USER_HOME"] = home
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_DATA_HOME"] = home + "/.local/share"
        env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        env.removeValue(forKey: "BRIGLIA_TELEGRAM_API_BASE")
        env.removeValue(forKey: ForceDetach.environmentKey)
        // A differently named hard link gives the child a private preference
        // domain (see MidturnWakeSelftest.reexecIsolated).
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        let linked = root.appendingPathComponent(linkName)
        if link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        SelftestBundle.linkBeside(linked, source: source)
        let process = Process()
        process.executableURL = linked
        process.arguments = ["__inbound-adapter-selftest", "--child"] + (only.map { ["--only", $0] } ?? [])
        process.environment = env
        try process.run()
        process.waitUntilExit()
        TestPrefsDomains.purge(linkName)
        TestPrefsDomains.finalSweep()
        if process.terminationStatus != 0 { throw ExitCode(process.terminationStatus) }
    }
}

/// A transport that only records which callback the core called, in order.
@MainActor
final class InboundTransportLog {
    var events: [String] = []

    func transport() -> InboundTransport {
        InboundTransport(
            notDurablyAccepted: { self.events.append("notDurablyAccepted") },
            heldUntilHistoryLoads: { message in self.events.append("held:\(message.id.uuidString)") },
            refusedHeldQueueUnreadable: { self.events.append("refusedHeldQueue") },
            queuedForRunningTurn: { message in self.events.append("queued:\(message.id.uuidString)") }
        )
    }
}

/// Every Bot API request the manager makes, with its JSON body.
final class InboundTGLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(method: String, body: [String: Any])] = []

    func add(_ method: String, _ body: [String: Any]) { lock.lock(); entries.append((method, body)); lock.unlock() }
    func clear() { lock.lock(); entries = []; lock.unlock() }
    var all: [(method: String, body: [String: Any])] { lock.lock(); defer { lock.unlock() }; return entries }

    /// Maintenance alerts (an unreadable history file raises one, and its
    /// all-clear later) come from the process-wide alert center on its own
    /// schedule, to whichever channel is registered. They are not the
    /// adapter's and are left out of every count below.
    private static func isMaintenanceAlert(_ text: String) -> Bool {
        text.hasPrefix("⚠️ Maintenance issue:") || text.hasPrefix("✅ Recovered:")
    }

    /// The texts sent to Telegram, without maintenance alerts.
    var sent: [String] {
        all.filter { $0.method == "sendMessage" }.compactMap { $0.body["text"] as? String }
            .filter { !Self.isMaintenanceAlert($0) }
    }
    /// The requests the inbound adapter is responsible for.
    var adapterCalls: [String] {
        sent.map { _ in "sendMessage" }
            + all.map(\.method).filter { ["setMessageReaction", "deleteMessage"].contains($0) }
    }
    var reactions: [Int] { all.filter { $0.method == "setMessageReaction" }.compactMap { $0.body["message_id"] as? Int } }
    var deletions: [Int] { all.filter { $0.method == "deleteMessage" }.compactMap { $0.body["message_id"] as? Int } }
}

extension MidturnHarness {

    var inboundHistoryURL: URL { StoragePaths.dataRoot.appendingPathComponent("conversation.json") }
    var inboundQueueURL: URL { StoragePaths.dataRoot.appendingPathComponent("pending_midturn.json") }
    static let inboundOrigin = ConversationManager.appChannelAddress
    static let inboundTelegramOrigin = ChannelAddress(kind: .telegram, chatId: String(tgChatId))

    func runInboundAdapter() async throws {
        let data = StoragePaths.dataRoot.path
        guard data.contains(InboundAdapterSelftest.rootPrefix),
              ProcessInfo.processInfo.processName == InboundAdapterSelftest.linkName else {
            print("✖ refusing to run outside the isolated scratch home / private preference domain (data root \(data))")
            failures += 1; return
        }
        TurnWakeCenter.graceSecondsForTesting = 0.6
        MidturnWakeSignal.forcedDelaySecondsForTesting = 0.8
        server = try CaptureServer()
        defer {
            server.stop()
            TelegramBotService.transportOverrideForTesting = nil
            OpenAITranscriptionService.overrideForTesting = nil
            ConversationManager.heldQueueWriteFaultForTesting = false
            ConversationManager.heldQueuePostWriteFaultForTesting = nil
            ConversationManager.historyWriteFaultForTesting = nil
            ConversationManager.historyPostWriteFaultForTesting = nil
        }
        try configureProvider()
        // No manager of this battery polls. A manager auto-starts its poller
        // when a Telegram pairing is stored, and the poller's startup passes
        // (queue recovery, turn resume) of an earlier row's manager would
        // pick up the next row's files. The switch is a saved preference of
        // this private domain; it is set before any pairing exists.
        ConversationManager().shouldResumePollingOnLaunch = false
        if section("item") { inboundItemSection() }
        if section("core") { try await inboundCoreIdleSection() }
        if section("core") { try await inboundCoreBusySection() }
        if section("core") { try await inboundCoreHeldSection() }
        if section("uncertain") { try await inboundUncertainIdleSection() }
        if section("uncertain") { try await inboundUncertainBusySection() }
        if section("uncertain") { try await inboundUncertainEmptyQueueSection() }
        if section("uncertain") { try await inboundUncertainHeldSection() }
        if section("telegram") { try await inboundTelegramAcceptSection() }
        if section("telegram") { try await inboundTelegramHeldSection() }
        if section("voice") { try await inboundVoiceSection() }
        if section("signin") { try await inboundSignInSection() }
        if section("hostile") { try await inboundHostileSection() }
    }

    /// A manager with the real Telegram channel answered in process, and
    /// every Bot API request recorded with its body.
    func inboundManager(_ log: InboundTGLog, api: TGFakeBotAPI = TGFakeBotAPI(),
                        transcription: TGFakeTranscription = TGFakeTranscription(),
                        openAIKey: String? = "synthetic-openai-transcription-key") async -> ConversationManager {
        let manager = await tgManager(api: api, transcription: transcription, openAIKey: openAIKey)
        inboundRecord(log, api: api)
        await inboundSettle(log)
        return manager
    }

    func inboundRecord(_ log: InboundTGLog, api: TGFakeBotAPI) {
        TelegramBotService.transportOverrideForTesting = { request in
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            log.add(request.url?.lastPathComponent ?? "", body)
            return api.handle(request)
        }
    }

    /// Let registration requests (identity lookups) finish, then start clean.
    func inboundSettle(_ log: InboundTGLog) async {
        try? await Task.sleep(nanoseconds: 200_000_000)
        log.clear()
    }

    /// Replace conversation.json with a directory: every history save fails.
    func inboundBreakHistory() throws {
        try? FileManager.default.removeItem(at: inboundHistoryURL)
        try FileManager.default.createDirectory(at: inboundHistoryURL, withIntermediateDirectories: false)
    }

    func inboundRepairHistory() {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: inboundHistoryURL.path, isDirectory: &isDir), isDir.boolValue {
            try? FileManager.default.removeItem(at: inboundHistoryURL)
        }
    }

    func inboundSavedHistory() -> [Message] {
        guard let data = try? Data(contentsOf: inboundHistoryURL) else { return [] }
        return (try? JSONDecoder().decode([Message].self, from: data)) ?? []
    }

    /// A manager whose held-message file cannot be read while history can.
    func inboundManagerWithUnreadableQueue() async throws -> (manager: ConversationManager, garbage: Data) {
        let seed = await freshManager()
        seed._testSeedHistory([user("earlier exchange")])
        let garbage = Data("{ held queue undecodable, history fine".utf8)
        try garbage.write(to: inboundQueueURL)
        let next = await restart()
        next._testStartupPasses()
        _ = await next._testAwaitIdle(timeout: 3)
        return (next, garbage)
    }

    // MARK: item — normalization

    func inboundItemSection() {
        let origin = Self.inboundOrigin
        let item = InboundItem(content: "normalized text",
                               images: [(fileName: "a.jpg", fileSize: 11)],
                               documents: [(fileName: "b.pdf", fileSize: 22), (fileName: "c.bin", fileSize: 33)],
                               referencedImages: [(fileName: "ref_d.jpg", fileSize: 44)],
                               referencedDocuments: [(fileName: "ref_e.pdf", fileSize: 55)],
                               origin: origin)
        let m = item.message
        check("IA1 an item becomes a user text message with its content",
              m.role == .user && m.kind == .userText && m.content == "normalized text")
        check("IA2 images and documents keep their names and sizes, in order",
              m.imageFileNames == ["a.jpg"] && m.imageFileSizes == [11]
                && m.documentFileNames == ["b.pdf", "c.bin"] && m.documentFileSizes == [22, 33])
        check("IA3 referenced files keep their names; referenced documents their sizes",
              m.referencedImageFileNames == ["ref_d.jpg"] && m.referencedDocumentFileNames == ["ref_e.pdf"]
                && m.referencedDocumentFileSizes == [55])
        check("IA4 the origin is the one stated, and the carrier rule is off unless asked",
              m.originChannel == origin && item.origin == origin && !item.requireSavedCarrier)
        let none = InboundItem(content: "no origin", origin: nil)
        check("IA5 an item without an origin has none (never inferred)", none.message.originChannel == nil && none.origin == nil)
        let wrapped = InboundItem(message: m, requireSavedCarrier: true)
        check("IA6 an item for a built message keeps that message, its id and its origin",
              wrapped.message.id == m.id && wrapped.message.timestamp == m.timestamp && wrapped.origin == origin
                && wrapped.requireSavedCarrier)
        let again = InboundItem(content: "normalized text", origin: origin)
        check("IA7 the message is built once per item (stable id), and each item has its own",
              item.message.id == m.id && again.message.id != m.id)
    }
}
