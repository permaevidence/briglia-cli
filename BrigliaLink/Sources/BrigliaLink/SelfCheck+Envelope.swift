import Foundation

extension BrigliaLinkSelfCheck {
    /// The Briglia Link tags on rumors.
    static func checkEnvelope(_ log: CheckLog) {
        let author = CheckKeys.secret("envelope-author").publicKey
        let recipient = CheckKeys.secret("envelope-recipient").publicKey
        envelopeBuilding(log, author, recipient)
        envelopeTags(log, author, recipient)
        envelopePlacement(log, author, recipient)
    }

    private static let sampleFile = DirectMessage.FileDescription(
        url: "https://blobs.example/" + String(repeating: "ab", count: 32), mimeType: "image/jpeg",
        keyHex: String(repeating: "11", count: 32), nonceHex: String(repeating: "22", count: 12),
        encryptedSHA256: String(repeating: "ab", count: 32))

    private static func envelopeBuilding(_ log: CheckLog, _ author: LinkPublicKey, _ recipient: LinkPublicKey) {
        let at = LinkTime(milliseconds: 1_800_000_000_123)
        let chat = LinkEnvelope(
            body: .chat("ciao"), sentAt: at, messageID: "m-1", number: 7, generation: 2, role: .user, originDevice: "0a0b0c0d",
            acknowledges: 5)
        guard let rumor = try? chat.rumor(from: author, to: recipient) else {
            log.check("EN1 a chat envelope is built", false)
            return
        }
        log.check("EN1 a numbered text is a kind 14 rumor with the link's tags after the p tag, the number last",
                  rumor.kind == 14 && rumor.content == "ciao" && rumor.createdAt == 1_800_000_000 && rumor.tags == [
                      ["p", recipient.hex], ["bl", "1"], ["mid", "m-1"], ["gen", "2"], ["ts", "1800000000123"], ["role", "user"],
                      ["dev", "0a0b0c0d"], ["ack", "5"], ["seq", "7"],
                  ])
        let back = try? LinkEnvelope(rumor: rumor, recipient: recipient)
        var text = ""
        if case .chat(let content)? = back?.body { text = content }
        log.check("EN2 it reads back with every field",
                  text == "ciao" && back?.messageID == "m-1" && back?.number == 7 && back?.generation == 2 && back?.sentAt == at
                      && back?.role == .user && back?.originDevice == "0a0b0c0d" && back?.acknowledges == 5 && back?.part == nil)
        log.refused("EN3 a rumor for someone else is refused", LinkEnvelope.Failure.recipientMismatch) {
            _ = try LinkEnvelope(rumor: rumor, recipient: author)
        }
        let file = LinkEnvelope(body: .file(sampleFile), sentAt: at, messageID: "f-1", number: 8, attachedTo: "m-1")
        let fileRumor = try? file.rumor(from: author, to: recipient)
        var description: DirectMessage.FileDescription?
        if let fileRumor, case .file(let found)? = (try? LinkEnvelope(rumor: fileRumor, recipient: recipient))?.body { description = found }
        log.check("EN4 a file is a kind 15 rumor: NIP-17's tags, then the link's, and reads back",
                  fileRumor?.kind == 15 && description == sampleFile && fileRumor?.tags.first == ["p", recipient.hex]
                      && fileRumor?.tags.suffix(5) == [["bl", "1"], ["mid", "f-1"], ["ts", "1800000000123"], ["of", "m-1"], ["seq", "8"]])
        let control = try? ControlMessage(.command, [.text("id", "c-1"), .text("line", "/prune")])
        let request = control.map { LinkEnvelope(body: .control($0), sentAt: at, messageID: "c-1", number: 9, generation: 2) }
        let requestRumor = try? request?.rumor(from: author, to: recipient)
        var readControl: ControlMessage?
        if let requestRumor, case .control(let found)? = (try? LinkEnvelope(rumor: requestRumor, recipient: recipient))?.body { readControl = found }
        log.check("EN5 a control message is a rumor of the control kind with its JSON as content",
                  requestRumor?.kind == LinkEnvelope.controlKind && sameBytes(requestRumor?.content, "{\"t\":\"command\",\"id\":\"c-1\",\"line\":\"/prune\"}")
                      && readControl == control)
        log.check("EN6 the control kind is a regular kind (1000...9999)", (1_000...9_999).contains(LinkEnvelope.controlKind))
        let part = LinkEnvelope(body: .chat("b"), sentAt: at, messageID: "g", number: 3, part: .init(index: 2, count: 3, group: "g"))
        let partBack = (try? part.rumor(from: author, to: recipient)).flatMap { try? LinkEnvelope(rumor: $0, recipient: recipient) }
        log.check("EN7 a part carries its place and its group", partBack?.part?.index == 2 && partBack?.part?.count == 3 && partBack?.part?.group == "g")
        log.check("EN8 the short id of a device is the first eight characters of its key", sameBytes(LinkEnvelope.shortID(of: author), String(author.hex.prefix(8))))
        // What cannot be built: the builder reads its own rumor back.
        let unbuildable: [(String, LinkEnvelope)] = [
            ("a number without an id", LinkEnvelope(body: .chat("x"), sentAt: at, number: 1)),
            ("a generation without a number", LinkEnvelope(body: .chat("x"), sentAt: at, messageID: "m", generation: 1)),
            ("a part without a number", LinkEnvelope(body: .chat("x"), sentAt: at, messageID: "m", part: .init(index: 1, count: 2, group: "m"))),
            ("part 3 of 2", LinkEnvelope(body: .chat("x"), sentAt: at, messageID: "m", number: 1, part: .init(index: 3, count: 2, group: "m"))),
            ("a part of 65", LinkEnvelope(body: .chat("x"), sentAt: at, messageID: "m", number: 1, part: .init(index: 1, count: 65, group: "m"))),
            ("a part whose group is not its id", LinkEnvelope(body: .chat("x"), sentAt: at, messageID: "m", number: 1, part: .init(index: 1, count: 2, group: "n"))),
            ("an id with a space", LinkEnvelope(body: .chat("x"), sentAt: at, messageID: "m 1", number: 1)),
            ("a device id that is not eight hex characters", LinkEnvelope(body: .chat("x"), sentAt: at, originDevice: "xyz")),
            ("a text attached to a message", LinkEnvelope(body: .chat("x"), sentAt: at, attachedTo: "m")),
        ]
        for (index, (what, envelope)) in unbuildable.enumerated() {
            log.refusedSomehow("EN9 \(what) cannot be built (case \(index + 1))") { _ = try envelope.rumor(from: author, to: recipient) }
        }
        if let control {
            log.refused("EN10 a numbered request whose item id is not its request id cannot be built", LinkEnvelope.Failure.misplaced("mid")) {
                _ = try LinkEnvelope(body: .control(control), sentAt: at, messageID: "other", number: 1, generation: 0).rumor(from: author, to: recipient)
            }
            log.refused("EN11 a control message cannot carry a role", LinkEnvelope.Failure.misplaced("role")) {
                _ = try LinkEnvelope(body: .control(control), sentAt: at, role: .user).rumor(from: author, to: recipient)
            }
        }
    }

