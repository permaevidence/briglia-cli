import Foundation

extension BrigliaLinkSelfCheck {
    /// Stage S10: files. The cipher of kind 15, Blossom's authorization,
    /// the `name`, `as` and `inline` tags, and the relay fallback split into
    /// parts and put together again at both ends.
    static func checkFiles(_ log: CheckLog) {
        filesCipher(log)
        filesAuthorization(log)
        filesEnvelope(log)
        filesInlineJourney(log)
        filesCopyAudience(log)
    }

    /// Stage S10 (plan §5.2): the copy of a phone's file goes to exactly
    /// the phones the host names (`.devices`), each of them paired now.
    private static func filesCopyAudience(_ log: CheckLog) {
        let lab = Lab("files-copy", phones: 3)
        guard lab.pair(0), lab.pair(1), lab.pair(2) else {
            log.check("FI32p three phones paired", false)
            return
        }
        var entropy = ScriptedEntropy(seed: "briglia-link/files-copy")
        guard let sealed = try? BlobCipher.seal(Array("una copia".utf8), entropy: &entropy) else {
            log.check("FI32p sealed", false)
            return
        }
        let description = BlobCipher.description(of: sealed, url: "https://example.invalid/" + sealed.storedSHA256, mimeType: "text/plain")
        let counts = lab.phones.map { $0.shown.count }
        let sender = lab.phones[0].key
        var posted = false
        if let effects = try? lab.assistant.machine.post(
            .file(description), role: .user, typedOn: sender, to: .devices([lab.phones[2].key]), now: lab.now, entropy: &lab.entropy,
            messageID: "fi32copy", fileName: "copia.txt", fileClass: .file) {
            lab.assistant.run(effects, lab)
            lab.settle()
            posted = true
        }
        let after = lab.phones.map { $0.shown.count }
        let entry = lab.phones[2].shown.last
        log.check("FI32 an entry for `.devices` reaches exactly the phones named (here the third of three), marked `user` with the sender's short id; the others get nothing",
                  posted && after[0] == counts[0] && after[1] == counts[1] && after[2] == counts[2] + 1
                      && entry?.role == .user && sameBytes(entry?.origin, LinkEnvelope.shortID(of: sender)))
        var stranger = ScriptedEntropy(seed: "briglia-link/files-copy-stranger")
        let unpaired = LinkSecretKey.generate(entropy: &stranger).publicKey
        log.refused("FI33 `.devices` naming a phone that is not paired: refused, and nothing is written", LinkFailure.unknownDevice) {
            _ = try lab.assistant.machine.post(
                .file(description), role: .user, typedOn: sender, to: .devices([lab.phones[1].key, unpaired]), now: lab.now,
                entropy: &lab.entropy, messageID: "fi33copy")
        }
        let none = try? lab.assistant.machine.post(
            .file(description), role: .user, typedOn: sender, to: .devices([]), now: lab.now, entropy: &lab.entropy, messageID: "fi34copy")
        log.check("FI34 after FI33 nothing is owed for it; `.devices` naming no phone writes nothing",
                  lab.assistant.machine.owes(messageID: "fi33copy") == false && none?.isEmpty == true
                      && lab.assistant.machine.owes(messageID: "fi34copy") == false && lab.phones.map { $0.shown.count } == after)
    }

