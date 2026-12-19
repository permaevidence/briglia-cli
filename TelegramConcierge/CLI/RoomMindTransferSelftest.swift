import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Exercise the archive boundary with a real local journal and no model or ZIP tools.
struct RoomMindTransferSelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "__room-mind-transfer-selftest", shouldDisplay: false)
    private struct ApplyFault: Error {}

    @MainActor func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev"), AssistantProfile.isDefault else { throw ExitCode(1) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("room-mind-\(UUID())")
        try PrivateStorage.ensureDirectory(scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }
        setenv("XDG_DATA_HOME", scratch.path, 1)
        setenv("XDG_CONFIG_HOME", scratch.path, 1)
        let paths = AssistantRegistry.Paths.live
        let root = StoragePaths.dataRoot
        guard [root, paths.root].allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path
                == scratch.standardizedFileURL.path }) else { throw ExitCode(1) }
        let fixture = try AssistantRoomSelftest.Fixture(scratch.appendingPathComponent("members"))
        try PrivateStorage.ensureDirectory(paths.root)
        try AssistantRegistry.write(fixture.doc, paths)
        let room = try AssistantRoom(record: fixture.doc.records[0], registry: paths, dataRoot: root,
                                     lease: fixture.lease(0)) { _ in .offline }
        _ = try room.send(to: ["Birch"], text: "local transfer", wake: false, key: "first")
        let raw = try room.backup()
        guard let row = raw.messages.first else { throw ExitCode(1) }
        let checks = RoomHistorySelftest()
        let history = checks.engine(root, .init())
        let store = history.store
        let line = try history.makeText().line(.init(id: row.historyID, at: row.at, source: .sent,
            from: row.from.displayName, to: row.to.map(\.displayName), text: row.text))
        let bytes = Data("[]".utf8)
        try PrivateStorage.writeAtomically(bytes, to: root.appendingPathComponent("conversation.json"))
        let intent = RoomHistoryStore.Intent(witness: .history(ResponsesReplayEnvelope.hash(bytes)),
                                              breakID: UUID(), prune: true, lines: [line])
        let output = scratch.appendingPathComponent("export")
        try history.stage(intent)
        let original = try Data(contentsOf: store.transferURL)
        do {
            try MindRoomMemory.copyArchive(from: root, to: output)
            throw ExitCode(1)
        } catch MindRoomMemory.Problem.pendingTransfer {}

        // Simulate failure after moving the original archive. Both the
        // uncertain and confirmed paths must retain the exact local journal.
        let replacement = MindRoomMemory(owner: room.owner, raw: nil)
        for confirmed in [false, true] {
            if confirmed {
                // Block the index write after the primary rename. Export
                // must fail until it can complete the very same break.
                try PrivateStorage.ensureDirectory(store.indexURL)
                history.confirm(intent)
                do {
                    try history.prepareForMindExport()
                    throw ExitCode(1)
                } catch MindRoomMemory.Problem.pendingTransfer {}
                try FileManager.default.removeItem(at: store.indexURL)
                try checks.check(history.pendingCommit?.breakID == intent.breakID, "failed flush retains the retry")
            }
            let old = try history.session()
            let known = history.pendingCommit?.breakID
            let uncertain = history.unconfirmedWrite
            history.suspendForReplacement()
            do {
                _ = try MindRoomReplacement.apply(replacement, holdUndo: false) { throw ApplyFault() }
                throw ExitCode(1)
            } catch is ApplyFault {}
            try history.resumeAfterRollback(confirmed: known, uncertain: uncertain)
            try checks.check(try history.session() != old && Data(contentsOf: store.transferURL) == original
                && room.backup() == raw, "rollback preserves the private journal and owner")
            if !confirmed {
                do {
                    try history.prepareForMindExport()
                    throw ExitCode(1)
                } catch MindRoomMemory.Problem.pendingTransfer {}
                try checks.check(try store.load().seen.isEmpty, "no speculative transfer")
            }
        }

        try history.prepareForMindExport()
        try MindRoomMemory.copyArchive(from: root, to: output)
        let manifest = try MindRoomMemory.export(to: output)
        let copy = RoomHistoryStore(root: output)
        try checks.check(try store.pending() == nil && copy.pending() == nil
            && copy.load().tail.map(\.id) == [row.historyID]
            && MindRoomMemory.stage(at: output, manifest: manifest).raw == raw,
            "confirmed transfer exported exactly once without a journal")

        let local = RoomHistoryStore.Intent(witness: .checkpoint(UUID()), breakID: UUID(), prune: true, lines: [])
        try history.stage(local)
        let session = try history.session()
        try copy.stage(intent)
        let declared = try MindRoomMemory.manifest(at: output)
        do {
            _ = try MindRoomMemory.stage(at: output, manifest: declared)
            throw ExitCode(1)
        } catch MindRoomMemory.Problem.invalid {}
        try checks.check(try history.session() == session && store.pending()?.breakID == local.breakID
            && room.backup() == raw, "declared foreign journal rejected without changing local state")
        try history.wipe()
        try checks.check(try !AssistantRoom.Disk.exists(store.folder, directory: true)
            && history.pendingCommit == nil && history.unconfirmedWrite == nil, "wipe clears local transfer state")
        print("Room Mind transfer checks passed")
    }
}
