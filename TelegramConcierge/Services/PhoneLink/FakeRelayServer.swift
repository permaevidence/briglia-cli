import BrigliaLink
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket

/// BrigliaLink's in-memory `FakeRelay` behind a real WebSocket server on
/// the loopback interface (phone channel stage S4): what the transport
/// selftest, `briglia __phone-relay` and later stages' fixtures connect
/// to. A test tool: it binds 127.0.0.1 only, keeps everything in memory,
/// and can misbehave on the socket (refuse the upgrade, close, go silent,
/// stop reading, send frames a relay should not) in addition to what
/// `FakeRelay.Faults` does to events.
///
/// Its state lives on one event loop; the methods hop to it.
final class FakeRelayServer: @unchecked Sendable {
    struct Faults: Sendable {
        /// The upgrade request is answered `503` instead.
        var refuseUpgrade = false
        /// Pings are not answered.
        var ignorePings = false
        /// Sockets are accepted and never read.
        var stopReading = false
        /// The next publishes are answered `OK false` with this message
        /// and not handed to the relay.
        var refuseNext = 0
        var refuseMessage = "blocked: not here"
        /// After this many more stored gift wraps (kind 1059) were handed
        /// to the relay, every further one is dropped without an answer.
        /// Other events pass.
        var silentAfter: Int?
        /// Subscription requests are dropped without an answer.
        var deafToRequests = false
        /// The answer to a subscription request is given one frame at a
        /// time, this many milliseconds apart: a relay with a long backlog
        /// on a slow line.
        var dripMilliseconds: Int?
        /// Stored gift wraps (kind 1059) clients publish are kept back and
        /// reach the relay only at `releaseHeld()`: a relay that gets a
        /// wrap later than the others.
        var holdStored = false
        /// Every publish, of whatever kind, is dropped without an answer:
        /// a relay that serves subscriptions and answers no `EVENT`.
        var silentToPublishes = false
        /// NIP-42 answers (`AUTH`) are kept back and reach the relay only
        /// at `releaseAuth()`: a relay that takes its time to authenticate.
        var holdAuth = false
        /// (Stage S11) `EOSE`, "that was everything stored", is never
        /// sent: a relay that does not follow NIP-01 there. Everything it
        /// delivers stays backlog for the host.
        var withholdEndOfStored = false
    }

    struct Stats: Sendable {
        /// WebSocket connections opened since the start.
        var connections = 0
        var open = 0
        var textFrames = 0
        var pings = 0
        var pongs = 0
        var refusedUpgrades = 0
        /// Sockets accepted since the start, upgraded or not.
        var accepted = 0
        /// Of those, the ones from which at least one byte came.
        var heard = 0
        /// Of those, the ones that have ended.
        var left = 0
        /// The ids of the events clients published, in order (the newest
        /// 4,096).
        var publishedIDs: [String] = []
    }

    enum Injection: Sendable {
        /// One text frame to every client.
        case text(String)
        /// One text frame of this many bytes.
        case textOfSize(Int)
        /// One message in fragments.
        case fragments([String])
        case binary([UInt8])
        case ping
        /// This many pings in one write, each with a payload of this many
        /// bytes (at most 125) whose last byte is the ping's number.
        case pings(count: Int, payloadBytes: Int)
        /// A WebSocket close frame.
        case close
        /// Only the header of a text frame that announces a payload of
        /// this many bytes. Not one byte of payload follows.
        case headerOnly(payloadBytes: Int)
    }

    enum Failure: Error {
        case notStarted
    }

    private let loop: EventLoop
    private let clock: PhoneLinkClock
    private let tls: NIOSSLContext?
    private let advertised: String?

    // Loop-confined.
    private var relay = FakeRelay(address: "ws://127.0.0.1:1")
    private var listener: Channel?
    private var port = 0
    private var faults = Faults()
    private var stats = Stats()
    /// Channel → the relay's client number.
    private var clients: [ObjectIdentifier: (channel: Channel, client: Int)] = [:]
    private var heldBack: [(bytes: [UInt8], client: Int)] = []
    private var heldAuth: [(bytes: [UInt8], client: Int)] = []
    /// The events clients published, accepted or not (the newest 512).
    private var seen: [NostrEvent] = []
    private var paused = false

