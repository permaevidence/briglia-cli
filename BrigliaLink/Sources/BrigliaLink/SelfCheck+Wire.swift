import Foundation

extension BrigliaLinkSelfCheck {
    /// The relay message codec and the per-relay session.
    static func checkWire(_ log: CheckLog) {
        var entropy = ScriptedEntropy(seed: "wire")
        let secret = CheckKeys.secret("wire-client")
        guard let event = try? NostrEvent.signed(kind: 1059, tags: [["p", secret.publicKey.hex]], content: "x", createdAt: 100, secret: secret, entropy: &entropy) else {
            log.check("RW0 an event is signed", false)
            return
        }
        wireFrames(log, event)
        wireRefusals(log, event)
        wireAdditions(log, event, secret)
        wireFilters(log, event, secret)
        wireSession(log, event, secret)
        wireSessionAuth(log, event, secret)
    }

    private static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    private static func wireFrames(_ log: CheckLog, _ event: NostrEvent) {
        let filter = RelayFilter(kinds: [1059, 21059], recipients: [event.pubkey], since: 50, limit: 10)
        let client: [(String, ClientFrame, String)] = [
            ("EVENT", .publish(event), "[\"EVENT\"," + event.encoded() + "]"),
            ("REQ", .request(subscription: "bl", filters: [filter]),
             "[\"REQ\",\"bl\",{\"kinds\":[1059,21059],\"#p\":[\"" + event.pubkey + "\"],\"since\":50,\"limit\":10}]"),
            ("CLOSE", .finish(subscription: "bl"), "[\"CLOSE\",\"bl\"]"),
            ("AUTH", .authenticate(event), "[\"AUTH\"," + event.encoded() + "]"),
        ]
        for (label, frame, text) in client {
            log.check("RW1 a client \(label) frame is written as NIP-01 says", sameBytes(frame.encoded(), text))
            log.check("RW2 and read back as the same frame (\(label))", (try? ClientFrame(frame: bytes(text))) == frame)
        }
        let id = String(repeating: "ab", count: 32)
        let relay: [(String, RelayFrame, String)] = [
            ("EVENT", .event(subscription: "bl", event: event), "[\"EVENT\",\"bl\"," + event.encoded() + "]"),
            ("OK", .ok(eventID: id, accepted: true, message: ""), "[\"OK\",\"" + id + "\",true,\"\"]"),
            ("OK false", .ok(eventID: id, accepted: false, message: "blocked: no"), "[\"OK\",\"" + id + "\",false,\"blocked: no\"]"),
            ("EOSE", .endOfStored(subscription: "bl"), "[\"EOSE\",\"bl\"]"),
            ("CLOSED", .closed(subscription: "bl", message: "auth-required: x"), "[\"CLOSED\",\"bl\",\"auth-required: x\"]"),
            ("NOTICE", .notice("hello"), "[\"NOTICE\",\"hello\"]"),
            ("AUTH", .challenge("c-1"), "[\"AUTH\",\"c-1\"]"),
        ]
        for (label, frame, text) in relay {
            log.check("RW3 a relay \(label) frame is written as NIP-01 says", sameBytes(frame.encoded(), text))
            log.check("RW4 and read back as the same frame (\(label))", (try? RelayFrame(frame: bytes(text))) == frame)
        }
        log.check("RW5 a frame with spaces between its elements is read", (try? RelayFrame(frame: bytes(" [ \"EOSE\" , \"bl\" ] "))) == .endOfStored(subscription: "bl"))
        let reasons: [(String, RelayWire.Reason)] = [
            ("", .none), ("duplicate: have it", .duplicate), ("pow: 20 bits", .proofOfWork), ("blocked: no", .blocked),
            ("rate-limited: slow", .rateLimited), ("invalid: sig", .invalid), ("restricted: paid", .restricted),
            ("mute: x", .mute), ("error: db", .error), ("auth-required: please", .authRequired), ("whatever", .other),
            ("Duplicate: upper case is not the prefix", .other),
        ]
        log.check("RW6 the prefix of an OK or CLOSED message is read by bytes",
                  reasons.allSatisfy { RelayWire.Reason(message: $0.0) == $0.1 })
    }

