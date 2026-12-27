import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The settings fence stays a single integer. The adjacent record remembers
/// which advances left this conversation intact. Neither file travels in a Mind.
struct ChatEpochs: Codable {
    let first: Int
    let last: Int
    var unsettled = false
    // While pending, last is the number BEFORE the advance. The wire always
    // uses the current fence. Older readers ignore the additional fields.
    enum Pending: Codable {
        case preparingWipe(AssistantRoom.ID?)
        case wiping(AssistantRoom.ID?)
        case preparingImport
        case importing(Originals?)
        case imported
    }
    var pending: Pending?

    static var url: URL { StoragePaths.dataRoot.appendingPathComponent("chat-epochs.json") }

    var wire: [String: Any] {
        var fields: [String: Any] = ["first": first, "last": last]
        if unsettled { fields["unsettled"] = true }
        return fields
    }

    static func stored() throws -> Self? {
        guard try AssistantRoom.Disk.exists(url) else { return nil }
        let data = try Data(contentsOf: url)
        checkpoint?("read-epochs")
        let saved = try JSONDecoder().decode(Self.self, from: data)
        guard saved.first >= 0, saved.first <= saved.last, saved.pending == nil || saved.unsettled else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return saved
    }

    static func read() throws -> Self {
        let current = try ReplacementEpoch.read()
        guard let saved = try stored() else {
            // First installation or upgrade from a single-number CLI.
            return Self(first: current, last: current)
        }
        // An older binary can advance the integer alone. It leaves no
        // evidence of continuity and no pending work for us to finish.
        if !saved.unsettled && saved.last != current { return Self(first: current, last: current) }
        guard saved.last <= current else { throw CocoaError(.fileReadCorruptFile) }
        return Self(first: saved.first, last: current, unsettled: saved.unsettled)
    }

    func save() throws {
        try PrivateStorage.writeAtomically(JSONEncoder().encode(self), to: Self.url, mode: 0o600)
    }

    // Used only by the isolated kill tests, including inside the Mind actor.
    @TaskLocal static var checkpoint: (@Sendable (String) -> Void)?

    static func advance(_ operation: Pending) throws {
        let current = try ReplacementEpoch.read()
        var first = current
        if let before = try? stored(), !before.unsettled, before.last == current { first = before.first }
        try Self(first: first, last: current, unsettled: true, pending: operation).save()
        checkpoint?("before-number")
        try ReplacementEpoch.advance()
        checkpoint?("after-number")
    }

    /// The update and Telegram witnesses can be retired before the first
    /// conversation write. Transfer the decision while they still exist.
    static func recordWipe(_ epoch: Int?) throws {
        guard let epoch, epoch > 0, var saved = try stored(), saved.last == epoch - 1,
              case .preparingWipe(let owner) = saved.pending else { return }
        saved.pending = .wiping(owner)
        try saved.save()
    }

    /// Re-read even on a thrown advance. The rename can have succeeded
    /// before the directory sync failed.
    static func aborted(from previous: Int?) {
        guard let previous else { return }
        do {
            guard let before = try stored(), before.last == previous, before.pending != nil else { return }
            try Self(first: before.first, last: ReplacementEpoch.read()).save()
        } catch {
            print("[Chat] " + saveWarning)
        }
    }

    static func committed() throws {
        let current = try ReplacementEpoch.read()
        try Self(first: current, last: current).save()
    }

    /// Room undo moves the originals back, preserving both identities.
    /// Keep descriptors open across a plain import too, so unlink + copy
    /// cannot recycle an original's inode, even for an identical backup.
    struct Originals: Codable, Equatable {
        let conversation: HostDir.FileIdentity?
        let archive: HostDir.FileIdentity?
        // The archive can be interrupted part way through recursive
        // removal, while its directory still has its original inode.
        let archiveModified: Date?

        // macOS numbers its disks anew at every start, and this record has
        // to survive a power cut. Both are always in the data folder, so
        // the file's own number is enough.
        static func == (a: Self, b: Self) -> Bool {
            a.conversation?.inode == b.conversation?.inode && a.archive?.inode == b.archive?.inode
                && a.archiveModified == b.archiveModified
        }

        static func capture(holding files: inout [FileHandle]) throws -> Self {
            func identity(_ name: String, directory: Bool) throws -> HostDir.FileIdentity? {
                let url = StoragePaths.dataRoot.appendingPathComponent(name)
                guard try AssistantRoom.Disk.exists(url, directory: directory) else { return nil }
                let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
                files.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
                var info = stat()
                guard fstat(fd, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
                return HostDir.FileIdentity(info)
            }
            let archive = try identity("archive", directory: true)
            let url = StoragePaths.dataRoot.appendingPathComponent("archive")
            let modified = try archive.map { _ -> Date in
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let date = attrs[.modificationDate] as? Date else { throw CocoaError(.fileReadUnknown) }
                return date
            }
            return try Self(conversation: identity("conversation.json", directory: false),
                            archive: archive, archiveModified: modified)
        }
    }

    static func beginApply(holding files: inout [FileHandle]) throws {
        guard var saved = try stored(), case .preparingImport = saved.pending else {
            throw CocoaError(.fileReadCorruptFile)
        }
        saved.pending = .importing(try? Originals.capture(holding: &files))
        try saved.save()
    }

    var keptImport: Bool {
        if case .preparingImport = pending { return true }
        var files: [FileHandle] = []
        guard case .importing(let original?) = pending,
              let now = try? Originals.capture(holding: &files) else { return false }
        return original == now
    }

    /// Freeze a conservative decision before removing the queue. An
    /// unreadable original must not turn into a proven abort on a retry.
    /// An archive the import has not reached stays, as it always has. It
    /// can be the only copy left of those messages.
    static func recordImport() throws {
        guard var saved = try stored() else { throw CocoaError(.fileReadCorruptFile) }
        if case .imported = saved.pending { return }
        saved.pending = .imported
        try saved.save()
    }

    static var saveWarning: String {
        l("To restore the hidden chat, check free space and permissions, then restart Briglia.",
          "Per ripristinare la chat nascosta, controlla lo spazio libero e i permessi, poi riavvia Briglia.")
    }

    static var queueWarning: String {
        l("Could not remove the previous conversation’s waiting messages",
          "Impossibile eliminare i messaggi in attesa della conversazione precedente")
    }

    private static func l(_ english: String, _ italian: String) -> String {
        MenuEnvironment.defaultLanguage() == "it" ? italian : english
    }
}
