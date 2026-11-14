import Foundation
import ArgumentParser
import BrigliaLink
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOWebSocket
import NIOSSL

/// Stage S0 of the phone channel (build proof, plan §14.1): proves that the
/// new dependencies (swift-nio, swift-nio-ssl, swift-secp256k1 through
/// BrigliaLink) link into the real binary and run on this platform. It opens
/// no outside connection and touches no state (it is exempt from member
/// entry, so it takes no lease). What it does NOT prove, on purpose: a TLS
/// handshake (it only builds the client context with full verification), a
/// WebSocket upgrade or frame encoding (it only constructs a frame and an
/// HTTP head), or a real relay connection. Those belong to stage S4.
struct PhoneLinkBuildProbe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__phonelink-build-probe",
        abstract: "Internal: verify the phone-link dependencies link and run.",
        shouldDisplay: false
    )

    private final class EchoHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            context.writeAndFlush(data, promise: nil)
        }
    }

    private final class CollectHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let promise: EventLoopPromise<String>
        init(promise: EventLoopPromise<String>) { self.promise = promise }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            promise.succeed(buffer.readString(length: buffer.readableBytes) ?? "")
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) {
            promise.fail(error)
            context.close(promise: nil)
        }
    }

    func run() async throws {
        var failures = 0
        func report(_ name: String, _ ok: Bool) {
            print("\(ok ? "ok  " : "FAIL") \(name)")
            if !ok { failures += 1 }
        }
        for check in BrigliaLinkBuildProbe.run() { report(check.name, check.ok) }

        // swift-nio-ssl: a client context with full verification against the
        // system trust store (the only configuration the channel will use).
        do {
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.minimumTLSVersion = .tlsv12
            _ = try NIOSSLContext(configuration: tls)
            report("tls client context (system trust store, full verification)",
                   tls.certificateVerification == .fullVerification)
        } catch {
            report("tls client context (threw \(type(of: error)))", false)
        }

        // NIOWebSocket + NIOHTTP1: a masked text frame and an upgrade head.
        var payload = ByteBufferAllocator().buffer(capacity: 16)
        payload.writeString("[\"REQ\"]")
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: [1, 2, 3, 4], data: payload)
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/")
        report("websocket frame and http head", frame.opcode == .text && frame.length == 7 && head.method == .GET)

        // NIOPosix: one loopback echo over real sockets.
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let server = try await ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { $0.pipeline.addHandler(EchoHandler()) }
                .bind(host: "127.0.0.1", port: 0).get()
            let port = server.localAddress?.port ?? 0
            let promise = group.next().makePromise(of: String.self)
            struct EchoTimeout: Error {}
            // Never hang the proof: a missing echo fails after five seconds.
            group.next().scheduleTask(in: .seconds(5)) { promise.fail(EchoTimeout()) }
            let client = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(CollectHandler(promise: promise)) }
                .connect(host: "127.0.0.1", port: port).get()
            var hello = client.allocator.buffer(capacity: 8)
            hello.writeString("briglia")
            try await client.writeAndFlush(hello).get()
            let echoed = try await promise.futureResult.get()
            report("loopback echo over swift-nio", echoed == "briglia")
            try? await client.close().get()
            try? await server.close().get()
        } catch {
            report("loopback echo over swift-nio (threw \(type(of: error)))", false)
        }
        try? await group.shutdownGracefully()

        print(failures == 0 ? "PHONELINK BUILD PROBE: ALL OK" : "PHONELINK BUILD PROBE: \(failures) FAILED")
        if failures != 0 { throw ExitCode(1) }
    }
}
