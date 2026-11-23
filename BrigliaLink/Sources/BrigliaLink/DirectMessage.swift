/// NIP-17 rumors: kind 14 (text) and kind 15 (a file that lives elsewhere,
/// encrypted). Briglia Link's own tags (numbering, parts, roles) are added
/// by the protocol layer through `extraTags`; this file only knows what
/// NIP-17 defines.
public enum DirectMessage {
    public static let chatKind = 14
    public static let fileKind = 15
    public static let fileEncryption = "aes-gcm"
    /// Stage S10: the `url` of a file whose bytes travel inline (Briglia
    /// Link's relay fallback). Never on the wire.
    public static let inlineURL = "briglia-inline"

    public enum Failure: Error, Equatable, Sendable {
        case wrongKind
        /// Not exactly one `p` tag, or it names someone else.
        case recipientMismatch
        /// An extra tag that uses a name this file owns.
        case reservedTag(String)
        /// A required file tag is absent, repeated or malformed.
        case fileTag(String)
        case fileURL
    }

    /// Tag names a caller may not pass in `extraTags`.
    static let chatReserved = ["p"]
    static let fileReserved = [
        "p", "file-type", "encryption-algorithm", "decryption-key", "decryption-nonce", "x", "ox", "size", "dim",
        "fallback",
    ]
    static let maximumURLBytes = 2_048
    static let maximumFallbacks = 8
    /// 2^53 - 1, as for timestamps: every JSON implementation carries it.
    static let maximumFileSize: Int64 = 9_007_199_254_740_991

    /// What a kind 15 rumor says about a file. Key and nonce are lower-case
    /// hex (AES-256-GCM: 32 and 12 bytes); `encryptedSHA256` is the hash of
    /// the stored (encrypted) bytes, `originalSHA256` of the file itself.
    public struct FileDescription: Sendable, Equatable {
        /// Byte-exact (see `LinkText`): two URLs that differ only in Unicode
        /// normalization are different files.
        public static func == (one: FileDescription, other: FileDescription) -> Bool {
            LinkText.same(one.url, other.url) && LinkText.same(one.mimeType, other.mimeType)
                && LinkText.same(one.keyHex, other.keyHex) && LinkText.same(one.nonceHex, other.nonceHex)
                && LinkText.same(one.encryptedSHA256, other.encryptedSHA256)
                && LinkText.same(one.originalSHA256, other.originalSHA256)
                && one.encryptedSize == other.encryptedSize && LinkText.same(one.dimensions, other.dimensions)
                && LinkText.same(one.fallbackURLs, other.fallbackURLs)
        }

        public let url: String
        public let mimeType: String
        public let keyHex: String
        public let nonceHex: String
        public let encryptedSHA256: String
        public let originalSHA256: String?
        public let encryptedSize: Int64?
        public let dimensions: String?
        public let fallbackURLs: [String]

        public init(
            url: String, mimeType: String, keyHex: String, nonceHex: String, encryptedSHA256: String,
            originalSHA256: String? = nil, encryptedSize: Int64? = nil, dimensions: String? = nil,
            fallbackURLs: [String] = []
        ) {
            self.url = url
            self.mimeType = mimeType
            self.keyHex = keyHex
            self.nonceHex = nonceHex
            self.encryptedSHA256 = encryptedSHA256
            self.originalSHA256 = originalSHA256
            self.encryptedSize = encryptedSize
            self.dimensions = dimensions
            self.fallbackURLs = fallbackURLs
        }

        func validate() throws {
            guard DirectMessage.plausibleURL(url) else { throw Failure.fileURL }
            guard !mimeType.isEmpty, mimeType.utf8.count <= 255 else { throw Failure.fileTag("file-type") }
            guard LinkHex.isLowerHex(keyHex, count: 64) else { throw Failure.fileTag("decryption-key") }
            guard LinkHex.isLowerHex(nonceHex, count: 24) else { throw Failure.fileTag("decryption-nonce") }
            guard LinkHex.isLowerHex(encryptedSHA256, count: 64) else { throw Failure.fileTag("x") }
            if let originalSHA256, !LinkHex.isLowerHex(originalSHA256, count: 64) { throw Failure.fileTag("ox") }
            if let encryptedSize, encryptedSize < 0 || encryptedSize > DirectMessage.maximumFileSize {
                throw Failure.fileTag("size")
            }
            if let dimensions, !DirectMessage.plausibleDimensions(dimensions) { throw Failure.fileTag("dim") }
            guard fallbackURLs.count <= DirectMessage.maximumFallbacks, fallbackURLs.allSatisfy(DirectMessage.plausibleURL) else {
                throw Failure.fileTag("fallback")
            }
        }
    }

    static func plausibleURL(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= maximumURLBytes && text.utf8.allSatisfy { $0 > 0x20 && $0 != 0x7f }
    }