    private static func wireRefusals(_ log: CheckLog, _ event: NostrEvent) {
        let id = String(repeating: "ab", count: 32)
        let cases: [(String, String, RelayWire.Failure)] = [
            ("an object", "{}", .notAnArray), ("an empty array", "[]", .notAnArray), ("a number first", "[1,\"bl\"]", .notAnArray),
            ("an unknown label", "[\"COUNT\",\"bl\"]", .unknownLabel), ("a lower-case label", "[\"eose\",\"bl\"]", .unknownLabel),
            ("EOSE with two more elements", "[\"EOSE\",\"bl\",\"x\"]", .arity), ("EVENT without the event", "[\"EVENT\",\"bl\"]", .arity),
            ("OK with three elements", "[\"OK\",\"" + id + "\",true]", .arity),
            ("an empty subscription id", "[\"EOSE\",\"\"]", .shape("subscription")),
            ("a subscription id of 65 bytes", "[\"EOSE\",\"" + String(repeating: "s", count: 65) + "\"]", .shape("subscription")),
            ("OK with a short event id", "[\"OK\",\"abcd\",true,\"\"]", .shape("event id")),
            ("OK with an upper-case event id", "[\"OK\",\"" + id.uppercased() + "\",true,\"\"]", .shape("event id")),
            ("OK with a text for the flag", "[\"OK\",\"" + id + "\",\"true\",\"\"]", .shape("accepted")),
            ("OK with a message of 1,025 bytes", "[\"OK\",\"" + id + "\",true,\"" + String(repeating: "m", count: 1_025) + "\"]", .shape("message")),
            ("NOTICE with a number", "[\"NOTICE\",1]", .shape("message")),
            ("AUTH with an empty challenge", "[\"AUTH\",\"\"]", .shape("challenge")),
            ("AUTH with a challenge of 513 bytes", "[\"AUTH\",\"" + String(repeating: "c", count: 513) + "\"]", .shape("challenge")),
            ("EVENT whose event lacks its signature", "[\"EVENT\",\"bl\",{\"id\":\"" + event.id + "\",\"pubkey\":\"" + event.pubkey + "\",\"created_at\":1,\"kind\":1,\"tags\":[],\"content\":\"\"}]", .event(.missing("sig"))),
            ("EVENT whose event has an extra member", "[\"EVENT\",\"bl\"," + event.encoded().dropLast() + ",\"x\":1}]", .event(.unexpected("x"))),
            ("text after the frame", "[\"EOSE\",\"bl\"]x", .json(.trailingCharacters)),
        ]
        for (index, (what, text, failure)) in cases.enumerated() {
            log.refused("RW7 a relay frame that is \(what) is refused (case \(index + 1))", failure) { _ = try RelayFrame(frame: bytes(text)) }
        }
        // The raw size is checked before anything is parsed.
        let padding = String(repeating: " ", count: RelayWire.maximumFrameBytes)
        log.refused("RW8 a frame of more raw bytes than the limit is refused unparsed, also when its JSON is small", RelayWire.Failure.tooLarge) {
            _ = try RelayFrame(frame: bytes("[\"EOSE\",\"bl\"]" + padding))
        }
        log.refused("RW8 and so is one that is not JSON at all", RelayWire.Failure.tooLarge) {
            _ = try RelayFrame(frame: [UInt8](repeating: 0xff, count: RelayWire.maximumFrameBytes + 1))
        }
        log.check("RW9 a frame of exactly the limit is read", (try? RelayFrame(frame: bytes("[\"EOSE\",\"bl\"]" + String(padding.dropLast(13))))) != nil)
        let clientCases: [(String, String, RelayWire.Failure)] = [
            ("REQ without a filter", "[\"REQ\",\"bl\"]", .arity), ("REQ with five filters", "[\"REQ\",\"bl\",{},{},{},{},{}]", .arity),
            ("REQ whose filter has a member this profile does not use", "[\"REQ\",\"bl\",{\"authors\":[]}]", .shape("filter")),
            ("REQ whose filter has a kind above 65,535", "[\"REQ\",\"bl\",{\"kinds\":[70000]}]", .shape("kinds")),
            ("REQ whose #p is not 64 hex", "[\"REQ\",\"bl\",{\"#p\":[\"abc\"]}]", .shape("#p")),
            ("REQ with a limit of 0", "[\"REQ\",\"bl\",{\"limit\":0}]", .shape("limit")),
            ("REQ with a negative since", "[\"REQ\",\"bl\",{\"since\":-1}]", .shape("since")),
            ("a relay's EOSE", "[\"EOSE\",\"bl\"]", .unknownLabel),
        ]
        for (index, (what, text, failure)) in clientCases.enumerated() {
            log.refused("RW10 a client frame that is \(what) is refused (case \(index + 1))", failure) { _ = try ClientFrame(frame: bytes(text)) }
        }
    }

