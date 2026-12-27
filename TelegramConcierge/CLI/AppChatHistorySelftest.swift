import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

struct AppChatHistorySelftest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__app-chat-history-selftest",
        abstract: "Internal: verify the app chat history wire.",
        shouldDisplay: false
    )

    @Option(help: "The shared Mac chat JSON-lines fixture.")
    var fixture = "scripts/fixtures/app-chat-contract.jsonl"

    typealias Event = AppChatWire.Event
    typealias Rows = [Event]

    static func require(_ condition: Bool, _ label: String) throws {
        if !condition { throw ValidationError("✖ " + label) }
    }

    @MainActor func run() async throws {
        guard adaCLIVersion.hasSuffix("-dev") else { throw ValidationError("Needs a development build") }
        let root = URL(fileURLWithPath: "/tmp/ch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try SelftestFolders.use(root)
        setenv("TMPDIR", root.path + "/", 1)
        FileDescriptionsStore._testStoreURL = root.appendingPathComponent("descriptions.json")
        AdaCLI.prepareIO()
        StoragePaths.ensureRoots()
        try wireFixture(root)
        let roster = try MachineDirectory().prepare(wait: 0)
        let manager = ConversationManager()
        manager.runMode = .setup
        let server = AppChatSocketServer()
        server.start(manager: manager)
        defer { server.stop() }
        try await empty(roster)
        try await walk(manager, moving: false)
        try await walk(manager, moving: true)
        try await firstPart(manager)
        try await archiveFailures(manager)
        try await bounds(manager)
        try await replacements(manager, root: root)
        print("RESULT: PASS")
    }

    // Only one outstanding read per test connection. Blocking poll and
    // read must leave the actor that serves that same socket free to run.
    final class Peer: @unchecked Sendable {
        private var client: TestChatClient
        var hello = Event()
        var next: String? { hello["next"] as? String }
        var epochs: [String: Int] { hello["epochs"] as? [String: Int] ?? [:] }

        init() throws {
            guard let socket = TestChatClient.connect(path: AppChatSocketServer.socketURL.path)
            else { throw ValidationError("connect") }
            client = socket
        }

        deinit { client.closeConnection() }

        static func open() async throws -> Peer {
            let peer = try Peer()
            peer.hello = try await peer.read("hello")
            return peer
        }

        func send(_ event: Event) { client.sendLine(event) }

        func read(_ type: String, ref: String? = nil) async throws -> Event {
            let event = await Task.detached { [self] in
                client.readEvent(ofType: type, timeoutSeconds: 30) { ref == nil || $0["ref"] as? String == ref }
            }.value
            guard let event else { throw ValidationError("missing \(type) for \(ref ?? "-")") }
            return event
        }

        func request(cursor: String? = nil, epoch: Int? = nil, limit: Int = 60) -> Event {
            var event: Event = ["type": "history", "ref": "h", "limit": limit]
            event["epoch"] = epoch ?? epochs["last"]
            event["target"] = hello["target"]
            event["cursor"] = cursor
            return event
        }

        func page(_ cursor: String? = nil, epoch: Int? = nil, limit: Int = 60) async throws -> Event {
            send(request(cursor: cursor, epoch: epoch, limit: limit))
            return try await read("history_page", ref: "h")
        }

        func refusal(_ request: Event, _ code: String) async throws {
            send(request)
            let nack = try await read("nack", ref: "h")
            try AppChatHistorySelftest.require(nack["code"] as? String == code, "expected \(code), got \(nack)")
        }

        func reset() async throws {
            _ = try await read("history_reset")
            let closed = await Task.detached { [self] in
                guard client.buffer.isEmpty else { return false }
                var item = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
                var byte: UInt8 = 0
                return poll(&item, 1, 3000) > 0 && recv(client.fd, &byte, 1, 0) == 0
            }.value
            try AppChatHistorySelftest.require(closed, "reset must be followed by EOF")
        }

        func overlappingPages() async throws -> (Event, Event) {
            // Either reply can be enqueued first.
            let replies = await Task.detached { [self] in
                var page: Event?
                var busy: Event?
                let deadline = Date().addingTimeInterval(15)
                while page == nil || busy == nil {
                    if let newline = client.buffer.firstIndex(of: 10) {
                        let data = client.buffer.subdata(in: client.buffer.startIndex..<newline)
                        client.buffer.removeSubrange(client.buffer.startIndex...newline)
                        let event = (try? JSONSerialization.jsonObject(with: data)) as? Event
                        if event?["type"] as? String == "history_page" { page = event }
                        if event?["ref"] as? String == "overlap" { busy = event }
                        continue
                    }
                    var item = pollfd(fd: client.fd, events: Int16(POLLIN), revents: 0)
                    guard Date() < deadline, poll(&item, 1, 15000) > 0 else { break }
                    var bytes = [UInt8](repeating: 0, count: 65536)
                    let count = recv(client.fd, &bytes, 65536, 0)
                    guard count > 0 else { break }
                    client.buffer.append(contentsOf: bytes.prefix(count))
                }
                return (page, busy)
            }.value
            guard let page = replies.0, let busy = replies.1 else { throw ValidationError("missing overlapping replies") }
            return (page, busy)
        }

        func noMessages() async throws {
            let quiet = await Task.detached { [self] in
                client.readEvent(ofType: "message", timeoutSeconds: 0.25) == nil
            }.value
            try AppChatHistorySelftest.require(quiet, "live or private message escaped during replacement")
        }
    }

    var folder: URL { StoragePaths.dataRoot.appendingPathComponent("archive", isDirectory: true) }
    var index: URL { folder.appendingPathComponent("chunk_index.json") }

    func clearArchive() throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    func chunk(_ messages: [Message], in directory: URL, merged: Bool = false) throws -> ConversationChunk {
        try PrivateStorage.ensureDirectory(directory)
        let id = UUID()
        let name = id.uuidString + ".json"
        try PrivateStorage.writeAtomically(JSONEncoder().encode(messages), to: directory.appendingPathComponent(name))
        return ConversationChunk(id: id, type: merged ? .consolidated : .temporary,
                                 startDate: messages[0].timestamp, endDate: messages[messages.count - 1].timestamp,
                                 tokenCount: 1, messageCount: messages.count, summary: "",
                                 rawContentFileName: name, sourceMessageIDs: messages.reversed().map(\.id))
    }

    func publish(_ chunks: [ConversationChunk], in directory: URL) throws {
        let data = try JSONEncoder().encode(ChunkIndex(chunks: chunks, historicalMetaSummaries: []))
        try PrivateStorage.writeAtomically(data, to: directory.appendingPathComponent("chunk_index.json"))
    }

    func message(_ number: Int) -> Message {
        Message(role: number.isMultiple(of: 2) ? .user : .assistant, content: String(number),
                timestamp: Date(timeIntervalSince1970: Double(number)))
    }

    func ids(_ event: Event, key: String = "messages") throws -> [String] {
        guard let rows = event[key] as? Rows else { throw ValidationError("missing \(key)") }
        return rows.map { $0["id"] as? String ?? "missing id" }
    }

    func empty(_ roster: MachineDirectory.Roster) async throws {
        let peer = try await Peer.open()
        let hello = peer.hello
        let target = hello["target"] as? [String: String]
        try Self.require(target?["profile"] == "default" && target?["generation"] == roster.members.first?.generation
                         && !AssistantRegistry.exists(), "solo identity without a registry")
        try Self.require(hello["chat"] as? Int == 1 && peer.epochs == ["first": 0, "last": 0], "initial epochs")
        let page = try await peer.page()
        try Self.require(try ids(hello, key: "history").isEmpty && peer.next == nil, "empty hello")
        try Self.require(try ids(page).isEmpty && page["next"] == nil, "empty history")
        try await peer.refusal(peer.request(cursor: "invented"), "cursor")
        try await peer.refusal(peer.request(epoch: 1), "replaced")
        try await peer.refusal(peer.request(limit: 0), "malformed")
        var wrong = peer.request()
        wrong["target"] = ["profile": "work", "generation": UUID().uuidString.lowercased()]
        try await peer.refusal(wrong, "replaced")
        print("✔ empty conversation, identity and request checks")
    }

    @MainActor func walk(_ manager: ConversationManager, moving: Bool) async throws {
        try clearArchive()
        let all = (0..<5000).map(message)
        var chunks = [ConversationChunk]()
        for start in stride(from: 0, to: 4600, by: 400) {
            chunks.append(try chunk(Array(all[start..<min(start + 400, 4600)]), in: folder))
        }
        try publish(Array(chunks.reversed()), in: folder)
        // The last published hundred are still live.
        manager.messages = Array(all[4500...])
        manager.pendingMidTurnMessages = []
        let peer = try await Peer.open()
        var seen = try ids(peer.hello, key: "history")
        try Self.require(seen == all.suffix(200).map { $0.id.uuidString }, "newest 200 in chronological order")
        var next = peer.next
        var pages = 0
        while let cursor = next {
            let page = try await peer.page(cursor, limit: 100)
            let rows = try ids(page)
            try Self.require(!rows.isEmpty && rows.count <= 60 && page["gap"] == nil, "page size and continuity")
            seen.insert(contentsOf: rows, at: 0)
            next = page["next"] as? String
            pages += 1
            try Self.require(pages <= 81 && next != cursor, "cursor advances")
            if moving {
                manager.messages.append(message(5000 + pages))
                if pages == 1 {
                    chunks.append(try chunk(Array(all[4600..<4900]), in: folder))
                    try publish(chunks, in: folder)
                    manager.messages.removeFirst(400)
                }
                if pages == 2 {
                    let retired = Array(chunks.suffix(2))
                    chunks.removeLast(2)
                    chunks.append(try chunk(Array(all[4400..<4900]), in: folder, merged: true))
                    try publish(chunks, in: folder)
                    for old in retired { try FileManager.default.removeItem(at: folder.appendingPathComponent(old.rawContentFileName)) }
                }
            }
        }
        try Self.require(seen == all.map { $0.id.uuidString }, "5,000 IDs exactly once, moving=\(moving)")
        print("✔ 5,000 messages in order, moving=\(moving)")
    }
}

