import ArgumentParser
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Hidden test of the skills' requirement layer (toolchain plan §33.10):
/// the `requires:` grammar and vocabulary, the skill load (usable first, one
/// cancellable deadline, started versus joined, render prefetch, the macOS
/// LibreOffice network rule, failure order), the requirement doctor and its
/// setup callers, and the shell variables. No network, no store, no model:
/// fakes stand in for the pack owner and the Mac-app owner. Re-execs under a
/// private process name with private XDG folders and a scratch home.
struct SkillsRequiresSelftest: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__skills-requires-selftest",
        abstract: "Internal: verify the skills' requirement layer.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: .hidden) var child = false
    @Option(name: .long, help: .hidden) var only: String?

    static let linkName = "briglia-mw-skills-requires-selftest"

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard adaCLIVersion.hasSuffix("-dev") else { print("✖ development build required"); throw ExitCode(1) }
        guard child else { try Self.reexecIsolated(only: only); return }
        SelftestChild.watchParent()
        let h = SkillsRequiresHarness(only: only)
        let done = DispatchSemaphore(value: 0)
        Task.detached { await h.runAll(); done.signal() }
        done.wait()
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) requirement check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) requirement checks passed")
    }

    static func reexecIsolated(only: String?) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("briglia-skills-requires-" + UUID().uuidString)
        for sub in ["home", "home/.config", "home/.local/share", "tmp"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        defer { PacksFixture.forceRemove(root) }
        let home = root.appendingPathComponent("home").path
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home
        env["CFFIXED_USER_HOME"] = home
        env["XDG_CONFIG_HOME"] = home + "/.config"
        env["XDG_DATA_HOME"] = home + "/.local/share"
        env["TMPDIR"] = root.appendingPathComponent("tmp").path + "/"
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        for k in env.keys where k.hasPrefix("BRIGLIA_") || k.hasPrefix("ADA_") || k.hasPrefix("SM_") {
            env.removeValue(forKey: k)
        }
        // A stale value the shells must drop when the fonts pack is not usable.
        env["BRIGLIA_FONTS_DIR"] = "/stale/inherited/fonts"
        let source = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).resolvingSymlinksInPath()
        let linked = root.appendingPathComponent(linkName)
        if link(source.path, linked.path) != 0 { try fm.copyItem(at: source, to: linked) }
        var args = ["__skills-requires-selftest", "--child"]
        if let only { args += ["--only", only] }
        let status = SelftestChild.run(linked.path, args, env: env)
        TestPrefsDomains.purge(linkName)
        TestPrefsDomains.finalSweep(settle: 5)
        if status != 0 { throw ExitCode(status) }
    }
}

/// A fake pack owner and clock for `SkillRequirements.prepare`.
final class FakeRequirementWorld: @unchecked Sendable {
    let lock = NSLock()
    var usable: Set<String> = []
    /// pack → answers `status` returns in turn (the last one repeats).
    var script: [String: [PackOwner.Answer]] = [:]
    var firstAnswer: [String: PackOwner.Answer] = [:]
    var requests: [(String, PackOwner.Origin)] = []
    var statusCalls = 0
    var macValid = false
    var prefetches = 0
    var stallEnsure = false
    var ensures = 0
    var ensureResult = MacAppInstallResult(outcome: .installed, app: "libreoffice", version: "26.8.3.1")
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var realSleep = false

