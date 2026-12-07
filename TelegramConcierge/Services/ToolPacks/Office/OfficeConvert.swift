import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - `briglia __office-convert` (plan §32.5)
//
// One conversion: resolve the engine (never a second one), a run folder
// with a scratch copy of the input and a fresh profile, the engine as a
// recorded and bounded process group, the output checked and published
// without replacing anything, the folder removed in every case.

struct OfficeConvertResult: Codable, Equatable, Sendable {
    var ok: Bool
    var engine: String = "libreoffice"
    var engineVersion: String?
    var source: String?
    var output: String?
    var format: String?
    var pages: Int?
    var seconds: Double?
    var limitations: [String]?
    var error: String?
    var cause: String?
    var detail: String?
    var userAction: String?
    /// §32.4: on every failure, whether the user (not the agent) must act
    /// first, e.g. install system libraries with sudo (Codex r1, P2).
    var userMustAct: Bool?
    var next: [String]?
    var progress: String?
    var report: PackFailureReport?
    /// Plan §35.3: a cooling-down install says when Briglia tries again.
    var retryAfter: String?

    enum CodingKeys: String, CodingKey {
        case ok, engine, source, output, format, pages, seconds, limitations, error, cause, detail, next, progress, report
        case engineVersion = "engine_version", userAction = "user_action", userMustAct = "user_must_act", retryAfter = "retry_after"
    }

    static func failed(_ f: OfficeFailure) -> OfficeConvertResult {
        OfficeConvertResult(ok: false, error: f.error, cause: f.cause, detail: f.detail, userAction: f.userAction,
                            userMustAct: f.userMustAct, next: f.next.isEmpty ? nil : f.next, progress: f.progress, report: f.report,
                            retryAfter: f.retryAfter)
    }

    static func bad(_ cause: String, _ detail: String) -> OfficeConvertResult {
        OfficeConvertResult(ok: false, error: "bad_request", cause: cause, detail: detail, userMustAct: false)
    }

    var json: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var out = self
        if !out.ok && out.userMustAct == nil { out.userMustAct = false }
        return (try? enc.encode(out)).map { String(decoding: $0, as: UTF8.self) } ?? #"{"ok":false,"error":"conversion_failed","user_must_act":false}"#
    }
}

enum OfficeConvert {
    /// The closed list of target formats (§32.5).
    static let formats = ["pdf", "docx", "odt", "rtf", "txt", "html", "xlsx", "ods", "csv", "pptx", "odp"]
    static var deadline: TimeInterval = 120
    static var launchCheckDeadline: TimeInterval = 30

    /// Every conversion's arguments; `-env:UserInstallation` names the run's
    /// fresh profile (the user's own profile is never named).
    static func arguments(profile: URL, format: String, outDir: URL, input: URL) -> [String] {
        ["-env:UserInstallation=\(profile.absoluteString)", "--headless", "--norestore", "--nologo", "--nodefault", "--nolockcheck",
         "--convert-to", format, "--outdir", outDir.path, input.path]
    }

    /// The engine's whole environment: nothing else is inherited.
    static func environment(run: OfficeRunFolder, engine: OfficeEngine, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env: [String: String] = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": run.dir.path + "/"]
        if let lang = inherited["LANG"] { env["LANG"] = lang }
        for (k, v) in engine.env { env[k] = v }
        for (k, v) in bytecodeEnv(run) { env[k] = v }
        #if os(Linux)
        env["SAL_USE_VCLPLUGIN"] = "svp"        // headless, no display needed
        #endif
        return env
    }

    /// §32.13: LibreOffice's embedded Python never writes bytecode into the
    /// app (an installed app's seal stays intact) and never reads the
    /// bundle's own `__pycache__` (a tolerated deviation is never executed):
    /// its cache is the run folder's, and nothing is written there either.
    static func bytecodeEnv(_ run: OfficeRunFolder) -> [String: String] {
        ["PYTHONDONTWRITEBYTECODE": "1", "PYTHONPYCACHEPREFIX": run.dir.appendingPathComponent("pycache").path]
    }

    // MARK: request checks (before anything runs)

    /// The resolved input (a regular file) and format, or the bad request.
    enum Validated: Equatable { case ok(URL, String), bad(OfficeConvertResult) }