extension AppChatHistorySelftest {
    /// Before the first part has its summary there is no index, and that is
    /// no damage: the whole conversation is still there.
    @MainActor func firstPart(_ manager: ConversationManager) async throws {
        try clearArchive()
        try PrivateStorage.ensureDirectory(folder)
        let all = (1...300).map(message)
        manager.messages = all
        func whole(_ why: String) async throws {
            let peer = try await Peer.open()
            var seen = try ids(peer.hello, key: "history"), next = peer.next, pages = 0
            while let cursor = next {
                let page = try await peer.page(cursor)
                seen.insert(contentsOf: try ids(page), at: 0)
                next = page["next"] as? String
                pages += 1
                try Self.require(pages < 10, "\(why): no end")
            }
            try Self.require(seen == all.map { $0.id.uuidString }, "\(why): not the whole conversation")
        }
        for name in ["pending_chunks.json", "pending_meta_summaries.json", "pending_context_extractions.json"] {
            try PrivateStorage.writeAtomically(Data("{}".utf8), to: folder.appendingPathComponent(name))
        }
        try await whole("a summary that failed")
        let part = try chunk(Array(all[..<100]), in: folder)
        let text = folder.appendingPathComponent(part.id.uuidString + ".txt")
        try await whole("a part without its text")
        try PrivateStorage.writeAtomically(Data("text".utf8), to: text)
        try await whole("a part that waits for its summary")
        // Its messages have left the conversation, so the index that named it is lost.
        // The newest pages don't need the archive. The one that reaches it is refused.
        manager.messages = Array(all[1...])
        let peer = try await Peer.open()
        let page = try await peer.page(peer.next)
        guard let last = page["next"] as? String else { throw ValidationError("the live messages ended too early") }
        try await peer.refusal(peer.request(cursor: last), "unavailable")
        manager.messages = all
        try FileManager.default.removeItem(at: folder.appendingPathComponent(part.rawContentFileName))
        try await peer.refusal(peer.request(cursor: last), "unavailable")
        print("✔ the conversation is complete before the first archived part")
    }

