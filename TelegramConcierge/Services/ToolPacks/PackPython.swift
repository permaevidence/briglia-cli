import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The python pack's install recipe (private toolchain plan §4.2, M2)
//
// One folder holds the interpreter and the locked packages, shared by every
// assistant. The pin's artifacts are the python-build-standalone archive
// (extracted like any other) and one wheel per locked package (never
// extracted: Briglia's own downloader fetches each one, checks size and
// SHA-256 before use, and stages it under `<scratch>/wheels/`). Then, as
// supervised workers running the CANDIDATE's own interpreter (installer
// authority, §7.3):
//   1. the compiled lock is re-hashed against `lockSha256` and written to
//      `<scratch>/requirements.lock`, re-read and re-hashed; only that copy
//      is passed to pip, OFFLINE: --no-index --find-links <wheels>
//      --require-hashes --no-deps --only-binary=:all:, isolated
//      (PIP_CONFIG_FILE=/dev/null, PIP_NO_INPUT=1, --isolated, -I);
//   2. the standard library is compiled once (the payload is read-only
//      afterwards, so nothing could cache byte code later);
//   3. an EXTERNALLY-MANAGED marker makes `pip install` in the bare pack
//      point to Briglia's pip (the user's environment, M2b) instead of
//      "permission denied".
// Validation, quarantine, read-only, the self-test (§7.4) and publication
// (members recorded at install) follow as for every pack.

enum PackPythonRecipe {
    static let interpreter = "python/bin/python3.14"
    static let stdlib = "python/lib/python3.14"
    static let pipDeadline: TimeInterval = 900
    static let compileDeadline: TimeInterval = 600

    /// pip reads this to refuse installs into the pack (PEP 668); continuation
    /// lines are indented, as pip's parser needs.
    static let externallyManaged = """
    [externally-managed]
    Error=This is Briglia's own Python: it is shared and read-only.
     To add packages, use Briglia's pip (or python3 -m pip, briglia-python -m pip):
       pip install <package>
     They go into your own Python environment, which keeps pandas, matplotlib
     and the other packages Briglia ships.

    """