    /// `tls`: a certificate chain and key (PEM) make it a `wss://` server.
    /// `advertised`: the address clients name in NIP-42 when it is not
    /// `ws://127.0.0.1:<port>` (the TLS tests reach it under a host name).
    init(loop: EventLoop, clock: PhoneLinkClock, tls: (certificate: [UInt8], key: [UInt8])? = nil, advertised: String? = nil) throws {
        self.loop = loop
        self.clock = clock
        self.advertised = advertised
        if let tls {
            let chain = try NIOSSLCertificate.fromPEMBytes(tls.certificate).map { NIOSSLCertificateSource.certificate($0) }
            let key = NIOSSLPrivateKeySource.privateKey(try NIOSSLPrivateKey(bytes: tls.key, format: .pem))
            self.tls = try NIOSSLContext(configuration: TLSConfiguration.makeServerConfiguration(certificateChain: chain, privateKey: key))
        } else {
            self.tls = nil
        }
    }

    /// Starts listening on 127.0.0.1. Returns the port.
    @discardableResult
    func start(port wanted: Int = 0) async throws -> Int {
        let channel = try await bind(wanted)
        return try await loop.submit {
            self.listener = channel
            self.port = channel.localAddress?.port ?? 0
            self.relay = FakeRelay(address: self.advertised ?? "ws://127.0.0.1:\(self.port)")
            return self.port
        }.get()
    }

