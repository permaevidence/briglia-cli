import BrigliaLink
import Foundation

/// The OpenRouter host picker's rows (host picker plan §1.3, §8.3, §8.4):
/// one row per company that serves a model, built from a fresh
/// `/endpoints` listing. Shared by the phone's listing form
/// (`PhoneStateSnapshot`) and the browser menu's company list, so both
/// offer exactly the same companies with the same figures.
///
/// Only integers and bounded text leave here (the phone's JSON has no
/// fractions): prices in micro-USD per million tokens, uptime in basis
/// points. Every figure goes through one checked conversion; a value that
/// is not finite, out of its domain or not representable is left out,
/// never turned into zero and never a trap.
enum OpenRouterHostRows {
    /// Words a phone's `route_set host` uses for something else, plus
    /// `/orprovider`'s verbs: never read as a company slug (rule R1).
    static let reserved: Set<String> = ["default", "automatic", "off", "auto", "none", "clear", "remembered", "forget"]
    /// Rows at most (plan §1.3).
    static let cap = 40
    /// `pinned` entries at most, and bytes each (plan §8.4).
    static let pinnedCap = 8
    static let textBytes = 64

    /// A slug the phone may name: already in its normalized form (no
    /// normalization by acceptance), one company (no "/"), not reserved.
    static func isOfferable(_ slug: String) -> Bool {
        OpenRouterProviderPin.normalizedSlug(slug) == slug && !slug.contains("/") && !reserved.contains(slug)
    }

    struct Row: Equatable {
        var slug: String
        var name: String
        var inMicro: Int64?
        var outMicro: Int64?
        var cacheMicro: Int64?
        var uptimeBP: Int64?
        var context: Int64?
        var degraded: Bool
        var preset: Bool
        var speedTPS: Int64?
        var latencyMs: Int64?
    }

    /// finite → in domain → scaled and rounded → exactly an `Int64`; nil
    /// otherwise (plan §8.3).
    static func checked(_ value: Double?, _ domain: ClosedRange<Double>, scale: Double = 1) -> Int64? {
        guard let value, value.isFinite, domain.contains(value) else { return nil }
        let scaled = (value * scale).rounded()
        guard scaled.isFinite else { return nil }
        return Int64(exactly: scaled)
    }

    /// `text` cut to `limit` UTF-8 bytes on a character boundary.
    static func bounded(_ text: String, _ limit: Int = textBytes) -> String {
        if text.utf8.count <= limit { return text }
        var out = ""
        for character in text {
            if out.utf8.count + String(character).utf8.count > limit { break }
            out.append(character)
        }
        return out
    }

    static func row(_ endpoint: OpenRouterProviderPin.Endpoint, presetSlug: String?) -> Row {
        let slug = endpoint.baseSlug
        return Row(
            slug: slug,
            name: bounded(endpoint.providerName.isEmpty ? slug : endpoint.providerName),
            inMicro: checked(endpoint.promptUSDPerM, 0...1_000_000, scale: 1_000_000),
            outMicro: checked(endpoint.completionUSDPerM, 0...1_000_000, scale: 1_000_000),
            cacheMicro: checked(endpoint.cacheReadUSDPerM, 0...1_000_000, scale: 1_000_000),
            uptimeBP: checked(endpoint.uptimeLast30m, 0...100, scale: 100),
            context: checked(endpoint.contextLength.map(Double.init), 1...1_000_000_000),
            degraded: (endpoint.status ?? 0) < 0,
            preset: presetSlug == slug,
            speedTPS: checked(endpoint.throughputP50, 0...1_000_000),
            latencyMs: checked(endpoint.latencyP50, 0...10_000_000))
    }

    /// One row per company the base slug really selects (`baseChoices`,
    /// OpenRouter's order: cheapest first), offerable slugs only, each
    /// once. Past the cap, the rows the effective pin matches are kept
    /// first, then the preset row, then OpenRouter's order; the rows come
    /// out in OpenRouter's order. Returns the rows and the number of
    /// companies before the cap.
    static func rows(_ endpoints: [OpenRouterProviderPin.Endpoint], pinned: [String], presetSlug: String?) -> (rows: [Row], total: Int) {
        var seen = Set<String>()
        let offered = OpenRouterProviderPin.baseChoices(endpoints).filter { isOfferable($0.baseSlug) && seen.insert($0.baseSlug).inserted }
        let total = offered.count
        var keep: [Int] = []
        func take(_ index: Int) { if keep.count < cap, !keep.contains(index) { keep.append(index) } }
        for (index, endpoint) in offered.enumerated() where pinned.contains(where: { OpenRouterProviderPin.matches(pin: $0, endpoint: endpoint) }) {
            take(index)
        }
        if let presetSlug, let index = offered.firstIndex(where: { $0.baseSlug == presetSlug }) { take(index) }
        for index in offered.indices { take(index) }
        return (keep.sorted().map { row(offered[$0], presetSlug: presetSlug) }, total)
    }

    /// The effective pin as the phone sees it: at most 8 entries of at most
    /// 64 bytes each, and whether anything was cut (a cut identifier is
    /// never offered as a slug).
    static func pinnedList(_ slugs: [String]) -> (list: [String], truncated: Bool) {
        let list = slugs.prefix(pinnedCap).map { bounded($0) }
        return (Array(list), slugs.count > pinnedCap || zip(list, slugs).contains { $0 != $1 })
    }

    static func json(_ row: Row) -> LinkJSON {
        var members: [LinkJSON.Member] = [.init("slug", .string(row.slug)), .init("name", .string(row.name))]
        func add(_ name: String, _ value: Int64?) { if let value { members.append(.init(name, .integer(value))) } }
        add("in_micro", row.inMicro)
        add("out_micro", row.outMicro)
        add("cache_micro", row.cacheMicro)
        add("uptime_bp", row.uptimeBP)
        add("context", row.context)
        if row.degraded { members.append(.init("degraded", .bool(true))) }
        if row.preset { members.append(.init("preset", .bool(true))) }
        add("speed_tps", row.speedTPS)
        add("latency_ms", row.latencyMs)
        return .object(members)
    }

    /// The same row for the browser page (plain JSON values).
    static func plain(_ row: Row) -> [String: Any] {
        var out: [String: Any] = ["slug": row.slug, "name": row.name, "degraded": row.degraded, "preset": row.preset]
        func add(_ name: String, _ value: Int64?) { if let value { out[name] = value } }
        add("in_micro", row.inMicro)
        add("out_micro", row.outMicro)
        add("cache_micro", row.cacheMicro)
        add("uptime_bp", row.uptimeBP)
        add("context", row.context)
        add("speed_tps", row.speedTPS)
        add("latency_ms", row.latencyMs)
        return out
    }
}
