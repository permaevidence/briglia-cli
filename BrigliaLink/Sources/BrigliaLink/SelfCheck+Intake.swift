import Foundation

extension BrigliaLinkSelfCheck {
    /// The door for gift wraps: duplicates, the budget for unknown wraps,
    /// the expiration rule, the envelope.
    static func checkIntake(_ log: CheckLog) {
        var entropy = ScriptedEntropy(seed: "intake")
        let now = LinkTime(seconds: 1_800_000_000)
        let me = CheckKeys.secret("intake-recipient")
        let friend = CheckKeys.secret("intake-friend")
        let stranger = CheckKeys.secret("intake-stranger")
        func wrap(_ text: String, by author: LinkSecretKey, to recipient: LinkPublicKey? = nil, delivery: GiftWrap.Delivery = .durable) -> NostrEvent? {
            let target = recipient ?? me.publicKey
            guard let rumor = try? LinkEnvelope(body: .chat(text), sentAt: now, messageID: "m", number: 1, generation: 0).rumor(from: author.publicKey, to: target)
            else { return nil }
            return try? GiftWrap.wrap(rumor, author: author, recipient: target, delivery: delivery, now: now.seconds, entropy: &entropy)
        }
        let admits: (LinkPublicKey) -> Bool = { $0 == friend.publicKey }
        func refusal(_ outcome: LinkIntake.Outcome) -> LinkIntake.Refusal? {
            if case .refused(let refusal) = outcome { return refusal }
            return nil
        }
        var door = LinkIntake(unknownPerMinute: 3, remembered: 2)
        guard let first = wrap("uno", by: friend), let second = wrap("due", by: friend), let third = wrap("tre", by: friend) else {
            log.check("IN0 wraps are built", false)
            return
        }
        var opened: LinkIntake.Opened?
        if case .opened(let found) = door.take(first, recipient: me, now: now, admits: admits) { opened = found }
        var text = ""
        if case .chat(let content)? = opened?.envelope.body { text = content }
        log.check("IN1 a wrap from an admitted signer is opened: the signer, the envelope, stored, its id and expiration",
                  opened?.signer == friend.publicKey && text == "uno" && opened?.stored == true && sameBytes(opened?.wrapID, first.id)
                      && opened?.expiresAt == now.seconds + LinkLimits.durableLifetimeSeconds)
        log.check("IN2 the same wrap again is dropped as a duplicate, unopened", refusal(door.take(first, recipient: me, now: now, admits: admits)) == .duplicate)
        _ = door.take(second, recipient: me, now: now, admits: admits)
        _ = door.take(third, recipient: me, now: now, admits: admits)
        var again = false
        if case .opened = door.take(first, recipient: me, now: now, admits: admits) { again = true }
        log.check("IN3 only a bounded number of ids is remembered: an old wrap comes through again (the ledger behind the door answers it)", again)
        log.check("IN4 wraps from the admitted signer cost nothing of the budget", door.unknownWraps == 0)
        // One relay delivers, ahead of a wrap, an event that claims its id.
        var fresh = LinkIntake()
        if let real = wrap("quattro", by: friend),
           let impostor = try? NostrEvent(json: real.encoded().replacingOccurrences(of: "\"content\":\"", with: "\"content\":\"A"), maximumBytes: 100_000) {
            let first = refusal(fresh.take(impostor, recipient: me, now: now, admits: admits))
            var through = false
            if case .opened = fresh.take(real, recipient: me, now: now, admits: admits) { through = true }
            var invalid = false
            if case .wrap(.wrapInvalid)? = first { invalid = true }
            log.check("IN14 an event that only claims a wrap's id is refused and does not make the real wrap a duplicate",
                      sameBytes(impostor.id, real.id) && invalid && through && fresh.unknownWraps == 1)
            log.check("IN15 the real wrap, once verified, is remembered", refusal(fresh.take(real, recipient: me, now: now, admits: admits)) == .duplicate)
        }
        intakeBudget(log, wrap, me, friend, stranger, now, admits)
        intakeRules(log, me, friend, now, admits)
    }

