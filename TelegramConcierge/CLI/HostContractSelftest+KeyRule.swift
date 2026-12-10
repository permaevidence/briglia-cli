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
        log.check("KR0 hop recording is off unless a test turns it on (no address kept in production)",
                  KeyedHTTP.recordsHopsForTesting == false)
        KeyedHTTP.recordsHopsForTesting = true
        rule(log)
        await refusedBeforeSending(log)
        await reachableButRefused(log)
        await listingsAndRedirects(log)
        await seamRedirects(log)
        await storedKey(log)
        await echoedKeys(log)
        await longAnswersAndResponses(log)
        await browserSettings(log)
        phoneCodes(log)
    }

    // MARK: KR1 the rule itself (exactly server.save's)

    private static func rule(_ log: HostCheckLog) {
        let allowed = ["https://api.example.com/v1", "https://8.8.8.8/v1", "http://localhost:1234/v1", "http://127.0.0.1:1234/v1",
                       "http://127.9.9.9/v1", "http://10.1.2.3:8080/v1", "http://172.16.0.1/v1", "http://172.31.255.255/v1",
                       "http://192.168.1.20:11434/v1", "http://mybox.local:1234/v1", "http://[::1]:1234/v1"]
        let refused = ["http://api.example.com/v1", "http://8.8.8.8/v1", "http://172.32.0.1/v1", "http://172.15.0.1/v1",
                       "http://192.169.1.1/v1", "http://[::ffff:127.0.0.1]:1234/v1", "http://[fe80::1]/v1", "http://[fd00::1]/v1",
                       "http://127.1:1234/v1", "http://localhost.evil.com/v1",
                       // Ambiguous or out-of-range IPv4 (some resolvers read a leading zero as octal).
                       "http://010.0.0.1/v1", "http://192.168.001.20/v1", "http://10.0.0.256/v1", "http://1.2.3/v1", "http://10.0.0.1.5/v1",
                       // Only http and https.
                       "ftp://127.0.0.1/v1", "ws://localhost:1234/v1", "file://localhost/v1"]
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
        // On a host the key rule allows over plain http (the user's own
        // network), so only the scheme rule can refuse it.
        let downgrade = await run("https://192.168.77.10/v1/models") { url in
            url.scheme == "https" ? (302, "http://192.168.77.10/v1/models") : (200, nil)
        }
        log.check("KR5a https → http on the same host (one the rule allows over http): refused, only the first hop sent",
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

    // MARK: KR7 a key echoed by the server never comes back out

    private static func echoedKeys(_ log: HostCheckLog) async {
        guard let server = try? FakeProviderServer() else { log.check("KR7 setup: a loopback server", false); return }
        defer { server.stop() }
        let echo = key
        server.handler = { request in
            if request.target.hasSuffix("/models") { return (200, #"{"data":[{"id":"\#(echo)"},{"id":"prefix-\#(echo)"},{"id":"kr-clean"}]}"#) }
            // The key straddles the excerpt's 140-character cut.
            if request.body.contains("kr-cut") { return (401, String(repeating: "x", count: 130) + echo + " tail") }
            // The key straddles the transport's 16 MiB cut, after blanks.
            if request.body.contains("kr-limit") { return (401, String(repeating: " ", count: KeyedHTTP.maxBodyBytes - 10) + echo) }
            return (401, #"{"error":{"message":"bad key \#(echo) refused"}}"#)
        }
        let saved = HostContractProviderOps.setupAPI("apply", ["server": ["action": "save", "name": "KR echo", "base_url": server.base + "/v1",
                                                                         "api_key": key, "model": "kr-clean"]])
        let servers = (HostContractProviderOps.setupAPI("status")?["providers"] as? [String: Any])?["servers"] as? [[String: Any]] ?? []
        guard saved?["ok"] as? Bool == true, let id = servers.first(where: { $0["name"] as? String == "KR echo" })?["id"] as? String else {
            log.check("KR7 setup: a saved server with a key", false); return
        }
        let listed = HostContractProviderOps.setupAPI("probe", ["kind": "models", "base_url": server.base + "/v1", "server_id": id])
        log.check("KR7a `models` with the saved key: names that carry the key are dropped from the reply (stdout)",
                  listed?["models"] as? [String] == ["kr-clean"], "\(String(describing: listed))")
        let chat = HostContractProviderOps.setupAPI("probe", ["kind": "custom", "base_url": server.base + "/v1", "model": "m", "server_id": id])
        let reason = chat?["reason"] as? String ?? ""
        log.check("KR7b a chat probe whose error body echoes the saved key: the reason says [key], never the key",
                  chat?["ok"] as? Bool == false && !reason.contains(key) && reason.contains("[key]"), "\(String(describing: chat))")
        let typed = HostContractProviderOps.setupAPI("probe", ["kind": "custom", "base_url": server.base + "/v1", "model": "m", "api_key": key])
        log.check("KR7c the same with a typed key: never echoed either",
                  !((typed?["reason"] as? String) ?? key).contains(key), "\(String(describing: typed))")
        let cut = HostContractProviderOps.setupAPI("probe", ["kind": "custom", "base_url": server.base + "/v1", "model": "kr-cut", "server_id": id])
        let cutReason = cut?["reason"] as? String ?? ""
        log.check("KR7d an echoed key across the excerpt's 140-character cut: no part of it shows ([key] instead)",
                  cut?["ok"] as? Bool == false && !cutReason.contains(String(key.prefix(8))) && cutReason.contains("[key]"),
                  "\(String(describing: cut))")
        let limit = HostContractProviderOps.setupAPI("probe", ["kind": "custom", "base_url": server.base + "/v1", "model": "kr-limit", "server_id": id])
        let limitReason = limit?["reason"] as? String ?? ""
        log.check("KR7g an error answer cut at the transport limit inside an echoed key: its status, no excerpt (no part of the key)",
                  limit?["ok"] as? Bool == false && limitReason.contains("HTTP 401") && !limitReason.contains(String(key.prefix(8))),
                  String(String(describing: limit).prefix(400)))
        // A short saved key (server.save takes any length) inside a longer name.
        guard let shortServer = try? FakeProviderServer() else { log.check("KR7e setup: a second loopback server", false); return }
        defer { shortServer.stop() }
        let short = "kr7sk6"
        shortServer.handler = { request in
            request.target.hasSuffix("/models") ? (200, #"{"data":[{"id":"x-\#(short)-y"},{"id":"kr-clean"}]}"#) : (404, "{}")
        }
        let savedShort = HostContractProviderOps.setupAPI("apply", ["server": ["action": "save", "name": "KR short", "base_url": shortServer.base + "/v1",
                                                                              "api_key": short, "model": "kr-clean"]])
        let listedServers = (HostContractProviderOps.setupAPI("status")?["providers"] as? [String: Any])?["servers"] as? [[String: Any]] ?? []
        guard savedShort?["ok"] as? Bool == true, let shortID = listedServers.first(where: { $0["name"] as? String == "KR short" })?["id"] as? String else {
            log.check("KR7e setup: a saved server with a short key", false, "\(String(describing: savedShort))"); return
        }
        let shortListed = HostContractProviderOps.setupAPI("probe", ["kind": "models", "base_url": shortServer.base + "/v1", "server_id": shortID])
        log.check("KR7e `models` with a short saved key: a longer name that contains it is dropped too",
                  shortListed?["models"] as? [String] == ["kr-clean"], "\(String(describing: shortListed))")
        // The OpenAI, Serper, Jina and Telegram probes (their dev stand-in
        // address): an error body that echoes the credential.
        guard let echoServer = try? FakeProviderServer() else { log.check("KR7f setup: a third loopback server", false); return }
        defer { echoServer.stop() }
        let token = "123456789:" + "krSyntheticTelegramToken0123456789"
        let chatToken = "123456789:" + "krchatSyntheticTelegramToken01234"
        // Each request's own credential is echoed back (Telegram's getMe
        // succeeds for the chat check, whose getChat then echoes it).
        echoServer.handler = { request in
            if request.target.contains("/getMe"), request.target.contains("krchat") {
                return (200, #"{"ok":true,"result":{"username":"kr_bot"}}"#)
            }
            if request.target.contains("/getChat") {
                return (400, #"{"ok":false,"description":"Bad Request: \#(request.target.contains("/telegram/") ? chatToken : echo) refused"}"#)
            }
            return (401, #"{"error":"refused \#(request.target.contains("/telegram/") ? token : echo)"}"#)
        }
        let devBase = ["BRIGLIA_DEV_PROBE_BASE": echoServer.base]
        var leaked: [String] = []
        let requests: [[String: Any]] = [["kind": "openai", "api_key": key], ["kind": "serper", "api_key": key],
                                         ["kind": "jina", "api_key": key], ["kind": "telegram", "token": token]]
        for request in requests {
            let r = HostContractProviderOps.setupAPI("probe", request, environment: devBase)
            let reason = r?["reason"] as? String ?? ""
            if r?["ok"] as? Bool != false || reason.contains(key) || reason.contains(token) || !reason.contains("[key]") {
                leaked.append("\(request["kind"] as? String ?? "?"): \(String(describing: r))")
            }
        }
        log.check("KR7f the OpenAI, Serper, Jina and Telegram probes: an echoed credential says [key], never itself",
                  leaked.isEmpty && echoServer.requests.count == 4, "\(leaked) \(echoServer.requests.count)")
        let chatCheck = HostContractProviderOps.setupAPI("probe", ["kind": "telegram_chat", "token": chatToken, "chat_id": "123456789"],
                                                         environment: devBase)
        let chatReason = chatCheck?["reason"] as? String ?? ""
        log.check("KR7h the Telegram chat check: getChat's echoed token says [key] (the reason code kept)",
                  chatCheck?["ok"] as? Bool == false && chatCheck?["reason_code"] as? String == "getchat_failed"
                    && !chatReason.contains(chatToken) && chatReason.contains("[key]"), "\(String(describing: chatCheck))")
    }

    // MARK: KR8 long answers, Responses redirects, local addresses

    private static func longAnswersAndResponses(_ log: HostCheckLog) async {
        guard let server = try? FakeProviderServer() else { log.check("KR8 setup: a loopback server", false); return }
        defer { server.stop() }
        let long = "{\"choices\":[{\"message\":{\"content\":\"" + String(repeating: "x", count: KeyedHTTP.maxBodyBytes + 1024) + "\"}}]}"
        // A 200 Responses answer cut short, whose partial text mentions a
        // redirect status and echoes the key.
        func incompleteAnswer(_ text: String) -> String {
            #"{"id":"resp_kr8","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"message","id":"msg_kr8","role":"assistant","status":"incomplete","content":[{"type":"output_text","text":"\#(text)"}]}]}"#
        }
        let incomplete = incompleteAnswer("HTTP 302 Found, see \(key)")
        // The key straddles the decoder's 2,000-character cut of a partial answer.
        let incompleteCut = incompleteAnswer(String(repeating: "x", count: 1990) + key)
        // The same, the partial answer starting with a combining mark (it
        // joins the space before it in the error text).
        let incompleteMark = incompleteAnswer("\u{0301}" + String(repeating: "x", count: 1989) + key)
        server.handler = { request in
            if request.target.hasSuffix("/chat/completions") { return (200, long) }
            if request.target.hasSuffix("/responses") {
                if request.body.contains("kr-incomplete-cut") { return (200, incompleteCut) }
                if request.body.contains("kr-incomplete-mark") { return (200, incompleteMark) }
                return request.body.contains("kr-incomplete") ? (200, incomplete) : (302, "")
            }
            return (404, "{}")
        }
        server.extraHeaders = { request in
            request.target.hasSuffix("/responses") && !request.body.contains("kr-incomplete") ? "Location: https://example.test/v1/responses\r\n" : nil
        }
        let big = await SetupAPICore.probe(["kind": "custom", "base_url": server.base + "/v1", "model": "m", "api_key": key])
        log.check("KR8a a keyed chat probe answered 200 with more than the listing limit is still a success (cut, not failed)",
                  big["ok"] as? Bool == true, "\(big)")
        let responses = await SetupAPICore.probe(["kind": "responses", "base_url": server.base + "/v1", "model": "m", "api_key": key])
        log.check("KR8b a Responses probe answered with a redirect: insecure_redirect (never followed, the key sent nowhere else)",
                  (responses["error"] as? [String: Any])?["code"] as? String == "insecure_redirect"
                    && !server.requests.contains { $0.target.contains("example.test") }, "\(responses)")
        let cutShort = await SetupAPICore.probe(["kind": "responses", "base_url": server.base + "/v1", "model": "kr-incomplete", "api_key": key])
        let cutReason = cutShort["reason"] as? String ?? ""
        log.check("KR8d a Responses 200 answer cut short whose text says \"HTTP 302\": a plain failure (not insecure_redirect), its reason without the partial answer",
                  cutShort["ok"] as? Bool == false && cutShort["error"] == nil && cutReason.contains("max_output_tokens")
                    && !cutReason.contains(key) && !cutReason.contains("302"), "\(cutShort)")
        let straddle = await SetupAPICore.probe(["kind": "responses", "base_url": server.base + "/v1", "model": "kr-incomplete-cut", "api_key": key])
        let straddleReason = straddle["reason"] as? String ?? ""
        log.check("KR8e a partial answer cut inside an echoed key: no part of the key shows",
                  straddle["ok"] as? Bool == false && straddleReason.contains("max_output_tokens")
                    && !straddleReason.contains(String(key.prefix(8))), "\(straddle)")
        let marked = await SetupAPICore.probe(["kind": "responses", "base_url": server.base + "/v1", "model": "kr-incomplete-mark", "api_key": key])
        let markedReason = marked["reason"] as? String ?? ""
        log.check("KR8f the same with a partial answer that starts with a combining mark: the reason only, no part of the key",
                  marked["ok"] as? Bool == false && markedReason.contains("max_output_tokens")
                    && !markedReason.contains(String(key.prefix(8))) && !markedReason.contains("xxxx"), "\(marked)")
        let local = await SetupAPICore.probe(["kind": "local", "base_url": server.base + "/v1?x=1", "model": "m"])
        log.check("KR8c the `local` probe normalizes its address as `server.save` does: a query is invalid_value",
                  (local["error"] as? [String: Any])?["code"] as? String == "invalid_value", "\(local)")
    }

    // MARK: KR9 browser settings: a saved key goes only to its saved address

    @MainActor
    private static func browserSettings(_ log: HostCheckLog) async {
        do {
            try KeychainHelper.saveBatch([ProviderProfiles.customBaseURLKey: "https://saved.example.test/v1",
                                          ProviderProfiles.customApiKeyKey: key,
                                          ProviderProfiles.customModelKey: "m"])
        } catch { log.check("KR9 setup: a saved custom endpoint", false, "\(error)"); return }
        guard let auth = try? PageAuthorizer(runner: SetupJobRunner(secrets: [:])) else { log.check("KR9 setup: page authorizer", false); return }
        let g = await auth.generation
        var env = BrowserSettingsWorkflow.Environment()
        var probes: [[String: Any]] = []
        env.probe = { probes.append($0); return ["ok": true] }
        let settings = BrowserSettingsWorkflow(auth: auth, env: env)
        func body(_ base: String, key typed: String?) -> [String: Any] {
            var v: [String: Any] = ["profile": "custom", "model": "m", "effort": "high", "text_only": false, "activate": false,
                                    "base_url": base, "protocol": "chatCompletions", "native_tool_media": true]
            if let typed { v["api_key"] = typed }
            return ["section": "provider", "values": v]
        }
        let moved = await settings.handle("verify", body: body("https://other.example.test/v1", key: nil), generation: g)
        log.check("KR9a another address with the key field blank: refused, and nothing was probed with the saved key",
                  moved.0 == 400 && probes.isEmpty, "\(moved)")
        let same = await settings.handle("verify", body: body("https://saved.example.test/v1/", key: nil), generation: g)
        log.check("KR9b the saved address (trailing slash aside) with the key field blank: probed with the saved key",
                  same.0 == 200 && probes.last?["api_key"] as? String == key, "\(same) \(probes.count)")
        let typed = await settings.handle("verify", body: body("https://other.example.test/v1", key: "sk-kr-typed-0123456789"), generation: g)
        log.check("KR9c another address with a typed key: probed with the typed key only",
                  typed.0 == 200 && probes.last?["api_key"] as? String == "sk-kr-typed-0123456789", "\(typed)")
        // The profile replaced (new address, new key) right after the page
        // read the saved pair: the old key must not go to the new address.
        let before = probes.count
        BrowserSettingsWorkflow.afterSavedPairReadForTesting = {
            BrowserSettingsWorkflow.afterSavedPairReadForTesting = nil
            try? KeychainHelper.saveBatch([ProviderProfiles.customBaseURLKey: "https://replaced.example.test/v1",
                                           ProviderProfiles.customApiKeyKey: "sk-kr-replaced-0123456789"])
        }
        let raced = await settings.handle("verify", body: body("https://replaced.example.test/v1", key: nil), generation: g)
        BrowserSettingsWorkflow.afterSavedPairReadForTesting = nil
        log.check("KR9d the profile replaced while the page reads it: the key and address come from one snapshot (refused, nothing probed)",
                  raced.0 == 400 && probes.count == before, "\(raced) \(probes.count - before)")
    }

    // MARK: KR10 the phone's code for a refusal

    private static func phoneCodes(_ log: HostCheckLog) {
        log.check("KR10 the phone maps the key rule's refusals to `insecure_address` (typed or as probe text)",
                  PhoneKeyReason.code(fromProbe: ["ok": false, "error": ["code": "insecure_redirect", "message": "x"]]) == "insecure_address"
                    && PhoneKeyReason.code(fromProbe: ["ok": false, "error": ["code": "insecure_address", "message": "x"]]) == "insecure_address"
                    && PhoneKeyReason.code(fromText: KeyedHTTP.Refusal.insecureRedirect.description) == "insecure_address"
                    && PhoneKeyReason.code(fromText: KeyedHTTP.Refusal.insecureAddress.description) == "insecure_address")
    }
}
