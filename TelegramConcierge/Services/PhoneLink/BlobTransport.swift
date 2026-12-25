import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Where one blob request goes (phone channel stage S10, plan §6).
///
/// A phone names the URLs the computer fetches (kind 15), so this is the
/// one place that decides what the computer will dial for a blob, and it
/// is strict:
///
/// - **Production:** `https://` only, the address's own host and port,
///   full certificate and host-name verification against the system trust
///   store, no redirect is ever followed (`BlobHTTP` does not read
///   `Location`). No user information, no fragment.
/// - **No private address, literal or resolved.** A host that is an IP
///   literal in a loopback, private (RFC 1918, fc00::/7, 100.64/10),
///   link-local, multicast or unspecified range is refused before
///   anything is dialled. A host name is resolved here, every address of
///   the answer is checked the same way, and the connection goes to the
///   checked address itself (the TLS name stays the host name): a name
///   whose answer has any such address is refused, and a second lookup
///   cannot change the address that is dialled.
/// - **The test seam** (`init(loopback:)`): `http://127.0.0.1:<port>` or
///   `http://localhost:<port>` only, never a name lookup. Only the
///   selftests and the phone simulator configure it.
struct BlobEndpoint: Sendable, Equatable {
    enum Refusal: Error, Equatable, Sendable {
        case notAnAddress
        /// `http://` in production.
        case plaintext
        /// A literal address in a forbidden range.
        case forbiddenAddress
        /// The loopback seam was given another host, or `https://`.
        case notLoopback
    }

    let host: String
    let port: Int
    /// The path and query, from the first `/` (at least `/`).
    let path: String
    let usesTLS: Bool
    /// The base the hosts list stores: scheme, host and port.
    var base: String { (usesTLS ? "https://" : "http://") + hostPart + (port == (usesTLS ? 443 : 80) ? "" : ":\(port)") }
    var url: String { base + path }
    private var hostPart: String { host.contains(":") ? "[\(host)]" : host }

    private init(host: String, port: Int, path: String, usesTLS: Bool) {
        self.host = host
        self.port = port
        self.path = path
        self.usesTLS = usesTLS
    }

    /// Production: `https://` only, no forbidden literal address.
    init(url text: String) throws {
        let parts = try BlobEndpoint.split(text)
        guard parts.scheme == "https" else { throw parts.scheme == "http" ? Refusal.plaintext : Refusal.notAnAddress }
        if let literal = BlobAddress(literal: parts.host), literal.isForbidden { throw Refusal.forbiddenAddress }
        self.init(host: parts.host, port: parts.port ?? 443, path: parts.path, usesTLS: true)
    }

    /// The fake blob host's seam: `http://127.0.0.1:<port>/…` or `http://localhost:<port>/…`.
    init(loopback text: String) throws {
        let parts = try BlobEndpoint.split(text)
        guard parts.scheme == "http", parts.host == "127.0.0.1" || parts.host == "localhost", let port = parts.port else {
            throw Refusal.notLoopback
        }
        self.init(host: "127.0.0.1", port: port, path: parts.path, usesTLS: false)
    }

    /// The same host with another path.
    func with(path: String) -> BlobEndpoint {
        BlobEndpoint(host: host, port: port, path: path, usesTLS: usesTLS)
    }

    /// A strict split: lower-case scheme, a host of letters, digits, `.`,
    /// `-` (or a bracketed IPv6 literal), an optional port, then the path.
    /// Nothing else: no user information, no fragment, no white space.
    static func split(_ text: String) throws -> (scheme: String, host: String, port: Int?, path: String) {
        let bytes = Array(text.utf8)
        guard bytes.count <= 2_048, bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7f }), !bytes.contains(0x23) else { throw Refusal.notAnAddress }
        guard let separator = text.range(of: "://") else { throw Refusal.notAnAddress }
        let scheme = String(text[text.startIndex..<separator.lowerBound])
        guard scheme == "https" || scheme == "http" else { throw Refusal.notAnAddress }
        let rest = text[separator.upperBound...]
        let authority: Substring
        let path: String
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[rest.startIndex..<slash]
            path = String(rest[slash...])
        } else if let query = rest.firstIndex(of: "?") {
            authority = rest[rest.startIndex..<query]
            path = "/" + String(rest[query...])
        } else {
            authority = rest
            path = "/"
        }
        guard !authority.isEmpty, !authority.contains("@") else { throw Refusal.notAnAddress }
        var host: String
        var portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { throw Refusal.notAnAddress }
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let after = authority[authority.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { throw Refusal.notAnAddress }
                portText = after.dropFirst()
            }
            guard BlobAddress(literal: host)?.isIPv6 == true else { throw Refusal.notAnAddress }
        } else {
            let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count <= 2 else { throw Refusal.notAnAddress }
            host = String(pieces[0]).lowercased()
            if pieces.count == 2 { portText = pieces[1] }
            guard !host.isEmpty, host.utf8.count <= 253,
                  host.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2e || $0 == 0x2d }),
                  !host.hasPrefix("."), !host.hasSuffix("."), !host.hasPrefix("-") else { throw Refusal.notAnAddress }
        }
        var port: Int?
        if let portText {
            guard let value = Int(portText), (1...65_535).contains(value), String(value) == portText else { throw Refusal.notAnAddress }
            port = value
        }
        return (scheme, host, port, path)
    }
}

