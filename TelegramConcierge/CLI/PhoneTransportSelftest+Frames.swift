import BrigliaLink
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
import NIOWebSocket

// Groups `frames` and `socket-control` (stage S4, corrections after the
// first review, finding R5): what a line writes by itself (pongs, its own
// ping, the answer to a close frame) obeys the rule of its text frames:
// nothing is queued for a socket that takes no bytes.
//
// `frames` opens no socket at all: the line's real frame handler sits on
// an in-memory channel (NIO's `EmbeddedChannel`), whose writability the
// check sets and whose outbound frames it counts one by one. `socket-
// control` does the same over a loopback socket whose peer stops reading.

extension PhoneTransportSelftest {
    private struct FrameBench {
        let channel: EmbeddedChannel
        let line: RelayLine

        func ping(_ payload: [UInt8]) {
            var data = channel.allocator.buffer(capacity: payload.count)
            data.writeBytes(payload)
            try? channel.writeInbound(WebSocketFrame(fin: true, opcode: .ping, data: data))
        }

        /// Every frame the line has written since the last call.
        func written() -> [WebSocketFrame] {
            var frames: [WebSocketFrame] = []
            while let frame = try? channel.readOutbound(as: WebSocketFrame.self) { frames.append(frame) }
            return frames
        }

        func writable(_ on: Bool) {
            channel.isWritable = on
            channel.pipeline.fireChannelWritabilityChanged()
        }

        func end() {
            line.stop()
            _ = try? channel.finish()
        }
    }

    /// `set`: the line belongs to a set, which the check ends by turning
    /// the flag off (what `RelaySet.shut` does to its lines).
    private static func frameBench(_ timing: RelayTiming, set: TransportFlag? = nil) -> FrameBench? {
        guard let endpoint = try? RelayEndpoint(loopback: "ws://127.0.0.1:9") else { return nil }
        let channel = EmbeddedChannel()
        // In memory: "connected" opens nothing.
        guard let peer = try? SocketAddress(ipAddress: "127.0.0.1", port: 9), (try? channel.connect(to: peer).wait()) != nil else { return nil }
        let line = RelayLine(endpoint: endpoint, loop: channel.embeddedEventLoop, timing: timing, admits: { set?.isOn ?? true })
        guard (try? line.adoptForTesting(channel)) != nil, line.isUp else { return nil }
        return FrameBench(channel: channel, line: line)
    }

    private static func payload(_ frame: WebSocketFrame) -> [UInt8] {
        var data = frame.data
        return data.readBytes(length: data.readableBytes) ?? []
    }

