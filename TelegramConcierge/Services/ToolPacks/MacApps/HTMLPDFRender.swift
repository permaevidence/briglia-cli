import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - HTML→PDF: engine order and the tool result (plan §31.4; §27 on macOS)
//
// 1. Briglia's pinned `chrome-headless-shell` pack, when admitted and its
//    generation passed the isolation self-test (§31.5).
// 2. Installing (the normal first use): `engine_installing`, no fallback.
// 3. The pack cannot be used (failed, refused, unsupported, damaged,
//    quarantined, self-test failed): macOS → Apple WebKit when admitted
//    (§27), else `render_isolation_unavailable`; Linux → the refusal.
// Request errors, cancellation and Linux's library/sandbox refusals never
// trigger the fallback.

struct HTMLPDFResult: Codable, Equatable, Sendable {
    var ok: Bool
    /// "chrome-headless-shell" or "webkit"; nil when nothing printed.
    var engine: String?
    var engineVersion: String?
    /// Why WebKit was used (or why nothing printed).
    var reason: String?
    var pdf: String?
    var pages: Int?
    var limitations: [String]?
    /// `render_isolation_unavailable`, `render_unavailable`, `engine_installing`,
    /// `missing_system_libraries`, `assistant_not_running`, `timeout`,
    /// `render_failed`, `bad_request`.
    var error: String?
    var cause: String?
    var detail: String?
    var at: Date?
    /// The pack's state when it is not ready ("installing 42 %").
    var packStatus: String?
    var userAction: String?
    var next: [String]?

    enum CodingKeys: String, CodingKey {
        case ok, engine, reason, pdf, pages, limitations, error, cause, detail, at, next
        case engineVersion = "engine_version", packStatus = "pack_status", userAction = "user_action"
    }
}

/// A usable generation of the pack, admitted (its lease held by the caller).
struct HTMLPDFEngine: Equatable {
    var executable: String
    var version: String
    var generation: String
    var digest: String
    var fontsDir: String?
    var fontsConf: String?
}

/// Inputs to the engine decision, gathered once per render.
struct HTMLPDFFacts: Equatable {
    enum Pack: Equatable {
        case ready(HTMLPDFEngine)
        case installing(String)
        /// Cannot be used now; macOS may fall back to WebKit.
        case unusable(reason: String, failure: HTMLPDFFailure)
        /// A refusal with no fallback anywhere (Linux libraries or sandbox,
        /// no assistant to install the pack).
        case blocked(HTMLPDFFailure)
        /// The command was asked to stop during admission (the isolation
        /// self-test): never a fallback.
        case cancelled
    }
    var pack: Pack
    var webkitBuild: String?
    var webkitAdmitted: Bool
}

struct HTMLPDFFailure: Equatable {
    var error: String
    var cause: String?
    var detail: String?
    var userAction: String?
    var next: [String]?
}

enum HTMLPDFDecision: Equatable {
    case pack(HTMLPDFEngine)
    case installing(String)
    case webkit(reason: String)
    case refuse(reason: String?, HTMLPDFFailure)
}

enum HTMLPDFRender {
    static let engineName = HeadlessShellPDF.pack
    static let limitations = [
        "page JavaScript does not run (content drawn by scripts must be static HTML or SVG)",
        "iframes, <object>/<embed> and <meta http-equiv> other than content-type, content-language, x-ua-compatible, content-security-policy and default-style are not supported",
        "the input must be UTF-8 (a page declaring another encoding is refused)",
        "links that name the original file (report.html#part, or through <base href>) point to that file; use fragment-only links (#part) without a <base href> naming another document for internal links",
        "the network is off: download remote images, stylesheets and fonts into the folder first and reference them by relative path",
    ]

    static func decide(_ f: HTMLPDFFacts) -> HTMLPDFDecision {
        switch f.pack {
        case .ready(let e): return .pack(e)
        case .installing(let s): return .installing(s)
        case .blocked(let failure): return .refuse(reason: nil, failure)
        case .cancelled: return .refuse(reason: nil, HTMLPDFFailure(error: "cancelled"))
        case .unusable(let why, let failure):
            #if os(macOS)
            guard f.webkitAdmitted else {
                return .refuse(reason: "\(why); WebKit \(f.webkitBuild ?? "(unknown build)") not yet checked by Briglia",
                               HTMLPDFFailure(error: "render_isolation_unavailable", cause: failure.cause, detail: failure.detail,
                                              userAction: failure.userAction, next: failure.next))
            }
            return .webkit(reason: why)
            #else
            return .refuse(reason: why, failure)
            #endif
        }
    }

