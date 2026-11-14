extension BrigliaLinkSelfCheck {
    /// NIP-17 rumors, kinds 14 and 15.
    static func checkMessages(_ log: CheckLog) {
        let author = CheckKeys.secret("dm-author").publicKey
        let recipient = CheckKeys.secret("dm-recipient").publicKey
        let stranger = CheckKeys.secret("dm-stranger").publicKey
        checkChat(log, author, recipient, stranger)
        checkFile(log, author, recipient, stranger)
    }

    private static func checkChat(_ log: CheckLog, _ author: LinkPublicKey, _ recipient: LinkPublicKey, _ stranger: LinkPublicKey) {
        guard let rumor = try? DirectMessage.chat(text: "ciao", from: author, to: recipient, createdAt: 100, extraTags: [["bl", "1"], ["seq", "4"]]) else {
            log.check("DM1 a chat rumor is built", false)
            return
        }
        log.check("DM1 a chat rumor is kind 14 by the author, p-tagged to the recipient, with the extra tags after",
                  rumor.kind == 14 && rumor.pubkey == author.hex && rumor.createdAt == 100 && rumor.content == "ciao"
                      && rumor.tags == [["p", recipient.hex], ["bl", "1"], ["seq", "4"]])
        log.check("DM2 its text is read by the recipient", (try? DirectMessage.chatText(of: rumor, recipient: recipient)) == "ciao")
        log.refused("DM3 a chat rumor for someone else is refused", DirectMessage.Failure.recipientMismatch) {
            _ = try DirectMessage.chatText(of: rumor, recipient: stranger)
        }
        log.refused("DM4 a second p tag cannot be added through the extra tags", DirectMessage.Failure.reservedTag("p")) {
            _ = try DirectMessage.chat(text: "x", from: author, to: recipient, createdAt: 1, extraTags: [["p", stranger.hex]])
        }
        if let twoRecipients = try? NostrRumor(kind: 14, tags: [["p", recipient.hex], ["p", stranger.hex]], content: "x", createdAt: 1, author: author) {
            log.refused("DM5 a chat rumor with two p tags is refused", DirectMessage.Failure.recipientMismatch) {
                _ = try DirectMessage.chatText(of: twoRecipients, recipient: recipient)
            }
        }
        if let note = try? NostrRumor(kind: 1, tags: [["p", recipient.hex]], content: "x", createdAt: 1, author: author) {
            log.refused("DM6 a rumor of another kind is not a chat message", DirectMessage.Failure.wrongKind) {
                _ = try DirectMessage.chatText(of: note, recipient: recipient)
            }
        }
        log.check("DM7 empty text is a valid chat rumor", (try? DirectMessage.chat(text: "", from: author, to: recipient, createdAt: 1)) != nil)
    }

    private static func checkFile(_ log: CheckLog, _ author: LinkPublicKey, _ recipient: LinkPublicKey, _ stranger: LinkPublicKey) {
        let hash = String(repeating: "ab", count: 32)
        let description = DirectMessage.FileDescription(
            url: "https://blobs.example/" + hash, mimeType: "image/jpeg", keyHex: String(repeating: "11", count: 32),
            nonceHex: String(repeating: "22", count: 12), encryptedSHA256: hash, originalSHA256: String(repeating: "cd", count: 32),
            encryptedSize: 123_456, dimensions: "640x480", fallbackURLs: ["https://other.example/" + hash])
        guard let rumor = try? DirectMessage.file(description, from: author, to: recipient, createdAt: 200, extraTags: [["of", "m-1"]]) else {
            log.check("DF1 a file rumor is built", false)
            return
        }
        log.check("DF1 a file rumor is kind 15, its content the URL, its tags NIP-17's in a fixed order",
                  rumor.kind == 15 && rumor.content == description.url && rumor.tags == [
                      ["p", recipient.hex], ["file-type", "image/jpeg"], ["encryption-algorithm", "aes-gcm"],
                      ["decryption-key", description.keyHex], ["decryption-nonce", description.nonceHex], ["x", hash],
                      ["ox", String(repeating: "cd", count: 32)], ["size", "123456"], ["dim", "640x480"],
                      ["fallback", "https://other.example/" + hash], ["of", "m-1"],
                  ])
        log.check("DF2 it reads back as the same description", (try? DirectMessage.fileDescription(of: rumor, recipient: recipient)) == description)
        log.refused("DF3 a file rumor for someone else is refused", DirectMessage.Failure.recipientMismatch) {
            _ = try DirectMessage.fileDescription(of: rumor, recipient: stranger)
        }
        func variant(_ change: (inout [[String]]) -> Void) -> NostrRumor? {
            var tags = rumor.tags
            change(&tags)
            return try? NostrRumor(kind: 15, tags: tags, content: rumor.content, createdAt: 200, author: author)
        }
        let cases: [(String, String, (inout [[String]]) -> Void)] = [
            ("without the key", "decryption-key", { $0.removeAll { $0[0] == "decryption-key" } }),
            ("without the nonce", "decryption-nonce", { $0.removeAll { $0[0] == "decryption-nonce" } }),
            ("without the hash", "x", { $0.removeAll { $0[0] == "x" } }),
            ("without the type", "file-type", { $0.removeAll { $0[0] == "file-type" } }),
            ("without the algorithm", "encryption-algorithm", { $0.removeAll { $0[0] == "encryption-algorithm" } }),
            ("with another algorithm", "encryption-algorithm", { $0[2] = ["encryption-algorithm", "aes-cbc"] }),
            ("with two hashes", "x", { $0.append(["x", String(repeating: "ef", count: 32)]) }),
            ("with a short key", "decryption-key", { $0[3] = ["decryption-key", "1111"] }),
            ("with an upper-case key", "decryption-key", { $0[3] = ["decryption-key", String(repeating: "AA", count: 32)] }),
            ("with a 16-byte nonce", "decryption-nonce", { $0[4] = ["decryption-nonce", String(repeating: "22", count: 16)] }),
            ("with a hash that is not hex", "x", { $0[5] = ["x", String(repeating: "zz", count: 32)] }),
            ("with a size that is not a number", "size", { $0[7] = ["size", "big"] }),
            ("with malformed dimensions", "dim", { $0[8] = ["dim", "640*480"] }),
        ]
        for (index, (what, tag, change)) in cases.enumerated() {
            guard let changed = variant(change) else { continue }
            log.refused("DF4 a file rumor \(what) is refused (case \(index + 1))", DirectMessage.Failure.fileTag(tag)) {
                _ = try DirectMessage.fileDescription(of: changed, recipient: recipient)
            }
        }
        if let noURL = try? NostrRumor(kind: 15, tags: rumor.tags, content: "", createdAt: 200, author: author) {
            log.refused("DF5 a file rumor without a URL is refused", DirectMessage.Failure.fileURL) {
                _ = try DirectMessage.fileDescription(of: noURL, recipient: recipient)
            }
        }
        if let spaced = try? NostrRumor(kind: 15, tags: rumor.tags, content: "https://a.example/x y", createdAt: 200, author: author) {
            log.refused("DF6 a URL with a space is refused", DirectMessage.Failure.fileURL) {
                _ = try DirectMessage.fileDescription(of: spaced, recipient: recipient)
            }
        }
        log.refused("DF7 a file tag cannot be repeated through the extra tags", DirectMessage.Failure.reservedTag("x")) {
            _ = try DirectMessage.file(description, from: author, to: recipient, createdAt: 1, extraTags: [["x", hash]])
        }
        log.refused("DF8 a description with a malformed key is not built", DirectMessage.Failure.fileTag("decryption-key")) {
            let wrong = DirectMessage.FileDescription(url: description.url, mimeType: "a/b", keyHex: "00", nonceHex: description.nonceHex, encryptedSHA256: hash)
            _ = try DirectMessage.file(wrong, from: author, to: recipient, createdAt: 1)
        }
        if let chatWithFileTags = try? NostrRumor(kind: 14, tags: rumor.tags, content: rumor.content, createdAt: 200, author: author) {
            log.refused("DF10 a rumor of another kind is not a file message, whatever its tags", DirectMessage.Failure.wrongKind) {
                _ = try DirectMessage.fileDescription(of: chatWithFileTags, recipient: recipient)
            }
        }
        func withFallbacks(_ count: Int) -> DirectMessage.FileDescription {
            DirectMessage.FileDescription(url: description.url, mimeType: "a/b", keyHex: description.keyHex, nonceHex: description.nonceHex,
                                          encryptedSHA256: hash, fallbackURLs: (0..<count).map { "https://f\($0).example/x" })
        }
        log.check("DF11 eight fallback addresses are accepted", (try? DirectMessage.file(withFallbacks(8), from: author, to: recipient, createdAt: 1)) != nil)
        log.refused("DF11 nine fallback addresses are refused when building", DirectMessage.Failure.fileTag("fallback")) {
            _ = try DirectMessage.file(withFallbacks(9), from: author, to: recipient, createdAt: 1)
        }
        if let nine = variant({ tags in for index in 0..<8 { tags.append(["fallback", "https://g\(index).example/x"]) } }) {
            log.refused("DF11 nine fallback addresses are refused when reading", DirectMessage.Failure.fileTag("fallback")) {
                _ = try DirectMessage.fileDescription(of: nine, recipient: recipient)
            }
        }
        // A tag of a known name without a value is refused, never skipped
        // (so it cannot hide beside a well-formed one).
        let valueless: [(String, String)] = [
            ("a second, valueless decryption-key", "decryption-key"), ("a second, valueless x", "x"),
            ("a second, valueless file-type", "file-type"), ("a valueless size", "size"), ("a valueless fallback", "fallback"),
            ("a second, valueless ox", "ox"), ("a second, valueless dim", "dim"),
        ]
        for (index, (what, tag)) in valueless.enumerated() {
            guard let changed = variant({ $0.append([tag]) }) else { continue }
            log.refused("DF12 a file rumor with \(what) tag is refused (case \(index + 1))", DirectMessage.Failure.fileTag(tag)) {
                _ = try DirectMessage.fileDescription(of: changed, recipient: recipient)
            }
        }
        let composed = DirectMessage.FileDescription(url: "https://blobs.example/caf\u{e9}", mimeType: "a/b", keyHex: description.keyHex, nonceHex: description.nonceHex, encryptedSHA256: hash)
        let decomposed = DirectMessage.FileDescription(url: "https://blobs.example/cafe\u{301}", mimeType: "a/b", keyHex: description.keyHex, nonceHex: description.nonceHex, encryptedSHA256: hash)
        log.check("DF13 descriptions whose URLs differ only in Unicode normalization are different", composed != decomposed
            && composed == composed && composed.url == decomposed.url)
        let largest = DirectMessage.FileDescription(url: description.url, mimeType: "a/b", keyHex: description.keyHex, nonceHex: description.nonceHex,
                                                    encryptedSHA256: hash, encryptedSize: 9_007_199_254_740_991)
        log.check("DF14 the largest size the builder accepts is read back",
                  (try? DirectMessage.file(largest, from: author, to: recipient, createdAt: 1)).flatMap { try? DirectMessage.fileDescription(of: $0, recipient: recipient) } == largest)
        for (index, size) in [Int64(9_007_199_254_740_992), Int64.max, -1].enumerated() {
            log.refused("DF14 a size the reader would refuse is not built (case \(index + 1))", DirectMessage.Failure.fileTag("size")) {
                let wrong = DirectMessage.FileDescription(url: description.url, mimeType: "a/b", keyHex: description.keyHex, nonceHex: description.nonceHex,
                                                          encryptedSHA256: hash, encryptedSize: size)
                _ = try DirectMessage.file(wrong, from: author, to: recipient, createdAt: 1)
            }
        }
        if let tooLarge = variant({ $0[7] = ["size", "9007199254740992"] }) {
            log.refused("DF14 a size above the limit is refused when reading", DirectMessage.Failure.fileTag("size")) {
                _ = try DirectMessage.fileDescription(of: tooLarge, recipient: recipient)
            }
        }
        let minimal = DirectMessage.FileDescription(url: description.url, mimeType: "a/b", keyHex: description.keyHex, nonceHex: description.nonceHex, encryptedSHA256: hash)
        log.check("DF9 the optional tags may be absent",
                  (try? DirectMessage.file(minimal, from: author, to: recipient, createdAt: 1)).flatMap { try? DirectMessage.fileDescription(of: $0, recipient: recipient) } == minimal)
    }
}