    @MainActor func archiveFailures(_ manager: ConversationManager) async throws {
        manager.messages = []
        try clearArchive()
        let old = message(1)
        let newest = message(5)
        let good = try chunk([old], in: folder)
        let broken = try chunk([message(2), message(3)], in: folder)
        let invisible = Message(role: .user, content: "trigger", timestamp: Date(timeIntervalSince1970: 4), kind: .emailArrived)
        let hidden = try chunk([invisible], in: folder)
        let last = try chunk([newest], in: folder)
        let missing = try await Peer.open()
        try Self.require(missing.next != nil, "missing index must leave a retry")
        try await missing.refusal(missing.request(cursor: missing.next), "unavailable")
        try PrivateStorage.writeAtomically(Data("{}".utf8), to: index)
        try await missing.refusal(missing.request(), "unavailable")
        try publish([good, broken, hidden, last], in: folder)
        let badFile = folder.appendingPathComponent(broken.rawContentFileName)
        try PrivateStorage.writeAtomically(Data("damaged".utf8), to: badFile)
        let peer = try await Peer.open()
        try Self.require(try ids(peer.hello, key: "history").isEmpty && peer.next != nil, "archive only")
        let page = try await peer.page(peer.next)
        let gap = page["gap"] as? [String: Double]
        try Self.require(try ids(page) == [newest.id.uuidString] && gap == ["start": 2, "end": 3], "dated gap")
        guard let next = page["next"] as? String else { throw ValidationError("gap dropped older rows") }
        let end = try await peer.page(next)
        try Self.require(try ids(end) == [old.id.uuidString] && end["next"] == nil, "continued past gap")
        try Self.require(try Data(contentsOf: badFile) == Data("damaged".utf8), "reader changed a raw file")
        print("✔ missing and damaged indexes, archived-only history, invisible chunk and dated gap")
    }