    private static func intakeBudget(
        _ log: CheckLog, _ wrap: (String, LinkSecretKey, LinkPublicKey?, GiftWrap.Delivery) -> NostrEvent?, _ me: LinkSecretKey,
        _ friend: LinkSecretKey, _ stranger: LinkSecretKey, _ now: LinkTime, _ admits: (LinkPublicKey) -> Bool
    ) {
        func refusal(_ outcome: LinkIntake.Outcome) -> LinkIntake.Refusal? {
            if case .refused(let refusal) = outcome { return refusal }
            return nil
        }
        var door = LinkIntake(unknownPerMinute: 3)
        let unknown = (0..<4).compactMap { wrap("x\($0)", stranger, nil, .durable) }
        guard unknown.count == 4, let mine = wrap("mine", friend, nil, .durable), let later = wrap("later", friend, nil, .durable),
              let elsewhere = wrap("elsewhere", friend, stranger.publicKey, .durable) else { return }
        let firstThree = unknown.prefix(3).map { refusal(door.take($0, recipient: me, now: now, admits: admits)) }
        log.check("IN5 a wrap whose seal is by an unknown key is refused at the gate and counted", firstThree.allSatisfy { $0 == .wrap(.signerNotAccepted) } && door.unknownWraps == 3)
        log.check("IN6 when the minute's budget of unknown wraps is used up, the next wrap is dropped unopened",
                  refusal(door.take(unknown[3], recipient: me, now: now, admits: admits)) == .overBudget && door.unopenedWraps == 1 && door.unknownWraps == 3)
        log.check("IN7 that also holds for a paired phone's wrap: the door cannot tell before opening", refusal(door.take(mine, recipient: me, now: now, admits: admits)) == .overBudget)
        var reopened = false
        if case .opened = door.take(mine, recipient: me, now: now.adding(seconds: 60), admits: admits) { reopened = true }
        log.check("IN8 in the next minute the budget is whole again, and a wrap dropped unopened was not remembered as seen", reopened)
        log.check("IN9 a wrap addressed to someone else is refused and charged",
                  refusal(door.take(elsewhere, recipient: me, now: now.adding(seconds: 60), admits: admits)) == .wrap(.notAddressedToRecipient) && door.unknownWraps == 4)
        log.check("IN10 a wrap that has expired is refused",
                  refusal(door.take(later, recipient: me, now: now.adding(seconds: LinkLimits.durableLifetimeSeconds), admits: admits)) == .wrap(.expired))
    }

    private static func intakeRules(_ log: CheckLog, _ me: LinkSecretKey, _ friend: LinkSecretKey, _ now: LinkTime, _ admits: (LinkPublicKey) -> Bool) {
        var entropy = ScriptedEntropy(seed: "intake-rules")
        func refusal(_ outcome: LinkIntake.Outcome) -> LinkIntake.Refusal? {
            if case .refused(let refusal) = outcome { return refusal }
            return nil
        }
        var door = LinkIntake()
        // A stored wrap without an expiration, as another client would build it.
        if let rumor = try? LinkEnvelope(body: .chat("x"), sentAt: now).rumor(from: friend.publicKey, to: me.publicKey),
           let seal = try? GiftWrap.makeSeal(rumor, author: friend, recipient: me.publicKey, now: now.seconds, entropy: &entropy) {
            let oneTime = LinkSecretKey.generate(entropy: &entropy)
            let content = (try? NIP44.encrypt(seal.encoded(), key: NIP44.conversationKey(secret: oneTime, peer: me.publicKey), entropy: &entropy)) ?? ""
            let bare = try? NostrEvent.signed(kind: 1059, tags: [["p", me.publicKey.hex]], content: content, createdAt: now.seconds, secret: oneTime, entropy: &entropy)
            let fleeting = try? NostrEvent.signed(kind: 21059, tags: [["p", me.publicKey.hex]], content: content, createdAt: now.seconds, secret: oneTime, entropy: &entropy)
            log.check("IN11 a stored wrap without an expiration is refused", bare.map { refusal(door.take($0, recipient: me, now: now, admits: admits)) } == .some(.noExpiration))
            var opened: LinkIntake.Opened?
            if let fleeting, case .opened(let found) = door.take(fleeting, recipient: me, now: now, admits: admits) { opened = found }
            log.check("IN12 an ephemeral wrap needs none", opened?.stored == false && opened?.expiresAt == nil)
        }
        // A valid wrap whose rumor is not an envelope of this protocol.
        if let note = try? NostrRumor(kind: 14, tags: [["p", me.publicKey.hex]], content: "plain NIP-17", createdAt: now.seconds, author: friend.publicKey),
           let wrap = try? GiftWrap.wrap(note, author: friend, recipient: me.publicKey, delivery: .durable, now: now.seconds, entropy: &entropy) {
            log.check("IN13 a plain NIP-17 message without the link's version tag is refused, and charged",
                      refusal(door.take(wrap, recipient: me, now: now, admits: admits)) == .envelope(.version) && door.unknownWraps == 2)
        }
    }
}
