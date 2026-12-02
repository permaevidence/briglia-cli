import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// One `RelayLine` with what it reported, for the checks. The line lives
/// on its loop; the probe hops there.
final class TransportLineProbe: @unchecked Sendable {
    let line: RelayLine
    private let lock = NSLock()
    private var upCount = 0
    private var downCauses: [RelayLine.Cause] = []
    private var received: [[UInt8]] = []

    init(_ endpoint: RelayEndpoint, _ loop: EventLoop, timing: RelayTiming = TransportWorld.timing) {
        line = RelayLine(endpoint: endpoint, loop: loop, timing: timing)
        line.whenUp = { [weak self] in self?.locked { $0.upCount += 1 } }
        line.whenDown = { [weak self] cause in self?.locked { $0.downCauses.append(cause) } }
        line.whenText = { [weak self] bytes in self?.locked { $0.received.append(bytes) } }
    }

    private func locked(_ body: (TransportLineProbe) -> Void) {
        lock.lock()
        body(self)
        lock.unlock()
    }

    var ups: Int { lock.lock(); defer { lock.unlock() }; return upCount }
    var downs: [RelayLine.Cause] { lock.lock(); defer { lock.unlock() }; return downCauses }
    var texts: [String] { lock.lock(); defer { lock.unlock() }; return received.map { String(decoding: $0, as: UTF8.self) } }
    var sizes: [Int] { lock.lock(); defer { lock.unlock() }; return received.map { $0.count } }

    func start() { line.loop.execute { self.line.start() } }
    func stop() async { try? await line.loop.submit { self.line.stop() }.get() }
    func health() async -> RelayLine.Health { (try? await line.loop.submit { self.line.health }.get()) ?? RelayLine.Health() }
    func isUp() async -> Bool { (try? await line.loop.submit { self.line.isUp }.get()) ?? false }
    func transmit(_ text: String) async -> Bool { (try? await line.loop.submit { self.line.transmit(text) }.get()) ?? false }
    func setReading(_ on: Bool) async { try? await line.loop.submit { self.line.setReading(on) }.get() }
    func drop(_ cause: RelayLine.Cause) async { try? await line.loop.submit { self.line.drop(cause) }.get() }
}

/// A TCP listener on loopback that is not a relay: it says nothing, or
/// says something that is not HTTP.
enum TransportOddServer {
    final class Greeter: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        let greeting: String
        init(_ greeting: String) { self.greeting = greeting }
        func channelActive(context: ChannelHandlerContext) {
            var buffer = context.channel.allocator.buffer(capacity: greeting.utf8.count)
            buffer.writeString(greeting)
            context.writeAndFlush(NIOAny(buffer), promise: nil)
        }
    }

    /// Answers the upgrade request by hand, with the answer and one text
    /// frame in a single write: what a relay does that sends its NIP-42
    /// challenge at once.
    final class EagerRelay: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        let frame: String
        var seen: [UInt8] = []
        var answered = false
        init(_ frame: String) { self.frame = frame }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            seen += buffer.readBytes(length: buffer.readableBytes) ?? []
            let text = String(decoding: seen, as: UTF8.self)
            guard !answered, text.contains("\r\n\r\n"),
                  let line = text.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("sec-websocket-key:") }) else { return }
            answered = true
            let key = line.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
                + Data(digest).base64EncodedString() + "\r\n\r\n"
            var out = context.channel.allocator.buffer(capacity: head.utf8.count + frame.utf8.count + 2)
            out.writeString(head)
            out.writeBytes([0x81, UInt8(frame.utf8.count)])
            out.writeString(frame)
            context.writeAndFlush(NIOAny(out), promise: nil)
        }
    }

    static func startEager(_ loop: EventLoop, frame: String) async -> (channel: Channel, port: Int)? {
        let channel = try? await ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { $0.pipeline.addHandler(EagerRelay(frame)) }
            .bind(host: "127.0.0.1", port: 0).get()
        guard let channel, let port = channel.localAddress?.port else { return nil }
        return (channel, port)
    }

    static func start(_ loop: EventLoop, greeting: String?) async -> (channel: Channel, port: Int)? {
        let channel = try? await ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                guard let greeting else { return channel.eventLoop.makeSucceededVoidFuture() }
                return channel.pipeline.addHandler(Greeter(greeting))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        guard let channel, let port = channel.localAddress?.port else { return nil }
        return (channel, port)
    }
}

