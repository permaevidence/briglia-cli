import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The user's Python environment (toolchain M2b, owner msg 9152/9153)
//
// The python pack is shared and read-only. To let the agent and the user
// `pip install` without a venv step, each profile owns ONE environment:
//
//   <dataRoot>/runtime/python-user/
//     v/e<N>/            a venv made by a pack generation's interpreter with
//                        `-m venv --system-site-packages --without-pip`: the
//                        pack's locked packages stay visible, pip itself comes
//                        from the pack and installs into the venv
//     v/e<N>/.briglia-env.json   written last: the env is complete
//     v/e<N>.use         shared flock of every run in that env (inherited)
//     current            link → v/e<N>, switched by rename
//     .lock              creation and rebuild
//     state.json         the last rebuild failure (back-off, notice once)
//
// `python3`, `python`, `pip`, `pip3` and `briglia-python` run this env;
// Briglia's own skill scripts run the bare pack (`isBrigliaSkillRun`). Every
// env is recorded in the store's derived/ BEFORE it is made, with its base
// generation, so that generation is never classified old while it exists.
// A new python generation rebuilds the env in the background (the
// assistant), reinstalling what the user installed; the old env serves until
// the new one is complete.

/// An flock on a lock file inside the profile's data root (the store's
/// PackFlock only opens files inside the pack store). `inheritable` leaves it
/// open across exec (a launcher run holds its env's use lock).
final class UserEnvLock {
    private(set) var fd: Int32
    private init(fd: Int32) { self.fd = fd }
    func release() { if fd >= 0 { close(fd); fd = -1 } }
    deinit { release() }

    static func take(_ url: URL, exclusive: Bool, timeout: TimeInterval = 0, inheritable: Bool = false) -> UserEnvLock? {
        guard (try? RuntimeFS.ensureDir(url.deletingLastPathComponent())) != nil, (try? RuntimeFS.contain(url)) != nil else { return nil }
        var flags = O_CREAT | O_RDWR | O_NOFOLLOW
        if !inheritable { flags |= O_CLOEXEC }
        let fd = open(url.path, flags, 0o600)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { close(fd); return nil }
        let op = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, op) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else { close(fd); return nil }
            usleep(20_000)
        }
        return UserEnvLock(fd: fd)
    }
}

enum PythonUserEnv {
    /// Launcher names that run the user env, besides `briglia-python`.
    static let aliases = ["python3", "python", "pip", "pip3"]
    static func isPip(_ command: String) -> Bool { command == "pip" || command == "pip3" }
    static func runsUserEnv(_ command: String) -> Bool { command == PythonPack.command || aliases.contains(command) }

    static let completeName = ".briglia-env.json"

    /// JSON of the env's own records (ISO 8601 dates, sorted keys).
    enum coding {
        static var encoder: JSONEncoder {
            let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e
        }
        static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    }
    static let venvDeadline: TimeInterval = 120
    static let pipDeadline: TimeInterval = 1800
    /// A failed rebuild for the same Python is retried after this (or by
    /// `briglia-toolchain python-env rebuild`).
    static let failureHoldSeconds: TimeInterval = 6 * 3600

    nonisolated(unsafe) static var rootOverride: URL?
    static var root: URL { rootOverride ?? RuntimePaths.runtimeRoot.appendingPathComponent("python-user", isDirectory: true) }
    static var versionsDir: URL { root.appendingPathComponent("v", isDirectory: true) }
    static var currentLink: URL { root.appendingPathComponent("current") }
    static var lockFile: URL { root.appendingPathComponent(".lock") }
    static var stateFile: URL { root.appendingPathComponent("state.json") }
    /// Shared by every package change (pip), exclusive during a rebuild.
    static var changeLockFile: URL { root.appendingPathComponent(".change.lock") }
    /// The agent's PATH entry for console scripts installed with pip.
    static var currentBin: URL { currentLink.appendingPathComponent("bin", isDirectory: true) }
    static func envDir(_ id: String) -> URL { versionsDir.appendingPathComponent(id, isDirectory: true) }
    static func useFile(_ id: String) -> URL { versionsDir.appendingPathComponent("\(id).use") }

    /// The completion record: small and fixed in size (round 4, R1); what
    /// grows with the user's packages lives in `EnvState`.
    struct Info: Codable, Equatable {
        var id: String
        var base: PackGenRef
        var createdAt: Date
        /// The environment this one was rebuilt from.
        var from: String?
    }

    /// `v/e<N>/.briglia-env-state.json`, beside the completion record. An
    /// unreadable state only disables late changes and the "missing" line;
    /// it never makes the environment incomplete.
    struct EnvState: Codable, Equatable {
        /// Packages a rebuild could not reinstall and that the user accepted
        /// to lose (named in a notice; shown by status).
        var missing: [String]?
        /// Per previous environment still kept (this one's predecessor and,
        /// carried over, theirs): the last handled requirement line per
        /// project. A change that bypassed the launcher and ended after a
        /// switch shows there as a difference and is applied here.
        var sources: [String: [String: String]]?
    }
    static let stateName = ".briglia-env-state.json"
    /// The state file's limit (a test lowers it).
    nonisolated(unsafe) static var stateMaxBytes = 32 * 1024 * 1024

    static func envState(_ id: String) -> EnvState? {
        guard validID(id) else { return nil }
        let f = envDir(id).appendingPathComponent(stateName)
        if RuntimeFS.kind(f.path) == .absent { return EnvState() }
        guard let data = FileManager.default.contents(atPath: f.path), data.count <= stateMaxBytes else { return nil }
        return try? coding.decoder.decode(EnvState.self, from: data)
    }

    static func writeState(_ id: String, _ st: EnvState) throws {
        let data = try coding.encoder.encode(st)
        guard data.count <= stateMaxBytes else { throw RuntimeError("the record of your Python environment's packages is too large") }
        try PrivateStorage.writeAtomically(data, to: envDir(id).appendingPathComponent(stateName), mode: 0o600)
    }