    /// Optional elements a relay may add at the end of three replies: a value
    /// after the message of `OK` and `CLOSED` (NIP-01, 2026-11-05) and an array
    /// of hints on `EOSE` (NIP-67). Everything else keeps its exact count.
    private static func wireAdditions(_ log: CheckLog, _ event: NostrEvent, _ secret: LinkSecretKey) {
        let id = event.id
        let slow = "rate-limited: slow down there chief"
        let longer: [(String, String, RelayFrame)] = [
            ("EOSE with the hint finish", "[\"EOSE\",\"bl\",[\"finish\"]]", .endOfStored(subscription: "bl")),
            ("EOSE with the hint more", "[\"EOSE\",\"bl\",[\"more\"]]", .endOfStored(subscription: "bl")),
            ("EOSE with two hints", "[\"EOSE\",\"bl\",[\"auth\",\"finish\"]]", .endOfStored(subscription: "bl")),
            ("EOSE with no hint in the array", "[\"EOSE\",\"bl\",[]]", .endOfStored(subscription: "bl")),
            ("EOSE with a hint nobody has defined yet", "[\"EOSE\",\"bl\",[\"later\",1]]", .endOfStored(subscription: "bl")),
            ("EOSE with an element after the hints", "[\"EOSE\",\"bl\",[\"finish\"],\"x\"]", .endOfStored(subscription: "bl")),
            ("OK refused with a wait", "[\"OK\",\"" + id + "\",false,\"" + slow + "\",\"1000\"]", .ok(eventID: id, accepted: false, message: slow)),
            ("OK accepted with a value", "[\"OK\",\"" + id + "\",true,\"\",\"x\"]", .ok(eventID: id, accepted: true, message: "")),
            ("OK with two elements after the message", "[\"OK\",\"" + id + "\",true,\"\",\"x\",{\"a\":1}]", .ok(eventID: id, accepted: true, message: "")),
            ("CLOSED with a wait", "[\"CLOSED\",\"bl\",\"" + slow + "\",\"2500\"]", .closed(subscription: "bl", message: slow)),
        ]
        for (what, text, frame) in longer {
            log.check("RW37 \(what) is read as the reply without it", (try? RelayFrame(frame: bytes(text))) == frame)
        }
        let refused: [(String, String, RelayWire.Failure)] = [
            ("EOSE without a subscription", "[\"EOSE\"]", .arity),
            ("CLOSED without a message", "[\"CLOSED\",\"bl\"]", .arity),
            ("EVENT with an element after the event", "[\"EVENT\",\"bl\"," + event.encoded() + ",\"x\"]", .arity),
            ("NOTICE with an element after the message", "[\"NOTICE\",\"hello\",\"x\"]", .arity),
            ("AUTH with an element after the challenge", "[\"AUTH\",\"c-1\",\"x\"]", .arity),
            ("longer EOSE with an empty subscription id", "[\"EOSE\",\"\",[\"finish\"]]", .shape("subscription")),
            ("longer OK with a text for the flag", "[\"OK\",\"" + id + "\",\"true\",\"\",\"1000\"]", .shape("accepted")),
            ("longer CLOSED with a number for the message", "[\"CLOSED\",\"bl\",1,\"2500\"]", .shape("message")),
        ]
        for (what, text, failure) in refused {
            log.refused("RW38 a relay frame that is \(what) is refused", failure) { _ = try RelayFrame(frame: bytes(text)) }
        }
        log.refused("RW38 a client's CLOSE keeps its exact count", RelayWire.Failure.arity) { _ = try ClientFrame(frame: bytes("[\"CLOSE\",\"bl\",[\"finish\"]]")) }
        log.refused("RW39 what is read past still counts toward the size limit", RelayWire.Failure.tooLarge) {
            _ = try RelayFrame(frame: bytes("[\"EOSE\",\"bl\",[\"" + String(repeating: "h", count: RelayWire.maximumFrameBytes) + "\"]]"))
        }
        var entropy = ScriptedEntropy(seed: "wire-additions")
        var session = RelaySession(address: "wss://relay.example", subscription: "bl", filter: RelayFilter(kinds: [1059], recipients: [secret.publicKey.hex]))
        _ = session.connectionUp()
        _ = session.publish(event)
        func feed(_ text: String) -> [RelaySession.Output] {
            session.received(bytes(text), secret: secret, now: LinkTime(seconds: 1_800_000_000), entropy: &entropy)
        }
        var caughtUp = false, answered = false, ended = false
        if case .caughtUp? = feed("[\"EOSE\",\"bl\",[\"finish\"]]").first { caughtUp = true }
        if case .published(let got, false, .rateLimited)? = feed("[\"OK\",\"" + id + "\",false,\"" + slow + "\",\"1000\"]").first { answered = sameBytes(got, id) }
        if case .subscriptionEnded(.rateLimited)? = feed("[\"CLOSED\",\"bl\",\"" + slow + "\",\"2500\"]").first { ended = true }
        log.check("RW40 the session acts on the longer replies: caught up, publish answered, subscription ended, nothing refused",
                  caughtUp && answered && ended && session.unanswered == 0 && session.health.refusedFrames == 0,
                  "caught up \(caughtUp), answered \(answered), ended \(ended), refused \(session.health.refusedFrames)")
    }

