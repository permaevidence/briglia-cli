import BrigliaLink
import Foundation
import NIOPosix
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Directly attached to the existing owner. In production no service is
/// created by discovery. First use still goes through the manager's one
/// phone channel, including its normal stop, reset and recovery paths.
@MainActor
struct PhoneEnrollmentHost {
    let owners: PhoneEnrollmentOwners
    let service: PhoneLinkService?
    let defaults: [String]
    var manager: ConversationManager? = nil

    func extra(_ pair: PhoneEnrollmentOwners.Pair, configuration: PhoneLinkService.Configuration?) throws -> PhoneEnrollmentExtra {
        if let manager {
            guard manager.phoneOperationRefusal == nil, manager.phoneIntakeIsOpen,
                  manager.phoneLink === service, manager.appFolder.path == owners.extra.data.path else { throw PhonePrivateFile.Unknown() }
        }
        if let service { return try service.enrollmentExtra(name: pair.name, defaults: defaults) }
        guard let configuration, manager != nil, let source = PhoneExtraMembership.live(directory: owners.extra.data)
        else { throw PhonePrivateFile.Unknown() }
        return PhoneEnrollmentExtra(source: source, disk: PhoneLinkDisk(directory: source.root),
                                    keys: .secretStore, clock: PhoneLinkClock(), configuration: configuration,
                                    defaults: defaults, name: pair.name, running: nil)
    }

    func admit(_ extra: PhoneEnrollmentExtra) throws -> PhoneLinkService {
        if let service {
            if let manager, manager.phoneLink !== service { throw PhonePrivateFile.Unknown() }
            return service
        }
        guard let manager, manager.phoneLink == nil, manager.phoneOperationRefusal == nil,
              manager.phoneIntakeIsOpen, extra.running == nil else { throw PhonePrivateFile.Unknown() }
        let made = PhoneLinkService(disk: extra.disk, keys: extra.keys, loop: MultiThreadedEventLoopGroup.singleton.any(),
                                    clock: extra.clock, configuration: extra.configuration, carriers: manager, confirmedEmpty: true)
        manager.phoneLink = made
        manager.channels[.phone] = made
        made.startForEnrollment()
        return made
    }
}

struct PhoneEnrollmentSocket: Sendable {
    typealias Denied = PhonePrivateFile.Unknown
    static let start: UInt8 = 0x1e
    static let limit = 2048
    let fd: Int32
    let deadline: TimeInterval
    let current: @Sendable () -> Bool

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Sent before closing when only a file in use was in the way.
    private static let inUse = LinkJSON.object([.init("v", .integer(1)), .init("stage", .string("busy"))])