    @MainActor func bounds(_ manager: ConversationManager) async throws {
        try clearArchive()
        manager.messages = [message(0)]
        manager.pendingMidTurnMessages = (1...225).map { Message(role: .user, content: String($0)) }
        let peer = try await Peer.open()
        let hello = peer.hello
        let rows = hello["history"] as? Rows ?? []
        try Self.require(rows.count == 200 && rows.first?["text"] as? String == "26"
                         && rows.last?["text"] as? String == "225" && rows.allSatisfy { $0["queued"] as? Bool == true },
                         "waiting suffix")
        let media = manager.mediaDirectoryPaths
        try Self.require(hello["protocol"] as? Int == 1 && hello["version"] as? String == adaCLIVersion
                         && hello["images_dir"] as? String == media.images && hello["documents_dir"] as? String == media.documents,
                         "legacy hello version and media paths")
        try Self.require(hello["privacy"] as? Bool == false && hello["history_withheld"] == nil
                         && hello["turn_active"] as? Bool == false && hello["status"] as? String == manager.statusMessage,
                         "legacy hello state")
        let tail = try await peer.page(peer.next)
        let older = tail["messages"] as? Rows ?? []
        try Self.require(older.count == 26 && older.first?["queued"] as? Bool == false
                         && older.last?["text"] as? String == "25" && tail["next"] == nil, "waiting continuation")
        let foreign = AppChatTarget(profile: "work", generation: UUID().uuidString.lowercased())
        let cursor = AppChatHistory.Cursor(target: foreign, first: 0, kind: .at, id: manager.messages[0].id, part: nil)
        try await peer.refusal(peer.request(cursor: cursor.text()), "replaced")
        manager.isPrivacyModeEnabled = true
        try await peer.refusal(peer.request(), "privacy")
        let privatePeer = try await Peer.open()
        try Self.require(try ids(privatePeer.hello, key: "history").isEmpty && privatePeer.next == nil
                         && privatePeer.hello["history_withheld"] as? Bool == true, "private hello")
        manager.isPrivacyModeEnabled = false
        manager.pendingMidTurnMessages = []
        try await oversized(manager)
        print("✔ privacy, waiting messages, legacy fields, byte limits and slow reader")
    }

