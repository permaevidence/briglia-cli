import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// Host picker groups of `__phone-channel-selftest` (plan
// `PHONE_OR_HOST_PICKER_PLAN.md` v4, §4.1 and §8.8): the phone's priced
// OpenRouter host listing (`state_get {sections:["hosts"], provider:
// "openrouter"}`) and a named host from the phone (`route_set host:<slug>`),
// over the real `ConversationManager`, a simulated phone on a loopback relay.
//
// `manager-hosts`: CH1 (the ordinary section is byte-identical to the
//   release head's), CH2 (rows, integers, conversion, the cap), CH3 (failed,
//   timeout, not OpenRouter, the size budget), CH4 (a store change or a
//   revocation during a held lookup), CH5 (read-only), CH14 (no error text
//   crosses), CH15 (a held lookup blocks nothing), CH16 (never a cached
//   answer).
// `manager-hosts2`: CH6–CH13, CH17, CH18 and CH4b, CH8b–CH8d (a named
//   host applied, staged, stale, refused, recovered, full).
//
// Every listing comes from `OpenRouterProviderPin.fetchOverride` or, for
// CH16, a loopback HTTP server through `BRIGLIA_OPENROUTER_API_BASE`: no
// check reaches OpenRouter, no key is real and no model is asked anything
// (busy is reported by the route barrier's test seam). `HOSTS_ONLY`
// (labels, comma separated) runs only the named sections (old-code
// evidence).

/// The listing lookups a section saw, and how the next one behaves.
final class HSFetches: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(model: String, key: String)] = []
    private var answer: (String) throws -> Data = { _ in Data() }
    private var gate: LifeGate?
    private var sleepSeconds: Double = 0

    var count: Int { lock.lock(); defer { lock.unlock() }; return calls.count }
    var keys: [String] { lock.lock(); defer { lock.unlock() }; return calls.map(\.key) }

    /// Answers every later lookup with `body` (or throws `error`); the next
    /// lookup waits on `hold` first, or sleeps `sleep` seconds (cancellably).
    func set(_ body: Data? = nil, error: Error? = nil, hold: LifeGate? = nil, sleep: Double = 0) {
        lock.lock()
        answer = { _ in if let error { throw error }; return body ?? Data() }
        gate = hold
        sleepSeconds = sleep
        lock.unlock()
    }

    func fetch(_ model: String, _ key: String) async throws -> Data {
        lock.lock()
        calls.append((model, key))
        let held = gate, pause = sleepSeconds, reply = answer
        gate = nil
        lock.unlock()
        if let held { await held.wait() }
        if pause > 0 { try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
        return try reply(model)
    }
}

extension PhoneManagerLab {
    static let hsModel = "deepseek/deepseek-v4.1-flash-1017"
    static let hsKey = "sk-or-v1-s8fixture00000000000000000000000000"

    func hsWant(_ label: String) -> Bool {
        guard let only = ProcessInfo.processInfo.environment["HOSTS_ONLY"], !only.isEmpty else { return true }
        return only.split(separator: ",").map(String.init).contains(label)
    }

    // MARK: Fixtures

    /// One `/endpoints` entry; prices per token as OpenRouter sends them.
    func hsEndpoint(_ tag: String, _ name: String, prompt: Any? = "0.0000001", completion: Any? = "0.0000003", cache: Any? = nil,
                    uptime: Any? = 99.5, context: Any? = 131_072, status: Any? = 0, tier: String? = nil,
                    latency: Any? = nil, throughput: Any? = nil) -> [String: Any] {
        var pricing: [String: Any] = [:]
        if let prompt { pricing["prompt"] = prompt }
        if let completion { pricing["completion"] = completion }
        if let cache { pricing["input_cache_read"] = cache }
        var out: [String: Any] = ["tag": tag, "provider_name": name, "pricing": pricing]
        if let uptime { out["uptime_last_30m"] = uptime }
        if let context { out["context_length"] = context }
        if let status { out["status"] = status }
        if let tier { out["service_tier"] = tier }
        if let latency { out["latency_last_30m"] = latency }
        if let throughput { out["throughput_last_30m"] = throughput }
        return out
    }