    // MARK: Facts

    /// Admits the pack (the lease is returned and must be held for the
    /// render), runs the cached or a fresh isolation self-test, or asks the
    /// assistant to install it.
    static func packFacts(table: PackPinTable = .compiled, askOwner: Bool = true) -> (HTMLPDFFacts.Pack, PackUseLease?) {
        let pack = HeadlessShellPDF.pack
        #if os(Linux)
        LinuxChromiumSystem.recordNeed("html-pdf")      // the Layer-1 step adds the libraries (§31.7)
        #endif
        // Development builds only: a stand-in engine for the process-level
        // cancellation test (inert in release builds; PacksSelftest.seamKeys).
        if let exe = PackSeams.env("BRIGLIA_PACK_TEST_HTMLPDF_ENGINE") {
            let e = HTMLPDFEngine(executable: exe, version: "test", generation: exe, digest: "test", fontsDir: nil, fontsConf: nil)
            switch HTMLPDFIsolationSelfTest.admit(e) {
            case .passed: return (.ready(e), nil)
            case .cancelled: return (.cancelled, nil)
            case .blocked(let f): return (.blocked(f), nil)
            case .failed(let why): return (.unusable(reason: "isolation self-test: \(why)", failure: HTMLPDFFailure(error: "render_isolation_unavailable", cause: "selftest_failed", detail: why)), nil)
            }
        }
        guard let platform = table.platform, let pin = table.pin(pack), let pp = pin.platform(platform), pp.provider == .private else {
            return (.unusable(reason: "Briglia's PDF engine is not available on this computer",
                              failure: HTMLPDFFailure(error: "render_unavailable", cause: "unsupported_platform")), nil)
        }
        for round in 0..<2 {
            switch PackStore.admit(pack, table: table) {
            case .admitted(let lease):
                guard let dir = lease.paths[pack] else { lease.release(); break }
                let exe = dir + "/" + HeadlessShellPDF.member
                if HeadlessShellPDF.isQuarantined(exe) {
                    lease.release()
                    return (.unusable(reason: "Briglia's PDF engine carries a quarantine attribute",
                                      failure: HTMLPDFFailure(error: "render_failed", cause: "quarantined", detail: exe,
                                                              next: ["briglia-toolchain fix \(pack)"])), nil)
                }
                #if os(Linux)
                let missing = LinuxChromiumSystem.missingSonames(LinuxChromiumSystem.headlessShellSonames)
                if !missing.isEmpty {
                    lease.release()
                    return (.blocked(LinuxChromiumSystem.missingLibrariesFailure(missing)), nil)
                }
                #endif
                let fonts = lease.paths["fonts"]
                let engine = HTMLPDFEngine(executable: exe, version: pin.version, generation: dir, digest: pin.digest(for: platform) ?? "",
                                           fontsDir: fonts, fontsConf: fonts.map { $0 + "/fonts.conf" })
                switch HTMLPDFIsolationSelfTest.admit(engine) {
                case .passed: return (.ready(engine), lease)
                case .cancelled: lease.release(); return (.cancelled, nil)
                case .blocked(let f): lease.release(); return (.blocked(f), nil)
                case .failed(let why): lease.release()
                    return (.unusable(reason: "Briglia's PDF engine failed its isolation self-test: \(why)",
                                      failure: HTMLPDFFailure(error: "render_isolation_unavailable", cause: "selftest_failed", detail: why)), nil)
                }
            case .failed(let rep):
                return (.unusable(reason: "Briglia's PDF engine cannot be used: \(rep.cause.rawValue)",
                                  failure: HTMLPDFFailure(error: "render_unavailable", cause: rep.cause.rawValue, detail: rep.json,
                                                          userAction: rep.userAction, next: rep.nextActions)), nil)
            case .notReady(let p, let r):
                if let rep = PackRun.localReport(pack, missing: p, r) {
                    return (.unusable(reason: "Briglia's PDF engine cannot be installed: \(rep.cause.rawValue)",
                                      failure: HTMLPDFFailure(error: "render_unavailable", cause: rep.cause.rawValue, detail: rep.json,
                                                              userAction: rep.userAction, next: rep.nextActions)), nil)
                }
                guard askOwner else { return (.installing("not installed"), nil) }
                switch ask(pack, table: table) {
                case .ready: continue                                   // published meanwhile: admit again
                case .installing(let s): return (.installing(s), nil)
                case .failed(let f): return (.unusable(reason: "Briglia's PDF engine could not be installed: \(f.cause ?? f.error)", failure: f), nil)
                case .noOwner(let f): return (.blocked(f), nil)
                }
            }
            if round == 1 { break }
        }
        return (.installing("starting"), nil)
    }

