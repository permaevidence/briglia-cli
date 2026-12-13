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
    /// unreadable state only hides the "missing" line; it never makes the
    /// environment incomplete.
    struct EnvState: Codable, Equatable {
        /// Packages a rebuild could not reinstall and that the user accepted
        /// to lose (named in a notice; shown by status).
        var missing: [String]?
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

    // MARK: the change generation (the one rule, round 8)
    //
    // Every change to the user environment holds ONE per-profile lock,
    // `.change.lock`: launcher pip runs (shared, for their whole run; each
    // bumps the environment's generation first), and exclusively a rebuild's
    // snapshot, the switch of `current` and the removal of old environments.
    // A rebuild snapshots (generation + package metadata) under the lock,
    // builds without it, and re-takes it to switch only if the snapshot is
    // unchanged; otherwise it starts again from a fresh snapshot. Nothing is
    // ever merged afterwards: a change made outside the launchers (the env's
    // own pip) is caught only by that metadata check, and one that finishes
    // after the switch stays in the previous environment, which is kept and
    // which status compares with the current one.

    static func generationFile(_ id: String) -> URL { envDir(id).appendingPathComponent(".briglia-generation") }
    static var generationLockFile: URL { root.appendingPathComponent(".generation.lock") }

    static func generation(_ id: String) -> Int { (try? generationChecked(id)) ?? 0 }

    /// The counter, checked (round 10): 0 only when it is missing; an
    /// unreadable or garbled counter throws, so neither a snapshot nor an
    /// increment ever starts again from 0.
    static func generationChecked(_ id: String) throws -> Int {
        guard let data = try readChecked(generationFile(id).path, max: 64) else { return 0 }          // must end within 64 bytes
        guard let n = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)), n >= 0 else {
            throw LayerReadError(path: generationFile(id).path, errno: EINVAL)
        }
        return n
    }

    /// A launcher package change, before it runs (under the change lock).
    @discardableResult
    static func bumpGeneration(_ id: String) -> Bool {
        guard let g = UserEnvLock.take(generationLockFile, exclusive: true, timeout: 5) else { return false }
        defer { g.release() }
        guard let n = try? generationChecked(id) else { return false }
        let (next, overflow) = n.addingReportingOverflow(1)
        guard !overflow else { return false }
        return (try? PrivateStorage.writeAtomically(Data("\(next)\n".utf8), to: generationFile(id), mode: 0o600)) != nil
    }

    /// What a rebuild's snapshot must still be at the switch (round 12): the
    /// generation and a hash of the authoritative package listing, the JSON
    /// the environment's metadata gives Python's own `importlib.metadata`
    /// (`listScript`), from which the requirements are derived. Taken and
    /// rechecked under the change lock; nil when the listing fails.
    ///
    /// The final snapshot is a scan, not an instant: a change made outside
    /// the launchers that overlaps it (or finishes after it) may stay in the
    /// previous environment, which status then names.
    struct Snapshot: Equatable { var generation: Int; var listing: Listing }

    static func snapshot(_ env: Env, python: String) -> Result<Snapshot, ListFailure> {
        guard let gen = try? generationChecked(env.id) else {
            return .failure(ListFailure(reason: "its change counter (\(generationFile(env.id).path)) cannot be read"))
        }
        switch listing(env.dir, python: python) {
        case .success(let l): return .success(Snapshot(generation: gen, listing: l))
        case .failure(let f): return .failure(f)
        }
    }

    struct LayerReadError: Error { let path: String; let errno: Int32 }

    /// A small file: nil only when confirmed missing; a read failure throws.
    /// Reads at most `max + 1` bytes. `mustEnd` (the default): the file must
    /// end within `max` bytes, confirmed by reading its end, or the read
    /// throws (round 11: a prefix is never taken for the whole file).
    /// Without it, a result longer than `max` means "cut by the limit".
    static func readChecked(_ path: String, max: Int, mustEnd: Bool = true) throws -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            let e = errno
            if e == ENOENT || e == ENOTDIR { return nil }
            throw LayerReadError(path: path, errno: e)
        }
        defer { close(fd) }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        var eof = false
        while out.count <= max {
            let want = Swift.min(buf.count, max + 1 - out.count)
            let n = read(fd, &buf, want)
            if n < 0 { if errno == EINTR { continue }; throw LayerReadError(path: path, errno: errno) }
            if n == 0 { eof = true; break }
            out.append(contentsOf: buf[0..<n])
        }
        if !eof && mustEnd { throw LayerReadError(path: path, errno: EFBIG) }
        return out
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

    /// The next id from a listing whose errors are kept (round 14): a
    /// versions folder that cannot be listed never looks empty, so a new
    /// environment can never reuse the id `current` names.
    static func nextIDChecked() throws -> String {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: versionsDir.path) }
        catch { throw RuntimeError("the folder of your Python environments cannot be listed (\(versionsDir.path)): \(error.localizedDescription)") }
        var top = names.filter(validID).compactMap { Int($0.dropFirst()) }.max() ?? 0
        if let cur = currentID(), let n = Int(cur.dropFirst()) { top = max(top, n) }
        return "e\(top + 1)"
    }

    // MARK: what the user installed

    /// `site-packages` of an env (one `lib/python3.*`); tests and fixtures.
    static func sitePackages(_ dir: URL) -> URL? {
        let lib = dir.appendingPathComponent("lib", isDirectory: true)
        for n in PackFS.namesAnywhere(lib).sorted() where n.hasPrefix("python3.") {
            let sp = lib.appendingPathComponent(n).appendingPathComponent("site-packages", isDirectory: true)
            if RuntimeFS.kind(sp.path) == .directory { return sp }
        }
        return nil
    }

    // MARK: what the user installed (round 12: Python's own metadata reader)

    /// One installed project of the user layer: its normalised distribution
    /// name and its requirement line.
    /// `ident` is what exactly is installed (round 12): the version plus,
    /// for a direct install, its URL, commit and archive hash. A candidate
    /// counts as reinstalled only when its identity matches.
    struct LayerEntry: Equatable { var name: String; var line: String; var ident: String = "" }

    /// The environment's own packages as Python reports them. `entries` can be
    /// reinstalled exactly; `unreproducible` names the projects whose recorded
    /// source pip cannot install again exactly ("name (editable install)", …);
    /// a rebuild treats those like packages that failed to reinstall.
    struct Listing: Equatable { var digest: String; var entries: [LayerEntry]; var unreproducible: [String]; var names: [String] = [] }
    struct ListFailure: Error, Equatable { var reason: String }

    /// Run by an interpreter with `-I -S`: lists the distributions of the
    /// environment's single site-packages with `importlib.metadata` (what pip
    /// itself reads) and writes them as JSON to the file named by argv[2].
    /// Every read error, a second site-packages, a `*.dist-info` that is not a
    /// folder, or a distribution without a name or version fails the run.
    static let listScript = #"""
    import json, os, sys
    from importlib import metadata
    env, out = sys.argv[1], sys.argv[2]
    lib = os.path.join(env, "lib")
    try:
        names = sorted(os.listdir(lib))
    except FileNotFoundError:
        names = []
    sps = []
    for n in names:
        if not n.startswith("python3."):
            continue
        sp = os.path.join(lib, n, "site-packages")
        try:
            os.stat(sp)
        except (FileNotFoundError, NotADirectoryError):
            continue
        if not os.path.isdir(sp):
            sys.exit("not a folder: " + sp)
        sps.append(sp)
    if len(sps) != 1:
        sys.exit("expected one site-packages in " + lib + ", found " + str(len(sps)))
    dists = []
    if sps:
        for entry in sorted(os.listdir(sps[0])):
            p = os.path.join(sps[0], entry)
            if entry.endswith(".dist-info") and not os.path.isdir(p):
                sys.exit("not a project folder: " + p)
        for d in metadata.distributions(path=sps):
            where = getattr(d, "_path", None)
            if where is None:
                sys.exit("a distribution without a folder in " + sps[0])
            where = str(where)
            meta = d.metadata
            name = meta.get("Name") if meta is not None else None
            version = meta.get("Version") if meta is not None else None
            if not name or not version:
                sys.exit("no name or version in the metadata of " + where)
            # An installer finishes by writing INSTALLER and then the installed
            # RECORD, which lists INSTALLER (pip, uv). A wheel's own RECORD,
            # copied during extraction, never does: without that row the
            # installation was cut short (round 13).
            if where.endswith(".dist-info"):
                try:
                    with open(os.path.join(where, "RECORD"), encoding="utf-8") as f:
                        rows = f.read().splitlines()
                except FileNotFoundError:
                    sys.exit("an incomplete installation (no RECORD) at " + where)
                mark = os.path.basename(where) + "/INSTALLER,"
                if not os.path.exists(os.path.join(where, "INSTALLER")) or not any(r.startswith(mark) for r in rows):
                    sys.exit("an incomplete installation (not finished by its installer) at " + where)
            # Read directly: Distribution.read_text hides a PermissionError.
            try:
                with open(os.path.join(where, "direct_url.json"), encoding="utf-8") as f:
                    du = f.read()
            except FileNotFoundError:
                du = None
            dists.append({"name": name, "version": version, "path": where,
                          "direct_url": json.loads(du) if du is not None else None})
    dists.sort(key=lambda x: (x["name"].lower(), x["version"], x["path"]))
    with open(out, "w", encoding="utf-8") as f:
        json.dump({"site_packages": sps[0] if sps else None, "dists": dists}, f, sort_keys=True)
    """#

    /// The authoritative listing of `dir`, read by `python` (any interpreter of
    /// the pack, or the environment's own). Failures carry their reason.
    static func listing(_ dir: URL, python: String) -> Result<Listing, ListFailure> {
        let tag = RuntimeFS.randomHex(6)
        let out = root.appendingPathComponent(".list-\(tag).json")
        let log = root.appendingPathComponent(".list-\(tag).log")
        defer { unlink(out.path); unlink(log.path) }
        let r = runLogged([python, "-I", "-S", "-c", listScript, dir.path, out.path], env: cleanEnv(), deadline: 120, log: log)
        guard r.ok else { return .failure(ListFailure(reason: r.tail.isEmpty ? "the package listing failed" : r.tail)) }
        guard let data = try? readChecked(out.path, max: 64 * 1024 * 1024),
              let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let dists = top["dists"] as? [[String: Any]] else {
            return .failure(ListFailure(reason: "the package listing could not be read"))
        }
        var lines: [String: String] = [:]
        var idents: [String: String] = [:]
        var unrepro: [String: String] = [:]
        var seen: [String: String] = [:]
        for d in dists {
            guard let name = d["name"] as? String, let version = d["version"] as? String, !name.isEmpty, !version.isEmpty,
                  !name.contains(where: { $0 == " " || $0 == "\n" }), !version.contains(where: { $0 == " " || $0 == "\n" }) else {
                return .failure(ListFailure(reason: "a project in the listing has no usable name or version"))
            }
            let key = PackPythonRecipe.normalise(name)
            if let other = seen[key] {
                return .failure(ListFailure(reason: "two versions of \(name) are installed (\(other) and \(version))"))
            }
            seen[key] = version
            switch requirement(name: name, version: version, direct: d["direct_url"]) {
            case .success(let line): lines[key] = line; idents[key] = "\(version)|\(sourceIdentity(d["direct_url"]))"
            case .failure(let why): unrepro[key] = "\(name) (\(why.reason))"
            }
        }
        return .success(Listing(digest: RuntimeFS.sha256(data),
                                entries: lines.keys.sorted().map { LayerEntry(name: $0, line: lines[$0]!, ident: idents[$0] ?? "") },
                                unreproducible: unrepro.keys.sorted().map { unrepro[$0]! },
                                names: seen.keys.sorted()))
    }

    /// The requirement that installs exactly what PEP 610 `direct_url.json`
    /// recorded (round 12): `name==version` without one; `name @ url` for an
    /// archive or a local folder; `name @ vcs+url@commit` for VCS. Anything pip
    /// could not install again exactly fails with its reason: an editable
    /// install, a subdirectory, VCS without a commit, an unusable URL.
    static func requirement(name: String, version: String, direct: Any?) -> Result<String, ListFailure> {
        guard let direct, !(direct is NSNull) else { return .success("\(name)==\(version)") }
        guard let o = direct as? [String: Any], let url = o["url"] as? String, !url.isEmpty,
              !url.contains(where: { $0 == " " || $0 == "\n" || $0 == "#" }) else {
            return .failure(ListFailure(reason: "its recorded source cannot be read"))
        }
        if let sub = o["subdirectory"], !(sub is NSNull) { return .failure(ListFailure(reason: "installed from a subdirectory")) }
        if let vcs = o["vcs_info"] as? [String: Any] {
            guard let kind = vcs["vcs"] as? String, ["git", "hg", "svn", "bzr"].contains(kind) else {
                return .failure(ListFailure(reason: "its version control system is not known"))
            }
            guard let c = vcs["commit_id"] as? String, !c.isEmpty, c.allSatisfy({ $0.isLetter || $0.isNumber }) else {
                return .failure(ListFailure(reason: "installed from version control without a recorded commit"))
            }
            return .success("\(name) @ \(kind)+\(url)@\(c)")
        }
        if let dir = o["dir_info"] as? [String: Any], (dir["editable"] as? Bool) == true {
            return .failure(ListFailure(reason: "an editable install"))
        }
        if let h = archiveHash(o) { return .success("\(name) @ \(url)#\(h.alg)=\(h.hex)") }
        return .success("\(name) @ \(url)")
    }

    /// The archive digest PEP 610 recorded (`hashes`, or the older `hash`).
    static func archiveHash(_ o: [String: Any]) -> (alg: String, hex: String)? {
        guard let a = o["archive_info"] as? [String: Any] else { return nil }
        let ok = { (s: String) in !s.isEmpty && s.allSatisfy { $0.isHexDigit } }
        if let hs = a["hashes"] as? [String: String] {
            for alg in ["sha256", "sha384", "sha512", "sha224", "sha1", "md5"] { if let v = hs[alg], ok(v) { return (alg, v.lowercased()) } }
        }
        if let h = a["hash"] as? String, let eq = h.firstIndex(of: "=") {
            let alg = String(h[..<eq]), v = String(h[h.index(after: eq)...])
            if ["sha256", "sha384", "sha512", "sha224", "sha1", "md5"].contains(alg), ok(v) { return (alg, v.lowercased()) }
        }
        return nil
    }

    /// What a direct install came from, for comparison: URL, commit, digest.
    static func sourceIdentity(_ direct: Any?) -> String {
        guard let o = direct as? [String: Any], let url = o["url"] as? String else { return "index" }
        var parts = [url]
        if let vcs = o["vcs_info"] as? [String: Any], let c = vcs["commit_id"] as? String { parts.append("commit=\(c)") }
        if let h = archiveHash(o) { parts.append("\(h.alg)=\(h.hex)") }
        return parts.joined(separator: " ")
    }

    /// Best effort (status, validation of a new environment): the entries, or
    /// [] when the listing fails. `python` defaults to the environment's own.
    static func layer(_ dir: URL, python: String? = nil) -> [LayerEntry] {
        guard case .success(let l) = listing(dir, python: python ?? dir.appendingPathComponent("bin/python").path) else { return [] }
        return l.entries
    }
    /// Every project the user installed, reinstallable or not (round 12).
    static func installedCount(_ dir: URL) -> Int {
        guard case .success(let l) = listing(dir, python: dir.appendingPathComponent("bin/python").path) else { return 0 }
        return l.entries.count + l.unreproducible.count
    }
    static func userLayer(_ dir: URL, python: String? = nil) -> [String] { layer(dir, python: python).map(\.line) }
    static func layerMap(_ dir: URL, python: String? = nil) -> [String: String] {
        Dictionary(layer(dir, python: python).map { ($0.name, $0.line) }, uniquingKeysWith: { a, _ in a })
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
            if longWithValue.contains(a) { i += 2; continue }        // --check-hash-based-pycs MODE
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
    /// What a CPython command line runs, read the way CPython reads its own
    /// options (`python --help`): stacked single-letter flags (`-Ibm pip`),
    /// `-W`/`-X` with an attached or separate value, `--check-hash-based-pycs
    /// MODE`, and the end of options at a script, `-c`, `-m`, `-` or `--`.
    enum Invocation: Equatable { case module(String), code, script, stdin, nothing, unknownOption(String) }

    static let bareFlags: Set<Character> = ["b", "B", "d", "E", "h", "i", "I", "O", "P", "q", "R", "s", "S", "u", "v", "V", "x", "?"]
    static let longFlags: Set<String> = ["--help", "--help-env", "--help-xoptions", "--help-all", "--version"]

    static func invocation(_ args: [String]) -> Invocation {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-" { return .stdin }
            if a == "--" { return i + 1 < args.count ? .script : .nothing }
            guard a.hasPrefix("-") else { return .script }
            if a.hasPrefix("--") {
                if longWithValue.contains(a) { i += 2; continue }        // --check-hash-based-pycs MODE
                if longFlags.contains(a) { i += 1; continue }
                return .unknownOption(a)
            }
            var chars = Array(a.dropFirst())
            while let c = chars.first {
                chars.removeFirst()
                if bareFlags.contains(c) { continue }
                if c == "c" { return .code }                              // what follows is the code and its argv
                if c == "m" {
                    if !chars.isEmpty { return .module(String(chars)) }
                    return i + 1 < args.count ? .module(args[i + 1]) : .nothing
                }
                if c == "W" || c == "X" {
                    if chars.isEmpty { i += 1 }                           // the value is the next argument
                    chars = []
                    break
                }
                return .unknownOption("-\(c)")
            }
            i += 1
        }
        return .nothing
    }

    static func module(_ args: [String]) -> String? {
        if case .module(let m) = invocation(args) { return m }
        return nil
    }

    /// Modules whose run changes packages: pip (and its internals) and ensurepip.
    static func isPipModule(_ m: String) -> Bool {
        m == "pip" || m == "pip3" || m == "ensurepip" || m.hasPrefix("pip.") || m.hasPrefix("ensurepip.")
    }

    /// A run that changes packages: `pip`/`pip3`, or `-m pip` (pip3,
    /// ensurepip, pip's internals) in interpreter position. An interpreter
    /// option this parser does not know counts too (the safe side: the run
    /// takes the lock). A script's or `-c` code's own `-m pip` arguments do not.
    static func changesPackages(_ command: String, _ args: [String]) -> Bool {
        if isPip(command) { return true }
        switch invocation(args) {
        case .module(let m): return isPipModule(m)
        case .unknownOption: return true
        case .code, .script, .stdin, .nothing: return false
        }
    }

    /// Interpreter long options that take a value (`python --help`).
    static let longWithValue: Set<String> = ["--check-hash-based-pycs"]

    /// `<executable dir>/<resource bundle>/BundledSkills` (never through
    /// `Bundle.module`, which traps when the bundle is missing).
    static func bundledSkillsRoot() -> String? {
        let exe = URL(fileURLWithPath: PackInstaller.selfPath).resolvingSymlinksInPath()
        return bundledSkillsRoot(bundle: exe.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName))
    }

    /// Both SwiftPM layouts (the folder `SkillsRegistry` gets from
    /// `Bundle.module.resourceURL`): a flat bundle (`--build-system
    /// native`, Linux `.resources`) and `Contents/Resources` (the default
    /// build system on macOS, used by the release workflow).
    static func bundledSkillsRoot(bundle: URL) -> String? {
        for sub in ["Contents/Resources/BundledSkills", "BundledSkills"] {
            let p = bundle.appendingPathComponent(sub).path
            if RuntimeFS.kind(p) == .directory { return p }
        }
        return nil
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
        // One lock order everywhere (round 8): `.lock`, then `.change.lock`.
        // A launcher never holds `.change.lock` while it waits for `.lock`:
        // the environment is made first (creation takes both, in that order),
        // and the change lock is taken once it exists.
        for _ in 0..<3 {
            guard let env = current() else {
                switch create(base: selected, baseDir: selectedDir, lockTimeout: 10) {
                case .made: continue
                case .failed(let why): return .unavailable(why)
                }
            }
            var locks: [AnyObject] = []
            if pip {
                guard let c = UserEnvLock.take(changeLockFile, exclusive: false, timeout: 3, inheritable: true) else {
                    return .unavailable("your Python environment is being moved to the new Python (Briglia reinstalls your packages there); try again in a few minutes")
                }
                // `current` may have switched while this run waited.
                guard currentID() == env.id else { c.release(); continue }
                locks.append(c)
            }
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
            guard PackCLT.resolved(env.python) == env.python else {
                return .unavailable("your Python environment has no usable interpreter")
            }
            // A launcher package change moves the generation before it runs,
            // so a rebuild that snapshotted before it does not switch.
            if pip, !bumpGeneration(env.id) {
                u.release()
                return .unavailable("your Python environment's change counter could not be updated")
            }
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
        guard let change = UserEnvLock.take(changeLockFile, exclusive: true, timeout: lockTimeout) else {
            return .failed("your Python environment is being changed by another run; try again")
        }
        defer { change.release() }
        if let id = currentID(), RuntimeFS.kind(envDir(id).path) == .directory {
            return .failed("the record of your Python environment (\(envDir(id).appendingPathComponent(completeName).path)) cannot be read; nothing was replaced")
        }
        switch build(base: base, baseDir: baseDir, entries: []) {
        case .built(let env, _, _):
            switch publish(env.id) {
            case .published, .publishedNotDurable: return .made
            case .failed(let why): deleteEnv(env.id); return .failed(why)
            }
        case .failed(let why):
            return .failed("your Python environment could not be made: \(why)")
        }
    }

    /// `broken` (round 16b): the part of `failed` that is installed but whose
    /// dependencies `pip check` reports as no longer fitting.
    enum BuildOutcome { case built(Env, failed: [String], broken: [String]), failed(String) }

    /// A new complete env on `base` with `requirements` installed (those
    /// that failed are returned). Caller holds `.lock`.
    static func build(base: PackGenRef, baseDir: String, entries: [LayerEntry], previous: URL? = nil,
                      log: (String) -> Void = { _ in }) -> BuildOutcome {
        let requirements = entries.map(\.line)
        removeIncomplete()
        let id: String
        let dir: URL
        do {
            try RuntimeFS.ensureDir(versionsDir)
            id = try nextIDChecked()
            dir = envDir(id)
            // Round 14: the candidate's folder is reserved with an exclusive
            // mkdir, so its cleanup only ever removes a folder this build made.
            guard mkdir(dir.path, 0o700) == 0 else {
                throw RuntimeError("could not reserve \(dir.path): \(String(cString: strerror(errno)))")
            }
            // Recorded BEFORE it is filled (§4.2): its base is never old.
            do { try PackStore.recordDerivedEnvironment(path: dir.path, base: base) }
            catch { rmdir(dir.path); throw error }
        } catch { return .failed("\(error)") }
        PackSeams.crash("user-env-recorded")
        let interp = baseDir + "/" + PackPythonRecipe.interpreter
        let made = runLogged([interp, "-m", "venv", "--system-site-packages", "--without-pip", dir.path],
                             env: cleanEnv(), deadline: venvDeadline, log: root.appendingPathComponent(".\(id).log"))
        guard made.ok, RuntimeFS.kind(dir.appendingPathComponent("pyvenv.cfg").path) == .regular else {
            try? RuntimeFS.removeTree(dir)
            return .failed("python -m venv failed: \(made.tail)")
        }
        if !requirements.isEmpty {
            log("reinstalling \(requirements.count) package\(requirements.count == 1 ? "" : "s")")
            if !pipInstall(dir, requirements, id: id) {
                // One at a time, to name exactly what cannot be reinstalled.
                for r in requirements { _ = pipInstall(dir, [r], id: id) }
            }
        }
        // Always (round 3, R1): every recorded project must be installed as
        // recorded, and pip's dependency check may report nothing new — the
        // new base's own packages can break a user package's requirements.
        // Round 12/13, always (also with nothing to reinstall): the candidate's
        // own listing must succeed; a project present as something other than
        // what was recorded is removed again; a final listing confirms what is
        // published; pip's dependency check runs on that final state.
        func fail(_ why: String) -> BuildOutcome { try? RuntimeFS.removeTree(dir); return .failed(why) }
        let v: Validation
        switch validate(dir: dir, entries: entries) {
        case .failure(let f): return fail("the packages of the new environment cannot be read (\(f.reason))")
        case .success(let x): v = x
        }
        if !v.unexpected.isEmpty {
            return fail("the reinstall added \(v.unexpected.joined(separator: ", ")), which your environment did not have (a pip setting such as PIP_REQUIREMENT or a requirement in pip's configuration?)")
        }
        for e in v.mismatched where !pipUninstall(dir, e.name, id: id) {
            return fail("\(e.name) was installed as a different version or build and could not be removed again")
        }
        let fin: Validation
        switch validate(dir: dir, entries: entries) {
        case .failure(let f): return fail("the packages of the new environment cannot be read after the reinstall (\(f.reason))")
        case .success(let x): fin = x
        }
        if let left = fin.mismatched.first { return fail("\(left.name) was installed as a different version or build and is still there") }
        if !fin.unexpected.isEmpty { return fail("the new environment has \(fin.unexpected.joined(separator: ", ")), which your environment did not have") }
        var failed = fin.missing
        var broken: [String] = []
        switch pipCheck(dir, id: id) {
        case .failure(let f): return fail(f.reason)
        case .success(let now):
            var old: [String] = []
            if let previous {
                switch pipCheck(previous, id: id) {
                case .failure(let f): return fail("the previous environment's \(f.reason)")
                case .success(let o): old = o
                }
            }
            for line in Set(now).subtracting(old).sorted() {
                let name = PackPythonRecipe.normalise(String(line.split(separator: " ").first ?? ""))
                let r = entries.first { $0.name == name }?.line ?? name
                if !r.isEmpty, !failed.contains(r) { failed.append(r); broken.append(r) }
            }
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
        return .built(Env(id: id, dir: dir, info: info), failed: failed, broken: broken)
    }

    /// Requirements not installed exactly as recorded, and the projects
    /// `pip check` newly reports in `dir` (compared with `previous` when it
    /// can run; `before` when the caller already has that list).
    struct Validation { var missing: [String]; var mismatched: [LayerEntry]; var unexpected: [String] = [] }

    /// Every recorded project compared with the candidate's own listing (round
    /// 13: also those whose pip command failed, which may have half-installed
    /// another version): `missing` are not installed as recorded, `mismatched`
    /// are present as another version or source. A listing failure is
    /// returned as such.
    static func validate(dir: URL, entries: [LayerEntry]) -> Result<Validation, ListFailure> {
        let have: [String: LayerEntry]
        let all: [String]
        switch listing(dir, python: dir.appendingPathComponent("bin/python").path) {
        case .failure(let f): return .failure(f)
        case .success(let l):
            have = Dictionary(l.entries.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            all = l.names
        }
        var missing: [String] = []
        var mismatched: [LayerEntry] = []
        let present = Set(all)
        for e in entries {
            guard let h = have[e.name] else {
                missing.append(e.line)
                // Round 16: installed, but not as something pip can reinstall
                // exactly (an editable copy a pip setting brought in): it is a
                // mismatch, removed and confirmed absent like any other.
                if present.contains(e.name) { mismatched.append(LayerEntry(name: e.name, line: "", ident: "not reproducible")) }
                continue
            }
            if h.line != e.line || h.ident != e.ident { missing.append(e.line); mismatched.append(h) }
        }
        // Round 14: the complete set of installed projects, not only the
        // expected ones (a pip setting such as PIP_REQUIREMENT can add more).
        let expected = Set(entries.map(\.name))
        return .success(Validation(missing: missing, mismatched: mismatched, unexpected: all.filter { !expected.contains($0) }))
    }


    /// `python -m pip check` problem lines of an env ([] when it is clean or
    /// cannot run).
    static func pipCheck(_ dir: URL, id: String) -> Result<[String], ListFailure> {
        let log = root.appendingPathComponent(".\(id)-check.log")
        defer { unlink(log.path) }
        let r = runLogged([dir.appendingPathComponent("bin/python").path, "-m", "pip", "check", "--isolated", "--disable-pip-version-check"],
                          env: ownPipEnv(ProcessInfo.processInfo.environment), deadline: 120, log: log)
        if r.ok { return .success([]) }
        // Round 14: only pip's own "problems found" exit (1) is a result; a
        // signal, the deadline or any other status is an unknown check. The
        // whole report is read, never a prefix.
        guard r.status == 1 else { return .failure(ListFailure(reason: "pip check did not finish (\(r.tail))")) }
        guard let data = try? readChecked(log.path, max: 64 * 1024 * 1024) else {
            return .failure(ListFailure(reason: "pip check's report could not be read completely"))
        }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\n").map(String.init).filter { $0.contains(" requires ") || $0.contains(" has requirement ") }
        // Round 13: a check that failed without naming a problem (it could not
        // start, its log could not be written) is an unknown result, not "clean".
        return lines.isEmpty ? .failure(ListFailure(reason: "pip check could not run (\(r.tail))")) : .success(lines)
    }

    static func pipUninstall(_ dir: URL, _ name: String, id: String) -> Bool {
        runLogged([dir.appendingPathComponent("bin/python").path, "-m", "pip", "uninstall", "--isolated", "-y", "--no-input", "--disable-pip-version-check", name],
                  env: ownPipEnv(ProcessInfo.processInfo.environment), deadline: 300, log: root.appendingPathComponent(".\(id).log")).ok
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

    enum Publish: Equatable { case published, publishedNotDurable(String), failed(String) }

    /// `current` → `v/<id>`: a fresh link renamed over it, then the folder
    /// synced. A failure AFTER the rename is not a failed switch (round 8):
    /// `current` already names the new environment, which must stay.
    static func publish(_ id: String) -> Publish {
        do { try RuntimeFS.contain(currentLink, finalMayBeSymlink: true) } catch { return .failed("\(error)") }
        let tmp = root.appendingPathComponent(".current.tmp-\(RuntimeFS.randomHex(6))")
        guard symlink("v/\(id)", tmp.path) == 0 else { return .failed("could not make the link: \(String(cString: strerror(errno)))") }
        guard rename(tmp.path, currentLink.path) == 0 else {
            let why = String(cString: strerror(errno))
            unlink(tmp.path)
            return .failed("could not switch to the new environment: \(why)")
        }
        if PackSeams.env("BRIGLIA_PACK_TEST_USER_ENV_FSYNC_FAIL") == "1" { return .publishedNotDurable("test: the folder sync failed") }
        do { try PrivateStorage.fsyncDirectory(root.path) } catch { return .publishedNotDurable("\(error)") }
        return .published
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
        guard let change = UserEnvLock.take(changeLockFile, exclusive: true, timeout: 10) else { return ([], [], true) }
        defer { change.release() }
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
    /// The environment of the pip commands Briglia runs on its own behalf
    /// (cleanup uninstall, pip check), round 16b: no user pip setting can
    /// widen them. Every PIP_* variable is dropped and pip's configuration
    /// file is bypassed (`--isolated` alone still reads PIP_CONFIG_FILE).
    static func ownPipEnv(_ base: [String: String]) -> [String: String] {
        var env = userPipEnv(base).filter { !$0.key.hasPrefix("PIP_") }
        env["PIP_CONFIG_FILE"] = "/dev/null"
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        return env
    }

    static func userPipEnv(_ base: [String: String]) -> [String: String] {
        var env = base
        env["PYTHONNOUSERSITE"] = "1"
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        if (env["PIP_DEFAULT_TIMEOUT"] ?? "").isEmpty { env["PIP_DEFAULT_TIMEOUT"] = "15" }
        return env
    }

    /// `status`: the exit status of a normal exit; nil after a signal or the
    /// deadline (round 14: an interrupted run is never read as a result).
    struct RunResult { var ok: Bool; var tail: String; var status: Int32? = nil }

    /// Output goes to a log file (no pipe can fill); the tail is returned.
    static func runLogged(_ argv: [String], env: [String: String], deadline: TimeInterval, log: URL) -> RunResult {
        guard PackCLT.resolved(argv[0]) == argv[0] else {
            return RunResult(ok: false, tail: "Python is not installed")
        }
        try? RuntimeFS.ensureDir(log.deletingLastPathComponent())
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let fh = FileHandle(forWritingAtPath: log.path) else { return RunResult(ok: false, tail: "cannot write \(log.path)") }
        defer { try? fh.close() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        #if os(macOS)
        let front = log.deletingLastPathComponent().appendingPathComponent(".tools-\(UUID().uuidString)")
        guard !front.path.contains(":"), mkdir(front.path, 0o700) == 0 else {
            return RunResult(ok: false, tail: "could not prepare the Python worker's PATH")
        }
        defer { try? FileManager.default.removeItem(at: front) }
        var worker = env
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        do { worker["PATH"] = try PackCLT.workerPath(env, front: front, cwd: cwd) }
        catch { return RunResult(ok: false, tail: "\(error)") }
        p.environment = worker
        #else
        p.environment = env
        #endif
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
        let exited = p.terminationReason == .exit
        return RunResult(ok: exited && p.terminationStatus == 0, tail: exited ? tail : "stopped by signal \(p.terminationStatus)",
                         status: exited ? p.terminationStatus : nil)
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
        // Round 12: only a confirmed removal of the old Python lets a rebuild
        // drop packages without --accept-missing; an error checking it keeps
        // the environment as it is.
        let oldState = baseState(cur.info.base)
        if case .unknown(let why) = oldState {
            return .failed("the previous Python of your environment could not be checked (\(why)); it stays as it is")
        }
        let oldUsable = oldState == .usable
        // The hold only spares a still-working environment repeated attempts;
        // one whose Python is gone is always rebuilt (round 1, R7).
        if !force, oldUsable, let s = loadState(), s.base == sel.gen, Date().timeIntervalSince(s.failedAt) < failureHoldSeconds { return .held }
        // The selected pack's interpreter reads the old environment's metadata
        // (round 12), so the listing works even when the old Python is gone.
        let selPython = selDir + "/" + PackPythonRecipe.interpreter
        for _ in 0..<3 {
            // The snapshot, under the change lock: no launcher change runs.
            guard let snap = UserEnvLock.take(changeLockFile, exclusive: true) else { return .busy }
            let taken = snapshot(cur, python: selPython)
            snap.release()
            guard case .success(let mark) = taken else {
                let why: String
                if case .failure(let f) = taken { why = f.reason } else { why = "" }
                let text = "the packages of your Python environment cannot be read completely (\(why)); it stays as it is"
                let first = loadState()
                saveState(State(failedAt: Date(), base: sel.gen, failed: [], notified: true))
                if first?.base != sel.gen { notify("⚠️ Your Python environment could not be moved to the new Python: \(text). `briglia-toolchain python-env rebuild` tries again.") }
                return .failed(text)
            }
            let entries = mark.listing.entries
            let reqs = entries.map(\.line)
            let outcome = build(base: sel.gen, baseDir: selDir, entries: entries, previous: oldUsable ? cur.dir : nil, log: log)
            PackSeams.pause("user-env-before-switch")
            // Every outcome is decided under the change lock again, from the
            // same snapshot (round 8): a failure is not recorded, and nothing is
            // switched, when the environment changed meanwhile; the whole
            // rebuild starts again instead. The final observation here is the
            // cutoff for changes made outside the launchers.
            guard let change = UserEnvLock.take(changeLockFile, exclusive: true, timeout: 10) else {
                if case .built(let env, _, _) = outcome { deleteEnv(env.id) }
                return .busy
            }
            defer { change.release() }
            guard case .success(let again) = snapshot(cur, python: selPython), again == mark else {
                if case .built(let env, _, _) = outcome { deleteEnv(env.id) }
                log("your Python environment changed while it was being rebuilt; starting again")
                continue
            }
            switch outcome {
            case .failed(let why):
                let first = loadState()
                saveState(State(failedAt: Date(), base: sel.gen, failed: reqs, notified: true))
                if first?.base != sel.gen { notify("⚠️ Your Python environment could not be moved to the new Python (\(why)); it stays as it is. `briglia-toolchain python-env rebuild` tries again.") }
                return .failed(why)
            case .built(var env, let built, let broken):
                // Projects whose recorded source pip cannot install again
                // exactly count as not reinstalled (round 12), by name.
                let failed = mark.listing.unreproducible + built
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
                do {
                    let omitted = failed.filter { !broken.contains($0) }
                    try writeState(env.id, EnvState(missing: omitted.isEmpty ? nil : omitted))
                    try PrivateStorage.writeAtomically(try coding.encoder.encode(env.info), to: env.dir.appendingPathComponent(completeName), mode: 0o600)
                } catch {
                    deleteEnv(env.id)
                    return .failed("\(error)")
                }
                switch publish(env.id) {
                case .failed(let why):
                    deleteEnv(env.id)
                    return .failed(why)
                case .publishedNotDurable(let why):
                    // `current` already names the new environment: it stays.
                    log("your Python environment switched, but the folder could not be synced (\(why))")
                case .published:
                    break
                }
                saveState(nil)
                if !failed.isEmpty {
                    // Round 16b: the notice matches what was published: omitted
                    // projects apart from installed ones whose dependencies broke.
                    let omitted = failed.filter { !broken.contains($0) }
                    var parts: [String] = []
                    if !omitted.isEmpty {
                        parts.append("without \(names(omitted)), which could not be reinstalled; install \(omitted.count == 1 ? "it" : "them") again with pip when possible")
                    }
                    if !broken.isEmpty {
                        parts.append("with \(names(broken)) installed, but \(broken.count == 1 ? "its" : "their") dependencies no longer fit the new Python; run `pip check`")
                    }
                    notify("⚠️ Your Python environment moved to the new Python " + parts.joined(separator: "; and ") + ".")
                    return .switchedWithout(failed)
                }
                return .rebuilt(reinstalled: reqs.count)
            }
        }
        return .busy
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
    /// The old base, decided (round 12): `gone` only when its removal is
    /// confirmed (no use sidecar, no generation, a removal underway, or no
    /// interpreter file); a lock or file error is `unknown`, never "gone".
    enum BaseState: Equatable { case usable, gone, unknown(String) }

    static func baseState(_ g: PackGenRef) -> BaseState {
        let use = PackStorePaths.genSidecar(g.pin, g.generation, "use")
        let f: PackFlock
        switch PackFlock.take(use, mode: .shared, create: false) {
        case .locked(let l): f = l
        case .absent: return .gone
        case .busy: return .unknown("its Python is being changed right now")
        case .failed(let why): return .unknown(why)
        }
        defer { f.release() }
        // Round 13: the generation's own known paths, each read with its error
        // kept (a folder listing that fails is never "no generation").
        enum Seen { case present(stat), absent, error(String) }
        func look(_ path: String) -> Seen {
            var st = stat()
            if lstat(path, &st) == 0 { return .present(st) }
            let e = errno
            return (e == ENOENT || e == ENOTDIR) ? .absent : .error("\(path): \(String(cString: strerror(e)))")
        }
        let dir = PackStorePaths.genDir(g.pin, g.generation)
        switch look(dir.path) {
        case .absent: return .gone
        case .error(let why): return .unknown(why)
        case .present(let st): if (st.st_mode & S_IFMT) != S_IFDIR { return .unknown("its Python's folder is not a folder") }
        }
        switch look(PackStorePaths.genSidecar(g.pin, g.generation, "removing").path) {
        case .present: return .gone
        case .error(let why): return .unknown(why)
        case .absent: break
        }
        let complete = PackStorePaths.genSidecar(g.pin, g.generation, "complete")
        switch look(complete.path) {
        case .absent: return .gone
        case .error(let why): return .unknown(why)
        case .present: break
        }
        do {
            guard let m = try PackStore.readMarker(complete, headerOnly: true) else { return .unknown("its Python's record is empty") }
            if m.pinDigest != g.digest || m.generation != g.generation { return .gone }
        } catch { return .unknown("its Python's record cannot be read (\(error))") }
        switch look(dir.appendingPathComponent(PackPythonRecipe.interpreter).path) {
        case .absent: return .gone
        case .error(let why): return .unknown(why)
        case .present(let st): return (st.st_mode & S_IFMT) == S_IFREG ? .usable : .gone
        }
    }

    static func baseUsable(_ g: PackGenRef) -> Bool { baseState(g) == .usable }

    static func names(_ reqs: [String], limit: Int? = 5) -> String {
        let n = reqs.map { r -> String in
            if r.hasPrefix("-e ") { return String(r.dropFirst(3)) }
            if r.hasPrefix("removing ") { return String(r.dropFirst(9)) + " (removal)" }
            return String(r.split(separator: "=").first ?? Substring(r)).split(separator: " ").first.map(String.init) ?? r
        }
        guard let limit, n.count > limit else { return n.joined(separator: ", ") }
        return n.prefix(limit).joined(separator: ", ") + " and \(n.count - limit) more"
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
            _ = rebuild(table: table, notify: { noticeSink?($0) })
            runLock.lock(); running = false; runLock.unlock()
        }
        return true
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
    static func findSystemPython(path: String, own: Set<String>) -> String? {
        for d in path.split(separator: ":").map(String.init) where !d.isEmpty && !own.contains(d) {
            let f = d + "/python3"
            var st = stat()
            guard stat(f, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, access(f, X_OK) == 0,
                  let tool = PackCLT.pythonForProbe(f),
                  PackLaunchers.header(of: tool) == nil, !PackLaunchers.isLegacyPythonWrapper(tool) else { continue }
            return tool
        }
        return nil
    }

    /// Written with the launchers (assistant start, setup); only when it
    /// changed.
    static func recordSystemPython(_ c: PackLaunchers.Context, agentPath: String) {
        let own: Set<String> = [c.binDir.path, c.fallbackDir.path, currentBin.path, RuntimePaths.binDir.path, RuntimePaths.fallbackBinDir.path]
        let found = findSystemPython(path: agentPath, own: own)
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
        return PackCLT.pythonForProbe(p)
    }

    enum ProjectLaunch {
        case none, unavailable
        case run([String])
    }

    /// Once a project is selected, a failed interpreter lookup must never
    /// redirect a package operation to Briglia's or the system's Python.
    static func activatedVenvProgram(_ command: String, args: [String],
                                     environment: [String: String] = ProcessInfo.processInfo.environment) -> ProjectLaunch {
        guard let v = environment["VIRTUAL_ENV"], v.hasPrefix("/"), RuntimeFS.kind(v + "/pyvenv.cfg") == .regular else { return .none }
        if let real = PackStore.realPath(v), let mine = PackStore.realPath(root.path), real == mine || real.hasPrefix(mine + "/") { return .none }
        let direct = v + "/bin/" + command
        let program = isPip(command) && access(direct, X_OK) != 0 ? [v + "/bin/python", "-m", "pip"] : [direct]
        #if os(macOS)
        guard let launch = PackCLT.projectLaunch(program + args, environment: environment) else { return .unavailable }
        return .run(launch)
        #else
        return access(program[0], X_OK) == 0 ? .run(program + args) : .none
        #endif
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
        let n = installedCount(env.dir)
        return "🐍 Your Python environment: \(n) package\(n == 1 ? "" : "s") you installed, \(PackStatusText.mb(bytes(env)))"
    }

    static func detailLines(table: PackPinTable) -> [String] {
        guard let env = current() else {
            return ["  your Python environment: not made yet (the first python3, pip or briglia-python run makes it)", systemPythonLine]
        }
        let n = installedCount(env.dir)
        var out = ["  your Python environment: \(n) package\(n == 1 ? "" : "s") you installed, \(PackStatusText.mb(bytes(env))), on python \(env.info.base.version) g\(env.info.base.generation)"]
        out.append(systemPythonLine)
        // Never merged (round 8): what the previous environment has that this
        // one lacks (changed there after the move) is shown, for the user to
        // install again if wanted.
        if let from = env.info.from, info(from) != nil {
            let here = layerMap(env.dir), there = layer(envDir(from), python: env.python)
            let only = there.filter { here[$0.name] == nil }.map(\.line)
            if !only.isEmpty {
                out.append("  in your previous Python environment but not in this one (`pip install` them here if you need them): \(names(only, limit: nil))")
            }
        }
        switch envState(env.id) {
        case .some(let st):
            if let m = st.missing, !m.isEmpty { out.append("  not reinstalled after the last Python update: \(names(m))") }
        case .none:
            out.append("  ⚠️ the record of this environment (\(stateName)) cannot be read")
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