    static func validate(input: URL, output: URL, format: String?) -> Validated {
        guard let real = PackStore.realPath(input.path), RuntimeFS.kind(real) == .regular else {
            return .bad(.bad("input", "the input \(input.path) is not a readable regular file"))
        }
        let fmt = (format ?? output.pathExtension).lowercased()
        guard formats.contains(fmt) else {
            return .bad(.bad("format", "the format \(fmt.isEmpty ? "(none)" : fmt) is not one of \(formats.joined(separator: ", "))"))
        }
        guard RuntimeFS.kind(output.path) == .absent else { return .bad(.bad("output_exists", "\(output.path) already exists")) }
        let parent = output.deletingLastPathComponent().path
        guard RuntimeFS.kind(parent) == .directory, access(parent, W_OK) == 0 else {
            return .bad(.bad("output_folder", "the folder \(parent) does not exist or is not writable"))
        }
        return .ok(URL(fileURLWithPath: real), fmt)
    }

    // MARK: the conversion

    static func convert(input: URL, output: URL, format: String?, cancel: OfficeCancel, table: PackPinTable = PackPinTable.compiled) -> OfficeConvertResult {
        let started = Date()
        let source: URL, fmt: String
        switch validate(input: input, output: output, format: format) {
        case .bad(let r): return r
        case .ok(let s, let f): (source, fmt) = (s, f)
        }
        let engine: OfficeEngine
        switch OfficeEngine.resolve(table: table, origin: "launcher") {
        case .unavailable(let f): return .failed(f)
        case .ready(let e): engine = e
        }
        defer { engine.release() }
        if let f = prepare(engine, cancel: cancel) { return .failed(f) }
        var r = runOne(engine, source: source, output: output, format: fmt, cancel: cancel)
        r.seconds = ((Date().timeIntervalSince(started)) * 100).rounded() / 100
        recordLast(r)
        return r
    }

    /// The first-use launch check (macOS) and self-test (§32.5), once per
    /// engine identity and font configuration.
    static func prepare(_ engine: OfficeEngine, cancel: OfficeCancel) -> OfficeFailure? {
        if engine.needsLaunchCheck {
            if let f = launchCheck(engine, cancel: cancel) { return f }
            OfficeRecords.recordLaunch(engine.identity)
        }
        if !OfficeRecords.passed(engine) {
            if let f = OfficeSelfTest.run(engine, cancel: cancel) { return f }
            OfficeRecords.recordPass(engine)
        }
        return nil
    }

    static func launchCheck(_ engine: OfficeEngine, cancel: OfficeCancel) -> OfficeFailure? {
        let run: OfficeRunFolder
        do { run = try OfficeRunFolder.create() } catch { return OfficeFailure(error: "conversion_failed", cause: "run_folder", detail: "\(error)") }
        var proven = true
        defer { run.remove(engineProvenGone: proven) }
        let r = OfficeProcess.run(engine.executable, ["-env:UserInstallation=\(run.profile.absoluteString)", "--headless", "--terminate_after_init"],
                                  env: environment(run: run, engine: engine), cwd: run.dir.path, stdio: .files(run.dir),
                                  deadline: launchCheckDeadline, cancel: cancel, record: run.recordEngine, verify: engine.verify)
        proven = r.survivors.isEmpty
        switch r.end {
        case .exited(0): return nil
        case .cancelled: return OfficeFailure(error: "cancelled", detail: "the conversion was cancelled")
        case .timedOut:
            return OfficeFailure(error: "user_app_needs_first_open", cause: "launch_check_timeout",
                                 detail: "LibreOffice \(engine.version) did not start within \(Int(launchCheckDeadline)) s (macOS may be waiting for a first-open approval)",
                                 userAction: "Open LibreOffice once from the Applications folder, then try again.", next: ["open LibreOffice once"])
        case .refused(let why):
            return OfficeFailure(error: "engine_unavailable", cause: "app_changed", detail: "the LibreOffice that started is not the checked one: \(why)",
                                 next: ["run the same command again"])
        default:
            return OfficeFailure(error: "user_app_needs_first_open", cause: "launch_check_failed",
                                 detail: "LibreOffice \(engine.version) did not start (\(r.end)): \(tail(r.stderr))",
                                 userAction: "Open LibreOffice once from the Applications folder, then try again.", next: ["open LibreOffice once"])
        }
    }

