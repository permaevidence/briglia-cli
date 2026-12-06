import Foundation

// MARK: - Skill requirements (private toolchain plan §6.1–§6.3, §33.2–§33.3, §33.6)
//
// A skill declares what it needs in one front-matter line:
//
//   requires: [python, fonts, chromium@render, pandoc@onuse]
//
// No suffix = load scope: the skill load waits for it (one shared, cancellable
// 100 s deadline). `@render` = prefetch in the background, never waited for
// (D9). `@onuse` = declared only: the tool installs at its first use (D4).
//
// Zero model requests: everything here reads local files and asks the
// assistant's own pack owner. A requirement that is already usable (its whole
// closure, an accepted previous generation included) is never requested, so a
// ready skill loads byte-identically (§6.3). On a platform without packs
// (Ubuntu Touch) the layer is inert.

enum SkillRequirements {
    enum Scope: String, Equatable, Sendable {
        case load, render, onuse
    }

    struct Item: Equatable, Sendable {
        var id: String
        var scope: Scope
    }

    /// What a requirement ID means on this platform.
    enum Target: Equatable, Sendable {
        /// Briglia's pack (private) or the distribution's (Linux Layer 1).
        case pack(String)
        /// The official macOS app (§26).
        case macApp(MacAppID)
        /// A known requirement this build does not offer here.
        case notOffered
    }

    struct Requirement: Equatable, Sendable {
        var item: Item
        /// The canonical requirement (aliases resolved).
        var key: String
        var target: Target
    }

    /// The closed vocabulary (§33.2).
    static let vocabulary: Set<String> = ["python", "fonts", "ffmpeg", "ripgrep", "pandoc", "chromium", "chrome-headless-shell", "libreoffice"]

    static func canonical(_ id: String) -> String { id == "chromium" ? "chrome-headless-shell" : id }

    // MARK: parsing

    enum ParseError: Error, Equatable, CustomStringConvertible {
        case notInlineList
        case badItem(String)
        case duplicate(String)

        var description: String {
            switch self {
            case .notInlineList: return "requires: must be one inline list, e.g. [python, fonts@render]"
            case .badItem(let s): return "requires: \(s.isEmpty ? "an empty item" : "'\(s)'") is not an ID with an optional @render or @onuse"
            case .duplicate(let s): return "requires: \(s) is listed twice"
            }
        }
    }

    /// Parses the raw front-matter value (quotes are an error, not stripped).
    static func parse(_ raw: String) -> Result<[Item], ParseError> {
        let v = raw.trimmingCharacters(in: .whitespaces)
        guard v.hasPrefix("["), v.hasSuffix("]"), v.count >= 2 else { return .failure(.notInlineList) }
        let inner = v.dropFirst().dropLast()
        if inner.trimmingCharacters(in: .whitespaces).isEmpty { return .success([]) }
        var out: [Item] = []
        var seen = Set<String>()
        for part in inner.split(separator: ",", omittingEmptySubsequences: false) {
            let token = part.trimmingCharacters(in: .whitespaces)
            let pieces = token.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
            guard pieces.count == 1 || pieces.count == 2, validID(pieces[0]) else { return .failure(.badItem(token)) }
            let scope: Scope
            if pieces.count == 1 { scope = .load }
            else if pieces[1] == "render" { scope = .render }
            else if pieces[1] == "onuse" { scope = .onuse }
            else { return .failure(.badItem(token)) }
            guard seen.insert(canonical(pieces[0])).inserted else { return .failure(.duplicate(canonical(pieces[0]))) }
            out.append(Item(id: pieces[0], scope: scope))
        }
        return .success(out)
    }

