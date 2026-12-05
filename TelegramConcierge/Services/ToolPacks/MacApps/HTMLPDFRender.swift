import Foundation
#if os(macOS)

// MARK: - HTML→PDF on macOS: engine choice and the tool result (§26.4, §27)

struct HTMLPDFResult: Codable, Equatable, Sendable {
    var ok: Bool
    /// "chrome" or "webkit"; nil when nothing printed.
    var engine: String?
    var engineVersion: String?
    /// Why WebKit was used (or why nothing printed).
    var reason: String?
    var pdf: String?
    var pages: Int?
    var limitations: [String]?
    /// `render_isolation_unavailable`, `render_unavailable`,
    /// `user_app_needs_first_open`, `timeout`, `render_failed`, `bad_request`.
    var error: String?
    var cause: String?
    var detail: String?
    var at: Date?
    /// "chrome" when no Chrome was installed and this render asked the
    /// running assistant to install it (§26.3); the next render can use it.
    var installRequested: String?

    enum CodingKeys: String, CodingKey {
        case ok, engine, reason, pdf, pages, limitations, error, cause, detail, at
        case engineVersion = "engine_version", installRequested = "install_requested"
    }
}

/// Inputs to the engine decision, gathered once per render.
struct HTMLPDFFacts: Equatable {
    enum ChromeState: Equatable {
        case notInstalled
        case notProven(version: String)
        case selfTestFailed(version: String, why: String)
        case admitted(MacAppCandidate)
    }
    var chrome: ChromeState
    var webkitBuild: String?
    var webkitAdmitted: Bool
}

enum HTMLPDFDecision: Equatable {
    case chrome(MacAppCandidate)
    case webkit(reason: String)
    case refuse(reason: String)
}

enum HTMLPDFRender {
    /// Chrome first whenever it is admitted; WebKit only where Chrome would
    /// be refused for isolation reasons or is not available (§27.1); and
    /// WebKit itself only when admitted (§27.3).
    static func decide(_ f: HTMLPDFFacts) -> HTMLPDFDecision {
        let why: String
        switch f.chrome {
        case .admitted(let c): return .chrome(c)
        case .notInstalled: why = "Chrome not installed yet"
        case .notProven(let v): why = "Chrome \(v) not yet checked by Briglia"
        case .selfTestFailed(let v, let w): why = "Chrome \(v) self-test failed: \(w)"
        }
        guard f.webkitAdmitted else {
            return .refuse(reason: "\(why); WebKit \(f.webkitBuild ?? "(unknown build)") not yet checked by Briglia")
        }
        return .webkit(reason: why)
    }

    /// Chrome's state: detection, the proven list, then the cached or a
    /// fresh local self-test for this exact version, path and configuration.
    static func chromeState(detected: MacAppCandidate?) -> HTMLPDFFacts.ChromeState {
        guard let c = detected else { return .notInstalled }
        let config = ChromeHTMLPDF.isolationConfigId
        guard HTMLPDFProvenList.contains(.chrome, version: c.version, configId: config) else { return .notProven(version: c.version) }
        if MacAppRecords.passingSelfTest(version: c.version, executable: c.executable, cdhash: c.cdhash, configId: config) != nil { return .admitted(c) }
        switch ChromeSelfTest.run(c) {
        case .passed(let rec):
            try? PackFS.writeJSON(rec, MacAppRecords.chromeSelfTest)
            return .admitted(c)
        case .leaked(let tcp, let udp): return .selfTestFailed(version: c.version, why: "traffic left the browser (tcp \(tcp), udp \(udp))")
        case .inconclusive(let w): return .selfTestFailed(version: c.version, why: "could not run (\(w))")
        }
    }

    static func facts() -> HTMLPDFFacts {
        let build = WebKitIsolation.build
        let chrome = chromeState(detected: MacAppDetector.cached(.chrome).selected)
        var webkit = WebKitIsolation.admitted(build: build)
        // The local matrix (§27.3 (b)) only when WebKit would actually be used.
        if !webkit, !{ if case .admitted = chrome { return true }; return false }() {
            webkit = WebKitMatrix.localAdmission(build: build, helper: selfExecutable).admitted
        }
        return HTMLPDFFacts(chrome: chrome, webkitBuild: build, webkitAdmitted: webkit)
    }

    static var selfExecutable: String {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
    }