    /// One conversion in its own run folder; `output` must not exist.
    static func runOne(_ engine: OfficeEngine, source: URL, output: URL, format: String, cancel: OfficeCancel) -> OfficeConvertResult {
        var base = OfficeConvertResult(ok: false, engineVersion: engine.version, source: engine.source, format: format)
        let run: OfficeRunFolder
        do { run = try OfficeRunFolder.create() } catch {
            base.error = "conversion_failed"; base.cause = "run_folder"; base.detail = "\(error)"; return base
        }
        var proven = true
        defer { run.remove(engineProvenGone: proven) }
        // §34.7: no network, no macros; never run without the profile file.
        if let why = OfficeProfile.write(profile: run.profile) {
            base.error = "engine_unavailable"; base.cause = "profile_unwritable"
            base.detail = "Briglia could not prepare LibreOffice's network-off settings (\(why)); nothing was converted"
            return base
        }
        var limitations = ["LibreOffice converted a copy of the input, so links relative to its folder do not resolve",
                           "linked images, external graphics and web formulas are not fetched (LibreOffice runs with its network off)"]
        if let fonts = engine.fontsDir {
            let user = run.profile.appendingPathComponent("user", isDirectory: true)
            if (mkdir(user.path, 0o700) != 0 && errno != EEXIST) || symlink(fonts, user.appendingPathComponent("fonts").path) != 0 {
                limitations.append("Briglia's fonts could not be offered to LibreOffice; system fonts were used")
            }
        } else if engine.source == "app" {
            limitations.append("Briglia's fonts are not installed yet; system fonts were used")
        }
        base.limitations = limitations
        let copy = run.inDir.appendingPathComponent(safeName(source.lastPathComponent))
        do { try FileManager.default.copyItem(at: source, to: copy) } catch {
            base.error = "bad_request"; base.cause = "input"; base.detail = "the input could not be copied: \(error.localizedDescription)"; return base
        }
        let env = environment(run: run, engine: engine).merging(OfficeFonts.prepare(engine, run: run)) { $1 }
        let r = OfficeProcess.run(engine.executable, arguments(profile: run.profile, format: format, outDir: run.out, input: copy),
                                  env: env, cwd: run.dir.path, stdio: .files(run.dir),
                                  deadline: deadline, cancel: cancel, record: run.recordEngine, verify: engine.verify)
        proven = r.survivors.isEmpty
        switch r.end {
        case .cancelled:
            base.error = "cancelled"; base.detail = "the conversion was cancelled"; return base
        case .timedOut:
            base.error = "timeout"; base.detail = "LibreOffice did not finish within \(Int(deadline)) s; its processes were stopped"; return base
        case .refused(let why):
            base.error = "engine_unavailable"; base.cause = "app_changed"; base.detail = why; return base
        case .notStarted(let why):
            base.error = "conversion_failed"; base.cause = "not_started"; base.detail = why; return base
        default: break
        }
        if !r.survivors.isEmpty {
            base.error = "conversion_failed"; base.cause = "survivors"
            base.detail = "LibreOffice processes could not be proven gone: \(r.survivors.map { "\($0.pid)" }.joined(separator: ","))"
            return base
        }
        // LibreOffice names its output after the (never hidden) input copy;
        // a dot file is a by-product (fontconfig's `.uuid`), not an output.
        let produced = PackFS.namesAnywhere(run.out).filter { !$0.hasPrefix(".") }
        guard produced.count == 1, let name = produced.first else {
            base.error = "conversion_failed"; base.cause = produced.isEmpty ? "no_output" : "several_outputs"
            base.detail = "LibreOffice ended (\(r.leaderEnd.map { "\($0)" } ?? "?")) with \(produced.count) output files [\(produced.prefix(4).joined(separator: ", "))]: \(tail(r.stderr))"
            return base
        }
        let file = run.out.appendingPathComponent(name)
        guard RuntimeFS.kind(file.path) == .regular, let data = FileManager.default.contents(atPath: file.path) else {
            base.error = "conversion_failed"; base.cause = "no_output"; base.detail = "the output is not a regular file"; return base
        }
        if let why = OfficePDF.formatProblem(data, format: format) {
            base.error = "conversion_failed"; base.cause = "bad_output"; base.detail = why; return base
        }
        if format == "pdf" {
            guard let n = OfficePDF.pages(file) else {
                base.error = "conversion_failed"; base.cause = "bad_output"; base.detail = "the PDF does not open or has no page"; return base
            }
            base.pages = n
        }
        switch publish(data, to: output) {
        case .published: break
        case .exists:
            base.error = "bad_request"; base.cause = "output_exists"; base.detail = "\(output.path) appeared during the conversion; it was not replaced"; return base
        case .failed(let why):
            base.error = "conversion_failed"; base.cause = "publish"; base.detail = why; return base
        }
        base.ok = true
        base.output = output.path
        return base
    }

    static func safeName(_ n: String) -> String {
        let s = n.replacingOccurrences(of: "/", with: "_")
        return (s.isEmpty || s.hasPrefix(".")) ? "input" + (s.isEmpty ? "" : s) : s
    }