    private static func wireFilters(_ log: CheckLog, _ event: NostrEvent, _ secret: LinkSecretKey) {
        let other = CheckKeys.secret("wire-other").publicKey.hex
        log.check("RW11 a filter matches by kind, #p and since",
                  RelayFilter(kinds: [1059], recipients: [event.pubkey], since: 100).matches(event)
                      && RelayFilter(kinds: [], recipients: []).matches(event))
        log.check("RW12 and refuses another kind, another recipient, an older event",
                  !RelayFilter(kinds: [21059], recipients: []).matches(event) && !RelayFilter(kinds: [], recipients: [other]).matches(event)
                      && !RelayFilter(kinds: [], recipients: [], since: 101).matches(event))
    }

    private static func transmits(_ outputs: [RelaySession.Output]) -> [String] {
        outputs.compactMap { output in
            if case .transmit(let frame) = output { return frame }
            return nil
        }
    }

    private static func wireSession(_ log: CheckLog, _ event: NostrEvent, _ secret: LinkSecretKey) {
        var entropy = ScriptedEntropy(seed: "wire-session")
        let now = LinkTime(seconds: 1_800_000_000)
        let filter = RelayFilter(kinds: [1059], recipients: [secret.publicKey.hex])
        var session = RelaySession(address: "wss://relay.example", subscription: "bl", filter: filter)
        log.check("RW13 nothing is published while the connection is down", session.publish(event).isEmpty && session.unanswered == 0)
        let up = transmits(session.connectionUp())
        log.check("RW14 when the connection comes up the session subscribes", up.count == 1 && sameBytes(up.first, ClientFrame.request(subscription: "bl", filters: [filter]).encoded()))
        let sent = transmits(session.publish(event))
        log.check("RW15 a publish is one EVENT frame and counts as unanswered", sent.count == 1 && sameBytes(sent.first, ClientFrame.publish(event).encoded()) && session.unanswered == 1)
        func feed(_ frame: RelayFrame) -> [RelaySession.Output] {
            session.received(bytes(frame.encoded()), secret: secret, now: now, entropy: &entropy)
        }
        var accepted = false
        if case .published(let id, true, .none)? = feed(.ok(eventID: event.id, accepted: true, message: "")).first { accepted = sameBytes(id, event.id) }
        log.check("RW16 published means the relay's OK came back", accepted && session.unanswered == 0 && session.health.accepted == 1)
        log.check("RW17 an OK for an event that was not published is ignored", feed(.ok(eventID: String(repeating: "cd", count: 32), accepted: true, message: "")).isEmpty)
        _ = session.publish(event)
        var refused = false
        if case .published(_, false, .blocked)? = feed(.ok(eventID: event.id, accepted: false, message: "blocked: no")).first { refused = true }
        log.check("RW18 a refusal is reported with its reason and counted", refused && session.health.refused == 1)
        var delivered = false
        if case .event(let got)? = feed(.event(subscription: "bl", event: event)).first { delivered = got == event }
        log.check("RW19 an event on our subscription is handed up", delivered)
        var foreign = false
        if case .refused? = feed(.event(subscription: "other", event: event)).first { foreign = true }
        log.check("RW20 an event on a subscription we did not make is dropped", foreign)
        var caughtUp = false
        if case .caughtUp? = feed(.endOfStored(subscription: "bl")).first { caughtUp = true }
        log.check("RW21 EOSE on our subscription is reported", caughtUp)
        var garbage = false
        if case .refused(.tooLarge)? = session.received([UInt8](repeating: 0x20, count: RelayWire.maximumFrameBytes + 1), secret: secret, now: now, entropy: &entropy).first { garbage = true }
        log.check("RW22 an oversized frame is refused and counted, and the session goes on", garbage && session.health.refusedFrames == 2 && session.isUp)
        var ended = false
        if case .subscriptionEnded(.rateLimited)? = feed(.closed(subscription: "bl", message: "rate-limited: slow down")).first { ended = true }
        log.check("RW23 a CLOSED for another reason than authentication ends the subscription", ended)
        var full = RelaySession(address: "wss://relay.example", subscription: "bl", filter: filter)
        _ = full.connectionUp()
        for _ in 0..<RelaySession.maximumAwaiting { _ = full.publish(event) }
        log.check("RW24 no more than \(RelaySession.maximumAwaiting) publishes wait for an answer", full.publish(event).isEmpty && full.unanswered == RelaySession.maximumAwaiting)
        full.connectionDown()
        log.check("RW25 a connection that went down forgets what was unanswered", full.unanswered == 0 && !full.isUp)
    }