    struct Env: Equatable {
        var id: String
        var dir: URL
        var info: Info
        var python: String { dir.appendingPathComponent("bin/python").path }
    }

    static func validID(_ s: String) -> Bool {
        s.count >= 2 && s.count <= 12 && s.hasPrefix("e") && s.dropFirst().allSatisfy { ("0"..."9").contains($0) }
    }

    static func info(_ id: String) -> Info? {
        guard validID(id) else { return nil }
        let f = envDir(id).appendingPathComponent(completeName)
        guard let data = FileManager.default.contents(atPath: f.path), data.count < 1024 * 1024,
              let i = try? coding.decoder.decode(Info.self, from: data), i.id == id, i.base.pack == PythonPack.id else { return nil }
        return i
    }

    /// The id `current` names (complete or not).
    static func currentID() -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        let n = readlink(currentLink.path, &buf, buf.count - 1)
        guard n > 0 else { return nil }
        let target = String(decoding: buf[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard target.hasPrefix("v/"), validID(String(target.dropFirst(2))) else { return nil }
        return String(target.dropFirst(2))
    }

    /// The env `current` names, when it is complete.
    static func current() -> Env? {
        guard let id = currentID(), let i = info(id) else { return nil }
        return Env(id: id, dir: envDir(id), info: i)
    }

    static func ids() -> [String] {
        PackFS.namesAnywhere(versionsDir).filter(validID).sorted { (Int($0.dropFirst()) ?? 0) < (Int($1.dropFirst()) ?? 0) }
    }

    static func nextID() -> String { "e\((ids().compactMap { Int($0.dropFirst()) }.max() ?? 0) + 1)" }

    // MARK: what the user installed

    /// `site-packages` of an env (one `lib/python3.*`).
    static func sitePackages(_ dir: URL) -> URL? {
        let lib = dir.appendingPathComponent("lib", isDirectory: true)
        for n in PackFS.namesAnywhere(lib) where n.hasPrefix("python3.") {
            let sp = lib.appendingPathComponent(n).appendingPathComponent("site-packages", isDirectory: true)
            if RuntimeFS.kind(sp.path) == .directory { return sp }
        }
        return nil
    }

    /// The env's own packages as requirement lines (`name==version`, or
    /// `name @ url` for a direct URL), read from its `*.dist-info` without
    /// running Python, so it works even when the old Python is gone.
    static func userLayer(_ dir: URL) -> [String] { layer(dir).map(\.line) }

    /// One installed project of the user layer: its normalised distribution
    /// name (from its own metadata) and its requirement line.
    struct LayerEntry: Equatable { var name: String; var line: String }

    /// The user layer by project, sorted by name.
    static func layer(_ dir: URL) -> [LayerEntry] {
        guard let sp = sitePackages(dir) else { return [] }
        var out: [String: String] = [:]
        for n in PackFS.namesAnywhere(sp) where n.hasSuffix(".dist-info") {
            let d = sp.appendingPathComponent(n)
            var name = "", version = ""
            if let data = FileManager.default.contents(atPath: d.appendingPathComponent("METADATA").path) {
                for line in String(decoding: data.prefix(64 * 1024), as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
                    if line.isEmpty { break }
                    if line.hasPrefix("Name: ") { name = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
                    if line.hasPrefix("Version: ") { version = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces) }
                }
            }
            if name.isEmpty || version.isEmpty {
                let stem = n.dropLast(".dist-info".count)
                guard let dash = stem.firstIndex(of: "-") else { continue }
                name = String(stem[..<dash]); version = String(stem[stem.index(after: dash)...])
            }
            guard !name.isEmpty, !version.isEmpty, !name.contains(where: { $0 == " " || $0 == "\n" }) else { continue }
            let key = PackPythonRecipe.normalise(name)
            var line = "\(name)==\(version)"
            if let du = FileManager.default.contents(atPath: d.appendingPathComponent("direct_url.json").path),
               let o = (try? JSONSerialization.jsonObject(with: du)) as? [String: Any], let direct = directRequirement(name: name, o) {
                line = direct
            }
            out[key] = line
        }
        return out.keys.sorted().map { LayerEntry(name: $0, line: out[$0]!) }
    }

    static func layerMap(_ dir: URL) -> [String: String] {
        Dictionary(layer(dir).map { ($0.name, $0.line) }, uniquingKeysWith: { a, _ in a })
    }

    /// A PEP 610 `direct_url.json` as a pip requirement line: VCS installs
    /// keep their scheme and commit (`name @ git+URL@commit`), archives and
    /// VCS keep `#subdirectory=`, a local folder joins its subdirectory,
    /// editable folders are `-e`. nil for anything unusable (the plain
    /// `name==version` line is used instead).
    static func directRequirement(name: String, _ o: [String: Any]) -> String? {
        guard let url = o["url"] as? String, !url.isEmpty, !url.contains(where: { $0 == " " || $0 == "\n" || $0 == "#" }) else { return nil }
        let sub = (o["subdirectory"] as? String).flatMap { s -> String? in
            s.isEmpty || s.contains(where: { $0 == " " || $0 == "\n" || $0 == "#" || $0 == "&" }) ? nil : s
        }
        if let vcs = o["vcs_info"] as? [String: Any], let kind = vcs["vcs"] as? String, ["git", "hg", "svn", "bzr"].contains(kind) {
            var ref = ""
            if let c = vcs["commit_id"] as? String, !c.isEmpty, c.allSatisfy({ $0.isLetter || $0.isNumber }) { ref = "@" + c }
            return "\(name) @ \(kind)+\(url)\(ref)" + (sub.map { "#subdirectory=\($0)" } ?? "")
        }
        if let dir = o["dir_info"] as? [String: Any] {
            let path = sub.map { url.hasSuffix("/") ? url + $0 : url + "/" + $0 } ?? url
            return (dir["editable"] as? Bool) == true ? "-e \(path)" : "\(name) @ \(path)"
        }
        return "\(name) @ \(url)" + (sub.map { "#subdirectory=\($0)" } ?? "")
    }

    static func bytes(_ env: Env) -> Int64 { PackFS.diskBytes(env.dir) }

    // MARK: running

    /// Briglia's own skill scripts run the bare pack: the script argument
    /// (after interpreter options) resolves inside this binary's
    /// `BundledSkills/` folder. `-c`, `-m` and stdin are never a skill.
    static func isBrigliaSkillRun(_ args: [String], skillsRoot: String? = bundledSkillsRoot(),
                                  cwd: String = FileManager.default.currentDirectoryPath) -> Bool {
        guard let skillsRoot, let root = PackStore.realPath(skillsRoot) else { return false }
        let withValue: Set<Character> = ["X", "W"]
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { i += 1; break }
            guard a.hasPrefix("-"), a != "-" else { break }
            if a.hasPrefix("--") { i += 1; continue }
            var chars = Array(a.dropFirst())
            while let c = chars.first {
                chars.removeFirst()
                if c == "c" || c == "m" { return false }
                if withValue.contains(c) {
                    if chars.isEmpty { i += 1 }
                    chars = []
                }
            }
            i += 1
        }
        guard i < args.count, args[i] != "-" else { return false }
        let script = PythonPack.absolute(args[i], cwd: cwd)
        guard let real = PackStore.realPath(script) else { return false }
        return real.hasPrefix(root + "/")
    }

