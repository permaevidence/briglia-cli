/// What Briglia Link adds to a NIP-17 rumor (plan §4.2): its own tags on
/// kinds 14 and 15, and one control kind whose content is a `ControlMessage`.
///
///     ["bl","1"]            protocol version; required
///     ["mid", <id>]         the item's id, the same on every resend
///     ["seq", <n>]          its number in the sender's stream
///     ["gen", <g>]          the wipe generation a phone numbered it under,
///                           or issued an unnumbered request under
///     ["ts", <ms>]          the real time, milliseconds; required
///     ["role", …]           assistant | user | notice (assistant → phone)
///     ["dev", <8 hex>]      the phone a copied message was typed on
///     ["part","i/n",<group>] one part of a split text
///     ["of", <mid>]         the message a file belongs to
///     ["ack", <n>]          the sender's cumulative acknowledgement
///     ["name", <text>]      kind 15 only: the file's name, for display (stage S10)
///     ["as", <class>]       kind 15 only: voice | photo | file (stage S10)
///     ["inline", "1"]       kind 15 only: the relay fallback (stage S10). The
///                           content is base64 of the encrypted file, not a
///                           URL; a file larger than one wrap is split with
///                           `part`, which kind 15 may carry only with this tag
///
/// The schema is closed: a tag this table does not define is refused, a tag
/// of ours appears at most once, and numbers are plain decimals. `role` and
/// `dev` are read but carry no authority: who sent a rumor is the seal's
/// signer, never a tag (plan §4.7 item 13).
public struct LinkEnvelope: Sendable {
    /// The control kind: a regular kind (1000...9999) that the kind table
    /// of nostr-protocol/nips does not assign (checked 2026-11-14). It only
    /// ever exists inside a seal, so relays never see it.
    public static let controlKind = 3059
    public static let version = "1"
    public static let maximumParts = 64

    public enum Body: Sendable {
        case chat(String)
        case file(DirectMessage.FileDescription)
        /// Stage S10, the relay fallback: a file whose encrypted bytes travel
        /// in the rumor itself, as standard base64 (a part of it when split).
        /// The description's `url` is `DirectMessage.inlineURL` and it has no
        /// fallback URLs; on the wire there is no URL at all.
        case inlineFile(DirectMessage.FileDescription, String)
        case control(ControlMessage)
    }

    /// What a file is to the receiver (stage S10, the `as` tag).
    public enum FileClass: String, Sendable, CaseIterable {
        /// A voice note: transcribed by the assistant.
        case voice
        case photo
        case file
    }

    /// The longest file name the `name` tag carries, in UTF-8 bytes.
    public static let maximumFileNameBytes = 255

    public enum Role: String, Sendable, CaseIterable {
        case assistant, user, notice
    }

    public struct Part: Sendable {
        public let index: Int
        public let count: Int
        public let group: String

        public init(index: Int, count: Int, group: String) {
            self.index = index
            self.count = count
            self.group = group
        }
    }

    public enum Failure: Error, Equatable, Sendable {
        case wrongKind
        /// Not exactly one `p` tag, or it names someone else.
        case recipientMismatch
        /// No `bl` tag, or a version this build does not speak.
        case version
        /// A tag this protocol does not define. Its name is not reported.
        case unknownTag
        /// One of this protocol's tags is repeated or malformed.
        case tag(String)
        case missing(String)
        /// A tag where the kind or the numbering does not allow it.
        case misplaced(String)
        case file(DirectMessage.Failure)
        case control(ControlFailure)
        case rumor(NostrFailure)
    }

    public var body: Body
    public var messageID: String?
    public var number: Int64?
    public var generation: Int64?
    public var sentAt: LinkTime
    public var role: Role?
    public var originDevice: String?
    public var part: Part?
    public var attachedTo: String?
    public var acknowledges: Int64?
    /// Kind 15 only (stage S10).
    public var fileName: String?
    public var fileClass: FileClass?