    enum OwnerAnswer: Equatable { case ready, installing(String), failed(HTMLPDFFailure), noOwner(HTMLPDFFailure) }

    /// The assistant installs; this process never downloads (§6.4).
    static func ask(_ pack: String, table: PackPinTable) -> OwnerAnswer {
        let reply: [String: Any]
        do {
            reply = try OwnerSocket.request(["type": "pack_request", "pack": pack, "pins": table.digest, "origin": "launcher"], timeout: 5)
        } catch OwnerSocket.Failure.unavailable {
            return .noOwner(HTMLPDFFailure(error: "assistant_not_running", cause: "no_owner",
                                           detail: "no running Briglia answered on this profile's socket; this command never downloads",
                                           next: ["briglia toolchain install \(pack)"]))
        } catch {
            return .installing("unknown")
        }
        guard let a = PackOwner.Answer.decode(reply) else {
            return .failed(HTMLPDFFailure(error: "render_unavailable", cause: "store_error", detail: "the running Briglia gave an unreadable answer"))
        }
        switch a.state {
        case .ready: return .ready
        case .installing: return .installing("installing" + (a.percent.map { " \($0) %" } ?? (a.phase.map { " (\($0))" } ?? "")))
        case .failed, .releaseMismatch, .unsupported, .notInstalled:
            return .failed(HTMLPDFFailure(error: "render_unavailable", cause: a.report?.cause.rawValue ?? a.state.rawValue,
                                          detail: a.report?.json, userAction: a.report?.userAction, next: a.report?.nextActions))
        }
    }

    static var selfExecutable: String {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
    }

    // MARK: The whole request