    private static func wireSessionAuth(_ log: CheckLog, _ event: NostrEvent, _ secret: LinkSecretKey) {
        var entropy = ScriptedEntropy(seed: "wire-auth")
        let now = LinkTime(seconds: 1_800_000_000)
        var session = RelaySession(address: "wss://relay.example", subscription: "bl", filter: RelayFilter(kinds: [1059], recipients: [secret.publicKey.hex]))
        _ = session.connectionUp()
        func feed(_ frame: RelayFrame) -> [RelaySession.Output] {
            session.received(bytes(frame.encoded()), secret: secret, now: now, entropy: &entropy)
        }
        let closed = feed(.closed(subscription: "bl", message: "auth-required: sign in"))
        log.check("RW26 a CLOSED auth-required before any challenge is kept in mind, not answered", closed.isEmpty && !session.isAuthenticated)
        _ = session.publish(event)
        let refusedPublish = feed(.ok(eventID: event.id, accepted: false, message: "auth-required: sign in"))
        log.check("RW27 a publish refused for authentication is kept for later", refusedPublish.isEmpty && session.unanswered == 0)
        let answer = transmits(feed(.challenge("challenge-7")))
        var authEvent: NostrEvent?
        if let frame = answer.first, case .authenticate(let signed)? = try? ClientFrame(frame: bytes(frame)) { authEvent = signed }
        let verified = authEvent.flatMap { try? RelayAuth.verify($0, challenge: "challenge-7", relayURL: "wss://relay.example", now: now.seconds) }
        log.check("RW28 the challenge is answered with an AUTH event the relay can verify", answer.count == 1 && sameBytes(verified?.hex, secret.publicKey.hex))
        log.check("RW29 a second challenge while the first is unanswered is not signed again", feed(.challenge("challenge-8")).isEmpty)
        let after = transmits(feed(.ok(eventID: authEvent?.id ?? "", accepted: true, message: "")))
        log.check("RW30 when the relay accepts it, the subscription is asked again and the kept publish is transmitted again",
                  session.isAuthenticated && after.count == 2 && session.unanswered == 1
                      && after.contains { sameBytes($0, ClientFrame.publish(event).encoded()) })
        var denied = RelaySession(address: "wss://relay.example", subscription: "bl", filter: RelayFilter(kinds: [1059], recipients: []))
        _ = denied.connectionUp()
        let deniedAnswer = transmits(denied.received(bytes(RelayFrame.challenge("c").encoded()), secret: secret, now: now, entropy: &entropy))
        var deniedID = ""
        if let frame = deniedAnswer.first, case .authenticate(let signed)? = try? ClientFrame(frame: bytes(frame)) { deniedID = signed.id }
        _ = denied.received(bytes(RelayFrame.ok(eventID: deniedID, accepted: false, message: "invalid: no").encoded()), secret: secret, now: now, entropy: &entropy)
        log.check("RW31 a relay that refuses the AUTH event leaves the session unauthenticated", !denied.isAuthenticated)
        wireSessionAbandon(log, event, secret)
    }

