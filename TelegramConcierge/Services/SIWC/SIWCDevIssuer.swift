import Foundation

/// Development builds only: `BRIGLIA_DEV_SIWC_ISSUER=http://127.0.0.1:<port>`
/// (or `http://[::1]:<port>`) points every Sign in with ChatGPT endpoint at a
/// local fake issuer, for the Mac app's lab: discovery, authorize and token
/// (built from it), and the JWKS and revocation endpoints its discovery
/// names (which must live there too). Every process reads it, the daemon
/// and each `setup-api` child alike. Any other value is refused, never
/// ignored: sign-in and every sign-in request stop with `refusal`. While it
/// is set, Briglia opens no browser (`browserRefusal`). A release build
/// ignores the variable (`__packs-selftest --release-config` checks it).
enum SIWCDevIssuer {
    static let variable = "BRIGLIA_DEV_SIWC_ISSUER"

    enum State: Equatable {
        case unset
        /// `base` without a trailing slash; `host` as URLComponents reads it.
        case valid(base: String, host: String, port: Int)
        case invalid
    }

    static func state(environment: [String: String] = ProcessInfo.processInfo.environment,
                      version: String = adaCLIVersion) -> State {
        guard version.hasSuffix("-dev"), let raw = environment[variable] else { return .unset }
        guard let c = URLComponents(string: raw), c.scheme == "http", let host = c.host, let port = c.port,
              ["127.0.0.1", "::1", "[::1]"].contains(host), (1...65535).contains(port),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.percentEncodedPath.isEmpty || c.percentEncodedPath == "/" else { return .invalid }
        return .valid(base: raw.hasSuffix("/") ? String(raw.dropLast()) : raw, host: host, port: port)
    }

    static let refusal = "\(variable) must be http://127.0.0.1:<port> or http://[::1]:<port>; ChatGPT sign-in is refused until it is."

    /// The issuer base when one is in effect.
    static var base: String? {
        if case .valid(let base, _, _) = state() { return base }
        return nil
    }

    /// An address without its query or fragment (a sign-in address carries
    /// its state, nonce and challenge there).
    static func redacted(_ address: String) -> String {
        guard var c = URLComponents(string: address) else { return "(an address)" }
        let hadQuery = c.query != nil || c.fragment != nil
        c.query = nil
        c.fragment = nil
        return (c.string ?? "(an address)") + (hadQuery ? "?…" : "")
    }

    /// While the variable is set (development builds), the line logged in
    /// place of opening a browser; nil otherwise.
    static func browserRefusal(for address: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                               version: String = adaCLIVersion) -> String? {
        guard state(environment: environment, version: version) != .unset else { return nil }
        return "browser not opened (\(variable) is set): \(redacted(address))"
    }
}