    /// The module `-m` runs (after interpreter options), or nil.
    static func module(_ args: [String]) -> String? {
        let withValue: Set<Character> = ["X", "W"]
        var i = 0
        while i < args.count {
            let a = args[i]
            guard a.hasPrefix("-"), a != "-", a != "--" else { return nil }
            if a.hasPrefix("--") { i += 1; continue }
            var chars = Array(a.dropFirst())
            while let c = chars.first {
                chars.removeFirst()
                if c == "c" { return nil }
                if c == "m" { return chars.isEmpty ? (i + 1 < args.count ? args[i + 1] : nil) : String(chars) }
                if withValue.contains(c) {
                    if chars.isEmpty { i += 1 }
                    chars = []
                }
            }
            i += 1
        }
        return nil
    }

    /// A run that changes packages: `pip`/`pip3`, or `-m pip`.
    static func changesPackages(_ command: String, _ args: [String]) -> Bool {
        isPip(command) || module(args) == "pip"
    }

    /// `<executable dir>/<resource bundle>/BundledSkills` (never through
    /// `Bundle.module`, which traps when the bundle is missing).
    static func bundledSkillsRoot() -> String? {
        let exe = URL(fileURLWithPath: PackInstaller.selfPath).resolvingSymlinksInPath()
        #if os(Linux)
        let bundle = "briglia-cli_briglia.resources"
        #else
        let bundle = "briglia-cli_briglia.bundle"
        #endif
        let p = exe.deletingLastPathComponent().appendingPathComponent(bundle).appendingPathComponent("BundledSkills").path
        return RuntimeFS.kind(p) == .directory ? p : nil
    }

    enum Target {
        /// Run this env's python (the locks are held, inherited across exec).
        case env(Env, [AnyObject])
        /// The env cannot serve now; the reason is one line for stderr.
        case unavailable(String)
    }

    /// The env a launcher run uses, `selected` being the admitted pack
    /// generation: made on first use; an env on an older generation keeps
    /// serving (its base admitted with its own use lock) while the assistant
    /// is asked to rebuild it.
    static func target(selected: PackGenRef, selectedDir: String, pip: Bool = false) -> Target {
        // A package change (pip, `python -m pip`) holds the environment's
        // change lock shared for its whole run; a rebuild takes it exclusively
        // from reading the user's packages until it switches (round 1, R1).
        var change: [AnyObject] = []
        if pip {
            guard let c = UserEnvLock.take(changeLockFile, exclusive: false, timeout: 3, inheritable: true) else {
                return .unavailable("your Python environment is being moved to the new Python (Briglia reinstalls your packages there); try again in a few minutes")
            }
            change = [c]
        }
        for _ in 0..<3 {
            guard let env = current() else {
                switch create(base: selected, baseDir: selectedDir, lockTimeout: 10) {
                case .made: continue
                case .failed(let why): return .unavailable(why)
                }
            }
            var locks: [AnyObject] = change
            if env.info.base != selected {
                requestRebuild()
                guard let f = admitBase(env.info.base, inheritable: true) else {
                    return .unavailable("your Python environment is being rebuilt for the new Python version")
                }
                locks.append(f)
            }
            guard let u = UserEnvLock.take(useFile(env.id), exclusive: false, timeout: 2, inheritable: true) else {
                continue
            }
            // Re-check under the use lock: a cleanup deletes an old env only
            // holding its use lock exclusively, completion file first.
            guard info(env.id) != nil else { u.release(); continue }
            return .env(env, locks + [u])
        }
        return .unavailable("your Python environment is changing; try again")
    }

    /// Best effort, short: the running assistant rebuilds in the background.
    static func requestRebuild() {
        _ = try? OwnerSocket.request(["type": "python_env_rebuild"], timeout: 1)
    }

    // MARK: creation and rebuild (under `.lock`)

    enum CreateOutcome: Equatable { case made, failed(String) }