    private static func envelopeTags(_ log: CheckLog, _ author: LinkPublicKey, _ recipient: LinkPublicKey) {
        func rumor(_ kind: Int, _ tags: [[String]], _ content: String = "x") -> NostrRumor? {
            try? NostrRumor(kind: kind, tags: [["p", recipient.hex]] + tags, content: content, createdAt: 1, author: author)
        }
        let base = [["bl", "1"], ["ts", "1000"]]
        log.check("EN12 the smallest envelope is a p tag, the version and the time", rumor(14, base).flatMap { try? LinkEnvelope(rumor: $0, recipient: recipient) } != nil)
        let cases: [(String, [[String]], LinkEnvelope.Failure)] = [
            ("without the version", [["ts", "1000"]], .version),
            ("with version 2", [["bl", "2"], ["ts", "1000"]], .version),
            ("with a version that only looks like 1", [["bl", "\u{FF11}"], ["ts", "1000"]], .version),
            ("with two version tags", base + [["bl", "1"]], .tag("bl")),
            ("without the time", [["bl", "1"]], .missing("ts")),
            ("with a time that has a leading zero", [["bl", "1"], ["ts", "01000"]], .tag("ts")),
            ("with a negative time", [["bl", "1"], ["ts", "-1"]], .tag("ts")),
            ("with a time of 17 digits", [["bl", "1"], ["ts", "12345678901234567"]], .tag("ts")),
            ("with a time above 2^53-1", [["bl", "1"], ["ts", "9007199254740992"]], .tag("ts")),
            ("with a time in another script's digits", [["bl", "1"], ["ts", "\u{0661}\u{0660}"]], .tag("ts")),
            ("with two time tags", base + [["ts", "1000"]], .tag("ts")),
            ("with a time tag of three elements", [["bl", "1"], ["ts", "1000", "x"]], .tag("ts")),
            ("with a time tag without a value", [["bl", "1"], ["ts"]], .tag("ts")),
            ("with number 0", base + [["mid", "m"], ["seq", "0"]], .tag("seq")),
            ("with a number that has a plus sign", base + [["mid", "m"], ["seq", "+1"]], .tag("seq")),
            ("with two numbers", base + [["mid", "m"], ["seq", "1"], ["seq", "2"]], .tag("seq")),
            ("with an empty id", base + [["mid", ""]], .tag("mid")),
            ("with an id of 65 bytes", base + [["mid", String(repeating: "m", count: 65)]], .tag("mid")),
            ("with an id that has a slash", base + [["mid", "a/b"]], .tag("mid")),
            ("with a role this protocol does not have", base + [["role", "system"]], .tag("role")),
            ("with a role in upper case", base + [["role", "User"]], .tag("role")),
            ("with a device id in upper case", base + [["dev", "0A0B0C0D"]], .tag("dev")),
            ("with a part of two elements", base + [["mid", "g"], ["seq", "1"], ["part", "1/2"]], .tag("part")),
            ("with part 0", base + [["mid", "g"], ["seq", "1"], ["part", "0/2", "g"]], .tag("part")),
            ("with a part of one", base + [["mid", "g"], ["seq", "1"], ["part", "1/1", "g"]], .tag("part")),
            ("with a part written 1-2", base + [["mid", "g"], ["seq", "1"], ["part", "1-2", "g"]], .tag("part")),
            ("with a part written 1/2/3", base + [["mid", "g"], ["seq", "1"], ["part", "1/2/3", "g"]], .tag("part")),
            ("with an acknowledgement that is not a number", base + [["ack", "all"]], .tag("ack")),
            ("with a tag this protocol does not define", base + [["e", String(repeating: "ab", count: 32)]], .unknownTag),
            ("with a subject tag", base + [["subject", "hi"]], .unknownTag),
            ("with a tag that only looks like ts", [["bl", "1"], ["ts", "1000"], ["t\u{0455}", "1"]], .unknownTag),
            ("with a file tag on a text", base + [["file-type", "image/png"]], .unknownTag),
        ]
        for (index, (what, tags, failure)) in cases.enumerated() {
            guard let built = rumor(14, tags) else {
                log.check("EN13 a rumor \(what) is refused (case \(index + 1))", false, "the fixture could not be built")
                continue
            }
            log.refused("EN13 a rumor \(what) is refused (case \(index + 1))", failure) { _ = try LinkEnvelope(rumor: built, recipient: recipient) }
        }
        if let note = try? NostrRumor(kind: 1, tags: [["p", recipient.hex]] + base, content: "x", createdAt: 1, author: author) {
            log.refused("EN14 a rumor of another kind is not an envelope", LinkEnvelope.Failure.wrongKind) { _ = try LinkEnvelope(rumor: note, recipient: recipient) }
        }
        if let two = try? NostrRumor(kind: 14, tags: [["p", recipient.hex], ["p", author.hex]] + base, content: "x", createdAt: 1, author: author) {
            log.refused("EN15 a rumor with two p tags is refused", LinkEnvelope.Failure.recipientMismatch) { _ = try LinkEnvelope(rumor: two, recipient: recipient) }
        }
        if let none = try? NostrRumor(kind: LinkEnvelope.controlKind, tags: base, content: "{\"t\":\"unpair\"}", createdAt: 1, author: author) {
            log.refused("EN16 a control rumor without a p tag is refused: every kind binds its recipient", LinkEnvelope.Failure.recipientMismatch) {
                _ = try LinkEnvelope(rumor: none, recipient: recipient)
            }
        }
    }