    func env(table: PackPinTable, deadline: TimeInterval = 100) -> SkillRequirements.Env {
        SkillRequirements.Env(
            table: table,
            usable: { [self] p in lock.lock(); defer { lock.unlock() }; return usable.contains(p) },
            request: { [self] p, o in
                lock.lock(); defer { lock.unlock() }
                requests.append((p, o))
                return firstAnswer[p] ?? PackOwner.Answer(state: .ready, pack: p)
            },
            status: { [self] p in
                lock.lock(); defer { lock.unlock() }
                statusCalls += 1
                guard var list = script[p], !list.isEmpty else { return PackOwner.Answer(state: .installing, pack: p, percent: 10) }
                let a = list.removeFirst()
                script[p] = list.isEmpty ? [a] : list
                return a
            },
            macAppValid: { [self] _ in lock.lock(); defer { lock.unlock() }; return macValid },
            macAppPrefetch: { [self] _ in lock.lock(); prefetches += 1; lock.unlock() },
            macAppEnsure: { [self] _ in
                lock.lock(); ensures += 1; let r = ensureResult; let stall = stallEnsure; lock.unlock()
                if stall { try? await Task.sleep(nanoseconds: 30_000_000_000) }
                return r
            },
            now: { [self] in lock.lock(); defer { lock.unlock() }; return realSleep ? Date() : clock },
            sleep: { [self] s in
                if realSleep { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)); return }
                lock.lock(); clock = clock.addingTimeInterval(s); lock.unlock()
                await Task.yield()
            },
            deadline: deadline)
    }
}

final class SkillsRequiresHarness: @unchecked Sendable {
    var failures = 0
    var total = 0
    let only: String?
    init(only: String?) { self.only = only }

    func check(_ id: String, _ text: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        total += 1
        if ok { print("✔ \(id) \(text)") } else {
            failures += 1
            let d = detail()
            print("✖ \(id) \(text)\(d.isEmpty ? "" : " — \(d)")")
        }
    }

    func wants(_ name: String) -> Bool {
        guard let only else { return true }
        return name.lowercased().contains(only.lowercased())
    }

    typealias R = SkillRequirements
    let mac = PackPinTable(pins: PackPinTable.compiled.pins, platform: .macosArm64)
    let linux = PackPinTable(pins: PackPinTable.compiled.pins, platform: .linuxX64)
    let touch = PackPinTable(pins: PackPinTable.compiled.pins, platform: nil)

    func reqs(_ raw: String, _ t: PackPinTable) -> [R.Requirement] { R.declared(raw: raw, table: t).requirements }

    func runAll() async {
        if wants("grammar") { grammar() }
        if wants("resolution") { resolution() }
        if wants("load") { await load() }
        if wants("render") { await render() }
        if wants("macapp") { await macApp() }
        if wants("doctor") { doctor() }
        if wants("setup") { setup() }
        if wants("shell") { shell() }
        if wants("bundled") { bundled() }
    }

    // MARK: grammar (§33.2)

    func grammar() {
        print("\n— grammar")
        func ok(_ raw: String) -> [R.Item]? { if case .success(let i) = R.parse(raw) { return i }; return nil }
        check("SR1", "inline list with scopes parses in order",
              ok("[python, fonts, chromium@render, pandoc@onuse]") == [.init(id: "python", scope: .load), .init(id: "fonts", scope: .load),
                                                                        .init(id: "chromium", scope: .render), .init(id: "pandoc", scope: .onuse)])
        check("SR2", "an empty list is valid", ok("[]") == [] && ok(" [ ] ") == [])
        check("SR3", "a block list is malformed", ok("") == nil && ok("- python") == nil)
        check("SR4", "quoted items are malformed (raw value, quotes not stripped)", ok("[\"python\"]") == nil && ok("['python']") == nil)
        check("SR5", "an unknown suffix is malformed", ok("[python@later]") == nil && ok("[python@]") == nil && ok("[python@render@onuse]") == nil)
        check("SR6", "an empty item is malformed", ok("[python, ]") == nil && ok("[, python]") == nil)
        check("SR7", "an alias duplicate is malformed (chromium = chrome-headless-shell)", ok("[chromium@render, chrome-headless-shell@render]") == nil)
        check("SR8", "the same ID with two scopes is malformed", ok("[python, python@render]") == nil)
        check("SR9", "uppercase or odd characters are malformed", ok("[Python]") == nil && ok("[py_thon]") == nil)
        let d = R.declared(raw: "[python, magic, fonts]", table: linux)
        check("SR10", "an unknown ID is ignored and reported", d.requirements.map(\.key) == ["python", "fonts"] && d.problems.count == 1, "\(d)")
        let m = R.declared(raw: "[python", table: linux)
        check("SR11", "a malformed line yields no requirement and one problem", m.requirements.isEmpty && m.problems.count == 1)
        // The registry keeps the raw value (quotes intact).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sr-reg-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let skillDir = SkillsRegistry.skillsDirectoryURL().appendingPathComponent("sr-quoted")
        try? FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try? Data("---\nname: sr-quoted\ndescription: test\nrequires: \"[python]\"\n---\nbody\n".utf8).write(to: skillDir.appendingPathComponent("SKILL.md"))
        let s = SkillsRegistry.skill(named: "sr-quoted")
        check("SR12", "the registry keeps the raw requires value", s?.requiresRaw == "\"[python]\"", "\(String(describing: s?.requiresRaw))")
        let lines = SkillRequirementsDoctor.lines(table: linux)
        check("SR13", "doctor names a user skill with a malformed requires line", lines.contains { $0.hasPrefix("skill sr-quoted:") }, "\(lines)")
        try? FileManager.default.removeItem(at: skillDir)
    }

