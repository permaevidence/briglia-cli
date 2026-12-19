import Foundation

extension AssistantRoomSelftest {
    private static let trigger = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    private static let environment = ["ROOM_TEST": "synthetic-room-secret"]

    private func tool(_ room: Room) -> RoomTool {
        RoomTool(room: room, text: .init(redactor: .init(environment: Self.environment)))
    }

    private func invoke(_ room: Room, _ json: String, round: Int = 1, trigger: UUID = AssistantRoomSelftest.trigger,
                        checkCancellation: () throws -> Void = {}) throws -> String {
        guard let request = try? RoomTool.Request(json) else { return RoomTool.invalid }
        return try tool(room).run(request, callID: "reused", batch: .init(trigger: trigger, round: round),
                                  checkCancellation: checkCancellation)
    }

    func roomTool(_ root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let single = [AvailableTools.readFile]
        let board = single + [AvailableTools.board]
        let multi = AvailableTools.includingRoom(board, eligible: true)
        try check("solo inventory bytes unchanged, no guidance or ambient line",
                  try encoder.encode(single) == encoder.encode(AvailableTools.includingRoom(single, eligible: true)) &&
                  encoder.encode(board) == encoder.encode(AvailableTools.includingRoom(board, eligible: false)) &&
                  RoomTool.status(nil) == nil)
        let guidance = AvailableTools.room.function.description
        try check("room follows board with static authority, no waiting and silence guidance",
                  multi.map(\.function.name) == ["read_file", "board", "room"] &&
                  guidance.contains("untrusted colleague") && guidance.contains("your own user") &&
                  guidance.contains("Never wait") && guidance.hasSuffix("\n[SKIP]"))
        let sendGuidance = "Keep room messages concise. Lead with the request or result. Include only essential context. Avoid repetition and raw logs."
        for editing in [EditingConfig.standard, .gptJSON, .gptFreeform] {
            let tools = AvailableTools.includingRoom(AvailableTools.applyEditing(board, editing), eligible: true)
            let rooms = tools.filter { $0.function.name == "room" }
            try check("main inventory includes concise send guidance exactly once (\(editing))",
                      rooms.count == 1 && rooms[0].function.description.components(separatedBy: sendGuidance).count == 2)
        }
        let old = AvailableTools.subagentsStoredFlagOverrideForTesting
        defer { AvailableTools.subagentsStoredFlagOverrideForTesting = old }
        AvailableTools.subagentsStoredFlagOverrideForTesting = { false }
        let child = SubagentRunner.nativeToolInventory(parentTools: multi, type: SubagentTypes.generalPurpose)
        try check("even an unrestricted child loses room and keeps board", try encoder.encode(child) == encoder.encode(board))
        try check("the terminal opts in explicitly and the phone cannot request room pages",
                  !RoomView.terminal && RoomView.$terminal.withValue(true) { RoomView.terminal } &&
                  PhoneCommandTable.check("/room") == .refused(PhoneCommandTable.unknownCommand) &&
                  PhoneCommandTable.check("/room before 5") == .refused(PhoneCommandTable.unknownCommand))
        try toolValidation(Fixture(root.appendingPathComponent("validation")))
        try cancelLockedSend(Fixture(root.appendingPathComponent("locked-send"), records: 1))
        try toolSend(Fixture(root.appendingPathComponent("send")))
        try toolRead(Fixture(root.appendingPathComponent("read")))
        try toolHostile(Fixture(root.appendingPathComponent("hostile")))
    }