    /// Giving an event up, and the bound on what waits for authentication
    /// (stage S4's corrections: the relay set bounds how long a relay may
    /// keep each event unanswered, and withdraws what it cancelled).
    private static func wireSessionAbandon(_ log: CheckLog, _ event: NostrEvent, _ secret: LinkSecretKey) {
        var entropy = ScriptedEntropy(seed: "wire-abandon")
        let now = LinkTime(seconds: 1_800_000_000)
        let filter = RelayFilter(kinds: [1059], recipients: [secret.publicKey.hex])
        func other(_ label: String) -> NostrEvent? {
            try? NostrEvent.signed(kind: 1059, tags: [["p", secret.publicKey.hex]], content: label, createdAt: now.seconds, secret: secret, entropy: &entropy)
        }
        guard let second = other("second"), let third = other("third") else {
            log.check("RW32 events for the abandon checks", false)
            return
        }
        var session = RelaySession(address: "wss://relay.example", subscription: "bl", filter: filter)
        _ = session.connectionUp()
        func feed(_ frame: RelayFrame) -> [RelaySession.Output] {
            session.received(bytes(frame.encoded()), secret: secret, now: now, entropy: &entropy)
        }
        _ = session.publish(event)
        _ = session.publish(second)
        let gave = session.abandon(event.id)
        log.check("RW32 an unanswered event that is given up no longer counts; the others stay",
                  gave && session.unanswered == 1 && session.kept == 1 && !session.abandon(event.id))
        let late = feed(.ok(eventID: event.id, accepted: true, message: ""))
        log.check("RW33 a late answer to an event that was given up reports nothing and counts nothing",
                  late.isEmpty && session.health.accepted == 0 && session.unanswered == 1)
        // Refused for authentication, then given up before authentication ends.
        _ = feed(.ok(eventID: second.id, accepted: false, message: "auth-required: sign in"))
        _ = session.publish(third)
        _ = feed(.ok(eventID: third.id, accepted: false, message: "auth-required: sign in"))
        let waiting = session.kept
        let answer = transmits(feed(.challenge("challenge-9")))
        var authID = ""
        if let frame = answer.first, case .authenticate(let signed)? = try? ClientFrame(frame: bytes(frame)) { authID = signed.id }
        let dropped = session.abandon(second.id)
        let after = transmits(feed(.ok(eventID: authID, accepted: true, message: "")))
        log.check("RW34 an event that waits for authentication and is given up is not transmitted when authentication succeeds; the other one is",
                  waiting == 2 && session.unanswered == 1 && dropped && session.isAuthenticated
                      && after.contains { sameBytes($0, ClientFrame.publish(third).encoded()) }
                      && !after.contains { sameBytes($0, ClientFrame.publish(second).encoded()) } && session.kept == 1)
        // What waits for authentication counts toward the bound.
        var full = RelaySession(address: "wss://relay.example", subscription: "bl", filter: filter)
        _ = full.connectionUp()
        var handed = 0
        for _ in 0..<(RelaySession.maximumAwaiting + 40) {
            guard !full.publish(event).isEmpty else { break }
            handed += 1
            _ = full.received(bytes(RelayFrame.ok(eventID: event.id, accepted: false, message: "auth-required: sign in").encoded()), secret: secret, now: now, entropy: &entropy)
        }
        log.check("RW35 events that wait for authentication count toward the \(RelaySession.maximumAwaiting) the session keeps: no more are taken",
                  handed == RelaySession.maximumAwaiting && full.kept == RelaySession.maximumAwaiting && full.unanswered == 0 && full.publish(event).isEmpty)
        let freed = full.abandon(event.id)
        log.check("RW36 giving them up makes room again", freed && full.kept == 0 && !full.publish(event).isEmpty)
    }
}