    // MARK: resolution

    func resolution() {
        print("\n— resolution")
        check("SR20", "macOS: libreoffice is the official app, whatever the pins hold", R.target("libreoffice", table: mac) == .macApp(.libreoffice))
        let linuxLO = R.target("libreoffice", table: linux)
        let hasPin = linux.pin("libreoffice")?.platform(.linuxX64) != nil
        check("SR21", "Linux: libreoffice is the pack when this build has its pin, else not offered",
              hasPin ? linuxLO == .pack("libreoffice") : linuxLO == .notOffered, "\(linuxLO)")
        check("SR22", "chromium resolves to the headless shell on every platform",
              R.target("chromium", table: mac) == .pack("chrome-headless-shell") && R.target("chromium", table: linux) == .pack("chrome-headless-shell"))
        check("SR23", "ffmpeg is a pack on macOS and the distro provider on Linux",
              R.target("ffmpeg", table: mac) == .pack("ffmpeg") && R.target("ffmpeg", table: linux) == .pack("ffmpeg")
                && linux.pin("ffmpeg")?.platform(.linuxX64)?.provider == .distro)
        check("SR24", "a platform without packs offers nothing", R.target("python", table: touch) == .notOffered)
        let sem = DispatchSemaphore(value: 0)
        var line: String? = "x"
        Task.detached { [touch] in line = await R.prepareLive(rawRequires: "[python, fonts]", table: touch); sem.signal() }
        sem.wait()
        check("SR25", "Ubuntu Touch: the layer is inert (no line)", line == nil)
    }

    // MARK: load scope (§33.3)