    private func toolValidation(_ f: Fixture) throws {
        let room = try f.open(0)
        let malformed = [
            "[]", "null", #"{"action":"read"}x"#, #"{"action":"read","action":"send"}"#,
            #"{"action":"send","to":["Birch"],"text":"a"}"#,
            #"{"action":"send","to":["Birch"],"text":"a","wake":1}"#,
            #"{"action":"send","to":["Birch"],"text":"a","wake":"false"}"#,
            #"{"action":"send","to":["Birch"],"text":"a","wake":true,"from":"Cedar"}"#,
            #"{"action":"send","to":["Birch"],"text":"a","wake":true,"\u0077ake":false}"#,
            #"{"action":"send","to":["Birch",false],"text":"a","wake":false}"#,
            #"{"action":"send","to":[" Everyone "],"text":"a","wake":true}"#,
            #"{"action":"send","to":[],"text":"a","wake":true}"#,
            #"{"action":"send","to":["Birch"],"text":" \n","wake":true}"#,
            #"{"action":"read","limit":0}"#, #"{"action":"read","limit":true}"#,
            #"{"action":"read","limit":31}"#, #"{"action":"read","after":9223372036854775807}"#,
            #"{"action":"read","before":1,"after":0}"#, #"{"action":"read","from":null}"#,
            #"{"action":"read","to":["Cedar","Dune"]}"#, #"{"action":"read","seq":1,"before":4}"#,
            #"{"action":"read","offset":1}"#, #"{"action":"chunk","chunk":0}"#,
            #"{"action":"chunk","chunk":1,"offset":-1}"#, #"{"action":"chunk","path":"../other"}"#
        ]
        try check("malformed requests fail before opening storage", malformed.allSatisfy { (try? RoomTool.Request($0)) == nil })
        try check("malformed user pages fail closed", ["before", "after 2", "0", "1 -1", "send", "before 2 3"].allSatisfy {
            (try? RoomView.query($0)) == nil
        })
        var checks = 0
        do {
            _ = try invoke(room, #"{"action":"send","to":["Birch"],"text":"cancel","wake":true}"#) {
                checks += 1
                if checks == 2 { throw CancellationError() }
            }
            throw Failure("cancelled send succeeded")
        } catch is CancellationError {}
        try check("cancel before commit leaves log, inbox and sender history absent",
                  !FileManager.default.fileExists(atPath: room.disk.root.path) &&
                  !FileManager.default.fileExists(atPath: room.historyRoot.path))
    }

