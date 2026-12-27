import Foundation

/// A page owns only its view of the published files. No service calls,
/// writer lock, recovery, sidecar generation or retained chunk leases.
struct AppChatArchive {
    enum Changed: Error { case index }
    private let folder: URL
    let chunks: [ConversationChunk]

    /// What the archive keeps beside its parts. These files are there before
    /// the first part is finished, also after a summary that failed.
    private static let bookkeeping: Set = [
        "pending_chunks.json", "pending_meta_summaries.json", "pending_context_extractions.json",
        UserContextMaintenance.stateFileName
    ]

    /// Nil: nothing is archived yet. A part is written before its summary,
    /// and until the first index names it, all of its messages are still in
    /// the conversation (`live`). Any other part means that the index is lost.
    private static func indexData(_ folder: URL, live: (() -> Set<UUID>)?) throws -> Data? {
        let index = folder.appendingPathComponent("chunk_index.json")
        guard try !AssistantRoom.Disk.exists(index) else { return try Data(contentsOf: index) }
        guard try AssistantRoom.Disk.exists(folder, directory: true) else { return nil }
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)).filter {
            !bookkeeping.contains($0) && ($0.hasSuffix(".json") || $0.hasSuffix(".txt"))
        }
        guard !names.isEmpty else { return nil }
        guard let known = live?() else { throw AppChatWire.Refusal.unavailable }
        for name in names {
            let part = (name as NSString).deletingPathExtension
            guard UUID(uuidString: part) != nil, names.contains(part + ".json") else { throw AppChatWire.Refusal.unavailable }
            guard name.hasSuffix(".json") else { continue }
            let messages = try JSONDecoder().decode([Message].self, from: Data(contentsOf: folder.appendingPathComponent(name)))
            guard messages.allSatisfy({ known.contains($0.id) }) else { throw AppChatWire.Refusal.unavailable }
        }
        return nil
    }

    /// Every management connection gets a hello. It only needs to know
    /// whether to offer a continuation, without decoding years of IDs.
    static func hasChunks(in folder: URL) throws -> Bool {
        guard let data = try indexData(folder, live: nil) else { return false }
        struct Header: Decodable {
            enum Key: String, CodingKey { case chunks }
            let empty: Bool
            init(from decoder: Decoder) throws {
                let root = try decoder.container(keyedBy: Key.self)
                empty = try root.nestedUnkeyedContainer(forKey: .chunks).isAtEnd
            }
        }
        return try !JSONDecoder().decode(Header.self, from: data).empty
    }

    init(folder: URL, live: (() -> Set<UUID>)? = nil) throws {
        self.folder = folder
        guard let data = try Self.indexData(folder, live: live) else {
            chunks = []
            return
        }
        // ChunkIndex also accepts documents with no chunks key for legacy
        // recovery. A broken publication must not look like the beginning.
        struct Published: Decodable { let chunks: [ConversationChunk] }
        let published = try JSONDecoder().decode(Published.self, from: data)
        chunks = published.chunks.sorted { archiveChunkIsOrderedBefore($1, $0) }
    }

    func read(_ chunk: ConversationChunk) throws -> [Message]? {
        let name = chunk.rawContentFileName
        guard name.hasSuffix(".json"), !name.contains("/") else { return nil }
        let url = folder.appendingPathComponent(name)
        if (try? AssistantRoom.Disk.exists(url)) == true,
           let data = try? Data(contentsOf: url),
           let messages = try? JSONDecoder().decode([Message].self, from: data) {
            return messages
        }
        let latest = try Self(folder: folder)
        guard latest.chunks.contains(where: { $0.id == chunk.id }) else { throw Changed.index }
        return nil
    }
}

/// The writer can have unpublished changes in memory. Look only at the
/// published index, keeping only its IDs until the file changes.
actor AppChatArchiveLookup {
    private struct Publication: Equatable {
        let inode: UInt64
        let date: Date
        let bytes: UInt64

        init?(_ file: URL) throws {
            guard try AssistantRoom.Disk.exists(file) else { return nil }
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard FileManager.default.isReadableFile(atPath: file.path),
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let date = attributes[.modificationDate] as? Date,
                  let bytes = attributes[.size] as? NSNumber else { throw AppChatWire.Refusal.unavailable }
            self.inode = inode.uint64Value
            self.date = date
            self.bytes = bytes.uint64Value
        }
    }

    private var publication: Publication?
    private var ids = Set<UUID>()

    func contains(_ id: UUID, in folder: URL, live: Set<UUID>) throws -> Bool {
        let file = folder.appendingPathComponent("chunk_index.json")
        let current = try Publication(file)
        if current == nil || current != publication {
            let archive = try AppChatArchive(folder: folder, live: { live })
            guard try Publication(file) == current else { throw AppChatArchive.Changed.index }
            ids = archive.chunks.reduce(into: Set<UUID>()) { ids, chunk in
                if let source = chunk.sourceMessageIDs { ids.formUnion(source) }
            }
            publication = current
        }
        return ids.contains(id)
    }
}
