import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The key rule for requests that carry an API key (Mac app plan H11 item 4):
/// a key goes only to an https address, or over plain http to this computer
/// or a private network. It is `ProviderServers.keySafe`, the rule
/// `server.save` already enforces, now applied before the first request and
/// again before every redirect hop, so a key never leaves the Mac for a
/// destination the rule refuses.
///
/// Every hop is one request with redirects refused by the transport (the 3xx
/// is delivered here); a redirect is followed only to the same host, with
/// the same scheme or http to https, to an address the rule allows, and at
/// most `maxRedirects` times.
enum KeyedHTTP {
    static let maxRedirects = 3
    /// The largest answer read (a server's model list can be long).
    static let maxBodyBytes = 16 * 1024 * 1024

    /// The first words of a probe failure caused by the rule, so a caller
    /// that only sees the failure text can still type the refusal.
    static let addressRefusalPrefix = "insecure_address:"
    static let redirectRefusalPrefix = "insecure_redirect:"

    static let addressRefusalMessage =
        "This address is not https and not on your network, so the key was not sent."
    static let redirectRefusalMessage =
        "The server redirected to another address, so the key was not sent there."

    enum Refusal: Error, Equatable, CustomStringConvertible {
        /// The address fails the rule: nothing was sent.
        case insecureAddress
        /// A redirect left the first request's host, went from https to
        /// http, failed the rule or came once too often: that hop was never
        /// sent.
        case insecureRedirect

        var description: String {
            switch self {
            case .insecureAddress: return KeyedHTTP.addressRefusalPrefix + " " + KeyedHTTP.addressRefusalMessage
            case .insecureRedirect: return KeyedHTTP.redirectRefusalPrefix + " " + KeyedHTTP.redirectRefusalMessage
            }
        }
    }

    /// Whether a key may be sent to `url` (the rule itself).
    static func allows(_ url: URL) -> Bool {
        ProviderServers.keySafe(url.absoluteString)
    }

    /// Pure: may a keyed request follow a redirect from `from` to `to`?
    static func redirectAllowed(from: URL, to: URL) -> Bool {
        guard let fromHost = from.host?.lowercased(), let toHost = to.host?.lowercased(),
              !fromHost.isEmpty, fromHost == toHost else { return false }
        let fromScheme = from.scheme?.lowercased() ?? "", toScheme = to.scheme?.lowercased() ?? ""
        guard fromScheme == toScheme || (fromScheme == "http" && toScheme == "https") else { return false }
        return allows(to)
    }

    /// A computer account is authorized for one endpoint. Use the same
    /// single-hop transport as the probes, preserving the model sender's
    /// existing response size policy and retry decisions.
    static func modelData(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard ProviderAccounts.enabled, request.value(forHTTPHeaderField: "Authorization") != nil else {
            return try await URLSession.shared.data(for: request)
        }
        return try await singleHop(request)
    }

    /// Selftest seam: answers one hop in place of the network.
    nonisolated(unsafe) static var hopForTesting: ((URLRequest) async throws -> (Data, URLResponse))?

    typealias ServiceTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    @TaskLocal static var serviceTransportForTesting: ServiceTransport?

    /// Service credentials can also be query parameters or X-API-KEY.
    static func serviceData(for request: URLRequest) async throws -> (Data, URLResponse) {
        if let test = serviceTransportForTesting { return try await test(request) }
        guard ProviderAccounts.enabled else { return try await URLSession.shared.data(for: request) }
        return try await singleHop(request)
    }

    private static func singleHop(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let result = try await NoticeHTTPTransport.sendCancellable(request, bodyLimit: Int.max)
        if let http = result.1 as? HTTPURLResponse, (300..<400).contains(http.statusCode) {
            throw Refusal.insecureRedirect
        }
        return result
    }

    /// Selftest seam: when on, every hop handed to the transport is noted in
    /// `sentForTesting` (off in production: no address is kept).
    nonisolated(unsafe) static var recordsHopsForTesting = false
    nonisolated(unsafe) static var sentForTesting: [URL] = []
    private static let sentLock = NSLock()

    /// Sends `request` (which carries a key) under the rule. Throws
    /// `Refusal` when the first address or a redirect is refused; any other
    /// error is the transport's. `failOnOverflow`: an answer longer than
    /// `maxBodyBytes` is an error (a model list) or is cut there with its
    /// status kept (a probe, which reads only the status and an excerpt).
    static func send(_ request: URLRequest, failOnOverflow: Bool = true) async throws -> (Data, URLResponse) {
        guard let first = request.url, allows(first) else { throw Refusal.insecureAddress }
        var current = request
        var hops = 0
        while true {
            if recordsHopsForTesting, let url = current.url {
                sentLock.lock(); sentForTesting.append(url); sentLock.unlock()
            }
            let (data, response) = try await (hopForTesting ?? {
                try await NoticeHTTPTransport.sendCancellable($0, bodyLimit: maxBodyBytes, failOnOverflow: failOnOverflow)
            })(current)
            guard let http = response as? HTTPURLResponse, [301, 302, 303, 307, 308].contains(http.statusCode) else {
                return (data, response)
            }
            // A redirect without a usable Location is the answer itself.
            guard let from = current.url, let location = http.value(forHTTPHeaderField: "Location"),
                  let target = URL(string: location, relativeTo: from)?.absoluteURL else {
                return (data, response)
            }
            if ProviderAccounts.enabled { throw Refusal.insecureRedirect }
            hops += 1
            guard hops <= maxRedirects, redirectAllowed(from: from, to: target) else { throw Refusal.insecureRedirect }
            var next = current
            next.url = target
            let method = (current.httpMethod ?? "GET").uppercased()
            if http.statusCode == 303 || ((http.statusCode == 301 || http.statusCode == 302) && method == "POST") {
                next.httpMethod = "GET"
                next.httpBody = nil
                next.setValue(nil, forHTTPHeaderField: "Content-Type")
            }
            current = next
        }
    }
}