    static func validID(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d }
    }

    // MARK: resolution

    /// The provider first: on macOS `libreoffice` is the official app,
    /// whatever the pin table holds (§33.2).
    static func target(_ id: String, table: PackPinTable) -> Target {
        let key = canonical(id)
        guard let platform = table.platform else { return .notOffered }
        if key == "libreoffice", platform == .macosArm64 { return .macApp(.libreoffice) }
        guard let pp = table.pin(key)?.platform(platform), pp.provider != .unsupported else { return .notOffered }
        return .pack(key)
    }

    struct Declared: Equatable {
        var requirements: [Requirement] = []
        /// Unknown IDs (ignored) and a malformed line, for `briglia doctor`.
        var problems: [String] = []
    }

    static func declared(raw: String?, table: PackPinTable) -> Declared {
        guard let raw else { return Declared() }
        switch parse(raw) {
        case .failure(let e): return Declared(problems: ["\(e) (the whole line is ignored)"])
        case .success(let items):
            var d = Declared()
            for i in items {
                guard vocabulary.contains(i.id) else { d.problems.append("unknown requirement '\(i.id)' ignored"); continue }
                d.requirements.append(Requirement(item: i, key: canonical(i.id), target: target(i.id, table: table)))
            }
            return d
        }
    }

    // MARK: the skill load (§33.3)

    /// Everything the load touches, injectable for the selftest.
    struct Env {
        var table: PackPinTable
        /// The pack's whole closure is usable now (accepted previous
        /// generations included; no request is ever sent for it).
        var usable: (String) -> Bool
        var request: (String, PackOwner.Origin) -> PackOwner.Answer
        var status: (String) -> PackOwner.Answer
        var macAppValid: (MacAppID) -> Bool
        /// The deferred background request (`MacAppPrefetch`): starts when
        /// the network is cheap, never waits.
        /// Records a background request before returning; any start is detached.
        var macAppPrefetch: (MacAppID) async -> Void
        var macAppEnsure: @Sendable (MacAppID) async -> MacAppInstallResult
        /// The private packs of `pack`'s closure that are not usable now (what
        /// an install of `pack` will actually install).
        var missingComponents: (String) -> [String] = { _ in [] }
        var now: () -> Date = { Date() }
        var sleep: (Double) async -> Void = { s in try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
        var deadline: TimeInterval = 100
        var poll: TimeInterval = 1

        static func live(table: PackPinTable = PackPinTable.compiled) -> Env {
            let owner = PackOwner.shared
            return Env(
                table: table,
                usable: { p in if case .ok = PackStore.resolveClosure(p, table: table) { return true }; return false },
                request: { p, o in owner.request(p, pins: table.digest, origin: o) },
                status: { p in owner.status(p) },
                macAppValid: { a in MacAppDetector.cached(a).selected != nil },
                macAppPrefetch: { a in await MacAppPrefetch.shared.registerFromLoad(a) },
                macAppEnsure: { a in await MacAppInstallOwner.shared.ensure(a, reason: "skill") },
                missingComponents: { p in
                    guard let platform = table.platform else { return [] }
                    return ([p] + owner.closure(of: p).subtracting([p]).sorted()).filter { c in
                        guard table.pin(c)?.platform(platform)?.provider == .private else { return false }
                        if case .ok = PackStore.resolveClosure(c, table: table) { return false }
                        return true
                    }
                })
        }
    }

    static func name(_ pack: String, _ table: PackPinTable) -> String {
        table.pin(pack)?.names["en"] ?? pack
    }

    static func downloadMB(_ pack: String, _ table: PackPinTable) -> Int? {
        guard let p = table.platform, let pp = table.pin(pack)?.platform(p), !pp.artifacts.isEmpty else { return nil }
        return Int((pp.artifacts.reduce(Int64(0)) { $0 + $1.size } + 500_000) / 1_000_000)
    }

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var result: MacAppInstallResult?
    }

    /// The one line to prepend to the skill (nil = nothing to report, the
    /// result stays byte-identical).
    static func prepare(_ reqs: [Requirement], env: Env) async -> String? {
        let t = env.table
        let start = env.now()
        var clauses: [String] = []
        var failures: [(order: Int, json: String)] = []
        var waiting: [(order: Int, pack: String)] = []
        var components: [String: [String]] = [:]
        var appWaits: [(order: Int, app: MacAppID, box: Box)] = []

        func failureJSON(_ pack: String, _ a: PackOwner.Answer) -> String {
            (a.report ?? .make(pack, step: .dependency, cause: .store_error,
                               details: ["reason": "\(name(pack, t)) is \(a.state.rawValue.replacingOccurrences(of: "_", with: " "))"],
                               next: ["briglia-toolchain status \(pack)"])).json
        }

        for (order, r) in reqs.enumerated() {
            switch r.target {
            case .notOffered: continue
            case .pack(let p):
                if r.item.scope == .onuse || env.usable(p) { continue }
                if r.item.scope == .render {
                    let a = env.request(p, .background)
                    if a.startedNow, a.state == .installing {
                        let size = downloadMB(p, t).map { " (≈ \($0) MB)" } ?? ""
                        clauses.append("getting \(name(p, t)) ready in the background\(size)")
                    }
                    continue
                }
                let missing = env.missingComponents(p)
                let a = env.request(p, .explicit)
                switch a.state {
                case .ready: continue
                case .installing:
                    waiting.append((order, p))
                    components[p] = missing
                default: failures.append((order, failureJSON(p, a)))
                }
            case .macApp(let app):
                if r.item.scope == .onuse || env.macAppValid(app) { continue }
                if r.item.scope == .render {
                    await env.macAppPrefetch(app)
                    continue
                }
                let box = Box()
                let ensure = env.macAppEnsure
                Task.detached { let res = await ensure(app); box.lock.lock(); box.result = res; box.lock.unlock() }
                appWaits.append((order, app, box))
            }
        }

        var lastAnswer: [String: PackOwner.Answer] = [:]
        while !(waiting.isEmpty && appWaits.isEmpty), env.now().timeIntervalSince(start) < env.deadline, !Task.isCancelled {
            await env.sleep(env.poll)
            if Task.isCancelled { break }
            var still: [(order: Int, pack: String)] = []
            for w in waiting {
                let a = env.status(w.pack)
                lastAnswer[w.pack] = a
                switch a.state {
                case .installing: still.append(w)
                case .ready:
                    // Name what was installed (Linux ffmpeg is the system's:
                    // only its fonts may have been missing).
                    let secs = Int(env.now().timeIntervalSince(start).rounded())
                    let installed = (components[w.pack] ?? []).isEmpty ? [w.pack] : components[w.pack]!
                    let what = installed.map { "\(name($0, t)) \(t.pin($0)?.version ?? "")" }.joined(separator: ", ")
                    clauses.append("installed \(what) (\(secs) s)")
                default: failures.append((w.order, failureJSON(w.pack, a)))
                }
            }
            waiting = still
            var stillApps: [(order: Int, app: MacAppID, box: Box)] = []
            for w in appWaits {
                w.box.lock.lock(); let res = w.box.result; w.box.lock.unlock()
                guard let res else { stillApps.append(w); continue }
                switch res.outcome {
                case .installed: clauses.append("installed \(w.app == .libreoffice ? "LibreOffice" : "Google Chrome") \(res.version ?? "")")
                case .alreadyPresent: break
                case .failed, .cancelled:
                    failures.append((w.order, (res.report ?? .make(w.app.rawValue, step: .install, cause: .store_error,
                                                                  details: ["reason": "the \(w.app.rawValue) installation did not finish"])).json))
                }
            }
            appWaits = stillApps
        }
        for w in waiting {
            let pct = lastAnswer[w.pack]?.percent.map { " (\($0) %)" } ?? ""
            clauses.append("still installing \(name(w.pack, t))\(pct): run `briglia-toolchain wait \(w.pack)` before this skill's scripts")
        }
        for w in appWaits {
            clauses.append("still installing \(w.app == .libreoffice ? "LibreOffice" : "Google Chrome") into ~/Applications: load this skill again in a minute (conversions also wait up to 100 s for it)")
        }
        if let first = failures.min(by: { $0.order < $1.order }) { return first.json }
        guard !clauses.isEmpty else { return nil }
        return "Briglia: " + clauses.joined(separator: "; ")
    }

    /// The live entry: the skill's raw `requires:` value, this build's pins.
    static func prepareLive(rawRequires: String?, table: PackPinTable = PackPinTable.compiled, env: Env? = nil) async -> String? {
        guard table.platform != nil, let rawRequires else { return nil }
        let d = declared(raw: rawRequires, table: table)
        guard !d.requirements.isEmpty else { return nil }
        return await prepare(d.requirements, env: env ?? .live(table: table))
    }

    /// The skill result with the requirement line (§33.3 item 6): exactly
    /// one line before the unchanged result, or the result unchanged.
    static func compose(line: String?, result: String) -> String {
        guard let line else { return result }
        return line + "\n" + result
    }

    // MARK: doctor rows (§33.6)

    struct Row: Equatable {
        var id: String
        var scope: Scope
        var kind: String          // pack | distro | app
        var skills: [String]
        var present: Bool
        var install: String
        var offered: Bool
    }

    /// One row per distinct requirement of `skills` (the strongest scope wins:
    /// load before render before on-use).
    static func rows(skills: [(name: String, raw: String?)], table: PackPinTable,
                     usable: (String) -> Bool, macAppValid: (MacAppID) -> Bool,
                     manager: String? = LinuxPackageMap.detectManager()) -> [Row] {
        var order: [String] = []
        var byKey: [String: Row] = [:]
        func rank(_ s: Scope) -> Int { s == .load ? 0 : (s == .render ? 1 : 2) }
        for s in skills {
            for r in declared(raw: s.raw, table: table).requirements {
                if var row = byKey[r.key] {
                    if !row.skills.contains(s.name) { row.skills.append(s.name) }
                    if rank(r.item.scope) < rank(row.scope) { row.scope = r.item.scope }
                    byKey[r.key] = row
                    continue
                }
                var row = Row(id: r.key, scope: r.item.scope, kind: "pack", skills: [s.name], present: false, install: "", offered: true)
                switch r.target {
                case .notOffered:
                    row.offered = false
                    row.install = "not offered by this build"
                case .macApp(let app):
                    row.kind = "app"
                    row.present = macAppValid(app)
                    row.install = "installed on first use (the official app, into ~/Applications)"
                case .pack(let p):
                    let distro = table.platform.flatMap { table.pin(p)?.platform($0) }?.provider == .distro
                    row.kind = distro ? "distro" : "pack"
                    row.present = usable(p)
                    if distro {
                        let tools = table.platform.flatMap { table.pin(p)?.platform($0) }?.distroBinaries ?? [p]
                        row.install = PackFailureReport.distroMissing(p, tools: tools, manager: manager).userAction ?? "this computer's package manager"
                    } else {
                        row.install = "briglia-toolchain install \(p)"
                    }
                }
                byKey[r.key] = row
                order.append(r.key)
            }
        }
        return order.compactMap { k in
            guard var row = byKey[k] else { return nil }
            if row.scope != .load, row.kind != "distro" { row.install = "installed on first use" }
            return row
        }
    }
}

/// `briglia doctor` lines for skill declarations (§33.2, §33.6).
enum SkillRequirementsDoctor {
    static func lines(skills: [SkillsRegistry.Skill]? = nil, table: PackPinTable = PackPinTable.compiled) -> [String] {
        guard table.platform != nil else { return [] }
        var out: [String] = []
        for skill in skills ?? SkillsRegistry.allSkills() {
            let d = SkillRequirements.declared(raw: skill.requiresRaw, table: table)
            for p in d.problems { out.append("skill \(skill.name): \(p)") }
            if skill.origin == .bundled {
                for r in d.requirements where r.target == .notOffered {
                    out.append("skill \(skill.name): \(r.key) is not offered by this build")
                }
            }
        }
        return out
    }
}
