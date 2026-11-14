/// The door for gift wraps that arrive from relays, shared by both ends.
/// In this order:
///
/// 1. a wrap whose id was seen recently is dropped (the same event comes
///    from every relay of the set). An id is remembered only once the
///    wrap's own id and signature were verified: an event that merely
///    claims the id of a wrap, sent ahead of it by one relay, cannot make
///    the real wrap from the other relays look like a duplicate;
/// 2. when the budget for unknown wraps is used up, a wrap is dropped
///    unopened (plan §4.6: a leaked public key must not buy CPU time);
/// 3. `GiftWrap.unwrap`, with the caller's gate on the seal's signer;
/// 4. a stored wrap must carry an expiration, so relays are always asked
///    to forget it and a recorded request can outlive every copy;
/// 5. the rumor is read as a `LinkEnvelope` addressed to the recipient.
///
/// Every wrap that does not end as an envelope from an admitted signer is
/// charged to the budget. The budget cannot tell a stranger's wrap from a
/// paired phone's before opening it (the wrap's signer is random by
/// design), so while it is used up a paired phone's wrap is dropped too;
/// the phone's resend brings it back.
public struct LinkIntake: Sendable {
    public struct Opened: Sendable {
        /// Who signed the seal: the only sender identity there is.
        public let signer: LinkPublicKey
        public let envelope: LinkEnvelope
        /// True for a stored wrap (kind 1059), false for an ephemeral one.
        public let stored: Bool
        public let wrapID: String
        /// When relays were asked to forget the wrap; nil for an ephemeral one.
        public let expiresAt: Int64?
    }

    public enum Refusal: Sendable, Equatable {
        case duplicate
        /// Dropped unopened: too many unknown wraps this minute.
        case overBudget
        case wrap(GiftWrap.Failure)
        /// A stored wrap without an expiration.
        case noExpiration
        case envelope(LinkEnvelope.Failure)
    }

    public enum Outcome: Sendable {
        case opened(Opened)
        case refused(Refusal)
    }

    public static let defaultUnknownPerMinute = 30
    public static let defaultRemembered = 4_096

    private let unknownPerMinute: Int
    private let remembered: Int
    private var recent: [String] = []
    private var recentSet: Set<String> = []
    private var minute: Int64 = -1
    private var unknownThisMinute = 0
    private var unknownTotal = 0
    private var unopenedTotal = 0

    public init(unknownPerMinute: Int = LinkIntake.defaultUnknownPerMinute, remembered: Int = LinkIntake.defaultRemembered) {
        self.unknownPerMinute = unknownPerMinute
        self.remembered = remembered
    }

    /// Wraps that were opened, or tried, and were not from an admitted signer.
    public var unknownWraps: Int { unknownTotal }
    /// Wraps dropped without being opened.
    public var unopenedWraps: Int { unopenedTotal }

    public mutating func take(
        _ wrap: NostrEvent, recipient: LinkSecretKey, now: LinkTime, admits: (LinkPublicKey) -> Bool
    ) -> Outcome {
        // The id is 64 hex characters by construction of `NostrEvent`.
        guard !recentSet.contains(wrap.id) else { return .refused(.duplicate) }
        let thisMinute = now.seconds / 60
        if thisMinute != minute {
            minute = thisMinute
            unknownThisMinute = 0
        }
        guard unknownThisMinute < unknownPerMinute else {
            unopenedTotal += 1
            return .refused(.overBudget)
        }
        let refusal: Refusal
        do {
            let parcel = try GiftWrap.unwrap(wrap, recipient: recipient, now: now.seconds, acceptSigner: admits)
            remember(wrap.id)
            let stored = parcel.wrapKind == GiftWrap.durableKind
            if stored, parcel.expiresAt == nil {
                refusal = .noExpiration
            } else {
                do {
                    let envelope = try LinkEnvelope(rumor: parcel.rumor, recipient: recipient.publicKey)
                    return .opened(Opened(
                        signer: parcel.signer, envelope: envelope, stored: stored, wrapID: parcel.wrapID,
                        expiresAt: parcel.expiresAt))
                } catch let failure as LinkEnvelope.Failure {
                    refusal = .envelope(failure)
                } catch {
                    refusal = .envelope(.wrongKind)
                }
            }
        } catch let failure as GiftWrap.Failure {
            // Everything but these four was refused after the wrap's id
            // and signature had been verified.
            switch failure {
            case .notAGiftWrap, .wrapTooLarge, .notAddressedToRecipient, .wrapInvalid: break
            default: remember(wrap.id)
            }
            refusal = .wrap(failure)
        } catch {
            refusal = .wrap(.notAGiftWrap)
        }
        unknownThisMinute += 1
        unknownTotal += 1
        return .refused(refusal)
    }

    private mutating func remember(_ id: String) {
        recent.append(id)
        recentSet.insert(id)
        if recent.count > remembered {
            recentSet.remove(recent.removeFirst())
        }
    }
}