    /// `<width>x<height>`, decimal.
    static func plausibleDimensions(_ text: String) -> Bool {
        let parts = text.split(separator: "x", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part.utf8.count <= 6 && part.utf8.allSatisfy { (0x30...0x39).contains($0) }
        }
    }

    // MARK: Kind 14

    public static func chat(
        text: String, from author: LinkPublicKey, to recipient: LinkPublicKey, createdAt: Int64,
        extraTags: [[String]] = []
    ) throws -> NostrRumor {
        try refuseReserved(extraTags, chatReserved)
        return try NostrRumor(
            kind: chatKind, tags: [["p", recipient.hex]] + extraTags, content: text, createdAt: createdAt,
            author: author)
    }

    /// The text of a kind 14 rumor addressed to `recipient`.
    public static func chatText(of rumor: NostrRumor, recipient: LinkPublicKey) throws -> String {
        guard rumor.kind == chatKind else { throw Failure.wrongKind }
        try requireRecipient(rumor, recipient)
        return rumor.content
    }

    // MARK: Kind 15

    public static func file(
        _ description: FileDescription, from author: LinkPublicKey, to recipient: LinkPublicKey, createdAt: Int64,
        extraTags: [[String]] = []
    ) throws -> NostrRumor {
        try description.validate()
        try refuseReserved(extraTags, fileReserved)
        var tags: [[String]] = [
            ["p", recipient.hex],
            ["file-type", description.mimeType],
            ["encryption-algorithm", fileEncryption],
            ["decryption-key", description.keyHex],
            ["decryption-nonce", description.nonceHex],
            ["x", description.encryptedSHA256],
        ]
        if let original = description.originalSHA256 { tags.append(["ox", original]) }
        if let size = description.encryptedSize { tags.append(["size", String(size)]) }
        if let dimensions = description.dimensions { tags.append(["dim", dimensions]) }
        for fallback in description.fallbackURLs { tags.append(["fallback", fallback]) }
        return try NostrRumor(
            kind: fileKind, tags: tags + extraTags, content: description.url, createdAt: createdAt, author: author)
    }

    /// The file a kind 15 rumor addressed to `recipient` describes. Every
    /// required tag must be there exactly once and well formed, an optional
    /// one at most once; a tag of a known name without a value is refused,
    /// not skipped; an encryption algorithm other than AES-GCM is refused.
    public static func fileDescription(of rumor: NostrRumor, recipient: LinkPublicKey) throws -> FileDescription {
        try fileDescription(of: rumor, recipient: recipient, content: nil)
    }

    /// The same, reading `content` in the place of the rumor's (stage S10:
    /// an inline file's content is its data, not a URL).
    static func fileDescription(of rumor: NostrRumor, recipient: LinkPublicKey, content: String?) throws -> FileDescription {
        guard rumor.kind == fileKind else { throw Failure.wrongKind }
        try requireRecipient(rumor, recipient)
        func single(_ name: String) throws -> String {
            guard case .one(let value) = LinkText.singleValue(rumor.tags, named: name) else { throw Failure.fileTag(name) }
            return value
        }
        func atMostOne(_ name: String) throws -> String? {
            switch LinkText.singleValue(rumor.tags, named: name) {
            case .absent: return nil
            case .one(let value): return value
            case .malformed: throw Failure.fileTag(name)
            }
        }
        guard let fallbacks = LinkText.allValues(rumor.tags, named: "fallback") else { throw Failure.fileTag("fallback") }
        guard LinkText.same(try single("encryption-algorithm"), fileEncryption) else {
            throw Failure.fileTag("encryption-algorithm")
        }
        var size: Int64?
        if let text = try atMostOne("size") {
            guard !text.isEmpty, text.utf8.count <= 16, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let value = Int64(text) else { throw Failure.fileTag("size") }
            size = value
        }
        let description = FileDescription(
            url: content ?? rumor.content, mimeType: try single("file-type"), keyHex: try single("decryption-key"),
            nonceHex: try single("decryption-nonce"), encryptedSHA256: try single("x"),
            originalSHA256: try atMostOne("ox"), encryptedSize: size, dimensions: try atMostOne("dim"),
            fallbackURLs: fallbacks)
        try description.validate()
        return description
    }

    // MARK: Shared

    private static func refuseReserved(_ tags: [[String]], _ reserved: [String]) throws {
        for tag in tags {
            guard let name = tag.first else { throw Failure.reservedTag("") }
            if LinkText.list(reserved, has: name) { throw Failure.reservedTag(name) }
        }
    }

    private static func requireRecipient(_ rumor: NostrRumor, _ recipient: LinkPublicKey) throws {
        let addressees = LinkText.tags(rumor.tags, named: "p")
        guard addressees.count == 1, addressees[0].count >= 2, LinkText.same(addressees[0][1], recipient.hex) else {
            throw Failure.recipientMismatch
        }
    }
}