    /// The peer may be another endpoint in this process in the loopback
    /// laboratory. Blocking reads must never occupy the cooperative pool.
    static func io<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do { done.resume(returning: try body()) }
                catch { done.resume(throwing: Denied(busy: AssistantChanges.passing(error))) }
            }
        }
    }

    private func ready(_ events: Int32) throws {
        while current(), Self.now < deadline {
            var p = pollfd(fd: fd, events: Int16(events), revents: 0)
            let result = poll(&p, 1, 50)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0, p.revents & p.events != 0, Self.now < deadline, current() else { break }
            return
        }
        throw Denied()
    }

    /// While a decision is pending, EOF, a hangup or a pipelined second
    /// request invalidates the first. Never authorize from buffered text.
    func waiting() -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return current() && Self.now < deadline && poll(&p, 1, 0) == 0
    }

    private func writeBytes(_ bytes: [UInt8]) throws {
        guard bytes.count <= Self.limit else { throw Denied() }
        #if os(Linux)
        let flags = Int32(MSG_NOSIGNAL | MSG_DONTWAIT)
        #else
        let flags = MSG_DONTWAIT
        #endif
        try ready(POLLOUT)
        // Each private frame must fit one nonblocking write. A partial
        // write has no terminator and cannot be accepted by the reader.
        let count = bytes.withUnsafeBytes { send(fd, $0.baseAddress!, $0.count, flags) }
        guard count == bytes.count else { throw Denied() }
    }

    func sendFrame(_ json: LinkJSON, first: Bool = false) throws {
        try writeBytes((first ? [Self.start] : []) + Array(json.encoded().utf8) + [10])
    }

    func receive(first: Bool = false) throws -> LinkJSON {
        var frame: [UInt8] = []
        var skipping = first
        var skipped = 0
        while frame.count < Self.limit {
            try ready(POLLIN)
            var bytes = [UInt8](repeating: 0, count: 4096)
            let n = recv(fd, &bytes, bytes.count, Int32(MSG_DONTWAIT))
            guard n > 0 else { throw Denied() }
            for i in 0..<n {
                if skipping {
                    // Discard the normal on-connect hello and any earlier
                    // events without decoding, retaining or dispatching them.
                    skipped += 1
                    guard skipped <= 8 * 1024 * 1024 else { throw Denied() }
                    if bytes[i] == Self.start { skipping = false }
                } else if bytes[i] == 10 {
                    guard i == n - 1 else { throw Denied() }
                    let json = try LinkJSON.parse(bytes: frame, maximumBytes: Self.limit)
                    guard json != Self.inUse else { throw Denied(busy: true) }
                    return json
                } else {
                    frame.append(bytes[i])
                }
            }
        }
        throw Denied()
    }

    static func connectOwner(_ path: String, deadline: TimeInterval,
                                     current: @escaping @Sendable () -> Bool) throws -> Self {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Denied() }
        withUnsafeMutableBytes(of: &address.sun_path) { dest in bytes.withUnsafeBytes { dest.copyBytes(from: $0) } }
        let fd: Int32 = ExecDescriptors.accepting {
            #if os(Linux)
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            #else
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            #endif
            guard fd >= 0 else { return -1 }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                close(fd)
                return -1
            }
            return fd
        }
        guard fd >= 0 else { throw Denied() }
        do {
            #if !os(Linux)
            var one: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else { throw Denied() }
            #endif
            let socket = Self(fd: fd, deadline: deadline, current: current)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else { throw Denied() }
                try socket.ready(POLLOUT)
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw Denied() }
            }
            return socket
        } catch { close(fd); throw Denied() }
    }

    /// Each request has a new reference and a server challenge. Canonical
    /// equality closes every record, including optional and nested fields.
    fileprivate struct Exchange: Sendable {
        let ref: String
        let challenge: String
        let seal: String

        func frame(_ stage: String, _ fields: [LinkJSON.Member] = []) -> LinkJSON {
            .object([.init("v", .integer(1)), .init("stage", .string(stage)), .init("ref", .string(ref)),
                     .init("challenge", .string(challenge)), .init("owners", .string(seal))] + fields)
        }

        static func greeting(_ challenge: String, _ seal: String) -> LinkJSON {
            .object([.init("v", .integer(1)), .init("challenge", .string(challenge)), .init("owners", .string(seal))])
        }
    }

    struct Reply: Sendable {
        let key: LinkPublicKey?
        var ticket: Ticket? = nil
    }

    /// There is no reconnect path. Until the ledger commit the secret
    /// stays inside the issuing process. A dropped ticket closes its
    /// connection and the worker forgets the unpublished offer.
    final class Ticket: @unchecked Sendable {
        private let socket: PhoneEnrollmentSocket
        private let exchange: Exchange
        let evidence: PhoneEnrollmentEvidence
        let key: LinkPublicKey
        let proof: String
        let expires: Int64
        private let lock = NSLock()
        private var taken = false

        fileprivate init(_ socket: PhoneEnrollmentSocket, exchange: Exchange, evidence: PhoneEnrollmentEvidence,
                         key: LinkPublicKey, proof: String, expires: Int64) {
            self.socket = socket
            self.exchange = exchange
            self.evidence = evidence
            self.key = key
            self.proof = proof
            self.expires = expires
        }

        deinit { close(socket.fd) }

        func valid(_ clock: PhoneLinkClock) -> Bool {
            guard socket.waiting(), expires > clock.now().seconds, expires <= clock.now().seconds + PairingOffer.lifetimeSeconds,
                  (try? evidence.check(key, proof: proof, socket: socket.fd)) != nil else { return false }
            return socket.waiting() && expires > clock.now().seconds
        }

        /// Only inside the coordinator's authorized commit. Keep the extra
        /// identity stable too. The ledger can check the ticket again at
        /// replacement without reentering membership or registry locks.
        func withCommitCheck(_ clock: PhoneLinkClock, registry: ProfileFileLock,
                             _ body: (() -> Bool) throws -> Void) throws {
            let owners = evidence.owners
            let store = try owners.testLease == nil ? PhonePrivateFile.lock(owners.extra.config.appendingPathComponent("secrets.lock")) : nil
            defer { store?.release() }
            guard owners.localMain, evidence.intent.matches(owners, evidence.pair) else { throw Denied() }
            _ = try evidence.intent.resolve(key)
            try body {
                guard self.socket.waiting(), self.expires > clock.now().seconds,
                      self.expires <= clock.now().seconds + PairingOffer.lifetimeSeconds,
                      (try? owners.inspect(holding: registry)) == self.evidence.pair,
                      PhoneEnrollmentOwners.peer(self.socket.fd) == self.evidence.pair.extra,
                      (try? self.evidence.fingerprint(for: self.key)) == self.proof else { return false }
                return self.socket.waiting() && self.expires > clock.now().seconds
            }
        }

        func receive(_ clock: PhoneLinkClock) throws -> PairingOffer {
            let first = lock.withLock {
                if taken { return false }
                taken = true
                return true
            }
            guard first, valid(clock) else { throw Denied() }
            try socket.sendFrame(exchange.frame("publish", [.init("proof", .string(proof))]))
            let answer = try socket.receive()
            guard let payload = answer.member("offer")?.stringValue,
                  answer == exchange.frame("grant", [.init("proof", .string(proof)), .init("offer", .string(payload))]),
                  let offer = try? PairingOffer(payload: payload), offer.assistant == key, offer.expiresAt == expires,
                  offer.name.utf8.elementsEqual(evidence.pair.name.utf8), valid(clock) else { throw Denied() }
            return offer
        }
    }

    static func request(_ owners: PhoneEnrollmentOwners, pair: PhoneEnrollmentOwners.Pair,
                        evidence: PhoneEnrollmentEvidence?, deadline: TimeInterval,
                        current: @escaping @Sendable () -> Bool) throws -> Reply {
        guard owners.localMain, current(), now < deadline else { throw Denied() }
        try owners.check(pair)
        let socket = try connectOwner(owners.extra.socket.path, deadline: deadline, current: current)
        var transferred = false
        defer { if !transferred { close(socket.fd) } }
        try owners.check(pair, socket: socket.fd)
        try socket.writeBytes([start])
        let hello = try socket.receive(first: true)
        guard let challenge = hello.member("challenge")?.stringValue, UUID(uuidString: challenge)?.uuidString == challenge,
              hello == Exchange.greeting(challenge, pair.seal) else { throw Denied() }
        let exchange = Exchange(ref: UUID().uuidString, challenge: challenge, seal: pair.seal)
        try owners.check(pair, socket: socket.fd)
        guard let evidence else {
            try socket.sendFrame(exchange.frame("inspect"))
            let response = try socket.receive()
            try owners.check(pair, socket: socket.fd)
            if response == exchange.frame("empty") {
                try socket.sendFrame(exchange.frame("received"))
                return Reply(key: nil)
            }
            guard let hex = response.member("key")?.stringValue, response == exchange.frame("ready", [.init("key", .string(hex))])
            else { throw Denied() }
            let key = try LinkPublicKey(hex: hex)
            guard key.hex == hex else { throw Denied() }
            try socket.sendFrame(exchange.frame("received"))
            return Reply(key: key)
        }
        let intent = evidence.intent
        try intent.authorized(evidence.main, local: true) { try owners.check(pair, socket: socket.fd) }
        try socket.sendFrame(exchange.frame("prepare", [.init("intent", intent.json)]))
        let response = try socket.receive()
        guard let hex = response.member("key")?.stringValue, let key = try? LinkPublicKey(hex: hex),
              key.hex == hex else { throw Denied() }
        let fields = [LinkJSON.Member("key", .string(hex)), .init("fresh", .bool(intent.operation.target.key == nil))]
        guard response == exchange.frame("proposed", fields) else { throw Denied() }
        _ = try intent.resolve(key)
        try intent.authorized(evidence.main, local: true) { try owners.check(pair, socket: socket.fd) }
        guard socket.waiting() else { throw Denied() }
        try socket.sendFrame(exchange.frame("issue", fields))
        let answer = try socket.receive()
        guard let proof = answer.member("proof")?.stringValue, let expires = answer.member("expires")?.integerValue,
              answer == exchange.frame("issued", [.init("key", .string(key.hex)), .init("proof", .string(proof)),
                                                   .init("expires", .integer(expires))]), current() else { throw Denied() }
        try evidence.check(key, proof: proof, socket: socket.fd)
        transferred = true
        return Reply(key: key, ticket: Ticket(socket, exchange: exchange, evidence: evidence, key: key, proof: proof, expires: expires))
    }

    static func serve(_ fd: Int32, token: AppChatSocketServer.AcceptToken, manager: ConversationManager?,
                      fixture: PhoneEnrollmentHost?) async {
        let socket = Self(fd: fd, deadline: now + 5, current: { !token.stopped })
        var greeted = false
        // What the grant is prepared from, until the service takes it over.
        var looked: (service: PhoneLinkService, extra: PhoneEnrollmentExtra)?
        do {
            let owners: PhoneEnrollmentOwners
            if let fixture { owners = fixture.owners }
            else {
                guard manager != nil, let generation = MemberEntry.generation else { throw Denied() }
                owners = try .live(profile: AssistantProfile.selectedName, generation: generation, main: false)
            }
            let pair = try owners.inspect()
            guard !owners.localMain, PhoneEnrollmentOwners.peer(fd) == pair.main else { throw Denied() }
            let challenge = UUID().uuidString
            greeted = true
            let request = try await io {
                try socket.sendFrame(Exchange.greeting(challenge, pair.seal), first: true)
                return try socket.receive()
            }
            try owners.check(pair, socket: fd)
            guard let ref = request.member("ref")?.stringValue, UUID(uuidString: ref)?.uuidString == ref else { throw Denied() }
            let exchange = Exchange(ref: ref, challenge: challenge, seal: pair.seal)
            let intent = try request.member("intent").map { try PhoneEnrollmentIntent(json: $0) }
            if let intent {
                guard intent.matches(owners, pair), request == exchange.frame("prepare", [.init("intent", intent.json)]) else { throw Denied() }
            } else if request != exchange.frame("inspect") { throw Denied() }
            let host: PhoneEnrollmentHost
            if let fixture { host = fixture }
            else if let manager {
                host = await MainActor.run {
                    PhoneEnrollmentHost(owners: owners, service: manager.phoneLink, defaults: manager.phoneDefaultRelays, manager: manager)
                }
            } else { throw Denied() }
            guard socket.waiting() else { throw Denied() }
            let config = fixture == nil ? ConversationManager.phoneLinkProductionConfiguration() : nil
            let extra = try await host.extra(pair, configuration: config)
            if let service = host.service {
                looked = (service: service, extra: extra)
                await service.grantReached(.looked)
            }
            try owners.check(pair, socket: fd)
            guard socket.waiting(), extra.source.profile == owners.profile, extra.source.root.path == owners.extra.data.path,
                  extra.source.main.root.path == owners.main.data.path, extra.source.main.registry.path == owners.registry.path
            else { throw Denied() }
            let key = try extra.readiness()
            guard let intent else {
                try owners.check(pair, socket: fd)
                try socket.sendFrame(key.map { exchange.frame("ready", [.init("key", .string($0.hex))]) } ?? exchange.frame("empty"))
                guard try await io({ try socket.receive() }) == exchange.frame("received") else { throw Denied() }
                return
            }
            let evidence = PhoneEnrollmentEvidence(owners: owners, pair: pair, intent: intent,
                                                   extraIdentity: extra.source.identity, main: extra.source.main)
            let proposal = try intent.authorized(extra.source.main, local: false) { try extra.propose(intent) }
            let keyField = LinkJSON.Member("key", .string(proposal.key.publicKey.hex))
            let fields = [keyField, .init("fresh", .bool(key == nil))]
            try owners.check(pair, socket: fd)
            let confirmation = try await io {
                try socket.sendFrame(exchange.frame("proposed", fields))
                return try socket.receive()
            }
            guard confirmation == exchange.frame("issue", fields), socket.waiting() else { throw Denied() }
            try intent.authorized(extra.source.main, local: false) { try owners.check(pair, socket: fd) }
            let owner = try await host.admit(extra)
            try intent.authorized(extra.source.main, local: false) { try owners.check(pair, socket: fd) }
            guard socket.waiting() else { throw Denied() }
            await owner.grantReached(.agreed)
            looked = nil
            let issued = try await owner.issueGrant(proposal, extra: extra, evidence: evidence, current: { socket.waiting() })
            await owner.grantReached(.made)
            try evidence.check(issued.offer.assistant, proof: issued.proof, socket: fd)
            let publication = try await io {
                guard socket.waiting() else { throw Denied() }
                try socket.sendFrame(exchange.frame("issued", [
                    keyField, .init("proof", .string(issued.proof)), .init("expires", .integer(issued.offer.expiresAt))
                ]))
                return try socket.receive()
            }
            guard publication == exchange.frame("publish", [.init("proof", .string(issued.proof))]) else { throw Denied() }
            try evidence.check(issued.offer.assistant, proof: issued.proof, socket: fd)
            let offer = try extra.publishGrant(issued, evidence: evidence, current: { socket.waiting() })
            guard await owner.canHandOff(issued) else { throw Denied() }
            try evidence.check(offer.assistant, proof: issued.proof, socket: fd)
            guard socket.waiting(), offer.expiresAt > extra.clock.now().seconds else { throw Denied() }
            try socket.sendFrame(exchange.frame("grant", [.init("proof", .string(issued.proof)), .init("offer", .string(try offer.payload()))]))
            // Stay connected through the final relay handoff. No second
            // request on this connection, even if the caller lost the grant.
            _ = try await io { try socket.receive() }
        } catch {
            // Closing this one connection is the entire failure response,
            // except that the other side can try again after a file in use,
            // or when a phone's message was saved since the look above.
            var passing = AssistantChanges.passing(error)
            if !passing, let looked { passing = await looked.service.hasMoved(since: looked.extra) }
            if passing { try? socket.sendFrame(inUse, first: !greeted) }
        }
    }
}
