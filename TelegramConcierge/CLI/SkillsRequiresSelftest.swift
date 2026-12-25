import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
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
    /// A real Python 3.11+ (without pypdfium2 in its own site) for the upgrade fixture SR118.
    @Option(name: .customLong("real-python"), help: .hidden) var realPython: String?

    static let linkName = "briglia-mw-skills-requires-selftest"

    func run() throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard adaCLIVersion.hasSuffix("-dev") else { print("✖ development build required"); throw ExitCode(1) }
        guard child else { try Self.reexecIsolated(only: only, realPython: realPython); return }
        SelftestChild.watchParent()
        let h = SkillsRequiresHarness(only: only)
        h.realPython = realPython
        let done = DispatchSemaphore(value: 0)
        Task.detached { await h.runAll(); done.signal() }
        done.wait()
        if h.failures > 0 {
            print("\n\(h.failures) of \(h.total) requirement check(s) FAILED")
            throw ExitCode(1)
        }
        print("\nAll \(h.total) requirement checks passed")
    }

    static func reexecIsolated(only: String?, realPython: String?) throws {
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
        SelftestBundle.linkBeside(linked, source: source)
        var args = ["__skills-requires-selftest", "--child"]
        if let only { args += ["--only", only] }
        if let realPython { args += ["--real-python", realPython] }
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
    var realPython: String?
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
        if wants("entry") { await entry(); await providerCount(); await upgradeFixture() }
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
        let w = FakeRequirementWorld()
        let fake = w.env(table: touch)
        Task.detached { [touch] in line = await R.prepareLive(rawRequires: "[python, fonts]", table: touch, env: fake); sem.signal() }
        sem.wait()
        check("SR25", "Ubuntu Touch: the layer is inert (no line, nothing asked of the owner)", line == nil && w.requests.isEmpty && w.prefetches == 0)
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
        // Every case must resolve to a pack this build offers (a requirement that is
        // "not offered" here proves nothing about @onuse).
        w = FakeRequirementWorld()
        let onMac = reqs("[ripgrep@onuse, chromium@onuse]", mac), onLinux = reqs("[ffmpeg@onuse, ripgrep@onuse]", linux)
        let packs = (onMac + onLinux).allSatisfy { if case .pack = $0.target { return true }; return false }
        line = await R.prepare(onMac, env: w.env(table: mac))
        let line2 = await R.prepare(onLinux, env: w.env(table: linux))
        check("SR40", "@onuse (four packs that are offered and not usable) → no request and no line",
              packs && line == nil && line2 == nil && w.requests.isEmpty && w.statusCalls == 0,
              "packs \(packs) line \(line ?? "nil") \(line2 ?? "nil") requests \(w.requests.map { $0.0 })")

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
        await prefetchUnit()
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

    /// The deferred prefetch itself (§33.3 item 4; implementation review r1, point 2).
    func prefetchUnit() async {
        // A stand-in install owner: attempts, a running install, a cheap/expensive network.
        final class Owner: @unchecked Sendable {
            let lock = NSLock()
            var valid = false, constrained = true, running = false, attempts = 0, announcements = 0
            /// Runs once, inside the next stamp read (a load arriving mid-pass).
            var duringStampRead: (@Sendable () async -> Void)?
            func takeHook() -> (@Sendable () async -> Void)? { lock.lock(); defer { lock.unlock() }; let h = duringStampRead; duringStampRead = nil; return h }
            /// Runs once, after the next stamp read computed its answer (the caller resumes later).
            var afterStampRead: (@Sendable () async -> Void)?
            func takeAfter() -> (@Sendable () async -> Void)? { lock.lock(); defer { lock.unlock() }; let h = afterStampRead; afterStampRead = nil; return h }
            func startAttempt() { lock.lock(); attempts += 1; announcements += 1; running = true; lock.unlock() }
            func finish(valid v: Bool) { lock.lock(); running = false; valid = v; lock.unlock() }
        }
        func make(_ o: Owner) -> MacAppPrefetch {
            let p = MacAppPrefetch(hooks: .init(
                valid: { _ in o.lock.lock(); defer { o.lock.unlock() }; return o.valid },
                constrained: { o.lock.lock(); defer { o.lock.unlock() }; return o.constrained },
                stamp: { _ in
                    if let h = o.takeHook() { await h() }
                    let answer: Int? = { o.lock.lock(); defer { o.lock.unlock() }; return o.running ? nil : o.attempts }()
                    if let h = o.takeAfter() { await h() }
                    return answer
                },
                startIfNoAttempt: { _, stamp in
                    o.lock.lock()
                    guard !o.running, o.attempts == stamp else { o.lock.unlock(); return false }
                    o.lock.unlock()
                    o.startAttempt()
                    return true
                }))
            p.automaticTimer = false
            return p
        }
        var o = Owner(); var p = make(o)
        await p.request(.libreoffice); await p.request(.libreoffice)
        check("SR69", "two loads on an expensive network → one pending request, nothing started", p.pendingApps == [.libreoffice] && o.attempts == 0)
        o.constrained = false; await p.tick()
        check("SR69b", "the network turns cheap with no further load → one attempt, one announcement", o.attempts == 1 && o.announcements == 1 && p.pendingApps.isEmpty)
        o.finish(valid: false); await p.tick(); await p.tick()
        check("SR69c", "that attempt fails; two more ticks start nothing", o.attempts == 1 && o.announcements == 1)
        // Conversion first, then a load while it runs, then the conversion fails.
        o = Owner(); p = make(o)
        o.startAttempt()                                  // an explicit conversion's install
        await p.request(.libreoffice)                     // a docx load meanwhile
        o.finish(valid: false)
        o.constrained = false; await p.tick(); await p.tick()
        check("SR69d", "conversion started, load, conversion failed, cheap ticks → still one attempt", o.attempts == 1 && p.pendingApps.isEmpty)
        // Load first (pending), then a conversion starts and fails, then the network turns cheap.
        o = Owner(); p = make(o)
        await p.request(.libreoffice)
        o.startAttempt(); o.finish(valid: false)
        o.constrained = false; await p.tick(); await p.tick()
        check("SR69e", "load, conversion started and failed, cheap ticks → still one attempt", o.attempts == 1 && p.pendingApps.isEmpty)
        // Load (stamp 0), a conversion starts and fails, a FRESH load (stamp 1) before any tick: the fresh request survives.
        o = Owner(); p = make(o)
        await p.request(.libreoffice)
        o.startAttempt(); o.finish(valid: false)
        await p.request(.libreoffice)
        check("SR69i", "a fresh load after the failed attempt stays pending on the expensive network", p.pendingApps == [.libreoffice] && o.attempts == 1)
        o.constrained = false; await p.tick(); await p.tick()
        check("SR69j", "the next cheap tick starts exactly one new attempt (one announcement)", o.attempts == 2 && o.announcements == 2 && p.pendingApps.isEmpty)
        // A pass that processes stamp 0 while a fresh load records stamp 1 removes only its own entry.
        o = Owner(); p = make(o)
        await p.request(.libreoffice)
        o.startAttempt(); o.finish(valid: false)
        let fresh = p
        o.duringStampRead = { await fresh.register(.libreoffice) }
        await p.tick()
        check("SR69k", "a pass on stamp 0 keeps the fresh load's entry (stamp 1)", p.pendingApps == [.libreoffice] && o.attempts == 1)
        o.constrained = false; await p.tick()
        check("SR69l", "…which the next cheap tick serves with one attempt", o.attempts == 2 && p.pendingApps.isEmpty)
        // Load A reads "an install runs" (nil); before A resumes, that install fails and load B records stamp 1.
        o = Owner(); p = make(o)
        o.startAttempt()                                  // an explicit conversion's install
        let b = p
        o.afterStampRead = { o.finish(valid: false); await b.register(.libreoffice) }
        await p.register(.libreoffice)                    // load A
        check("SR69m", "a load served by a running install leaves a newer load's entry alone", p.pendingApps == [.libreoffice] && o.attempts == 1)
        o.constrained = false; await p.tick()
        check("SR69n", "…which the next cheap tick serves with one new attempt", o.attempts == 2 && p.pendingApps.isEmpty)
        // A stale tick decision cannot start a second attempt: the owner checks the stamp itself.
        o = Owner(); p = make(o)
        await p.request(.libreoffice)
        o.startAttempt(); o.finish(valid: false)          // between the snapshot and the start
        let started = await p.hooks.startIfNoAttempt(.libreoffice, 0)
        check("SR69f", "the owner refuses a start whose stamp is stale", !started && o.attempts == 1)
        o = Owner(); p = make(o)
        await p.request(.libreoffice)
        o.valid = true; await p.tick()
        check("SR69g", "the app becomes valid → the pending request is dropped, nothing starts", o.attempts == 0 && p.pendingApps.isEmpty)
        o = Owner(); o.valid = true; p = make(o)
        await p.request(.libreoffice)
        check("SR69h", "a valid app is never marked pending", p.pendingApps.isEmpty && o.attempts == 0)
    }

    // MARK: the executor's result and the shells (§33.3, §33.4; implementation review r1, point 7)

    func entry() async {
        print("\n— entry")
        let w = FakeRequirementWorld()
        w.usable = ["python", "fonts", "chrome-headless-shell"]
        guard let skill = SkillsRegistry.skill(named: "pdf") else { check("SR110", "the bundled pdf skill is found", false); return }
        let base = ToolExecutor.skillBody(skill)
        let ready = await ToolExecutor.loadSkillOutput(name: "pdf", table: mac, env: w.env(table: mac))
        check("SR110", "the skill tool's result is byte-identical when everything is usable, and nothing is asked",
              ready == base && w.requests.isEmpty && w.statusCalls == 0)
        let x = FakeRequirementWorld()
        x.usable = ["fonts", "chrome-headless-shell"]
        x.firstAnswer["python"] = PackOwner.Answer(state: .installing, pack: "python", startedNow: true)
        x.script["python"] = [PackOwner.Answer(state: .ready, pack: "python")]
        let one = await ToolExecutor.loadSkillOutput(name: "pdf", table: mac, env: x.env(table: mac))
        let first = one.components(separatedBy: "\n").first ?? ""
        check("SR111", "one install → exactly one line before the unchanged result (no blank line)",
              first.hasPrefix("Briglia: installed ") && one == first + "\n" + base, String(one.prefix(200)))
        let c = FakeRequirementWorld()
        c.firstAnswer["ffmpeg"] = PackOwner.Answer(state: .installing, pack: "ffmpeg", startedNow: true)
        c.script["ffmpeg"] = [PackOwner.Answer(state: .ready, pack: "ffmpeg")]
        var env = c.env(table: linux)
        env.missingComponents = { $0 == "ffmpeg" ? ["fonts"] : [] }
        let comp = await R.prepare(reqs("[ffmpeg]", linux), env: env)
        check("SR112", "the clause names what was installed (the fonts), not the system's ffmpeg",
              comp?.contains(linux.pin("fonts")?.names["en"] ?? "fonts") == true && comp?.contains(linux.pin("ffmpeg")?.names["en"] ?? "?") == false, comp ?? "nil")
        let shellEnv = (try? BackgroundProcessRegistry.shellEnvironmentForSelftest()) ?? [:]
        check("SR113", "the real shell builder (main agent, subagents, watchers) exports BRIGLIA_BIN",
              shellEnv["BRIGLIA_BIN"] == PackInstaller.selfPath, shellEnv["BRIGLIA_BIN"] ?? "nil")
        check("SR114", "the real shell builder drops the stale inherited fonts variable (no fonts pack here)",
              shellEnv["BRIGLIA_FONTS_DIR"] == nil && ProcessInfo.processInfo.environment["BRIGLIA_FONTS_DIR"] != nil)
        profileRouting()
    }

    /// A non-default profile end to end (§33.4): `__html-pdf` started the way
    /// a skill script starts it ("$BRIGLIA_BIN", BRIGLIA_PROFILE inherited)
    /// asks THAT profile's assistant socket, never the default one.
    func profileRouting() {
        let fm = FileManager.default
        let root = "/tmp/srp-" + String(UUID().uuidString.prefix(8))      // short: socket paths are limited
        defer { try? fm.removeItem(atPath: root) }
        var env: [String: String] = ["HOME": root + "/h", "CFFIXED_USER_HOME": root + "/h", "XDG_CONFIG_HOME": root + "/c", "XDG_DATA_HOME": root + "/d",
                                     "TMPDIR": root + "/t/", "PATH": "/usr/bin:/bin", "BRIGLIA_EXPERIMENTAL_PROFILES": "1",
                                     "BRIGLIA_TEST_ADD_ONLY": "1"]
        for d in ["h", "c", "d", "t"] { try? fm.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true) }
        // A real extra assistant, made the way a person makes one.
        let add = Process()
        add.executableURL = URL(fileURLWithPath: PackInstaller.selfPath)
        add.arguments = ["profiles", "add", "work", "--name", "Work", "--home", root + "/h/w"]
        add.environment = env
        add.standardOutput = FileHandle.nullDevice
        add.standardError = FileHandle.nullDevice
        try? add.run()
        add.waitUntilExit()
        guard add.terminationStatus == 0 else { check("SETUP-SR115", "profiles add work", false, "exit \(add.terminationStatus)"); return }
        let workSock = AssistantProfile.extraDataRoot("work", environment: env).appendingPathComponent("app-chat.sock").path
        let defaultSock = root + "/d/briglia/app-chat.sock"
        final class Counter: @unchecked Sendable { let lock = NSLock(); var hits: [String: Int] = [:] }
        let counter = Counter()
        var fds: [Int32] = []
        for path in [workSock, defaultSock] {
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            unlink(path)
            #if canImport(Glibc)
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            #else
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            #endif
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = path.utf8CString
            guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { check("SETUP-SR115", "socket path fits", false, path); return }
            withUnsafeMutableBytes(of: &addr.sun_path) { dst in bytes.withUnsafeBytes { dst.copyBytes(from: $0) } }
            let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
            guard ok, listen(fd, 4) == 0 else { check("SETUP-SR115", "listener on \(path)", false); return }
            fds.append(fd)
            Thread.detachNewThread {
                while true {
                    let c = accept(fd, nil, nil)
                    if c < 0 { return }
                    counter.lock.lock(); counter.hits[path, default: 0] += 1; counter.lock.unlock()
                    close(c)
                }
            }
        }
        defer { for fd in fds { close(fd) } }
        let html = root + "/t/p.html"
        try? Data("<!doctype html><meta charset=utf-8><p>profile</p>".utf8).write(to: URL(fileURLWithPath: html))
        func run(profile: String?) -> Int32 {
            var e = env
            if let profile { e["BRIGLIA_PROFILE"] = profile }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: PackInstaller.selfPath)
            p.arguments = ["__html-pdf", html, root + "/t/o-\(profile ?? "default").pdf"]
            p.environment = e
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }
        _ = run(profile: "work")
        Thread.sleep(forTimeInterval: 0.3)
        counter.lock.lock(); let afterWork = counter.hits; counter.lock.unlock()
        _ = run(profile: nil)
        Thread.sleep(forTimeInterval: 0.3)
        counter.lock.lock(); let afterDefault = counter.hits; counter.lock.unlock()
        check("SR115", "BRIGLIA_PROFILE=work: __html-pdf asks the work assistant's socket only",
              (afterWork[workSock] ?? 0) >= 1 && (afterWork[defaultSock] ?? 0) == 0, "\(afterWork)")
        check("SR116", "without it: the default assistant's socket only",
              (afterDefault[defaultSock] ?? 0) >= 1 && (afterDefault[workSock] ?? 0) == (afterWork[workSock] ?? 0), "\(afterDefault)")
        env.removeAll()
    }

    /// §33.10 "zero provider requests (counting fake)": the active provider
    /// is a counting listener (this child runs with private folders), every
    /// bundled skill is loaded through the executor in several requirement
    /// states, and the listener sees nothing; then one request to the
    /// configured endpoint proves the listener is what a model request reaches.
    func providerCount() async {
        print("\n— provider")
        guard let canary = try? LoopbackCanary() else { check("SETUP-SR117", "a counting listener", false); return }
        defer { canary.stop() }
        do {
            try ProviderProfiles.saveProfile(.local, apiKey: nil, baseURL: canary.origin + "/v1", model: "counting-fake",
                                             effort: nil, textOnly: true)
            try ProviderProfiles.activate(.local)
        } catch { check("SETUP-SR117", "the counting provider is the active provider", false, "\(error)"); return }
        let endpoint = ProviderProfiles.activeProfile().flatMap { ProviderProfiles.configuredEndpoint($0) }
        let names = SkillsRegistry.bundledSkills().map(\.name)
        for table in [mac, linux] {
            for name in names {
                let ready = FakeRequirementWorld()
                ready.usable = ["python", "fonts", "chrome-headless-shell", "ffmpeg", "pandoc", "ripgrep"]
                ready.macValid = true
                _ = await ToolExecutor.loadSkillOutput(name: name, table: table, env: ready.env(table: table))
                let installing = FakeRequirementWorld()
                for pack in ["python", "fonts", "ffmpeg", "chrome-headless-shell"] {
                    installing.firstAnswer[pack] = PackOwner.Answer(state: .installing, pack: pack, startedNow: true)
                    installing.script[pack] = [PackOwner.Answer(state: .ready, pack: pack)]
                }
                _ = await ToolExecutor.loadSkillOutput(name: name, table: table, env: installing.env(table: table))
            }
        }
        Thread.sleep(forTimeInterval: 0.3)
        let during = canary.counts
        // Positive control: what a model request to the active provider reaches.
        var request = URLRequest(url: URL(string: (endpoint ?? "http://invalid.invalid") + "/chat/completions")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 5
        _ = try? await URLSession(configuration: .ephemeral).data(for: request)
        Thread.sleep(forTimeInterval: 0.3)
        let after = canary.counts
        check("SR117", "zero provider requests while \(names.count) bundled skills load (counting provider active; control request reaches it)",
              endpoint == canary.origin + "/v1" && names.count >= 5 && during.tcpAccepts == 0 && during.udpPackets == 0
              && after.tcpAccepts == 1 && after.requests.first?.hasPrefix("POST /v1/chat/completions") == true,
              "endpoint \(endpoint ?? "nil"); during \(during); after \(after)")
    }

    /// §33.10 upgrade fixture: a verified venv of an earlier release (a real
    /// venv without pypdfium2) and no python pack. The real `briglia-python`
    /// launcher serves that venv, and a skill script run through it prints
    /// the bridge-interval line (§33.5 item 7).
    func upgradeFixture() async {
        print("\n— upgrade fixture")
        guard let real = realPython else {
            print("· SR118 not run: no --real-python given")
            return
        }
        let fm = FileManager.default
        let work = StoragePaths.dataRoot.appendingPathComponent("sr118-" + UUID().uuidString.prefix(8), isDirectory: true)   // private storage (this child's folders)
        defer { try? fm.removeItem(at: work) }
        do {
            // The venv of an earlier release, recorded as verified (as §9 item 3 finds it).
            let dir = RuntimePaths.versions(.python).appendingPathComponent("t1", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let venv = Process()
            venv.executableURL = URL(fileURLWithPath: real)
            venv.arguments = ["-I", "-m", "venv", "--without-pip", dir.appendingPathComponent("env").path]
            venv.environment = ["PATH": "/usr/bin:/bin"]
            try venv.run(); venv.waitUntilExit()
            guard venv.terminationStatus == 0 else { check("SETUP-SR118", "a real venv", false, "exit \(venv.terminationStatus)"); return }
            let cfg = dir.appendingPathComponent("env/pyvenv.cfg")
            let link = dir.appendingPathComponent("env/bin/python").path
            let resolved = URL(fileURLWithPath: link).resolvingSymlinksInPath().path
            let id = PythonRuntime.fileIdentity(resolved) ?? ""
            let rec = RuntimeRecord(triple: "test", version: "lock1", archiveSHA256: "x", binarySHA256: RuntimeFS.sha256(file: cfg) ?? "",
                                    directory: "v/t1", installedAt: Date(),
                                    extra: ["pythonLink": RuntimeFS.readLink(URL(fileURLWithPath: link)) ?? link, "base": real, "baseResolved": resolved, "interpreterResolved": resolved,
                                            "baseIdentity": id, "interpreterIdentity": id])
            try RuntimeFS.writeJSON(RuntimeReceipt(records: [rec], verified: "v/t1"), RuntimePaths.receipt(.python))
            try fm.createSymbolicLink(atPath: RuntimePaths.current(.python).path, withDestinationPath: "v/t1")
            // The real launcher, as Briglia writes it.
            let bin = work.appendingPathComponent("bin", isDirectory: true)
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            let text = PackLaunchers.packLauncher(binary: PackInstaller.selfPath, pack: PythonPack.id, command: PythonPack.command,
                                                  profile: "default", pins: PackPinTable.compiled.digest)
            let wrote = PackLaunchers.write(text, name: PythonPack.command, in: bin)
            guard wrote == .written else { check("SETUP-SR118", "the launcher", false, "\(wrote)"); return }
            guard let pdfSkill = SkillsRegistry.skill(named: "pdf")?.directoryURL else { check("SETUP-SR118", "the pdf skill folder", false); return }
            let pdf = work.appendingPathComponent("one.pdf")
            try Data("%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n".utf8).write(to: pdf)
            func run(_ args: [String]) -> (Int32, String, String) {
                let p = Process()
                p.executableURL = bin.appendingPathComponent(PythonPack.command)
                p.arguments = args
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = bin.path + ":/usr/bin:/bin"
                p.environment = env
                let out = Pipe(), err = Pipe()
                p.standardOutput = out; p.standardError = err
                do { try p.run() } catch { return (-1, "", "\(error)") }
                let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
            }
            let (_, prefix, _) = run(["-c", "import sys; print(sys.prefix)"])
            let served = prefix.trimmingCharacters(in: .whitespacesAndNewlines) == dir.appendingPathComponent("env").resolvingSymlinksInPath().path
                || prefix.trimmingCharacters(in: .whitespacesAndNewlines) == dir.appendingPathComponent("env").path
            for script in ["render_pdf_pages.py", "audit_pdf.py"] {
                let args = [pdfSkill.appendingPathComponent(script).path, pdf.path] + (script == "audit_pdf.py" ? [] : ["--out-dir", work.appendingPathComponent("o").path])
                let (rc, _, err) = run(args)
                check(script == "render_pdf_pages.py" ? "SR118" : "SR119",
                      "upgrade fixture: briglia-python serves the earlier release's venv; \(script) prints the bridge-interval line, exit 1, no traceback",
                      served && rc == 1 && err.contains("briglia-toolchain wait python") && !err.contains("Traceback"),
                      "served \(served) (\(prefix.prefix(200))) rc \(rc) err \(err.suffix(300))")
            }
            // The skill load in that same interval: the production usability
            // check (the legacy venv is not the python pack), a recording owner
            // held at "installing" while the launcher serves a script, then released.
            final class Held: @unchecked Sendable {
                let lock = NSLock()
                var requests: [(String, PackOwner.Origin)] = []
                var released = false, loadReturned = false
                var scriptDuringHold: (Int32, String)?
                var loadPendingDuringScript = false
            }
            let held = Held()
            var env = SkillRequirements.Env.live(table: PackPinTable.compiled)
            env.request = { p, o in
                held.lock.lock(); held.requests.append((p, o)); held.lock.unlock()
                return PackOwner.Answer(state: .installing, pack: p, startedNow: true)
            }
            env.status = { p in
                held.lock.lock(); defer { held.lock.unlock() }
                return PackOwner.Answer(state: held.released ? .ready : .installing, pack: p)
            }
            env.macAppValid = { _ in true }
            env.macAppPrefetch = { _ in }
            env.poll = 0.1
            env.deadline = 30
            let auditArgs = [pdfSkill.appendingPathComponent("audit_pdf.py").path, pdf.path]
            Thread.detachNewThread {
                let end = Date().addingTimeInterval(10)
                while Date() < end {
                    held.lock.lock(); let asked = held.requests.contains { $0.0 == PythonPack.id }; held.lock.unlock()
                    if asked { break }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                let (rc, _, err) = run(auditArgs)
                held.lock.lock()
                held.scriptDuringHold = (rc, err)
                held.loadPendingDuringScript = !held.loadReturned
                held.released = true
                held.lock.unlock()
            }
            let out = await ToolExecutor.loadSkillOutput(name: "pdf", table: PackPinTable.compiled, env: env)
            held.lock.lock(); held.loadReturned = true; let h = (held.requests, held.scriptDuringHold, held.loadPendingDuringScript); held.lock.unlock()
            let body = SkillsRegistry.skill(named: "pdf").map(ToolExecutor.skillBody) ?? "?"
            let first = out.components(separatedBy: "\n").first ?? ""
            let pythonName = PackPinTable.compiled.pin(PythonPack.id)?.names["en"] ?? "Python"
            check("SR120", "bridge interval: the pdf skill load asks for the python pack (the legacy venv does not satisfy it) and waits while briglia-python serves a script from that venv",
                  h.0.contains { $0.0 == PythonPack.id && $0.1 == .explicit } && h.2 && h.1?.0 == 1 && h.1?.1.contains("briglia-toolchain wait python") == true,
                  "requests \(h.0.map { "\($0.0):\($0.1)" }) pending \(h.2) script \(String(describing: h.1).suffix(200))")
            check("SR121", "…and once the pack is ready the load completes: one line naming it, then the unchanged skill",
                  first.hasPrefix("Briglia: ") && first.contains("installed \(pythonName)") && out == first + "\n" + body, String(out.prefix(300)))
        } catch { check("SETUP-SR118", "the upgrade fixture", false, "\(error)") }
    }

    // MARK: doctor (§33.6)

    func doctor() {
        print("\n— doctor")
        // `briglia doctor` writes nothing: its skill lines must not create the
        // user skills folder (an old Ada install would gain a new config root
        // and `briglia migrate` would then refuse).
        do {
            let fm = FileManager.default
            let dir = SkillsRegistry.skillsDirectoryURL()
            if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true { try? fm.removeItem(at: dir) }
            if fm.fileExists(atPath: dir.path) {
                print("✖ SETUP-SR122: the scratch skills folder \(dir.path) is not empty")
            } else {
                _ = SkillRequirementsDoctor.lines()
                check("SR122", "the doctor's skill lines create no skills folder", !fm.fileExists(atPath: dir.path), dir.path)
            }
        }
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
        let apt = R.rows(skills: [("video-edit", "[ffmpeg, fonts, python]")], table: linux, usable: { _ in false }, macAppValid: { _ in false }, manager: "apt-get")
        let none = R.rows(skills: [("video-edit", "[ffmpeg, fonts, python]")], table: linux, usable: { _ in false }, macAppValid: { _ in false }, manager: nil)
        check("SR74", "Linux ffmpeg is a distro row: the exact apt-get line, or the generic package-manager text without a manager",
              apt.first { $0.id == "ffmpeg" }?.kind == "distro" && apt.first { $0.id == "ffmpeg" }?.install.contains("sudo apt-get install -y ffmpeg") == true
                && none.first { $0.id == "ffmpeg" }?.install.contains("package manager") == true, "\(apt) / \(none)")
        // The Linux LibreOffice pack row (coordinator, after the M5b merge):
        // first use, ready, or installed but missing system libraries; never
        // the distribution's LibreOffice package.
        ToolchainService.requirementSkillsForTesting = [("docx", "[python, libreoffice@render]")]
        func office(installed: Bool, libs: [String]) -> (present: [ToolchainService.DoctorEntry], missing: [ToolchainService.DoctorEntry]) {
            ToolchainService.requirementDoctor(table: linux, usable: { $0 == "python" || (installed && $0 == OfficePack.id) },
                                               macAppValid: { _ in false }, missingComponent: { _ in nil },
                                               officeLibrariesMissing: { libs }, packageManager: { "apt-get" })
        }
        let first = office(installed: false, libs: []), ready = office(installed: true, libs: [])
        let lacking = office(installed: true, libs: ["libcups.so.2"]), firstLacking = office(installed: false, libs: ["libcups.so.2"])
        let lo = { (r: (present: [ToolchainService.DoctorEntry], missing: [ToolchainService.DoctorEntry])) in r.missing.first { $0.name == OfficePack.id } }
        let all = [first, ready, lacking, firstLacking].flatMap { $0.present + $0.missing }
        let distro = all.contains { $0.install.range(of: #"install( -y)? libreoffice\b"#, options: .regularExpression) != nil
                                    || ($0.state ?? "").contains("install -y libreoffice") }
        check("SR77", "Linux LibreOffice pack row: installs on first use / ready / installed but missing system libraries (the exact library line), never the distro package",
              lo(first)?.firstUse == true && lo(first)?.state == nil
                && ready.present.contains { $0.name == OfficePack.id } && lo(ready) == nil
                && lo(lacking)?.state?.contains("missing system libraries (libcups.so.2)") == true && lo(lacking)?.state?.contains("sudo apt-get install -y libcups2") == true
                && lo(lacking)?.firstUse == true && !lacking.present.contains { $0.name == OfficePack.id }
                && lo(firstLacking)?.state == nil && lo(firstLacking)?.impact.contains("will also need system libraries") == true
                && !distro
                // The display name follows this host's pins (on a Mac LibreOffice is the app, not a pack).
                && (PackPinTable.compiled.platform == .macosArm64 || ToolchainService.displayName(for: lo(first)!) != "libreoffice"),
              "\(lo(first).map { "\($0)" } ?? "nil") | \(lo(lacking).map { "\($0)" } ?? "nil")")
        ToolchainService.requirementSkillsForTesting = skills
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