    private static func filesCipher(_ log: CheckLog) {
        var entropy = ScriptedEntropy(seed: "briglia-link/files")
        let plain = Array("Un file della chat, cifrato. ".utf8) + (0..<2_000).map { UInt8($0 & 0xff) }
        guard let sealed = try? BlobCipher.seal(plain, entropy: &entropy) else {
            log.check("FI1p a file is sealed", false)
            return
        }
        let description = BlobCipher.description(of: sealed, url: "https://example.invalid/x", mimeType: "application/pdf")
        log.check("FI1 sealed: the stored bytes are the ciphertext and the 16-byte tag; x names them, ox the file; 32-byte key, 12-byte nonce",
                  sealed.stored.count == plain.count + 16 && sealed.storedSHA256 == BlobCipher.sha256Hex(sealed.stored)
                      && sealed.originalSHA256 == BlobCipher.sha256Hex(plain) && sealed.keyHex.utf8.count == 64 && sealed.nonceHex.utf8.count == 24)
        log.check("FI2 decrypted with its description: the same bytes", (try? BlobCipher.decrypt(sealed.stored, description: description)) == plain)
        var flipped = sealed.stored
        flipped[3] ^= 0x01
        log.refused("FI3 one changed byte: refused by the hash, before anything is decrypted", BlobCipher.Failure.hashMismatch) {
            _ = try BlobCipher.decrypt(flipped, description: description)
        }
        // The hash made to match the changed bytes: the tag still refuses them.
        let forged = DirectMessage.FileDescription(
            url: description.url, mimeType: description.mimeType, keyHex: description.keyHex, nonceHex: description.nonceHex,
            encryptedSHA256: BlobCipher.sha256Hex(flipped), originalSHA256: nil)
        log.refused("FI4 changed bytes with a hash that matches them: refused by the tag", BlobCipher.Failure.unauthentic) {
            _ = try BlobCipher.decrypt(flipped, description: forged)
        }
        let otherKey = DirectMessage.FileDescription(
            url: description.url, mimeType: description.mimeType, keyHex: String(repeating: "ab", count: 32), nonceHex: description.nonceHex,
            encryptedSHA256: description.encryptedSHA256, originalSHA256: description.originalSHA256)
        log.refused("FI5 another key: refused by the tag", BlobCipher.Failure.unauthentic) {
            _ = try BlobCipher.decrypt(sealed.stored, description: otherKey)
        }
        let otherOriginal = DirectMessage.FileDescription(
            url: description.url, mimeType: description.mimeType, keyHex: description.keyHex, nonceHex: description.nonceHex,
            encryptedSHA256: description.encryptedSHA256, originalSHA256: String(repeating: "0", count: 64))
        log.refused("FI6 an ox that does not match the file: refused", BlobCipher.Failure.originalMismatch) {
            _ = try BlobCipher.decrypt(sealed.stored, description: otherOriginal)
        }
        var twice = ScriptedEntropy(seed: "briglia-link/files")
        let again = try? BlobCipher.seal(plain, entropy: &twice)
        var fresh = ScriptedEntropy(seed: "briglia-link/files-other")
        let other = try? BlobCipher.seal(plain, entropy: &fresh)
        log.check("FI7 the key and nonce come from the entropy: another draw, another key, nonce and stored hash",
                  again?.storedSHA256 == sealed.storedSHA256 && other.map { $0.keyHex != sealed.keyHex && $0.nonceHex != sealed.nonceHex && $0.storedSHA256 != sealed.storedSHA256 } == true)
        let text = BlobCipher.base64(sealed.stored)
        log.check("FI8 base64 for the relays: parsed back exactly; not canonical, cut or with other letters, refused",
                  BlobCipher.fromBase64(text) == sealed.stored && BlobCipher.fromBase64(String(text.dropLast())) == nil
                      && BlobCipher.fromBase64(text.replacingOccurrences(of: "+", with: "-")) == nil
                      && BlobCipher.fromBase64("QQ==") == [0x41] && BlobCipher.fromBase64("QR==") == nil)
    }

    private static func filesAuthorization(_ log: CheckLog) {
        var entropy = ScriptedEntropy(seed: "briglia-link/blossom")
        let key = CheckKeys.secret("upload key")
        let sha = String(repeating: "a1", count: 32)
        let now: Int64 = 1_800_000_000
        guard let header = try? BlossomAuth.header(.upload, sha256Hex: sha, now: now, secret: key, entropy: &entropy) else {
            log.check("FI9p an upload is authorized", false)
            return
        }
        log.check("FI9 an upload's authorization: `Nostr` and a kind 24242 event signed by the upload's key, for this hash, unexpired",
                  header.hasPrefix("Nostr ") && (try? BlossomAuth.check(header: header, .upload, sha256Hex: sha, now: now + 10)) == key.publicKey)
        log.refused("FI10 it does not authorize a delete", BlossomAuth.Failure.wrongAction) {
            _ = try BlossomAuth.check(header: header, .delete, sha256Hex: sha, now: now)
        }
        log.refused("FI11 nor another file", BlossomAuth.Failure.wrongHash) {
            _ = try BlossomAuth.check(header: header, .upload, sha256Hex: String(repeating: "b2", count: 32), now: now)
        }
        log.refused("FI12 nor after its hour", BlossomAuth.Failure.expired) {
            _ = try BlossomAuth.check(header: header, .upload, sha256Hex: sha, now: now + 3_601)
        }
        // One letter of the signed event changed: no longer the signer's.
        let raw = Data(base64Encoded: String(header.dropFirst(6))).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let tampered = "Nostr " + Data(raw.replacingOccurrences(of: "Briglia upload", with: "Briglia uploaD").utf8).base64EncodedString()
        log.refused("FI13 a changed event is not an authorization", BlossomAuth.Failure.notAnEvent) {
            _ = try BlossomAuth.check(header: tampered, .upload, sha256Hex: sha, now: now)
        }
    }

