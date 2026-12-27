import Foundation

struct AppChatTarget: Codable, Equatable {
    let profile: String
    let generation: String

    var wire: [String: String] { ["profile": profile, "generation": generation] }

    static func current() throws -> Self {
        let profile = AssistantProfile.selectedName
        var directory: AssistantRegistry.Document
        if let registry = try AssistantRegistry.read(.live) {
            directory = registry
        } else {
            guard AssistantProfile.isDefault else { throw MachineDirectory.Failure.unavailable }
            directory = try MachineDirectory.solo(.live, name: AssistantName.defaultName, initialize: false)
        }
        try MachineDirectory.assign(&directory)
        guard let row = directory.record(profile), row.state == "active",
              row.addingOp == nil, row.removingOp == nil,
              AssistantProfile.isDefault || MemberEntry.generation == row.generation
        else { throw MachineDirectory.Failure.stale }
        return Self(profile: profile, generation: row.generation)
    }
}

enum AppChatWire {
    typealias Event = [String: Any]

    static func encode(_ event: Event) throws -> Data {
        try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static let reset = ["type": "history_reset"]

    enum Refusal: String, Error, CaseIterable {
        case malformed, replaced, privacy, busy, cursor, unavailable

        func event(_ ref: String?, language: String = MenuEnvironment.defaultLanguage()) -> Event {
            func l(_ en: String, _ it: String) -> String { language == "it" ? it : en }
            let message: String
            switch self {
            case .malformed:
                message = l("Invalid history request.", "Richiesta di cronologia non valida.")
            case .replaced:
                message = l("The assistant or conversation has changed.", "L’assistente o la conversazione è cambiata.")
            case .privacy:
                message = l("The conversation is hidden.", "La conversazione è nascosta.")
            case .busy:
                message = l("A page is already loading.", "È già in corso il caricamento di una pagina.")
            case .cursor:
                message = l("Invalid history cursor.", "Cursore della cronologia non valido.")
            case .unavailable:
                message = l("History is unavailable. Try again.", "Cronologia non disponibile. Riprova.")
            }
            var event: Event = ["type": "nack", "code": rawValue, "error": message]
            event["ref"] = ref
            return event
        }
    }

    static func hello(version: String, images: String, documents: String, privacy: Bool,
                      active: Bool, status: String, target: AppChatTarget?, epochs: ChatEpochs,
                      phone: Bool = PhoneExperiment.isEnabled()) -> Event {
        var event: Event = [
            "type": "hello", "protocol": AppChatSocketServer.protocolVersion,
            "version": version, "images_dir": images, "documents_dir": documents,
            "privacy": privacy, "turn_active": active, "status": status, "history": [],
            "epochs": epochs.wire, "commands": ControlCommand.appNames(phone: phone),
        ]
        // A damaged directory must not prevent older management clients
        // from reaching their assistant. Only advertise chat with an identity.
        if let target {
            event["chat"] = 1
            event["target"] = target.wire
        }
        if privacy || epochs.unsettled { event["history_withheld"] = true }
        return event
    }
}

/// A value snapshot of the two live lists. Read and render on a worker.
/// The next unread message, not an array offset or a date, survives both
/// a live prefix moving to disk and the consolidation of its chunk.
struct AppChatHistory {
    typealias Event = AppChatWire.Event
    typealias Refusal = AppChatWire.Refusal
    let target: AppChatTarget?
    let epochs: ChatEpochs
    let messages: [Message]
    let waiting: [Message]
    let archive: URL

    struct Cursor: Codable {
        enum Kind: String, Codable { case at, before, archive, chunk }
        let target: AppChatTarget
        let first: Int
        let kind: Kind
        let id: UUID?
        let part: UUID?

        func text() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(self).base64EncodedString()
        }
    }

    private func decode(_ text: String) throws -> Cursor {
        guard text.utf8.count <= 1024, let data = Data(base64Encoded: text),
              let cursor = try? JSONDecoder().decode(Cursor.self, from: data),
              try cursor.text() == text else { throw Refusal.cursor }
        guard cursor.target == target, cursor.first == epochs.first else { throw Refusal.replaced }
        switch cursor.kind {
        case .at, .before: guard cursor.id != nil else { throw Refusal.cursor }
        case .archive: guard cursor.id == nil, cursor.part == nil else { throw Refusal.cursor }
        case .chunk: guard cursor.part != nil else { throw Refusal.cursor }
        }
        return cursor
    }

    private struct Row {
        let event: Event
        let bytes: Int
        let id: UUID
        let part: UUID?
    }

    private struct Page {
        let base: Event
        let limit: Int
        let maxBytes: Int
        let snapshot: Bool
        var rows: [Row] = []
        var bytes = 0
        var next: Cursor?
        var gap: ConversationChunk?

        mutating func take(_ message: Message, queued: Bool, part: UUID?, in history: AppChatHistory) throws -> Bool {
            guard let event = AppChatSocketServer.renderMessageEvent(message, queued: queued) else { return true }
            if rows.count < limit, bytes < maxBytes {
                let size = try AppChatWire.encode(event).count
                if bytes + size <= maxBytes || (!snapshot && rows.isEmpty) {
                    rows.append(Row(event: event, bytes: size, id: message.id, part: part))
                    bytes += size + 1
                    return true
                }
            }
            next = history.cursor(.at, id: message.id, part: part)
            return false
        }

