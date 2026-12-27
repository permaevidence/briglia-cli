import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Keep the three projections together on a failed apply or process death.
/// Only used for a replacement involving room memory. The ordinary Mind
/// contract for other files still allows partial application after commit.
enum MindRoomReplacement {
    typealias Disk = AssistantRoom.Disk
    typealias Problem = MindRoomMemory.Problem

    enum CommitWarning: Equatable, Sendable {
        case durabilityUnconfirmed, cleanupPending

        var message: String {
            switch self {
            case .durabilityUnconfirmed:
                return "Storage could not confirm the change. The previous memory may return after a restart. Check storage and restart Briglia to retry recovery."
            case .cleanupPending:
                return "The change was saved, but cleanup of the previous memory is incomplete. Check storage and restart Briglia to retry cleanup."
            }
        }
    }

    enum Application: Equatable, Sendable {
        case holdingUndo
        case applied(CommitWarning?)
    }

    enum Step: Equatable, Sendable { case unlink, syncRemoval, cleanup }
    @TaskLocal static var beforeStepForTesting: (@Sendable (Step) throws -> Void)?

    private struct Undo: Codable {
        let raw: AssistantRoom.Backup
        let hadConversation: Bool
        let hadArchive: Bool
    }

    private static let chat = "conversation.json"
    private static let archive = "archive"
    private static let original = "original.json"
    private static var root: URL { StoragePaths.dataRoot }
    private static var folder: URL { root.appendingPathComponent(".room-mind-replacement", isDirectory: true) }
    private static var marker: URL { folder.appendingPathComponent("undo.json") }

    static func requireReady() throws {
        guard try Disk.exists(folder, directory: true) else { return }
        // Never roll back a live transaction here. A markerless directory
        // can be left by a failed barrier even in this same process.
        guard try !Disk.exists(marker) else { throw Problem.rollback }
        try syncRemoval()
        try cleanup()
    }

    private static func move(_ name: String, from source: URL, to destination: URL) throws {
        guard rename(source.appendingPathComponent(name).path, destination.appendingPathComponent(name).path) == 0
        else { throw Problem.rollback }
        try PrivateStorage.fsyncDirectory(destination.path)
        try PrivateStorage.fsyncDirectory(source.path)
    }

    private static func syncRemoval() throws {
        try beforeStepForTesting?(.syncRemoval)
        try PrivateStorage.fsyncDirectory(folder.path)
    }

    /// Only after the absence of the marker is durable. Also accepts the
    /// older layout without a separate copy of the raw snapshot.
    private static func cleanup() throws {
        try beforeStepForTesting?(.cleanup)
        try Disk.cleanTemps(folder)
        guard try Set(Disk.names(folder)).isSubset(of: [archive, chat, original]) else { throw Problem.rollback }
        try Disk.eraseDirectory(folder)
    }

    /// Begin under the profile's replacement gate. If interrupted here,
    /// recover() can run any number of times before the next history load.
    static func begin(_ room: AssistantRoom) throws {
        try requireReady()
        let undo = try Undo(raw: room.backup(), hadConversation: Disk.exists(root.appendingPathComponent(chat)),
                            hadArchive: Disk.exists(root.appendingPathComponent(archive), directory: true))
        try room.validateBackup(undo.raw)
        try Disk.ensure(folder)
        try Disk.write(undo, marker)
        // The marker itself contains the raw backup. Preserve a private
        // copy through unlink, before moving either of the other originals.
        try PrivateStorage.copyFileAtomically(from: marker, to: folder.appendingPathComponent(original), mode: 0o600)
        ChatEpochs.checkpoint?("before-undo-chat")
        if undo.hadConversation { try move(chat, from: root, to: folder) }
        ChatEpochs.checkpoint?("after-undo-chat")
        if undo.hadArchive { try move(archive, from: root, to: folder) }
        ChatEpochs.checkpoint?("after-undo-archive")
    }

    /// The manager keeps the originals until its last throwing recovery
    /// cleanup. Direct service callers commit synchronously.
    static func apply(_ memory: MindRoomMemory, holdUndo: Bool, replace: () throws -> Void) throws -> Application {
        try requireReady()
        guard let room = try memory.preflight() else {
            try replace()
            return .applied(nil)
        }
        do {
            try begin(room)
            try replace()
            ChatEpochs.checkpoint?("before-room-restore")
            try room.restore(memory.raw ?? MindRoomMemory.empty(for: room))
            ChatEpochs.checkpoint?("after-room-restore")
            if holdUndo { return .holdingUndo }
            return .applied(try commit())
        } catch {
            do { try recover() } catch { throw Problem.rollback }
            throw error
        }
    }

    /// Only failures before unlink throw into the caller's rollback path.
    /// After unlink the replacement is visible, even if a power loss could
    /// still bring the marker back. Keep all three originals until fsync.
    static func commit() throws -> CommitWarning? {
        guard try Disk.exists(folder, directory: true), try Disk.exists(marker) else { throw Problem.rollback }
        do {
            ChatEpochs.checkpoint?("before-undo-commit")
            try beforeStepForTesting?(.unlink)
            try Disk.remove(marker)
            ChatEpochs.checkpoint?("after-undo-commit")
        } catch {
            // A filesystem can report an error despite removing the entry.
            // Only a marker still on disk authorizes rollback.
            let stillMarked: Bool
            do {
                stillMarked = try Disk.exists(marker)
            } catch {
                print("[Mind] Could not verify undo removal: \(error)")
                return .durabilityUnconfirmed
            }
            if stillMarked { throw error }
            print("[Mind] Undo marker absent after removal error: \(error)")
            return .durabilityUnconfirmed
        }
        do {
            try syncRemoval()
        } catch {
            print("[Mind] Replacement visible, undo removal could not be synced: \(error)")
            return .durabilityUnconfirmed
        }
        do {
            try cleanup()
        } catch {
            print("[Mind] Replacement committed, cleanup incomplete: \(error)")
            return .cleanupPending
        }
        return nil
    }

    /// Called under the instance lease, before the manager loads history.
    /// No peer mail, acknowledgement or delivery file is saved or rewound.
    static func recover() throws {
        guard try Disk.exists(folder, directory: true) else { return }
        guard try Disk.exists(marker) else {
            try requireReady()
            return
        }
        let undo = try Disk.load(Undo.self, marker)
        guard let room = try MindRoomMemory.local(), room.owner == undo.raw.owner else { throw Problem.wrongOwner }
        try room.validateBackup(undo.raw)
        for (name, existed) in [(archive, undo.hadArchive), (chat, undo.hadConversation)] {
            let saved = try Disk.exists(folder.appendingPathComponent(name), directory: name == archive)
            // Missing original with existed=true means never moved or
            // already moved back by an earlier recovery attempt.
            let target = root.appendingPathComponent(name)
            if existed && !saved {
                guard try Disk.exists(target, directory: name == archive) else { throw Problem.rollback }
                continue
            }
            if try Disk.exists(target, directory: name == archive) {
                try FileManager.default.removeItem(at: target)
                try PrivateStorage.fsyncDirectory(root.path)
            }
            if existed { try move(name, from: folder, to: root) }
        }
        if try room.backup() != undo.raw { try room.restore(undo.raw) }
        try Disk.remove(marker)
        try syncRemoval()
        try cleanup()
    }
}
