/// Size limits of the three layers (plan §4.6). Checked on what is actually
/// built: JSON escaping, padding and the nested base64 mean the length of
/// the text alone proves nothing.
public enum LinkLimits {
    /// One gift wrap, measured on the serialized event the relay receives.
    public static let wrapBytes = 60_000
    /// The plaintext of each encryption layer (rumor JSON, seal JSON): the
    /// limit of NIP-44's original format.
    public static let layerPlaintextBytes = NIP44.maximumPlaintextBytes
    /// How far `created_at` of a seal or a wrap is moved into the past.
    public static let timestampJitterSeconds: UInt64 = 600
    /// NIP-40 expiration of a stored gift wrap.
    public static let durableLifetimeSeconds: Int64 = 7 * 24 * 3600
}

/// NIP-40: `["expiration", "<unix seconds>"]`.
public enum Expiration {
    public static let tagName = "expiration"

    public static func tag(at timestamp: Int64) -> [String] {
        [tagName, String(timestamp)]
    }

    /// The expiration of a tag list: nil when there is none. More than one,
    /// or one that is not a plain non-negative decimal number, is malformed.
    public static func value(in tags: [[String]]) throws -> Int64? {
        let found = LinkText.tags(tags, named: tagName)
        guard let tag = found.first else { return nil }
        guard found.count == 1, tag.count >= 2 else { throw GiftWrap.Failure.malformedExpiration }
        let text = tag[1]
        guard !text.isEmpty, text.utf8.count <= 16, text.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let value = Int64(text) else { throw GiftWrap.Failure.malformedExpiration }
        return value
    }
}

/// NIP-59 gift wrap as Briglia Link uses it (plan §4.2):
///
///     rumor (unsigned, the content)
///       → seal, kind 13, signed by the author, encrypted author → recipient
///         → wrap, kind 1059 (stored) or 21059 (ephemeral), signed by a
///           one-time key, encrypted one-time key → recipient, `p` = recipient
///
/// Deliberate choices, all inside what the NIPs allow or the plan states:
/// the seal has no tags (NIP-59's MUST; the expiration is on the wrap only);
/// `created_at` of seal and wrap is moved at most 10 minutes into the past,
/// independently, never into the future; a stored wrap expires after 7 days.
public enum GiftWrap {
    public static let sealKind = 13
    public static let durableKind = 1059
    public static let ephemeralKind = 21059

    public enum Delivery: Sendable, Equatable {
        /// Stored by relays, kind 1059, with a NIP-40 expiration.
        case durable
        /// Not stored, kind 21059, no expiration.
        case ephemeral
    }

    public enum Failure: Error, Equatable, Sendable {
        // building
        /// `now` is negative or beyond what an event can carry.
        case clock
        case rumorAuthorMismatch
        case rumorTooLarge
        case sealTooLarge
        case wrapTooLarge
        // receiving
        case notAGiftWrap
        case notAddressedToRecipient
        case malformedExpiration
        case expired
        case wrapInvalid(NostrFailure)
        case wrapUndecryptable(NIP44.Failure)
        case sealMalformed(NostrFailure)
        case sealKind
        case sealHasTags
        case sealInvalid(NostrFailure)
        case signerNotAccepted
        case sealUndecryptable(NIP44.Failure)
        case rumorMalformed(NostrFailure)
        case rumorNotBySealSigner
    }

    public struct Unwrapped: Sendable, Equatable {
        public let rumor: NostrRumor
        /// Who signed the seal: the only authenticated sender identity.
        public let signer: LinkPublicKey
        public let wrapID: String
        public let wrapKind: Int
        public let expiresAt: Int64?
    }

    // MARK: Building

    /// Seals `rumor` as `author` and wraps it for `recipient`.
    public static func wrap(
        _ rumor: NostrRumor, author: LinkSecretKey, recipient: LinkPublicKey, delivery: Delivery,
        now: Int64, entropy: inout some LinkEntropySource
    ) throws -> NostrEvent {
        let wrap = try assemble(rumor, author: author, recipient: recipient, delivery: delivery, now: now, entropy: &entropy)
        guard wrap.encodedByteCount <= LinkLimits.wrapBytes else { throw Failure.wrapTooLarge }
        return wrap
    }

    /// The seal of `rumor`: kind 13, no tags, signed by `author`.
    static func makeSeal(
        _ rumor: NostrRumor, author: LinkSecretKey, recipient: LinkPublicKey,
        now: Int64, entropy: inout some LinkEntropySource
    ) throws -> NostrEvent {
        guard LinkText.same(rumor.pubkey, author.publicKey.hex) else { throw Failure.rumorAuthorMismatch }
        let rumorText = rumor.encoded()
        guard rumorText.utf8.count <= LinkLimits.layerPlaintextBytes else { throw Failure.rumorTooLarge }
        let key = try NIP44.conversationKey(secret: author, peer: recipient)
        let content = try NIP44.encrypt(rumorText, key: key, entropy: &entropy)
        let createdAt = jittered(now, entropy: &entropy)
        return try NostrEvent.signed(
            kind: sealKind, tags: [], content: content, createdAt: createdAt, secret: author, entropy: &entropy)
    }