    private func bind(_ port: Int) async throws -> Channel {
        let server = self
        return try await ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    try pipeline.addHandler(FakeRelayEar(server: server))
                    if let tls = server.tls { try pipeline.addHandler(NIOSSLServerHandler(context: tls)) }
                    let upgrader = NIOWebSocketServerUpgrader(
                        maxFrameSize: 1 << 20,
                        shouldUpgrade: { channel, _ in
                            channel.eventLoop.makeSucceededFuture(server.faults.refuseUpgrade ? nil : HTTPHeaders())
                        },
                        upgradePipelineHandler: { channel, _ in
                            channel.eventLoop.makeCompletedFuture {
                                try channel.pipeline.syncOperations.addHandlers([
                                    NIOWebSocketFrameAggregator(minNonFinalFragmentSize: 1, maxAccumulatedFrameCount: 64, maxAccumulatedFrameSize: 1 << 20),
                                    FakeRelayConnection(server: server),
                                ])
                            }
                        })
                    try pipeline.configureHTTPServerPipeline(withServerUpgrade: (upgraders: [upgrader], completionHandler: { context in
                        context.pipeline.removeHandler(name: FakeRelayRefusal.name, promise: nil)
                    }))
                    try pipeline.addHandler(FakeRelayRefusal(server: server), name: FakeRelayRefusal.name)
                }
            }
            .bind(host: "127.0.0.1", port: port).get()
    }

    /// `ws://127.0.0.1:<port>`.
    func address() async -> String {
        (try? await loop.submit { "ws://127.0.0.1:\(self.port)" }.get()) ?? ""
    }

    func stop() async {
        try? await loop.submit {
            self.listener?.close(promise: nil)
            self.listener = nil
            for entry in self.clients.values { entry.channel.close(promise: nil) }
        }.get()
    }

    /// Stops accepting connections; the open ones stay. A connection that
    /// was already on its way in when the listener closed is ended as soon
    /// as it shows up.
    func pauseListening() async {
        try? await loop.submit {
            self.paused = true
            self.listener?.close(promise: nil)
            self.listener = nil
        }.get()
    }

    /// Listens again on the same port.
    func resumeListening() async throws {
        let wanted = try await loop.submit { self.port }.get()
        guard wanted != 0 else { throw Failure.notStarted }
        let channel = try await bind(wanted)
        try await loop.submit {
            self.paused = false
            self.listener = channel
        }.get()
    }

    /// Ends every open connection without a close frame.
    func dropConnections() async {
        try? await loop.submit {
            for entry in self.clients.values { entry.channel.close(promise: nil) }
        }.get()
    }

    /// Reads or changes the relay (its faults, what it stores).
    func withRelay<T: Sendable>(_ body: @escaping @Sendable (inout FakeRelay) -> T) async -> T? {
        try? await loop.submit { body(&self.relay) }.get()
    }

    func setFaults(_ change: @escaping @Sendable (inout Faults) -> Void) async {
        try? await loop.submit {
            let before = self.faults.stopReading
            change(&self.faults)
            guard before != self.faults.stopReading else { return }
            for entry in self.clients.values {
                _ = entry.channel.setOption(ChannelOptions.autoRead, value: !self.faults.stopReading)
                if !self.faults.stopReading { entry.channel.read() }
            }
        }.get()
    }

    func currentStats() async -> Stats {
        (try? await loop.submit { self.stats }.get()) ?? Stats()
    }

    /// What `holdStored` kept back reaches the relay now.
    func releaseHeld() async {
        try? await loop.submit {
            let waiting = self.heldBack
            self.heldBack = []
            for item in waiting {
                self.deliver(self.relay.received(item.bytes, from: item.client, now: self.clock.now()).map { [$0.client: $0.frame] })
            }
        }.get()
    }

    /// What `holdAuth` kept back reaches the relay now (for the clients
    /// that are still connected).
    func releaseAuth() async {
        try? await loop.submit {
            let waiting = self.heldAuth
            self.heldAuth = []
            for item in waiting {
                self.deliver(self.relay.received(item.bytes, from: item.client, now: self.clock.now()).map { [$0.client: $0.frame] })
            }
        }.get()
    }

    /// The events clients published and this server has read, whether
    /// the relay accepted them or not (the newest 512).
    func publishedEvents() async -> [NostrEvent] {
        (try? await loop.submit { self.seen }.get()) ?? []
    }

    /// The ids of the NIP-42 events that are kept back.
    func heldAuthEventIDs() async -> [String] {
        (try? await loop.submit {
            self.heldAuth.compactMap { item in
                if case .authenticate(let event)? = try? ClientFrame(frame: item.bytes) { return event.id }
                return nil
            }
        }.get()) ?? []
    }

    /// How many NIP-42 answers are kept back.
    func heldAuthCount() async -> Int {
        (try? await loop.submit { self.heldAuth.count }.get()) ?? 0
    }

    /// The address the listener is bound to.
    func boundHost() async -> String {
        (try? await loop.submit { self.listener?.localAddress?.ipAddress ?? "" }.get()) ?? ""
    }

    /// The relay serves everything it ever stored again.
    func replayEverything() async {
        try? await loop.submit { self.deliver(self.relay.replayEverything().map { [$0.client: $0.frame] }) }.get()
    }

    /// Sends something to every connected client.
    func inject(_ injection: Injection) async {
        try? await loop.submit {
            for entry in self.clients.values {
                let channel = entry.channel
                func buffer(_ text: String) -> ByteBuffer {
                    var buffer = channel.allocator.buffer(capacity: text.utf8.count)
                    buffer.writeString(text)
                    return buffer
                }
                switch injection {
                case .text(let text):
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer(text)), promise: nil)
                case .textOfSize(let size):
                    let text = "[\"NOTICE\",\"" + String(repeating: "x", count: max(0, size - 13)) + "\"]"
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer(text)), promise: nil)
                case .fragments(let parts):
                    for (index, part) in parts.enumerated() {
                        channel.write(WebSocketFrame(
                            fin: index == parts.count - 1, opcode: index == 0 ? .text : .continuation, data: buffer(part)), promise: nil)
                    }
                    channel.flush()
                case .binary(let bytes):
                    var data = channel.allocator.buffer(capacity: bytes.count)
                    data.writeBytes(bytes)
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .binary, data: data), promise: nil)
                case .ping:
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .ping, data: channel.allocator.buffer(capacity: 0)), promise: nil)
                case .pings(let count, let payloadBytes):
                    let size = min(max(payloadBytes, 1), 125)
                    for number in 0..<count {
                        var data = channel.allocator.buffer(capacity: size)
                        data.writeRepeatingByte(0x70, count: size - 1)
                        data.writeInteger(UInt8(truncatingIfNeeded: number))
                        channel.write(WebSocketFrame(fin: true, opcode: .ping, data: data), promise: nil)
                    }
                    channel.flush()
                case .headerOnly(let payloadBytes):
                    // Below the frame encoder: the bytes of a header, as
                    // they are.
                    var header = channel.allocator.buffer(capacity: 10)
                    header.writeBytes([0x81, 0x7F])
                    header.writeInteger(UInt64(max(payloadBytes, 0)))
                    channel.pipeline.context(handlerType: WebSocketFrameEncoder.self).whenSuccess { context in
                        context.writeAndFlush(NIOAny(header), promise: nil)
                    }
                case .close:
                    channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .connectionClose, data: channel.allocator.buffer(capacity: 0)), promise: nil)
                }
            }
        }.get()
    }

    // MARK: On the loop

    fileprivate var answersPings: Bool { !faults.ignorePings }

    fileprivate func refused() {
        stats.refusedUpgrades += 1
    }

    fileprivate func socket(accepted: Bool = false, heard: Bool = false, left: Bool = false) {
        if accepted { stats.accepted += 1 }
        if heard { stats.heard += 1 }
        if left { stats.left += 1 }
    }

    fileprivate func attached(_ channel: Channel) {
        guard !paused else {
            channel.close(promise: nil)
            return
        }
        let (client, frames) = relay.attach()
        clients[ObjectIdentifier(channel)] = (channel, client)
        stats.connections += 1
        stats.open += 1
        if faults.stopReading { _ = channel.setOption(ChannelOptions.autoRead, value: false) }
        for frame in frames {
            var buffer = channel.allocator.buffer(capacity: frame.utf8.count)
            buffer.writeString(frame)
            channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer), promise: nil)
        }
    }

    fileprivate func detached(_ channel: Channel) {
        guard let entry = clients.removeValue(forKey: ObjectIdentifier(channel)) else { return }
        relay.detach(entry.client)
        stats.open -= 1
    }

    fileprivate func pinged() {
        stats.pings += 1
    }

    fileprivate func ponged() {
        stats.pongs += 1
    }

    fileprivate func received(_ bytes: [UInt8], on channel: Channel) {
        guard let entry = clients[ObjectIdentifier(channel)] else { return }
        stats.textFrames += 1
        if faults.deafToRequests, case .request? = try? ClientFrame(frame: bytes) { return }
        if let drip = faults.dripMilliseconds, case .request? = try? ClientFrame(frame: bytes) {
            let frames = relay.received(bytes, from: entry.client, now: clock.now())
            for (index, delivery) in frames.enumerated() {
                loop.scheduleTask(in: .milliseconds(Int64(index * drip))) { self.deliver([[delivery.client: delivery.frame]]) }
            }
            return
        }
        if faults.holdAuth, case .authenticate? = try? ClientFrame(frame: bytes) {
            heldAuth.append((bytes, entry.client))
            return
        }
        if case .publish(let event)? = try? ClientFrame(frame: bytes) {
            stats.publishedIDs.append(event.id)
            if stats.publishedIDs.count > 4_096 { stats.publishedIDs.removeFirst() }
            seen.append(event)
            if seen.count > 512 { seen.removeFirst() }
            if faults.silentToPublishes { return }
            if faults.refuseNext > 0 {
                faults.refuseNext -= 1
                deliver([[entry.client: RelayFrame.ok(eventID: event.id, accepted: false, message: faults.refuseMessage).encoded()]])
                return
            }
            if event.kind == GiftWrap.durableKind, faults.holdStored {
                heldBack.append((bytes, entry.client))
                return
            }
            if event.kind == GiftWrap.durableKind, let left = faults.silentAfter {
                guard left > 0 else { return }
                faults.silentAfter = left - 1
            }
        }
        var out = relay.received(bytes, from: entry.client, now: clock.now()).map { [$0.client: $0.frame] }
        if faults.withholdEndOfStored { out = out.filter { !($0.values.first?.hasPrefix("[\"EOSE\"") ?? false) } }
        deliver(out)
    }

    private func deliver(_ deliveries: [[Int: String]]) {
        for delivery in deliveries {
            for (client, frame) in delivery {
                guard let entry = clients.values.first(where: { $0.client == client }) else { continue }
                var buffer = entry.channel.allocator.buffer(capacity: frame.utf8.count)
                buffer.writeString(frame)
                entry.channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer), promise: nil)
            }
        }
    }
}