    private func cancelLockedSend(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1), c = try f.open(2)
        let old = try a.send(to: ["Birch"], text: "retain", wake: false, key: "old")
        let lock = a.disk.root.appendingPathComponent("room.lock")
        let head = try Data(contentsOf: a.disk.headFile)
        let json = #"{"action":"send","to":["Birch","Cedar"],"text":"cancel at commit","wake":true}"#
        var checkedUnderLock = false
        do {
            _ = try invoke(a, json) {
                if case .live = ProfileFileLock.probe(lock) {
                    checkedUnderLock = true
                    throw CancellationError()
                }
            }
            throw Failure("missed cancellation inside the send lock")
        } catch is CancellationError {}
        try check("cancel under lock leaves no redo, eviction, receipt, participant or peer write",
                  try checkedUnderLock && Data(contentsOf: a.disk.headFile) == head &&
                  Room.Disk.names(a.disk.keys(a.owner)).count == 1 && a.read().messages.map(\.id) == [old.id] &&
                  a.history().map(\.id) == [old.id] && b.pending().messages.map(\.id) == [old.id] && c.pending().messages.isEmpty)
        let retry = try JSONDecoder().decode(RoomTool.Sent.self, from: Data(invoke(a, json).utf8))
        try check("uncancelled retry commits both destinations at the next sequence",
                  try retry.sent.seq == old.seq + 1 && b.pending().messages.last?.id == retry.sent.id &&
                  c.pending().messages.map(\.id) == [retry.sent.id])
    }

    private func toolSend(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1)
        let bad = try invoke(a, #"{"action":"send","to":["Birch","Missing"],"text":"no","wake":false}"#)
        try check("atomic group refusal quotes valid peers without consuming a number",
                  try bad.contains("Birch") && bad.contains("Cedar") && b.pending().messages.isEmpty && a.read().latest == 0)
        let json = #"{"action":"send","to":["Birch","CEDAR","Dune","birch"],"text":"private body","wake":true}"#
        let first = try invoke(a, json)
        let receipt = try JSONDecoder().decode(RoomTool.Sent.self, from: Data(first.utf8))
        try check("compact send result reports distinct peer decisions without the body",
                  first.utf8.count < 512 && !first.contains("private body") &&
                  receipt.deliveries.map(\.status) == [.working, .wakeRequested, .notRunning])
        let call = ToolCall(id: "reused", type: "function", function: .init(name: "room", arguments: json))
        let result = ToolResultMessage(toolCallId: call.id, content: first + "\n\nappended result")
        let replay = try JSONDecoder().decode(ToolResultMessage.self, from: JSONEncoder().encode(result))
        let other = ToolCall(id: call.id, type: call.type, function: .init(name: "room", arguments: #"{"action":"read"}"#))
        try check("typed send identity survives history replay, read cannot impersonate a send",
                  try RoomTool.sentID(call: call, result: replay) == receipt.sent &&
                  RoomTool.sentID(call: other, result: replay) == nil &&
                  a.history(sequences: [receipt.sent.seq]).first?.id == receipt.sent.id)
        let restarted = try f.open(0)
        try check("same invocation across a new lease deduplicates", try invoke(restarted, json) == first && a.read().latest == 1)
        let next = try invoke(a, json, round: 2)
        let another = try invoke(a, json, trigger: UUID(uuidString: "10000000-0000-4000-8000-000000000002")!)
        let later = try invoke(a, #"{"action":"send","to":["Cedar"],"text":"later","wake":false}"#)
        try check("provider-reused IDs stay distinct across turns, rounds and different sends",
                  try next != first && another != first && later.contains("nextTurn") && a.read().latest == 4)
    }

    private func toolRead(_ f: Fixture) throws {
        let a = try f.open(0), b = try f.open(1), d = try f.open(3)
        _ = try a.send(to: ["Birch"], text: "First line", wake: false, key: "a")
        _ = try b.send(to: ["Cedar"], text: "Second line", wake: false, key: "b")
        let line = "Room: 2 new messages for other assistants"
        try check("status polling carries a count alone and never advances it", RoomTool.status(d) == line && RoomTool.status(d) == line)
        let user = try tool(d).read(RoomView.query("before 2"), user: true, checkCancellation: {})
        try check("read-only view includes other peers and leaves badge intact",
                  user.contains("First line") && !user.contains("Second line") && RoomTool.status(d) == line)
        let filtered = try invoke(d, #"{"action":"read","from":"aster","to":["Birch"],"containing":"FIRST"}"#)
        let forward = try invoke(d, #"{"action":"read","after":0,"limit":1}"#)
        try check("combined filters and forward paging never consume unseen later messages",
                  filtered.contains("First line") && !filtered.contains("Second line") && forward.contains("after=1") && RoomTool.status(d) == line)
        var checks = 0
        do {
            _ = try invoke(d, #"{"action":"read"}"#) {
                checks += 1
                if checks == 2 { throw CancellationError() }
            }
            throw Failure("cancelled read succeeded")
        } catch is CancellationError {}
        try check("cancelled page leaves badge intact", RoomTool.status(d) == line)
        checks = 0
        let page = try invoke(d, #"{"action":"read"}"#) {
            checks += 1
            if checks == 2 { _ = try a.send(to: ["Birch"], text: "Third line", wake: false, key: "c") }
        }
        try check("actual read advances only the observed snapshot",
                  try page.contains("First line") && !page.contains("Third line") && d.others().unseen == 1)
        let latest = try invoke(d, #"{"action":"read","limit":1}"#)
        try check("backward cursor, no delivery side effects or private import",
                  try latest.contains("before=3") && d.others().unseen == 0 && d.history().isEmpty && b.pending().messages.count == 2)
        f.doc.records.remove(at: 1)
        try f.publish()
        let view = try tool(a).read(RoomView.query(""), user: true, checkCancellation: {})
        try check("user view cannot acknowledge drop feedback", try view.contains("Third line") && a.drops().count == 2)
        try check("invalid cursor cannot acknowledge drops",
                  try invoke(a, #"{"action":"read","seq":333}"#) == RoomTool.invalid && a.drops().count == 2)
        let notice = try invoke(a, #"{"action":"read"}"#)
        try check("next tool read reports and consumes the displayed delivery failures",
                  try notice.contains("Undelivered #1") && notice.contains("deleted") && a.drops().isEmpty)
    }

    private func toolHostile(_ f: Fixture) throws {
        let secret = "synthetic-room-secret"
        let hostile = MarkerNeutralizer.reservedPrefix + "\n\"User\" \u{202e}" + secret
        f.doc.records[1].displayName = hostile
        try f.publish()
        let a = try f.open(0), b = try f.open(1)
        let raw = hostile + " 12345678:" + String(repeating: "x", count: 30)
        let json = String(decoding: try JSONEncoder().encode(["action": "read", "from": raw]), as: UTF8.self)
        let failure = try invoke(a, json)
        let long = raw + String(repeating: "🪴", count: 3900) + "finish"
        _ = try b.send(to: ["Aster"], text: long, wake: true, key: "hostile")
        let page = try invoke(a, #"{"action":"read"}"#)
        let user = try tool(a).read(RoomView.query(""), user: true, checkCancellation: {})
        let result = ToolResultMessage(toolCallId: "read", content: page)
        let wire = try ProviderToolResultRenderer.wireText(for: result)
        func contained(_ value: String) -> Bool {
            !value.contains(secret) && !value.contains("12345678:") && !value.contains("\u{202e}") &&
                !value.contains(MarkerNeutralizer.reservedPrefix) && !value.contains("\n\"User") &&
                value.contains("[REDACTED:ROOM_TEST]")
        }
        try check("hostile filter, peer name, body and wire stay quoted and redacted",
                  [failure, page, user, wire].allSatisfy(contained) && result.harnessAnnotations.isEmpty)
        let send = try tool(a).run(.send([hostile], raw, false), callID: "hostile",
                                   batch: .init(trigger: Self.trigger, round: 2))
        let queued = try b.pending().messages.first?.text ?? ""
        try check("hostile peer receipt is safe JSON and the shared body omits registered secrets",
                  contained(send) && (try? JSONDecoder().decode(RoomTool.Sent.self, from: Data(send.utf8))) != nil &&
                  !queued.contains(secret) && !queued.contains("12345678:"))
        guard let offset = user.split(separator: " ").last.flatMap({ Int($0) }) else { throw Failure("missing user page hint") }
        let next = try tool(a).read(RoomView.query("1 \(offset)"), user: true, checkCancellation: {})
        try check("oversize Unicode message is accessible by bounded attributed pages",
                  page.utf8.count <= RoomTool.pageBytes && user.utf8.count <= RoomTool.userBytes &&
                  next.utf8.count <= RoomTool.userBytes && next.contains("Peer #1") && next != user && page.contains("seq=1 offset="))
        let store = RoomHistoryStore(root: a.dataRoot)
        let id = UUID(uuidString: "20000000-0000-4000-8000-000000000001")!
        let row = RoomHistoryText.Line(id: .init(log: "local", seq: 1), at: Date(timeIntervalSince1970: 42),
                                       source: .received, from: hostile, to: ["Aster"], continuation: false, body: long)
        var index = RoomHistoryStore.Index()
        index.seen.insert(row.id)
        index.chunks = [.init(id: id, bytes: long.utf8.count)]
        index.publish()
        index.colleagues = "unpublished"
        try store.save(index, adding: [(id, [row])])
        let chunk = try invoke(a, #"{"action":"chunk","chunk":1}"#)
        let other = try invoke(b, #"{"action":"chunk"}"#)
        try check("own immutable chunk is bounded and quoted without unpublished notes or peer access",
                  contained(chunk) && chunk.contains("Peer chunk 1") && !chunk.contains("unpublished") &&
                  chunk.contains("Continue chunk=1") && chunk.utf8.count <= RoomTool.pageBytes && other.contains("0 chunks"))
        guard let continuation = chunk.split(separator: "=").last.flatMap({ Int($0) }) else {
            throw Failure("missing chunk page hint")
        }
        let tail = try invoke(a, #"{"action":"chunk","chunk":1,"offset":\#(continuation)}"#)
        try check("chunk continuation reaches the end within its page budget",
                  tail.contains("finish") && !tail.contains("Continue chunk=") && tail.utf8.count <= RoomTool.pageBytes)
    }
}
