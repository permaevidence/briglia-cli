import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// The key rule (Mac app plan H11 item 4): a key goes only to an https
/// address or to one on the user's own network, checked before every keyed
/// probe and model listing and before every redirect hop; a saved key is
/// reused only for its saved address. Everything runs against a loopback
/// stand-in server (`FakeProviderServer`) or the transport seam; the
/// acceptance check is that a refused destination receives no request.
enum HostContractKeyRule {
    static let key = "sk-kr-synthetic-" + "0123456789abcdef"

    static func run(_ log: HostCheckLog) async {
        rule(log)
        await refusedBeforeSending(log)
        await reachableButRefused(log)
        await listingsAndRedirects(log)
        await seamRedirects(log)
        await storedKey(log)
    }

    // MARK: KR1 the rule itself (exactly server.save's)

    private static func rule(_ log: HostCheckLog) {
        let allowed = ["https://api.example.com/v1", "https://8.8.8.8/v1", "http://localhost:1234/v1", "http://127.0.0.1:1234/v1",
                       "http://127.9.9.9/v1", "http://10.1.2.3:8080/v1", "http://172.16.0.1/v1", "http://172.31.255.255/v1",
                       "http://192.168.1.20:11434/v1", "http://mybox.local:1234/v1", "http://[::1]:1234/v1"]
        let refused = ["http://api.example.com/v1", "http://8.8.8.8/v1", "http://172.32.0.1/v1", "http://172.15.0.1/v1",
                       "http://192.169.1.1/v1", "http://[::ffff:127.0.0.1]:1234/v1", "http://[fe80::1]/v1", "http://[fd00::1]/v1",
                       "http://127.1:1234/v1", "http://localhost.evil.com/v1"]
        for raw in allowed {
            log.check("KR1 allowed: \(raw)", URL(string: raw).map(KeyedHTTP.allows) == true && ProviderServers.keySafe(raw))
        }
        for raw in refused {
            log.check("KR1 refused: \(raw)", URL(string: raw).map(KeyedHTTP.allows) != true && !ProviderServers.keySafe(raw))
        }
        let pairs: [(String, String, Bool)] = [
            ("http://127.0.0.1:1/v1/models", "http://127.0.0.1:1/v2/models", true),
            ("http://127.0.0.1:1/v1/models", "https://127.0.0.1:2/v1/models", true),
            ("https://api.example.com/v1", "https://API.example.com/v2", true),
            ("https://api.example.com/v1", "http://api.example.com/v1", false),
            ("https://api.example.com/v1", "https://other.example.com/v1", false),
            ("http://127.0.0.1:1/v1", "http://localhost:1/v1", false),
            ("http://192.168.77.2/v1", "http://192.168.77.3/v1", false),
        ]
        for (from, to, ok) in pairs {
            log.check("KR1 redirect \(from) → \(to): \(ok ? "followed" : "refused")",
                      KeyedHTTP.redirectAllowed(from: URL(string: from)!, to: URL(string: to)!) == ok)
        }
    }

    // MARK: KR2 a refused address: nothing reaches the transport

    private static func sentCount() -> (keyed: Int, transport: Int) {
        (KeyedHTTP.sentForTesting.count, NoticeHTTPTransport.requestsStartedForTesting)
    }