    @MainActor func oversized(_ manager: ConversationManager) async throws {
        let huge = Message(role: .user, content: String(repeating: "x", count: 2 * 1024 * 1024))
        let medium = "text" + String(repeating: "\n", count: 140_000)
        manager.messages = [message(0), Message(role: .assistant, content: medium),
                            Message(role: .user, content: medium), huge, message(4)]
        let peer = try await Peer.open()
        try Self.require(try ids(peer.hello, key: "history").count == 1 && peer.next != nil, "2 MB boundary")
        try Self.require(try AppChatWire.encode(peer.hello).count + 1 <= 2 * 1024 * 1024, "encoded hello bytes")
        let large = try await peer.page(peer.next)
        try Self.require(try ids(large) == [huge.id.uuidString], "one oversized message")
        let page = try await peer.page(large["next"] as? String)
        try Self.require(try ids(page).count == 1 && page["next"] != nil, "escaped bytes count toward page limit")
        try Self.require(try AppChatWire.encode(page).count + 1 <= 512 * 1024, "encoded page bytes")

        // Leave an oversized reply stuck in the other connection's socket.
        let slow = try await Peer.open()
        slow.send(slow.request(cursor: slow.next))
        // The second request cannot start another page while the first
        // is decoding or still blocked on the wire.
        var second = slow.request()
        second["ref"] = "overlap"
        slow.send(second)
        try await Task.sleep(nanoseconds: 100_000_000)
        manager.isPolling = true
        defer { manager.isPolling = false }
        let start = DispatchTime.now().uptimeNanoseconds
        peer.send(["type": "send", "ref": "fast", "text": "still responsive"])
        _ = try await peer.read("ack", ref: "fast")
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        try Self.require(elapsed < 5_000_000_000 && manager.messages.contains { $0.content == "still responsive" },
                         "setup message accepted while another client stalls (\(elapsed / 1_000_000) ms)")
        let (delayed, busy) = try await slow.overlappingPages()
        try Self.require(busy["code"] as? String == "busy", "one page at a time")
        try Self.require(try ids(delayed) == [huge.id.uuidString], "slow reader received its page")

        // A client that never reads must not hold up the switch to privacy,
        // which happens on the assistant's own actor, nor anybody's greeting.
        let stuck = try await Peer.open()
        stuck.send(stuck.request(cursor: stuck.next))
        try await Task.sleep(nanoseconds: 300_000_000)
        let before = DispatchTime.now().uptimeNanoseconds
        manager.isPrivacyModeEnabled = true
        manager.isPrivacyModeEnabled = false
        _ = try await Peer.open()
        let waited = DispatchTime.now().uptimeNanoseconds - before
        try Self.require(waited < 2_000_000_000, "a client that reads nothing holds up the others (\(waited / 1_000_000) ms)")
        withExtendedLifetime(stuck) {}
    }

    @MainActor func replacements(_ manager: ConversationManager, root: URL) async throws {
        let emptyBackup = root.appendingPathComponent("no-archive.mind")
        let fullBackup = root.appendingPathComponent("with-archive.mind")
        manager.messages = [message(10)]
        try Self.require(manager.saveConversation(), "save no-archive history")
        try clearArchive()
        try await MindExportService.shared.exportMind(to: emptyBackup)
        let past = try chunk([message(11)], in: folder)
        try publish([past], in: folder)
        manager.messages = [message(12)]
        try Self.require(manager.saveConversation(), "save archived history")
        try await MindExportService.shared.exportMind(to: fullBackup)
        await manager.archiveService.reloadFromDisk()
        manager.pendingMidTurnMessages = [Message(role: .user, content: "13")]
        try Self.require(manager.persistPendingMidTurnQueue(), "save waiting message")

        let initial = try await Peer.open()
        guard let old = initial.next else { throw ValidationError("archive cursor") }
        try await abortTwice(manager, backup: emptyBackup, cursor: old)
        let oldPeer = try await Peer.open()
        let outcome = await manager.performMindImport(from: emptyBackup)
        try await oldPeer.reset()
        let plain = try await Peer.open()
        try Self.require(plain.epochs == ["first": 3, "last": 3], "committed import: \(outcome)")
        try await plain.refusal(plain.request(cursor: old), "replaced")
        try await plain.refusal(plain.request(epoch: 0), "replaced")
        try Self.require(plain.next == nil && (plain.hello["history"] as? Rows)?.first?["text"] as? String == "10",
                         "no stale archive in new hello")
        let only = try await plain.page()
        let serviceChunks = await manager.archiveService.getAllChunks()
        try Self.require(try ids(only).count == 1 && only["next"] == nil && serviceChunks.isEmpty,
                         "empty archive after import")
        try Self.require(manager.pendingMidTurnMessages.isEmpty && !FileManager.default.fileExists(atPath: manager.pendingMidTurnFileURL.path),
                         "old waiting messages gone from memory and disk")
        _ = await manager.performMindImport(from: fullBackup)
        try await plain.reset()
        let restored = try await Peer.open()
        let both = try await restored.page()
        let texts = (both["messages"] as? Rows)?.compactMap { $0["text"] as? String }
        try Self.require(texts == ["11", "12"] && restored.epochs == ["first": 4, "last": 4], "import with archive")
        try await failedMarker(manager, requester: restored)
        let retry = try await Peer.open()
        try await wipe(manager, requester: retry)
        try await damagedRecord(manager)
        print("✔ repeated aborts, both import directions, wipe, reset and disconnect")
    }

