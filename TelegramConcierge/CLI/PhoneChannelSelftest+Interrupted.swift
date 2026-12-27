import ArgumentParser
import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PhoneChannelSelftest {
    static let interruptedGroup = "manager-interrupted"

    /// Every row gets a private home and preferences. Only its processes
    /// share them. No child is allowed to return normally at a kill point.
    static func interruptedStarts(only: String?) throws {
        defer { TestPrefsDomains.finalSweep() }
        var count = 0
        func row(_ id: String, _ kind: String, _ point: String, full: Bool = false,
                 extra: Bool = false, again: String? = nil, live: Bool = false) throws {
            if let only, only != id { return }
            let root = URL(fileURLWithPath: "/tmp/" + rootPrefix + String(UUID().uuidString.prefix(8)))
            let home = root.appendingPathComponent("home")
            let domain = linkName + "-" + UUID().uuidString.prefix(8).lowercased()
            let env = ["XDG_CONFIG_HOME": home.appendingPathComponent("config").path,
                       "XDG_DATA_HOME": home.appendingPathComponent("data").path,
                       Prefs.testSuitePrefixKey: domain + "-",
                       "BRIGLIA_TEST_CHAT_KIND": kind, "BRIGLIA_TEST_CHAT_POINT": point,
                       "BRIGLIA_TEST_CHAT_FULL": full ? "1" : "0",
                       "BRIGLIA_TEST_CHAT_EXTRA": extra ? "1" : "0"]
            defer {
                TestPrefsDomains.purge(domain)
                if extra, let suite = Prefs.suiteName(profile: "b", environment: env, processName: domain) {
                    TestPrefsDomains.purge(suite)
                }
                try? FileManager.default.removeItem(at: root)
            }
            func child(_ phase: String, killAt: String? = nil) throws {
                var values = env
                values["BRIGLIA_TEST_CHAT_PHASE"] = phase
                values["BRIGLIA_TEST_CHAT_KILL"] = killAt
                let child = try runChild(only: [interruptedGroup], stopAfter: nil, phone: false,
                                         root: root, domain: domain, adding: values)
                let ok = killAt == nil ? !child.signalled && child.status == 0 : child.signalled && child.status == SIGKILL
                if !ok {
                    print("✖ \(id) \(kind) \(point) full=\(full) extra=\(extra) \(phase) status=\(child.status)")
                    throw ExitCode(1)
                }
            }
            if live {
                try child("live")
            } else {
                try child("seed", killAt: point)
                if id == "IX8" { try child("blocked") }
                if let again { try child("retry", killAt: again) }
                try child("restart")
            }
            count += 1
            print("✔ \(id) \(kind) \(point) full=\(full) extra=\(extra)")
        }

        let steps = ["before-number", "after-number", "before-commit", "committed", "backlog",
                     "room-archive", "room", "jobs", "buffers", "board", "conversation", "images", "queue",
                     "subscription", "snapshots", "archive-index", "reminders", "context", "documents",
                     "cache", "ledger", "todos", "sessions", "name", "email", "logs", "state", "stop",
                     "archive", "spool", "before-settle"]
        for extra in [false, true] {
            for full in [false, true] {
                for step in steps {
                    try row("IX1", "wipe", step, full: full, extra: extra)
                }
                try row("IX2", "wipe", "committed", full: full, extra: extra, again: "queue")
            }
        }
        let files = MindExportService.restoredFileNames + MindExportService.restoredFolderNames + ["config"]
        for kind in ["plain", "room"] {
            for step in ["before-number", "after-number", "removed-conversation", "removed-archive"] {
                try row("IX3", kind, step)
            }
            for name in files {
                for side in ["before-", "after-"] {
                    try row("IX3", kind, side + name)
                }
            }
            try row("IX3", kind, "import-queue", full: true)
            try row("IX4", kind, "failed", live: true)
        }
        for step in ["before-undo-chat", "after-undo-chat", "after-undo-archive",
                     "before-room-restore", "after-room-restore", "before-undo-commit", "after-undo-commit"] {
            try row("IX3", "room", step)
        }
        try row("IX5", "unknown", "before-conversation.json")
        try row("IX6", "plain", "after-conversation.json", again: "import-queue")
        for point in ["not-known", "damaged", "idle", "blocked"] {
            try row("IX7", "wipe", point, live: true)
        }
        try row("IX8", "wipe", "committed", full: true)
        guard count > 0 else { throw ExitCode(1) }
        print("All \(count) interrupted replacement checks passed")
    }

    @MainActor func interruptedChild() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["HOME"], path.contains(Self.rootPrefix),
              ProcessInfo.processInfo.processName.hasPrefix(Self.linkName),
              let phase = env["BRIGLIA_TEST_CHAT_PHASE"], let kind = env["BRIGLIA_TEST_CHAT_KIND"],
              let point = env["BRIGLIA_TEST_CHAT_POINT"] else { throw ExitCode(2) }
        let home = URL(fileURLWithPath: path)
        let extra = env["BRIGLIA_TEST_CHAT_EXTRA"] == "1"
        let full = env["BRIGLIA_TEST_CHAT_FULL"] == "1"
        if extra { AssistantProfile.select("b") }
        try SelftestFolders.use(home)
        guard StoragePaths.dataRoot.path == AssistantProfile.selectedDataRoot().path else { throw ExitCode(2) }
        try StoragePaths.ensureRootsChecked()
        FileDescriptionsStore._testStoreURL = home.appendingPathComponent("descriptions.json")
        if extra || kind == "room" {
            let paths = AssistantRegistry.Paths.live
            if phase == "seed" || phase == "live" {
                try PrivateStorage.ensureDirectory(paths.root)
                let records = [AssistantRoomSelftest.Fixture.member("default", "Aster", 1),
                               AssistantRoomSelftest.Fixture.member("b", "Birch", 2)]
                try AssistantRegistry.write(.init(version: 1, records: records), paths)
            }
            if phase == "seed" || phase == "live" || full {
                // With several assistants the settings count as unreadable
                // while a file is missing. A real one always has it. Every
                // process has its own server, and a saved key doesn't go
                // with another address, so they also start afresh each time.
                try PrivateStorage.ensureDirectory(ProviderAccounts.mainRoot)
                var stores = [(ProviderAccounts.mainRoot, [ProviderAccounts.backendMigrated: "1"])]
                if extra { stores.append((StoragePaths.configRoot, [:])) }
                for (root, store) in stores {
                    try PrivateStorage.writeAtomically(JSONEncoder().encode(store), to: root.appendingPathComponent("secrets.json"))
                }
            }
            guard let record = try AssistantRegistry.read(paths)?.record(AssistantProfile.selectedName) else {
                throw ExitCode(2)
            }
            let lease = try MemberLease.create(in: home.appendingPathComponent(record.generation),
                                               role: "assistant", sessionKind: "chat", profile: record.name)
            MemberEntry.setTestMember(lease)
        }
        defer { MemberEntry.current?.release() }
        let h = MidturnHarness(only: nil)
        h.server = try CaptureServer()
        defer { h.server.stop() }
        if full { try h.configureProvider() }
        let manager = ConversationManager(deferStartup: true)
        manager.shouldResumePollingOnLaunch = false
        let killAt = env["BRIGLIA_TEST_CHAT_KILL"]
        let checkpoint: @Sendable (String) -> Void = { step in
            if step == killAt {
                kill(getpid(), SIGKILL)
                while true { sleep(10) }
            }
        }
        try await ChatEpochs.$checkpoint.withValue(checkpoint) {
            if phase == "seed" || phase == "live" {
                try await h.seedReplacement(manager, kind: kind, point: point, home: home)
            } else if phase == "blocked" {
                ConversationManager.historyWriteFaultForTesting = { throw CocoaError(.fileWriteUnknown) }
                try MindRoomReplacement.recover()
                await manager.startAfterRoomRecovery()
                await manager.startPolling()
                let epochs = try ChatEpochs.read()
                let old = try JSONDecoder().decode([Message].self, from: Data(contentsOf: manager.conversationFileURL))
                h.check("a failed clear keeps old disk data out of history and recovery until retry",
                        epochs.unsettled && old.first?.content == "old trigger" && manager.messages.isEmpty
                            && manager.pendingMidTurnMessages.isEmpty && !manager.startupRecoveryDone
                            && manager.replacingChatHistory && h.server.completeRequests.isEmpty)
            } else {
                try await h.verifyReplacement(manager, kind: kind, point: point, full: full)
            }
        }
        guard h.failures == 0, killAt == nil else { throw ExitCode(1) }
    }
}