    /// First use: an empty env on `base`, unless one appeared meanwhile.
    static func create(base: PackGenRef, baseDir: String, lockTimeout: TimeInterval) -> CreateOutcome {
        do { try RuntimeFS.ensureDir(root) } catch { return .failed("your Python environment could not be made: \(error)") }
        guard let lock = UserEnvLock.take(lockFile, exclusive: true, timeout: lockTimeout) else {
            return .failed("your Python environment is being set up by another run; try again")
        }
        defer { lock.release() }
        if current() != nil { return .made }
        if let id = currentID(), RuntimeFS.kind(envDir(id).path) == .directory {
            return .failed("the record of your Python environment (\(envDir(id).appendingPathComponent(completeName).path)) cannot be read; nothing was replaced")
        }
        switch build(base: base, baseDir: baseDir, entries: []) {
        case .built(let env, _):
            do { try RuntimeFS.switchLink(currentLink, to: "v/\(env.id)") } catch { return .failed("\(error)") }
            return .made
        case .failed(let why):
            return .failed("your Python environment could not be made: \(why)")
        }
    }

    enum BuildOutcome { case built(Env, failed: [String]), failed(String) }

    /// A new complete env on `base` with `requirements` installed (those
    /// that failed are returned). Caller holds `.lock`.
    static func build(base: PackGenRef, baseDir: String, entries: [LayerEntry], previous: URL? = nil,
                      log: (String) -> Void = { _ in }) -> BuildOutcome {
        let requirements = entries.map(\.line)
        removeIncomplete()
        let id = nextID()
        let dir = envDir(id)
        do {
            try RuntimeFS.ensureDir(versionsDir)
            // Recorded BEFORE it is made (§4.2): its base is never old.
            try PackStore.recordDerivedEnvironment(path: dir.path, base: base)
        } catch { return .failed("\(error)") }
        PackSeams.crash("user-env-recorded")
        let interp = baseDir + "/" + PackPythonRecipe.interpreter
        let made = runLogged([interp, "-m", "venv", "--system-site-packages", "--without-pip", dir.path],
                             env: cleanEnv(), deadline: venvDeadline, log: root.appendingPathComponent(".\(id).log"))
        guard made.ok, RuntimeFS.kind(dir.appendingPathComponent("pyvenv.cfg").path) == .regular else {
            try? RuntimeFS.removeTree(dir)
            return .failed("python -m venv failed: \(made.tail)")
        }
        var failed: [String] = []
        if !requirements.isEmpty {
            log("reinstalling \(requirements.count) package\(requirements.count == 1 ? "" : "s")")
            if !pipInstall(dir, requirements, id: id) {
                // One at a time, to name exactly what cannot be reinstalled.
                for r in requirements where !pipInstall(dir, [r], id: id) { failed.append(r) }
            }
        }
        // Always (round 3, R1): every recorded project must be installed as
        // recorded, and pip's dependency check may report nothing new — the
        // new base's own packages can break a user package's requirements.
        if !requirements.isEmpty {
            failed += validate(dir: dir, entries: entries, already: failed, previous: previous, id: id)
        }
        PackSeams.crash("user-env-before-complete")
        let info = Info(id: id, base: base, createdAt: Date())
        do {
            let data = try coding.encoder.encode(info)
            try PrivateStorage.writeAtomically(data, to: dir.appendingPathComponent(completeName), mode: 0o600)
        } catch {
            try? RuntimeFS.removeTree(dir)
            return .failed("\(error)")
        }
        return .built(Env(id: id, dir: dir, info: info), failed: failed)
    }

    /// Requirements not installed exactly as recorded, and the projects
    /// `pip check` newly reports in `dir` (compared with `previous` when it
    /// can run; `before` when the caller already has that list).
    static func validate(dir: URL, entries: [LayerEntry], already: [String], previous: URL?, before: [String]? = nil, id: String) -> [String] {
        var out: [String] = []
        let have = layerMap(dir)
        for e in entries where !already.contains(e.line) && have[e.name] != e.line { out.append(e.line) }
        let now = pipCheck(dir, id: id)
        let old = before ?? (previous.map { pipCheck($0, id: id) } ?? [])
        for line in Set(now).subtracting(old).sorted() {
            let name = PackPythonRecipe.normalise(String(line.split(separator: " ").first ?? ""))
            let r = entries.first { $0.name == name }?.line ?? name
            if !r.isEmpty, !already.contains(r), !out.contains(r) { out.append(r) }
        }
        return out
    }


    /// `python -m pip check` problem lines of an env ([] when it is clean or
    /// cannot run).
    static func pipCheck(_ dir: URL, id: String) -> [String] {
        let log = root.appendingPathComponent(".\(id)-check.log")
        defer { unlink(log.path) }
        let r = runLogged([dir.appendingPathComponent("bin/python").path, "-m", "pip", "check", "--disable-pip-version-check"],
                          env: userPipEnv(ProcessInfo.processInfo.environment), deadline: 120, log: log)
        if r.ok { return [] }
        let text = FileManager.default.contents(atPath: log.path).map { String(decoding: $0.prefix(256 * 1024), as: UTF8.self) } ?? ""
        return text.split(separator: "\n").map(String.init).filter { $0.contains(" requires ") || $0.contains(" has requirement ") }
    }

    static func pipUninstall(_ dir: URL, _ name: String, id: String) -> Bool {
        runLogged([dir.appendingPathComponent("bin/python").path, "-m", "pip", "uninstall", "-y", "--no-input", "--disable-pip-version-check", name],
                  env: userPipEnv(ProcessInfo.processInfo.environment), deadline: 300, log: root.appendingPathComponent(".\(id).log")).ok
    }