    private static func refusedBeforeSending(_ log: HostCheckLog) async {
        let before = sentCount()
        let started = Date()
        let custom = await SetupAPICore.probe(["kind": "custom", "base_url": "http://8.8.8.8:9/v1", "model": "m", "api_key": key])
        let models = await SetupAPICore.probe(["kind": "models", "base_url": "http://8.8.8.8:9/v1", "api_key": key])
        let responses = await SetupAPICore.probe(["kind": "responses", "base_url": "http://8.8.8.8:9/v1", "model": "m", "api_key": key])
        let direct = await Probes.chatCompletion(baseURL: "http://8.8.8.8:9/v1", apiKey: key, model: "m")
        let directResponses = await Probes.responses(baseURL: "http://8.8.8.8:9/v1", apiKey: key, model: "m")
        let listing = await MenuEnvironment.listLocalModels(baseURL: "http://8.8.8.8:9/v1", apiKey: key)
        let after = sentCount()
        func code(_ r: [String: Any]) -> String? { (r["error"] as? [String: Any])?["code"] as? String }
        log.check("KR2a keyed `custom`, `models` and `responses` probes to a public http address: insecure_address",
                  code(custom) == "insecure_address" && code(models) == "insecure_address" && code(responses) == "insecure_address",
                  "\(custom) \(models) \(responses)")
        log.check("KR2b the shared probe, Responses probe and model listing refuse it themselves (menu, phone and wizard go through them)",
                  direct?.hasPrefix(KeyedHTTP.addressRefusalPrefix) == true && directResponses?.hasPrefix(KeyedHTTP.addressRefusalPrefix) == true
                    && listing == .failure(.insecureAddress), "\(String(describing: direct)) \(String(describing: directResponses)) \(listing)")
        log.check("KR2c nothing was handed to any transport, and no time was spent waiting on a network",
                  after == before && Date().timeIntervalSince(started) < 3, "before \(before) after \(after)")
    }

    // MARK: KR3 a reachable destination the rule refuses receives nothing