    public init(
        body: Body, sentAt: LinkTime, messageID: String? = nil, number: Int64? = nil, generation: Int64? = nil,
        role: Role? = nil, originDevice: String? = nil, part: Part? = nil, attachedTo: String? = nil,
        acknowledges: Int64? = nil, fileName: String? = nil, fileClass: FileClass? = nil
    ) {
        self.body = body
        self.sentAt = sentAt
        self.messageID = messageID
        self.number = number
        self.generation = generation
        self.role = role
        self.originDevice = originDevice
        self.part = part
        self.attachedTo = attachedTo
        self.acknowledges = acknowledges
        self.fileName = fileName
        self.fileClass = fileClass
    }

    static let ownTags = ["bl", "mid", "seq", "gen", "ts", "role", "dev", "part", "of", "ack", "name", "as", "inline"]

    /// Whether the body is a file (kind 15), by URL or inline.
    var isFile: Bool {
        switch body {
        case .file, .inlineFile: return true
        case .chat, .control: return false
        }
    }

    /// A file name the `name` tag may carry: 1 to 255 bytes, no control
    /// character. (What the receiver makes of it is its own matter.)
    static func plausibleFileName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= maximumFileNameBytes && text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
    }

    /// Standard base64 text (RFC 4648 §4, padded): what an inline file's
    /// content may hold, whole or a piece of it.
    static func plausibleBase64Piece(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { byte in
            (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte) || (0x30...0x39).contains(byte)
                || byte == 0x2b || byte == 0x2f || byte == 0x3d
        }
    }

    public var kind: Int {
        switch body {
        case .chat: return DirectMessage.chatKind
        case .file, .inlineFile: return DirectMessage.fileKind
        case .control: return LinkEnvelope.controlKind
        }
    }

    var content: String {
        switch body {
        case .chat(let text): return text
        case .file(let description): return description.url
        case .inlineFile(_, let data): return data
        case .control(let message): return message.encoded()
        }
    }

    /// The first four bytes of a device key, in hex: the `dev` tag.
    public static func shortID(of device: LinkPublicKey) -> String {
        String(decoding: Array(device.hex.utf8.prefix(8)), as: UTF8.self)
    }

    // MARK: Building

    /// Every tag except `p` and `seq`: what all copies of one entry share.
    /// The recipient and the number are added per device by `rumor(…)`.
    func sharedTags() throws -> [[String]] {
        var tags: [[String]] = []
        switch body {
        case .file(let description):
            // The file tags in NIP-17's order, built and checked by the
            // file builder; its own `p` tag is dropped again.
            let probe = try LinkEnvelope.mapped { try DirectMessage.file(description, from: LinkEnvelope.probeKey, to: LinkEnvelope.probeKey, createdAt: 0) }
            tags = Array(probe.tags.dropFirst())
        case .inlineFile(let description, let data):
            // The same tags without a URL: no fallback, and the content is
            // the data (checked here as the reader checks it).
            guard description.fallbackURLs.isEmpty, LinkText.same(description.url, DirectMessage.inlineURL) else {
                throw Failure.misplaced("inline")
            }
            guard LinkEnvelope.plausibleBase64Piece(data) else { throw Failure.tag("inline") }
            let probe = try LinkEnvelope.mapped { try DirectMessage.file(description, from: LinkEnvelope.probeKey, to: LinkEnvelope.probeKey, createdAt: 0) }
            tags = Array(probe.tags.dropFirst())
        case .chat, .control:
            break
        }
        if fileName != nil || fileClass != nil {
            guard isFile else { throw Failure.misplaced(fileName != nil ? "name" : "as") }
        }
        if let fileName {
            guard LinkEnvelope.plausibleFileName(fileName) else { throw Failure.tag("name") }
        }
        tags.append(["bl", LinkEnvelope.version])
        if let messageID { tags.append(["mid", messageID]) }
        if let generation { tags.append(["gen", String(generation)]) }
        tags.append(["ts", String(sentAt.milliseconds)])
        if let role { tags.append(["role", role.rawValue]) }
        if let originDevice { tags.append(["dev", originDevice]) }
        if let part { tags.append(["part", "\(part.index)/\(part.count)", part.group]) }
        if let attachedTo { tags.append(["of", attachedTo]) }
        if let acknowledges { tags.append(["ack", String(acknowledges)]) }
        if let fileName { tags.append(["name", fileName]) }
        if let fileClass { tags.append(["as", fileClass.rawValue]) }
        if case .inlineFile = body { tags.append(["inline", "1"]) }
        return tags
    }

    /// The rumor for one recipient. What is built is read back with the
    /// reader's rules, so nothing can be built that would be refused.
    public func rumor(from author: LinkPublicKey, to recipient: LinkPublicKey) throws -> NostrRumor {
        let rumor = try LinkEnvelope.rumor(
            kind: kind, content: content, sharedTags: try sharedTags(), number: number, sentAt: sentAt, from: author,
            to: recipient)
        _ = try LinkEnvelope(rumor: rumor, recipient: recipient)
        return rumor
    }

    static func rumor(
        kind: Int, content: String, sharedTags: [[String]], number: Int64?, sentAt: LinkTime, from author: LinkPublicKey,
        to recipient: LinkPublicKey
    ) throws -> NostrRumor {
        var tags = [["p", recipient.hex]] + sharedTags
        if let number { tags.append(["seq", String(number)]) }
        return try mapped {
            try NostrRumor(kind: kind, tags: tags, content: content, createdAt: sentAt.seconds, author: author)
        }
    }

    /// A fixed, valid key used only where a builder wants a key and the
    /// result's key is thrown away (the x coordinate of the generator).
    static let probeKey: LinkPublicKey = {
        let hex = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        guard let key = try? LinkPublicKey(hex: hex) else { preconditionFailure("the generator is on the curve") }
        return key
    }()

    static func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let failure as DirectMessage.Failure {
            throw Failure.file(failure)
        } catch let failure as NostrFailure {
            throw Failure.rumor(failure)
        } catch let failure as ControlFailure {
            throw Failure.control(failure)
        }
    }

    // MARK: Reading

    /// Reads a rumor addressed to `recipient`. Says nothing about who sent
    /// it: that is the seal's signer.
    public init(rumor: NostrRumor, recipient: LinkPublicKey) throws {
        let isFile = rumor.kind == DirectMessage.fileKind
        guard rumor.kind == DirectMessage.chatKind || isFile || rumor.kind == LinkEnvelope.controlKind else {
            throw Failure.wrongKind
        }
        guard case .one(let addressee) = LinkText.singleValue(rumor.tags, named: "p"),
              LinkText.same(addressee, recipient.hex) else { throw Failure.recipientMismatch }
        for tag in rumor.tags {
            let name = tag[0]
            if LinkText.same(name, "p") || LinkText.list(LinkEnvelope.ownTags, has: name) { continue }
            if isFile, LinkText.list(DirectMessage.fileReserved, has: name) { continue }
            throw Failure.unknownTag
        }
        // One of ours: at most once, with exactly its elements.
        func single(_ name: String, elements: Int = 2) throws -> [String]? {
            let found = LinkText.tags(rumor.tags, named: name)
            if found.isEmpty { return nil }
            guard found.count == 1, found[0].count == elements else { throw Failure.tag(name) }
            return found[0]
        }
        func number(_ name: String, from low: Int64) throws -> Int64? {
            guard let tag = try single(name) else { return nil }
            guard let value = LinkText.decimal(tag[1], low, LinkNumber.maximum) else { throw Failure.tag(name) }
            return value
        }
        func token(_ name: String) throws -> String? {
            guard let tag = try single(name) else { return nil }
            guard LinkText.isToken(tag[1], maximumBytes: 64) else { throw Failure.tag(name) }
            return tag[1]
        }
        guard let version = try single("bl"), LinkText.same(version[1], LinkEnvelope.version) else { throw Failure.version }
        guard let sentAt = try number("ts", from: 0) else { throw Failure.missing("ts") }
        self.sentAt = LinkTime(milliseconds: sentAt)
        messageID = try token("mid")
        self.number = try number("seq", from: 1)
        generation = try number("gen", from: 0)
        acknowledges = try number("ack", from: 0)
        attachedTo = try token("of")
        if let tag = try single("role") {
            guard let role = Role.allCases.first(where: { LinkText.same($0.rawValue, tag[1]) }) else { throw Failure.tag("role") }
            self.role = role
        } else {
            role = nil
        }
        if let tag = try single("dev") {
            guard LinkHex.isLowerHex(tag[1], count: 8) else { throw Failure.tag("dev") }
            originDevice = tag[1]
        } else {
            originDevice = nil
        }
        if let tag = try single("part", elements: 3) {
            let pieces = tag[1].split(separator: "/", omittingEmptySubsequences: false).map { String($0) }
            guard pieces.count == 2, let index = LinkText.decimal(pieces[0], 1, Int64(LinkEnvelope.maximumParts)),
                  let count = LinkText.decimal(pieces[1], 2, Int64(LinkEnvelope.maximumParts)), index <= count,
                  LinkText.isToken(tag[2], maximumBytes: 64) else { throw Failure.tag("part") }
            // A split text has one id: every part carries it, as `mid` and as the group.
            guard LinkText.same(messageID, tag[2]) else { throw Failure.tag("part") }
            part = Part(index: Int(index), count: Int(count), group: tag[2])
        } else {
            part = nil
        }
        // Stage S10: the file's name and class, and the relay fallback.
        if let tag = try single("name") {
            guard LinkEnvelope.plausibleFileName(tag[1]) else { throw Failure.tag("name") }
            fileName = tag[1]
        } else {
            fileName = nil
        }
        if let tag = try single("as") {
            guard let value = FileClass.allCases.first(where: { LinkText.same($0.rawValue, tag[1]) }) else { throw Failure.tag("as") }
            fileClass = value
        } else {
            fileClass = nil
        }
        let inline: Bool
        if let tag = try single("inline") {
            guard LinkText.same(tag[1], "1") else { throw Failure.tag("inline") }
            inline = true
        } else {
            inline = false
        }
        if !isFile, fileName != nil { throw Failure.misplaced("name") }
        if !isFile, fileClass != nil { throw Failure.misplaced("as") }
        if !isFile, inline { throw Failure.misplaced("inline") }
        // Where a tag may be.
        if self.number != nil, messageID == nil { throw Failure.missing("mid") }
        // A generation belongs to a numbered item, or to a control
        // message outside the numbered stream (a request issued under it).
        if generation != nil, self.number == nil, rumor.kind != LinkEnvelope.controlKind { throw Failure.misplaced("gen") }
        // A part is a piece of a numbered text, or (stage S10) of a
        // numbered inline file; nothing else is split.
        if part != nil, self.number == nil || !(rumor.kind == DirectMessage.chatKind || (isFile && inline)) {
            throw Failure.misplaced("part")
        }
        if attachedTo != nil, !isFile { throw Failure.misplaced("of") }
        if rumor.kind == LinkEnvelope.controlKind, role != nil { throw Failure.misplaced("role") }
        if rumor.kind == LinkEnvelope.controlKind, originDevice != nil { throw Failure.misplaced("dev") }

        if rumor.kind == DirectMessage.chatKind {
            body = .chat(rumor.content)
        } else if isFile, inline {
            // No URL and no fallback: the content is the data.
            guard LinkEnvelope.plausibleBase64Piece(rumor.content) else { throw Failure.tag("inline") }
            let description = try LinkEnvelope.mapped {
                try DirectMessage.fileDescription(of: rumor, recipient: recipient, content: DirectMessage.inlineURL)
            }
            guard description.fallbackURLs.isEmpty else { throw Failure.misplaced("fallback") }
            body = .inlineFile(description, rumor.content)
        } else if isFile {
            body = .file(try LinkEnvelope.mapped { try DirectMessage.fileDescription(of: rumor, recipient: recipient) })
        } else {
            let message = try LinkEnvelope.mapped { try ControlMessage(content: rumor.content) }
            // A numbered request has one id: the item's. (A result names
            // the request it answers and has an id of its own.)
            if let messageID, message.requestClass != nil, let requestID = message.requestID, !LinkText.same(messageID, requestID) {
                throw Failure.misplaced("mid")
            }
            body = .control(message)
        }
    }
}