    func hsListing(_ endpoints: [[String: Any]]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["data": ["endpoints": endpoints]])) ?? Data()
    }

    /// Together (the preset host, with speed figures), DeepInfra, a degraded
    /// Novita variant, and a company named with a reserved word.
    func hsStandard() -> Data {
        hsListing([
            hsEndpoint("together", "Together", prompt: "0.00000013", completion: "0.00000044", cache: "0.00000003", uptime: 99.7,
                       latency: ["p50": 412.4, "p75": 600.0, "p90": 800.0, "p99": 1200.0], throughput: ["p50": 85.4, "p75": 70.0, "p90": 60.0, "p99": 40.0]),
            hsEndpoint("deepinfra", "DeepInfra", prompt: "0.0000001", completion: "0.0000003", uptime: 100, context: 163_840),
            hsEndpoint("novita/fp8", "Novita", uptime: 97.25, status: -1),
            hsEndpoint("auto", "Auto Corp"),
        ])
    }

    /// A manager with OpenRouter in use on `model`, a phone paired, and the
    /// listing seam answering `body`.
    func hsSetup(_ label: String, _ fetches: HSFetches, model: String = PhoneManagerLab.hsModel) async -> (ConversationManager, TransportPhone)? {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("\(label) a phone paired", false); return nil }
        await sgSaveOpenRouter(model: model, activate: true)
        await manager.phoneRoutes.prepareForTesting()
        OpenRouterProviderPin.fetchOverride = { model, key in try await fetches.fetch(model, key) }
        guard ProviderProfiles.activeProfile() == .openrouter, OpenRouterPinMap.effectiveORModel(KeychainHelper.loadSnapshot()) == model else {
            log.check("\(label) OpenRouter in use on \(model)", false); return nil
        }
        return (manager, phone)
    }

    func hsCleanup() {
        OpenRouterProviderPin.fetchOverride = nil
        PhoneStateSnapshot.listingDeadlineSeconds = 30
        PhoneStateSnapshot.maximumBytesForTesting = nil
        PhoneRoutes.environmentForTesting = nil
        PhoneRoutes.beforeStepForTesting = nil
        BarrierControl.remove()
        SettingsClient.inProcessOwner = nil
        SettingsClient.inProcessWriter = nil
        unsetenv("BRIGLIA_OPENROUTER_API_BASE")
    }

    /// A `state_get` with the given sections and members.
    func hsAsk(_ phone: TransportPhone, _ id: String, sections: [String] = ["hosts"], _ extra: [LinkJSON.Member] = [.init("provider", .string("openrouter"))]) async {
        guard let message = try? ControlMessage(.stateGet, [
            .init("id", .string(id)), .init("sections", .array(sections.map { .string($0) })),
        ] + extra) else { return }
        _ = try? await phone.simulator.request(message)
    }

    func hsSection(_ state: ControlMessage?, _ name: String = "hosts") -> LinkJSON? {
        state?.value("sections")?.members?.first { $0.name == name }?.value
    }

    func hsRows(_ section: LinkJSON?) -> [LinkJSON] { section?.member("rows")?.arrayValue ?? [] }
    func hsSlugs(_ section: LinkJSON?) -> [String] { hsRows(section).compactMap { $0.member("slug")?.stringValue } }
    func hsRow(_ section: LinkJSON?, _ slug: String) -> LinkJSON? { hsRows(section).first { $0.member("slug")?.stringValue == slug } }
    func hsInt(_ row: LinkJSON?, _ name: String) -> Int64? { row?.member(name)?.integerValue }

    /// A `route_set host` chosen against the stored route.
    func hsPick(_ phone: TransportPhone, _ id: String, _ host: String) async -> SGResult? {
        await sgRoute(phone, id, [.init("host", .string(host))])
        return await sgAwaitResult(phone, id)
    }

    func hsStored(_ model: String = PhoneManagerLab.hsModel) -> OpenRouterPinMap.Entry? {
        OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map?.models[model]
    }

    /// The release head's `hosts` section (v0.2.73 candidate,
    /// `PhoneStateSnapshot.hosts()`), kept verbatim as the reference the
    /// ordinary form must equal byte for byte.
    func hsReleaseHeadHosts(_ store: [String: String]) -> LinkJSON {
        let route = PhoneRoute.current(store)
        guard route.provider == "openrouter", let model = route.model else { return .object([.init("applies", .bool(false))]) }
        let status = OpenRouterPresets.hostStatus(model: model, store: MenuSnapshot.orStore(from: store))
        let preset = OpenRouterPresets.preset(forModel: model)
        var choices = ["automatic"]
        if preset?.autoHost != nil { choices.insert("default", at: 0) }
        var members: [LinkJSON.Member] = [
            .init("applies", .bool(true)), .init("model", .string(model)), .init("state", .string(status.state.rawValue)),
            .init("hosts", PhoneStateSnapshot.strings(status.hosts.map(OpenRouterPresets.hostName))), .init("choices", PhoneStateSnapshot.strings(choices)),
        ]
        if let name = preset?.autoHostName { members.append(.init("preset_host", .string(name))) }
        if let basis = route.basis { members.append(.init("basis", .string(basis))) }
        return .object(members)
    }

    /// Writes the per-model host map directly (a store shape for CH1).
    func hsWriteMap(_ edit: (inout OpenRouterPinMap.Map) -> Void) {
        var store = KeychainHelper.loadSnapshot()
        var map = OpenRouterPinMap.state(store).map ?? .fresh(iid: OpenRouterPinMap.newIID())
        edit(&map)
        guard (try? OpenRouterPinMap.store(map, into: &store)) != nil, let value = store[OpenRouterPinMap.storageKey] else { return }
        try? KeychainHelper.save(key: OpenRouterPinMap.storageKey, value: value)
    }

    func hsEntry(_ hosts: [String], _ by: OpenRouterPinMap.Provenance, was: [String]? = nil) -> OpenRouterPinMap.Entry {
        OpenRouterPinMap.Entry(hosts: hosts, by: by, was: was, at: OpenRouterPinMap.timestamp(Date()))
    }

    // MARK: manager-hosts

    func s12Hosts() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        PhoneRoutes.environmentForTesting = { env in env.probe = { _ in ["ok": true] } }
        defer { hsCleanup() }
        if hsWant("CH1") { await hsOrdinary(saved); await sgRestore(saved) }
        if hsWant("CH2") { await hsRowsOK(saved); await sgRestore(saved) }
        if hsWant("CH2b") { hsConversion() }
        if hsWant("CH2c") { await hsCap(saved); await sgRestore(saved) }
        if hsWant("CH3") { await hsFailures(saved); await sgRestore(saved) }
        if hsWant("CH4") { await hsDuringFetch(saved); await sgRestore(saved) }
        if hsWant("CH5") { await hsReadOnly(saved); await sgRestore(saved) }
        if hsWant("CH14") { await hsNoText(saved); await sgRestore(saved) }
        if hsWant("CH15") { await hsNotBlocking(saved); await sgRestore(saved) }
        if hsWant("CH16") { await hsUncached(saved); await sgRestore(saved) }
    }

    /// CH1: the ordinary `hosts` section, and every near miss of the
    /// listing form, equal the release head's bytes for ten store shapes;
    /// none of them looks anything up.
    private func hsOrdinary(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH1", fetches) else { return }

        let (manager, phone) = made
        _ = manager
        let model = Self.hsModel
        let shapes: [(String, @MainActor () -> Void)] = [
            ("not OpenRouter", { _ = try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.opencode.rawValue]) }),
            ("preset, map absent", { _ = try? KeychainHelper.delete(key: OpenRouterPinMap.storageKey) }),
            ("preset host pinned", { self.hsWriteMap { $0.models[model] = self.hsEntry(["together"], .preset) } }),
            ("user host", { self.hsWriteMap { $0.models[model] = self.hsEntry(["deepinfra"], .user) } }),
            ("user automatic", { self.hsWriteMap { $0.models[model] = self.hsEntry([], .user) } }),
            ("released", { self.hsWriteMap { $0.models[model] = self.hsEntry([], .released, was: ["novita"]) } }),
            ("corrupt map", { _ = try? KeychainHelper.save(key: OpenRouterPinMap.storageKey, value: "{not json") }),
            ("non-preset model", { _ = try? KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: "x-ai/grok-5-fast"]) }),
            ("pending legacy", { _ = try? KeychainHelper.saveBatch([OpenRouterPinMap.legacyKey: "DeepInfra,Novita"]) }),
            ("upgrade pending", { self.hsWriteMap { $0.models[model] = nil; $0.upgrade = .init(model: model, state: "pending") } }),
        ]
        var bad: [String] = []
        let ordinary = ["status", "settings", "providers", "servers", "models", "hosts", "assistants", "phones"]
        for (index, shape) in shapes.enumerated() {
            await sgSaveOpenRouter(model: model, activate: true)
            try? KeychainHelper.delete(key: OpenRouterPinMap.storageKey)
            try? KeychainHelper.delete(key: OpenRouterPinMap.legacyKey)
            shape.1()
            let reference = hsReleaseHeadHosts(KeychainHelper.loadSnapshot()).encoded()
            let id = "ch1-\(index)"
            await hsAsk(phone, id, sections: ordinary, [])
            let got = hsSection(await sgAwaitState(phone, id))?.encoded()
            if got != reference { bad.append("\(shape.0): \(got ?? "none") ≠ \(reference)") }
        }
        // The near misses, on the "user host" shape.
        await sgSaveOpenRouter(model: model, activate: true)
        hsWriteMap { $0.models[model] = self.hsEntry(["deepinfra"], .user) }
        let reference = hsReleaseHeadHosts(KeychainHelper.loadSnapshot()).encoded()
        let misses: [(String, [String], [LinkJSON.Member])] = [
            ("hosts only, no provider", ["hosts"], []),
            ("hosts only, another provider", ["hosts"], [.init("provider", .string("opencode"))]),
            ("eight sections with provider openrouter", ordinary, [.init("provider", .string("openrouter"))]),
            ("hosts twice", ["hosts", "hosts"], [.init("provider", .string("openrouter"))]),
            ("the exact form plus server", ["hosts"], [.init("provider", .string("openrouter")), .init("server", .string("srv-1"))]),
        ]
        for (index, miss) in misses.enumerated() {
            let id = "ch1m-\(index)"
            await hsAsk(phone, id, sections: miss.1, miss.2)
            let state = await sgAwaitState(phone, id)
            let got = hsSection(state)?.encoded()
            // (A request the schema refuses gets no `state` at all: also
            // not a listing.)
            if state != nil, got != reference { bad.append("\(miss.0): \(got ?? "none") ≠ \(reference)") }
        }
        log.check("CH1 the ordinary `hosts` section is byte-identical to the release head's for ten store shapes (not OpenRouter, map absent, preset pinned, user host, user automatic, released, corrupt, non-preset model, pending legacy, upgrade pending), and so is every near miss of the listing form (no provider, another provider, eight sections with openrouter, hosts twice, plus server); none of them looked anything up",
                  bad.isEmpty && fetches.count == 0, "differences \(bad) lookups \(fetches.count)")
    }

    /// CH2: the listing form with a good listing.
    private func hsRowsOK(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH2", fetches) else { return }

        let (_, phone) = made
        await hsAsk(phone, "ch2")
        let section = hsSection(await sgAwaitState(phone, "ch2"))
        let together = hsRow(section, "together"), deepinfra = hsRow(section, "deepinfra"), novita = hsRow(section, "novita")
        let choices = section?.member("choices")?.arrayValue?.compactMap(\.stringValue) ?? []
        let figures = hsInt(together, "in_micro") == 130_000 && hsInt(together, "out_micro") == 440_000 && hsInt(together, "cache_micro") == 30_000
            && hsInt(together, "uptime_bp") == 9_970 && hsInt(together, "context") == 131_072 && hsInt(together, "speed_tps") == 85
            && hsInt(together, "latency_ms") == 412 && together?.member("preset") == .bool(true) && together?.member("degraded") == nil
            && hsInt(deepinfra, "in_micro") == 100_000 && hsInt(deepinfra, "uptime_bp") == 10_000 && hsInt(deepinfra, "context") == 163_840
            && deepinfra?.member("speed_tps") == nil && deepinfra?.member("cache_micro") == nil && deepinfra?.member("preset") == nil
            && novita?.member("degraded") == .bool(true) && hsInt(novita, "uptime_bp") == 9_725
        log.check("CH2 the listing form answers `listing: ok` with one row per company in OpenRouter's order (together, deepinfra, novita; the reserved-word company is not offered), integer figures (micro-USD per million tokens, basis points, context, speed and latency medians when OpenRouter gives them, nothing when not), the preset and degraded flags, `rows_total`, an empty `pinned`, `pin` among the choices and `lanes_bypassed` false; one lookup with this assistant's key",
                  section?.member("listing")?.stringValue == "ok" && hsSlugs(section) == ["together", "deepinfra", "novita"] && figures
                    && section?.member("rows_total")?.integerValue == 3 && section?.member("pinned") == .array([])
                    && choices == ["default", "automatic", "pin"] && section?.member("lanes_bypassed") == .bool(false)
                    && section?.member("applies") == .bool(true) && section?.member("model")?.stringValue == Self.hsModel
                    && fetches.count == 1 && fetches.keys == [Self.hsKey],
                  "section \(section?.encoded() ?? "none") lookups \(fetches.count)")
        // `pinned` and the lanes.
        hsWriteMap { $0.models[Self.hsModel] = self.hsEntry(["deepinfra"], .user) }
        try? KeychainHelper.saveBatch([SubagentModelLanes.storageKey(.cheapText, provider: .openRouter): "google/gemini-3-flash-preview"])
        await hsAsk(phone, "ch2b")
        let second = hsSection(await sgAwaitState(phone, "ch2b"))
        log.check("CH2 with a user host and an OpenRouter cheap lane saved: `pinned` names the effective pin by slug (`deepinfra`), `state` is `user_host` and `lanes_bypassed` is true",
                  second?.member("pinned") == .array([.string("deepinfra")]) && second?.member("state")?.stringValue == "user_host"
                    && second?.member("lanes_bypassed") == .bool(true),
                  "section \(second?.encoded() ?? "none")")
    }

    /// CH2b: the checked conversion (plan §8.3), pure.
    private func hsConversion() {
        typealias R = OpenRouterHostRows
        let price: ClosedRange<Double> = 0...1_000_000
        let cases: [(String, Int64?, Int64?)] = [
            ("price 0", R.checked(0, price, scale: 1e6), 0),
            ("price $0.000075/M", R.checked(0.000075, price, scale: 1e6), 75),
            ("price $150/M", R.checked(150, price, scale: 1e6), 150_000_000),
            ("price at the domain's top", R.checked(1_000_000, price, scale: 1e6), 1_000_000_000_000),
            ("price one step past the top", R.checked(1_000_000.0.nextUp, price, scale: 1e6), nil),
            ("price 1e308", R.checked(1e308, price, scale: 1e6), nil),
            ("price 1e-320", R.checked(1e-320, price, scale: 1e6), 0),
            ("price NaN", R.checked(.nan, price, scale: 1e6), nil),
            ("price ∞", R.checked(.infinity, price, scale: 1e6), nil),
            ("price negative", R.checked(-0.01, price, scale: 1e6), nil),
            ("overflowing Int64", R.checked(1e15, 0...1e15, scale: 1e6), nil),
            ("uptime 100", R.checked(100, 0...100, scale: 100), 10_000),
            ("uptime 99.7", R.checked(99.7, 0...100, scale: 100), 9_970),
            ("uptime past 100", R.checked(100.0.nextUp, 0...100, scale: 100), nil),
            ("uptime negative", R.checked(-0.1, 0...100, scale: 100), nil),
            ("context 0", R.checked(0, 1...1e9), nil),
            ("context 1", R.checked(1, 1...1e9), 1),
            ("context 10^9", R.checked(1e9, 1...1e9), 1_000_000_000),
            ("speed 10^6", R.checked(1e6, 0...1e6), 1_000_000),
            ("latency past 10^7", R.checked(1e7.nextUp, 0...1e7), nil),
        ]
        let wrong = cases.filter { $0.1 != $0.2 }.map { "\($0.0): \(String(describing: $0.1)) (want \(String(describing: $0.2)))" }
        // Through the parser: hostile fixture strings never make a row
        // invalid, they only leave their member out.
        let endpoints = (try? OpenRouterProviderPin.parseEndpoints(hsListing([
            hsEndpoint("acme", "Acme", prompt: "1e308", completion: "NaN", cache: "-1", uptime: 101, context: 0, status: 0,
                       latency: ["p50": "fast"], throughput: true),
            hsEndpoint("zeta", "Zeta", prompt: "0.000000000075", completion: 0, uptime: 0, latency: 12, throughput: ["p50": 1e300]),
        ]))) ?? []
        let rows = OpenRouterHostRows.rows(endpoints, pinned: [], presetSlug: nil).rows
        let acme = rows.first { $0.slug == "acme" }, zeta = rows.first { $0.slug == "zeta" }
        let encodedOK = rows.allSatisfy { (try? LinkJSON.parse(OpenRouterHostRows.json($0).encoded(), maximumBytes: 10_000)) != nil }
        log.check("CH2b every figure goes through one checked conversion: valid values encode their rounded integer (0, 75, 150 000 000, 10^12 at the top, 10 000 for 100% uptime, a tiny positive price rounds to 0), and a value out of its domain, not finite or not representable is left out (never zero, never a trap); hostile listing strings only drop their own member",
                  wrong.isEmpty && encodedOK && acme != nil && acme?.inMicro == nil && acme?.outMicro == nil && acme?.cacheMicro == nil
                    && acme?.uptimeBP == nil && acme?.context == nil && acme?.latencyMs == nil && acme?.speedTPS == nil
                    && zeta?.inMicro == 75 && zeta?.outMicro == 0 && zeta?.uptimeBP == 0 && zeta?.latencyMs == 12 && zeta?.speedTPS == nil,
                  "wrong \(wrong) acme \(String(describing: acme)) zeta \(String(describing: zeta))")
    }

    /// CH2c: past 40 companies, the pinned and the preset rows are kept.
    private func hsCap(_ saved: [String: String]) async {
        let fetches = HSFetches()
        var endpoints = (0..<43).map { hsEndpoint(String(format: "host%02d", $0), String(format: "Host %02d", $0)) }
        endpoints.append(hsEndpoint("pinnedco", "Pinned Co"))
        endpoints.append(hsEndpoint("together", "Together"))
        fetches.set(hsListing(endpoints))
        guard let made = await hsSetup("CH2c", fetches) else { return }

        let (_, phone) = made
        hsWriteMap { $0.models[Self.hsModel] = self.hsEntry(["pinnedco"], .user) }
        await hsAsk(phone, "ch2c")
        let section = hsSection(await sgAwaitState(phone, "ch2c"))
        let slugs = hsSlugs(section)
        log.check("CH2c with 45 companies the listing has 40 rows and `rows_total` 45; the row the effective pin matches (44th) and the preset row (45th) are kept, the rows stay in OpenRouter's order",
                  slugs.count == 40 && section?.member("rows_total")?.integerValue == 45 && slugs.suffix(2) == ["pinnedco", "together"]
                    && slugs.first == "host00" && !slugs.contains("host42"),
                  "rows \(slugs.count) total \(String(describing: section?.member("rows_total"))) last \(slugs.suffix(3))")
    }

    /// CH3: a failed lookup, the deadline, not OpenRouter, the size budget.
    private func hsFailures(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(error: OpenRouterProviderPin.FetchError(description: "OpenRouter refused the API key (HTTP 401)", kind: .keyRefused))
        guard let made = await hsSetup("CH3", fetches) else { return }

        let (_, phone) = made
        await hsAsk(phone, "ch3a")
        let failed = hsSection(await sgAwaitState(phone, "ch3a"))
        log.check("CH3 a refused lookup answers `listing: failed` with the closed reason `key_refused`, no rows, and the ordinary members",
                  failed?.member("listing")?.stringValue == "failed" && failed?.member("reason")?.stringValue == "key_refused"
                    && hsRows(failed).isEmpty && failed?.member("applies") == .bool(true) && failed?.member("basis") != nil,
                  "section \(failed?.encoded() ?? "none")")
        PhoneStateSnapshot.listingDeadlineSeconds = 0.6
        fetches.set(hsStandard(), sleep: 4)
        let start = Date()
        await hsAsk(phone, "ch3b")
        let late = hsSection(await sgAwaitState(phone, "ch3b", 8))
        let took = Date().timeIntervalSince(start)
        log.check("CH3 a lookup that outlasts the deadline (shortened to 0.6 s here) is answered `listing: timeout` within the deadline's reach, not at the lookup's end (4 s), with no rows",
                  late?.member("listing")?.stringValue == "timeout" && hsRows(late).isEmpty && took < 3.0,
                  "section \(late?.encoded() ?? "none") took \(String(format: "%.2f", took)) s")
        PhoneStateSnapshot.listingDeadlineSeconds = 30
        let before = fetches.count
        try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.opencode.rawValue])
        await hsAsk(phone, "ch3c")
        let other = hsSection(await sgAwaitState(phone, "ch3c"))
        log.check("CH3 with another provider in use the listing form answers `applies: false` alone and looks nothing up",
                  other?.encoded() == #"{"applies":false}"# && fetches.count == before, "section \(other?.encoded() ?? "none") lookups \(before)→\(fetches.count)")
        try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.openrouter.rawValue])
        fetches.set(hsStandard())
        PhoneStateSnapshot.maximumBytesForTesting = 200
        await hsAsk(phone, "ch3d")
        let big = hsSection(await sgAwaitState(phone, "ch3d"))
        PhoneStateSnapshot.maximumBytesForTesting = nil
        log.check("CH3 a listing over the size budget (lowered to 200 bytes here) is replaced by `omitted: too_large`, as every section",
                  big?.encoded() == #"{"omitted":"too_large"}"#, "section \(big?.encoded() ?? "none")")
    }

    /// CH4: the store moves, or the request loses its authority, while the
    /// lookup is held.
    private func hsDuringFetch(_ saved: [String: String]) async {
        let fetches = HSFetches()
        let cases: [(String, String, @MainActor () -> Void)] = [
            ("the model changed", "ch4a", { _ = try? KeychainHelper.saveBatch([KeychainHelper.openRouterModelKey: "x-ai/grok-5-fast"]) }),
            ("the provider switched", "ch4b", { _ = try? KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.opencode.rawValue]) }),
            ("the key removed", "ch4c", { _ = try? KeychainHelper.delete(key: KeychainHelper.openRouterApiKeyKey) }),
            // (Codex round 1, Q3) same model, only the host map moved.
            ("only the host map changed (same model)", "ch4e", { self.hsWriteMap { $0.models[PhoneManagerLab.hsModel] = self.hsEntry(["parasail"], .user) } }),
        ]
        for (what, id, change) in cases {
            guard let made = await hsSetup("CH4", fetches) else { return }

            let (_, phone) = made
            let gate = LifeGate()
            fetches.set(hsStandard(), hold: gate)
            await hsAsk(phone, id)
            let held = await transportEventually(10) { gate.hasEntered }
            change()
            gate.release()
            let section = hsSection(await sgAwaitState(phone, id))
            let store = KeychainHelper.loadSnapshot()
            let ok: Bool
            if id == "ch4a" {
                ok = section?.member("listing")?.stringValue == "failed" && section?.member("reason")?.stringValue == "model_changed"
                    && hsRows(section).isEmpty && section?.member("model")?.stringValue == "x-ai/grok-5-fast"
                    && section?.member("basis")?.stringValue == PhoneRoute.current(store).basis
            } else if id == "ch4e" {
                ok = section?.member("listing")?.stringValue == "ok" && section?.member("state")?.stringValue == "user_host"
                    && section?.member("pinned") == .array([.string("parasail")])
                    && section?.member("basis")?.stringValue == PhoneRoute.current(store).basis
            } else {
                ok = section?.encoded() == #"{"applies":false}"#
            }
            log.check("CH4 \(what) while the lookup was held: no row of the old lookup is shown, and every member comes from the store as it is after the lookup (\(id == "ch4a" ? "`failed`/`model_changed`, the new model and basis" : id == "ch4e" ? "the rows, with `state`, `pinned` and `basis` all of the new map" : "`applies: false`"))",
                      held && ok, "held \(held) section \(section?.encoded() ?? "none")")
            await sgRestore(saved)
        }
        guard let made = await hsSetup("CH4", fetches) else { return }

        let (manager, phone) = made
        let gate = LifeGate()
        fetches.set(hsStandard(), hold: gate)
        await hsAsk(phone, "ch4d")
        let held = await transportEventually(10) { gate.hasEntered }
        let built = PhoneStateSnapshot.listingsBuiltForTesting
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        gate.release()
        await transportPause(1.0)
        log.check("CH4d the phone removed while its lookup was held: no listing is built from the lookup and no `state` is answered",
                  held && removed && PhoneStateSnapshot.listingsBuiltForTesting == built
                    && sgNotices(phone).first { $0.type == .state && $0.text("id") == "ch4d" } == nil,
                  "held \(held) removed \(removed) built \(built)→\(PhoneStateSnapshot.listingsBuiltForTesting)")
    }

    /// CH5: the listing form writes nothing, starts no turn, moves nothing.
    private func hsReadOnly(_ saved: [String: String]) async {
        let fetches = HSFetches()
        fetches.set(hsStandard())
        guard let made = await hsSetup("CH5", fetches) else { return }

        let (manager, phone) = made
        hsWriteMap { $0.upgrade = .init(model: Self.hsModel, state: "pending") }
        let footprint = sgFootprint(manager)
        let writes = KeychainHelper._testWriteCount
        let latest = Prefs.store.string(forKey: "last_user_channel_address")
        let requests0 = requests
        await hsAsk(phone, "ch5")
        let section = hsSection(await sgAwaitState(phone, "ch5"))
        await transportPause(0.3)
        log.check("CH5 the listing form is read-only: the secret store (its write count too), the waiting settings, this process's preferences, the conversation and the D10 marker are as before, no turn started, the latest channel did not move and no model was asked anything",
                  section?.member("listing")?.stringValue == "ok" && sgFootprint(manager) == footprint && KeychainHelper._testWriteCount == writes
                    && manager.activeRunId == nil && Prefs.store.string(forKey: "last_user_channel_address") == latest && requests == requests0
                    && OpenRouterPinMap.state(KeychainHelper.loadSnapshot()).map?.upgrade != nil,
                  "writes \(writes)→\(KeychainHelper._testWriteCount) footprint same \(sgFootprint(manager) == footprint)")
    }

    /// CH14: no error text, no key, crosses to the phone.
    private func hsNoText(_ saved: [String: String]) async {
        let fetches = HSFetches()
        let secret = "sk-or-v1-TESTKEY" + String(repeating: "7", count: 40)
        fetches.set(error: OpenRouterProviderPin.FetchError(description: "transport failed for Bearer \(secret)", kind: .network))
        guard let made = await hsSetup("CH14", fetches) else { return }

        let (_, phone) = made
        await hsAsk(phone, "ch14a")
        let first = await sgAwaitState(phone, "ch14a")
        fetches.set(error: OpenRouterProviderPin.FetchError(description: "OpenRouter has no model \"\(Self.hsModel)\" (HTTP 404)", kind: .noModel))
        await hsAsk(phone, "ch14b")
        let second = await sgAwaitState(phone, "ch14b")
        // An error the seam throws without a kind.
        struct Odd: Error, CustomStringConvertible { var description: String }
        fetches.set(error: Odd(description: "weird \(secret)"))
        await hsAsk(phone, "ch14c")
        let third = await sgAwaitState(phone, "ch14c")
        let texts = [first, second, third].map { $0?.encoded() ?? "" }
        let pick = await hsPick(phone, "ch14d", "deepinfra")
        let lines = pick?.lines.joined(separator: " ") ?? ""
        log.check("CH14 a lookup error whose text carries a synthetic key, a 404 that names the model, and an unclassified error: the encoded `state`s carry only the closed reasons (`network`, `no_model`, and `network` for an error with no kind), never the key or the error's text; the named pin's refusal lines carry neither",
                  hsSection(first)?.member("reason")?.stringValue == "network" && hsSection(second)?.member("reason")?.stringValue == "no_model"
                    && hsSection(third)?.member("reason")?.stringValue == "network"
                    && !texts.contains { $0.contains("TESTKEY") || $0.contains("HTTP 404") || $0.contains("weird") || $0.contains("Bearer") }
                    && pick?.code == "listing_failed" && !lines.contains("TESTKEY") && !lines.contains("weird"),
                  "states \(texts) pick \(String(describing: pick))")
    }

    /// CH15: a held lookup delays neither an ordinary `state_get` nor a
    /// `stop`.
    private func hsNotBlocking(_ saved: [String: String]) async {
        let fetches = HSFetches()
        guard let made = await hsSetup("CH15", fetches) else { return }

        let (_, phone) = made
        let gate = LifeGate()
        fetches.set(hsStandard(), hold: gate)
        await hsAsk(phone, "ch15a")
        let held = await transportEventually(10) { gate.hasEntered }
        await sgStateGet(phone, "ch15b", ["status", "hosts"])
        let ordinary = await sgAwaitState(phone, "ch15b", 8)
        await sgStop(phone, "ch15c")
        let stop = await sgAwaitResult(phone, "ch15c", 8)
        let stillHeld = sgNotices(phone).first { $0.type == .state && $0.text("id") == "ch15a" } == nil
        gate.release()
        let listing = await sgAwaitState(phone, "ch15a")
        log.check("CH15 while a listing lookup is held, an ordinary `state_get` and a `stop` are each answered; the listing is answered after its release",
                  held && ordinary != nil && stop != nil && stillHeld && hsSection(listing)?.member("listing")?.stringValue == "ok",
                  "held \(held) ordinary \(ordinary != nil) stop \(String(describing: stop)) listing \(hsSection(listing)?.encoded() ?? "none")")
    }

    /// CH16: never a cached answer, for the listing and for the check
    /// before a named pin (a loopback server whose answer is cacheable).
    private func hsUncached(_ saved: [String: String]) async {
        guard let server = try? FakeProviderServer() else { log.check("CH16 the loopback listing server", false); return }
        defer { server.stop() }
        final class Body: @unchecked Sendable { var data = Data() }
        let body = Body()
        body.data = hsListing([hsEndpoint("together", "Together"), hsEndpoint("deepinfra", "DeepInfra")])
        server.handler = { _ in (200, String(decoding: body.data, as: UTF8.self)) }
        server.extraHeaders = { _ in "Cache-Control: public, max-age=3600\r\n" }
        setenv("BRIGLIA_OPENROUTER_API_BASE", server.base + "/api/v1", 1)
        let fetches = HSFetches()
        guard let made = await hsSetup("CH16", fetches) else { return }

        let (_, phone) = made
        OpenRouterProviderPin.fetchOverride = nil
        await hsAsk(phone, "ch16a")
        let first = hsSlugs(hsSection(await sgAwaitState(phone, "ch16a")))
        body.data = hsListing([hsEndpoint("together", "Together"), hsEndpoint("parasail", "Parasail")])
        await hsAsk(phone, "ch16b")
        let second = hsSlugs(hsSection(await sgAwaitState(phone, "ch16b")))
        let pick = await hsPick(phone, "ch16c", "deepinfra")
        let asked = server.requests.filter { $0.target.contains("/endpoints") }.count
        log.check("CH16 with a cacheable (max-age 3600) loopback listing that changes between lookups, the second listing shows the change and the check before a named pin sees it too (DeepInfra no longer listed: `host_not_served`); each lookup reached the server",
                  first == ["together", "deepinfra"] && second == ["together", "parasail"] && pick?.code == "host_not_served" && asked == 3
                    && hsStored()?.hosts.contains("deepinfra") != true,
                  "first \(first) second \(second) pick \(String(describing: pick)) server lookups \(asked)")
    }
}
