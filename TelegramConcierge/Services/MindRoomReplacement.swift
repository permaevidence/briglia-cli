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

    private struct Undo: Codable {
        let raw: AssistantRoom.Backup
        let hadConversation: Bool
        let hadArchive: Bool
    }

    private static let chat = "conversation.json"
    private static let archive = "archive"
    private static var root: URL { StoragePaths.dataRoot }
    private static var folder: URL { root.appendingPathComponent(".room-mind-replacement", isDirectory: true) }
    private static var marker: URL { folder.appendingPathComponent("undo.json") }

    static func requireReady() throws {
        guard try !Disk.exists(folder, directory: true) else { throw Problem.rollback }
    }

    private static func move(_ name: String, from source: URL, to destination: URL) throws {
        guard rename(source.appendingPathComponent(name).path, destination.appendingPathComponent(name).path) == 0
        else { throw Problem.rollback }
        try PrivateStorage.fsyncDirectory(destination.path)
        try PrivateStorage.fsyncDirectory(source.path)
    }

    /// The undo file is durable before moving either original. Removing it
    /// commits the new state. A crash during cleanup leaves inert debris.
    private static func finish() throws {
        try Disk.remove(marker)
        try PrivateStorage.fsyncDirectory(folder.path)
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
        if undo.hadConversation { try move(chat, from: root, to: folder) }
        if undo.hadArchive { try move(archive, from: root, to: folder) }
    }

    /// The manager keeps the originals until its last throwing recovery
    /// cleanup. Direct service callers commit synchronously.
    static func apply(_ memory: MindRoomMemory, holdUndo: Bool, replace: () throws -> Void) throws -> Bool {
        try requireReady()
        guard let room = try memory.preflight() else {
            try replace()
            return false
        }
        do {
            try begin(room)
            try replace()
            try room.restore(memory.raw ?? MindRoomMemory.empty(for: room))
            if holdUndo { return true }
            try finish()
            return false
        } catch {
            do { try recover() } catch { throw Problem.rollback }
            throw error
        }
    }

    static func commit() throws {
        guard try Disk.exists(folder, directory: true), try Disk.exists(marker) else { throw Problem.rollback }
        try finish()
    }

    /// Called under the instance lease, before the manager loads history.
    /// No peer mail, acknowledgement or delivery file is saved or rewound.
    static func recover() throws {
        guard try Disk.exists(folder, directory: true) else { return }
        guard try Disk.exists(marker) else {
            try Disk.cleanTemps(folder)
            guard try Set(Disk.names(folder)).isSubset(of: [archive, chat]) else { throw Problem.rollback }
            try Disk.eraseDirectory(folder)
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
        try finish()
    }
}
