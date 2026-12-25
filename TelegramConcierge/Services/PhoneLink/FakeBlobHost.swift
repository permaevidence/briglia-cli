import BrigliaLink
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// A Blossom host on the loopback interface, for the selftests and the
/// phone simulator (stage S10). It speaks the part of BUD-01/02 the phone
/// channel uses (`PUT /upload`, `GET /<sha256>`, `DELETE /<sha256>`, each
/// checked against a kind 24242 authorization), keeps blobs in memory,
/// logs every request, and can misbehave on demand. It binds 127.0.0.1
/// only and is never part of production.
final class FakeBlobHost: @unchecked Sendable {
    struct Faults: Sendable {
        /// Uploads are answered with this status (401, 413, 415, 500…).
        var refuseUploads: Int?
        /// Downloads get these bytes changed (the first byte flipped).
        var corruptDownloads = false
        /// Downloads are answered 404 whatever is stored.
        var hideBlobs = false
        /// Downloads answer 500.
        var failDownloads = false
        /// Deletes answer 500 and keep the blob.
        var failDeletes = false
        /// Uploads are answered 200 with a descriptor of another hash.
        var wrongDescriptor = false
        /// Downloads answer a redirect to this URL instead of the blob.
        var redirectTo: String?
        /// Downloads claim this Content-Length and send the blob.
        var claimedLength: Int?
        /// Answers carry no Content-Length (the encoder sends them chunked):
        /// only the size of what arrives tells how large a body is.
        var omitLength = false
        /// Uploads are held, unanswered, while this is set (selftests: a
        /// send caught in the middle of its upload). Each held upload is
        /// counted when it arrives and answered once the flag is cleared.
        var holdUploads = false
        /// (Stage S11, the fake push endpoint) `POST /ping` is answered
        /// with this status (default 200).
        var pingStatus: Int?
    }

    struct Request: Sendable, Equatable {
        let method: String
        let path: String
        let status: Int
        /// The signer of the authorization, when there was a valid one.
        let signer: String?
    }

    private let lock = NSLock()
    private var blobs: [String: [UInt8]] = [:]
    private var log: [Request] = []
    /// (Stage S11) The bodies of the pings received, in order.
    private var pingBodies: [[UInt8]] = []
    // Compare in place. Never add incoming routing hints to the request log.
    private var expectedRoute: String?
    private var routeMismatches = 0
    func expectPingRoute(_ route: String?) { lock.withLock { expectedRoute = route } }
    var pingRoutesMatched: Bool { lock.withLock { routeMismatches == 0 } }
    private var faultsValue = Faults()
    private var heldCount = 0
    private let loop: EventLoop
    private var channel: Channel?
    private(set) var port = 0
    /// What "now" is for the authorization's expiry (the tests' clock).
    let now: @Sendable () -> Int64

    init(loop: EventLoop, now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.loop = loop
        self.now = now
    }

    var base: String { "http://127.0.0.1:\(port)" }

    var faults: Faults {
        get { lock.withLock { faultsValue } }
        set { lock.withLock { faultsValue = newValue } }
    }

    var requests: [Request] { lock.withLock { log } }
    /// How many uploads arrived while `holdUploads` was set.
    var heldUploads: Int { lock.withLock { heldCount } }
    fileprivate func noteHeld() { lock.withLock { heldCount += 1 } }
    var pings: [[UInt8]] { lock.withLock { pingBodies } }
    var stored: [String: [UInt8]] { lock.withLock { blobs } }

    func put(_ bytes: [UInt8]) {
        lock.withLock { blobs[BlobCipher.sha256Hex(bytes)] = bytes }
    }

    func start() async throws {
        let host = self
        let made = try await ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(FakeBlobHandler(host: host))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        channel = made
        port = made.localAddress?.port ?? 0
    }

    func stop() async {
        try? await channel?.close()
        channel = nil
    }

