import BrigliaLink
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket

/// The timings of the relay transport (plan §9.3, §4.4). Production uses
/// `RelayTiming()`; the transport selftest shortens them.
struct RelayTiming: Sendable {
    var connectTimeout = TimeAmount.seconds(10)
    /// From the TCP connection to the finished WebSocket upgrade (the TLS
    /// handshake included).
    var upgradeTimeout = TimeAmount.seconds(15)
    /// A ping every interval; a ping still unanswered when the next one is
    /// due ends the connection.
    var pingInterval = TimeAmount.seconds(30)
    /// Reconnection: base, doubled per failure in a row, capped, with jitter.
    var backoffBase = TimeAmount.seconds(1)
    var backoffCap = TimeAmount.seconds(300)
    /// A connection that stayed up this long resets the backoff.
    var stableAfter = TimeAmount.seconds(30)
    /// A relay that says `rate-limited:` is left alone at least this long.
    var restFor = TimeAmount.seconds(60)
    /// A socket that takes no bytes for this long is given up.
    var stallTimeout = TimeAmount.seconds(30)
    /// How long a publish waits for the relay's `OK` on a live connection.
    var publishTimeout = TimeAmount.seconds(10)
    /// How long a new connection may take to serve the subscription (to
    /// say that the stored events have all been given).
    var subscribeTimeout = TimeAmount.seconds(30)
    /// Deletion requests for processed wraps are collected this long and
    /// leave as one event.
    var deletionDelay = TimeAmount.seconds(5)
    /// A publish no relay accepted is made again (a new wrap) after these
    /// delays, the last one for ever (plan §4.4: 5 s … 5 min).
    var republishAfter: [TimeAmount] = [.seconds(5), .seconds(15), .seconds(60), .seconds(300)]

    /// Short timings for tests over loopback sockets (the transport
    /// selftest; `briglia __phone-sim --test-timing`): a check then waits
    /// fractions of a second where production waits many seconds.
    static var forTests: RelayTiming {
        var timing = RelayTiming()
        timing.connectTimeout = .seconds(3)
        timing.upgradeTimeout = .milliseconds(1_500)
        // Long enough that a busy machine does not miss a pong (the
        // keep-alive checks shorten it for their own line).
        timing.pingInterval = .seconds(5)
        timing.backoffBase = .milliseconds(40)
        timing.backoffCap = .milliseconds(320)
        timing.stableAfter = .milliseconds(400)
        timing.restFor = .milliseconds(900)
        timing.stallTimeout = .milliseconds(600)
        timing.publishTimeout = .milliseconds(1_500)
        timing.subscribeTimeout = .milliseconds(1_200)
        timing.deletionDelay = .milliseconds(150)
        timing.republishAfter = [.milliseconds(120), .milliseconds(240), .milliseconds(480)]
        return timing
    }

    func backoff(failures: Int, jitter: Double) -> TimeAmount {
        let doublings = min(max(failures, 1) - 1, 40)
        let (product, overflow) = backoffBase.nanoseconds.multipliedReportingOverflow(by: Int64(1) << Int64(doublings))
        let raw = overflow ? backoffCap.nanoseconds : min(backoffCap.nanoseconds, product)
        // Between half and the whole of the step.
        return .nanoseconds(Int64(Double(raw) * (0.5 + 0.5 * min(max(jitter, 0), 1))))
    }
}