    /// `output` must not exist; the PDF is first written inside a private run
    /// folder and then linked into place exclusively. `facts`/`webkitAdmitted`
    /// are selftest seams; production gathers them here.
    static func render(input: URL, output: URL, paper: String, facts given: HTMLPDFFacts? = nil,
                       webkitDeadline: TimeInterval = 60) -> HTMLPDFResult {
        func fail(_ error: String, _ cause: String? = nil, _ detail: String? = nil, engine: String? = nil, version: String? = nil, reason: String? = nil) -> HTMLPDFResult {
            HTMLPDFResult(ok: false, engine: engine, engineVersion: version, reason: reason, error: error, cause: cause, detail: detail, at: Date())
        }
        guard RuntimeFS.kind(input.path) == .regular else { return fail("bad_request", "input_missing", input.path) }
        let name = output.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return fail("bad_request", "output_name", output.path) }
        guard let folder = PackStore.realPath(output.deletingLastPathComponent().path), isDirectory(folder) else {
            return fail("bad_request", "output_folder_missing", output.deletingLastPathComponent().path)
        }
        let destination = URL(fileURLWithPath: folder).appendingPathComponent(name)
        guard RuntimeFS.kind(destination.path) == .absent else { return fail("bad_request", "output_exists", output.path) }
        guard paper == "a4" || paper == "letter" else { return fail("bad_request", "paper", paper) }
        // The content rules apply whatever engine prints (§31.4; round-1
        // review, P2): checked before the engine is chosen.
        guard let content = FileManager.default.contents(atPath: input.path) else { return fail("bad_request", "input_missing", input.path) }
        if let why = HTMLPrintCopy.check(content) {
            var r = why == .cancelled ? fail("cancelled") : fail("bad_request", why.rawValue, refusalDetail(why))
            r.at = Date()
            return r
        }
        var lease: PackUseLease?
        var facts: HTMLPDFFacts
        if let given { facts = given } else {
            let (p, l) = packFacts()
            lease = l
            facts = HTMLPDFFacts(pack: p, webkitBuild: nil, webkitAdmitted: false)
        }
        defer { lease?.release() }
        // Cancelled while the engine was admitted (round-2 review, P2): no
        // other engine and no admission matrix starts.
        if case .cancelled = facts.pack { return fail("cancelled") }
        if GroupProcess.cancelRequested { return fail("cancelled") }
        #if os(macOS)
        if given == nil, case .unusable = facts.pack {
            // The local WebKit matrix (§27.3 (b)) only when WebKit would be used.
            let build = WebKitIsolation.build
            facts.webkitBuild = build
            facts.webkitAdmitted = WebKitIsolation.admitted(build: build)
                || WebKitMatrix.localAdmission(build: build, helper: selfExecutable).admitted
        }
        #endif
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-html-pdf-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(run) } catch { return fail("render_failed", "run_folder", "\(error)") }
        defer { HeadlessShellPDF.removeRunFolder(run) }
        let staged = run.appendingPathComponent("out.pdf")
        var result: HTMLPDFResult
        switch decide(facts) {
        case .refuse(let reason, let f):
            result = fail(f.error, f.cause, f.detail, reason: reason)
            result.userAction = f.userAction
            result.next = f.next
        case .installing(let status):
            result = fail("engine_installing", nil, nil, reason: "Briglia's PDF engine is being installed")
            result.packStatus = status
            result.next = ["briglia-toolchain wait \(HeadlessShellPDF.pack)", "then run the same command again"]
        case .pack(let e):
            result = pack(e, input: input, staged: staged, paper: paper)
            result.pdf = result.ok ? output.path : nil
        case .webkit(let reason):
            #if os(macOS)
            result = webkit(input: input, staged: staged, run: run, paper: paper, reason: reason, deadline: webkitDeadline)
            result.pdf = result.ok ? output.path : nil
            #else
            result = fail("render_unavailable", "no_fallback", nil, reason: reason)
            #endif
        }
        if result.ok, let problem = publish(staged, to: destination) {
            result = fail("render_failed", problem.cause, problem.detail, engine: result.engine, version: result.engineVersion, reason: result.reason)
        }
        result.at = Date()
        if result.error != "bad_request" { try? PackFS.writeJSON(result, MacAppRecords.lastRender) }
        return result
    }

    /// One print with the pack, mapped to the tool result.
    static func pack(_ e: HTMLPDFEngine, input: URL, staged: URL, paper: String) -> HTMLPDFResult {
        var r = HTMLPDFResult(ok: false, engine: engineName, engineVersion: e.version)
        #if os(Linux)
        let part2 = LinuxNamespaces.unshare != nil
        #else
        let part2 = false
        #endif
        switch HeadlessShellPDF.printPage(executable: e.executable, input: input, output: staged, paper: paper,
                                          fontsDir: e.fontsDir, fontsConf: e.fontsConf, part2: part2) {
        case .refused(.cancelled): r.error = "cancelled"
        case .refused(let why): r.error = "bad_request"; r.cause = why.rawValue; r.detail = refusalDetail(why)
        case .folderNotWritable(let d): r.error = "bad_request"; r.cause = "input_folder_not_writable"; r.detail = d
        case .inputUnreadable(let d): r.error = "bad_request"; r.cause = "input_missing"; r.detail = d
        case .done(let o):
            switch o {
            case .pdf(let pages, _): r.ok = true; r.pages = pages; r.limitations = limitations
            case .timedOut: r.error = "timeout"; r.cause = "deadline"
            case .cancelled: r.error = "cancelled"
            case .sandboxUnavailable(let d):
                r.error = "render_isolation_unavailable"; r.cause = "sandbox_unavailable"; r.detail = d
                #if os(Linux)
                r.userAction = LinuxChromiumSystem.sandboxUserAction()
                #endif
            case .missingLibraries(let lib):
                r.error = "missing_system_libraries"; r.cause = lib
                #if os(Linux)
                r.userAction = LinuxChromiumSystem.missingLibrariesFailure([lib]).userAction
                #endif
            case .failed(let why): r.error = "render_failed"; r.detail = why
            }
        }
        return r
    }

    static func refusalDetail(_ why: HTMLPrintCopy.Refusal) -> String {
        switch why {
        case .encoding: return "save the page as UTF-8 (and declare no other encoding)"
        case .metaRefresh: return "remove <meta http-equiv> tags other than content-type, content-language, x-ua-compatible, content-security-policy and default-style"
        case .metaTooComplex: return "the page has too many unterminated <meta fragments to check; remove them"
        case .cancelled: return "cancelled"
        }
    }

    static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Copies the finished PDF into a temporary file in the destination
    /// folder itself (any volume), then renames it into place exclusively:
    /// an existing file is never replaced, and a partial PDF is never visible
    /// under the requested name.
    static func publish(_ staged: URL, to destination: URL) -> (cause: String, detail: String)? {
        guard let data = FileManager.default.contents(atPath: staged.path) else { return ("publish_failed", "the rendered PDF cannot be read") }
        let tmp = destination.deletingLastPathComponent().appendingPathComponent(".briglia-html-pdf-\(UUID().uuidString).partial")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return ("publish_failed", "\(destination.deletingLastPathComponent().path): \(String(cString: strerror(errno)))") }
        var ok = data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            return true
        }
        ok = ok && fsync(fd) == 0
        close(fd)
        guard ok else { unlink(tmp.path); return ("publish_failed", "writing \(destination.path) failed") }
        if !linkExclusive(tmp.path, destination.path) {
            let e = errno
            unlink(tmp.path)
            return e == EEXIST ? ("output_exists", destination.path) : ("publish_failed", "\(destination.path): \(String(cString: strerror(e)))")
        }
        return nil
    }

    /// Rename that never replaces: `renamex_np(RENAME_EXCL)` on macOS; on
    /// Linux a hard link (fails with EEXIST) and then removal of the source.
    static func linkExclusive(_ from: String, _ to: String) -> Bool {
        #if os(macOS)
        return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0
        #else
        guard link(from, to) == 0 else { return false }
        unlink(from)
        return true
        #endif
    }

    #if os(macOS)
    /// Runs `__webkit-pdf` as the leader of its own process group, bounded
    /// by the 60 s deadline (§27.2).
    static func webkit(input: URL, staged: URL, run: URL, paper: String, reason: String, deadline: TimeInterval = 60) -> HTMLPDFResult {
        let me = selfExecutable
        var env = ProcessInfo.processInfo.environment
        env["TMPDIR"] = run.path + "/"
        let r = GroupProcess.run(me, ["__webkit-pdf", "--in", input.path, "--out", staged.path, "--paper", paper, "--run-dir", run.path],
                                 env: env, cwd: run.path, deadline: deadline, outputDir: run)
        let line = String(decoding: r.stdout, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        let version = obj["engine_version"] as? String ?? WebKitIsolation.build
        if r.end == .timedOut {
            return HTMLPDFResult(ok: false, engine: "webkit", engineVersion: version, reason: reason, error: "timeout", cause: "deadline")
        }
        if r.end == .cancelled {
            return HTMLPDFResult(ok: false, engine: "webkit", engineVersion: version, reason: reason, error: "cancelled")
        }
        guard obj["ok"] as? Bool == true, let pages = HeadlessShellPDF.validPDF(staged) else {
            let cause = obj["cause"] as? String ?? "helper_failed"
            let error: String
            switch cause {
            case "no_gui_session": error = "render_unavailable"
            case "timeout": error = "timeout"            // the helper's own watchdog
            default: error = "render_failed"
            }
            return HTMLPDFResult(ok: false, engine: "webkit", engineVersion: version, reason: reason,
                                 error: error, cause: cause,
                                 detail: (obj["detail"] as? String) ?? (line.isEmpty ? "\(r.end)" : nil))
        }
        return HTMLPDFResult(ok: true, engine: "webkit", engineVersion: version, reason: reason, pages: pages,
                             limitations: WebKitIsolation.limitations)
    }
    #endif
}