    private static func reachableButRefused(_ log: HostCheckLog) async {
        guard let server = try? FakeProviderServer() else { log.check("KR3 setup: a loopback server", false); return }
        defer { server.stop() }
        server.handler = { _ in (200, #"{"data":[{"id":"kr-model"}]}"#) }
        // Candidate spellings of this computer that the rule refuses; the
        // first one a keyless request actually reaches is the destination.
        var destination: String?
        for host in ["[::ffff:127.0.0.1]", "127.1"] {
            let base = "http://\(host):\(server.port)/v1"
            let before = server.requests.count
            _ = await MenuEnvironment.listLocalModels(baseURL: base, apiKey: nil)
            if server.requests.count > before, !ProviderServers.keySafe(base) { destination = base; break }
        }
        guard let base = destination else {
            print("· KR3 not run on this platform: no refused spelling of this computer was reachable without a key; KR2 covers the transport")
            return
        }
        let before = server.requests.count
        let custom = await SetupAPICore.probe(["kind": "custom", "base_url": base, "model": "kr-model", "api_key": key])
        let models = await SetupAPICore.probe(["kind": "models", "base_url": base, "api_key": key])
        let listing = await MenuEnvironment.listLocalModels(baseURL: base, apiKey: key)
        log.check("KR3 a destination that is reachable (a keyless request arrived) but refused by the rule receives no keyed request at all",
                  server.requests.count == before && listing == .failure(.insecureAddress)
                    && (custom["error"] as? [String: Any])?["code"] as? String == "insecure_address"
                    && (models["error"] as? [String: Any])?["code"] as? String == "insecure_address"
                    && !server.requests.contains { $0.headers["authorization"]?.contains(key) == true },
                  "destination \(base) requests \(server.requests.count - before)")
    }

    // MARK: KR4 listings and redirects against the loopback server

    private static func listingsAndRedirects(_ log: HostCheckLog) async {
        guard let server = try? FakeProviderServer() else { log.check("KR4 setup: a loopback server", false); return }
        defer { server.stop() }
        let port = server.port
        server.handler = { request in
            switch request.target {
            case "/same/v1/models": return (302, "")
            case "/same/v2/models": return (200, #"{"data":[{"id":"a-model"},{"id":"b-model"}]}"#)
            case "/away/v1/models": return (302, "")
            case "/away/v1/chat/completions": return (307, "")
            case "/v1/models": return (200, #"{"models":[{"name":"llama"}]}"#)
            default: return (404, "{}")
            }
        }
        server.extraHeaders = { request in
            switch request.target {
            case "/same/v1/models": return "Location: /same/v2/models\r\n"
            case "/away/v1/models": return "Location: http://localhost:\(port)/v1/models\r\n"
            case "/away/v1/chat/completions": return "Location: http://localhost:\(port)/v1/chat/completions\r\n"
            default: return nil
            }
        }
        let plain = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/v1", "api_key": key])
        log.check("KR4a the `models` probe lists a server's models with its key (names only)",
                  plain["ok"] as? Bool == true && plain["models"] as? [String] == ["llama"]
                    && server.requests.last?.headers["authorization"] == "Bearer \(key)", "\(plain)")
        let before = server.requests.count
        let same = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/same/v1", "api_key": key])
        log.check("KR4b a redirect to the same host is followed, with the key, to the answer",
                  same["models"] as? [String] == ["a-model", "b-model"] && server.requests.count == before + 2, "\(same)")
        let beforeAway = server.requests.count
        let away = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/away/v1", "api_key": key])
        log.check("KR4c a redirect to another host name (even this computer's) is refused: insecure_redirect, the next hop never sent",
                  (away["error"] as? [String: Any])?["code"] as? String == "insecure_redirect" && server.requests.count == beforeAway + 1,
                  "\(away) requests \(server.requests.count - beforeAway)")
        let beforeProbe = server.requests.count
        let probe = await SetupAPICore.probe(["kind": "custom", "base_url": server.base + "/away/v1", "model": "m", "api_key": key])
        log.check("KR4d a keyed chat probe answered with a redirect elsewhere: insecure_redirect, the next hop never sent",
                  (probe["error"] as? [String: Any])?["code"] as? String == "insecure_redirect" && server.requests.count == beforeProbe + 1,
                  "\(probe) requests \(server.requests.count - beforeProbe)")
        let empty = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/missing", "api_key": key])
        log.check("KR4e a server that answers with an error: http_error with its status",
                  (empty["error"] as? [String: Any])?["code"] as? String == "http_error" && empty["status"] as? Int == 404, "\(empty)")
    }

    // MARK: KR5 redirect rules through the transport seam (https cases)

    private static func seamRedirects(_ log: HostCheckLog) async {
        var hops: [URL] = []
        func run(_ first: String, _ answer: @escaping (URL) -> (Int, String?)) async -> Result<Int, KeyedHTTP.Refusal> {
            hops = []
            KeyedHTTP.hopForTesting = { request in
                hops.append(request.url!)
                let (status, location) = answer(request.url!)
                var headers: [String: String] = [:]
                if let location { headers["Location"] = location }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
            }
            defer { KeyedHTTP.hopForTesting = nil }
            var request = URLRequest(url: URL(string: first)!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            do {
                let (_, response) = try await KeyedHTTP.send(request)
                return .success((response as? HTTPURLResponse)?.statusCode ?? 0)
            } catch let refusal as KeyedHTTP.Refusal {
                return .failure(refusal)
            } catch { return .success(-1) }
        }
        let downgrade = await run("https://api.example.test/v1/models") { url in
            url.scheme == "https" ? (302, "http://api.example.test/v1/models") : (200, nil)
        }
        log.check("KR5a https → http on the same host: refused, only the first hop sent",
                  downgrade == .failure(.insecureRedirect) && hops.count == 1, "\(downgrade) \(hops)")
        let upgrade = await run("http://127.0.0.1:1/v1/models") { url in
            url.scheme == "http" ? (308, "https://127.0.0.1:2/v1/models") : (200, nil)
        }
        log.check("KR5b http → https on the same host: followed", upgrade == .success(200) && hops.count == 2, "\(upgrade) \(hops)")
        let loop = await run("https://api.example.test/v1/models") { url in (302, url.path + "x") }
        log.check("KR5c more than three redirects: refused after the third is followed (four hops)",
                  loop == .failure(.insecureRedirect) && hops.count == 4, "\(loop) \(hops.count)")
        let noLocation = await run("https://api.example.test/v1/models") { _ in (302, nil) }
        log.check("KR5d a redirect without a Location is the answer itself", noLocation == .success(302) && hops.count == 1)
        var postMethod = ""
        KeyedHTTP.hopForTesting = { request in
            if request.url?.path == "/v2" { postMethod = request.httpMethod ?? "" }
            let status = request.url?.path == "/v1" ? 303 : 200
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                            headerFields: status == 303 ? ["Location": "/v2"] : [:])!)
        }
        var post = URLRequest(url: URL(string: "https://api.example.test/v1")!)
        post.httpMethod = "POST"
        post.httpBody = Data("{}".utf8)
        _ = try? await KeyedHTTP.send(post)
        KeyedHTTP.hopForTesting = nil
        log.check("KR5e a 303 after a POST continues as a GET", postMethod == "GET", postMethod)
    }

    // MARK: KR6 a saved key is reused only for its saved address

    private static func storedKey(_ log: HostCheckLog) async {
        guard let server = try? FakeProviderServer() else { log.check("KR6 setup: a loopback server", false); return }
        defer { server.stop() }
        server.handler = { request in request.target.hasSuffix("/models") ? (200, #"{"data":[{"id":"kr-saved"}]}"#) : (404, "{}") }
        let saved = HostContractProviderOps.setupAPI("apply", ["server": ["action": "save", "name": "KR server", "base_url": server.base + "/v1",
                                                                         "api_key": key, "model": "kr-saved"]])
        let servers = (HostContractProviderOps.setupAPI("status")?["providers"] as? [String: Any])?["servers"] as? [[String: Any]] ?? []
        guard saved?["ok"] as? Bool == true, let id = servers.first(where: { $0["name"] as? String == "KR server" })?["id"] as? String else {
            log.check("KR6 setup: a saved server with a key", false, "\(String(describing: saved)) \(servers)"); return
        }
        let before = server.requests.count
        let reuse = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/v1", "server_id": id])
        log.check("KR6a `server_id` with its own saved address: the saved key is sent",
                  reuse["models"] as? [String] == ["kr-saved"] && server.requests.count == before + 1
                    && server.requests.last?.headers["authorization"] == "Bearer \(key)", "\(reuse)")
        let trailing = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/v1/", "server_id": id])
        log.check("KR6b the same address with a trailing slash is the saved address (server.save's normalization)",
                  trailing["ok"] as? Bool == true, "\(trailing)")
        let beforeOther = server.requests.count
        let other = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/v2", "server_id": id])
        let otherHost = await SetupAPICore.probe(["kind": "custom", "base_url": "http://localhost:\(server.port)/v1", "model": "m", "server_id": id])
        log.check("KR6c another address with that `server_id`: stored_key_other_address, and nothing is sent",
                  (other["error"] as? [String: Any])?["code"] as? String == "stored_key_other_address"
                    && (otherHost["error"] as? [String: Any])?["code"] as? String == "stored_key_other_address"
                    && server.requests.count == beforeOther, "\(other) \(otherHost)")
        let missing = await SetupAPICore.probe(["kind": "models", "base_url": server.base + "/v1", "server_id": "srv-none"])
        log.check("KR6d an unknown `server_id`: not_found", (missing["error"] as? [String: Any])?["code"] as? String == "not_found")
        let typed = await SetupAPICore.probe(["kind": "custom", "base_url": "http://api.example.com/v1", "model": "m", "server_id": id, "api_key": key])
        log.check("KR6e a typed key with a refused address is refused whatever `server_id` says",
                  (typed["error"] as? [String: Any])?["code"] as? String == "insecure_address", "\(typed)")
        let savedBase = HostContractPairing.stored(ProviderProfiles.customBaseURLKey)
        let legacy = HostContractProviderOps.setupAPI("apply", ["provider": ["profile": "custom", "base_url": "http://api.example.com/v1",
                                                                             "api_key": key, "model": "m"]])
        log.check("KR6f `apply provider.custom` with a key for a refused address: insecure_address, nothing saved",
                  HostContractProviderOps.code(legacy) == "insecure_address"
                    && HostContractPairing.stored(ProviderProfiles.customBaseURLKey) == savedBase, "\(String(describing: legacy))")
    }
}