    private static func envelopePlacement(_ log: CheckLog, _ author: LinkPublicKey, _ recipient: LinkPublicKey) {
        func rumor(_ kind: Int, _ tags: [[String]], _ content: String = "x") -> NostrRumor? {
            try? NostrRumor(kind: kind, tags: [["p", recipient.hex], ["bl", "1"], ["ts", "1000"]] + tags, content: content, createdAt: 1, author: author)
        }
        let unpair = "{\"t\":\"unpair\"}"
        let cases: [(String, NostrRumor?, LinkEnvelope.Failure)] = [
            ("a number without an id", rumor(14, [["seq", "1"]]), .missing("mid")),
            ("a generation on a text without a number", rumor(14, [["mid", "m"], ["gen", "1"]]), .misplaced("gen")),
            ("a part without a number", rumor(14, [["mid", "g"], ["part", "1/2", "g"]]), .misplaced("part")),
            ("a part on a control message", rumor(LinkEnvelope.controlKind, [["mid", "g"], ["seq", "1"], ["part", "1/2", "g"]], unpair), .misplaced("part")),
            ("a part whose group is not the id", rumor(14, [["mid", "m"], ["seq", "1"], ["part", "1/2", "g"]]), .tag("part")),
            ("an 'of' tag on a text", rumor(14, [["of", "m"]]), .misplaced("of")),
            ("a role on a control message", rumor(LinkEnvelope.controlKind, [["role", "user"]], unpair), .misplaced("role")),
            ("a device id on a control message", rumor(LinkEnvelope.controlKind, [["dev", "0a0b0c0d"]], unpair), .misplaced("dev")),
            ("a control message that is not JSON", rumor(LinkEnvelope.controlKind, [], "ciao"), .control(.json(.unexpectedCharacter))),
            ("a control message of an unknown type", rumor(LinkEnvelope.controlKind, [], "{\"t\":\"reboot\"}"), .control(.unknownType)),
            ("a numbered request under another id", rumor(LinkEnvelope.controlKind, [["mid", "x"], ["seq", "1"]], "{\"t\":\"stop\",\"id\":\"y\"}"), .misplaced("mid")),
            ("a file without its tags", rumor(15, []), .file(.fileTag("fallback"))),
        ]
        for (index, (what, built, failure)) in cases.enumerated() {
            guard let built else {
                log.check("EN17 \(what) is refused (case \(index + 1))", false, "the fixture could not be built")
                continue
            }
            // The file case: any file-tag refusal will do.
            if case .file = failure {
                log.refusedSomehow("EN17 \(what) is refused (case \(index + 1))") { _ = try LinkEnvelope(rumor: built, recipient: recipient) }
            } else {
                log.refused("EN17 \(what) is refused (case \(index + 1))", failure) { _ = try LinkEnvelope(rumor: built, recipient: recipient) }
            }
        }
        let numbers: [(String, Bool)] = [
            ("0", true), ("7", true), ("9007199254740991", true), ("00", false), ("07", false), ("", false), (" 7", false),
            ("7 ", false), ("-7", false), ("7.0", false), ("1e3", false), ("0x10", false), ("9007199254740992", false),
        ]
        log.check("EN18 a number is a plain decimal: no sign, no leading zero, no space, at most 2^53-1",
                  numbers.allSatisfy { (LinkText.decimal($0.0, 0, LinkNumber.maximum) != nil) == $0.1 })
        let encoded: [([UInt8], String)] = [([], ""), ([0x66], "Zg"), ([0x66, 0x6f], "Zm8"), ([0x66, 0x6f, 0x6f], "Zm9v"), ([0xfb, 0xff], "-_8")]
        log.check("EN19 base64url without padding, both ways (RFC 4648 vectors)",
                  encoded.allSatisfy { sameBytes(LinkBase64URL.encode($0.0), $0.1) && LinkBase64URL.decode($0.1) == $0.0 })
        log.check("EN20 base64url refuses padding, the other alphabet, unused bits and a stray character",
                  ["Zg==", "+/8", "Zh", "Z", "Zm9v\n", "Zm 9v"].allSatisfy { LinkBase64URL.decode($0) == nil })
    }
}