/// One relay of a set: the WebSocket connection (swift-nio, swift-nio-ssl)
/// and its life: connect, upgrade, keep alive, notice that it is gone,
/// connect again with backoff. It knows nothing of Nostr: text frames in,
/// text frames out. Everything here runs on `loop`.
///
/// What bounds it: a frame larger than `RelayWire.maximumFrameBytes` is
/// refused by the frame decoder from its header, before its payload is
/// read; fragments are put together up to the same size; nothing is queued
/// for a socket that does not take bytes. That holds for text (`transmit`
/// answers false) and for control frames alike: a ping that arrives while
/// the socket takes no bytes is answered when it takes bytes again, and
/// only the newest one (one small pong is remembered, however many pings
/// came); the line's own ping is not written; a close frame is not
/// answered, the connection just ends. While the socket does take bytes,
/// what waits to be written is bounded by the channel's own high-water
/// mark: past it the socket "takes no bytes".
///
/// **What it does by itself, and when it no longer does.** A line acts
/// without being asked: it dials again after a failure (a timer), it sends
/// its upgrade request when a dial arrives, it pings, it answers the
/// relay's pings and close frames. The set it belongs to can be ended by
/// its owner from any thread (`RelaySet.shut`), and the loop learns of
/// that only when it next takes the owner's requests; a timer or a socket
/// callback of the line may run before that, in the very batch of work
/// the loop had already collected when the owner called. So each of those
/// entries asks `admits` **immediately before it acts** (`admitted`), and
/// `admits` reads the set's own flag, which `shut` sets before it
/// returns: whatever of the line begins after the owner ended the set
/// finds it ended, dials nothing and writes nothing, and the line ends
/// itself.
///
/// A dial is three steps of the loop, each with its look: the address is
/// resolved (`connect`), the socket is opened (the channel initializer),
/// the upgrade request is sent (`RelayUpgradeRequest`; with TLS the
/// handshake starts after that handler was told the channel is active, so
/// a refusal there also keeps the handshake from starting). What is
/// outside this is only what was already being done at the instant the
/// owner called from another thread: a resolution or a socket that had
/// been asked for (the socket may open; nothing is sent on it and it is
/// closed), a frame being written.
final class RelayLine {
    enum Cause: String, Sendable {
        case connect, tls, upgrade, closed, protocolError = "protocol", oversize, pingTimeout = "ping", stalled
        case subscriptionEnded = "subscription", rateLimited = "rate-limited", silent, stopped
    }

    struct Health: Sendable {
        var attempts = 0
        var connects = 0
        var failures = 0
        /// Why the last attempt or connection ended.
        var lastCause: Cause?
        var framesIn = 0
        var framesOut = 0
        var refusedWrites = 0
        var oversize = 0
        var binaryFrames = 0
        var pings = 0
        var pongs = 0
        /// Pongs written in answer to the relay's pings.
        var pongsOut = 0
        /// Pings from the relay whose pong was not written when they came,
        /// because the socket took no bytes.
        var pongsWithheld = 0
        /// Pings of our own that were not written for the same reason.
        var pingsWithheld = 0
        var rests = 0
        /// The delay before the reconnection that is waiting, if one is.
        var waitingMilliseconds: Int64?
        var failuresInARow = 0
        /// Times the line was about to act by itself (to dial, to send
        /// its upgrade request, a ping, a pong, a close frame), found that
        /// its set had been ended, did not, and ended.
        var unadmitted = 0
    }

    private enum State {
        case stopped
        case connecting
        case up(Channel)
        case waiting
    }

    /// Why a connection that was being prepared is not opened.
    private struct SetEnded: Error {}

    /// The bytes one read of the socket takes.
    static let readBytes = 32 * 1024

    let endpoint: RelayEndpoint
    let loop: EventLoop
    let timing: RelayTiming

    var whenUp: () -> Void = {}
    var whenDown: (Cause) -> Void = { _ in }
    var whenText: ([UInt8]) -> Void = { _ in }
    /// The set this line belongs to has not been ended by its owner. Read
    /// at the moment of the call, from the set's own flag (not from what
    /// the loop has applied so far): see the type's comment. A line with
    /// no set is always admitted.
    private let admits: @Sendable () -> Bool

    private(set) var health = Health()
    private var state = State.stopped
    /// Every connection attempt has a number; whatever an older attempt
    /// still reports is ignored.
    private var attempt = 0
    private var pendingChannel: Channel?
    private var cause: Cause?
    private var awaitingPong = false
    private var reading = true
    private var retryTask: Scheduled<Void>?
    private var upgradeTask: Scheduled<Void>?
    private var stableTask: Scheduled<Void>?
    private var stallTask: Scheduled<Void>?
    private var pingTask: RepeatedTask?

    init(endpoint: RelayEndpoint, loop: EventLoop, timing: RelayTiming, admits: @escaping @Sendable () -> Bool = { true }) {
        self.endpoint = endpoint
        self.loop = loop
        self.timing = timing
        self.admits = admits
    }

