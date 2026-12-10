import Foundation

extension SIWCSelftest {
    /// 0.2.78 (the Mac app's lab): the development sign-in issuer.
    static func devIssuerTests(_ root: URL, _ c: Checks) async throws {
        let key = SIWCDevIssuer.variable
        func st(_ value: String?, version: String = "0.2.78-dev") -> SIWCDevIssuer.State {
            SIWCDevIssuer.state(environment: value.map { [key: $0] } ?? [:], version: version)
        }
        c.check("DI1 no variable: no development issuer", st(nil) == .unset)
        let v6: Bool = { if case .valid(_, _, 8124) = st("http://[::1]:8124/") { return true }; return false }()
        c.check("DI2 loopback http with a port is the issuer (127.0.0.1, [::1]; a trailing slash dropped)",
                st("http://127.0.0.1:8123") == .valid(base: "http://127.0.0.1:8123", host: "127.0.0.1", port: 8123) && v6)
        let refused = ["https://127.0.0.1:8123", "http://example.com:8123", "http://localhost:8123", "http://127.0.0.1",
                       "http://127.0.0.1:8123/path", "http://user@127.0.0.1:8123", "http://127.0.0.1:8123?x=1",
                       "http://10.0.0.1:8123", "127.0.0.1:8123", ""]
        c.check("DI3 any other value is refused, never ignored", refused.allSatisfy { st($0) == .invalid },
                "\(refused.filter { st($0) != .invalid })")
        c.check("DI4 a release version ignores the variable", st("http://127.0.0.1:8123", version: "0.2.78") == .unset)

        setenv(key, "http://127.0.0.1:8123", 1)
        defer { unsetenv(key) }
        c.check("DI5 discovery, authorize and token come from the issuer",
                SIWCEndpoint.issuer == "http://127.0.0.1:8123"
                && SIWCEndpoint.discoveryURL == "http://127.0.0.1:8123/.well-known/openid-configuration"
                && SIWCEndpoint.authorizeURL == "http://127.0.0.1:8123/api/accounts/authorize"
                && SIWCEndpoint.tokenURL == "http://127.0.0.1:8123/api/accounts/oauth/token")
        c.check("DI6 the JWKS and revocation endpoints discovery names must be on that issuer",
                SIWCAuthClient.allowedAuthURL("http://127.0.0.1:8123/jwks")
                && !SIWCAuthClient.allowedAuthURL("https://auth.openai.com/jwks")
                && !SIWCAuthClient.allowedAuthURL("http://127.0.0.1:8124/jwks")
                && !SIWCAuthClient.allowedAuthURL("http://localhost:8123/jwks"))
        c.check("DI7 no browser while it is set: the refusal is logged with the address redacted",
                SIWCDevIssuer.browserRefusal(for: "http://127.0.0.1:8123/api/accounts/authorize?state=abc&nonce=def")
                    == "browser not opened (\(key) is set): http://127.0.0.1:8123/api/accounts/authorize?…"
                && SIWCDevIssuer.browserRefusal(for: "http://x/", environment: [:]) == nil)

        // The real transport reaches a loopback fake issuer.
        let server = try FakeProviderServer()
        defer { server.stop() }
        let base = server.base
        setenv(key, base, 1)
        server.handler = { r in
            r.target.hasSuffix("/.well-known/openid-configuration")
                ? (200, #"{"issuer":"\#(base)","jwks_uri":"\#(base)/jwks","revocation_endpoint":"\#(base)/revoke"}"#)
                : (404, "{}")
        }
        SIWCAuthClient.sendOverride = nil
        let discovery = try? await SIWCAuthClient().discovery()
        c.check("DI8 the real sign-in transport reaches the loopback issuer (its discovery, its JWKS and revocation)",
                discovery?.jwksURI == base + "/jwks" && discovery?.revocationEndpoint == base + "/revoke" && server.requests.count == 1,
                "\(String(describing: discovery)) \(server.requests.count)")

        // A value that is not a loopback address stops sign-in and every request.
        setenv(key, "http://example.com:1", 1)
        var requestRefused = false
        do { _ = try await SIWCAuthClient().discovery() } catch { requestRefused = (error as? SIWCError)?.message == SIWCDevIssuer.refusal }
        let store = SIWCStore(directory: root.appendingPathComponent("store"))
        var signIn = SIWCSignIn(store: store)
        signIn.ownerLease = { nil }
        var startRefused = false
        do { _ = try await signIn.start(port: 62602, expectedClientId: nil, owner: nil, profile: "default") } catch {
            startRefused = (error as? SIWCError)?.message == SIWCDevIssuer.refusal
        }
        let nothingPending: Bool
        do { nothingPending = try store.readTokens()?.pendingLogin == nil } catch { nothingPending = false }
        c.check("DI9 a value that is not a loopback address: sign-in and every request refuse (nothing sent, nothing started)",
                requestRefused && startRefused && server.requests.count == 1 && nothingPending,
                "request \(requestRefused) start \(startRefused) sent \(server.requests.count) pending \(!nothingPending)")
    }
}
