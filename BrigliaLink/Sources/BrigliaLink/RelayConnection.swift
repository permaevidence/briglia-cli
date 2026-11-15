/// The socket, as BrigliaLink sees it. BrigliaLink opens nothing: the host
/// (swift-nio in the CLI, URLSession in the app, an in-memory relay in the
/// self-check) owns the connection, hands every text frame it receives to a
/// `RelaySession`, and transmits the frames the session gives back.
public protocol RelayConnection {
    /// The relay's address as configured (`wss://…`).
    var address: String { get }
    /// Queues one text frame. It must not block; a failure shows up as the
    /// connection going down, which the host reports to the session.
    mutating func transmit(_ frame: String)
    /// Ends the connection. Idempotent.
    mutating func shut()
}

/// One relay connection's protocol state, without the socket: the
/// subscription, NIP-42 authentication, and which published events the relay
/// has answered. "Published" means an `OK` came back, never "it was sent".
///
/// The session does not retry by itself after a reconnect: the link layer
/// above resends whatever was not acknowledged end to end.
public struct RelaySession: Sendable {
    public enum Output: Sendable {
        /// A frame for the socket.
        case transmit(String)
        /// An event the relay delivered on our subscription. Not verified.
        case event(NostrEvent)
        /// The relay answered a publish. `reason` is its machine-readable prefix.
        case published(eventID: String, accepted: Bool, reason: RelayWire.Reason)
        /// The relay has given every stored event of the subscription.
        case caughtUp
        /// The relay ended our subscription and it was not asked again.
        case subscriptionEnded(RelayWire.Reason)
        /// A frame that is not one this profile reads; it was dropped.
        case refused(RelayWire.Failure)
    }

    public struct Health: Sendable, Equatable {
        public var accepted = 0
        public var refused = 0
        public var refusedFrames = 0
        public var notices = 0
    }

    public static let maximumAwaiting = 256

    public let address: String
    public let subscription: String
    private var currentFilter: RelayFilter
    private var counters = Health()
    private var up = false
    private var authenticated = false

    public var filter: RelayFilter { currentFilter }
    public var health: Health { counters }
    /// True between `connectionUp` and `connectionDown`.
    public var isUp: Bool { up }
    public var isAuthenticated: Bool { authenticated }

    private var challenge: String?
    private var authEventID: String?
    /// Publishes without an `OK` yet, oldest first.
    private var awaiting: [NostrEvent] = []
    /// Publishes and the subscription refused with `auth-required:`; tried
    /// again once after authentication succeeds.
    private var afterAuth: [NostrEvent] = []
    private var requestAfterAuth = false

    public init(address: String, subscription: String, filter: RelayFilter) {
        self.address = address
        self.subscription = subscription
        self.currentFilter = filter
    }

    /// Events transmitted and not yet answered by the relay.
    public var unanswered: Int { awaiting.count }
    /// Everything the session keeps of what it was handed: the unanswered
    /// events and those that wait for authentication. Never more than
    /// `maximumAwaiting`.
    public var kept: Int { awaiting.count + afterAuth.count }

    private func requestFrame() -> Output {
        .transmit(ClientFrame.request(subscription: subscription, filters: [filter]).encoded())
    }

    /// The socket is connected: subscribe.
    public mutating func connectionUp() -> [Output] {
        up = true
        authenticated = false
        challenge = nil
        authEventID = nil
        awaiting = []
        afterAuth = []
        requestAfterAuth = false
        return [requestFrame()]
    }

    public mutating func connectionDown() {
        up = false
        authenticated = false
        challenge = nil
        authEventID = nil
        awaiting = []
        afterAuth = []
        requestAfterAuth = false
    }

    /// Changes what is subscribed (for example a later `since`).
    public mutating func subscribe(_ filter: RelayFilter) -> [Output] {
        currentFilter = filter
        return up ? [requestFrame()] : []
    }

    /// Hands an event to the relay. Nothing is transmitted while the
    /// connection is down or the session keeps too many events (unanswered,
    /// or waiting for authentication): the caller keeps the event and
    /// resends it.
    public mutating func publish(_ event: NostrEvent) -> [Output] {
        guard up, kept < RelaySession.maximumAwaiting else { return [] }
        awaiting.append(event)
        return [.transmit(ClientFrame.publish(event).encoded())]
    }