    private static func filesEnvelope(_ log: CheckLog) {
        let recipient = CheckKeys.secret("files recipient").publicKey
        let author = CheckKeys.secret("files author").publicKey
        let when = LinkTime(seconds: 1_800_000_000)
        let description = DirectMessage.FileDescription(
            url: "https://example.invalid/" + String(repeating: "c3", count: 32), mimeType: "audio/mp4",
            keyHex: String(repeating: "11", count: 32), nonceHex: String(repeating: "22", count: 12),
            encryptedSHA256: String(repeating: "c3", count: 32), originalSHA256: String(repeating: "d4", count: 32), encryptedSize: 1_234)
        func parsedBack(_ envelope: LinkEnvelope) throws -> LinkEnvelope {
            try LinkEnvelope(rumor: try envelope.rumor(from: author, to: recipient), recipient: recipient)
        }
        let named = LinkEnvelope(body: .file(description), sentAt: when, messageID: "0a0b0c0d0e0f1011", number: 3, generation: 0,
                                 fileName: "nota vocale.m4a", fileClass: .voice)
        let back = try? parsedBack(named)
        var sameFile = false
        if case .file(let parsed)? = back?.body { sameFile = parsed == description }
        log.check("FI14 a kind 15 with `name` and `as`: parsed back with both, and the file description unchanged",
                  sameFile && back?.fileName == "nota vocale.m4a" && back?.fileClass == .voice)
        log.refused("FI15 `name` on a text: refused", LinkEnvelope.Failure.misplaced("name")) {
            _ = try parsedBack(LinkEnvelope(body: .chat("ciao"), sentAt: when, messageID: "0a0b0c0d0e0f1012", fileName: "x"))
        }
        log.refused("FI16 a name with a control character: refused", LinkEnvelope.Failure.tag("name")) {
            _ = try parsedBack(LinkEnvelope(body: .file(description), sentAt: when, messageID: "0a0b0c0d0e0f1013", fileName: "a\u{7}b"))
        }
        // Read from a rumor built by hand: tags this build would not write.
        func rumor(kind: Int, content: String, extra: [[String]]) -> NostrRumor? {
            try? NostrRumor(kind: kind, tags: [["p", recipient.hex], ["bl", "1"], ["ts", "1"]] + extra, content: content, createdAt: 1, author: author)
        }
        let fileTags: [[String]] = [
            ["file-type", "image/jpeg"], ["encryption-algorithm", "aes-gcm"], ["decryption-key", description.keyHex],
            ["decryption-nonce", description.nonceHex], ["x", description.encryptedSHA256],
        ]
        log.refused("FI31 a `name` on a text as it arrives (not as this build would write it): refused", LinkEnvelope.Failure.misplaced("name")) {
            guard let made = rumor(kind: 14, content: "ciao", extra: [["name", "x.pdf"]]) else { throw LinkEnvelope.Failure.wrongKind }
            _ = try LinkEnvelope(rumor: made, recipient: recipient)
        }
        log.refused("FI17 an `as` this protocol does not define: refused", LinkEnvelope.Failure.tag("as")) {
            guard let made = rumor(kind: 15, content: description.url, extra: fileTags + [["as", "video"]]) else { throw LinkEnvelope.Failure.wrongKind }
            _ = try LinkEnvelope(rumor: made, recipient: recipient)
        }
        let inline = DirectMessage.FileDescription(
            url: DirectMessage.inlineURL, mimeType: "image/jpeg", keyHex: description.keyHex, nonceHex: description.nonceHex,
            encryptedSHA256: description.encryptedSHA256)
        let whole = LinkEnvelope(body: .inlineFile(inline, "QUJD"), sentAt: when, messageID: "0a0b0c0d0e0f1014", number: 4, generation: 0)
        let wholeBack = try? parsedBack(whole)
        var inlineRead = false
        if case .inlineFile(let parsed, let data)? = wholeBack?.body { inlineRead = parsed == inline && data == "QUJD" }
        let wire = try? whole.rumor(from: author, to: recipient)
        log.check("FI18 the relay fallback: kind 15 with `inline`, the data as its content and no URL anywhere; parsed back as an inline file",
                  inlineRead && wire?.kind == 15 && wire?.content == "QUJD"
                      && !(wire?.tags.contains { $0.contains(DirectMessage.inlineURL) } ?? true) && LinkText.values(wire?.tags ?? [], named: "inline") == ["1"])
        log.refused("FI19 inline content that is not base64: refused", LinkEnvelope.Failure.tag("inline")) {
            guard let made = rumor(kind: 15, content: "https://example.invalid/a", extra: fileTags + [["inline", "1"]]) else { throw LinkEnvelope.Failure.wrongKind }
            _ = try LinkEnvelope(rumor: made, recipient: recipient)
        }
        log.refused("FI20 inline with a fallback URL: refused", LinkEnvelope.Failure.misplaced("fallback")) {
            guard let made = rumor(kind: 15, content: "QUJD", extra: fileTags + [["inline", "1"], ["fallback", "https://example.invalid/b"]]) else {
                throw LinkEnvelope.Failure.wrongKind
            }
            _ = try LinkEnvelope(rumor: made, recipient: recipient)
        }
        log.refused("FI21 `inline` on a text: refused", LinkEnvelope.Failure.misplaced("inline")) {
            guard let made = rumor(kind: 14, content: "QUJD", extra: [["inline", "1"]]) else { throw LinkEnvelope.Failure.wrongKind }
            _ = try LinkEnvelope(rumor: made, recipient: recipient)
        }
        log.refused("FI22 a part of a file that is not inline: refused (only texts and inline files are split)", LinkEnvelope.Failure.misplaced("part")) {
            guard let made = rumor(kind: 15, content: description.url, extra: fileTags + [
                ["mid", "0a0b0c0d0e0f1015"], ["seq", "5"], ["part", "1/2", "0a0b0c0d0e0f1015"],
            ]) else { throw LinkEnvelope.Failure.wrongKind }
            _ = try LinkEnvelope(rumor: made, recipient: recipient)
        }
        log.accepted("FI23 a numbered part of an inline file is parsed") {
            guard let made = rumor(kind: 15, content: "QUJD", extra: fileTags + [
                ["inline", "1"], ["mid", "0a0b0c0d0e0f1016"], ["seq", "6"], ["part", "1/2", "0a0b0c0d0e0f1016"],
            ]) else { return false }
            let parsed = try LinkEnvelope(rumor: made, recipient: recipient)
            return parsed.part?.count == 2
        }
    }