/// Answers a request that was not upgraded.
/// The first handler of every accepted socket: it counts the socket, the
/// first bytes that come from it (whatever they are), and its end. A check
/// reads from it that a client connected and said nothing.
private final class FakeRelayEar: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let server: FakeRelayServer
    private var heard = false

    init(server: FakeRelayServer) {
        self.server = server
    }

    func handlerAdded(context: ChannelHandlerContext) {
        server.socket(accepted: true)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if !heard {
            heard = true
            server.socket(heard: true)
        }
        context.fireChannelRead(data)
    }

    func channelInactive(context: ChannelHandlerContext) {
        server.socket(left: true)
        context.fireChannelInactive()
    }
}

private final class FakeRelayRefusal: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    static let name = "briglia-fake-relay-refusal"

    private let server: FakeRelayServer

    init(server: FakeRelayServer) {
        self.server = server
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        server.refused()
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .serviceUnavailable, headers: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in context.close(promise: nil) }
    }
}

private final class FakeRelayConnection: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let server: FakeRelayServer

    init(server: FakeRelayServer) {
        self.server = server
    }

    func handlerAdded(context: ChannelHandlerContext) {
        server.attached(context.channel)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            var payload = frame.unmaskedData
            server.received(payload.readBytes(length: payload.readableBytes) ?? [], on: context.channel)
        case .ping:
            server.pinged()
            guard server.answersPings else { return }
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        case .pong:
            server.ponged()
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        server.detached(context.channel)
        context.fireChannelInactive()
    }
}
