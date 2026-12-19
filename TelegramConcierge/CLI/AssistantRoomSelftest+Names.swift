import Foundation

extension AssistantRoomSelftest {
    func roomNameChecks(_ f: Fixture) throws {
        let accent = "\u{0301}"
        let legacy = "A" + String(repeating: accent, count: 600)
        let decomposed = "A" + String(repeating: accent, count: 512)
        let boundary = "\u{00C1}" + String(repeating: accent, count: 511)
        let emoji = String(repeating: "👍🏽", count: 40)
        try check("room names count graphemes and exact UTF-8 bytes",
                  legacy.count == 1 && legacy.utf8.count == 1201 &&
                  decomposed == boundary && decomposed.utf8.count == 1025 && boundary.utf8.count == 1024 &&
                  AssistantName.validate(legacy) == .tooManyBytes && AssistantName.validate(decomposed) == .tooManyBytes &&
                  AssistantName.validate(boundary) == .valid(boundary) && AssistantName.validate(emoji) == .valid(emoji) &&
                  AssistantName.validate(emoji + "X") == .tooLong)
        try ProfileProvisioning.validateDisplayName(boundary)
        try ProfileProvisioning.validateDisplayName(emoji)
        do {
            try ProfileProvisioning.validateDisplayName(legacy)
            throw Failure("provisioned an oversized name")
        } catch let error as ProfileProvisioning.ProvisioningError {
            try check("profile creation explains the name byte limit", error.description.contains("1024"))
        }

        let a = try f.open(0), b = try f.open(1), c = try f.open(2)
        var saved = ""
        func rename(_ name: String) throws {
            try AssistantName.set(name, mode: .assistant, profile: "default", paths: f.paths,
                                  identityLockURL: f.root.appendingPathComponent("identity.lock"),
                                  ownLease: nil, save: { saved = $0 })
        }
        do {
            try rename(legacy)
            throw Failure("accepted an oversized rename")
        } catch let error as AssistantName.Refusal {
            try check("oversized rename leaves the original name intact",
                      try error.description.contains("1024") && saved.isEmpty &&
                      AssistantRegistry.read(f.paths)?.record("default")?.displayName == "Aster")
        }

        let batch = RoomTool.Batch(trigger: UUID(uuidString: "10000000-0000-4000-8000-000000000004")!, round: 1)
        func refusal(_ room: Room, to names: [String]) throws -> String {
            let tool = RoomTool(room: room, text: .init(redactor: .init(environment: [:])))
            let result = try tool.run(.send(names, "blocked", true), callID: "refused", batch: batch)
            return try JSONDecoder().decode([String: String].self, from: Data(result.utf8))["error"] ?? ""
        }
        f.doc.records[0].displayName = legacy
        try f.publish()
        let error = try refusal(a, to: ["Birch"])
        try check("legacy sender gets rename instructions without echoing the name",
                  error.contains("sender") && error.contains("1024") && error.contains("/assistantname confirm") &&
                  !error.contains(legacy) && AssistantName.current(load: { _ in legacy }).utf8.elementsEqual(legacy.utf8))
        do {
            _ = try RoomTool.Request(#"{"action":"send","to":["\#(legacy)"],"text":"blocked","wake":true}"#)
            throw Failure("accepted an oversized address")
        } catch Room.NameError.suppliedAddress {
            let message = RoomTool.nameError(.suppliedAddress)
            try check("oversized tool address explains how to shorten the name",
                      message.contains("1024") && message.contains("/assistantname") && !message.contains(legacy))
        }
        f.doc.records[0].displayName = ""
        try f.publish()
        let emptySender = try refusal(a, to: ["Birch"])
        let emptyRecipient = try refusal(b, to: [""])
        try check("empty registry snapshots cannot be sent",
                  emptySender.contains("sender") && emptyRecipient.contains("recipient"))
        f.doc.records[0].displayName = decomposed
        try f.publish()
        let group = try refusal(b, to: ["Cedar", boundary])
        try check("short equivalent address cannot smuggle an oversized recipient",
                  group.contains("recipient") && group.contains("1024") && group.contains("/assistantname confirm"))
        let untouched = try [a, b, c].allSatisfy { room in
            try !Room.Disk.exists(room.historyRoot, directory: true) &&
                !Room.Disk.exists(room.disk.keys(room.owner), directory: true) &&
                !Room.Disk.exists(room.disk.mail(room.owner), directory: true)
        }
        try check("refused sends leave no log, head, retry, private history or mailbox",
                  try untouched && !Room.Disk.exists(a.disk.headFile) && !Room.Disk.exists(a.disk.log, directory: true))

        // Swift String equality alone would suppress this registry write.
        try rename(boundary)
        let record = try AssistantRegistry.read(f.paths)?.record("default")
        try check("equivalent shorter rename persists exact bytes and keeps the generation",
                  saved.utf8.elementsEqual(boundary.utf8) && record?.displayName.utf8.elementsEqual(boundary.utf8) == true &&
                  record.map(Room.ID.init) == a.owner)
        let first = try a.send(to: ["Birch"], text: "first", wake: true, key: "first")
        let args = #"{"action":"send","to":["\#(boundary)"],"text":"reply","wake":true}"#
        guard case .send(let names, let text, let wake) = try RoomTool.Request(args) else {
            throw Failure("missing boundary request")
        }
        let reply = try b.send(to: names, text: text, wake: wake, key: "reply")
        try f.publish() // simulate an older writer restoring the oversized spelling
        let replay = try a.send(to: ["Birch"], text: "first", wake: true, key: "first")
        let replayReply = try b.send(to: [boundary], text: "reply", wake: true, key: "reply")
        try check("committed retries survive invalid current names on both sides",
                  replay == first && replayReply == reply && first.seq == 1 && reply.seq == 2)
        try check("a subsequent refusal preserves existing mail in both directions",
                  try refusal(a, to: ["Birch"]).contains("sender") && a.read().latest == 2 &&
                  b.pending().messages.map(\.id) == [first.id] && a.pending().messages.map(\.id) == [reply.id])
        try rename(emoji)
        let later = try a.send(to: ["Birch"], text: "later", wake: true, key: "later")
        guard let incoming = try f.open(1).takeDelivery(at: .idle),
              let response = try a.takeDelivery(at: .idle) else { throw Failure("missing name boundary delivery") }
        try check("boundary and emoji wakes drain in order after rename and restart",
                  incoming.valid && response.valid && incoming.rows.map(\.id) == [first.id, later.id] &&
                  response.rows.map(\.id) == [reply.id] && incoming.rows[0].from.displayName.utf8.count == 1024 &&
                  response.rows[0].to.first?.displayName.utf8.count == 1024 && incoming.rows[1].from.displayName == emoji)
        try b.finishDelivery(incoming)
        try a.finishDelivery(response)
        for room in [a, b] {
            let backup = try room.backup()
            try room.validateBackup(backup)
            try check("Mind room backup validates after rename for \(room.owner.profile)",
                      try backup.messages.map(\.id) == [first.id, reply.id, later.id] && room.pending().messages.isEmpty)
        }
        let invalid = Room.Message(seq: first.seq, id: first.id, at: first.at, from: Room.Member(f.doc.records[0]),
                                   to: [Room.Member(f.doc.records[1])], wake: true, text: "invalid")
        let badBackup = Room.Backup(version: 1, owner: a.owner, messages: [invalid], archive: nil)
        try check("delivery and Mind still reject oversized participant snapshots",
                  try !RoomDelivery(recipient: b.owner, rows: [invalid]).valid &&
                  refuses(.invalidRequest) { try a.validateBackup(badBackup) })
    }
}