        // Count the actual envelope too, including the cursor, commas and
        // JSON-lines delimiter. On overflow move the boundary one row back.
        mutating func finish(in history: AppChatHistory) throws -> Event {
            let key = snapshot ? "history" : "messages"
            while true {
                var event = base
                event[key] = [Event]()
                event["next"] = try next?.text()
                if let gap {
                    event["gap"] = ["start": gap.startDate.timeIntervalSince1970,
                                    "end": gap.endDate.timeIntervalSince1970]
                }
                let size = try AppChatWire.encode(event).count + max(0, bytes - 1) + 1
                if size <= maxBytes || rows.isEmpty || (!snapshot && rows.count == 1) {
                    event[key] = rows.reversed().map(\.event)
                    return event
                }
                let row = rows.removeLast()
                bytes -= row.bytes + 1
                next = history.cursor(.at, id: row.id, part: row.part)
                gap = nil
            }
        }
    }

    private func cursor(_ kind: Cursor.Kind, id: UUID? = nil, part: UUID? = nil) -> Cursor? {
        target.map { Cursor(target: $0, first: epochs.first, kind: kind, id: id, part: part) }
    }

    func hello(_ base: Event) throws -> Event {
        guard base["history_withheld"] == nil else { return base }
        var page = Page(base: base, limit: AppChatSocketServer.historySnapshotLimit,
                        maxBytes: 2 * 1024 * 1024, snapshot: true)
        var seek: Cursor?
        if try takeLive(&page, seek: &seek), target != nil {
            // Never make a management request wait for a raw chunk. Even
            // an unreadable index must leave the app a way to ask and retry.
            if (try? AppChatArchive.hasChunks(in: archive)) != false {
                if let oldest = messages.first ?? waiting.first {
                    page.next = cursor(.before, id: oldest.id)
                } else {
                    page.next = cursor(.archive)
                }
            }
        }
        return try page.finish(in: self)
    }

    private func takeLive(_ page: inout Page, seek: inout Cursor?) throws -> Bool {
        if seek?.kind == .archive || seek?.kind == .chunk { return true }
        // A failed transfer can leave a provisional history append. Its
        // queue entry is still the authoritative copy.
        let queuedSubmissions = Set(waiting.compactMap { $0.submission == nil ? nil : $0.id })
        for (list, queued) in [(waiting, true), (messages, false)] {
            for message in list.reversed() {
                if !queued && queuedSubmissions.contains(message.id) { continue }
                if let anchor = seek {
                    guard message.id == anchor.id else { continue }
                    seek = nil
                    if anchor.kind == .before { continue }
                }
                if try !page.take(message, queued: queued, part: nil, in: self) { return false }
            }
        }
        return true
    }

    func page(ref: String, cursor text: String?, limit: Int) throws -> Event {
        var seek = try text.map { try decode($0) }
        var page = Page(base: ["type": "history_page", "ref": ref], limit: min(limit, 60),
                        maxBytes: 512 * 1024, snapshot: false)
        if try takeLive(&page, seek: &seek) {
            let live = Set(messages.map(\.id)).union(waiting.map(\.id))
            var reader = try AppChatArchive(folder: archive, live: { live })
            // Publication is atomic but a retired child may disappear after
            // we read the index. Retry from the same boundary, without a lease.
            do {
                return try archived(reader, page: page, seek: seek, live: live)
            } catch AppChatArchive.Changed.index {
                reader = try AppChatArchive(folder: archive, live: { live })
                return try archived(reader, page: page, seek: seek, live: live)
            }
        }
        return try page.finish(in: self)
    }

    private func archived(_ reader: AppChatArchive, page initial: Page, seek: Cursor?,
                          live: Set<UUID>) throws -> Event {
        var page = initial
        var anchor = seek?.kind == .archive ? nil : seek
        let chunks = reader.chunks
        var start = chunks.startIndex
        if let anchor {
            if let part = anchor.part, let index = chunks.firstIndex(where: { $0.id == part }) {
                start = index
            } else if let id = anchor.id, let index = chunks.firstIndex(where: { $0.sourceMessageIDs?.contains(id) == true }) {
                start = index
            } else if anchor.kind == .chunk {
                throw Refusal.cursor
            }
        }
        for chunk in chunks[start...] {
            if Task.isCancelled { throw CancellationError() }
            let named = anchor?.part == chunk.id
            if anchor?.kind == .chunk { anchor = nil }
            guard let raw = try reader.read(chunk) else {
                if let id = anchor?.id, !named, chunk.sourceMessageIDs?.contains(id) != true { continue }
                // A gap separates this page from the older one. Never put
                // rows on both sides of a gap in the same response.
                if page.gap != nil {
                    page.next = cursor(.chunk, id: chunk.sourceMessageIDs?.first, part: chunk.id)
                    return try page.finish(in: self)
                }
                anchor = nil
                page.gap = chunk
                continue
            }
            for message in raw.reversed() where !live.contains(message.id) {
                if let current = anchor {
                    guard current.id == message.id else { continue }
                    anchor = nil
                    if current.kind == .before { continue }
                }
                if page.gap != nil {
                    guard AppChatSocketServer.renderMessageEvent(message, queued: false) != nil else { continue }
                    page.next = cursor(.at, id: message.id, part: chunk.id)
                    return try page.finish(in: self)
                }
                if try !page.take(message, queued: false, part: chunk.id, in: self) {
                    return try page.finish(in: self)
                }
            }
        }
        if anchor != nil { throw Refusal.cursor }
        return try page.finish(in: self)
    }
}