    @MainActor func abortTwice(_ manager: ConversationManager, backup: URL, cursor: String) async throws {
        for last in 1...2 {
            let client = try await Peer.open()
            ParallelSessionStore.fsyncDirectoryForTesting = { _ in throw CocoaError(.fileWriteUnknown) }
            let outcome = await manager.performMindImport(from: backup)
            ParallelSessionStore.fsyncDirectoryForTesting = nil
            guard case .failedBeforeApply = outcome else { throw ValidationError("expected abort, got \(outcome)") }
            try await client.reset()
            let again = try await Peer.open()
            try Self.require(again.epochs == ["first": 0, "last": last], "old epoch remains valid")
            let page = try await again.page(cursor, epoch: 0)
            try Self.require((page["messages"] as? Rows)?.first?["text"] as? String == "11", "old cursor after abort")
            try Self.require((again.hello["history"] as? Rows)?.last?["text"] as? String == "13", "waiting message survived")
        }
    }

    @MainActor func failedMarker(_ manager: ConversationManager, requester: Peer) async throws {
        guard let cursor = requester.next else { throw ValidationError("pre-abort cursor") }
        PrivateStorage.failPostRenameBarrierForTesting = { path in
            URL(fileURLWithPath: path).lastPathComponent == ReplacementEpoch.fileName
        }
        let failure = await manager.deleteAllMemory()
        PrivateStorage.failPostRenameBarrierForTesting = nil
        try Self.require(failure.first?.hasPrefix("ABORTED:") == true, "failed marker must abort")
        try await requester.reset()
        let after = try await Peer.open()
        try Self.require(after.epochs == ["first": 4, "last": 5], "post-rename abort preserves the first epoch")
        let page = try await after.page(cursor, epoch: 4)
        try Self.require((page["messages"] as? Rows)?.first?["text"] as? String == "11", "post-rename cursor")
    }

    @MainActor func wipe(_ manager: ConversationManager, requester: Peer) async throws {
        guard let old = requester.next else { throw ValidationError("no pre-wipe cursor") }
        let observer = try await Peer.open()
        manager.isPrivacyModeEnabled = true
        manager.messages.append(message(14))
        var checked = false
        ConversationManager.wipeAfterPhoneCommitForTesting = {
            do {
                let during = try await Peer.open()
                let epochs = during.hello["epochs"] as? Event
                try Self.require(epochs?["unsettled"] as? Bool == true && during.next == nil, "wipe unsettled")
                try Self.require(try ids(during.hello, key: "history").isEmpty, "no snapshot during wipe")
                manager.isPrivacyModeEnabled = false
                manager.messages.append(message(15))
                try await during.refusal(observer.request(), "unavailable")
                try await observer.noMessages()
                checked = true
            } catch { print("✖ \(error)") }
        }
        defer { ConversationManager.wipeAfterPhoneCommitForTesting = nil }
        requester.send(["type": "command", "line": "/deleteuserdata CONFIRM", "ref": "wipe"])
        let answer = try await requester.read("command_result", ref: "wipe")
        try Self.require(checked && answer["handled"] as? Bool == true, "wipe answer: \(answer)")
        try await requester.reset()
        try await observer.reset()
        let after = try await Peer.open()
        try Self.require(after.epochs == ["first": 6, "last": 6], "wipe advances both numbers")
        try Self.require(try ids(after.hello, key: "history").isEmpty && after.next == nil, "wipe leaves no history")
        try await after.refusal(after.request(cursor: old), "replaced")
        try await after.refusal(after.request(epoch: 5), "replaced")
    }

    @MainActor func damagedRecord(_ manager: ConversationManager) async throws {
        manager.messages.append(message(16))
        let record = StoragePaths.dataRoot.appendingPathComponent("chat-epochs.json")
        try PrivateStorage.writeAtomically(Data("{".utf8), to: record)
        let damaged = try await Peer.open()
        try Self.require((damaged.hello["epochs"] as? Event)?["unsettled"] as? Bool == true, "damaged record hides the chat")
        try Self.require(try ids(damaged.hello, key: "history").isEmpty, "no snapshot beside a damaged record")
        let failures = await manager.deleteAllMemory()
        try Self.require(failures.first?.hasPrefix("ABORTED:") != true, "a damaged record must not stop a deletion: \(failures)")
        try await damaged.reset()
        let after = try await Peer.open()
        try Self.require(after.epochs == ["first": 7, "last": 7], "a deletion settles a damaged record")
        try Self.require(try ids(after.hello, key: "history").isEmpty, "the deletion beside a damaged record leaves no history")
    }
}