    /// A plain wheel file name (`<name>-<version>[-<build>]-<py>-<abi>-<platform>.whl`).
    static func isPlainWheelName(_ s: String) -> Bool {
        guard s.hasSuffix(".whl"), !s.hasPrefix("."), s.count <= 255, !s.contains("/") else { return false }
        let parts = s.dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5 || parts.count == 6, parts.allSatisfy({ !$0.isEmpty }) else { return false }
        return s.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._+-!".unicodeScalars.contains($0)
        }
    }

    /// `<name>-<version>` of a wheel, the name normalised (PEP 503).
    static func wheelIdentity(_ s: String) -> (name: String, version: String)? {
        guard isPlainWheelName(s) else { return nil }
        let parts = s.dropLast(4).split(separator: "-", omittingEmptySubsequences: false)
        return (normalise(String(parts[0])), String(parts[1]))
    }

    static func normalise(_ n: String) -> String {
        n.lowercased().replacingOccurrences(of: "[-_.]+", with: "-", options: .regularExpression)
    }

    struct LockRow: Equatable { var name: String; var version: String; var sha256: String }

    /// The rows of a pack lock (`# briglia-python-pack-lock v1`, then
    /// `name==version --hash=sha256:<hex>` lines); nil when malformed.
    static func parseLock(_ text: String) -> [LockRow]? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "# briglia-python-pack-lock v1" else { return nil }
        var out: [LockRow] = []
        for l in lines.dropFirst() where !l.isEmpty && !l.hasPrefix("#") {
            let parts = l.split(separator: " ")
            guard parts.count == 2, let eq = parts[0].range(of: "=="), parts[1].hasPrefix("--hash=sha256:") else { return nil }
            let name = String(parts[0][..<eq.lowerBound]), version = String(parts[0][eq.upperBound...])
            let h = String(parts[1].dropFirst("--hash=sha256:".count))
            guard !name.isEmpty, !version.isEmpty, PackPin.validDigest(h) else { return nil }
            out.append(LockRow(name: normalise(name), version: version, sha256: h))
        }
        guard Set(out.map(\.name)).count == out.count else { return nil }
        return out
    }

    /// The compiled lock binds exactly the pin's wheel artifacts; nil when
    /// it does, otherwise why not.
    static func lockProblem(_ pp: PackPlatformPin) -> String? {
        guard let text = pp.lockText, let want = pp.lockSha256 else { return "the pin carries no compiled Python lock" }
        guard RuntimeFS.sha256(Data(text.utf8)) == want else { return "the compiled Python lock does not match its fingerprint" }
        guard let rows = parseLock(text) else { return "the compiled Python lock cannot be read" }
        var wheels: [LockRow] = []
        for a in pp.artifacts where a.kind == "wheel" {
            guard let id = wheelIdentity(a.name) else { return "\(a.name) is not a plain wheel file name" }
            wheels.append(LockRow(name: id.name, version: id.version, sha256: a.sha256))
        }
        let key: (LockRow) -> String = { "\($0.name) \($0.version) \($0.sha256)" }
        guard rows.map(key).sorted() == wheels.map(key).sorted() else {
            return "the compiled Python lock and the pinned wheels disagree"
        }
        return nil
    }

    static func wheelsDir(_ scratch: URL) -> URL { scratch.appendingPathComponent("wheels", isDirectory: true) }

    /// A verified wheel goes to `<scratch>/wheels/<its name>` (pip reads the
    /// platform tags from the file name), never extracted by Briglia.
    static func stageWheel(_ a: PackArtifact, file: URL, scratch: URL) throws {
        guard isPlainWheelName(a.name) else {
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "\(a.name) is not a plain wheel file name"])
        }
        try PackQuarantine.strip(file)
        let dir = wheelsDir(scratch)
        try PackFS.ensureDir(dir)
        let dest = dir.appendingPathComponent(a.name)
        guard RuntimeFS.kind(dest.path) == .absent else {
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "two wheels named \(a.name)"])
        }
        guard rename(file.path, dest.path) == 0 else {
            throw PackRecipeFailure(step: .unpack, cause: .store_error,
                                    details: ["reason": "could not stage \(a.name): \(String(cString: strerror(errno)))"])
        }
    }

    /// Step 1's lock copy: re-hashed after it is written, and only then used.
    static func writeLockCopy(_ pp: PackPlatformPin, scratch: URL) throws -> URL {
        if let why = lockProblem(pp) {
            throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["reason": why])
        }
        let url = scratch.appendingPathComponent("requirements.lock")
        try PackFS.write(Data(pp.lockText!.utf8), to: url)
        PackSeams.pause("python-lock-written")
        guard let back = FileManager.default.contents(atPath: url.path), RuntimeFS.sha256(back) == pp.lockSha256 else {
            throw PackRecipeFailure(step: .unpack, cause: .store_error,
                                    details: ["reason": "the lock copy changed after it was written"])
        }
        return url
    }

    /// The environment of the pip and compile workers.
    static func pipEnv(_ scratch: URL) -> [String: String] {
        var env = PackRecipe.workerEnv(scratch.path)
        env["PIP_CONFIG_FILE"] = "/dev/null"
        env["PIP_NO_INPUT"] = "1"
        env["PIP_DISABLE_PIP_VERSION_CHECK"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        return env
    }

    static func pipArgv(python: String, wheels: URL, lock: URL) -> [String] {
        [python, "-I", "-m", "pip", "install", "--isolated", "--no-cache-dir", "--disable-pip-version-check", "--no-input",
         "--no-index", "--find-links", wheels.path, "--require-hashes", "--no-deps", "--only-binary=:all:",
         "--no-warn-script-location", "--progress-bar", "off", "-r", lock.path]
    }

    /// Steps 1–3 on the candidate generation (after the interpreter archive
    /// is extracted and every wheel staged).
    static func install(_ pp: PackPlatformPin, gen: URL, scratch: URL, runner: PackWorkerRunner) throws {
        let lock = try writeLockCopy(pp, scratch: scratch)
        let python = gen.appendingPathComponent(interpreter)
        var st = stat()
        guard lstat(python.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                    details: ["reason": "the interpreter archive has no regular file \(interpreter)"])
        }
        PackSeams.crash("before-pip")
        let pip = runner.run(PackWorkerSpec(step: "pip", argv: pipArgv(python: python.path, wheels: wheelsDir(scratch), lock: lock),
                                            cwd: scratch.path, env: pipEnv(scratch), deadline: pipDeadline, stdoutConsumer: nil, poll: nil))
        try check(pip, step: "pip")
        PackSeams.crash("after-pip")
        let cc = runner.run(PackWorkerSpec(step: "compileall",
                                           argv: [python.path, "-I", "-m", "compileall", "-q", "-j", "0", gen.appendingPathComponent(stdlib).path],
                                           cwd: scratch.path, env: pipEnv(scratch), deadline: compileDeadline, stdoutConsumer: nil, poll: nil))
        try check(cc, step: "compileall")
        try PackFS.write(Data(externallyManaged.utf8), to: gen.appendingPathComponent(stdlib).appendingPathComponent("EXTERNALLY-MANAGED"))
    }

    static func check(_ r: PackWorkerResult, step: String) throws {
        if !r.survivors.isEmpty {
            throw PackRecipeFailure(step: .unpack, cause: .survivors_unconfirmed,
                                    details: ["step": step, "pids": r.survivors.map { "\($0.pid)" }.joined(separator: ",")])
        }
        switch r.end {
        case .exited(0): return
        case .cancelled: throw PackRecipeFailure(step: .unpack, cause: .cancelled, details: ["step": step])
        case .timedOut: throw PackRecipeFailure(step: .unpack, cause: .timeout, details: ["step": step, "stderr_tail": PackRedact.tail(r.stderrTail)])
        case .aborted(let why), .notStarted(let why):
            throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["step": step, "reason": why])
        case .exited(let c):
            throw PackRecipeFailure(step: .unpack, cause: .package_install_failed,
                                    details: ["step": step, "exit_code": "\(c)", "stderr_tail": PackRedact.tail(r.stderrTail)],
                                    userAction: incompatibleHint(r.stderrTail))
        case .signaled(let s):
            throw PackRecipeFailure(step: .unpack, cause: .package_install_failed,
                                    details: ["step": step, "signal": "\(s)", "stderr_tail": PackRedact.tail(r.stderrTail)])
        }
    }

    /// pip refusing a wheel for this system (an older macOS or glibc than the
    /// lock's floor) needs the person, not a retry.
    static func incompatibleHint(_ stderr: String) -> String? {
        guard stderr.contains("is not a supported wheel on this platform") || stderr.contains("No matching distribution found") else { return nil }
        #if os(macOS)
        return "This Mac is older than Briglia's Python packages need (macOS 14 or newer)."
        #else
        return "This system's C library is older than Briglia's Python packages need (glibc 2.28 or newer)."
        #endif
    }
}