    static func framesChecks(_ log: TransportLog) {
        var timing = RelayTiming.forTests
        // Nothing but what a check asks for: the keep-alive and the stall
        // timer far away, no reconnection (an in-memory channel has
        // nowhere to connect to).
        timing.pingInterval = .seconds(3_600)
        timing.stallTimeout = .seconds(3_600)
        timing.backoffBase = .seconds(3_600)
        timing.backoffCap = .seconds(3_600)
        guard let bench = frameBench(timing) else {
            log.check("PR1 the line's frame handler on an in-memory channel", false)
            return
        }
        for number in 0..<3 { bench.ping([0x61, UInt8(number)]) }
        var out = bench.written()
        log.check("PR1 on a socket that takes bytes every ping is answered with a pong that carries its payload",
                  out.count == 3 && out.allSatisfy { $0.opcode == .pong } && out.map { payload($0) } == [[0x61, 0], [0x61, 1], [0x61, 2]]
                    && bench.line.health.pongsOut == 3 && bench.line.health.pongsWithheld == 0, "\(out.count) \(bench.line.health)")

        // The socket takes no bytes, and 2,000 pings come.
        bench.writable(false)
        let refusedText = !bench.line.transmit(#"["REQ","bl",{}]"#)
        for number in 0..<2_000 {
            var bytes = [UInt8](repeating: 0x70, count: 123)
            bytes.append(UInt8(number >> 8))
            bytes.append(UInt8(number & 0xFF))
            bench.ping(bytes)
        }
        out = bench.written()
        log.check("PR2 2,000 pings on a socket that takes no bytes queue not one frame: no pong, as no text",
                  refusedText && out.isEmpty && bench.line.health.pongsOut == 3 && bench.line.health.pongsWithheld == 2_000 && bench.line.isUp,
                  "\(out.count) frames queued, \(bench.line.health)")

        // It takes bytes again: one pong, for the newest ping.
        bench.writable(true)
        out = bench.written()
        let newest = out.first.map { payload($0) } ?? []
        log.check("PR3 when the socket takes bytes again exactly one pong is written, the answer to the newest ping",
                  out.count == 1 && out.first?.opcode == .pong && newest.count == 125 && Array(newest.suffix(2)) == [UInt8(1_999 >> 8), UInt8(1_999 & 0xFF)]
                    && bench.line.health.pongsOut == 4, "\(out.count) \(newest.suffix(2))")
        bench.writable(false)
        bench.writable(true)
        out = bench.written()
        log.check("PR4 and nothing more is owed afterwards", out.isEmpty && bench.line.health.pongsOut == 4, "\(out.count)")
        bench.end()

        // The line's own ping.
        var eager = timing
        eager.pingInterval = .seconds(1)
        guard let pinger = frameBench(eager) else {
            log.check("PR5 a second in-memory line", false)
            return
        }
        pinger.channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        out = pinger.written()
        let sentPing = out.count == 1 && out.first?.opcode == .ping && pinger.line.health.pings == 1
        try? pinger.channel.writeInbound(WebSocketFrame(fin: true, opcode: .pong, data: pinger.channel.allocator.buffer(capacity: 0)))
        pinger.writable(false)
        pinger.channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        out = pinger.written()
        log.check("PR5 the line's own ping is not written to a socket that takes no bytes, and no pong is then awaited",
                  sentPing && out.isEmpty && pinger.line.health.pings == 1 && pinger.line.health.pingsWithheld == 1 && pinger.line.isUp,
                  "\(sentPing) \(out.count) \(pinger.line.health)")
        // A close frame while the socket takes no bytes: no answer is
        // queued, the connection ends; what comes after is not answered.
        pinger.ping([1])
        try? pinger.channel.writeInbound(WebSocketFrame(fin: true, opcode: .connectionClose, data: pinger.channel.allocator.buffer(capacity: 0)))
        pinger.ping([2])
        out = pinger.written()
        log.check("PR6 a close frame on a socket that takes no bytes is not answered: the connection ends, and the pong that was owed is dropped",
                  out.isEmpty && !pinger.line.isUp && pinger.line.health.lastCause == .closed && !pinger.channel.isActive,
                  "\(out.count) \(pinger.line.health)")
        pinger.end()

        // A close frame on a socket that takes bytes: one answer.
        guard let closer = frameBench(timing) else {
            log.check("PR7 a third in-memory line", false)
            return
        }
        try? closer.channel.writeInbound(WebSocketFrame(fin: true, opcode: .connectionClose, data: closer.channel.allocator.buffer(capacity: 0)))
        for number in 0..<50 { closer.ping([UInt8(number)]) }
        out = closer.written()
        log.check("PR7 a close frame is answered once, and no ping after it is answered",
                  out.count == 1 && out.first?.opcode == .connectionClose && !closer.line.isUp && closer.line.health.pongsOut == 0, "\(out.map { $0.opcode })")
        closer.end()

        // The stall timer is what ends a connection that stays unwritable.
        var stalling = timing
        stalling.stallTimeout = .milliseconds(600)
        guard let stuck = frameBench(stalling) else {
            log.check("PR8 a fourth in-memory line", false)
            return
        }
        stuck.writable(false)
        for number in 0..<500 { stuck.ping([UInt8(number & 0xFF)]) }
        let before = stuck.line.isUp
        stuck.channel.embeddedEventLoop.advanceTime(by: .milliseconds(600))
        out = stuck.written()
        log.check("PR8 a socket that takes no bytes for the stall time is given up (cause stalled), with nothing ever queued for it",
                  before && out.isEmpty && !stuck.line.isUp && stuck.line.health.lastCause == .stalled && stuck.line.health.pongsWithheld == 500,
                  "\(out.count) \(stuck.line.health)")
        stuck.end()
    }

    /// Fourth review, R12 and its family: what a line writes by itself it
    /// writes only while its set has not been ended. The set is ended
    /// here by a flag the line reads (`RelaySet` gives its lines its own);
    /// the line's timer, or the relay's frame, then comes on the in-memory
    /// channel, and what the line wrote is counted frame by frame.
    static func framesEnded(_ log: TransportLog) {
        var timing = RelayTiming.forTests
        timing.pingInterval = .seconds(1)
        timing.stallTimeout = .seconds(3_600)
        timing.backoffBase = .seconds(3_600)
        timing.backoffCap = .seconds(3_600)

        // The line's own ping.
        var set = TransportFlag()
        guard let pinger = frameBench(timing, set: set) else {
            log.check("PR12 an in-memory line", false)
            return
        }
        pinger.channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        var out = pinger.written()
        let pinged = out.count == 1 && out.first?.opcode == .ping && pinger.line.health.pings == 1
        try? pinger.channel.writeInbound(WebSocketFrame(fin: true, opcode: .pong, data: pinger.channel.allocator.buffer(capacity: 0)))
        set.turnOff()
        pinger.channel.embeddedEventLoop.advanceTime(by: .seconds(1))
        out = pinger.written()
        log.check("PR12 a line whose set was ended does not write its own ping when the ping's time comes: it ends",
                  pinged && out.isEmpty && pinger.line.health.pings == 1 && pinger.line.health.unadmitted == 1 && !pinger.line.isUp
                    && !pinger.channel.isActive, "\(pinged) \(out.count) \(pinger.line.health)")
        pinger.end()

        // The relay's pings: one that comes after the end, and one whose
        // pong was owed (the socket took no bytes) when the set ended.
        timing.pingInterval = .seconds(3_600)
        set = TransportFlag()
        let owing = TransportFlag()
        guard let asked = frameBench(timing, set: set), let owed = frameBench(timing, set: owing) else {
            log.check("PR13 two in-memory lines", false)
            return
        }
        asked.ping([1])
        let answered = asked.written().count == 1
        set.turnOff()
        asked.ping([2])
        out = asked.written()
        owed.writable(false)
        owed.ping([3])
        owing.turnOff()
        owed.writable(true)
        let later = owed.written()
        log.check("PR13 a line whose set was ended answers no ping, neither one that comes now nor one whose pong it owed: it ends",
                  answered && out.isEmpty && asked.line.health.pongsOut == 1 && asked.line.health.unadmitted == 1 && !asked.line.isUp
                    && later.isEmpty && owed.line.health.pongsOut == 0 && owed.line.health.pongsWithheld == 1 && owed.line.health.unadmitted == 1
                    && !owed.line.isUp && !owed.channel.isActive,
                  "\(answered) \(out.count) \(asked.line.health) / \(later.count) \(owed.line.health)")
        asked.end()
        owed.end()

        // The relay's close frame.
        set = TransportFlag()
        guard let closer = frameBench(timing, set: set) else {
            log.check("PR14 an in-memory line", false)
            return
        }
        set.turnOff()
        try? closer.channel.writeInbound(WebSocketFrame(fin: true, opcode: .connectionClose, data: closer.channel.allocator.buffer(capacity: 0)))
        out = closer.written()
        log.check("PR14 a line whose set was ended does not answer a close frame: the connection just ends",
                  out.isEmpty && !closer.line.isUp && closer.line.health.unadmitted == 1 && !closer.channel.isActive, "\(out.map { $0.opcode }) \(closer.line.health)")
        closer.end()

        // A frame the decoder refused: the control, then the same after the end.
        set = TransportFlag()
        guard let named = frameBench(timing), let silent = frameBench(timing, set: set) else {
            log.check("PR15 two in-memory lines", false)
            return
        }
        named.channel.pipeline.fireErrorCaught(NIOWebSocketError.invalidFrameLength)
        let told = named.written()
        set.turnOff()
        silent.channel.pipeline.fireErrorCaught(NIOWebSocketError.invalidFrameLength)
        out = silent.written()
        log.check("PR15 a frame that is too large is named to the relay in a close frame, and not for a set that was ended: that connection just ends",
                  told.count == 1 && told.first?.opcode == .connectionClose && named.line.health.lastCause == .oversize && named.line.health.unadmitted == 0
                    && out.isEmpty && !silent.line.isUp && silent.line.health.unadmitted == 1 && !silent.channel.isActive,
                  "\(told.map { $0.opcode }) \(out.map { $0.opcode }) \(silent.line.health)")
        named.end()
        silent.end()

        // A dial that arrives: the upgrade request. The channel is not
        // active yet when the line takes it; "connected" makes it so.
        func dial(_ set: TransportFlag) -> (parts: Int, line: RelayLine, active: Bool)? {
            guard let endpoint = try? RelayEndpoint(loopback: "ws://127.0.0.1:9"), let peer = try? SocketAddress(ipAddress: "127.0.0.1", port: 9)
            else { return nil }
            let channel = EmbeddedChannel()
            let line = RelayLine(endpoint: endpoint, loop: channel.embeddedEventLoop, timing: timing, admits: { set.isOn })
            guard (try? line.adoptForTesting(channel, upgraded: false)) != nil, (try? channel.connect(to: peer).wait()) != nil else { return nil }
            var parts = 0
            while (try? channel.readOutbound(as: HTTPClientRequestPart.self)) != nil { parts += 1 }
            let active = channel.isActive
            line.stop()
            _ = try? channel.finish()
            return (parts, line, active)
        }
        let open = TransportFlag()
        let ended = TransportFlag()
        ended.turnOff()
        let sent = dial(open)
        let unsent = dial(ended)
        log.check("PR16 a dial that arrives sends the upgrade request, and not for a set that was ended meanwhile: nothing is said on it, and it is closed",
                  sent?.parts == 2 && sent?.active == true && sent?.line.health.unadmitted == 0
                    && unsent?.parts == 0 && unsent?.active == false && unsent?.line.health.unadmitted == 1,
                  "\(String(describing: sent?.parts)) \(String(describing: unsent?.parts)) \(String(describing: unsent?.active)) \(String(describing: unsent?.line.health.unadmitted))")
    }

    static func socketControl(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let clock = PhoneLinkClock()
        guard let server = try? FakeRelayServer(loop: group.next(), clock: clock), (try? await server.start()) != nil,
              let endpoint = try? RelayEndpoint(loopback: await server.address()) else {
            log.check("SETUP-PS26 the fake relay server starts", false)
            return
        }
        // A relay that reads nothing and sends pings. (The line's own ping
        // and the stall timer are far away: what is seen is the answer to
        // the relay's pings and nothing else.)
        var patient = TransportWorld.timing
        patient.pingInterval = .seconds(120)
        patient.stallTimeout = .seconds(120)
        let stuck = TransportLineProbe(endpoint, group.next(), timing: patient)
        stuck.start()
        _ = await transportEventually { stuck.ups == 1 }
        await server.setFaults { $0.stopReading = true }
        let block = "[\"NOTICE\",\"" + String(repeating: "z", count: 48_000) + "\"]"
        var refusedWrite = false
        for _ in 0..<2_000 {
            if !(await stuck.transmit(block)) { refusedWrite = true; break }
        }
        await server.inject(.pings(count: 2_000, payloadBytes: 125))
        let seen = await transportEventually(30) {
            let health = await stuck.health()
            return health.pongsWithheld + health.pongsOut >= 2_000
        }
        var health = await stuck.health()
        let upMeanwhile = await stuck.isUp()
        log.check("PS26 2,000 pings from a relay that reads nothing: not one pong is written while the socket takes no bytes, and the connection stays",
                  refusedWrite && seen && health.pongsOut == 0 && health.pongsWithheld == 2_000 && upMeanwhile && stuck.downs.isEmpty,
                  "refused \(refusedWrite), \(health)")
        // The relay reads again: it gets one pong, not two thousand.
        await server.setFaults { $0.stopReading = false }
        let answered = await transportEventually(30) { await server.currentStats().pongs >= 1 }
        await transportPause(0.5)
        let pongs = await server.currentStats().pongs
        health = await stuck.health()
        log.check("PS27 when the relay reads again it gets exactly one pong", answered && pongs == 1 && health.pongsOut == 1, "\(pongs) pongs, \(health)")
        await stuck.stop()

        // The size of a frame is refused from its header alone.
        let probe = TransportLineProbe(endpoint, group.next())
        probe.start()
        _ = await transportEventually { probe.ups == 1 }
        await server.inject(.headerOnly(payloadBytes: RelayWire.maximumFrameBytes + 1))
        let cut = await transportEventually { probe.downs.last == .oversize }
        health = await probe.health()
        log.check("PS28 the header of a frame one byte too large ends the connection (cause oversize) before a byte of its payload was sent",
                  cut && health.oversize == 1 && probe.texts.isEmpty, "\(probe.downs) \(health.oversize)")
        _ = await transportEventually { probe.ups == 2 }
        await server.inject(.headerOnly(payloadBytes: RelayWire.maximumFrameBytes))
        await transportPause(0.4)
        let downs = probe.downs
        let stillUp = await probe.isUp()
        log.check("PS29 the header of a frame of exactly the largest size ends nothing: the line waits for its payload",
                  stillUp && downs == [.oversize], "\(downs)")
        await probe.stop()
        await server.stop()
    }
}

// The queue between a relay set and its owner, by itself (no socket, no
// loop): changes of connectivity nobody took are kept as their result.
extension PhoneTransportSelftest {
    static func inboxChecks(_ log: TransportLog) async {
        /// What a consumer takes, after the pushes: "c<up>" or "wrap".
        func drained(_ pushes: [RelaySetEvent]) async -> (taken: [String], peak: Int) {
            let inbox = RelayInbox()
            for event in pushes { inbox.push(event) }
            inbox.finish()
            var taken: [String] = []
            while let event = await inbox.next() {
                switch event {
                case .connectivity(let up): taken.append("c\(up)")
                case .wrap: taken.append("wrap")
                }
            }
            return (taken, inbox.peak)
        }
        var entropy = SystemEntropy()
        let key = LinkSecretKey.generate(entropy: &entropy)
        guard let event = try? Deletion.request(
            eventIDs: [String(repeating: "a", count: 64)], ofKind: GiftWrap.durableKind, secret: key, now: 1_700_000_000, entropy: &entropy) else {
            log.check("PR9 an event for the queue", false)
            return
        }
        var cycles: [RelaySetEvent] = [.connectivity(up: 1)]
        for _ in 0..<128 { cycles += [.connectivity(up: 0), .connectivity(up: 1)] }
        let many = await drained(cycles)
        log.check("PR9 128 losses and returns of every connection that nobody took wait as two entries, not 257: every connection was gone, and one is there now",
                  many.taken == ["c0", "c1"] && many.peak == 2, "\(many)")
        let never = await drained([.connectivity(up: 2), .connectivity(up: 1), .connectivity(up: 2), .connectivity(up: 1)])
        let down = await drained([.connectivity(up: 2), .connectivity(up: 0)])
        let again = await drained([.connectivity(up: 2), .connectivity(up: 0), .connectivity(up: 1), .connectivity(up: 2)])
        log.check("PR10 a loss of every connection is never dropped from the queue and never made up: without one only the last count waits; with one, it and the count after it",
                  never.taken == ["c1"] && never.peak == 1 && down.taken == ["c0"] && again.taken == ["c0", "c2"], "\(never) \(down) \(again)")
        let mixed = await drained([
            .connectivity(up: 1), .wrap(event, relay: 0), .connectivity(up: 0), .connectivity(up: 2), .wrap(event, relay: 1),
            .connectivity(up: 1), .connectivity(up: 0),
        ])
        log.check("PR11 what was delivered between two changes keeps its place: only changes with nothing between them are joined",
                  mixed.taken == ["c1", "wrap", "c0", "c2", "wrap", "c0"], "\(mixed)")
    }
}