/// One IP address, and whether a blob request may go to it.
struct BlobAddress: Equatable, Sendable {
    let bytes: [UInt8]
    var isIPv6: Bool { bytes.count == 16 }

    init?(literal text: String) {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
    }

    init(bytes: [UInt8]) { self.bytes = bytes }

    /// Loopback, private, shared (CGNAT), link-local, multicast, reserved
    /// or unspecified: never dialled for a blob.
    var isForbidden: Bool {
        if bytes.count == 4 { return BlobAddress.forbiddenIPv4(bytes) }
        guard bytes.count == 16 else { return true }
        // IPv4-mapped (::ffff:a.b.c.d) and IPv4-compatible (::a.b.c.d): the IPv4 rule.
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return BlobAddress.forbiddenIPv4(Array(bytes[12..<16]))
        }
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            // ::, ::1 and the deprecated compatible form: all refused.
            return true
        }
        if bytes[0] & 0xfe == 0xfc { return true }                     // fc00::/7 unique local
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return true } // fe80::/10 link-local
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0xc0 { return true } // fec0::/10 site-local (deprecated)
        if bytes[0] == 0xff { return true }                            // multicast
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b {
            // NAT64 (Codex S10 round 1, note 4): only the first four bytes
            // are compared, so this is 64:ff9b::/32, which holds the
            // well-known 64:ff9b::/96 and the local-use 64:ff9b:1::/48. The
            // last four bytes are read as the IPv4 address, as the /96 form
            // embeds it; other embeddings are not decoded. Not an exact
            // /96 classifier.
            return BlobAddress.forbiddenIPv4(Array(bytes[12..<16]))
        }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return true } // documentation
        return false
    }

    static func forbiddenIPv4(_ b: [UInt8]) -> Bool {
        switch b[0] {
        case 0, 10, 127: return true                         // this network, private, loopback
        case 100 where b[1] & 0xc0 == 64: return true        // 100.64/10 shared
        case 169 where b[1] == 254: return true              // link-local
        case 172 where b[1] & 0xf0 == 16: return true        // 172.16/12
        case 192 where b[1] == 168: return true              // 192.168/16
        case 192 where b[1] == 0 && b[2] == 0: return true   // 192.0.0/24 protocol assignments
        case 198 where b[1] & 0xfe == 18: return true        // 198.18/15 benchmarking
        case 224...255: return true                          // multicast, reserved, broadcast
        default: return false
        }
    }

    func socketAddress(port: Int) -> SocketAddress? {
        if bytes.count == 4 {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: bytes) }
            return SocketAddress(address, host: "")
        }
        guard bytes.count == 16 else { return nil }
        var address = sockaddr_in6()
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = in_port_t(UInt16(port).bigEndian)
        withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: bytes) }
        return SocketAddress(address, host: "")
    }

    /// Every address of a host name (getaddrinfo, off the caller's thread).
    /// Nil when the name does not resolve.
    static func resolve(_ host: String) async -> [BlobAddress]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                #if canImport(Darwin)
                hints.ai_socktype = SOCK_STREAM
                #else
                hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
                #endif
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { freeaddrinfo(first) }
                var found: [BlobAddress] = []
                var cursor: UnsafeMutablePointer<addrinfo>? = first
                while let entry = cursor {
                    if let raw = entry.pointee.ai_addr {
                        if entry.pointee.ai_family == AF_INET {
                            raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                                var copy = pointer.pointee.sin_addr
                                found.append(BlobAddress(bytes: withUnsafeBytes(of: &copy) { Array($0) }))
                            }
                        } else if entry.pointee.ai_family == AF_INET6 {
                            raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                                var copy = pointer.pointee.sin6_addr
                                found.append(BlobAddress(bytes: withUnsafeBytes(of: &copy) { Array($0) }))
                            }
                        }
                    }
                    cursor = entry.pointee.ai_next
                }
                continuation.resume(returning: found.isEmpty ? nil : found)
            }
        }
    }
}

