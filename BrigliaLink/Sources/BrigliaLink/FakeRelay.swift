/// A relay in memory, for tests: the self-check here, the loopback relay
/// server of the CLI's tests, the app's UI tests. It speaks the frames of
/// `RelayMessage`, stores gift wraps, honours expiration and deletion, can
/// ask for NIP-42 authentication, and can be told to misbehave the way
/// relays do: lose what it acknowledged, stay silent, deliver twice, serve
/// in another order, keep what it was asked to delete, replay everything.
/// It opens no connection: the caller carries the frames.
public struct FakeRelay: Sendable {
    public struct Faults: Sendable {
        /// The next publishes are answered `OK` and thrown away.
        public var loseNext = 0
        /// The next publishes are thrown away without any answer.
        public var ignoreNext = 0
        /// Every event is delivered twice.
        public var duplicate = false
        /// Stored events are served newest first.
        public var reverse = false
        /// Deletion requests are answered `OK` and not honoured.
        public var keepDeleted = false
        /// Nothing is served or accepted before NIP-42 authentication.
        public var requireAuth = false

        public init() {}
    }

    public struct Delivery: Sendable {
        public let client: Int
        public let frame: String
    }

    struct Client: Sendable {
        var subscriptions: [(name: String, filters: [RelayFilter])] = []
        let challenge: String
        var authenticated: String?
    }

    public let address: String
    public var faults = Faults()
    private var clients: [Int: Client] = [:]
    private var nextClient = 1
    private var stored: [NostrEvent] = []
    /// Everything ever accepted for storage, also what was deleted since.
    private var everStored: [NostrEvent] = []

    public init(address: String) {
        self.address = address
    }

    public var storedCount: Int { stored.count }
    public var storedEvents: [NostrEvent] { stored }

    /// A client connected. Returns its number and what the relay says first.
    public mutating func attach() -> (client: Int, frames: [String]) {
        let client = nextClient
        nextClient += 1
        clients[client] = Client(challenge: "fake-relay-challenge-\(client)")
        let frames = faults.requireAuth ? [RelayFrame.challenge("fake-relay-challenge-\(client)").encoded()] : []
        return (client, frames)
    }

    public mutating func detach(_ client: Int) {
        clients[client] = nil
    }

    /// The relay loses its storage.
    public mutating func forgetEverything() {
        stored = []
    }

    /// The relay serves every event it ever stored again, also deleted and
    /// expired ones, to whoever is subscribed.
    public mutating func replayEverything() -> [Delivery] {
        everStored.flatMap { deliveries(of: $0) }
    }

    private func deliveries(of event: NostrEvent) -> [Delivery] {
        var out: [Delivery] = []
        for (client, state) in clients.sorted(by: { $0.key < $1.key }) {
            for subscription in state.subscriptions where subscription.filters.contains(where: { $0.matches(event) }) {
                let frame = RelayFrame.event(subscription: subscription.name, event: event).encoded()
                out.append(Delivery(client: client, frame: frame))
                if faults.duplicate { out.append(Delivery(client: client, frame: frame)) }
            }
        }
        return out
    }

    private static func isEphemeral(_ kind: Int) -> Bool { kind >= 20_000 && kind < 30_000 }

    /// A frame from a client.
    public mutating func received(_ bytes: [UInt8], from client: Int, now: LinkTime) -> [Delivery] {
        guard var state = clients[client] else { return [] }
        defer { if clients[client] != nil { clients[client] = state } }
        func reply(_ frame: RelayFrame) -> [Delivery] { [Delivery(client: client, frame: frame.encoded())] }
        stored.removeAll { event in
            guard let expires = try? Expiration.value(in: event.tags) else { return false }
            return expires <= now.seconds
        }
        guard let frame = try? ClientFrame(frame: bytes) else { return reply(.notice("invalid: not a frame this relay reads")) }
        switch frame {
        case .authenticate(let event):
            guard let signer = try? RelayAuth.verify(event, challenge: state.challenge, relayURL: address, now: now.seconds) else {
                return reply(.ok(eventID: event.id, accepted: false, message: "invalid: authentication failed"))
            }
            state.authenticated = signer.hex
            return reply(.ok(eventID: event.id, accepted: true, message: ""))
        case .finish(let name):
            state.subscriptions.removeAll { LinkText.same($0.name, name) }
            return []
        case .request(let name, let filters):
            if faults.requireAuth {
                guard let authenticated = state.authenticated else {
                    return reply(.closed(subscription: name, message: "auth-required: authenticate first"))
                }
                // NIP-17: gift wraps are served only to their recipient.
                guard filters.allSatisfy({ $0.recipients.count == 1 && LinkText.same($0.recipients[0], authenticated) }) else {
                    return reply(.closed(subscription: name, message: "restricted: only your own gift wraps"))
                }
            }
            state.subscriptions.removeAll { LinkText.same($0.name, name) }
            state.subscriptions.append((name: name, filters: filters))
            var out: [Delivery] = []
            for event in faults.reverse ? stored.reversed() : stored where filters.contains(where: { $0.matches(event) }) {
                let frame = RelayFrame.event(subscription: name, event: event).encoded()
                out.append(Delivery(client: client, frame: frame))
                if faults.duplicate { out.append(Delivery(client: client, frame: frame)) }
            }
            return out + reply(.endOfStored(subscription: name))
        case .publish(let event):
            return published(event, by: client, state: state, now: now)
        }
    }

    private mutating func published(_ event: NostrEvent, by client: Int, state: Client, now: LinkTime) -> [Delivery] {
        func reply(_ accepted: Bool, _ message: String) -> [Delivery] {
            [Delivery(client: client, frame: RelayFrame.ok(eventID: event.id, accepted: accepted, message: message).encoded())]
        }
        guard (try? event.verify()) != nil else { return reply(false, "invalid: bad id or signature") }
        if faults.requireAuth, state.authenticated == nil { return reply(false, "auth-required: authenticate first") }
        if faults.ignoreNext > 0 {
            faults.ignoreNext -= 1
            return []
        }
        if faults.loseNext > 0 {
            faults.loseNext -= 1
            return reply(true, "")
        }
        if event.kind == RelayAuth.kind { return reply(false, "invalid: not a publishable kind") }
        if let expires = try? Expiration.value(in: event.tags), expires <= now.seconds { return reply(false, "invalid: expired") }
        if stored.contains(where: { LinkText.same($0.id, event.id) }) { return reply(true, "duplicate: already have this event") }
        if event.kind == Deletion.kind {
            if !faults.keepDeleted {
                let ids = LinkText.values(event.tags, named: "e")
                stored.removeAll { victim in
                    LinkText.list(ids, has: victim.id)
                        && (LinkText.same(victim.pubkey, event.pubkey)
                            || LinkText.list(LinkText.values(victim.tags, named: "p"), has: event.pubkey))
                }
            }
            return reply(true, "")
        }
        if !FakeRelay.isEphemeral(event.kind) {
            stored.append(event)
            everStored.append(event)
        }
        return reply(true, "") + deliveries(of: event)
    }
}
