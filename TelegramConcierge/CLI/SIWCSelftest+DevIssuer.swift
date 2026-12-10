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
        // (The in-process transport counts calls: nothing may reach it either.)
        final class Calls: @unchecked Sendable { var n = 0 }
        let calls = Calls()
        SIWCAuthClient.sendOverride = { _, _ in calls.n += 1; throw SIWCError(.local, "selftest: network disabled") }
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
                requestRefused && startRefused && server.requests.count == 1 && calls.n == 0 && nothingPending,
                "request \(requestRefused) start \(startRefused) sent \(server.requests.count) transport \(calls.n) pending \(!nothingPending)")

        // Revocation sends a development issuer only its own tokens. A store
        // whose registrations file is gone (as after a partial restore) holds
        // a token of unknown issuer: deleted locally, sent nowhere.
        SIWCAuthClient.sendOverride = nil
        server.handler = { r in
            if r.target.hasSuffix("/.well-known/openid-configuration") {
                return (200, #"{"issuer":"\#(base)","jwks_uri":"\#(base)/jwks","revocation_endpoint":"\#(base)/revoke"}"#)
            }
            return r.target.hasPrefix("/revoke") ? (200, "") : (404, "{}")
        }
        unsetenv(key)
        let (unknown, _, _) = try await activeStore(root.appendingPathComponent("di10"), tokens: tokens("D10"))
        try FileManager.default.removeItem(at: unknown.registrationsFile)
        setenv(key, base, 1)
        let before = server.requests.count
        let unknownStones = try await unknown.retireAll()
        var unknownConfirmed = true
        for t in unknownStones { unknownConfirmed = await SIWCSignIn(store: unknown).revokeAll(t, attempts: 1) && unknownConfirmed }
        let leaked = server.requests.dropFirst(before).contains { $0.body.contains("synthetic-refresh-D10") || $0.target.contains("synthetic-refresh-D10") }
        let unknownGone = (try unknown.readTokens())?.records.allSatisfy { $0.tokens == nil } ?? false
        c.check("DI10 a token of unknown issuer (its registration gone) is never sent to the development issuer: deleted locally, not confirmed",
                !unknownStones.isEmpty && !unknownConfirmed && !leaked && server.requests.count == before && unknownGone,
                "stones \(unknownStones.count) confirmed \(unknownConfirmed) leaked \(leaked) requests \(server.requests.count - before) gone \(unknownGone)")
        // Its own token (a registration made under it) is revoked there.
        let (own, _, _) = try await activeStore(root.appendingPathComponent("di11"), tokens: tokens("D11"))
        let ownStones = try await own.retireAll()
        var ownConfirmed = true
        for t in ownStones { ownConfirmed = await SIWCSignIn(store: own).revokeAll(t, attempts: 1) && ownConfirmed }
        c.check("DI11 the development issuer's own token is revoked there",
                !ownStones.isEmpty && ownConfirmed && server.requests.contains { $0.target.hasPrefix("/revoke") && $0.body.contains("synthetic-refresh-D11") },
                "stones \(ownStones.count) confirmed \(ownConfirmed)")
        // A record carried through a new registration: a production record
        // whose registration was lost, then a sign-in under the development
        // issuer with the same client: the old token moves to the cleanup
        // list. Only the new token is sent there; the carried one is sent
        // nowhere, and both are gone locally.
        unsetenv(key)
        let (carried, carriedPaths, _) = try await activeStore(root.appendingPathComponent("di12"), tokens: tokens("D12P"))
        try FileManager.default.removeItem(at: carried.registrationsFile)
        setenv(key, base, 1)
        try await Self.signIn(carried, carriedPaths, clientId: "oaiappClientA", new: true, tokens: tokens("D12D"))
        let carriedCleanup = (try carried.readTokens())?.record("oaiappClientA")?.cleanup ?? []
        let mark = server.requests.count
        let carriedStones = try await carried.retireAll()
        var carriedConfirmed = true
        for t in carriedStones { carriedConfirmed = await SIWCSignIn(store: carried).revokeAll(t, attempts: 1) && carriedConfirmed }
        let sent = Array(server.requests.dropFirst(mark))
        let carriedGone = (try carried.readTokens())?.records.allSatisfy { $0.tokens == nil && $0.cleanup == nil } ?? false
        c.check("DI12 a token carried over from an earlier sign-in of another origin is never sent to the development issuer; the new token is revoked there; both gone locally",
                carriedCleanup.contains("synthetic-refresh-D12P") && !carriedConfirmed && carriedGone
                && sent.contains { $0.target.hasPrefix("/revoke") && $0.body.contains("synthetic-refresh-D12D") }
                && !sent.contains { $0.body.contains("synthetic-refresh-D12P") || $0.target.contains("synthetic-refresh-D12P") },
                "cleanup \(carriedCleanup.count) confirmed \(carriedConfirmed) gone \(carriedGone) sent \(sent.map(\.target))")
    }
}