extension MidturnHarness {
    private func seedReplacementFiles(_ manager: ConversationManager) throws {
        let archive = AppChatHistorySelftest()
        let part = try archive.chunk([user("old page")], in: archive.folder)
        try archive.publish([part], in: archive.folder)
        // Orphaned parts survive a clear that only walks the index.
        try PrivateStorage.writeAtomically(Data("old orphan".utf8), to: archive.folder.appendingPathComponent("orphan"))
        let turn = user("old trigger")
        manager.messages = [turn]
        guard manager.saveConversation() else { throw ExitCode(2) }
        manager._testWriteActiveTurnMarker(for: turn)
        let held = user("held by stop")
        manager.pendingMidTurnMessages = [held, user("acknowledged")]
        guard manager.persistPendingMidTurnQueue(), case .readable = manager.readActiveTurnMarkerState() else {
            throw ExitCode(2)
        }
        try StopMarkerStore.append(StopEntry(stopId: UUID(), at: Date(), stoppedTurnTriggerId: UUID(),
                                            heldQueueMessageIds: [held.id], heldNoteMessageId: UUID(),
                                            affectedJobIds: [], affectedWatchMatchIds: []))
        try PrivateStorage.writeAtomically(Data("5\n".utf8), to: ReplacementEpoch.url)
        try ChatEpochs(first: 2, last: 5).save()
    }

