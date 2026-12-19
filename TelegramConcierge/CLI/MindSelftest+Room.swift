import Foundation

extension MindSelftest {
    typealias RoomCheck = (String, Bool, String) -> Void
    typealias RoomFixture = AssistantRoomSelftest.Fixture

    func roomRemovalChecks(tempRoot: URL, check: RoomCheck) throws {
        let f = try RoomFixture(tempRoot.appendingPathComponent("room-removal"))
        let a = try f.open(0)
        let lease = try f.lease(1)
        let b = try f.open(1, using: lease)
        let old = try b.send(to: ["Aster"], text: "keep me", wake: false, key: "keep")
        let drop = try a.send(to: ["Birch"], text: "cancel me", wake: true, key: "drop")
        var hooks = ProfileLifecycle.Hooks()
        hooks.paths = f.paths
        hooks.leaseDirectory = { _, _ in lease.directory }
        hooks.configRoot = { _ in f.root.appendingPathComponent("config-b") }
        hooks.dataRoot = { _ in b.dataRoot }
        hooks.barrierActive = { false }
        hooks.disableUnit = { _ in }
        hooks.removePreferences = { _ in }
        hooks.homeFolder = { _ in nil }
        hooks.shareLock = { nil }
        let generation = b.owner.generation
        let refused = try? ProfileLifecycle.remove(name: "b", confirmedGeneration: generation, hooks: hooks)
        check("room provisional removal keeps queued mail",
              try refused == nil && b.pending().messages.map(\.id) == [drop.id] && a.drops().isEmpty, "")
        lease.release()
        try ProfileLifecycle.remove(name: "b", confirmedGeneration: generation, hooks: hooks)
        check("room deletion reconciles before another room read",
              try !AssistantRoom.Disk.exists(a.disk.mail(b.owner), directory: true)
                && a.disk.drops(a.owner, limit: 3).map(\.id) == [drop.id], "")
        f.doc.records[1] = RoomFixture.member("b", "Birch", 22)
        try f.publish()
        let next = try f.open(1)
        check("reused name gets no mailbox or private history",
              try next.owner != b.owner && next.pending().messages.isEmpty && next.history().isEmpty, "")
        check("authored messages retain old identity after removal",
              try a.read().messages.first?.from.id == b.owner && a.pending().messages.first?.id == old.id
                && a.drops().first?.reason == .deleted, "")
        let warning = ConversationManager.deleteUserDataWarningText(token: "CONFIRM")
        let before = warning.components(separatedBy: "/deleteuserdata CONFIRM").first ?? ""
        check("room wipe disclosure precedes confirmation",
              before.contains("blanked") && before.contains("cancelled") && before.contains("already delivered"), "")
    }