    var isUp: Bool {
        if case .up = state { return true }
        return false
    }

    /// Up, and its socket takes bytes.
    var isWritable: Bool {
        if case .up(let channel) = state { return channel.isWritable }
        return false
    }

    func start() {
        guard case .stopped = state else { return }
        connect()
    }

    /// Ends the line for good: no reconnection.
    func stop() {
        let channel = currentChannel
        state = .stopped
        attempt += 1
        cancelTimers()
        retryTask?.cancel()
        retryTask = nil
        health.waitingMilliseconds = nil
        channel?.close(promise: nil)
        pendingChannel = nil
    }

    /// Writes one text frame. False: the line is down or its socket takes
    /// no bytes right now; nothing was queued.
    func transmit(_ text: String) -> Bool {
        guard case .up(let channel) = state, channel.isWritable else {
            health.refusedWrites += 1
            return false
        }
        var buffer = channel.allocator.buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: buffer), promise: nil)
        health.framesOut += 1
        return true
    }

    /// Ends the connection for a reason the layer above found, and connects
    /// again after the backoff (after the rest, for `rateLimited`).
    func drop(_ reason: Cause) {
        guard case .up(let channel) = state else { return }
        cause = reason
        channel.close(promise: nil)
    }

    /// Test seam (the transport selftest's `frames` group): the open
    /// WebSocket's handler on a channel the check made, an in-memory one.
    /// No socket is opened; the line takes the channel for its connection,
    /// upgraded. With `upgraded: false` the channel is a dial that has not
    /// arrived yet: it gets the handler that sends the upgrade request
    /// when the channel becomes active, and nothing else.
    func adoptForTesting(_ channel: Channel, upgraded: Bool = true) throws {
        guard case .stopped = state else { return }
        attempt += 1
        state = .connecting
        if upgraded {
            try channel.pipeline.syncOperations.addHandler(RelayFrameHandler(line: self, attempt: attempt))
        } else {
            try channel.pipeline.syncOperations.addHandler(RelayUpgradeRequest(line: self, attempt: attempt, endpoint: endpoint))
        }
    }

    /// Stops or resumes reading the socket: the relay then waits, which is
    /// what bounds the frames held for a slow consumer.
    func setReading(_ on: Bool) {
        guard reading != on else { return }
        reading = on
        awaitingPong = false
        guard case .up(let channel) = state else { return }
        _ = channel.setOption(ChannelOptions.autoRead, value: on)
        if on { channel.read() }
    }

    /// The look every entry that acts by itself takes immediately before
    /// it acts (the dial in `connect` and again where its socket is
    /// opened, the upgrade request, the line's ping, and through the
    /// frame handler a pong and a close frame).
    /// False: the owner has ended the set. Nothing is dialled or written,
    /// and the line has ended itself: no reconnection.
    fileprivate func admitted() -> Bool {
        if admits() { return true }
        health.unadmitted += 1
        stop()
        return false
    }

    private var currentChannel: Channel? {
        if case .up(let channel) = state { return channel }
        return pendingChannel
    }

    private func cancelTimers() {
        upgradeTask?.cancel()
        upgradeTask = nil
        stableTask?.cancel()
        stableTask = nil
        stallTask?.cancel()
        stallTask = nil
        pingTask?.cancel()
        pingTask = nil
    }

    // MARK: Connecting

    /// The one place a relay is dialled, for the first connection and for
    /// every one after it (the retry timer).
    private func connect() {
        let endpoint = self.endpoint
        let line = self
        // Made before the look below: it is what takes time here (the
        // trust store is read), and it reaches nobody.
        let prepared = Result { try endpoint.tlsConfiguration().map { try NIOSSLContext(configuration: $0) } }
        // The look before a relay is dialled (before its address is
        // resolved, which is where a dial begins). A retry whose timer
        // was already in the loop's batch when the owner ended the set,
        // and a start the loop was applying at that moment, end here.
        guard admitted() else { return }
        attempt += 1
        let number = attempt
        state = .connecting
        cause = nil
        awaitingPong = false
        health.attempts += 1
        health.waitingMilliseconds = nil
        guard case .success(let context) = prepared else {
            failed(.tls, number)
            return
        }
        ClientBootstrap(group: loop)
            .connectTimeout(timing.connectTimeout)
            // One bounded read at a time: when reading is stopped for a
            // slow consumer, at most this much more arrives.
            .channelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .channelOption(ChannelOptions.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: RelayLine.readBytes))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    // The socket is about to be asked for. That is a
                    // later step of the loop than `connect`: the address
                    // was resolved meanwhile, off the loop, and the owner
                    // may have ended the set since. The look again, the
                    // last thing before the connection is opened.
                    guard line.admitted() else { throw SetEnded() }
                    let pipeline = channel.pipeline.syncOperations
                    if let context {
                        try pipeline.addHandler(NIOSSLClientHandler(context: context, serverHostname: endpoint.serverName))
                    }
                    // Protocol errors are handled by `RelayFrameHandler`
                    // (NIO's own handler would close the channel before the
                    // error reaches it, and the cause would be lost).
                    let upgrader = NIOWebSocketClientUpgrader(
                        maxFrameSize: RelayWire.maximumFrameBytes, automaticErrorHandling: false
                    ) { channel, _ in
                        channel.eventLoop.makeCompletedFuture {
                            try channel.pipeline.syncOperations.addHandlers([
                                NIOWebSocketFrameAggregator(
                                    minNonFinalFragmentSize: 1, maxAccumulatedFrameCount: 64,
                                    maxAccumulatedFrameSize: RelayWire.maximumFrameBytes),
                                RelayFrameHandler(line: line, attempt: number),
                            ])
                        }
                    }
                    // `forwardBytes`: a relay may send its first frame (a
                    // NIP-42 challenge) in the same segment as the answer to
                    // the upgrade; it must reach the WebSocket decoder.
                    try pipeline.addHTTPClientHandlers(leftOverBytesStrategy: .forwardBytes, withClientUpgrade: (upgraders: [upgrader], completionHandler: { context in
                        context.pipeline.removeHandler(name: RelayUpgradeRequest.name, promise: nil)
                    }))
                    try pipeline.addHandler(RelayUpgradeRequest(line: line, attempt: number, endpoint: endpoint), name: RelayUpgradeRequest.name)
                }
            }
            .connect(host: endpoint.dialHost, port: endpoint.dialPort)
            .whenComplete { result in
                switch result {
                case .failure:
                    line.failed(.connect, number)
                case .success(let channel):
                    line.connected(channel, number)
                }
            }
    }

    private func connected(_ channel: Channel, _ number: Int) {
        // Already upgraded (the answer came before this was told): nothing to do.
        if number == attempt, case .up(let current) = state, current === channel { return }
        guard number == attempt, case .connecting = state else {
            channel.close(promise: nil)
            return
        }
        pendingChannel = channel
        upgradeTask = loop.scheduleTask(in: timing.upgradeTimeout) { [weak self] in
            guard let self, number == self.attempt, case .connecting = self.state else { return }
            self.cause = self.cause ?? .upgrade
            channel.close(promise: nil)
            self.failed(.upgrade, number)
        }
    }

    /// The WebSocket is open.
    fileprivate func upgraded(_ channel: Channel, _ number: Int) {
        guard number == attempt, case .connecting = state else {
            channel.close(promise: nil)
            return
        }
        upgradeTask?.cancel()
        upgradeTask = nil
        pendingChannel = nil
        state = .up(channel)
        health.connects += 1
        if !reading { _ = channel.setOption(ChannelOptions.autoRead, value: false) }
        stableTask = loop.scheduleTask(in: timing.stableAfter) { [weak self] in
            guard let self, number == self.attempt else { return }
            self.health.failuresInARow = 0
        }
        pingTask = loop.scheduleRepeatedTask(initialDelay: timing.pingInterval, delay: timing.pingInterval) { [weak self] _ in
            guard let self, number == self.attempt, case .up(let channel) = self.state else { return }
            // While reading is stopped for a slow consumer no pong can be
            // seen: the keep-alive rests, and starts over with the reading.
            guard self.reading else {
                self.awaitingPong = false
                return
            }
            if self.awaitingPong {
                self.drop(.pingTimeout)
                return
            }
            // Not queued for a socket that takes no bytes: the stall
            // timer is what ends such a connection.
            guard channel.isWritable else {
                self.health.pingsWithheld += 1
                return
            }
            // The line's own frame: not for a set that was ended.
            guard self.admitted() else { return }
            self.awaitingPong = true
            self.health.pings += 1
            let frame = WebSocketFrame(fin: true, opcode: .ping, maskKey: .random(), data: channel.allocator.buffer(capacity: 0))
            channel.writeAndFlush(frame, promise: nil)
        }
        whenUp()
    }

    /// The attempt, or the connection, ended.
    fileprivate func failed(_ reason: Cause, _ number: Int) {
        guard number == attempt else { return }
        if case .stopped = state { return }
        if case .waiting = state { return }
        let wasUp = isUp
        let final = cause ?? reason
        cancelTimers()
        pendingChannel?.close(promise: nil)
        pendingChannel = nil
        state = .waiting
        health.failures += 1
        health.failuresInARow += 1
        health.lastCause = final
        if final == .oversize { health.oversize += 1 }
        var delay = timing.backoff(failures: health.failuresInARow, jitter: Double.random(in: 0...1))
        if final == .rateLimited {
            health.rests += 1
            delay = max(delay, timing.restFor)
        }
        health.waitingMilliseconds = delay.nanoseconds / 1_000_000
        retryTask = loop.scheduleTask(in: delay) { [weak self] in
            guard let self, number == self.attempt, case .waiting = self.state else { return }
            self.connect()
        }
        if wasUp { whenDown(final) }
    }

    // MARK: From the handlers

    fileprivate func noted(_ reason: Cause, _ number: Int) {
        guard number == attempt, cause == nil else { return }
        cause = reason
    }

    fileprivate func text(_ bytes: [UInt8], _ number: Int) {
        guard number == attempt, isUp else { return }
        health.framesIn += 1
        whenText(bytes)
    }

    fileprivate func pong(_ number: Int) {
        guard number == attempt else { return }
        awaitingPong = false
        health.pongs += 1
    }

    fileprivate func answeredPing(_ number: Int) {
        guard number == attempt else { return }
        health.pongsOut += 1
    }

    fileprivate func withheldPong(_ number: Int) {
        guard number == attempt else { return }
        health.pongsWithheld += 1
    }

    fileprivate func binary(_ number: Int) {
        guard number == attempt else { return }
        health.binaryFrames += 1
    }

    fileprivate func writable(_ on: Bool, _ number: Int) {
        guard number == attempt, isUp else { return }
        stallTask?.cancel()
        stallTask = nil
        guard !on else { return }
        stallTask = loop.scheduleTask(in: timing.stallTimeout) { [weak self] in
            guard let self, number == self.attempt else { return }
            self.drop(.stalled)
        }
    }
}

