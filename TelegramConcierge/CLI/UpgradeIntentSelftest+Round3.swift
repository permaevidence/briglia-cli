import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension UpgradeIntentSelftest {
    @MainActor func terminalShutdown(_ point: String, killing: Bool) async throws {
        let after = point.hasSuffix("after")
        let root = StoragePaths.dataRoot.appendingPathComponent("terminal")
        if !killing {
            let exe = root.appendingPathComponent("install/briglia")
            guard UpgradeBarrier.releaseIdentity(of: exe)?.sequence == (after ? 999 : 138),
                  UpgradeJournal.probeInstalled(exe, barrierId: "") else { throw ExitCode(1) }
            return
        }
        let m = ConversationManager()
        let fx = try Fixture(m, clock: Clock(), root: root)
        defer { fx.finish() }
        let session = TerminalSession(sweepLeftoversAtEntry: false)
        let gate = LifeGate(), released = DispatchSemaphore(value: 0)
        UpgradeService.checkOverrideForTesting = {
            .available(.init(version: "9.9.21", sequence: 999, url: "https://invalid.example/test", sha256: "00", size: 1))
        }
        UpgradeService.standalonePairForTesting = (fx.staged, fx.executable)
        UpgradeService.swapHookForTesting = { event, _ in
            guard event == (after ? "aside" : "locked") else { return }
            Task { await gate.wait(); released.signal() }
            _ = released.wait(timeout: .now() + 8)
        }
        let joined = TransportFlag()
        UpgradeService.restartInterceptForTesting = {
            guard after, joined.isOn, m.upgradeCancelFlag.value,
                  fx.installed == UpgradeBarrier.identity(binary: fx.staged.binary, bundle: fx.staged.bundle) else { Foundation.exit(1) }
            UpgradeJournal.killPoint(point)
        }
        await session.inputForTesting("/upgrade", on: m)
        guard await transportEventually(4, { gate.hasEntered }) else { throw ExitCode(1) }
        let closing = Task { @MainActor in
            if point.hasPrefix("quit") { await session.inputForTesting("/quit", on: m) }
            else { await session.finishTerminalUpdates() }
            joined.turnOff()
        }
        guard await transportEventually(2, { m.upgradeCancelFlag.value }), joined.isOn else { throw ExitCode(1) }
        gate.release()
        await closing.value
        guard !after, fx.installed == fx.old, !m.ordinaryUpgradeRunning else { throw ExitCode(1) }
        UpgradeJournal.killPoint(point)
    }

    private static let token = "123:fixture"

    private static func telegramBatch() throws -> Data {
        let paste = "http://localhost:1455/auth/callback?code=private-paste"
        let sender: [String: Any] = ["id": 456, "first_name": "A", "is_bot": false]
        let stranger: [String: Any] = ["id": 999, "first_name": "unpaired", "is_bot": false]
        func message(_ id: Int, _ fields: [String: Any]) -> [String: Any] {
            var msg: [String: Any] = ["message_id": id, "date": 123, "from": sender,
                                      "chat": ["id": 456, "type": "private"]]
            msg.merge(fields) { _, value in value }
            return ["update_id": id, "message": msg]
        }
        let updates: [[String: Any]] = [
            message(1, ["text": "/commands"]), message(2, ["text": "/stop"]), message(3, ["text": "/help"]),
            message(4, ["text": "unpaired", "from": stranger]),
            message(5, ["text": "group-private", "chat": ["id": 456, "type": "group"]]),
            message(6, ["text": paste]), message(7, ["caption": paste]),
            message(8, ["audio": ["bad": true]]), message(9, ["sticker": ["id": "irrelevant"]]),
            ["update_id": 10, "callback_query": ["id": "unpaired", "from": stranger, "data": "secret-tap",
                                                 "message": message(10, [:])["message"]!]],
        ]
        return try JSONSerialization.data(withJSONObject: ["ok": true, "result": updates])
    }

    private actor Wire {
        let batch: Data
        let failing: Bool
        let ambiguous: Bool
        var offsets: [Int] = []
        var notices: [Data] = []
        init(_ batch: Data, failing: Bool, ambiguous: Bool) {
            self.batch = batch
            self.failing = failing
            self.ambiguous = ambiguous
        }

        func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            let url = request.url!
            var bytes = Data(#"{"ok":true,"result":true}"#.utf8)
            if url.lastPathComponent == "getUpdates" {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                guard let raw = query?.first(where: { $0.name == "offset" })?.value, let offset = Int(raw) else { throw ExitCode(1) }
                offsets.append(offset)
                let file = StoragePaths.dataRoot.appendingPathComponent("telegram_offset.json")
                if failing && offsets.count == 1 { try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false) }
                if failing && offsets.count == 2 { try FileManager.default.removeItem(at: file) }
                bytes = offset == 1 ? batch : Data(#"{"ok":true,"result":[]}"#.utf8)
            } else if url.lastPathComponent == "sendMessage" {
                notices.append(request.httpBody ?? Data())
                if ambiguous && notices.count == 2 { bytes = Data("ambiguous".utf8) }
                else { bytes = Data(#"{"ok":true,"result":{"message_id":42,"date":123,"chat":{"id":456,"type":"private"}}}"#.utf8) }
            }
            return (bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @MainActor func telegramChecks(_ point: String, killing: Bool) async throws {
        let wire = try Wire(Self.telegramBatch(), failing: killing, ambiguous: point == "delivery")
        TelegramBotService.transportOverrideForTesting = { try await wire.answer($0) }
        try UpdateNoticeStore.setEnabled(false, paths: .live, now: Date())
        Prefs.store.set(false, forKey: "should_resume_polling_on_launch")
        try KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: Self.token, KeychainHelper.telegramChatIdKey: "456"])
        let m = ConversationManager()
        await m.telegramService.configure(token: Self.token)
        let file = StoragePaths.dataRoot.appendingPathComponent("telegram_offset.json")
        if point == "delivery" { try await delivery(m, wire: wire, killing: killing); return }
        if point == "wipe-backlog" {
            if killing {
                let batch = try JSONDecoder().decode(TelegramResponse<[TelegramUpdate]>.self, from: Self.telegramBatch())
                let raw = Data(#"{"update_id":11,"message":{"message_id":11,"date":123,"text":"wipe-me","chat":{"id":456,"type":"private"}}}"#.utf8)
                let text = try JSONDecoder().decode(TelegramUpdate.self, from: raw)
                try await m.telegramService.retainPaused([batch.result![0], text], through: 11)
                let failures = await m.deleteAllMemory()
                guard !failures.contains(where: { $0.contains("ABORTED") }) else { throw ExitCode(1) }
            }
            guard await m.telegramService.retainedHead() == nil,
                  await m.telegramService.confirmedCursor().lastUpdateId == 11,
                  !String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("wipe-me") else { throw ExitCode(1) }
            UpgradeJournal.killPoint(point)
            return
        }
        if killing {
            m.pauseAdmission()
            m.upgradeStarting = true
            await m.startPolling()
            guard await transportEventually(11, { await wire.offsets.count >= 3 }),
                  await wire.offsets.prefix(3) == [1, 1, 11], m.upgradeCancelFlag.value else { throw ExitCode(1) }
            let bytes = try Data(contentsOf: file)
            let raw = String(decoding: bytes, as: UTF8.self)
            guard !["private-paste", "unpaired", "group-private", "secret-tap"].contains(where: { raw.contains($0) }) else { throw ExitCode(1) }
            UpgradeJournal.killPoint(point)
        }
        let saved = try Data(contentsOf: file)
        let damaged = Data("{broken".utf8)
        try damaged.write(to: file)
        let service = TelegramBotService()
        await service.configure(token: Self.token)
        guard (try? await service.getUpdates()) == nil,
              (try? TelegramBotService.writeOffsetState(forToken: "123:rotated", lastUpdateId: 10, lastUpdateAt: Date())) == nil
        else { throw ExitCode(1) }
        await service.persistOffsetNow()
        guard try Data(contentsOf: file) == damaged, await wire.offsets.isEmpty else { throw ExitCode(1) }
        try saved.write(to: file)
        guard await service.retainedHead()?.updateId == 1 else { throw ExitCode(1) }
        var replayed: [Int] = []
        m.replayForTesting = { update in
            replayed.append(update.updateId)
            if update.updateId == 8 && update.message?.audioState != .presentUndecodable { replayed.append(-1) }
            if update.updateId == 9 && update.message?.unreadableKinds != ["sticker"] { replayed.append(-1) }
        }
        await m.startPolling()
        guard await transportEventually(10, { !(await wire.offsets.isEmpty) }),
              replayed == [1, 3, 8, 9], await wire.offsets.first == 11,
              await m.telegramService.retainedHead() == nil else { throw ExitCode(1) }
        m.stopPolling()
    }

    @MainActor private func delivery(_ m: ConversationManager, wire: Wire, killing: Bool) async throws {
        let now = Self.instant
        let store = UpgradeIntentStore.live
        let snapshot = try store.startup(now: now)
        let address = UpgradeAuthority.telegram(bot: 123, chat: 456)
        if killing {
            let target = UpgradeObservation.verified(Self.manifest(), now: now, floor: nil).selection
            try store.transaction(now: now) { files, _ in
                for index in 0..<3 {
                    let recipient: UpgradeAuthority = index == 2 ? .telegram(bot: 123, chat: 999) : address
                    var record = UpgradeIntent(id: snapshot.epoch.issue(now: now), generation: snapshot.epoch.generation,
                                               now: now, selection: target, authority: recipient)
                    record.finish(index == 0 ? .done : .failed, code: index == 0 ? "done" : "unwritable", now: now)
                    if index == 1 { record.deliveries = [.init(destination: address, event: "final", state: .attempted)] }
                    try files.save(record)
                }
            }
            UpgradeJournal.killPoint("delivery")
        }
        let owner = try InstanceLease.acquire(label: "delivery").get()
        defer { owner.release() }
        m.upgradeClock = { now }
        m.activateUpgradeWorker(owner)
        await m.upgradeDelivery?.value
        m.resumeUpgradeIntent()
        await m.upgradeDelivery?.value
        let records = try store.startup(now: now).records
        let sent = records.first { $0.outcome == "done" }?.deliveries ?? []
        let skipped = records.filter { $0.outcome != "done" }.compactMap { $0.deliveries?.first }
        let bodies = await wire.notices
        guard sent.map(\.event) == ["restart", "final"], sent.map(\.state) == [.delivered, .uncertain],
              skipped.contains(where: { $0.destination == address && $0.state == .uncertain }),
              skipped.contains(where: { $0.destination != address && $0.state == .undelivered }),
              bodies.count == 2, bodies.allSatisfy({ String(decoding: $0, as: UTF8.self).contains("456") }) else { throw ExitCode(1) }
    }
}