    /// Handles one complete request (on the event loop).
    fileprivate func answer(_ head: HTTPRequestHead, _ body: [UInt8]) -> (status: Int, headers: [(String, String)], body: [UInt8]) {
        let path = head.uri.split(separator: "?").first.map(String.init) ?? head.uri
        let faults = self.faults
        let authorization = head.headers.first(name: "Authorization") ?? ""
        func record(_ status: Int, _ signer: String? = nil) {
            lock.withLock { log.append(Request(method: head.method.rawValue, path: path, status: status, signer: signer)) }
        }
        let name = String(path.dropFirst().prefix(64))
        switch (head.method, path) {
        case (.POST, "/ping"):
            // (Stage S11) The fake push endpoint: records the body.
            lock.withLock {
                if head.headers["Briglia-Route"] != (expectedRoute.map { [$0] } ?? []) { routeMismatches += 1 }
                pingBodies.append(body)
            }
            let status = faults.pingStatus ?? 200
            record(status)
            return (status, [], [])
        case (.PUT, "/upload"):
            let sha = BlobCipher.sha256Hex(body)
            guard let signer = try? BlossomAuth.check(header: authorization, .upload, sha256Hex: sha, now: now()) else {
                record(401)
                return (401, [], Array("unauthorized".utf8))
            }
            if let status = faults.refuseUploads {
                record(status, signer.hex)
                return (status, [], Array("refused".utf8))
            }
            lock.withLock { blobs[sha] = body }
            record(200, signer.hex)
            let named = faults.wrongDescriptor ? String(repeating: "0", count: 64) : sha
            let descriptor = "{\"url\":\"\(base)/\(named)\",\"sha256\":\"\(named)\",\"size\":\(body.count),\"type\":\"application/octet-stream\",\"uploaded\":\(now())}"
            return (200, [("Content-Type", "application/json")], Array(descriptor.utf8))
        case (.GET, _):
            if let location = faults.redirectTo {
                record(302)
                return (302, [("Location", location)], [])
            }
            if faults.failDownloads {
                record(500)
                return (500, [], [])
            }
            guard !faults.hideBlobs, var bytes = lock.withLock({ blobs[name] }) else {
                record(404)
                return (404, [], [])
            }
            if faults.corruptDownloads, !bytes.isEmpty { bytes[0] ^= 0xff }
            record(200)
            var headers: [(String, String)] = [("Content-Type", "application/octet-stream")]
            if let claimed = faults.claimedLength { headers.append(("X-Claimed-Length", String(claimed))) }
            if faults.omitLength { headers.append(("X-Omit-Length", "1")) }
            return (200, headers, bytes)
        case (.DELETE, _):
            guard let signer = try? BlossomAuth.check(header: authorization, .delete, sha256Hex: name, now: now()) else {
                record(401)
                return (401, [], [])
            }
            if faults.failDeletes {
                record(500, signer.hex)
                return (500, [], [])
            }
            let had = lock.withLock { blobs.removeValue(forKey: name) != nil }
            record(had ? 200 : 404, signer.hex)
            return (had ? 200 : 404, [], [])
        default:
            record(405)
            return (405, [], [])
        }
    }
}

private final class FakeBlobHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let host: FakeBlobHost
    private var head: HTTPRequestHead?
    private var body: [UInt8] = []

    init(host: FakeBlobHost) { self.host = host }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            self.head = head
            body = []
        case .body(var buffer):
            if body.count < 64 * 1_000_000, let bytes = buffer.readBytes(length: buffer.readableBytes) { body.append(contentsOf: bytes) }
        case .end:
            guard let head else { return }
            let body = self.body
            self.head = nil
            if head.method == .PUT, host.faults.holdUploads {
                host.noteHeld()
                hold(context: context, head: head, body: body)
            } else {
                respond(context: context, head: head, body: body)
            }
        }
    }

    /// A held upload: looked at again every 20 ms until uploads are no
    /// longer held, then answered as any other.
    private func hold(context: ChannelHandlerContext, head: HTTPRequestHead, body: [UInt8]) {
        context.eventLoop.scheduleTask(in: .milliseconds(20)) {
            if self.host.faults.holdUploads {
                self.hold(context: context, head: head, body: body)
            } else {
                self.respond(context: context, head: head, body: body)
            }
        }
    }

    private func respond(context: ChannelHandlerContext, head: HTTPRequestHead, body: [UInt8]) {
        let answer = host.answer(head, body)
        var response = HTTPResponseHead(version: .http1_1, status: HTTPResponseStatus(statusCode: answer.status))
        for (name, value) in answer.headers where name != "X-Claimed-Length" && name != "X-Omit-Length" { response.headers.add(name: name, value: value) }
        if let claimed = answer.headers.first(where: { $0.0 == "X-Claimed-Length" })?.1 {
            response.headers.add(name: "Content-Length", value: claimed)
        } else if answer.headers.contains(where: { $0.0 == "X-Omit-Length" }) {
            response.headers.add(name: "Transfer-Encoding", value: "chunked")
        } else {
            response.headers.add(name: "Content-Length", value: String(answer.body.count))
        }
        response.headers.add(name: "Connection", value: "close")
        context.write(wrapOutboundOut(.head(response)), promise: nil)
        if !answer.body.isEmpty {
            var buffer = context.channel.allocator.buffer(capacity: answer.body.count)
            buffer.writeBytes(answer.body)
            context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in context.close(promise: nil) }
    }
}