/// Sends the upgrade request when the connection (and its TLS handshake)
/// is there, and reports why an upgrade did not happen.
private final class RelayUpgradeRequest: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    static let name = "briglia-relay-upgrade-request"

    private let line: RelayLine
    private let attempt: Int
    private let endpoint: RelayEndpoint

    init(line: RelayLine, attempt: Int, endpoint: RelayEndpoint) {
        self.line = line
        self.attempt = attempt
        self.endpoint = endpoint
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { request(context) }
    }

    func channelActive(context: ChannelHandlerContext) {
        request(context)
        context.fireChannelActive()
    }

    private func request(_ context: ChannelHandlerContext) {
        // A dial that was on its way when the owner ended the set arrives
        // here, before or after the loop applied the end: nothing is said
        // on it, and it is closed.
        guard line.admitted() else {
            context.close(promise: nil)
            return
        }
        let address = endpoint.address
        let standard = address.secure ? 443 : 80
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: address.port == standard ? address.host : "\(address.host):\(address.port)")
        headers.add(name: "Content-Length", value: "0")
        context.write(wrapOutboundOut(.head(HTTPRequestHead(version: .http1_1, method: .GET, uri: address.resource, headers: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Anything but the 101 the upgrade handler consumes: not a relay.
        if case .head = unwrapInboundIn(data) {
            line.noted(.upgrade, attempt)
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        let tls = error is NIOSSLError || error is BoringSSLError || error is NIOSSLExtraError
        line.noted(tls ? .tls : .upgrade, attempt)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        line.failed(.connect, attempt)
        context.fireChannelInactive()
    }
}

/// The open WebSocket: complete text frames up, pings answered, the end
/// of the connection reported once.
private final class RelayFrameHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let line: RelayLine
    private let attempt: Int
    /// The payload of the newest ping that came while the socket took no
    /// bytes: its pong is written when the socket takes bytes again. One
    /// at most, however many pings came (a pong answers the newest ping).
    private var owedPong: [UInt8]?
    /// The relay's close frame came: nothing after it is answered.
    private var closing = false

    init(line: RelayLine, attempt: Int) {
        self.line = line
        self.attempt = attempt
    }

    func handlerAdded(context: ChannelHandlerContext) {
        line.upgraded(context.channel, attempt)
    }

    /// Asked before each frame this handler writes by itself (a pong, the
    /// answer to a close frame, the close frame that names a refused
    /// frame). False: the owner has ended the set; nothing is written, and
    /// the connection ends.
    private func admitted(_ context: ChannelHandlerContext) -> Bool {
        if line.admitted() { return true }
        closing = true
        owedPong = nil
        context.close(promise: nil)
        return false
    }

    private func pong(_ context: ChannelHandlerContext, _ payload: [UInt8]) {
        guard admitted(context) else { return }
        var data = context.channel.allocator.buffer(capacity: payload.count)
        data.writeBytes(payload)
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: data)), promise: nil)
        line.answeredPing(attempt)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard !closing else { return }
        switch frame.opcode {
        case .text:
            var payload = frame.unmaskedData
            line.text(payload.readBytes(length: payload.readableBytes) ?? [], attempt)
        case .ping:
            var payload = frame.unmaskedData
            let bytes = payload.readBytes(length: payload.readableBytes) ?? []
            // Control output obeys the rule of `transmit`: nothing is
            // queued for a socket that takes no bytes. A relay that sends
            // pings and reads nothing would otherwise have a pong queued
            // for every one of them.
            guard context.channel.isWritable else {
                owedPong = bytes
                line.withheldPong(attempt)
                return
            }
            pong(context, bytes)
        case .pong:
            line.pong(attempt)
        case .connectionClose:
            line.noted(.closed, attempt)
            closing = true
            // The answer is one frame; a socket that takes no bytes gets
            // none, and the connection ends at once.
            guard context.channel.isWritable else {
                context.close(promise: nil)
                return
            }
            guard admitted(context) else { return }
            let answer = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: context.channel.allocator.buffer(capacity: 0))
            context.writeAndFlush(wrapOutboundOut(answer)).whenComplete { _ in context.close(promise: nil) }
        case .binary:
            line.binary(attempt)
        default:
            break
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        line.writable(context.channel.isWritable, attempt)
        if context.channel.isWritable, !closing, let payload = owedPong {
            owedPong = nil
            pong(context, payload)
        }
        context.fireChannelWritabilityChanged()
    }

    /// A frame the decoder or the aggregator refused (too large, or not
    /// WebSocket): the cause is noted first, the relay is told with a close
    /// frame if the socket takes it, and the connection ends. Nothing of
    /// the refused frame was handed up.
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        var code = WebSocketErrorCode.protocolError
        if let websocket = error as? NIOWebSocketError, websocket == .invalidFrameLength {
            line.noted(.oversize, attempt)
            code = .messageTooLarge
        } else if let aggregation = error as? NIOWebSocketFrameAggregator.Error, aggregation == .accumulatedFrameSizeIsTooLarge || aggregation == .tooManyFragments {
            line.noted(.oversize, attempt)
            code = .messageTooLarge
        } else {
            line.noted(.protocolError, attempt)
        }
        guard admitted(context) else { return }
        var data = context.channel.allocator.buffer(capacity: 2)
        data.write(webSocketErrorCode: code)
        context.write(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: data)), promise: nil)
        context.flush()
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        line.failed(.closed, attempt)
        context.fireChannelInactive()
    }
}