    @MainActor
    func roomMemoryChecks(tempRoot: URL, check: RoomCheck) async throws {
        let paths = AssistantRegistry.Paths.live
        let root = StoragePaths.dataRoot
        guard paths.root.deletingLastPathComponent().standardizedFileURL.path == tempRoot.standardizedFileURL.path,
              root.deletingLastPathComponent().standardizedFileURL.path == tempRoot.standardizedFileURL.path,
              AssistantRegistry.presence(paths) == .absent else { throw MindRoomMemory.Problem.unavailable }
        let service = MindExportService.shared
        let manager = ConversationManager()
        let old = tempRoot.appendingPathComponent("before-room.mind")
        try await service.exportMind(to: old)
        check("solo export leaves room absent", try !AssistantRoom.Disk.exists(
            AssistantRoom.Disk(registry: paths).root, directory: true), "")

        let f = try RoomFixture(tempRoot.appendingPathComponent("room-members"))
        try PrivateStorage.ensureDirectory(paths.root)
        try AssistantRegistry.write(f.doc, paths)
        func open(_ n: Int) throws -> AssistantRoom {
            let record = f.doc.records[n]
            let data = n == 0 ? root : f.root.appendingPathComponent(record.name)
            return try AssistantRoom(record: record, registry: paths, dataRoot: data, lease: f.lease(n)) { _ in .offline }
        }
        let a = try open(0), b = try open(1), c = try open(2)
        for i in 1...3 {
            _ = try a.send(to: ["Birch", "Cedar"], text: String(repeating: "a", count: 15_000),
                           wake: false, key: "old-\(i)")
        }
        try b.deliver(b.pending()) { _ in }
        _ = try b.send(to: ["Cedar"], text: "unrelated", wake: false, key: "peer")
        let received = try b.send(to: ["Aster"], text: "active colleague", wake: true, key: "receive")
        guard let batch = try a.takeDelivery(at: .idle) else { throw AssistantRoom.Failure.damaged }
        manager.messages = [batch.carrier, Message(role: .assistant, content: "ok")]
        check("room carrier saved", manager.saveConversation(), "")
        manager.roomInFlight = (UUID(), batch)
        let busy = await manager.upgradeBusyReason(initiating: false)
        check("a delivery excludes parking and replacement", busy != nil && !manager.beginMindRestore(), "")
        manager.roomInFlight = nil

        let fake = RoomHistorySelftest.Fake()
        let history = RoomHistory(testRoot: root) { try await fake.reply($0) }
        manager.roomHistory = history
        let session = try await history.session()
        let records = try a.history().filter { $0.from.id == a.owner }.map {
            RoomHistoryRecord(id: $0.historyID, at: $0.at, source: .sent, from: $0.from.displayName,
                              to: $0.to.map(\.displayName), text: $0.text)
        }
        let change = RoomHistoryChange(before: Set(records.map(\.id)), after: [], records: records)
        try await history.commitPrune(change, in: session)
        let frozen = try await history.prompt(enabled: true, in: session)
        _ = try await history.finishPending(in: session)
        let store = RoomHistoryStore(root: root)
        let scratch = store.folder.appendingPathComponent("transfer.tmp")
        try Data("never resume".utf8).write(to: scratch)
        let snapshot = try a.backup()
        let full = tempRoot.appendingPathComponent("room-full.mind")
        let lite = tempRoot.appendingPathComponent("room-lite.mind")
        for (file, scope) in [(full, MindExportService.ExportScope.full), (lite, .lite)] {
            try await service.exportMind(to: file, scope: scope)
            let staged = try await service.stageMind(from: file)
            let names = try AssistantRoom.Disk.names(staged.tempDir)
            let copy = RoomHistoryStore(root: staged.tempDir)
            let index = try copy.load()
            check("room \(scope) carries only participant memory",
                  staged.room.raw == snapshot && snapshot.messages.count == 4 && snapshot.messages.last?.id == received.id
                    && !names.contains("room") && !names.contains(a.historyRoot.lastPathComponent)
                    && !names.contains("delivery.json") && !names.contains("registry.json"), "")
            check("room \(scope) preserves staged and published summaries separately",
                  try index.chunks.first?.summary != nil && index.published.recent.first?.summary == nil
                    && !index.colleagues.isEmpty && !AssistantRoom.Disk.names(copy.folder).contains("transfer.tmp"), "")
            try verifyRoomRejections(at: staged.tempDir, owner: a, peer: b, check: check)
            await service.discardStagedMind(staged)
        }
        try a.finishDelivery(batch)
        try AssistantName.set("Ash", mode: .assistant, save: { _ in })
        let later = try a.send(to: ["Birch"], text: "after export", wake: false, key: "later")
        let waiting = try b.send(to: ["Ash"], text: "still waiting", wake: false, key: "new")
        check("rename and restart preserve generation and send-time names",
              try later.from.displayName == "Ash" && later.from.id == a.owner
                && AssistantRoom.local()?.owner == a.owner && a.history().first?.from.displayName == "Aster", "")
        try await history.commitPrune(.empty, in: session)
        let changed = try await history.prompt(enabled: true, in: session)
        let current = try a.backup()
        let shared = try a.read().messages
        await history.suspendForReplacement()
        try MindRoomReplacement.begin(a)
        try a.restore(snapshot)
        try MindRoomReplacement.recover()
        try MindRoomReplacement.recover()
        try await history.resumeAfterReplacement()
        let restarted = try await history.session()
        check("restart rolls back the private swap once without consuming mail",
              try a.backup() == current && AssistantRoom.Disk.exists(scratch)
                && a.pending().messages.map(\.id) == [waiting.id] && a.read().messages == shared, "")
        var other = f.doc
        other.records[0] = RoomFixture.member("default", "Aster", 99)
        let live = try AssistantRegistry.read(paths)
        try AssistantRegistry.write(other, paths)
        let rejected = await manager.performMindImport(from: full)
        if let live { try AssistantRegistry.write(live, paths) }
        guard case .rejectedArchive = rejected else { throw MindRoomMemory.Problem.invalid }
        let unchanged = try await history.session()
        check("foreign generation rejected before quiescing or changing memory",
              try unchanged == restarted && a.backup() == current && a.read().messages == shared, "")

        MindExportService.failAfterFoldersForTesting = true
        let failed = await manager.performMindImport(from: full)
        MindExportService.failAfterFoldersForTesting = false
        guard case .failedApply = failed else { throw MindRoomMemory.Problem.invalid }
        let rolled = try await history.session()
        let rolledView = try await history.prompt(enabled: true, in: rolled)
        check("rollback restores archive, transfer file and raw history under a fresh session",
              try rolled != restarted && rolledView == changed && changed != frozen
                && AssistantRoom.Disk.exists(scratch) && a.backup() == current, "")

        let outcome = await manager.performMindImport(from: lite)
        guard case .success = outcome else { throw MindRoomMemory.Problem.invalid }
        let restored = try await history.session()
        let view = try await history.prompt(enabled: true, in: restored)
        check("room restore leaves shared log and live mailbox alone, never replays the saved inbox",
              try restored != rolled && view == frozen && a.backup() == snapshot && a.read().messages == shared
                && a.takeDelivery(at: .idle) == nil && a.pending().messages.map(\.id) == [waiting.id]
                && manager.messages.first?.roomDelivery == batch && !AssistantRoom.Disk.exists(scratch), "")
        check("old session cannot overwrite a restored archive",
              (try? await history.commitPrune(change, in: rolled)) == nil, "")
        // Exercise an actual suspended model reply. The actor is reentrant
        // during the fake response, so no sleeps or racing tasks are needed.
        for i in 1...3 {
            _ = try a.send(to: ["Cedar"], text: String(repeating: "z", count: 15_000),
                           wake: false, key: "more-\(i)")
        }
        let extra = try a.history(after: waiting.seq).map {
            RoomHistoryRecord(id: $0.historyID, at: $0.at, source: .sent, from: $0.from.displayName,
                              to: $0.to.map(\.displayName), text: $0.text)
        }
        try await history.commitPrune(.init(before: Set(extra.map(\.id)), after: [], records: extra), in: restored)
        let beforeLegacy = try a.read().messages
        await fake.onNext {
            guard case .success = await manager.performMindImport(from: old) else { throw MindRoomMemory.Problem.invalid }
        }
        do {
            _ = try await history.finishPending(in: restored)
            throw MindRoomMemory.Problem.invalid
        } catch RoomHistoryError.staleSession {}
        check("pre-room backup clears only private history",
              try a.history().isEmpty && !AssistantRoom.Disk.exists(store.folder, directory: true)
                && a.pending().messages.map(\.id) == [waiting.id] && a.read().messages == beforeLegacy, "")

        guard case .success = await manager.performMindImport(from: full) else { throw MindRoomMemory.Problem.invalid }
        let beforeWipe = try await history.session()
        let wipe = await manager.deleteAllMemory()
        check("wipe clears both stores, scrubs authored log text and cancels undelivered copies",
              try !wipe.contains(where: { $0.contains("room") || $0.hasPrefix("ABORTED") })
                && !AssistantRoom.Disk.exists(a.historyRoot, directory: true)
                && !AssistantRoom.Disk.exists(store.folder, directory: true)
                && a.read().messages.filter({ $0.from.id == a.owner }).allSatisfy({ $0.text.isEmpty })
                && c.pending().messages.map(\.text) == ["unrelated"] && b.pending().messages.isEmpty,
              wipe.joined(separator: ", "))
        check("delivered peer history survives and sender gets incoming wipe feedback",
              try b.history().filter({ $0.from.id == a.owner }).count == 3 && b.drops().first?.id == waiting.id, "")
        check("old session cannot repopulate wiped archive",
              (try? await history.commitPrune(change, in: beforeWipe)) == nil, "")

        try await roomCommitChecks(manager: manager, history: history, room: a, backup: full,
                                   snapshot: snapshot, batch: batch, view: frozen, check: check)
    }