    private static func filesInlineJourney(_ log: CheckLog) {
        let lab = Lab("files")
        let phone = lab.phones[0]
        guard lab.pair() else {
            log.check("FI24p paired", false)
            return
        }
        var entropy = ScriptedEntropy(seed: "briglia-link/inline")
        let plain = (0..<150_000).map { UInt8(($0 * 7) & 0xff) }
        guard let sealed = try? BlobCipher.seal(plain, entropy: &entropy) else {
            log.check("FI24p sealed", false)
            return
        }
        let description = BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: "audio/mp4")
        let data = BlobCipher.base64(sealed.stored)
        // Phone → assistant.
        let before = lab.assistant.processed.count
        if let effects = try? phone.machine.compose(.inlineFile(description, data), now: lab.now, entropy: &lab.entropy, fileName: "voce.m4a", fileClass: .voice) {
            phone.run(effects, lab)
            lab.settle()
        }
        let items = lab.assistant.processed.dropFirst(before)
        var joined = false
        if let item = items.first, case .inlineFile(let parsed, let text, _) = item.kind {
            joined = parsed == description && text == data && BlobCipher.fromBase64(text).flatMap { try? BlobCipher.decrypt($0, description: parsed) } == plain
                && item.receipts.count >= 2 && item.fileName == "voce.m4a" && item.fileClass == .voice
        }
        log.check("FI24 a 150 KB file through the relays from the phone: parts, handed to the assistant once, whole, with its name and class, and it opens",
                  items.count == 1 && joined && phone.machine.unanswered == 0)
        // Assistant → phone, with the entry's own id.
        let mid = "f11e000000000001"
        let shownBefore = phone.shown.count
        if let effects = try? lab.assistant.machine.post(
            .inlineFile(description, data), role: .assistant, to: .everyDevice, now: lab.now, entropy: &lab.entropy, messageID: mid,
            fileName: "voce.m4a", fileClass: .voice) {
            lab.assistant.run(effects, lab)
            lab.settle()
        }
        let entries = lab.assistant.machine.device(0).counter
        log.check("FI25 the same file to the phone: parts with consecutive numbers, shown once, whole",
                  phone.shown.count == shownBefore + 1 && phone.shown.last?.text == "inline \(sealed.storedSHA256) \(data.utf8.count)"
                      && phone.shown.last?.number == entries)
        log.check("FI26 the entry the host named is owed until the phone acknowledges it, then not",
                  lab.assistant.machine.owes(messageID: mid) == false && lab.assistant.machine.outbox.entries.isEmpty)
        // A text's part where a file's part belongs: the group is refused whole.
        let group = "f11e000000000002"
        let shown = phone.shown.count
        var mixed = ChunkAssembler()
        let part1 = mixed.take(LinkEnvelope.Part(index: 1, count: 2, group: group), text: "QUJD", number: 1, file: true)
        let part2 = mixed.take(LinkEnvelope.Part(index: 2, count: 2, group: group), text: "text", number: 2, file: false)
        log.check("FI27 a group is of one kind: a text's part does not complete a file's group", part1 == .incomplete && part2 == .broken && phone.shown.count == shown)
        // The same at the assistant: a text's part and an inline file's
        // part of one group, numbered in order, from the paired phone.
        let next = phone.machine.document.nextNumber
        let generation = phone.machine.document.generation
        let processedBefore = lab.assistant.processed.count
        func deliverRumor(_ kind: Int, _ content: String, _ extra: [[String]], _ number: Int64) {
            guard let rumor = try? NostrRumor(
                kind: kind, tags: [["p", lab.assistant.secret.publicKey.hex], ["bl", "1"], ["mid", group], ["gen", String(generation)],
                                   ["ts", "1"], ["seq", String(number)]] + extra,
                content: content, createdAt: lab.now.seconds, author: phone.key) else { return }
            lab.publish(Transmission(recipient: lab.assistant.secret.publicKey, rumor: rumor, delivery: .durable), author: phone.secret, from: lab.endpoint(of: phone))
            lab.settle()
        }
        deliverRumor(14, "abc", [["part", "1/2", group]], next)
        deliverRumor(15, "QUJD", [
            ["file-type", "image/jpeg"], ["encryption-algorithm", "aes-gcm"], ["decryption-key", String(repeating: "11", count: 32)],
            ["decryption-nonce", String(repeating: "22", count: 12)], ["x", String(repeating: "33", count: 32)],
            ["inline", "1"], ["part", "2/2", group],
        ], next + 1)
        log.check("FI28 at the assistant too: a group whose parts are a text's and a file's is never handed over",
                  lab.assistant.processed.count == processedBefore)
        var unowned = lab.assistant.machine
        lab.cut(lab.endpoint(of: phone))
        let held = "f11e000000000003"
        let first = (try? unowned.post(.chat("x"), to: .everyDevice, now: lab.now, entropy: &lab.entropy, messageID: held)) != nil
        log.check("FI29 an id the outgoing log does not hold is not owed; one it holds is owed and cannot be chosen again; an id that is not a token is refused",
                  unowned.owes(messageID: "f11e0000000000ff") == false && first && unowned.owes(messageID: held) == true
                      && (try? unowned.post(.chat("y"), to: .everyDevice, now: lab.now, entropy: &lab.entropy, messageID: held)) == nil
                      && (try? unowned.post(.chat("z"), to: .everyDevice, now: lab.now, entropy: &lab.entropy, messageID: "not a token")) == nil)
        let split = "f11e000000000004"
        let posted = (try? unowned.post(.inlineFile(description, data), to: .everyDevice, now: lab.now, entropy: &lab.entropy, messageID: split)) != nil
        let parts = unowned.outbox.entries.filter { $0.id.hasPrefix(split + ".") }.count
        log.check("FI30 a split file is owed while any of its parts is (its entries are `<id>.<part>`)",
                  posted && parts >= 2 && unowned.owes(messageID: split) == true && unowned.owes(messageID: "f11e00000000000") == false)
    }
}
