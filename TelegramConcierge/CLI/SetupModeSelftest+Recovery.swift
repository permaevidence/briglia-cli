import Foundation

extension MidturnHarness {
    /// A 1×1 PNG.
    static let smPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==")!

    /// A restarted process: a new manager over the files as they are, with no
    /// provider unless `provider`, Telegram answered by `api`, polling.
    func smRestart(provider: Bool, api: TGFakeBotAPI) async -> ConversationManager {
        let manager = await smManager(provider: provider, api: api, reset: false)
        await manager.startPolling()
        return manager
    }

    // MARK: attachments restored at start (§1.2)

    func smAttachmentsSection() async throws {
        await smReset()
        smRemoveProvider()
        let api = TGFakeBotAPI()
        let first = await smManager(provider: false, api: api, reset: false)
        try Self.smPNG.write(to: first.imagesDirectory.appendingPathComponent("kept-photo.png"))
        let buffers = ConversationManager.PendingInboundBuffers(
            images: [ConversationManager.PendingFileRecord(fileName: "kept-photo.png", fileSize: Self.smPNG.count)],
            documents: [], referencedImages: [], referencedDocuments: [],
            forwardContext: nil, replyContext: nil, attachmentNotes: [])
        try JSONEncoder().encode(buffers).write(to: first.pendingAttachmentsFileURL)
        // The file is re-encoded when written back: compared by content
        // (canonical JSON), since JSONEncoder's key order is not stable
        // across processes (seen on Linux).
        func canonical(_ data: Data?) -> Data? {
            guard let data, let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        let fileBefore = canonical(smFileBytes(first.pendingAttachmentsFileURL))
        await first.startPolling()
        check("SM23 setup start: the restored attachment is kept apart, not in the ordinary buffers",
              first.runMode == .setup && first.setupDeferredInbound?.images.map(\.fileName) == ["kept-photo.png"]
              && first.pendingImages.isEmpty)
        await smTelegramText(first, 6301, "a text in setup mode")
        first.persistPendingInboundBuffers()
        let exchanged = first._testMessages.first { $0.content == "a text in setup mode" }
        check("SM24 a real Telegram setup exchange: the kept attachment is not attached; its file is written back with the same content",
              exchanged?.imageFileNames.isEmpty == true && fileBefore != nil && canonical(smFileBytes(first.pendingAttachmentsFileURL)) == fileBefore,
              "exchanged \(exchanged.map { "\($0.imageFileNames)" } ?? "nil") file \(String(decoding: smFileBytes(first.pendingAttachmentsFileURL) ?? Data(), as: UTF8.self)) before \(String(decoding: fileBefore ?? Data(), as: UTF8.self)) messages \(first._testMessages.map(\.content).suffix(3))")
        first.stopPolling()
        let second = await smRestart(provider: false, api: api)
        check("SM25 another setup-mode restart keeps it",
              second.runMode == .setup && second.setupDeferredInbound?.images.map(\.fileName) == ["kept-photo.png"]
              && fileBefore != nil && canonical(smFileBytes(second.pendingAttachmentsFileURL)) == fileBefore)
        try configureProvider()
        server.clear()
        server.script([Self.chatText("I see the photo.")])
        let entered = await second.enterFullMode()
        check("SM26 the switch merges it back into the ordinary buffers",
              entered && second.runMode == .full && second.setupDeferredInbound == nil
              && second.pendingImages.map(\.fileName) == ["kept-photo.png"])
        await smTelegramText(second, 6302, "what is in the photo?")
        _ = await second._testAwaitIdle(timeout: 20)
        let asked = second._testMessages.first { $0.content == "what is in the photo?" }
        check("SM27 full mode: the next message carries it and reaches the provider",
              asked?.imageFileNames == ["kept-photo.png"] && !server.completeRequests.isEmpty,
              "images \(asked?.imageFileNames ?? []) requests \(server.completeRequests.count)")
        second.stopPolling()
    }

    // MARK: mid-turn queue and interrupted turn (§1.2)

    func smQueueAndMarkerSection() async throws {
        await smReset()
        smRemoveProvider()
        let api = TGFakeBotAPI()
        let seed = await smManager(provider: false, api: api, reset: false)
        let queued = user("queued before the restart")
        try JSONEncoder().encode([queued]).write(to: seed.pendingMidTurnFileURL)
        let queueBefore = smFileBytes(seed.pendingMidTurnFileURL)
        let manager = await smRestart(provider: false, api: api)
        check("SM28 setup start: the mid-turn queue file is kept as it is and loaded, nothing reaches history",
              manager.runMode == .setup && smFileBytes(manager.pendingMidTurnFileURL) == queueBefore
              && manager._testQueue.map(\.id) == [queued.id] && !manager._testMessages.contains { $0.id == queued.id }
              && server.completeRequests.isEmpty && !manager._testIsActive)
        await smTelegramText(manager, 6401, "a text while the queue waits")
        check("SM29 a setup exchange leaves the queue file unchanged", smFileBytes(manager.pendingMidTurnFileURL) == queueBefore)
        manager.stopPolling()
        let again = await smRestart(provider: false, api: api)
        check("SM30 another setup-mode restart: the queue file still unchanged", smFileBytes(again.pendingMidTurnFileURL) == queueBefore)
        try configureProvider()
        server.clear()
        server.script([Self.chatText("answering the queued message"), Self.chatText("ok"), Self.chatText("ok")])
        let entered = await again.enterFullMode()
        _ = await again._testAwaitIdle(timeout: 20)
        check("SM31 the switch admits it to history once and answers it; the file goes",
              entered && again._testMessages.filter { $0.id == queued.id }.count == 1
              && !FileManager.default.fileExists(atPath: again.pendingMidTurnFileURL.path)
              && server.completeRequests.count == 1 && again._testQueue.isEmpty
              && requestBodies().contains { $0.contains("queued before the restart") },
              "requests \(server.completeRequests.count) queue \(again._testQueue.count)")
        again.stopPolling()

        // The interrupted turn: kept through setup mode, resumed by the switch.
        await smReset()
        smRemoveProvider()
        let base = await smManager(provider: false, api: api, reset: false)
        let interrupted = user("the question the crash interrupted")
        base._testSeedHistory([interrupted])
        base._testWriteActiveTurnMarker(for: interrupted)
        let marker = smFileBytes(base.activeTurnMarkerFileURL)
        let resumed = await smRestart(provider: false, api: api)
        await smTelegramText(resumed, 6402, "a text after the crash")
        check("SM32 setup start and exchange: the marker is kept byte for byte, no turn resumes",
              marker != nil && smFileBytes(resumed.activeTurnMarkerFileURL) == marker
              && server.completeRequests.isEmpty && !resumed._testIsActive)
        try configureProvider()
        server.clear()
        server.script([Self.chatText("the resumed answer")])
        let switched = await resumed.enterFullMode()
        _ = await resumed._testAwaitIdle(timeout: 20)
        check("SM33 the switch resumes the interrupted turn (its answer follows), and the marker is consumed",
              switched && resumed._testMessages.last?.content == "the resumed answer"
              && server.completeRequests.count == 1
              && !FileManager.default.fileExists(atPath: resumed.activeTurnMarkerFileURL.path))
        resumed.stopPolling()
    }

    // MARK: a wake that has not run (§1.2)

    func smWakeSection() async throws {
        await smReset()
        smRemoveProvider()
        let api = TGFakeBotAPI()
        let record = Self.record(body: "[BACKGROUND BASH COMPLETE]\n\nhandle: bash_9\nsetup-mode wake fixture")
        _ = try DetachedJobStore.mutate("setup-mode-fixture") { $0.append(record) }
        var keptBoth = true
        for _ in 0..<2 {
            let manager = await smRestart(provider: false, api: api)
            let owed = records().first { $0.jobId == record.jobId }?.completion == .owed
            keptBoth = keptBoth && manager.runMode == .setup && owed
                && !manager._testMessages.contains { $0.id == record.completionMessageId }
                && manager._testRecoveredWakeTrigger == nil && server.completeRequests.isEmpty
            manager.stopPolling()
        }
        check("SM34 two setup-mode restarts: the record stays owed, its notice is not in history, nothing wakes", keptBoth)
        let manager = await smRestart(provider: false, api: api)
        try configureProvider()
        server.clear()
        server.script([Self.chatText("the job finished, here is the result")])
        let entered = await manager.enterFullMode()
        _ = await manager._testAwaitIdle(timeout: 20)
        check("SM35 the switch delivers the notice and EXECUTES the wake (a turn reaches the provider)",
              entered && manager._testMessages.contains { $0.id == record.completionMessageId }
              && server.completeRequests.count == 1
              && records().first { $0.jobId == record.jobId }?.completion != .owed,
              "requests \(server.completeRequests.count)")
        manager.stopPolling()
    }

    /// Codex R1-2: readiness that passes in init (whose job pass takes an
    /// owed wake into memory) and fails by configure(). No full → setup
    /// transition: the start stays full, the wake runs (the backstop then
    /// refuses its request, the disclosed hand-edit outcome), so no
    /// obligation is left only in memory for a later restart to lose.
    func smInitReadyRaceSection() async throws {
        await smReset()
        let api = TGFakeBotAPI()
        let record = Self.record(body: "[BACKGROUND BASH COMPLETE]\n\nhandle: bash_10\nreadiness race wake fixture")
        _ = try DetachedJobStore.mutate("setup-mode-race") { $0.append(record) }
        let manager = await smManager(provider: true, api: api, reset: false)
        let tookWake = manager._testRecoveredWakeTrigger != nil
        smRemoveProvider()
        server.clear()
        await manager.startPolling()
        _ = await waitUntil(timeout: 10) { manager._testRecoveredWakeTrigger == nil }
        // (Codex R2 note) a direct witness that the wake ran as a turn: its
        // typed not-ready failure, and the turn finished.
        let ran = await waitUntil(timeout: 10) { manager._testMessages.contains { $0.role == .assistant && $0.content == SetupModeText.turnFailure } }
        let idle = await manager._testAwaitIdle(timeout: 20)
        check("SM39 readiness passes in init and fails by configure(): the start stays full, the taken wake runs as a turn (typed not-ready failure), no request leaves",
              tookWake && manager.runMode == .full && manager._testRecoveredWakeTrigger == nil && ran && idle
              && manager._testMessages.contains { $0.id == record.completionMessageId } && server.completeRequests.isEmpty,
              "tookWake \(tookWake) mode \(manager.runMode.rawValue) pending \(manager._testRecoveredWakeTrigger != nil) ran \(ran) idle \(idle) requests \(server.completeRequests.count)")
        manager.stopPolling()
        smRemoveProvider()
    }

    // MARK: poll-loop producers paused (§1.2)

    func smProducersSection() async throws {
        let manager = await smManager(provider: false)
        await manager.startPolling()
        manager._testQueueAmbient(Message(role: .user, content: "[AMBIENT] something happened", kind: .emailArrived))
        try? await Task.sleep(nanoseconds: 2_600_000_000)
        check("SM36 setup mode: the poll loop starts no ambient turn (its queue kept)",
              server.completeRequests.isEmpty && manager.pendingAmbientTriggers.count == 1
              && FileManager.default.fileExists(atPath: manager._testPendingAmbientURL.path))
        try configureProvider()
        server.script([Self.chatText("handled the ambient event")])
        let entered = await manager.enterFullMode()
        _ = await waitUntil(timeout: 10) { !server.completeRequests.isEmpty }
        _ = await manager._testAwaitIdle(timeout: 20)
        check("SM37 full mode: the poll loop drains it", entered && manager.pendingAmbientTriggers.isEmpty && !server.completeRequests.isEmpty)
        manager.stopPolling()
    }
}
