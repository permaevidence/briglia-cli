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
        // Its own token (issued by it, a registration made under it) is
        // revoked there. (The token parser records the issuer; these
        // fixtures set it as the parser would.)
        func issuedHere(_ tag: String) -> SIWCTokens { var t = tokens(tag); t.issuer = base; return t }
        let (own, _, _) = try await activeStore(root.appendingPathComponent("di11"), tokens: issuedHere("D11"))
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
        try await Self.signIn(carried, carriedPaths, clientId: "oaiappClientA", new: true, tokens: issuedHere("D12D"))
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

        // An interrupted replacement: the development registration written,
        // then the token write failing. The old production record and the new
        // registration sit side by side (bound to each other: same client, same
        // subject); the old token carries no record of the development issuer,
        // so it is never sent there.
        unsetenv(key)
        let (half, halfPaths, _) = try await activeStore(root.appendingPathComponent("di12b"), tokens: tokens("D12F"))
        try FileManager.default.removeItem(at: half.registrationsFile)
        setenv(key, base, 1)
        // The sign-in's first token write (its pending login) succeeds; the
        // second (the replacement itself) fails.
        final class Writes: @unchecked Sendable { var n = 0 }
        let writes = Writes()
        var failing = half
        failing.beforeTokenWrite = {
            writes.n += 1
            if writes.n >= 2 { throw SIWCError(.local, "selftest: the token write fails") }
        }
        let interrupted = (try? await Self.signIn(failing, halfPaths, clientId: "oaiappClientA", new: true, tokens: issuedHere("D12G"))) == nil
        let halfIssuer = (try half.readRegistrations())?.registration("oaiappClientA")?.issuer
        let halfRecord = (try half.readTokens())?.record("oaiappClientA")
        let halfOld = halfRecord?.tokens?.refresh
        // Nor is the old token refreshed there: a refresh (forced, as after a
        // 401) is refused before anything is sent.
        final class Sent: @unchecked Sendable { var tokens: [String] = [] }
        let refreshed = Sent()
        var refreshRefused = false
        do {
            _ = try await half.credential(clientId: "oaiappClientA", generation: halfRecord?.generation ?? "",
                                          rejectedAccess: halfRecord?.tokens?.access, refresh: { token in
                refreshed.tokens.append(token)
                throw SIWCError(.transient, "selftest: never sent")
            })
        } catch let error as SIWCError { refreshRefused = error.kind == .signInRequired } catch {}
        c.check("DI14 a refresh of a token the development issuer did not issue is refused before anything is sent",
                refreshRefused && refreshed.tokens.isEmpty, "refused \(refreshRefused) sent \(refreshed.tokens)")
        let mark2 = server.requests.count
        let halfStones = try await half.retireAll()
        var halfConfirmed = true
        for t in halfStones { halfConfirmed = await SIWCSignIn(store: half).revokeAll(t, attempts: 1) && halfConfirmed }
        let halfGone = (try half.readTokens())?.records.allSatisfy { $0.tokens == nil && $0.cleanup == nil } ?? false
        c.check("DI12b an interrupted replacement (the development registration written, the token write failed): the old token is never sent there; no request, not confirmed, gone locally",
                interrupted && halfIssuer == base && halfOld == "synthetic-refresh-D12F" && !halfStones.isEmpty
                && !halfConfirmed && halfGone && server.requests.count == mark2,
                "interrupted \(interrupted) issuer \(String(describing: halfIssuer)) old \(String(describing: halfOld)) confirmed \(halfConfirmed) gone \(halfGone) requests \(server.requests.count - mark2)")

        // The token parser records the development issuer with the tokens it
        // reads, and nothing otherwise: a token file written without one has
        // no `issuer` key at all (byte-identical to before).
        let reply = Data(#"{"access_token":"synthetic-access-P","token_type":"Bearer","expires_in":3600,"refresh_token":"synthetic-refresh-P","scope":"openid"}"#.utf8)
        let withIssuer = try SIWCSignIn.parseTokens(reply, now: 1_000, previousScopes: nil).0
        unsetenv(key)
        let without = try SIWCSignIn.parseTokens(reply, now: 1_000, previousScopes: nil).0
        let encodedWithout = String(decoding: try JSONEncoder().encode(without), as: UTF8.self)
        setenv(key, base, 1)
        c.check("DI13 a parsed token reply records the development issuer; without one, no issuer is recorded or written",
                withIssuer?.issuer == base && without != nil && without?.issuer == nil && !encodedWithout.contains("issuer"),
                "\(String(describing: withIssuer?.issuer)) \(String(describing: without?.issuer)) \(encodedWithout)")
    }
}