    func load() async {
        print("\n— load")
        // Usable first: no request, no wait, nothing to report.
        var w = FakeRequirementWorld()
        w.usable = ["python", "fonts", "chrome-headless-shell"]
        var line = await R.prepare(reqs("[python, fonts, chromium@render]", mac), env: w.env(table: mac))
        check("SR30", "all usable → no request, no status poll, no line", line == nil && w.requests.isEmpty && w.statusCalls == 0, "\(w.requests)")

        // An accepted previous generation during an update counts as usable.
        w = FakeRequirementWorld()
        w.usable = ["python", "fonts"]
        w.firstAnswer["python"] = PackOwner.Answer(state: .installing, pack: "python", startedNow: false)
        line = await R.prepare(reqs("[python, fonts]", mac), env: w.env(table: mac))
        check("SR31", "a usable previous generation while an update job runs → no request, no line", line == nil && w.requests.isEmpty)

        // One install, finishing after two polls.
        w = FakeRequirementWorld()
        w.usable = ["fonts"]
        w.firstAnswer["python"] = PackOwner.Answer(state: .installing, pack: "python", percent: 5, startedNow: true)
        w.script["python"] = [PackOwner.Answer(state: .installing, pack: "python", percent: 50), PackOwner.Answer(state: .ready, pack: "python")]
        line = await R.prepare(reqs("[python, fonts]", mac), env: w.env(table: mac))
        check("SR32", "one install → exactly one line naming it", line?.hasPrefix("Briglia: installed ") == true && line?.contains("\n") == false
              && line?.contains(mac.pin("python")?.version ?? "?") == true, line ?? "nil")
        check("SR33", "a load requirement is requested as an explicit need", w.requests.map { $0.1 } == [.explicit])

        // One shared deadline across several requirements.
        w = FakeRequirementWorld()
        for p in ["python", "fonts"] { w.firstAnswer[p] = PackOwner.Answer(state: .installing, pack: p, startedNow: true) }
        let start = w.clock
        line = await R.prepare(reqs("[python, fonts]", mac), env: w.env(table: mac, deadline: 100))
        let spent = w.clock.timeIntervalSince(start)
        check("SR34", "one 100 s deadline for the whole load (not one per requirement)", spent >= 100 && spent <= 101.5, "\(spent) s")
        check("SR35", "still installing → one line with a clause per requirement and the wait command",
              line?.components(separatedBy: "still installing").count == 3 && line?.contains("\n") == false && line?.contains("briglia-toolchain wait python") == true
                && line?.contains("briglia-toolchain wait fonts") == true, line ?? "nil")

        // Cancellation ends the wait (real clock), never the job.
        w = FakeRequirementWorld()
        w.realSleep = true
        w.firstAnswer["python"] = PackOwner.Answer(state: .installing, pack: "python", startedNow: true)
        let env = w.env(table: mac, deadline: 100)
        let list = reqs("[python]", mac)
        let t0 = Date()
        let task = Task.detached { await R.prepare(list, env: env) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        line = await task.value
        check("SR36", "cancelling the skill load ends the wait at once", Date().timeIntervalSince(t0) < 3 && line?.contains("still installing") == true,
              "\(Date().timeIntervalSince(t0)) s, \(line ?? "nil")")
        check("SR37", "cancellation sends nothing to the owner beyond the one request", w.requests.count == 1)

        // Failures: the first in declaration order wins.
        w = FakeRequirementWorld()
        let repA = PackFailureReport.make("python", step: .download, cause: .offline, details: ["reason": "A"])
        let repB = PackFailureReport.make("fonts", step: .download, cause: .http, details: ["reason": "B"])
        w.firstAnswer["python"] = PackOwner.Answer(state: .installing, pack: "python", startedNow: true)
        w.script["python"] = [PackOwner.Answer(state: .installing, pack: "python"), PackOwner.Answer(state: .failed, pack: "python", report: repA)]
        w.firstAnswer["fonts"] = PackOwner.Answer(state: .failed, pack: "fonts", report: repB)
        line = await R.prepare(reqs("[python, fonts]", mac), env: w.env(table: mac))
        check("SR38", "two failures → only the first declared one's report", line == repA.json, line ?? "nil")
        w = FakeRequirementWorld()
        w.firstAnswer["fonts"] = PackOwner.Answer(state: .failed, pack: "fonts", report: repB)
        w.firstAnswer["python"] = PackOwner.Answer(state: .installing, pack: "python", startedNow: true)
        w.script["python"] = [PackOwner.Answer(state: .ready, pack: "python")]
        line = await R.prepare(reqs("[python, fonts]", mac), env: w.env(table: mac))
        check("SR39", "a failure outranks install clauses (one line: the report)", line == repB.json, line ?? "nil")

        // On-use: nothing at all.
        w = FakeRequirementWorld()
        line = await R.prepare(reqs("[pandoc@onuse, libreoffice@onuse]", linux), env: w.env(table: linux))
        check("SR40", "@onuse → no request and no line", line == nil && w.requests.isEmpty)

        // Two concurrent loads join one job; only the starter reports a render clause.
        w = FakeRequirementWorld()
        let shared = w
        var started = false
        let lk = NSLock()
        var e2 = w.env(table: mac)
        e2.request = { p, o in
            lk.lock(); defer { lk.unlock() }
            shared.requests.append((p, o))
            let first = !started
            started = true
            return PackOwner.Answer(state: .installing, pack: p, startedNow: first)
        }
        let r = reqs("[chromium@render]", mac)
        async let l1 = R.prepare(r, env: e2)
        async let l2 = R.prepare(r, env: e2)
        let (a1, a2) = await (l1, l2)
        check("SR41", "two concurrent loads → one render clause (the load that started the job)",
              [a1, a2].compactMap { $0 }.count == 1 && w.requests.count == 2, "\(String(describing: a1)) / \(String(describing: a2))")
    }

    // MARK: render scope

    func render() async {
        print("\n— render")
        let w = FakeRequirementWorld()
        w.firstAnswer["chrome-headless-shell"] = PackOwner.Answer(state: .installing, pack: "chrome-headless-shell", startedNow: true)
        let line = await R.prepare(reqs("[chromium@render]", mac), env: w.env(table: mac))
        check("SR50", "render → one background request, no wait", w.requests.map { $0.1 } == [.background] && w.statusCalls == 0)
        check("SR51", "render → a clause only for a job this load started", line?.hasPrefix("Briglia: getting ") == true, line ?? "nil")
        let j = FakeRequirementWorld()
        j.firstAnswer["chrome-headless-shell"] = PackOwner.Answer(state: .installing, pack: "chrome-headless-shell", startedNow: false)
        let joined = await R.prepare(reqs("[chromium@render]", mac), env: j.env(table: mac))
        check("SR52", "a joined render job adds nothing", joined == nil)
        let f = FakeRequirementWorld()
        f.firstAnswer["chrome-headless-shell"] = PackOwner.Answer(state: .failed, pack: "chrome-headless-shell",
                                                                  report: .make("chrome-headless-shell", step: .download, cause: .offline))
        let failed = await R.prepare(reqs("[chromium@render]", mac), env: f.env(table: mac))
        check("SR53", "a render failure adds nothing at load (the engine reports it at use)", failed == nil)
    }

    // MARK: macOS app

    func macApp() async {
        print("\n— macapp")
        var w = FakeRequirementWorld()
        var line = await R.prepare(reqs("[libreoffice@render]", mac), env: w.env(table: mac))
        check("SR60", "no valid app → one deferred prefetch request, no wait, no line", w.prefetches == 1 && line == nil && w.requests.isEmpty && w.ensures == 0)
        prefetchUnit()
        w = FakeRequirementWorld(); w.macValid = true
        line = await R.prepare(reqs("[libreoffice@render]", mac), env: w.env(table: mac))
        check("SR62", "a valid app → nothing", w.prefetches == 0 && line == nil)
        w = FakeRequirementWorld()
        line = await R.prepare(reqs("[libreoffice]", mac), env: w.env(table: mac))
        check("SR63", "load-scope libreoffice on macOS → the install is awaited and reported", w.ensures == 1 && line?.contains("installed LibreOffice") == true, line ?? "nil")
        w = FakeRequirementWorld()
        w.ensureResult = MacAppInstallResult(outcome: .failed, app: "libreoffice", report: .make("libreoffice", step: .verify, cause: .store_error))
        line = await R.prepare(reqs("[libreoffice]", mac), env: w.env(table: mac))
        check("SR64", "a failed app install → its report", line?.contains("briglia_pack_failure") == true, line ?? "nil")
        w = FakeRequirementWorld()
        line = await R.prepare(reqs("[libreoffice@onuse]", mac), env: w.env(table: mac))
        check("SR65", "libreoffice@onuse on macOS → nothing", w.prefetches == 0 && w.ensures == 0 && line == nil)
        // A stalled app install: the deadline ends the loader's wait, the install goes on.
        w = FakeRequirementWorld(); w.stallEnsure = true
        let t0 = w.clock
        line = await R.prepare(reqs("[libreoffice]", mac), env: w.env(table: mac, deadline: 100))
        check("SR66", "a stalled app install → the wait ends at the deadline with the app retry clause",
              w.clock.timeIntervalSince(t0) >= 100 && line?.contains("load this skill again") == true && line?.contains("briglia-toolchain wait") == false, line ?? "nil")
        // /stop ends the wait (real clock) while the install continues.
        w = FakeRequirementWorld(); w.stallEnsure = true; w.realSleep = true
        let env = w.env(table: mac, deadline: 100)
        let list = reqs("[libreoffice]", mac)
        let s0 = Date()
        let task = Task.detached { await R.prepare(list, env: env) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        line = await task.value
        check("SR67", "cancelling ends the app wait at once", Date().timeIntervalSince(s0) < 3 && line?.contains("still installing LibreOffice") == true, line ?? "nil")
        w = FakeRequirementWorld(); w.macValid = true
        line = await R.prepare(reqs("[libreoffice]", mac), env: w.env(table: mac))
        check("SR68", "a later load finding the installed app → nothing", line == nil && w.ensures == 0)
    }

    /// The deferred prefetch itself (§33.3 item 4, round-2 point 2).
    func prefetchUnit() {
        final class S: @unchecked Sendable { var valid = false; var constrained = true; var starts = 0; var inFlight = false; var downloads = 0 }
        func make(_ s: S) -> MacAppPrefetch {
            let p = MacAppPrefetch(hooks: .init(valid: { _ in s.valid }, constrained: { s.constrained },
                                                start: { _ in s.starts += 1; if !s.inFlight { s.inFlight = true; s.downloads += 1 } }))
            p.automaticTimer = false
            return p
        }
        var s = S(); var p = make(s)
        p.request(.libreoffice); p.request(.libreoffice)
        check("SR69", "two loads on an expensive network → one pending entry, nothing started", p.pendingApps == [.libreoffice] && s.starts == 0)
        s.constrained = false; p.tick()
        check("SR69b", "the network turns cheap with no further load → the install starts once", s.starts == 1 && s.downloads == 1 && p.pendingApps.isEmpty)
        p.tick()
        check("SR69c", "later passes start nothing more", s.starts == 1)
        s = S(); p = make(s)
        p.request(.libreoffice); p.request(.libreoffice)
        s.inFlight = true; s.downloads = 1       // an explicit conversion started the install (macapp_request)
        s.constrained = false; p.tick()
        check("SR69d", "a conversion while expensive, then cheap → the prefetch joins: one download", s.downloads == 1 && p.pendingApps.isEmpty)
        s = S(); p = make(s)
        p.request(.libreoffice)
        s.valid = true; p.tick()
        check("SR69e", "the app becomes valid → the pending entry is dropped, nothing starts", s.starts == 0 && p.pendingApps.isEmpty)
        s = S(); s.valid = true; p = make(s)
        p.request(.libreoffice)
        check("SR69f", "a valid app is never marked pending", p.pendingApps.isEmpty && s.starts == 0)
        // Round-3 point 2: a failed attempt is not retried by later ticks (either trigger).
        s = S(); p = make(s)
        p.request(.libreoffice)
        s.constrained = false; p.tick()                 // prefetch trigger: one attempt...
        s.inFlight = false                              // ...which fails (app still absent)
        p.tick(); p.tick()
        check("SR69g", "prefetch start, failure, two more ticks → one attempt only", s.starts == 1 && s.downloads == 1)
        s = S(); p = make(s)
        p.request(.libreoffice)                         // pending on an expensive network
        p.consume(.libreoffice)                         // a conversion's ensure started (and later failed)
        s.constrained = false; p.tick(); p.tick()
        check("SR69h", "conversion start consumes the pending entry → later ticks start nothing", s.starts == 0 && p.pendingApps.isEmpty)
    }

    // MARK: doctor (§33.6)

    func doctor() {
        print("\n— doctor")
        let skills: [(name: String, raw: String?)] = [("pdf", "[python, fonts, chromium@render]"), ("docx", "[python, fonts, libreoffice@render, pandoc@onuse]"),
                                                      ("video-edit", "[ffmpeg, fonts, python]")]
        let rows = R.rows(skills: skills, table: mac, usable: { $0 == "fonts" }, macAppValid: { _ in false })
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        check("SR70", "one row per distinct requirement, strongest scope", byID["python"]?.scope == .load && byID["fonts"]?.skills.count == 3
              && byID["chrome-headless-shell"]?.scope == .render, "\(rows.map { "\($0.id):\($0.scope)" })")
        check("SR71", "the macOS LibreOffice row is the app, installed on first use", byID["libreoffice"]?.kind == "app" && byID["libreoffice"]?.install == "installed on first use")
        ToolchainService.requirementSkillsForTesting = skills
        defer { ToolchainService.requirementSkillsForTesting = nil }
        let rep = ToolchainService.requirementDoctor(table: mac, usable: { $0 == "fonts" }, macAppValid: { _ in false })
        let mandatory = rep.missing.filter { !$0.firstUse }.map(\.name).sorted()
        check("SR72", "only load-scope rows are mandatory", mandatory == ["ffmpeg", "python"], "\(mandatory)")
        check("SR73", "first-use rows are never auto-installable",
              rep.missing.filter { $0.firstUse }.allSatisfy { !ToolchainService.autoInstallable($0) } && !rep.missing.filter { $0.firstUse }.isEmpty)
        // Linux ffmpeg with its tools present and the fonts pack missing: the
        // row names the missing component (round-2 point 1).
        ToolchainService.requirementSkillsForTesting = [("video-edit", "[ffmpeg, python]")]
        let comp = ToolchainService.requirementDoctor(table: linux, usable: { $0 == "python" }, macAppValid: { _ in false },
                                                      missingComponent: { $0 == "ffmpeg" ? "fonts" : nil })
        check("SR75", "a distro row missing only its fonts dependency is reported as the fonts pack",
              comp.missing.map(\.name) == ["fonts"] && comp.missing.first?.install == "briglia-toolchain install fonts", "\(comp.missing)")
        let gone = ToolchainService.requirementDoctor(table: linux, usable: { $0 == "python" }, macAppValid: { _ in false },
                                                      missingComponent: { _ in nil })
        check("SR76", "a genuinely missing ffprobe keeps the ffmpeg (Layer-1) row", gone.missing.map(\.name) == ["ffmpeg"], "\(gone.missing)")
        ToolchainService.requirementSkillsForTesting = skills
        let linuxRows = R.rows(skills: [("video-edit", "[ffmpeg, fonts, python]")], table: linux, usable: { _ in false }, macAppValid: { _ in false })
        check("SR74", "Linux ffmpeg is a distro row with the package-manager line", linuxRows.first { $0.id == "ffmpeg" }?.kind == "distro"
              && ["package manager", "apt-get install", "dnf install", "pacman -S"].contains { linuxRows.first { $0.id == "ffmpeg" }?.install.contains($0) == true },
              "\(linuxRows)")
    }

    // MARK: setup callers

    func setup() {
        print("\n— setup")
        #if os(macOS)
        let savedFormula = QuickSetupEnvironment.pythonFormulaNeeded
        QuickSetupEnvironment.pythonFormulaNeeded = { nil }
        defer { QuickSetupEnvironment.pythonFormulaNeeded = savedFormula }
        #endif
        func status(_ mandatory: [String], missing: [String]? = nil) -> ToolchainService.DesktopStatus {
            ToolchainService.DesktopStatus(doctorRan: true, missing: missing ?? mandatory, libreOffice: true, mandatoryMissing: mandatory)
        }
        let jobs = QuickSetupEnvironment.defaultToolchainJobs(status(["python"]))
        let py = jobs.filter { $0.command.contains("python-env") }
        check("SR80", "a missing python row schedules the python job exactly once", py.count == 1, jobs.map(\.label).joined(separator: ", "))
        check("SR81", "and no Homebrew job", !jobs.contains { $0.command.first?.hasSuffix("brew") == true }, jobs.map(\.label).joined(separator: ", "))
        let none = QuickSetupEnvironment.defaultToolchainJobs(status([], missing: ["chrome-headless-shell", "libreoffice", "pandoc"]))
        check("SR82", "only first-use rows missing → no setup job", none.isEmpty, none.map(\.label).joined(separator: ", "))
        let lin = QuickSetupEnvironment.linuxSystemJobs(status(["ffmpeg"]), manager: "apt-get", managerPath: "/usr/bin/apt-get", sudo: "/usr/bin/sudo", venv: nil)
        check("SR83", "a missing Linux ffmpeg row → the Layer-1 package job", lin.contains { $0.command.contains("ffmpeg") }, lin.map(\.label).joined(separator: ", "))
        let fontsOnly = QuickSetupEnvironment.defaultToolchainJobs(status(["fonts"]))
        let installFonts = fontsOnly.filter { $0.command.suffix(3) == ["toolchain", "install", "fonts"] }
        check("SR85", "a missing fonts component → one `briglia toolchain install fonts` job, no package manager",
              installFonts.count == 1 && !fontsOnly.contains { $0.command.contains { $0.hasSuffix("apt-get") || $0.hasSuffix("brew") } },
              fontsOnly.map(\.label).joined(separator: ", "))
        check("SR86", "a system LibreOffice is never a setup item (present or absent)", ToolchainService.desktopStatus().libreOffice)
        let entries = [ToolchainService.DoctorEntry(name: "python", kind: "pack", install: "", impact: ""),
                       ToolchainService.DoctorEntry(name: "libreoffice", kind: "app", install: "", impact: "", firstUse: true),
                       ToolchainService.DoctorEntry(name: "chrome-headless-shell", kind: "pack", install: "", impact: "", firstUse: true)]
        let bulk = ToolchainService.uniqueInstallTargets(entries.filter { ToolchainService.autoInstallable($0) }).map(\.name)
        let pythonPrivate = PackPinTable.compiled.platform.flatMap { PackPinTable.compiled.pin("python")?.platform($0) }?.provider == .private
        check("SR84", "the wizard's bulk list has the mandatory pack row only", bulk == (pythonPrivate ? ["python"] : []), "\(bulk)")
    }

    // MARK: shell variables

    func shell() {
        print("\n— shell")
        let savedBin = BashTools.toolchainBinaryForTesting, savedFonts = BashTools.fontsDirForTesting
        defer { BashTools.toolchainBinaryForTesting = savedBin; BashTools.fontsDirForTesting = savedFonts }
        var env = ["BRIGLIA_FONTS_DIR": "/stale"]
        BashTools.fontsDirForTesting = { nil }
        BashTools.applyToolchainEnv(&env)
        check("SR90", "BRIGLIA_BIN is the running program", env["BRIGLIA_BIN"] == PackInstaller.selfPath, env["BRIGLIA_BIN"] ?? "nil")
        check("SR91", "an inherited fonts variable is removed while the pack is not usable", env["BRIGLIA_FONTS_DIR"] == nil)
        BashTools.fontsDirForTesting = { "/fonts/g1" }
        BashTools.applyToolchainEnv(&env)
        check("SR92", "the fonts variable names the usable generation", env["BRIGLIA_FONTS_DIR"] == "/fonts/g1")
        check("SR93", "live: no fonts pack in this scratch store → no variable", BashTools.liveFontsDir() == nil)
        check("SR94", "the selftest process itself inherited a stale value (the control)", ProcessInfo.processInfo.environment["BRIGLIA_FONTS_DIR"] == "/stale/inherited/fonts")
    }

    // MARK: bundled skills

    func bundled() {
        print("\n— bundled")
        let want: [String: String] = [
            "pdf": "[python, fonts, chromium@render]",
            "docx": "[python, fonts, libreoffice@render, pandoc@onuse]",
            "pptx": "[python, fonts, libreoffice@render, pandoc@onuse]",
            "xlsx": "[python, libreoffice@onuse]",
            "video-edit": "[ffmpeg, fonts, python]",
        ]
        let skills = SkillsRegistry.bundledSkills()
        for (name, raw) in want.sorted(by: { $0.key < $1.key }) {
            let s = skills.first { $0.name == name }
            let d = R.declared(raw: s?.requiresRaw, table: mac)
            check("SR100-\(name)", "\(name) declares \(raw), well formed and known", s?.requiresRaw == raw && d.problems.isEmpty, "\(String(describing: s?.requiresRaw)) \(d.problems)")
        }
        check("SR101", "no bundled skill ships skills_doctor.py", skills.allSatisfy { !$0.assets.contains { $0.lastPathComponent == "skills_doctor.py" } })
    }
}