    static func tail(_ d: Data) -> String { PackRedact.tail(String(decoding: d.suffix(1500), as: UTF8.self)) }

    // MARK: publication without replacing anything

    enum Published: Equatable { case published, exists, failed(String) }

    /// Test hook (dev builds only; the release-configuration check proves it
    /// inert): an errno to fail the named publication step with.
    nonisolated(unsafe) static var publishFaultForTesting: ((String) -> Int32?)?
    private static func fault(_ step: String) -> Int32? {
        guard PackSeams.isDev, let f = publishFaultForTesting else { return nil }
        return f(step)
    }

    /// A temporary file in the target's folder (O_EXCL), flushed, then
    /// `link`ed to the target (fails if it exists). Where the file system
    /// has no hard links, a rename that never replaces (RENAME_EXCL /
    /// RENAME_NOREPLACE); where that is missing too, nothing is published.
    /// The target never exists half-written, and a failed staging leaves
    /// no temporary file (Codex implementation review r1, P2).
    static func publish(_ data: Data, to target: URL) -> Published {
        let dir = target.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".briglia-office-\(UUID().uuidString.lowercased()).tmp")
        let mask = umask(0); umask(mask)
        let mode = mode_t(0o666) & ~mask
        func stage(_ path: String) -> String? {
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { return String(cString: strerror(errno)) }
            var problem: Int32?
            if let f = fault("write") { problem = f } else {
                let ok = data.withUnsafeBytes { buf -> Bool in
                    var off = 0
                    while off < buf.count {
                        let n = Darwin_or_Glibc_write(fd, buf.baseAddress! + off, buf.count - off)
                        if n < 0 { if errno == EINTR { continue }; return false }
                        off += n
                    }
                    return true
                }
                if !ok { problem = errno }
            }
            if problem == nil { if let f = fault("fsync") { problem = f } else if fsync(fd) != 0 { problem = errno } }
            if problem == nil { if let f = fault("fchmod") { problem = f } else if fchmod(fd, mode) != 0 { problem = errno } }
            // A delayed write error can surface at close (Codex r2): it fails
            // the staging like any other, the earlier error kept first.
            let closeErr: Int32 = close(fd) == 0 ? 0 : errno
            let closed: Int32 = fault("close") ?? closeErr
            if problem == nil, closed != 0 { problem = closed }
            guard let problem else { return nil }
            unlink(path)
            return String(cString: strerror(problem))
        }
        if let e = stage(tmp.path) { return .failed("cannot write in \(dir.path): \(e)") }
        defer { unlink(tmp.path) }
        let linked: Int32 = fault("link") ?? (link(tmp.path, target.path) == 0 ? 0 : errno)
        if linked == 0 { return .published }
        if linked == EEXIST { return .exists }
        guard linked == EPERM || linked == ENOTSUP || linked == EOPNOTSUPP || linked == EMLINK else { return .failed(String(cString: strerror(linked))) }
        let moved: Int32 = fault("rename") ?? renameNoReplace(tmp.path, target.path)
        if moved == 0 { return .published }
        if moved == EEXIST { return .exists }
        return .failed("this folder's file system cannot publish a file without risking an existing one (\(String(cString: strerror(moved))))")
    }

    /// 0, or the errno of a rename that never replaces an existing target.
    static func renameNoReplace(_ from: String, _ to: String) -> Int32 {
        #if os(macOS)
        return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        #else
        typealias Fn = @convention(c) (Int32, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>, UInt32) -> Int32
        guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "renameat2") else { return ENOTSUP }
        let fn = unsafeBitCast(sym, to: Fn.self)
        let RENAME_NOREPLACE: UInt32 = 1
        return fn(AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE) == 0 ? 0 : errno
        #endif
    }

    // MARK: status record

    struct Last: Codable { var at: Date; var ok: Bool; var error: String?; var version: String?; var source: String? }

    static func recordLast(_ r: OfficeConvertResult) {
        let rec = Last(at: Date(), ok: r.ok, error: r.error, version: r.engineVersion, source: r.source)
        try? PrivateStorage.ensureDirectory(OfficeRecords.dir)
        if let d = try? JSONEncoder().encode(rec) { _ = try? PrivateStorage.writeAtomically(d, to: OfficeRecords.last, mode: 0o600) }
    }
}

@inline(__always) private func Darwin_or_Glibc_write(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Int {
    #if canImport(Glibc)
    return Glibc.write(fd, p, n)
    #else
    return Darwin.write(fd, p, n)
    #endif
}