    func seedReplacement(_ manager: ConversationManager, kind: String, point: String, home: URL) async throws {
        let backup = home.appendingPathComponent("import.mind")
        if kind != "wipe" {
            manager.messages = [user("new history")]
            guard manager.saveConversation() else { throw ExitCode(2) }
            try await MindExportService.shared.exportMind(to: backup)
            if kind == "room" {
                // A local room history makes even a pre-room backup use undo.
                guard let room = try MindRoomMemory.local() else { throw ExitCode(2) }
                try room.restore(MindRoomMemory.empty(for: room))
            }
        }
        try seedReplacementFiles(manager)
        if ["idle", "damaged", "blocked"].contains(point) {
            try await checkNumberRepair(manager, point: point)
            return
        }
        await manager.startAfterRoomRecovery()
        if kind == "wipe" {
            TelegramBotService.failBacklogClearForTesting = point == "not-known"
            let result = await manager.deleteAllMemory()
            TelegramBotService.failBacklogClearForTesting = false
            guard point == "not-known" else { throw ExitCode(2) }
            let now = try ChatEpochs.read()
            UpgradeIntentStore.live.reconcileBeforePhoneRecovery()
            let later = try ChatEpochs.read()
            check("uncertain phone or backlog result keeps the conversation immediately and after reconciliation",
                  result.first?.contains("Nothing else was deleted") == true && !now.unsettled && now.first == 2
                    && now.last == 6 && later.first == 2 && !later.unsettled && manager.messages.first?.content == "old trigger"
                    && manager.pendingMidTurnMessages.count == 2)
        } else {
            MindExportService.failAfterFoldersForTesting = point == "failed"
            let result = await manager.performMindImport(from: backup)
            guard point == "failed", case .failedApply = result else {
                print("unexpected import result \(result)")
                throw ExitCode(2)
            }
            let kept = kind == "room"
            let epochs = try ChatEpochs.read()
            check("failed apply uses the result of rollback in memory and on disk",
                  !epochs.unsettled && epochs.first == (kept ? 2 : 6) && epochs.last == 6
                    && manager.messages.first?.content == (kept ? "old trigger" : "new history")
                    && manager.pendingMidTurnMessages.count == (kept ? 2 : 0)
                    && FileManager.default.fileExists(atPath: manager.pendingMidTurnFileURL.path) == kept)
        }
    }

    private func checkNumberRepair(_ manager: ConversationManager, point: String) async throws {
        let file = ChatEpochs.url
        if point == "blocked" {
            try FileManager.default.removeItem(at: file)
            try PrivateStorage.ensureDirectory(file)
        } else if point == "damaged" {
            try PrivateStorage.writeAtomically(Data("{".utf8), to: file)
        }
        func listing() throws -> [String: HostDir.FileIdentity] {
            var result: [String: HostDir.FileIdentity] = [:]
            for name in try AssistantRoom.Disk.names(StoragePaths.dataRoot) {
                var info = stat()
                guard lstat(StoragePaths.dataRoot.appendingPathComponent(name).path, &info) == 0 else { throw ExitCode(2) }
                result[name] = HostDir.FileIdentity(info)
            }
            return result
        }
        let before = try listing()
        let reads = LockedCounter()
        let observe: @Sendable (String) -> Void = { if $0 == "read-epochs" { reads.increment() } }
        await ChatEpochs.$checkpoint.withValue(observe) { await manager.settleInterruptedReplacement() }
        if point == "blocked" {
            check("failed repair hides history and preserves the queue",
                  manager.replacingChatHistory && (try? ChatEpochs.read()) == nil && manager.pendingMidTurnMessages.count == 2)
            return
        }
        let epochs = try ChatEpochs.read()
        let after = try listing()
        check("damage resets both numbers and an idle start leaves the entire directory unchanged",
              !epochs.unsettled && epochs.first == (point == "idle" ? 2 : 5) && epochs.last == 5
                && (point != "idle" || (before == after && reads.value == 1)) && manager.pendingMidTurnMessages.count == 2)
    }