    static func pipInstall(_ dir: URL, _ requirements: [String], id: String) -> Bool {
        let req = root.appendingPathComponent(".\(id)-requirements.txt")
        defer { unlink(req.path) }
        guard (try? PrivateStorage.writeAtomically(Data((requirements.joined(separator: "\n") + "\n").utf8), to: req, mode: 0o600)) != nil else { return false }
        var env = userPipEnv(ProcessInfo.processInfo.environment)
        env["PIP_RETRIES"] = "1"
        // An exact replica of the user layer (round 2, R2): every recorded
        // package goes into the environment itself (--force-reinstall: also
        // when the new base already has that version, which pip leaves in
        // place, "outside environment"), so the next rebuild still knows it;
        // the layer already lists the dependencies installed locally.
        let r = runLogged([dir.appendingPathComponent("bin/python").path, "-m", "pip", "install", "--no-input", "--disable-pip-version-check",
                           "--no-deps", "--force-reinstall", "--progress-bar", "off", "-r", req.path],
                          env: env, deadline: pipDeadline, log: root.appendingPathComponent(".\(id).log"))
        return r.ok
    }

    /// Envs without their completion file (a crash part-way) that are not
    /// `current`: deleted by the lock holder, with their store record.
    static func removeIncomplete() {
        // Only a missing completion file means "never finished"; one that
        // cannot be read is left alone, and `current` never goes (round 4, R1).
        let cur = currentID()
        for id in ids() where id != cur && RuntimeFS.kind(envDir(id).appendingPathComponent(completeName).path) == .absent { deleteEnv(id) }
    }

    /// Deletes an env no run holds: exclusive use lock, completion file
    /// first, then the folder, its record and the lock file. False when it
    /// is in use (kept for the next cleanup).
    @discardableResult
    static func deleteEnv(_ id: String) -> Bool {
        guard let u = UserEnvLock.take(useFile(id), exclusive: true) else { return false }
        defer { u.release() }
        let dir = envDir(id)
        unlink(dir.appendingPathComponent(completeName).path)
        do { try RuntimeFS.removeTree(dir) } catch { return false }
        PackStore.forgetDerivedEnvironment(path: dir.path)
        unlink(useFile(id).path)
        unlink(root.appendingPathComponent(".\(id).log").path)
        return true
    }

    /// Complete environments that are not `current` (left by a rebuild):
    /// never deleted automatically (§4.1: nothing proves no process still
    /// runs from one, e.g. a console script started through PATH); listed
    /// as old and removed by `briglia-toolchain remove python --old`.
    static func oldEnvs() -> [Env] {
        let cur = current()?.id
        return ids().filter { $0 != cur }.compactMap { id in info(id).map { Env(id: id, dir: envDir(id), info: $0) } }
    }

    static func oldBytes() -> Int64 { oldEnvs().reduce(0) { $0 + bytes($1) } }

    /// `remove python --old`: deletes the old environments no run holds
    /// (their records go with them, so their Python versions can become
    /// old); one a run still holds is kept and named.
    static func removeOld() -> (removed: [(id: String, bytes: Int64)], inUse: [String], busy: Bool) {
        guard RuntimeFS.kind(root.path) == .directory else { return ([], [], false) }
        // A rebuild holds the lock (round 2, R3): reported, never "nothing to remove".
        guard let lock = UserEnvLock.take(lockFile, exclusive: true, timeout: 10) else { return ([], [], true) }
        defer { lock.release() }
        var removed: [(id: String, bytes: Int64)] = [], inUse: [String] = []
        for e in oldEnvs() {
            let b = bytes(e)
            if deleteEnv(e.id) { removed.append((e.id, b)) } else { inUse.append(e.id) }
        }
        return (removed, inUse, false)
    }