extension AppChatHistorySelftest {
    func wireFixture(_ root: URL) throws {
        let directory = root.appendingPathComponent("fixture-archive")
        let target = AppChatTarget(profile: "default", generation: "11111111-1111-4111-8111-111111111111")
        let epochs = ChatEpochs(first: 4, last: 6)
        let id = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let a = Message(id: id, role: .user, content: "Hello", timestamp: Date(timeIntervalSince1970: 10))
        let b = Message(id: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!, role: .assistant,
                        content: "Ciao", timestamp: Date(timeIntervalSince1970: 20))
        func history(_ messages: [Message], waiting: [Message] = []) -> AppChatHistory {
            AppChatHistory(target: target, epochs: epochs, messages: messages, waiting: waiting, archive: directory)
        }
        func base(_ epochs: ChatEpochs) -> Event {
            AppChatWire.hello(version: "0.2.88", images: "/images", documents: "/documents", privacy: false,
                              active: false, status: "Ready", target: target, epochs: epochs, phone: true)
        }
        var events = [Event]()
        events.append(try history([a, b]).hello(base(epochs)))
        var large = a
        large.content = String(repeating: "x", count: 2 * 1024 * 1024)
        let waiting = Message(id: b.id, role: .user, content: b.content, timestamp: b.timestamp)
        events.append(try history([large], waiting: [waiting]).hello(base(epochs)))
        events.append(try history([]).hello(base(ChatEpochs(first: 4, last: 7, unsettled: true))))
        events.append(try history([a, b]).page(ref: "h", cursor: nil, limit: 1))
        events.append(try history([a]).page(ref: "h", cursor: nil, limit: 1))
        let missing = try chunk([a, b], in: directory)
        try publish([missing], in: directory)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(missing.rawContentFileName))
        events.append(try history([]).page(ref: "h", cursor: nil, limit: 1))
        events.append(AppChatWire.reset)
        for refusal in AppChatWire.Refusal.allCases {
            events.append(refusal.event("h", language: "en"))
        }
        for state in [AppChatSubmit.State.conversation, .queued, .held] {
            events.append(AppChatSubmit.Result.stored(state).event(ref: "r1", id: id.uuidString, language: "en"))
            events.append(AppChatSubmit.Result.already(state).event(ref: "r1", id: id.uuidString, language: "en"))
        }
        for reason in AppChatSubmit.Failure.allCases {
            let failure = AppChatSubmit.Result.failed(reason, file: reason == .file ? 0 : nil)
            events.append(failure.event(ref: "r1", id: id.uuidString, language: "en"))
        }
        events.append(AppChatTranscribe.Result.transcript("Hello").event(ref: "r1", id: id.uuidString, language: "en"))
        for code in AppChatTranscribe.Code.allCases {
            let refused = AppChatTranscribe.Result.refused(code, charged: [.failed, .empty, .disk].contains(code))
            events.append(refused.event(ref: "r1", id: id.uuidString, language: "en"))
        }
        var sent = b
        sent.sentFiles = [.init(name: "photo.png", storedName: "ada-1.png", size: 3, mimeType: "image/png", caption: nil),
                          .init(name: "report.pdf", storedName: "report.pdf", size: 5, mimeType: "application/pdf", caption: "The report")]
        guard var live = AppChatSocketServer.renderMessageEvent(sent, queued: false) else { throw ExitCode(2) }
        live["for"] = "app"
        events.append(live)
        var spoken = a
        spoken.voice = true
        guard let recording = AppChatSocketServer.renderMessageEvent(spoken, queued: false) else { throw ExitCode(2) }
        events.append(recording)
        var bytes = Data()
        for event in events {
            bytes.append(try AppChatWire.encode(event))
            bytes.append(0x0A)
        }
        let output = root.appendingPathComponent("app-chat-contract.jsonl")
        try PrivateStorage.writeAtomically(bytes, to: output)
        let expected = try Data(contentsOf: URL(fileURLWithPath: fixture))
        guard try Data(contentsOf: output) == expected else {
            print(String(decoding: bytes, as: UTF8.self))
            throw ValidationError("Chat wire differs from \(fixture)")
        }
        print("✔ exact shared history, submit and transcribe wire")
    }
}