    func verifyReplacement(_ manager: ConversationManager, kind: String, point: String, full: Bool) async throws {
        if kind == "unknown" {
            // Neither identity can be established. The bytes happen to
            // match the old conversation, but custody cannot be proved.
            guard var saved = try ChatEpochs.stored() else { throw ExitCode(2) }
            saved.pending = .importing(nil)
            try saved.save()
        } else if var saved = try? ChatEpochs.stored(), case .importing(let original?) = saved.pending {
            // After a power cut macOS can give the same disk another number.
            func moved(_ file: HostDir.FileIdentity?) -> HostDir.FileIdentity? {
                file.map { .init(device: $0.device + 1, inode: $0.inode) }
            }
            saved.pending = .importing(.init(conversation: moved(original.conversation), archive: moved(original.archive),
                                             archiveModified: original.archiveModified))
            try saved.save()
        }
        let kept: Bool
        switch kind {
        case "wipe": kept = ["before-number", "after-number", "before-commit"].contains(point)
        case "room": kept = !["after-undo-commit", "import-queue"].contains(point)
        case "plain": kept = ["before-number", "after-number", "before-conversation.json"].contains(point)
        default: kept = false
        }
        var seen: [String] = []
        let history = manager.$messages.sink { seen += $0.map(\.content) }
        let queue = manager.$pendingMidTurnMessages.sink { seen += $0.map(\.content) }
        defer { history.cancel(); queue.cancel() }
        try MindRoomReplacement.recover()
        await manager.startAfterRoomRecovery()
        let epochs = try ChatEpochs.read()
        let last = point == "before-number" ? 5 : 6
        check("settled range", !epochs.unsettled && epochs.last == last && epochs.first == (kept ? 2 : last))
        let fm = FileManager.default
        if kind == "wipe" {
            check("the stop pass and interrupted turn have exactly their original work on an abort",
                  (StopMarkerStore.load() != .none) == kept && fm.fileExists(atPath: manager.activeTurnMarkerFileURL.path) == kept)
            if AssistantProfile.isExtra {
                check("extra leaves default update records alone",
                      !fm.fileExists(atPath: MachinePaths.defaultDataRoot().appendingPathComponent("upgrade/generation").path))
            }
        }
        server.script([Self.chatText("loopback reply")])
        await manager._testPrepareScriptedProvider(apiKey: apiKey)
        await manager.startPolling()
        defer { manager.stopPolling() }
        let idle = await manager._testAwaitIdle(timeout: 20)
        check("started in the requested mode", manager.startupRecoveryDone && manager.runMode == (full ? .full : .setup) && idle)
        let archive = AppChatHistorySelftest().folder
        let view = AppChatHistory(target: nil, epochs: epochs, messages: manager.messages,
                                  waiting: manager.pendingMidTurnMessages, archive: archive)
        let page = try view.page(ref: "restart", cursor: nil, limit: 60)
        let texts = (page["messages"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        let waiting = fm.fileExists(atPath: manager.pendingMidTurnFileURL.path)
        if kept {
            check("old history, archive and both waiting messages survive", ["old trigger", "old page", "acknowledged", "held by stop"].allSatisfy { texts.contains($0) }, "\(texts)")
            check("only full mode runs the accepted question",
                  full ? requestBodies().contains { $0.contains("acknowledged") } : waiting && server.completeRequests.isEmpty)
        } else {
            check("no waiting message was ever loaded or run", !waiting && !seen.contains("acknowledged")
                    && !seen.contains("held by stop") && server.completeRequests.isEmpty && manager.pendingMidTurnMessages.isEmpty)
            if kind != "unknown" {
                let empty = kind == "wipe" || point == "removed-conversation"
                // A plain import stopped before it reached the archive. What
                // is there may be the last copy, so nobody removes it.
                let unreached = ["removed-conversation", "before-archive"].contains(point)
                    || MindExportService.restoredFileNames.contains { point == "after-" + $0 || ($0 != "conversation.json" && point == "before-" + $0) }
                let old = kind == "plain" && unreached
                check("the replacement has no old conversation or work, and an archive it never reached is still there", !seen.contains("old trigger")
                        && fm.fileExists(atPath: archive.appendingPathComponent("orphan").path) == old
                        && texts == (old ? ["old page"] : []) + (empty ? [] : ["new history"]), "\(texts)")
            }
        }
    }
}