extension PhoneTransportSelftest {
    static let request = #"["REQ","bl",{"kinds":[1059]}]"#

    static func socketChecks(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
              let endpoint = try? RelayEndpoint(loopback: await server.address()) else {
            log.check("SETUP-PS0 the fake relay server starts", false)
            return
        }
        let timing = TransportWorld.timing
        // First of all: nothing but this machine can reach the server.
        let host = await server.boundHost()
        log.check("PS25 the fake relay server listens on the loopback interface only", host == "127.0.0.1", host)
        guard host == "127.0.0.1" else {
            await server.stop()
            return
        }

        // Upgrade and a round trip.
        let probe = TransportLineProbe(endpoint, group.next())
        probe.start()
        let up = await transportEventually { probe.ups == 1 }
        let written = await probe.transmit(request)
        let answered = await transportEventually { probe.texts.contains(#"["EOSE","bl"]"#) }
        log.check("PS1 a line connects, upgrades to a WebSocket and exchanges text frames", up && written && answered, "\(probe.texts)")

        // The relay ends the connection: noticed, reported once, connected again.
        await server.dropConnections()
        let again = await transportEventually { probe.ups == 2 }
        var health = await probe.health()
        log.check("PS2 a closed connection is reported once and the line connects again",
                  again && probe.downs == [.closed] && health.connects == 2 && health.failures == 1, "\(probe.downs) \(health)")

        // A close frame is answered and treated the same way.
        await server.inject(.close)
        let afterClose = await transportEventually { probe.ups == 3 }
        log.check("PS3 a close frame from the relay ends the connection, and the line connects again", afterClose && probe.downs == [.closed, .closed])

        // Stable: the backoff starts over.
        let stable = await transportEventually { await probe.health().failuresInARow == 0 }
        log.check("PS4 a connection that stays up resets the backoff", stable)

        // Nobody listens: attempts with growing, capped delays.
        await server.pauseListening()
        await server.dropConnections()
        var delays: [Int: Int64] = [:]
        _ = await transportEventually(4) {
            let health = await probe.health()
            if let waiting = health.waitingMilliseconds { delays[health.failuresInARow] = waiting }
            return delays.count >= 7
        }
        let cap = timing.backoffCap.nanoseconds / 1_000_000
        let base = timing.backoffBase.nanoseconds / 1_000_000
        // Judged by failure count (the key), never by position: the poll can
        // miss a short wait on a slow runner (0.2.73, macOS CI image
        // 20261130: failure 2 was not sampled, and a positional comparison
        // then set failure 5's capped wait against failure 4's).
        // Steps of 40, 80, 160, 320 ms, each between half and the whole, so
        // below the cap a later failure's wait is never shorter.
        func step(_ failures: Int) -> Int64 { min(cap, base << Int64(min(max(failures, 1) - 1, 20))) }
        let keys = delays.keys.sorted()
        let precap = keys.filter { $0 <= 4 }
        let growing = zip(precap, precap.dropFirst()).allSatisfy { delays[$0]! <= delays[$1]! }
        let banded = keys.allSatisfy { k in delays[k]! >= step(k) / 2 && delays[k]! <= step(k) }
        let bounded = delays.values.allSatisfy { $0 <= cap && $0 >= base / 2 }
            && (delays[1].map { $0 <= base } ?? true)
            && keys.filter { $0 >= 4 }.allSatisfy { delays[$0]! >= cap / 2 }
        log.check("PS5 with nobody listening the line keeps trying, each wait at least the last, none above the cap",
                  keys.count >= 7 && precap.count >= 2 && growing && banded && bounded,
                  "\(delays.sorted { $0.key < $1.key }) keys \(keys.count) precap \(precap.count) growing \(growing) banded \(banded) bounded \(bounded)")
        health = await probe.health()
        let downNow = !(await probe.isUp())
        let unwritten = !(await probe.transmit(request))
        log.check("PS6 a connection that cannot be opened is a failure of kind connect; nothing is reported up",
                  health.lastCause == .connect && probe.ups == 3 && downNow && unwritten, "\(health)")
        try? await server.resumeListening()
        let back = await transportEventually { probe.ups == 4 }
        log.check("PS7 when the relay listens again the line comes back by itself", back)

        // stop(): no reconnection.
        await probe.stop()
        await transportPause(0.5)
        let stopped = await server.currentStats()
        let silentNow = !(await probe.transmit(request))
        log.check("PS8 a stopped line stays down and writes nothing", probe.ups == 4 && stopped.open == 0 && silentNow, "\(stopped)")

        // The upgrade is refused.
        await server.setFaults { $0.refuseUpgrade = true }
        let refused = TransportLineProbe(endpoint, group.next())
        refused.start()
        let sawRefusal = await transportEventually { await refused.health().failures >= 2 }
        health = await refused.health()
        let refusals = await server.currentStats().refusedUpgrades
        log.check("PS9 a server that answers the upgrade request with 503 is never up; the failure is of kind upgrade",
                  sawRefusal && refused.ups == 0 && health.lastCause == .upgrade && refusals >= 2, "\(health)")
        await server.setFaults { $0.refuseUpgrade = false }
        let accepted = await transportEventually { refused.ups == 1 }
        log.check("PS10 the same line is up once the server upgrades", accepted)
        await refused.stop()

        // Peers that are not relays.
        if let mute = await TransportOddServer.start(group.next(), greeting: nil),
           let muteEndpoint = try? RelayEndpoint(loopback: "ws://127.0.0.1:\(mute.port)") {
            let line = TransportLineProbe(muteEndpoint, group.next())
            line.start()
            let timedOut = await transportEventually { await line.health().failures >= 1 }
            health = await line.health()
            log.check("PS11 a peer that accepts the connection and never answers is given up after the upgrade timeout",
                      timedOut && line.ups == 0 && health.lastCause == .upgrade, "\(health)")
            await line.stop()
            try? await mute.channel.close()
        } else {
            log.check("SETUP-PS11 a silent listener can be started", false)
        }
        if let odd = await TransportOddServer.start(group.next(), greeting: "220 mail.example ESMTP\r\n\r\n"),
           let oddEndpoint = try? RelayEndpoint(loopback: "ws://127.0.0.1:\(odd.port)") {
            let line = TransportLineProbe(oddEndpoint, group.next())
            line.start()
            let failed = await transportEventually { await line.health().failures >= 2 }
            log.check("PS12 a peer that speaks something else is never up", failed && line.ups == 0)
            await line.stop()
            try? await odd.channel.close()
        } else {
            log.check("SETUP-PS12 an odd listener can be started", false)
        }

        // Keep-alive (with pings close together, for this line only).
        var eager = timing
        eager.pingInterval = .milliseconds(250)
        let alive = TransportLineProbe(endpoint, group.next(), timing: eager)
        alive.start()
        _ = await transportEventually { alive.ups == 1 }
        let ponged = await transportEventually { await alive.health().pongs >= 3 }
        health = await alive.health()
        log.check("PS13 pings are sent and answered; the connection stays", ponged && alive.downs.isEmpty && health.pings >= 3, "\(health)")
        await server.inject(.ping)
        let answeredPing = await transportEventually { await server.currentStats().pongs >= 1 }
        log.check("PS14 a ping from the relay is answered", answeredPing)
        await server.setFaults { $0.ignorePings = true }
        let gaveUp = await transportEventually { alive.downs.contains(.pingTimeout) }
        log.check("PS15 a relay that stops answering pings is given up: cause ping", gaveUp, "\(alive.downs)")
        await server.setFaults { $0.ignorePings = false }
        let revived = await transportEventually { alive.ups >= 2 && alive.downs.count == 1 }
        log.check("PS16 and the line connects again", revived)

        // Frames.
        let before = alive.texts.count
        await server.inject(.textOfSize(RelayWire.maximumFrameBytes))
        let largest = await transportEventually { alive.sizes.contains(RelayWire.maximumFrameBytes) }
        log.check("PS17 a frame of exactly the largest size is handed up", largest && alive.texts.count == before + 1)
        await server.inject(.binary([1, 2, 3]))
        await server.inject(.fragments([#"["NOTICE","#, #""in pieces""#, "]"]))
        let pieced = await transportEventually { alive.texts.last == #"["NOTICE","in pieces"]"# }
        health = await alive.health()
        log.check("PS18 a message in fragments arrives whole; a binary frame is counted and dropped",
                  pieced && health.binaryFrames == 1 && alive.downs.count == 1, "\(health)")
        let upsBefore = alive.ups
        let textsBefore = alive.texts.count
        await server.inject(.textOfSize(RelayWire.maximumFrameBytes + 1))
        let cut = await transportEventually { alive.downs.last == .oversize }
        health = await alive.health()
        log.check("PS19 a frame one byte larger ends the connection (cause oversize); nothing of it is handed up",
                  cut && alive.texts.count == textsBefore && health.oversize == 1, "\(alive.downs) \(health.oversize)")
        _ = await transportEventually { alive.ups == upsBefore + 1 }
        let half = String(repeating: "y", count: RelayWire.maximumFrameBytes / 2 + 8)
        await server.inject(.fragments([#"["NOTICE",""#, half, half, #""]"#]))
        let cutAgain = await transportEventually { alive.downs.filter { $0 == .oversize }.count == 2 }
        log.check("PS20 fragments that add up to more than the largest size end the connection too", cutAgain && alive.texts.count == textsBefore)
        _ = await transportEventually { alive.ups == upsBefore + 2 }

        // Reading stops and resumes.
        await alive.setReading(false)
        await transportPause(0.1)
        let held = alive.texts.count
        let downsBefore = alive.downs.count
        for index in 0..<60 { await server.inject(.text("[\"NOTICE\",\"n\(index)\"]")) }
        // Longer than two ping intervals: no pong can be seen meanwhile,
        // and the connection must not be given up for it.
        await transportPause(1.2)
        let whileStopped = alive.texts.count - held
        await alive.setReading(true)
        let all = await transportEventually { alive.texts.count == held + 60 }
        let tail = alive.texts.suffix(60)
        log.check("PS21 a line told to stop reading hands nothing up and is not given up for the pongs it cannot see; told to read again, everything arrives, in order",
                  whileStopped == 0 && all && Array(tail) == (0..<60).map { "[\"NOTICE\",\"n\($0)\"]" } && alive.downs.count == downsBefore,
                  "while stopped \(whileStopped), total \(alive.texts.count - held), \(alive.downs)")

        // A relay that does not read: nothing is queued without bound.
        // (Pings far apart, so that the stall is what ends it.)
        await alive.stop()
        var patient = timing
        patient.pingInterval = .seconds(20)
        let stuck = TransportLineProbe(endpoint, group.next(), timing: patient)
        stuck.start()
        _ = await transportEventually { stuck.ups == 1 }
        await server.setFaults { $0.stopReading = true }
        let block = "[\"NOTICE\",\"" + String(repeating: "z", count: 48_000) + "\"]"
        var refusedWrite = false
        var writtenFrames = 0
        for _ in 0..<2_000 {
            if await stuck.transmit(block) { writtenFrames += 1 } else { refusedWrite = true; break }
        }
        // Refused while the connection is up: because the socket is full,
        // not because the line is down.
        let upWhenRefused = await stuck.isUp()
        health = await stuck.health()
        log.check("PS22 a socket that takes no more bytes refuses the write while the connection is up; nothing is queued for it",
                  refusedWrite && upWhenRefused && writtenFrames < 2_000 && health.refusedWrites >= 1 && stuck.downs.isEmpty,
                  "written \(writtenFrames), up \(upWhenRefused)")
        let stalled = await transportEventually { stuck.downs == [.stalled] }
        log.check("PS23 and after the stall timeout the connection is given up: cause stalled", stalled, "\(stuck.downs)")
        await stuck.stop()
        await server.setFaults { $0.stopReading = false }

        // A relay's first frame in the same segment as its answer to the upgrade.
        let first = #"["AUTH","challenge-with-the-upgrade"]"#
        if let eager = await TransportOddServer.startEager(group.next(), frame: first),
           let eagerEndpoint = try? RelayEndpoint(loopback: "ws://127.0.0.1:\(eager.port)") {
            let line = TransportLineProbe(eagerEndpoint, group.next())
            line.start()
            let kept = await transportEventually(10) { line.texts == [first] }
            log.check("PS24 a frame that arrives in the same segment as the answer to the upgrade is not lost", kept && line.ups == 1, "\(line.texts)")
            await line.stop()
            try? await eager.channel.close()
        } else {
            log.check("SETUP-PS24 an eager listener can be started", false)
        }
        await server.stop()
    }
}