    /// Everything but the final size check, so the self-check can build an
    /// oversized wrap that `unwrap` must refuse.
    static func assemble(
        _ rumor: NostrRumor, author: LinkSecretKey, recipient: LinkPublicKey, delivery: Delivery,
        now: Int64, entropy: inout some LinkEntropySource
    ) throws -> NostrEvent {
        guard now >= 0, now <= EventBody.maximumTimestamp - LinkLimits.durableLifetimeSeconds else { throw Failure.clock }
        let seal = try makeSeal(rumor, author: author, recipient: recipient, now: now, entropy: &entropy)
        let sealText = seal.encoded()
        guard sealText.utf8.count <= LinkLimits.layerPlaintextBytes else { throw Failure.sealTooLarge }
        // A new key for every wrap: relays cannot link two wraps by signer.
        let oneTime = LinkSecretKey.generate(entropy: &entropy)
        let key = try NIP44.conversationKey(secret: oneTime, peer: recipient)
        let content = try NIP44.encrypt(sealText, key: key, entropy: &entropy)
        var tags = [["p", recipient.hex]]
        if delivery == .durable { tags.append(Expiration.tag(at: now + LinkLimits.durableLifetimeSeconds)) }
        let createdAt = jittered(now, entropy: &entropy)
        return try NostrEvent.signed(
            kind: delivery == .durable ? durableKind : ephemeralKind, tags: tags, content: content,
            createdAt: createdAt, secret: oneTime, entropy: &entropy)
    }

    /// `now` moved 0...600 seconds into the past, never below zero.
    static func jittered(_ now: Int64, entropy: inout some LinkEntropySource) -> Int64 {
        let jitter = Int64(LinkWire.uniform(upTo: LinkLimits.timestampJitterSeconds, entropy: &entropy))
        return max(0, now - jitter)
    }

    // MARK: Receiving

    /// Opens a gift wrap addressed to `recipient`. The order is fixed:
    ///
    /// 1. kind, size, the single `p` tag naming the recipient;
    /// 2. the wrap's own id and signature (NIP-44: before any decryption);
    /// 3. the expiration, against the caller's clock;
    /// 4. the seal: kind 13, no tags, id and signature;
    /// 5. `acceptSigner(seal signer)`: the caller's paired-key gate. A seal
    ///    by anyone else is dropped here, before its content is decrypted;
    /// 6. the rumor: unsigned, its id correct, its author the seal's signer
    ///    (otherwise anyone could put another author's name on a rumor).
    public static func unwrap(
        _ wrap: NostrEvent, recipient: LinkSecretKey, now: Int64,
        acceptSigner: (LinkPublicKey) -> Bool
    ) throws -> Unwrapped {
        guard wrap.kind == durableKind || wrap.kind == ephemeralKind else { throw Failure.notAGiftWrap }
        guard wrap.encodedByteCount <= LinkLimits.wrapBytes else { throw Failure.wrapTooLarge }
        let addressees = LinkText.tags(wrap.tags, named: "p")
        guard addressees.count == 1, addressees[0].count >= 2,
              LinkText.same(addressees[0][1], recipient.publicKey.hex) else {
            throw Failure.notAddressedToRecipient
        }
        let oneTime: LinkPublicKey
        do {
            oneTime = try wrap.verify()
        } catch let failure as NostrFailure {
            throw Failure.wrapInvalid(failure)
        }
        let expiresAt = try Expiration.value(in: wrap.tags)
        if let expiresAt, expiresAt <= now { throw Failure.expired }

        let sealText: String
        do {
            sealText = try NIP44.decrypt(wrap.content, key: NIP44.conversationKey(secret: recipient, peer: oneTime))
        } catch let failure as NIP44.Failure {
            throw Failure.wrapUndecryptable(failure)
        }
        let seal: NostrEvent
        do {
            seal = try NostrEvent(json: sealText, maximumBytes: LinkLimits.layerPlaintextBytes)
        } catch let failure as NostrFailure {
            throw Failure.sealMalformed(failure)
        }
        guard seal.kind == sealKind else { throw Failure.sealKind }
        guard seal.tags.isEmpty else { throw Failure.sealHasTags }
        let signer: LinkPublicKey
        do {
            signer = try seal.verify()
        } catch let failure as NostrFailure {
            throw Failure.sealInvalid(failure)
        }
        guard acceptSigner(signer) else { throw Failure.signerNotAccepted }

        let rumorText: String
        do {
            rumorText = try NIP44.decrypt(seal.content, key: NIP44.conversationKey(secret: recipient, peer: signer))
        } catch let failure as NIP44.Failure {
            throw Failure.sealUndecryptable(failure)
        }
        let rumor: NostrRumor
        do {
            rumor = try NostrRumor(json: rumorText, maximumBytes: LinkLimits.layerPlaintextBytes)
        } catch let failure as NostrFailure {
            throw Failure.rumorMalformed(failure)
        }
        guard LinkText.same(rumor.pubkey, signer.hex) else { throw Failure.rumorNotBySealSigner }
        return Unwrapped(rumor: rumor, signer: signer, wrapID: wrap.id, wrapKind: wrap.kind, expiresAt: expiresAt)
    }
}