    private enum CommitFault: Error, CaseIterable, Equatable {
        case beforeUnlink, afterUnlink, syncRemoval, cleanup

        var warning: MindRoomReplacement.CommitWarning? {
            switch self {
            case .beforeUnlink: return nil
            case .afterUnlink, .syncRemoval: return .durabilityUnconfirmed
            case .cleanup: return .cleanupPending
            }
        }
    }

    @MainActor
    private func roomCommitChecks(manager: ConversationManager, history: RoomHistory, room: AssistantRoom,
                                  backup: URL, snapshot: AssistantRoom.Backup, batch: RoomDelivery,
                                  view: String?, check: RoomCheck) async throws {
        typealias Replacement = MindRoomReplacement
        typealias Disk = AssistantRoom.Disk
        let root = StoragePaths.dataRoot
        let chat = manager.conversationFileURL
        let undo = root.appendingPathComponent(".room-mind-replacement")
        let marker = undo.appendingPathComponent("undo.json")
        let original = undo.appendingPathComponent("original.json")
        let sentinel = "archive/local-only"
        let previous = MindRoomMemory.empty(for: room)
        func onDisk() throws -> [Message] {
            try JSONDecoder().decode([Message].self, from: Data(contentsOf: chat))
        }

        for direct in [true, false] {
            for fault in CommitFault.allCases {
                let label = "\(direct ? "direct" : "manager") \(fault)"
                try history.wipe()
                try room.restore(previous)
                try PrivateStorage.ensureDirectory(root.appendingPathComponent("archive"))
                try PrivateStorage.writeAtomically(Data(label.utf8), to: root.appendingPathComponent(sentinel))
                manager.messages = [Message(role: .user, content: label)]
                guard manager.saveConversation() else { throw MindRoomMemory.Problem.invalid }
                let oldBytes = try Data(contentsOf: chat)
                let session = try history.session()
                let inject: @Sendable (Replacement.Step) throws -> Void = { step in
                    switch (fault, step) {
                    case (.beforeUnlink, .unlink), (.afterUnlink, .unlink):
                        guard try Disk.exists(marker) else { throw MindRoomMemory.Problem.invalid }
                        if fault == .afterUnlink { try Disk.remove(marker) }
                        throw fault
                    case (.syncRemoval, .syncRemoval), (.cleanup, .cleanup):
                        guard try !Disk.exists(marker) else { throw MindRoomMemory.Problem.invalid }
                        throw fault
                    default: break
                    }
                }

                if direct {
                    history.suspendForReplacement()
                    let service = MindExportService.shared
                    let staged = try await service.stageMind(from: backup)
                    do {
                        let result = try await Replacement.$beforeStepForTesting.withValue(inject) {
                            try await service.applyStagedMind(staged)
                        }
                        check("\(label) service reports the committed phase",
                              fault.warning != nil && result == .applied(fault.warning), "\(result)")
                    } catch CommitFault.beforeUnlink {
                        check("\(label) service rejects only before removal", fault == .beforeUnlink, "")
                    }
                    try history.resumeAfterReplacement()
                } else {
                    var blocked = false
                    ConversationManager.reloadBeforeLoadConversationForTesting = { @MainActor in
                        blocked = manager.messages.first?.content == label && !manager.saveConversation()
                    }
                    defer { ConversationManager.reloadBeforeLoadConversationForTesting = nil }
                    let outcome = await Replacement.$beforeStepForTesting.withValue(inject) {
                        await manager.performMindImport(from: backup)
                    }
                    if let warning = fault.warning {
                        guard case .committedWithWarning(_, let detail) = outcome else {
                            throw MindRoomMemory.Problem.invalid
                        }
                        check("\(label) warns, blocks stale save and reloads both views",
                              blocked && detail == warning.message && manager.messages.first?.roomDelivery == batch
                                && manager.committedMessages.first?.roomDelivery == batch, "\(outcome)")
                        manager.messages.append(Message(role: .assistant, content: "after import"))
                        check("\(label) next ordinary save extends imported history",
                              try manager.saveConversation() && onDisk().last?.content == "after import", "")
                    } else {
                        guard case .failedApply = outcome else { throw MindRoomMemory.Problem.invalid }
                        check("\(label) rollback keeps both views",
                              !blocked && manager.messages.first?.content == label
                                && manager.committedMessages.first?.content == label, "")
                    }
                }

                let next = try history.session()
                check("\(label) invalidates the old archive session", session != next, "")
                if fault == .beforeUnlink {
                    check("\(label) restores originals and permits saving",
                          try Data(contentsOf: chat) == oldBytes && Disk.exists(root.appendingPathComponent(sentinel))
                            && room.backup() == previous && !Disk.exists(undo, directory: true)
                            && manager.saveConversation(), "")
                    continue
                }
                check("\(label) installs all three projections",
                      try onDisk().first?.roomDelivery == batch && room.backup() == snapshot
                        && history.prompt(enabled: true, in: next) == view
                        && !Disk.exists(root.appendingPathComponent(sentinel)), "")
                let liveBytes = try Data(contentsOf: chat)
                if fault == .syncRemoval || fault == .cleanup {
                    do {
                        try Replacement.$beforeStepForTesting.withValue(inject) { try Replacement.recover() }
                        throw MindRoomMemory.Problem.invalid
                    } catch let retry as CommitFault where retry == fault {}
                }
                check("\(label) retains originals through failed retry",
                      try !Disk.exists(marker) && Disk.exists(original) && Disk.exists(undo.appendingPathComponent(sentinel))
                        && Data(contentsOf: undo.appendingPathComponent("conversation.json")) == oldBytes, "")

                if direct && fault == .syncRemoval {
                    // Power loss before the directory barrier can restore the marker.
                    try PrivateStorage.copyFileAtomically(from: original, to: marker, mode: 0o600)
                    do {
                        try Replacement.requireReady()
                        throw MindRoomMemory.Problem.invalid
                    } catch MindRoomMemory.Problem.rollback {}
                    try Replacement.recover()
                    try Replacement.recover()
                    check("\(label) restart honors a reappearing marker",
                          try Data(contentsOf: chat) == oldBytes && room.backup() == previous
                            && Disk.exists(root.appendingPathComponent(sentinel)) && !Disk.exists(undo, directory: true), "")
                } else {
                    if direct {
                        try Replacement.recover()
                    } else {
                        let retry = try await MindExportService.shared.stageMind(from: backup)
                        await MindExportService.shared.discardStagedMind(retry)
                    }
                    check("\(label) retry clears debris", try !Disk.exists(undo, directory: true), "")
                    try Replacement.recover()
                    check("\(label) markerless retry leaves replacement and subsequent saves intact",
                          try !Disk.exists(undo, directory: true) && Data(contentsOf: chat) == liveBytes
                            && room.backup() == snapshot && RoomHistoryStore(root: root).load().chunks.count == 1, "")
                }
            }
        }

        // A later read failure cannot leave the old live or committed view
        // available to save. Repair and reload must release the write guard.
        manager.messages = [Message(role: .user, content: "before failed reload")]
        guard manager.saveConversation() else { throw MindRoomMemory.Problem.invalid }
        let unreadable = Data("invalid history".utf8)
        var installed: Data?
        ConversationManager.reloadBeforeLoadConversationForTesting = { @MainActor in
            installed = try? Data(contentsOf: chat)
            try? PrivateStorage.writeAtomically(unreadable, to: chat)
        }
        let outcome = await manager.performMindImport(from: backup)
        ConversationManager.reloadBeforeLoadConversationForTesting = nil
        guard case .committedWithWarning = outcome, let installed else { throw MindRoomMemory.Problem.invalid }
        check("failed reload holds writes and clears stale views",
              try manager.historyLoadFailure != nil && manager.messages.isEmpty && manager.committedMessages.isEmpty
                && !manager.saveConversation() && Data(contentsOf: chat) == unreadable, "")
        try PrivateStorage.writeAtomically(installed, to: chat)
        manager.loadConversation(clearWhenMissing: true)
        check("repaired import is writable again",
              try manager.historyLoadFailure == nil && manager.saveConversation() && onDisk().first?.roomDelivery == batch, "")
    }

    private func verifyRoomRejections(at root: URL, owner: AssistantRoom, peer: AssistantRoom, check: RoomCheck) throws {
        let file = root.appendingPathComponent(MindRoomMemory.filename)
        let raw = try owner.backup()
        let original = try MindRoomMemory.manifest(at: root)
        try AssistantRoom.Disk.write(peer.backup(), file)
        let foreign = try MindRoomMemory.manifest(at: root)
        check("foreign raw owner refused", (try? MindRoomMemory.stage(at: root, manifest: foreign)) == nil, "")
        try AssistantRoom.Disk.write(raw, file)
        let store = RoomHistoryStore(root: root)
        guard let chunk = try store.load().chunks.first else { throw MindRoomMemory.Problem.invalid }
        let item = store.folder.appendingPathComponent(chunk.id.uuidString + ".json")
        try FileManager.default.removeItem(at: item)
        check("missing immutable chunk refused", (try? MindRoomMemory.stage(at: root, manifest: original)) == nil, "")
        try FileManager.default.createSymbolicLink(at: item, withDestinationURL: file)
        check("redirected chunk refused without touching current memory",
              try (try? MindRoomMemory.stage(at: root, manifest: original)) == nil && owner.backup() == raw, "")
    }
}