    /// The caller gives an event up (its publish was withdrawn or replaced,
    /// or the relay took too long): the session forgets it. It is not
    /// transmitted again after authentication, it no longer counts, and a
    /// late answer to it reports nothing. The session never gives an event
    /// up by itself while the connection lasts: whoever hands events over
    /// bounds how long each one is kept. True: the session kept it.
    @discardableResult
    public mutating func abandon(_ eventID: String) -> Bool {
        let before = kept
        awaiting.removeAll { LinkText.same($0.id, eventID) }
        afterAuth.removeAll { LinkText.same($0.id, eventID) }
        return kept != before
    }

    /// A text frame arrived. `secret` signs the NIP-42 answer when the relay
    /// asks for one.
    public mutating func received(
        _ bytes: [UInt8], secret: LinkSecretKey, now: LinkTime, entropy: inout some LinkEntropySource
    ) -> [Output] {
        let frame: RelayFrame
        do {
            frame = try RelayFrame(frame: bytes)
        } catch let failure as RelayWire.Failure {
            counters.refusedFrames += 1
            return [.refused(failure)]
        } catch {
            counters.refusedFrames += 1
            return [.refused(.notAnArray)]
        }
        switch frame {
        case .event(let name, let event):
            guard LinkText.same(name, subscription) else {
                counters.refusedFrames += 1
                return [.refused(.shape("subscription"))]
            }
            return [.event(event)]
        case .endOfStored(let name):
            return LinkText.same(name, subscription) ? [.caughtUp] : []
        case .notice:
            counters.notices += 1
            return []
        case .challenge(let text):
            challenge = text
            return answerChallenge(secret: secret, now: now, entropy: &entropy)
        case .closed(let name, let message):
            guard LinkText.same(name, subscription) else { return [] }
            let reason = RelayWire.Reason(message: message)
            if reason == .authRequired, !authenticated {
                requestAfterAuth = true
                return authEventID == nil ? answerChallenge(secret: secret, now: now, entropy: &entropy) : []
            }
            return [.subscriptionEnded(reason)]
        case .ok(let eventID, let accepted, let message):
            return answered(eventID: eventID, accepted: accepted, message: message, secret: secret, now: now, entropy: &entropy)
        }
    }

    private mutating func answerChallenge(
        secret: LinkSecretKey, now: LinkTime, entropy: inout some LinkEntropySource
    ) -> [Output] {
        guard let challenge, authEventID == nil,
              let event = try? RelayAuth.response(
                challenge: challenge, relayURL: address, secret: secret, now: now.seconds, entropy: &entropy)
        else { return [] }
        authEventID = event.id
        return [.transmit(ClientFrame.authenticate(event).encoded())]
    }

    private mutating func answered(
        eventID: String, accepted: Bool, message: String, secret: LinkSecretKey, now: LinkTime,
        entropy: inout some LinkEntropySource
    ) -> [Output] {
        let reason = RelayWire.Reason(message: message)
        if let authEventID, LinkText.same(eventID, authEventID) {
            self.authEventID = nil
            guard accepted else {
                challenge = nil
                return []
            }
            authenticated = true
            var out: [Output] = []
            if requestAfterAuth { out.append(requestFrame()) }
            requestAfterAuth = false
            for event in afterAuth where awaiting.count < RelaySession.maximumAwaiting {
                awaiting.append(event)
                out.append(.transmit(ClientFrame.publish(event).encoded()))
            }
            afterAuth = []
            return out
        }
        guard let index = awaiting.firstIndex(where: { LinkText.same($0.id, eventID) }) else { return [] }
        let event = awaiting[index]
        awaiting.remove(at: index)
        if !accepted, reason == .authRequired, !authenticated {
            // Kept, and tried once more when authentication has succeeded.
            afterAuth.append(event)
            return authEventID == nil ? answerChallenge(secret: secret, now: now, entropy: &entropy) : []
        }
        if accepted { counters.accepted += 1 } else { counters.refused += 1 }
        return [.published(eventID: eventID, accepted: accepted, reason: reason)]
    }
}