/// One HTTP/1.1 exchange with a blob host over NIO (stage S10): one request
/// per connection, a deadline that starts once connected (the host name is
/// resolved before, with no deadline of this one; the connect has its own,
/// at most 30 s), a cap on the body
/// enforced while it arrives, and no redirect (a 3xx is just a status).
/// URLSession is not used: no FoundationNetworking on Linux, and the same
/// TLS rules as the relays.
enum BlobHTTP {
    struct Response: Sendable {
        let status: Int
        let headers: [(String, String)]
        let body: [UInt8]

        func header(_ name: String) -> String? {
            headers.first { $0.0.lowercased() == name.lowercased() }?.1
        }
    }

    enum Failure: Error, Equatable, Sendable {
        case refused(BlobEndpoint.Refusal)
        /// The host name does not resolve.
        case unresolved
        /// It resolves (also) to an address in a forbidden range.
        case forbiddenResolution
        case connect
        case tls
        case timeout
        /// The answer's body is (or says it is) larger than the cap.
        case tooLarge
        /// The connection ended before the answer was complete.
        case incomplete
        /// The network guard refused a socket that would leave loopback.
        case guarded
    }

    // MARK: The network guard (selftests and harness runs)

    /// When on, no blob request leaves the loopback interface: a host name
    /// is refused (`guarded`) and counted before it is looked up, and a
    /// socket that would go to any address but loopback just before the
    /// connection, after every other rule.
    /// On in every phone selftest process (set by the selftest commands
    /// before anything else) and in any process started with
    /// `BRIGLIA_BLOB_GUARD=1` (the stage harness exports it). Off in
    /// production, where nothing sets it.
    nonisolated(unsafe) static var networkGuard = ProcessInfo.processInfo.environment["BRIGLIA_BLOB_GUARD"] == "1"
    private static let guardLock = NSLock()
    nonisolated(unsafe) private static var refusedByGuard = 0
    /// Exchanges the guard refused in this process.
    static var guardRefusals: Int { guardLock.withLock { refusedByGuard } }

    /// The guard's first rule, before a name is looked up: with the guard
    /// on, every host name (not a literal address) of a TLS endpoint is
    /// refused unless the selftest's resolver seam answers instead of DNS.
    static func guardRefusesLookup(_ endpoint: BlobEndpoint) -> Bool {
        networkGuard && endpoint.usesTLS && resolverForTesting == nil && BlobAddress(literal: endpoint.host) == nil
    }

    static func isLoopback(_ address: SocketAddress) -> Bool {
        switch address {
        case .v4(let inner): return UInt32(bigEndian: inner.address.sin_addr.s_addr) >> 24 == 127
        case .v6(let inner):
            var copy = inner.address.sin6_addr
            let bytes = withUnsafeBytes(of: &copy) { Array($0) }
            return bytes == Array(repeating: 0, count: 15) + [1]
        default: return false
        }
    }

    /// Test seam (selftests only): the addresses a host name resolves to,
    /// in the place of the system's resolver. Never set in production.
    nonisolated(unsafe) static var resolverForTesting: ((String) -> [BlobAddress]?)?

