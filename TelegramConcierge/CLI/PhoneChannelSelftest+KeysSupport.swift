import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// Stage S9a (keys and servers from the phone): the fake provider the checks
// talk to, on the loopback interface only, and the helpers of the
// `manager-keys` and `manager-canary` groups. No test reaches a provider:
// the setup-api probes are pointed here (`BRIGLIA_DEV_PROBE_BASE`, a
// development build only), a server's address is this server, and the
// OpenRouter host listing is a fake closure.

/// One request the fake provider received.
struct FakeProviderRequest: Sendable {
    let method: String
    let target: String
    /// Header names lower-cased.
    let headers: [String: String]
    let body: String
}

/// A minimal loopback HTTP/1.1 server (GET without a body included) that
/// records every request and answers with `handler`.
final class FakeProviderServer: @unchecked Sendable {
    let port: Int
    private let listenFd: Int32
    private let lock = NSLock()
    private var recorded: [FakeProviderRequest] = []
    private var running = true
    private var _handler: (@Sendable (FakeProviderRequest) -> (Int, String))?
    var handler: (@Sendable (FakeProviderRequest) -> (Int, String))? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }
    var requests: [FakeProviderRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    /// Extra response header lines for a request (CN14: a cacheable model
    /// list), or nil.
    private var _extraHeaders: (@Sendable (FakeProviderRequest) -> String?)?
    var extraHeaders: (@Sendable (FakeProviderRequest) -> String?)? {
        get { lock.lock(); defer { lock.unlock() }; return _extraHeaders }
        set { lock.lock(); _extraHeaders = newValue; lock.unlock() }
    }
    var base: String { "http://127.0.0.1:\(port)" }

    init() throws {
        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw SessionAffinity.AffinityError(description: "socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw SessionAffinity.AffinityError(description: "bind/listen") }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = Int(UInt16(bigEndian: actual.sin_port))
        listenFd = fd
        Thread { [self] in self.acceptLoop() }.start()
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        lock.unlock()
        shutdown(listenFd, Int32(SHUT_RDWR))
        close(listenFd)
    }

    private func acceptLoop() {
        while true {
            lock.lock(); let go = running; lock.unlock()
            if !go { return }
            let client = accept(listenFd, nil, nil)
            if client < 0 { if errno == EINTR { continue }; return }
            Thread { [self] in self.serve(client) }.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var headerEnd: Int?
        var length = 0
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress!, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return }
            buffer.append(contentsOf: chunk[0..<n])
            if headerEnd == nil, let boundary = buffer.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = boundary.upperBound
                let text = String(decoding: buffer[..<boundary.lowerBound], as: UTF8.self)
                for line in text.components(separatedBy: "\r\n").dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2, parts[0].lowercased() == "content-length" {
                        length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let headerEnd, buffer.count - headerEnd >= length { break }
        }
        guard let headerEnd else { return }
        let head = String(decoding: buffer[..<(headerEnd - 4)], as: UTF8.self).components(separatedBy: "\r\n")
        let line = head.first?.split(separator: " ") ?? []
        var headers: [String: String] = [:]
        for field in head.dropFirst() {
            let parts = field.split(separator: ":", maxSplits: 1)
            if parts.count == 2 { headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        let request = FakeProviderRequest(method: line.count > 0 ? String(line[0]) : "", target: line.count > 1 ? String(line[1]) : "",
                                          headers: headers, body: String(decoding: buffer[headerEnd...], as: UTF8.self))
        lock.lock(); recorded.append(request); let handle = _handler; let extra = _extraHeaders?(request) ?? ""; lock.unlock()
        let (status, body) = handle?(request) ?? (404, "{\"error\":{\"message\":\"not here\"}}")
        let response = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\n\(extra)Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        let bytes = Array(response.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            offset += n
        }
    }
}

/// The fake provider's answers: a key is good when it starts with
/// `sk-good-` or `sk-canary-` (the canary's own check must succeed);
/// `sk-echo-` is refused with an error body that repeats the key;
/// `sk-nocredit-` is out of credit; anything else is refused.
enum FakeProviderAnswers {
    static let chatOK = "{\"id\":\"fp\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"OK\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":1,\"total_tokens\":2}}"
    static let responsesOK = "{\"id\":\"resp_fp\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"msg_fp\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"OK\",\"annotations\":[]}]}],\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"

    static func key(_ request: FakeProviderRequest) -> String? {
        guard let auth = request.headers["authorization"], auth.hasPrefix("Bearer ") else { return nil }
        return String(auth.dropFirst("Bearer ".count))
    }

    /// The fake's whole behaviour (paths under `/openrouter/v1`,
    /// `/opencode/v1`, `/openai/v1` as the development probe base maps
    /// them; servers under `/srv-…/v1`).
    static func answer(_ request: FakeProviderRequest) -> (Int, String) {
        let target = request.target
        let key = Self.key(request)
        func keyed() -> (Int, String)? {
            guard let key else { return (401, "{\"error\":{\"message\":\"no key\"}}") }
            if key.hasPrefix("sk-echo-") { return (401, "{\"error\":{\"message\":\"Invalid key: \(key) was not recognised\"}}") }
            if key.hasPrefix("sk-nocredit-") { return (402, "{\"error\":{\"message\":\"Insufficient credit for \(key)\"}}") }
            guard key.hasPrefix("sk-good-") || key.hasPrefix("sk-canary-") else { return (401, "{\"error\":{\"message\":\"bad key\"}}") }
            return nil
        }
        // A model the fake does not serve.
        if request.body.contains("no-such") { return (404, "{\"error\":{\"message\":\"model not found\"}}") }
        if target.hasSuffix("/models") {
            if target.contains("/srv-keyed") || target.contains("/srv-echo") { if let refusal = keyed() { return refusal } }
            if target.contains("/srv-echo") { return (200, "{\"data\":[{\"id\":\"\(key ?? "")\"},{\"id\":\"fake-model\"}]}") }
            return (200, "{\"data\":[{\"id\":\"fake-model\"},{\"id\":\"fake-model-2\"}]}")
        }
        if target.hasSuffix("/responses") {
            if target.contains("/srv-open/") || target.contains("/srv-chatonly/") { return (404, "{\"error\":{\"message\":\"no responses here\"}}") }
            if let refusal = keyed() { return refusal }
            return (200, responsesOK)
        }
        if target.hasSuffix("/chat/completions") {
            if target.contains("/srv-open/") { return (200, chatOK) }
            if let refusal = keyed() { return refusal }
            return (200, chatOK)
        }
        return (404, "{\"error\":{\"message\":\"unknown path\"}}")
    }
}

extension PhoneManagerLab {
    static let keyGroups = ["manager-keys", "manager-servers", "manager-keyreplay", "manager-canary"]

    /// The fake provider, once per process (its address is the development
    /// probe base, which the probes read once).
    static var fakeProvider: FakeProviderServer?

    /// Starts the fake provider and points the development probe base at it.
    /// Must run before anything reads that base in this process.
    static func startFakeProvider() {
        guard fakeProvider == nil, let server = try? FakeProviderServer() else { return }
        server.handler = { FakeProviderAnswers.answer($0) }
        setenv("BRIGLIA_DEV_PROBE_BASE", server.base, 1)
        fakeProvider = server
    }

    var fake: FakeProviderServer? { Self.fakeProvider }

    /// The fake host listing (no request leaves for OpenRouter).
    static func kpHosts(_ env: inout MenuEnvironment) {
        env.openRouterHosts = { _, _ in
            .success([OpenRouterProviderPin.Endpoint(providerName: "Cloudflare", tag: "cloudflare", promptUSDPerM: 0.1, completionUSDPerM: 0.2,
                                                     cacheReadUSDPerM: nil, contextLength: 131072, uptimeLast30m: 99.9, status: 0)])
        }
    }

    /// A synthetic key with a recognisable shape and a random tail.
    func kpKey(_ kind: String) -> String { "sk-\(kind)-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    // MARK: Requests

    func kpSend(_ phone: TransportPhone, _ message: ControlMessage?) async {
        guard let message else { return }
        _ = try? await phone.simulator.request(message)
    }

    func kpKeyAdd(_ id: String, _ provider: String, _ key: String, model: String? = nil) -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id)), .init("provider", .string(provider)), .init("key", .string(key))]
        if let model { members.append(.init("model", .string(model))) }
        return try? ControlMessage(.keyAdd, members)
    }

    func kpKeyReplace(_ id: String, _ provider: String, _ key: String, revision: String, model: String? = nil) -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id)), .init("provider", .string(provider)), .init("key", .string(key))]
        if let model { members.append(.init("model", .string(model))) }
        members.append(.init("expect", .object([.init("revision", .string(revision))])))
        return try? ControlMessage(.keyReplace, members)
    }

    func kpServerSave(_ id: String, name: String, address: String, key: String? = nil, model: String = "fake-model", wire: String = "chat",
                      server: String? = nil, expectAddress: String? = nil, expectRevision: String? = nil) -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id))]
        if let server { members.append(.init("server", .string(server))) }
        if let expectAddress, let expectRevision {
            members.append(.init("expect", .object([.init("address", .string(expectAddress)), .init("revision", .string(expectRevision))])))
        }
        members += [.init("name", .string(name)), .init("address", .string(address))]
        if let key { members.append(.init("key", .string(key))) }
        members += [.init("model", .string(model)), .init("protocol", .string(wire))]
        return try? ControlMessage(.serverSave, members)
    }

    func kpServerCheck(_ id: String, address: String, key: String? = nil) -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id)), .init("address", .string(address))]
        if let key { members.append(.init("key", .string(key))) }
        return try? ControlMessage(.serverCheck, members)
    }

    // MARK: Answers

    struct KPResult: Equatable {
        var ok: Bool
        var code: String
        var status: String?
        var state: String?
    }

    /// The `provider_result`s a phone was shown for `id`.
    func kpResults(_ phone: TransportPhone, _ id: String) -> [KPResult] {
        phone.reports.shown.compactMap { entry in
            guard let message = try? ControlMessage(content: entry.text), message.type == .providerResult, message.text("id") == id else { return nil }
            return KPResult(ok: message.flag("ok") ?? false, code: message.text("code") ?? "", status: message.text("status"),
                            state: message.value("state")?.encoded())
        }
    }

    func kpAwait(_ phone: TransportPhone, _ id: String, _ seconds: Double = 25) async -> KPResult? {
        var found: KPResult?
        _ = await transportEventually(seconds) {
            found = self.kpResults(phone, id).first
            return found != nil
        }
        return found
    }

    /// The link's answers about one request (`in_progress`, `result`,
    /// `uncertain`, …), in order.
    func kpOutcomes(_ phone: TransportPhone, _ id: String) -> [String] {
        phone.reports.reports.compactMap {
            if case .outcome(let item, let state, _, _, _) = $0, item == id { return state }
            return nil
        }
    }

    /// The fake provider's requests that carried `key` in their
    /// authentication header, and those that carried it anywhere else.
    func kpSeen(_ key: String) -> (header: Int, elsewhere: Int) {
        let all = fake?.requests ?? []
        let header = all.filter { FakeProviderAnswers.key($0) == key }.count
        let elsewhere = all.filter { request in
            request.body.contains(key) || request.target.contains(key)
                || request.headers.contains { $0.key != "authorization" && $0.value.contains(key) }
        }.count
        return (header, elsewhere)
    }

    /// Every file under the scratch home (the config and data roots
    /// included) and the private TMPDIR that holds `needle`, as paths
    /// relative to their root; the secret store and the settings writer's
    /// staging file (and their atomic-write temporaries) are listed
    /// separately.
    func kpFilesHolding(_ needle: String) -> (allowed: [String], other: [String]) {
        let fm = FileManager.default
        var allowed: [String] = [], other: [String] = []
        let secrets = StoragePaths.configRoot.appendingPathComponent("secrets.json").standardizedFileURL.path
        let pending = SettingsPendingStore.url.standardizedFileURL.path
        // The whole scratch home (the config and data roots, and the rest
        // of it: caches included) and the private TMPDIR.
        // (The environment's TMPDIR, which the selftest points into its
        // scratch folder: `FileManager.temporaryDirectory` can answer the
        // user's whole temporary folder instead.)
        var roots = [StoragePaths.configRoot, StoragePaths.dataRoot]
        for name in ["HOME", "TMPDIR"] {
            if let path = ProcessInfo.processInfo.environment[name], path.contains(PhoneChannelSelftest.rootPrefix) {
                roots.insert(URL(fileURLWithPath: path), at: 0)
            }
        }
        // (S9a round 1, Codex note) The URL cache of this process: on macOS
        // `URLSession.shared` keeps it under the user's real Caches folder,
        // named after the process (a private `briglia-s9a-*` name here, never
        // the live assistant's), outside the scratch home.
        roots.append(contentsOf: Self.kpProcessCacheRoots())
        // (Files that cannot be listed or read are skipped: the scan proves
        // absence only in the files it could read.)
        var seen = Set<String>()
        let bytes = Data(needle.utf8)
        for root in roots {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []) else { continue }
            for case let url as URL in walker {
                let path = url.standardizedFileURL.path
                guard seen.insert(path).inserted, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let data = try? Data(contentsOf: url), data.range(of: bytes) != nil else { continue }
                // The writer's own atomic-write temporary files sit beside
                // the file they replace.
                let name = url.lastPathComponent
                if path == secrets || path == pending
                    || (url.deletingLastPathComponent().standardizedFileURL.path == StoragePaths.configRoot.standardizedFileURL.path
                        && (name.hasPrefix(".secrets.json") || name.hasPrefix(".settings-pending.json"))) {
                    allowed.append(name)
                } else {
                    other.append(path.replacingOccurrences(of: root.standardizedFileURL.path, with: "~"))
                }
            }
        }
        return (allowed.sorted(), other.sorted())
    }

    /// This process's own URL-cache folders (only for a private process
    /// name: never the live assistant's `briglia`).
    static func kpProcessCacheRoots() -> [URL] {
        let name = ProcessInfo.processInfo.processName
        guard name.hasPrefix("briglia-") else { return [] }
        var out: [URL] = []
        for base in FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask) {
            let url = base.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { out.append(url) }
        }
        return out
    }

    /// Whether the settings writer's staging file holds `needle`.
    func kpPendingHolds(_ needle: String) -> Bool {
        (try? Data(contentsOf: SettingsPendingStore.url)).map { $0.range(of: Data(needle.utf8)) != nil } ?? false
    }

    /// The state of one keyed provider, as a `state_get` answers it.
    func kpProviderState(_ phone: TransportPhone, _ id: String, _ provider: String) async -> [String: LinkJSON] {
        await sgStateGet(phone, id, ["providers"])
        guard let state = await sgAwaitState(phone, id),
              let list = state.value("sections")?.members?.first(where: { $0.name == "providers" })?.value.members?.first(where: { $0.name == "list" })?.value.arrayValue,
              let entry = list.first(where: { $0.members?.first(where: { $0.name == "id" })?.value.stringValue == provider })?.members else { return [:] }
        var out: [String: LinkJSON] = [:]
        for member in entry { out[member.name] = member.value }
        return out
    }

    func kpServerState(_ phone: TransportPhone, _ id: String, server: String) async -> [String: LinkJSON] {
        await sgStateGet(phone, id, ["servers"])
        guard let state = await sgAwaitState(phone, id),
              let list = state.value("sections")?.members?.first(where: { $0.name == "servers" })?.value.members?.first(where: { $0.name == "list" })?.value.arrayValue,
              let entry = list.first(where: { $0.members?.first(where: { $0.name == "id" })?.value.stringValue == server })?.members else { return [:] }
        var out: [String: LinkJSON] = [:]
        for member in entry { out[member.name] = member.value }
        return out
    }

    /// A busy turn on the local test model (never on a provider the test
    /// saved): refused unless that model is the one in use.
    func kpBusyTurn(_ manager: ConversationManager, _ label: String, seconds: Int = 3) async -> Bool {
        guard rsLocalModel() else { log.check("\(label) the turn runs on the loopback test model", false, "\(ProviderProfiles.activeProfile()?.rawValue ?? "none")"); return false }
        h.server.script([
            MidturnHarness.chatTools([(id: label.lowercased(), name: "bash", args: ["command": "sleep \(seconds)", "wait_seconds": 60])]),
            MidturnHarness.chatText("\(label) the turn's answer"),
        ])
        manager._testStartTurn(for: terminal("\(label) a task in the terminal"))
        return await h.waitForRunningJob() != nil
    }
}