    /// The whole request. `output` must not exist; the PDF is first written
    /// inside a private run folder and then linked into place exclusively.
    static func render(input: URL, output: URL, paper: String, facts: HTMLPDFFacts? = nil,
                       webkitDeadline: TimeInterval = HTMLPDFRender.webkitDeadline) -> HTMLPDFResult {
        func fail(_ error: String, _ cause: String? = nil, _ detail: String? = nil, engine: String? = nil, version: String? = nil, reason: String? = nil) -> HTMLPDFResult {
            HTMLPDFResult(ok: false, engine: engine, engineVersion: version, reason: reason, error: error, cause: cause, detail: detail, at: Date())
        }
        guard RuntimeFS.kind(input.path) == .regular else { return fail("bad_request", "input_missing", input.path) }
        // The destination folder may be reached through links (resolved);
        // the file itself must not exist in any form.
        let name = output.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return fail("bad_request", "output_name", output.path) }
        guard let folder = MacAppDetector.realPath(output.deletingLastPathComponent().path), isDirectory(folder) else {
            return fail("bad_request", "output_folder_missing", output.deletingLastPathComponent().path)
        }
        let destination = URL(fileURLWithPath: folder).appendingPathComponent(name)
        guard RuntimeFS.kind(destination.path) == .absent else { return fail("bad_request", "output_exists", output.path) }
        guard paper == "a4" || paper == "letter" else { return fail("bad_request", "paper", paper) }
        let gathered = facts ?? self.facts()
        let decision = decide(gathered)
        // A task needs Chrome and none is installed: the assistant installs
        // the official app (the chat says so first); this render goes on
        // with WebKit or refuses as §27 says.
        let requested = gathered.chrome == .notInstalled
        if requested { MacAppInstallRequests.post(.chrome, reason: "html-pdf") }
        let run = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-html-pdf-\(UUID().uuidString)", isDirectory: true)
        do { try PrivateStorage.ensureDirectory(run) } catch { return fail("render_failed", "run_folder", "\(error)") }
        defer { ChromeHTMLPDF.removeRunFolder(run) }
        let staged = run.appendingPathComponent("out.pdf")
        var result: HTMLPDFResult
        switch decision {
        case .refuse(let reason):
            result = fail("render_isolation_unavailable", nil, nil, reason: reason)
        case .chrome(let c):
            switch ChromeHTMLPDF.render(c, input: input, output: staged) {
            case .pdf(let pages, _):
                result = HTMLPDFResult(ok: true, engine: "chrome", engineVersion: c.version, pdf: output.path, pages: pages)
            case .changed(let why):
                result = fail("render_failed", "app_changed", why, engine: "chrome", version: c.version)
            case .needsFirstOpen:
                result = fail("user_app_needs_first_open", nil, "open Google Chrome once", engine: "chrome", version: c.version)
            case .timedOut: result = fail("timeout", nil, nil, engine: "chrome", version: c.version)
            case .failed(let why): result = fail("render_failed", nil, why, engine: "chrome", version: c.version)
            }
        case .webkit(let reason):
            result = webkit(input: input, staged: staged, run: run, paper: paper, reason: reason, deadline: webkitDeadline)
            result.pdf = result.ok ? output.path : nil
        }
        if result.ok, let problem = publish(staged, to: destination) {
            result = fail("render_failed", problem.cause, problem.detail, engine: result.engine, version: result.engineVersion, reason: result.reason)
        }
        result.at = Date()
        if requested { result.installRequested = "chrome" }
        if result.ok || result.engine != nil || result.error == "render_isolation_unavailable" {
            try? PackFS.writeJSON(result, MacAppRecords.lastRender)
        }
        return result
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
        if renamex_np(tmp.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            let e = errno
            unlink(tmp.path)
            return e == EEXIST ? ("output_exists", destination.path) : ("publish_failed", "\(destination.path): \(String(cString: strerror(e)))")
        }
        return nil
    }

    static let webkitDeadline: TimeInterval = 60

    /// Runs `__webkit-pdf` as the leader of its own process group, bounded
    /// by the 60 s deadline (§27.2).
    static func webkit(input: URL, staged: URL, run: URL, paper: String, reason: String,
                       deadline: TimeInterval = HTMLPDFRender.webkitDeadline) -> HTMLPDFResult {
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
        guard obj["ok"] as? Bool == true, let pages = ChromeHTMLPDF.validPDF(staged) else {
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
}
#endif