    /// The interpreter's environment for `-m venv`: no PYTHON* variables.
    static func cleanEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("PYTHON") }
        env["PYTHONNOUSERSITE"] = "1"
        return env
    }

    /// pip in the user env: the user's own pip configuration (an index
    /// mirror) is honoured; no version check; a short network timeout so an
    /// offline machine fails quickly with pip's own message.
    static func userPipEnv(_ base: [String: String]) -> [String: String] {
        var env = base
        env["PYTHONNOUSERSITE"] = "1"
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        if (env["PIP_DEFAULT_TIMEOUT"] ?? "").isEmpty { env["PIP_DEFAULT_TIMEOUT"] = "15" }
        return env
    }

    struct RunResult { var ok: Bool; var tail: String }

    /// Output goes to a log file (no pipe can fill); the tail is returned.
    static func runLogged(_ argv: [String], env: [String: String], deadline: TimeInterval, log: URL) -> RunResult {
        try? RuntimeFS.ensureDir(log.deletingLastPathComponent())
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let fh = FileHandle(forWritingAtPath: log.path) else { return RunResult(ok: false, tail: "cannot write \(log.path)") }
        defer { try? fh.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = fh
        p.standardError = fh
        do { try p.run() } catch { return RunResult(ok: false, tail: "\(argv[0]) could not start: \(error)") }
        let end = Date().addingTimeInterval(deadline)
        while p.isRunning && Date() < end { usleep(20_000) }
        var timedOut = false
        if p.isRunning {
            timedOut = true
            p.terminate()
            usleep(500_000)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        let text = (FileManager.default.contents(atPath: log.path).map { String(decoding: $0.suffix(2000), as: UTF8.self) } ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(text.split(separator: "\n").last ?? "")
        if timedOut { return RunResult(ok: false, tail: "timed out after \(Int(deadline)) s") }
        return RunResult(ok: p.terminationReason == .exit && p.terminationStatus == 0, tail: tail)
    }

    // MARK: rebuild (the assistant, or `briglia-toolchain python-env rebuild`)

    struct State: Codable, Equatable {
        var failedAt: Date
        var base: PackGenRef
        var failed: [String]
        var notified: Bool
    }

    static func loadState() -> State? {
        guard let data = FileManager.default.contents(atPath: stateFile.path) else { return nil }
        return try? coding.decoder.decode(State.self, from: data)
    }

    static func saveState(_ s: State?) {
        guard let s else { unlink(stateFile.path); return }
        if let data = try? coding.encoder.encode(s) { try? PrivateStorage.writeAtomically(data, to: stateFile, mode: 0o600) }
    }

    enum RebuildOutcome: Equatable {
        case noEnv, upToDate, packNotReady, busy, held
        case rebuilt(reinstalled: Int)
        case switchedWithout([String])
        case keptOld(failed: [String])
        case failed(String)
    }

    /// Moves the env to the selected generation when it is on another one.
    /// `force` ignores the failure hold; `acceptMissing` switches even when
    /// packages fail (they are named). One notice line for the outcomes the
    /// person should know (`notify`).
    static func rebuild(table: PackPinTable, force: Bool = false, acceptMissing: Bool = false,
                        notify: (String) -> Void = { _ in }, log: (String) -> Void = { _ in }) -> RebuildOutcome {
        guard RuntimeFS.kind(root.path) == .directory else { return .noEnv }
        guard let lock = UserEnvLock.take(lockFile, exclusive: true) else { return .busy }
        defer { lock.release() }
        guard let cur = current() else { return .noEnv }
        guard case .admitted(let lease) = PackStore.admit(PythonPack.id, table: table) else { return .packNotReady }
        defer { lease.release() }
        guard let sel = lease.selections[PythonPack.id], let selDir = lease.paths[PythonPack.id] else { return .packNotReady }
        if cur.info.base == sel.gen { saveState(nil); return .upToDate }
        let oldUsable = baseUsable(cur.info.base)
        // The hold only spares a still-working environment repeated attempts;
        // one whose Python is gone is always rebuilt (round 1, R7).
        if !force, oldUsable, let s = loadState(), s.base == sel.gen, Date().timeIntervalSince(s.failedAt) < failureHoldSeconds { return .held }
        // No package change runs from here until the switch (round 1, R1).
        guard let change = UserEnvLock.take(changeLockFile, exclusive: true) else { return .busy }
        defer { change.release() }
        let entries = layer(cur.dir)
        let reqs = entries.map(\.line)
        switch build(base: sel.gen, baseDir: selDir, entries: entries, previous: oldUsable ? cur.dir : nil, log: log) {
        case .failed(let why):
            let first = loadState()
            saveState(State(failedAt: Date(), base: sel.gen, failed: reqs, notified: true))
            if first?.base != sel.gen { notify("⚠️ Your Python environment could not be moved to the new Python (\(why)); it stays as it is. `briglia-toolchain python-env rebuild` tries again.") }
            return .failed(why)
        case .built(var env, let failed):
            if !failed.isEmpty && oldUsable && !acceptMissing {
                deleteEnv(env.id)
                let first = loadState()
                saveState(State(failedAt: Date(), base: sel.gen, failed: failed, notified: true))
                if first?.base != sel.gen || first?.failed != failed {
                    notify("⚠️ Python was updated, but \(names(failed)) could not be reinstalled for it, so your Python environment stays on the previous Python. "
                           + "`briglia-toolchain python-env rebuild` tries again; `briglia-toolchain python-env rebuild --accept-missing` switches without \(failed.count == 1 ? "it" : "them").")
                }
                return .keptOld(failed: failed)
            }
            env.info.from = cur.id
            // The predecessor's layer as read now, plus the states carried from
            // its own predecessors still kept (round 3, R2: a change finishing
            // in an older one is still found after another switch).
            var sources = (envState(cur.id)?.sources ?? [:]).filter { info($0.key) != nil }
            sources[cur.id] = Dictionary(entries.map { ($0.name, $0.line) }, uniquingKeysWith: { a, _ in a })
            do {
                try writeState(env.id, EnvState(missing: failed.isEmpty ? nil : failed, sources: sources))
                try PrivateStorage.writeAtomically(try coding.encoder.encode(env.info), to: env.dir.appendingPathComponent(completeName), mode: 0o600)
            } catch {
                deleteEnv(env.id)
                return .failed("\(error)")
            }
            // A change that bypassed the lock (the env's own bin/python run
            // directly): nothing is switched; the next trigger starts again.
            PackSeams.pause("user-env-before-switch")
            guard layer(cur.dir) == entries else {
                deleteEnv(env.id)
                return .busy
            }
            do { try RuntimeFS.switchLink(currentLink, to: "v/\(env.id)") } catch {
                deleteEnv(env.id)
                return .failed("\(error)")
            }
            saveState(nil)
            if !failed.isEmpty {
                notify("⚠️ Your Python environment moved to the new Python without \(names(failed)), which could not be reinstalled; install \(failed.count == 1 ? "it" : "them") again with pip when possible.")
                return .switchedWithout(failed)
            }
            return .rebuilt(reinstalled: reqs.count)
        }
    }

    /// The exact generation admitted like `PackStore.admit` admits one: its
    /// `.use` lock shared, then, under it, a complete marker for this pin, no
    /// removal in progress and its interpreter present (round 1, R3: the
    /// lock file alone survives a removal interrupted after the payload).
    static func admitBase(_ g: PackGenRef, inheritable: Bool = false) -> PackFlock? {
        let use = PackStorePaths.genSidecar(g.pin, g.generation, "use")
        guard case .locked(let f) = PackFlock.take(use, mode: .shared, create: false, inheritable: inheritable) else { return nil }
        guard let info = PackStore.generations(of: g.pin).first(where: { $0.generation == g.generation }),
              info.dir == .directory, info.hasComplete, info.markerProblem == nil, info.marker?.pinDigest == g.digest, !info.removing,
              RuntimeFS.kind(PackStorePaths.genDir(g.pin, g.generation).appendingPathComponent(PackPythonRecipe.interpreter).path) == .regular
        else { f.release(); return nil }
        return f
    }

    /// The generation can still run an environment (admitted, then released).
    static func baseUsable(_ g: PackGenRef) -> Bool {
        guard let f = admitBase(g) else { return false }
        f.release()
        return true
    }

    static func names(_ reqs: [String]) -> String {
        let n = reqs.map { r -> String in
            if r.hasPrefix("-e ") { return String(r.dropFirst(3)) }
            if r.hasPrefix("removing ") { return String(r.dropFirst(9)) + " (removal)" }
            return String(r.split(separator: "=").first ?? Substring(r)).split(separator: " ").first.map(String.init) ?? r
        }
        if n.count <= 5 { return n.joined(separator: ", ") }
        return n.prefix(5).joined(separator: ", ") + " and \(n.count - 5) more"
    }

    // MARK: late changes in the previous environment (round 2, R1)

    enum LateOutcome: Equatable { case none, busy, applied([String]), failed([String]), stateUnsaved(String) }

    /// A package change that bypassed the launcher (the previous
    /// environment's own bin/python) can still be running when a rebuild
    /// switches. What the previous environment holds beyond the layer read at
    /// the switch is applied here; what cannot be is named once. Runs at
    /// start-up, a while after each switch, and with `python-env rebuild`.
    static func syncLate(notify: (String) -> Void = { _ in }) -> LateOutcome {
        guard RuntimeFS.kind(root.path) == .directory, let lock = UserEnvLock.take(lockFile, exclusive: true) else { return .busy }
        defer { lock.release() }
        // An unreadable state is reported by status and left alone.
        guard let cur = current(), var st = envState(cur.id), var sources = st.sources, !sources.isEmpty else { return .none }
        let saved = st
        guard let change = UserEnvLock.take(changeLockFile, exclusive: true) else { return .busy }
        defer { change.release() }
        // The final intended state per project first (round 4, R3): oldest
        // source first, so a newer environment's change wins over an older
        // one's; only that outcome is applied and validated. Per project,
        // against the last state handled from each source (a change back to
        // an earlier version is a change too).
        enum Want { case install(String, expected: String?), remove(expected: String) }
        var want: [String: Want] = [:]
        var seen: [String: [String: String]] = [:]
        for id in sources.keys.sorted(by: { (Int($0.dropFirst()) ?? 0) < (Int($1.dropFirst()) ?? 0) }) {
            guard info(id) != nil else { sources[id] = nil; continue }          // removed explicitly
            let handled = sources[id] ?? [:]
            let now = layerMap(envDir(id))
            seen[id] = now
            for name in now.keys.sorted() where now[name] != handled[name] { want[name] = .install(now[name]!, expected: handled[name]) }
            for name in handled.keys.sorted() where now[name] == nil { want[name] = .remove(expected: handled[name]!) }
        }
        let here = layerMap(cur.dir)
        var installs: [LayerEntry] = [], removes: [String] = []
        for name in want.keys.sorted() {
            switch want[name]! {
            case .install(let line, let expected):
                // Only over what came from there (or nothing, for a new
                // project): an installation the user changed here is never
                // replaced (round 6), also after a state that could not be saved.
                if here[name] != line, here[name] == expected { installs.append(LayerEntry(name: name, line: line)) }
            case .remove(let expected):
                // Only what came from there (round 4, R2): a different
                // installation here (the user's own, newer) is never removed.
                if here[name] == expected { removes.append(name) }
            }
        }
        for (id, now) in seen { sources[id] = now }                      // handled once per state
        st.sources = sources
        // The new handled states are saved BEFORE anything is applied, and
        // also when nothing needs applying (round 6: an unsaved advance would
        // later replay an old change over the user's newer one). If they
        // cannot be saved (too large, a write error), nothing is applied and
        // the reason is reported each time this runs.
        if st != saved {
            do { try writeState(cur.id, st) } catch {
                notify("⚠️ Changes made in your previous Python environment after it moved to the new Python were not carried over: their record could not be saved (\(error)).")
                return .stateUnsaved("\(error)")
            }
        }
        guard !installs.isEmpty || !removes.isEmpty else { return .none }
        let before = pipCheck(cur.dir, id: cur.id)
        var done: [String] = [], failed: [String] = [], installed: [LayerEntry] = []
        if !installs.isEmpty {
            if pipInstall(cur.dir, installs.map(\.line), id: cur.id) { done += installs.map(\.line); installed = installs } else {
                for e in installs {
                    if pipInstall(cur.dir, [e.line], id: cur.id) { done.append(e.line); installed.append(e) } else { failed.append(e.line) }
                }
            }
        }
        // Removals by distribution name (editable installs too).
        for name in removes {
            if pipUninstall(cur.dir, name, id: cur.id) { done.append("-" + name) } else { failed.append("removing " + name) }
        }
        // What was added must still fit together.
        failed += validate(dir: cur.dir, entries: installed, already: failed, previous: nil, before: before, id: cur.id)
        if !failed.isEmpty {
            notify("⚠️ Changes made in your previous Python environment after it moved to the new Python could not all be carried over: \(names(failed)); fix \(failed.count == 1 ? "it" : "them") with pip in the current one.")
            return .failed(failed)
        }
        return .applied(done)
    }

    // MARK: the assistant's side

    private static let queue = DispatchQueue(label: "briglia.python-user-env.rebuild", qos: .utility)
    nonisolated(unsafe) private static var running = false
    private static let runLock = NSLock()
    /// Where rebuild notices go (the owner notice outbox).
    nonisolated(unsafe) static var noticeSink: ((String) -> Void)?

    /// A rebuild in the background when the env is on another generation
    /// (one at a time in this process; `.lock` across processes).
    @discardableResult
    static func rebuildInBackground(table: PackPinTable) -> Bool {
        guard let cur = current(), let sel = PythonPack.readySelection(table), cur.info.base != sel.gen else { return false }
        runLock.lock()
        if running { runLock.unlock(); return false }
        running = true
        runLock.unlock()
        queue.async {
            let r = rebuild(table: table, notify: { noticeSink?($0) })
            runLock.lock(); running = false; runLock.unlock()
            // A change still running in the previous environment ends later.
            if case .rebuilt = r { scheduleLateSync() }
            if case .switchedWithout = r { scheduleLateSync() }
        }
        return true
    }

    static let lateSyncDelay: TimeInterval = 600

    static func scheduleLateSync() {
        queue.asyncAfter(deadline: .now() + lateSyncDelay) { _ = syncLate(notify: { noticeSink?($0) }) }
    }

    // MARK: the computer's own Python (agent PATH only)

    /// Briglia's `python3` shadows the computer's own only on the agent's
    /// PATH (the user's shell is never changed). Which one it shadows is
    /// recorded when the launchers are written, so the agent can still run
    /// it (`$BRIGLIA_SYSTEM_PYTHON`) with its distro packages, and a project
    /// venv made from it keeps working.
    static var systemPythonFile: URL { root.appendingPathComponent("system-python.json") }

    struct SystemPython: Codable, Equatable { var path: String?; var recordedAt: Date }

    /// The first `python3` on `path` that is a real program outside
    /// Briglia's own folders (never a Briglia script; never Apple's
    /// placeholder on a Mac without the developer tools).
    static func findSystemPython(path: String, own: Set<String>, placeholders: Bool) -> String? {
        for d in path.split(separator: ":").map(String.init) where !d.isEmpty && !own.contains(d) {
            if placeholders && d == "/usr/bin" { continue }
            let f = d + "/python3"
            var st = stat()
            guard stat(f, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, access(f, X_OK) == 0,
                  PackLaunchers.header(of: f) == nil, !PackLaunchers.isLegacyPythonWrapper(f) else { continue }
            return f
        }
        return nil
    }

    /// Written with the launchers (assistant start, setup); only when it
    /// changed.
    static func recordSystemPython(_ c: PackLaunchers.Context, agentPath: String) {
        let own: Set<String> = [c.binDir.path, c.fallbackDir.path, currentBin.path, RuntimePaths.binDir.path, RuntimePaths.fallbackBinDir.path]
        let found = findSystemPython(path: agentPath, own: own, placeholders: c.developerToolsMissing)
        if let old = loadSystemPython(), old.path == found { return }
        guard (try? RuntimeFS.ensureDir(root)) != nil,
              let data = try? coding.encoder.encode(SystemPython(path: found, recordedAt: Date())) else { return }
        try? PrivateStorage.writeAtomically(data, to: systemPythonFile, mode: 0o600)
    }

    static func loadSystemPython() -> SystemPython? {
        guard let data = FileManager.default.contents(atPath: systemPythonFile.path), data.count < 16 * 1024 else { return nil }
        return try? coding.decoder.decode(SystemPython.self, from: data)
    }

    /// The recorded path, when there is one and it still runs.
    static func systemPython() -> String? {
        guard let p = loadSystemPython()?.path, access(p, X_OK) == 0 else { return nil }
        return p
    }

    /// An activated project venv (`VIRTUAL_ENV`, not Briglia's own
    /// environment) wins over Briglia's python3/pip: the program it would
    /// run, or nil.
    static func activatedVenvProgram(_ command: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> [String]? {
        guard let v = environment["VIRTUAL_ENV"], v.hasPrefix("/"), RuntimeFS.kind(v + "/pyvenv.cfg") == .regular else { return nil }
        if let real = PackStore.realPath(v), let mine = PackStore.realPath(root.path), real == mine || real.hasPrefix(mine + "/") { return nil }
        let direct = v + "/bin/" + command
        if access(direct, X_OK) == 0 { return [direct] }
        if isPip(command), access(v + "/bin/python", X_OK) == 0 { return [v + "/bin/python", "-m", "pip"] }
        return nil
    }

    // MARK: status

    /// Names the computer's own Python for the agent.
    static var systemPythonLine: String {
        if let p = systemPython() {
            return "  system Python: \(p) (python3 in Briglia's shells is Briglia's; run this path, or $BRIGLIA_SYSTEM_PYTHON, for the computer's own and its packages)"
        }
        return "  system Python: none found (python3 in Briglia's shells is Briglia's)"
    }

    static func statusLine() -> String? {
        guard let env = current() else { return nil }
        let n = userLayer(env.dir).count
        return "🐍 Your Python environment: \(n) package\(n == 1 ? "" : "s") you installed, \(PackStatusText.mb(bytes(env)))"
    }

    static func detailLines(table: PackPinTable) -> [String] {
        guard let env = current() else {
            return ["  your Python environment: not made yet (the first python3, pip or briglia-python run makes it)", systemPythonLine]
        }
        let n = userLayer(env.dir).count
        var out = ["  your Python environment: \(n) package\(n == 1 ? "" : "s") you installed, \(PackStatusText.mb(bytes(env))), on python \(env.info.base.version) g\(env.info.base.generation)"]
        out.append(systemPythonLine)
        switch envState(env.id) {
        case .some(let st):
            if let m = st.missing, !m.isEmpty { out.append("  not reinstalled after the last Python update: \(names(m))") }
        case .none:
            out.append("  ⚠️ the record of later package changes (\(stateName)) cannot be read; late changes from previous environments are not applied")
        }
        for o in oldEnvs() {
            out.append("  old: your previous Python environment (\(PackStatusText.mb(bytes(o))), python g\(o.info.base.generation)); `briglia-toolchain remove python --old` deletes it")
        }
        if let s = loadState() {
            out.append("  ⚠️ moving it to python g\(s.base.generation) failed for \(names(s.failed)): `briglia-toolchain python-env rebuild` tries again (`--accept-missing` switches without them)")
        } else if let sel = PythonPack.readySelection(table), sel.gen != env.info.base {
            out.append("  it moves to python g\(sel.gen.generation) in the background (Briglia reinstalls your packages)")
        }
        return out
    }
}