    static func exchange(
        _ method: HTTPMethod, _ endpoint: BlobEndpoint, headers extra: [(String, String)] = [], body: [UInt8]? = nil,
        maximumBody: Int, timeoutSeconds: Int64, group: EventLoopGroup, permission: PhonePermission? = nil,
        currentPing: (@MainActor @Sendable () -> Bool)? = nil
    ) async throws -> Response {
        guard permission?.allows() != false else { throw Failure.guarded }
        // Where the socket goes: the loopback seam's own address, or a
        // checked address of the resolved name.
        let target: SocketAddress
        if !endpoint.usesTLS {
            guard let address = try? SocketAddress(ipAddress: "127.0.0.1", port: endpoint.port) else { throw Failure.connect }
            target = address
        } else {
            // The guard comes before the name is looked up: a lookup is
            // traffic too. (The resolver seam answers without any.)
            if guardRefusesLookup(endpoint) {
                guardLock.withLock { refusedByGuard += 1 }
                throw Failure.guarded
            }
            let addresses: [BlobAddress]
            if let literal = BlobAddress(literal: endpoint.host) {
                addresses = [literal]
            } else if let testing = resolverForTesting {
                guard let found = testing(endpoint.host) else { throw Failure.unresolved }
                addresses = found
            } else {
                guard let found = await BlobAddress.resolve(endpoint.host) else { throw Failure.unresolved }
                addresses = found
            }
            guard !addresses.isEmpty else { throw Failure.unresolved }
            guard addresses.allSatisfy({ !$0.isForbidden }) else { throw Failure.forbiddenResolution }
            guard let address = addresses[0].socketAddress(port: endpoint.port) else { throw Failure.connect }
            target = address
        }
        if networkGuard, !isLoopback(target) {
            guardLock.withLock { refusedByGuard += 1 }
            throw Failure.guarded
        }
        let context: NIOSSLContext?
        if endpoint.usesTLS {
            do {
                var configuration = TLSConfiguration.makeClientConfiguration()
                configuration.certificateVerification = .fullVerification
                configuration.trustRoots = .default
                context = try NIOSSLContext(configuration: configuration)
            } catch {
                throw Failure.tls
            }
        } else {
            context = nil
        }
        let loop = group.next()
        let promise = loop.makePromise(of: Response.self)
        let collector = BlobResponseCollector(promise: promise, maximumBody: maximumBody)
        var head = HTTPRequestHead(version: .http1_1, method: method, uri: endpoint.path)
        head.headers.add(name: "Host", value: endpoint.port == (endpoint.usesTLS ? 443 : 80) ? endpoint.host : "\(endpoint.host):\(endpoint.port)")
        head.headers.add(name: "User-Agent", value: "Briglia")
        head.headers.add(name: "Connection", value: "close")
        if let body { head.headers.add(name: "Content-Length", value: String(body.count)) } else if method == .PUT || method == .POST {
            head.headers.add(name: "Content-Length", value: "0")
        }
        for (name, value) in extra { head.headers.add(name: name, value: value) }
        let channel: Channel
        guard permission?.allows() != false else { throw Failure.guarded }
        do {
            channel = try await ClientBootstrap(group: loop)
                .connectTimeout(.seconds(min(timeoutSeconds, 30)))
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        if let context {
                            try pipeline.addHandler(NIOSSLClientHandler(context: context, serverHostname: endpoint.host))
                        }
                        try pipeline.addHTTPClientHandlers()
                        try pipeline.addHandler(collector)
                    }
                }
                .connect(to: target).get()
        } catch let error as NIOSSLError {
            _ = error
            throw Failure.tls
        } catch {
            throw Failure.connect
        }
        let submit: @Sendable () -> Scheduled<Void> = { [head] in
            let deadline = loop.scheduleTask(in: .seconds(timeoutSeconds)) {
                promise.fail(Failure.timeout)
                channel.close(promise: nil)
            }
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            if let body, !body.isEmpty {
                var buffer = channel.allocator.buffer(capacity: body.count)
                buffer.writeBytes(body)
                channel.write(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
            }
            channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
            return deadline
        }
        let deadline: Scheduled<Void>?
        if let currentPing {
            // Connecting suspends. Serialize the final check and enqueue with
            // local registration changes and hold delegated authority through it.
            deadline = await MainActor.run {
                guard currentPing() else { return nil }
                guard let permission else { return submit() }
                var sent: Scheduled<Void>?
                _ = permission.handoff { sent = submit() }
                return sent
            }
        } else {
            deadline = permission?.allows() == false ? nil : submit()
        }
        guard let deadline else {
            channel.close(promise: nil)
            throw Failure.guarded
        }
        defer {
            deadline.cancel()
            channel.close(promise: nil)
        }
        do {
            return try await promise.futureResult.get()
        } catch let failure as Failure {
            throw failure
        } catch is NIOSSLError {
            throw Failure.tls
        } catch {
            throw Failure.incomplete
        }
    }
}

/// Collects one response; fails it when the body exceeds the cap.
private final class BlobResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private let promise: EventLoopPromise<BlobHTTP.Response>
    private let maximumBody: Int
    private var status = 0
    private var headers: [(String, String)] = []
    private var body: [UInt8] = []
    private var done = false

    init(promise: EventLoopPromise<BlobHTTP.Response>, maximumBody: Int) {
        self.promise = promise
        self.maximumBody = maximumBody
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !done else { return }
        switch unwrapInboundIn(data) {
        case .head(let head):
            status = Int(head.status.code)
            headers = head.headers.map { ($0.name, $0.value) }
            if let length = head.headers.first(name: "Content-Length").flatMap(Int.init), length > maximumBody {
                finish(.failure(BlobHTTP.Failure.tooLarge), context)
            }
        case .body(var buffer):
            guard body.count + buffer.readableBytes <= maximumBody else {
                finish(.failure(BlobHTTP.Failure.tooLarge), context)
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) { body.append(contentsOf: bytes) }
        case .end:
            finish(.success(BlobHTTP.Response(status: status, headers: headers, body: body)), context)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(BlobHTTP.Failure.incomplete), nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error is NIOSSLError ? BlobHTTP.Failure.tls : BlobHTTP.Failure.incomplete), context)
    }

    private func finish(_ result: Result<BlobHTTP.Response, Error>, _ context: ChannelHandlerContext?) {
        guard !done else { return }
        done = true
        promise.completeWith(result)
        context?.close(promise: nil)
    }
}
