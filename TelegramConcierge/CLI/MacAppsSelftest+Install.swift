import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

#if os(macOS)
// MARK: - B3: unattended install of the official apps (§26.3, §26.9, §28.1)
//
// Fixture disk images (hdiutil create, ad-hoc signed) served on loopback;
// fixture requirements an ad-hoc signature can satisfy stand in for Google's
// and TDF's (and for "notarized"). The install folder, staging root, sources
// and floors come from the dev-only seam; nothing outside the group folder
// is ever written, and no installed fixture is ever run.

final class MacAppsCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

final class MacAppsResults: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MacAppInstallResult] = []
    func add(_ r: MacAppInstallResult) { lock.lock(); items.append(r); lock.unlock() }
    var all: [MacAppInstallResult] { lock.lock(); defer { lock.unlock() }; return items }
}

extension MacAppsHarness {
    static let fixtureImageId = "org.briglia.fixture.dmg"

    var staging: URL { group.appendingPathComponent("staging") }

    func fixtureSource(_ id: MacAppID, server s: PacksHTTPServer, dmg: Data, paths: [String]? = nil,
                       notarization: String? = nil) -> MacAppSource {
        let fixtureApp = "identifier \"\(MacAppsFixture.fixtureId(id))\""
        switch id {
        case .chrome:
            return MacAppSource(app: .chrome, urls: (paths ?? ["/chrome.dmg"]).map { s.url($0) }, size: nil, sha256: nil,
                                sizeMin: 1, sizeMax: 40 << 20, version: nil,
                                imageRequirement: "identifier \"\(Self.fixtureImageId)\"",
                                notarization: notarization ?? fixtureApp, notarizationCombined: true,
                                downloadBytes: 40 << 20, installedBound: 40 << 20, architectures: nil, hosts: ["127.0.0.1"])
        case .libreoffice:
            return MacAppSource(app: .libreoffice, urls: (paths ?? ["/lo-current.dmg", "/lo-archive.dmg"]).map { s.url($0) },
                                size: Int64(dmg.count), sha256: RuntimeFS.sha256(dmg), sizeMin: nil, sizeMax: nil, version: "26.8.3.1",
                                imageRequirement: nil, notarization: notarization ?? fixtureApp, notarizationCombined: false,
                                downloadBytes: Int64(dmg.count), installedBound: 40 << 20, architectures: ["arm64"])
        }
    }

    /// The seam with install folders: `userApps` stands in for
    /// ~/Applications (`installDir: false` = a seam without one).
    func writeInstallSeam(_ sources: [MacAppSource], floors: [String: String]? = nil, architecture: String? = "arm64",
                          installDir: Bool = true, installFree: Int64? = nil) throws {
        let specs: [String: MacAppSpec] = ["chrome": MacAppsFixture.spec(.chrome), "libreoffice": MacAppsFixture.spec(.libreoffice)]
        var map: [String: MacAppSource] = [:]
        for s in sources { map[s.app.rawValue] = s }
        let install = MacAppInstallSeam(applicationsDir: installDir ? userApps.path : nil, stagingDir: staging.path,
                                        sources: map, architecture: architecture, freeBytes: installFree)
        let file = MacAppSeamFile(roots: [sysApps.path, userApps.path], launchServices: false, specs: specs, floors: floors, install: install)
        let url = group.appendingPathComponent("seam.json")
        try JSONEncoder().encode(file).write(to: url)
        setenv(MacAppSeams.key, url.path, 1)
        MacAppDetector.invalidate()
    }

    enum ImageSigning { case fixture, other, unsigned }

    /// A UDZO image holding one fixture app (or `extra` instead of it).
    func makeAppImage(_ id: MacAppID, version: String, app appSigning: MacAppsFixture.Signing = .valid,
                      image: ImageSigning = .fixture, withApp: Bool = true, name: String? = nil) throws -> Data {
        let tag = name ?? "\(id.rawValue)-\(version)-\(UUID().uuidString.prefix(6))"
        let src = group.appendingPathComponent("img-\(tag)")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        if withApp { try MacAppsFixture.makeApp(in: src, id, version: version, signing: appSigning) }
        else { try Data("not an app\n".utf8).write(to: src.appendingPathComponent("README.txt")) }
        let out = group.appendingPathComponent("\(tag).dmg")
        guard let hdiutil = PackTool.hdiutil.path,
              PacksRun.run(hdiutil, ["create", "-quiet", "-ov", "-format", "UDZO", "-volname", "BrigliaFixture",
                                     "-srcfolder", src.path, out.path]) == 0 else { throw PackStoreError("hdiutil create failed") }
        switch image {
        case .fixture: try MacAppsFixture.sign(out, identifier: Self.fixtureImageId)
        case .other: try MacAppsFixture.sign(out, identifier: "org.briglia.fixture.impostor-image")
        case .unsigned: break
        }
        return try Data(contentsOf: out)
    }

    func installEnvironment(_ extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["BRIGLIA_PACK_TEST_BACKOFF_MS"] = "20"
        // Plan §35.2: no cool-down between the existing checks' attempts
        // (the cool-down checks set their own).
        env["BRIGLIA_PACK_TEST_MACAPP_COOLDOWN_MS"] = "0"
        for (k, v) in extra { env[k] = v }
        return env
    }

    var selfBinary: String { PackInstaller.selfPath }

    func installApp(_ id: MacAppID, retry: Bool = false, env: [String: String] = [:], announced: MacAppsCounter? = nil) -> MacAppInstallResult {
        MacAppInstaller.install(id, retryRefusal: retry, binary: selfBinary, environment: installEnvironment(env),
                                onAnnounce: { announced?.bump() })
    }

    func target(_ id: MacAppID) -> URL { userApps.appendingPathComponent(MacAppSpec.production(id).bundleName) }

    /// Anything an attempt can leave: record, reservation, scratch, staging
    /// entries, progress, the lock held.
    func installLeftovers(_ id: MacAppID) -> [String] {
        let r = MacAppInstallRef.ref(id)
        var out: [String] = []
        if RuntimeFS.kind(PackStorePaths.pinFile(r, "attempt.json").path) != .absent { out.append("attempt record") }
        if PackStore.reservations().contains(where: { $0.name.hasPrefix(r.pin32) }) { out.append("reservation") }
        if PackFS.names(in: PackStorePaths.tmpDir).contains(where: { $0.hasPrefix(r.pin32) }) { out.append("scratch") }
        let staged = ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).filter { $0.hasPrefix(id.rawValue + "-") }
        if !staged.isEmpty { out.append("staging \(staged)") }
        if RuntimeFS.kind(MacAppInstallRef.progress(id).path) != .absent { out.append("progress") }
        if RuntimeFS.kind(MacAppInstallRef.committed(id).path) != .absent { out.append("commit marker") }
        if case .busy = PackFlock.take(PackStorePaths.pinFile(r, "lock"), mode: .exclusive, create: false) { out.append("lock held") }
        if !attachedUnder(PackStorePaths.tmpDir.path).isEmpty { out.append("image attached") }
        return out
    }

    func attachedUnder(_ prefix: String) -> [PackMountEntry] {
        (PackDiskImage.listing() ?? []).filter { e in
            PackDiskImage.canonical(e.imagePath).hasPrefix(PackDiskImage.canonical(prefix)) ||
                e.mountpoints.contains { PackDiskImage.canonical($0).hasPrefix(PackDiskImage.canonical(prefix)) }
        }
    }

    func detachLeftovers() {
        for e in attachedUnder(PackStorePaths.tmpDir.path) {
            if let d = e.wholeDisk, let h = PackTool.hdiutil.path { PacksRun.run(h, ["detach", "-force", d]) }
        }
    }

    func describe(_ r: MacAppInstallResult) -> String {
        "\(r.outcome.rawValue) \(r.report?.step.rawValue ?? "")/\(r.report?.cause.rawValue ?? "") \(r.report?.details ?? [:]) path=\(r.path ?? "-")"
    }

    func withAppServer(_ body: (PacksHTTPServer) throws -> Void) throws {
        guard let s = PacksHTTPServer() else { throw PackStoreError("loopback server failed") }
        defer { s.stop(); detachLeftovers() }
        try body(s)
    }

    func mode(_ path: String) -> mode_t? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_mode & 0o7777 : nil
    }

    // MARK: groups

    func runInstall() {
        runInstallChrome()
        runInstallConflict()
        runInstallSize()
        runInstallImageSignature()
        runInstallVerify()
        runInstallLibreOffice()
        runInstallCrash()
        runInstallConcurrency()
        runInstallRequests()
        runInstallStatus()
        runInstallTextAndSeams()
        runInstallRound1()
        runInstallOutcome()
        runInstallStall()
    }

    /// Fresh-Mac gate F1: a network that silently drops traffic costs one
    /// no-data budget per address (not 3 idle timeouts each), and offline or
    /// timeout failures read as plain words with an instruction.
    func runInstallStall() {
        run("install stall") {
            try withAppServer { s in
                let stallEnv = ["BRIGLIA_PACK_TEST_STALL_MS": "1000"]
                let dmg = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(silent: true))
                s.set("/lo-archive.dmg", .init(silent: true))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: dmg)])
                let t0 = Date()
                let lo = installApp(.libreoffice, env: stallEnv)
                let took = Date().timeIntervalSince(t0)
                check("MO52", "stall: LibreOffice on a silent network fails as timeout after one budget per address, in plain words",
                      lo.outcome == .failed && lo.report?.cause == .timeout && s.hits("/lo-current.dmg") == 1 && s.hits("/lo-archive.dmg") == 1
                        && took < 30 && lo.report?.details["reason"]?.contains("no data arrived") == true
                        && lo.report?.userAction == "Check the internet connection.", "\(describe(lo)) \(took) s")
                if let rep = lo.report {
                    let retry = Date().addingTimeInterval(120)
                    let line = MacAppOutcome.statusLine(.libreoffice, .init(report: rep, kind: .cooldown, retryAfter: retry))
                    let answer = OfficeEngine.requestInstall(reason: "convert", installing: nil,
                                                             post: { _ in .failed(rep, retryAfter: ISO8601DateFormatter().string(from: retry), error: nil) })
                    let json = OfficeConvertResult.failed(answer).json
                    check("MO53", "stall: /status and __office-convert give the reason and the instruction, not the bare cause",
                          line.contains("no data arrived") && line.contains("Check the internet connection.") && line.contains("Briglia tries again after")
                            && !line.contains(": timeout ") && answer.detail?.contains("no data arrived") == true && json.contains("Check the internet connection.")
                            && (answer.next.first ?? "").hasPrefix("run the same command again after"), "\(line) | \(json)")
                    // 0.2.76 (follow-up 6): the answer's detail is the /status line's own words.
                    let refusedLine = MacAppOutcome.statusLine(.libreoffice, .init(report: rep, kind: .refused, retryAfter: nil))
                    let refusedAnswer = OfficeEngine.requestInstall(reason: "convert", installing: nil,
                                                                    post: { _ in .failed(rep, retryAfter: nil, error: nil) })
                    check("MO60", "office: __office-convert's detail is the /status line in the same words (reason, instruction, retry time), cooling down or refused",
                          answer.detail == String(line.dropFirst(2)) && refusedAnswer.detail == String(refusedLine.dropFirst(2))
                            && answer.detail?.hasSuffix("Briglia tries again after \(MacAppOutcome.localTime(retry)).") == true,
                          "\(answer.detail ?? "-") | \(line) | \(refusedAnswer.detail ?? "-") | \(refusedLine)")
                    // 0.2.76 (follow-up 7): during a cooldown or after a refusal the Office
                    // line names that state instead of the first-use install promise.
                    let src = MacAppSource.compiled(.libreoffice)
                    let recURL = MacAppOutcome.recordURL(.libreoffice, digest: src.digest)
                    let saved = FileManager.default.contents(atPath: recURL.path)
                    let until = Date().addingTimeInterval(600)
                    try PrivateStorage.ensureDirectory(recURL.deletingLastPathComponent())
                    try PackFS.writeJSON(MacAppOutcomeRecord(sourceDigest: src.digest, report: rep, at: Date(), kind: .cooldown, failures: 1,
                                                             retryAfter: until, noticeSent: true), recURL)
                    let cooling = OfficeStatus.line(forStatus: false) ?? ""
                    try PackFS.writeJSON(MacAppOutcomeRecord(sourceDigest: src.digest, report: rep, at: Date(), kind: .refused, failures: 2,
                                                             retryAfter: nil, noticeSent: true), recURL)
                    let refused = OfficeStatus.line(forStatus: false) ?? ""
                    try? FileManager.default.removeItem(at: recURL)
                    let plain = OfficeStatus.line(forStatus: false) ?? ""
                    if let saved { try saved.write(to: recURL) }
                    check("MO61", "doctor: during a LibreOffice cooldown or after a refusal the Office line says so, never the first-use promise; without one it is unchanged",
                          cooling == "Office conversion: LibreOffice not installed (its last install failed; Briglia tries again after \(MacAppOutcome.localTime(until)))"
                            && refused == "Office conversion: LibreOffice not installed (its install was refused; `briglia toolchain retry libreoffice`)"
                            && plain == "Office conversion: LibreOffice not installed (Briglia installs the official app the first time a document needs it)",
                          "\(cooling) | \(refused) | \(plain)")
                } else {
                    check("MO53", "stall: /status and __office-convert give the reason and the instruction, not the bare cause", false, "no report")
                }
                var off = fixtureSource(.libreoffice, server: s, dmg: dmg)
                off.urls = ["http://127.0.0.1:1/lo-current.dmg"]
                try writeInstallSeam([off])
                let offline = installApp(.libreoffice)
                let offLine = offline.report.map { MacAppOutcome.statusLine(.libreoffice, .init(report: $0, kind: .cooldown, retryAfter: Date())) } ?? ""
                check("MO54", "offline: the report, /status line and install line say there is no internet connection and to check it",
                      offline.report?.cause == .offline && offLine.contains("no internet connection") && offLine.contains("Check the internet connection.")
                        && MacAppInstaller.describe(offline).contains("no internet connection"), "\(describe(offline)) | \(offLine)")
                s.set("/chrome-silent.dmg", .init(silent: true))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: Data(), paths: ["/chrome-silent.dmg"])])
                let chrome = installApp(.chrome, env: stallEnv)
                check("MO55", "stall: Chrome's moving download on a silent network: one request, then timeout",
                      chrome.outcome == .failed && chrome.report?.cause == .timeout && s.hits("/chrome-silent.dmg") == 1
                        && chrome.report?.details["reason"]?.contains("no data arrived") == true, describe(chrome))
                s.set("/chrome-late.dmg", .init(failFirst: 100, delayMicros: 850_000))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: Data(), paths: ["/chrome-late.dmg"])])
                let late = installApp(.chrome, env: stallEnv.merging(["BRIGLIA_PACK_TEST_BACKOFF_MS": "300"]) { $1 })
                check("MO57", "stall: Chrome gets no second request once the address's no-data budget ran out during the backoff",
                      late.outcome == .failed && s.hits("/chrome-late.dmg") == 1, "\(describe(late)) hits \(s.hits("/chrome-late.dmg"))")
                // Round 2: a cancel during that backoff stays a cancel (no cool-down written).
                let src59 = fixtureSource(.chrome, server: s, dmg: Data(), paths: ["/chrome-late2.dmg"])
                s.set("/chrome-late2.dmg", .init(failFirst: 100, delayMicros: 700_000))
                try writeInstallSeam([src59])
                let record = MacAppOutcome.recordURL(.chrome, digest: src59.digest)
                let recordBefore = FileManager.default.contents(atPath: record.path)
                let done59 = MacAppsResults()
                // The supervisor's cancel watcher polls once a second, so the backoff
                // must outlast one poll after the request (0.6 s made it a race with
                // the poll phase: failed on a GitHub runner). The 1 s budget is spent
                // long before the 3 s backoff ends, so the order of the two checks
                // after the backoff is still what decides (P923).
                Thread.detachNewThread {
                    done59.add(self.installApp(.chrome, env: stallEnv.merging(["BRIGLIA_PACK_TEST_BACKOFF_MS": "3000"]) { $1 }))
                }
                _ = waitFor(30) { s.hits("/chrome-late2.dmg") >= 1 }
                Thread.sleep(forTimeInterval: 0.95)   // inside the 0.7 s + 3 s backoff, before the 1 s budget is gone
                _ = try? PackCancel.request(MacAppInstallRef.ref(.chrome))
                _ = waitFor(60) { done59.all.count == 1 }
                let r59 = done59.all.first
                check("MO59", "stall: a cancel during Chrome's backoff ends as cancelled even when the budget has run out; no cool-down is written",
                      r59?.outcome == .cancelled && s.hits("/chrome-late2.dmg") == 1
                        && FileManager.default.contents(atPath: record.path) == recordBefore,
                      "\(r59.map(describe) ?? "no result") hits \(s.hits("/chrome-late2.dmg"))")
                // 0.2.76 (follow-up 13): with the once-a-second watcher off, the
                // installer's own check still reads the request.
                let src62 = fixtureSource(.chrome, server: s, dmg: Data(), paths: ["/chrome-late3.dmg"])
                s.set("/chrome-late3.dmg", .init(failFirst: 100, delayMicros: 300_000))
                try writeInstallSeam([src62])
                let record62 = MacAppOutcome.recordURL(.chrome, digest: src62.digest)
                let before62 = FileManager.default.contents(atPath: record62.path)
                let done62 = MacAppsResults()
                Thread.detachNewThread {
                    done62.add(self.installApp(.chrome, env: stallEnv.merging(["BRIGLIA_PACK_TEST_BACKOFF_MS": "2000",
                                                                               "BRIGLIA_PACK_TEST_NO_CANCEL_WATCHER": "1"]) { $1 }))
                }
                _ = waitFor(30) { s.hits("/chrome-late3.dmg") >= 1 }
                Thread.sleep(forTimeInterval: 0.6)   // inside the 2 s backoff after the first failure
                _ = try? PackCancel.request(MacAppInstallRef.ref(.chrome))
                _ = waitFor(60) { done62.all.count == 1 }
                let r62 = done62.all.first
                check("MO62", "cancel: with the once-a-second watcher off, a cancel during Chrome's backoff still ends as cancelled at the next step (the installer reads the request itself); no second request, no cool-down",
                      r62?.outcome == .cancelled && s.hits("/chrome-late3.dmg") == 1
                        && FileManager.default.contents(atPath: record62.path) == before62,
                      "\(r62.map(describe) ?? "no result") hits \(s.hits("/chrome-late3.dmg"))")
                // (Codex round 1, finding 3) A LibreOffice download that saw the
                // cancel itself keeps its own report (with its URL).
                let slow = dmg.count / 1024 + 1
                s.set("/lo-slow.dmg", .init(body: dmg, chunk: 1024, pauseMicros: useconds_t(max(10_000, 4_000_000 / slow))))
                let src64 = fixtureSource(.libreoffice, server: s, dmg: dmg, paths: ["/lo-slow.dmg"])
                try writeInstallSeam([src64])
                let record64 = MacAppOutcome.recordURL(.libreoffice, digest: src64.digest)
                let before64 = FileManager.default.contents(atPath: record64.path)
                let done64 = MacAppsResults()
                Thread.detachNewThread { done64.add(self.installApp(.libreoffice)) }
                _ = waitFor(30) { s.hits("/lo-slow.dmg") >= 1 }
                Thread.sleep(forTimeInterval: 0.5)   // well inside the four-second transfer
                _ = try? PackCancel.request(MacAppInstallRef.ref(.libreoffice))
                _ = waitFor(60) { done64.all.count == 1 }
                let r64 = done64.all.first
                check("MO64", "cancel: a LibreOffice download that saw the cancel itself ends as cancelled with its own report (its URL kept), no cool-down",
                      r64?.outcome == .cancelled && r64?.report?.cause == .cancelled && r64?.report?.details["url"]?.contains("/lo-slow.dmg") == true
                        && FileManager.default.contents(atPath: record64.path) == before64,
                      "\(r64.map(describe) ?? "no result") \(String(describing: r64?.report?.details))")
            }
        }
    }

    func runInstallChrome() {
        run("install chrome") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg, contentType: "application/x-apple-diskimage"))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)])
                try FileManager.default.removeItem(at: userApps)
                let ann = MacAppsCounter()
                let r = installApp(.chrome, announced: ann)
                let t = target(.chrome)
                check("MI1", "install: a missing app is installed into a new Applications folder",
                      r.outcome == .installed && RuntimeFS.kind(t.path) == .directory && r.path == MacAppDetector.realPath(t.path), describe(r))
                check("MI2", "install: the Applications folder is created 0755", mode(userApps.path) == 0o755, "\(String(describing: mode(userApps.path)))")
                check("MI3", "install: the chat line is announced exactly once", ann.value == 1, "\(ann.value)")
                let receipt = try? PackFS.readJSON(MacAppReceipt.self, MacAppInstallRef.receipt(.chrome))
                check("MI4", "install: a receipt names path, version, code hash and the image's identifier",
                      receipt?.path == t.path && receipt?.version == "158.0.1.1" && (receipt?.cdhash.count ?? 0) >= 40
                        && receipt?.imageIdentifier == Self.fixtureImageId && r.imageIdentifier == Self.fixtureImageId, "\(String(describing: receipt))")
                check("MI5", "install: nothing of the attempt is left (record, reservation, scratch, staging, lock, image)",
                      installLeftovers(.chrome).isEmpty, "\(installLeftovers(.chrome))")
                check("MI6", "install: the installed copy carries no quarantine and is what detection selects",
                      (try? PackQuarantine.remaining(t)) == .some(nil) && MacAppDetector.detect(.chrome).selected?.bundle == MacAppDetector.realPath(t.path))
                let again = installApp(.chrome, announced: ann)
                check("MI7", "install: a second request finds the app, downloads nothing and announces nothing",
                      again.outcome == .alreadyPresent && s.hits("/chrome.dmg") == 1 && ann.value == 1, "\(describe(again)) hits \(s.hits("/chrome.dmg"))")
            }
        }
    }

    func runInstallConflict() {
        run("install conflict") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)])
                try MacAppsFixture.makeApp(in: userApps, .chrome, version: "1.0", signing: .unsigned)
                let before = MacAppsFixture.treeDigest(userApps)
                let ann = MacAppsCounter()
                let r = installApp(.chrome, announced: ann)
                check("MI10", "conflict: an unverified app at the target is never touched (user_app_conflict, nothing fetched)",
                      r.report?.cause == .user_app_conflict && MacAppsFixture.treeDigest(userApps) == before && s.hits("/chrome.dmg") == 0
                        && ann.value == 0, describe(r))
                check("MI11", "conflict: the report names the path to check", r.report?.details["path"] == target(.chrome).path
                      && r.report?.userAction?.contains(target(.chrome).path) == true, "\(String(describing: r.report))")
                PacksFixture.forceRemove(target(.chrome))
                let elsewhere = group.appendingPathComponent("elsewhere")
                try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: target(.chrome).path, withDestinationPath: elsewhere.path)
                let link = installApp(.chrome)
                check("MI12", "conflict: a link at the target is never followed or replaced",
                      link.report?.cause == .user_app_conflict && RuntimeFS.kind(target(.chrome).path) == .symlink
                        && ((try? FileManager.default.contentsOfDirectory(atPath: elsewhere.path)) ?? ["x"]).isEmpty, describe(link))
                try FileManager.default.removeItem(at: target(.chrome))
                try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "150.0.0.1")
                let present = installApp(.chrome)
                check("MI13", "conflict: a verified app anywhere (here /Applications) ends the request without a download",
                      present.outcome == .alreadyPresent && present.version == "150.0.0.1" && s.hits("/chrome.dmg") == 0
                        && RuntimeFS.kind(target(.chrome).path) == .absent, describe(present))
                // Something appears at the target while the install runs: the
                // exclusive rename refuses, the newcomer is untouched.
                PacksFixture.forceRemove(sysApps.appendingPathComponent(MacAppSpec.production(.chrome).bundleName))
                let gate = group.appendingPathComponent("pause-commit")
                let done = MacAppsResults()
                Thread.detachNewThread { done.add(self.installApp(.chrome, env: ["BRIGLIA_PACK_TEST_PAUSE": "macapp-before-commit:" + gate.path])) }
                let reached = waitFor(90) { RuntimeFS.kind(gate.path + ".reached") != .absent }
                try MacAppsFixture.makeApp(in: userApps, .chrome, version: "2.0", signing: .unsigned)
                let racing = MacAppsFixture.treeDigest(userApps)
                FileManager.default.createFile(atPath: gate.path, contents: Data())
                _ = waitFor(90) { done.all.count == 1 }
                let raced = done.all.first
                check("MI14", "conflict: an app that appears during the install is never replaced (exclusive rename)",
                      reached && raced?.report?.cause == .user_app_conflict && MacAppsFixture.treeDigest(userApps) == racing
                        && installLeftovers(.chrome).isEmpty, "\(raced.map(describe) ?? "no result") \(installLeftovers(.chrome))")
            }
        }
    }

    func runInstallSize() {
        run("install size") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                var src = fixtureSource(.chrome, server: s, dmg: dmg)
                src.sizeMin = 1000; src.sizeMax = Int64(dmg.count) + 10
                try writeInstallSeam([src])
                s.set("/chrome.dmg", .init(body: dmg, contentType: "text/html; charset=utf-8"))
                let html = installApp(.chrome)
                check("MI20", "size: a text/html answer is network_blocked", html.report?.cause == .network_blocked
                      && html.report?.details["content_type"]?.hasPrefix("text/html") == true, describe(html))
                s.set("/chrome.dmg", .init(body: dmg + Data(count: 64)))
                let long = installApp(.chrome)
                check("MI21", "size: a declared length above the range is refused up front",
                      long.report?.cause == .network_blocked && long.report?.details["declared_length"] != nil, describe(long))
                s.set("/chrome.dmg", .init(body: dmg + Data(count: 4096), declaredLength: -1))
                let extra = installApp(.chrome)
                check("MI22", "size: bytes beyond the range abort the download",
                      extra.report?.cause == .network_blocked && extra.report?.details["network_error"]?.contains("allowed size") == true, describe(extra))
                s.set("/chrome.dmg", .init(body: Data(count: 100)))
                let short = installApp(.chrome)
                check("MI23", "size: a declared length below the range is refused up front",
                      short.report?.cause == .network_blocked && short.report?.details["declared_length"] == "100", describe(short))
                check("MI24", "size: nothing installed, no refusal, nothing left behind",
                      RuntimeFS.kind(target(.chrome).path) == .absent && installLeftovers(.chrome).isEmpty
                        && RuntimeFS.kind(PackStorePaths.pinFile(MacAppInstallRef.ref(.chrome), "refused").path) == .absent,
                      "\(installLeftovers(.chrome))")
                // The downloader's range mode on its own.
                let file = group.appendingPathComponent("range.bin")
                s.set("/ok", .init(body: Data(repeating: 7, count: 2000), declaredLength: -1))
                let ok = PackDownloader(size: .range(1000...3000), destination: file, shouldCancel: { false }, onProgress: { _ in }).fetch(s.url("/ok"))
                check("MI25", "range: a close-delimited body inside the range is received whole and hashed",
                      (try? ok.get()) == RuntimeFS.sha256(Data(repeating: 7, count: 2000)), "\(ok)")
                s.set("/tiny", .init(body: Data(repeating: 7, count: 10), declaredLength: -1))
                let tiny = PackDownloader(size: .range(1000...3000), destination: file, shouldCancel: { false }, onProgress: { _ in }).fetch(s.url("/tiny"))
                if case .failure(let f) = tiny { check("MI26", "range: a close-delimited body below the range is not complete", f.details["network_error"]?.contains("ended early") == true, "\(f)") }
                else { check("MI26", "range: a close-delimited body below the range is not complete", false, "\(tiny)") }
                s.set("/exact", .init(body: Data(repeating: 1, count: 500)))
                let exact = PackDownloader(expected: 500, destination: file, shouldCancel: { false }, onProgress: { _ in }).fetch(s.url("/exact"))
                check("MI27", "range: exact mode is unchanged for pinned downloads", (try? exact.get()) == RuntimeFS.sha256(Data(repeating: 1, count: 500)), "\(exact)")
            }
        }
    }

    func runInstallImageSignature() {
        run("install image signature") {
            try withAppServer { s in
                let bad = try makeAppImage(.chrome, version: "158.0.1.1", image: .other)
                s.set("/chrome.dmg", .init(body: bad))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: bad)])
                let r = installApp(.chrome)
                let refused = PackStorePaths.pinFile(MacAppInstallRef.ref(.chrome), "refused")
                check("MI30", "image: a disk image not signed by the publisher is re-downloaded once, then refused",
                      r.report?.cause == .hash_mismatch_repeated && r.report?.step == .refused && s.hits("/chrome.dmg") == 2
                        && r.refusalNotice?.contains("not signed by its publisher") == true && record(.chrome)?.kind == .refused
                        && RuntimeFS.kind(refused.path) == .absent, describe(r))
                check("MI31", "image: it was never attached or copied (nothing installed, nothing left)",
                      RuntimeFS.kind(target(.chrome).path) == .absent && installLeftovers(.chrome).isEmpty, "\(installLeftovers(.chrome))")
                let again = installApp(.chrome)
                check("MI32", "image: a refused app is not downloaded again without --retry",
                      again.report?.cause == .hash_mismatch_repeated && s.hits("/chrome.dmg") == 2, describe(again))
                let unsigned = try makeAppImage(.chrome, version: "158.0.1.1", image: .unsigned)
                s.set("/chrome.dmg", .init(body: unsigned))
                let strict = installApp(.chrome, retry: true)
                check("MI33", "image: after --retry an unsigned image is refused at the first mismatch",
                      strict.report?.cause == .hash_mismatch_repeated && s.hits("/chrome.dmg") == 3, describe(strict))
                let good = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: good))
                let fixed = installApp(.chrome, retry: true)
                check("MI34", "image: --retry with a properly signed image installs", fixed.outcome == .installed
                      && RuntimeFS.kind(refused.path) == .absent, describe(fixed))
            }
        }
    }

    func runInstallVerify() {
        run("install verify") {
            try withAppServer { s in
                let impostor = try makeAppImage(.chrome, version: "158.0.1.1", app: .otherIdentity)
                s.set("/chrome.dmg", .init(body: impostor))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: impostor)])
                let sig = installApp(.chrome)
                check("MI40", "verify: an app failing the strict publisher check is signature_invalid and never installed",
                      sig.report?.cause == .signature_invalid && sig.report?.step == .verify && RuntimeFS.kind(target(.chrome).path) == .absent
                        && installLeftovers(.chrome).isEmpty, "\(describe(sig)) \(installLeftovers(.chrome))")
                let good = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                let notar = installApp(.chrome)
                check("MI41", "verify: Chrome whose notarization is not confirmed is refused (notarization_unconfirmed), nothing copied",
                      notar.report?.cause == .notarization_unconfirmed && notar.report?.details["status"] != nil
                        && RuntimeFS.kind(target(.chrome).path) == .absent && installLeftovers(.chrome).isEmpty, describe(notar))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: good)], floors: ["chrome": "159"])
                let floor = installApp(.chrome)
                check("MI42", "verify: a download below the security floor is never installed",
                      floor.report?.cause == .below_floor && RuntimeFS.kind(target(.chrome).path) == .absent, describe(floor))
                let empty = try makeAppImage(.chrome, version: "158.0.1.1", withApp: false)
                s.set("/chrome.dmg", .init(body: empty))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: empty)])
                let none = installApp(.chrome)
                check("MI43", "verify: an image without the app folder is archive_unsafe and detached",
                      none.report?.cause == .archive_unsafe && installLeftovers(.chrome).isEmpty, "\(describe(none)) \(installLeftovers(.chrome))")
            }
        }
    }

    func runInstallLibreOffice() {
        run("install libreoffice") {
            try withAppServer { s in
                let dmg = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-archive.dmg", .init(body: dmg))
                let src = fixtureSource(.libreoffice, server: s, dmg: dmg)
                try writeInstallSeam([src])
                let ann = MacAppsCounter()
                let r = installApp(.libreoffice, announced: ann)
                check("MI50", "LibreOffice: current path gone → the archive copy is used and installed",
                      r.outcome == .installed && s.hits("/lo-current.dmg") == 1 && s.hits("/lo-archive.dmg") == 1 && ann.value == 1, describe(r))
                PacksFixture.forceRemove(target(.libreoffice))
                s.set("/lo-current.dmg", .init(body: Data(count: dmg.count)))
                let second = installApp(.libreoffice)
                check("MI51", "LibreOffice: a hash mismatch on the current path is not yet a refusal; the archive installs",
                      second.outcome == .installed && s.hits("/lo-current.dmg") == 2 && s.hits("/lo-archive.dmg") == 2, describe(second))
                PacksFixture.forceRemove(target(.libreoffice))
                s.set("/lo-archive.dmg", .init(body: Data(count: dmg.count)))
                let both = installApp(.libreoffice)
                let refused = (try? PackFS.readJSON(MacAppOutcomeRecord.self, MacAppOutcome.recordURL(.libreoffice, digest: src.digest))) ?? nil
                check("MI52", "LibreOffice: a second mismatch (archive) refuses and records it for this pin",
                      both.report?.cause == .hash_mismatch_repeated && refused?.kind == .refused && refused?.sourceDigest == src.digest
                        && both.refusalNotice?.contains("fingerprint") == true && RuntimeFS.kind(target(.libreoffice).path) == .absent, describe(both))
                // A refusal of another (older) pin does not block this one.
                var other = src
                other.version = "26.8.4.1"
                s.set("/lo-archive.dmg", .init(body: dmg))
                s.set("/lo-current.dmg", .init(body: dmg))
                try writeInstallSeam([other])
                let fresh = installApp(.libreoffice)
                check("MI53", "LibreOffice: a refusal recorded for an older pin does not apply to a new pin",
                      fresh.outcome == .installed, describe(fresh))
                PacksFixture.forceRemove(target(.libreoffice))
                let hits = s.hits("/lo-current.dmg") + s.hits("/lo-archive.dmg")
                try writeInstallSeam([src], floors: ["libreoffice": "26.9"])
                // §35.2: this pin's refusal (MI52) stays until `retry`; clear it to reach the floor check.
                MacAppOutcome.clear(.libreoffice, source: src)
                let floor = installApp(.libreoffice)
                check("MI54", "LibreOffice: a pin below the advisory floor is briglia_update_required with no download",
                      floor.report?.cause == .briglia_update_required && s.hits("/lo-current.dmg") + s.hits("/lo-archive.dmg") == hits, describe(floor))
                try writeInstallSeam([src], architecture: "x86_64")
                let arch = installApp(.libreoffice)
                check("MI55", "LibreOffice: a Mac the pin does not cover gets a report, no download",
                      arch.outcome == .failed && arch.report?.details["architecture"] == "x86_64"
                        && s.hits("/lo-current.dmg") + s.hits("/lo-archive.dmg") == hits, describe(arch))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: dmg, notarization: "identifier \"org.briglia.not-notarized\"")])
                // §35.2: MI54's update-required refusal belongs to this pin; an update would clear it.
                MacAppOutcome.clear(.libreoffice, source: src)
                let notar = installApp(.libreoffice)
                check("MI56", "LibreOffice: the separate notarization check failing refuses the install (notarization_unconfirmed)",
                      notar.report?.cause == .notarization_unconfirmed && RuntimeFS.kind(target(.libreoffice).path) == .absent
                        && installLeftovers(.libreoffice).isEmpty, describe(notar))
            }
        }
    }

    func runInstallCrash() {
        run("install crash") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)])
                let ref = MacAppInstallRef.ref(.chrome)
                for (id, point, staged) in [("MI60", "macapp-after-copy", true), ("MI61", "macapp-before-rename", true),
                                            ("MI62", "macapp-dmg-attached", false)] {
                    let killed = installApp(.chrome, env: ["BRIGLIA_PACK_TEST_CRASH": point])
                    let stagedNames = ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).filter { $0.hasPrefix("chrome-") }
                    let left = RuntimeFS.kind(PackStorePaths.pinFile(ref, "attempt.json").path) == .regular && (!staged || !stagedNames.isEmpty)
                    let next = installApp(.chrome)
                    check(id, "crash at \(point): the next install recovers (staging, image, record) and installs",
                          killed.outcome == .failed && left && RuntimeFS.kind(target(.chrome).path) == .directory && next.outcome == .installed
                            && installLeftovers(.chrome).isEmpty, "\(describe(killed)) left=\(left) \(describe(next)) \(installLeftovers(.chrome))")
                    PacksFixture.forceRemove(target(.chrome))
                }
                let after = installApp(.chrome, env: ["BRIGLIA_PACK_TEST_CRASH": "macapp-after-rename"])
                let appThere = RuntimeFS.kind(target(.chrome).path) == .directory
                let next = installApp(.chrome)
                check("MI63", "crash after the rename: the app is complete and verified; the next request finds it and cleans up",
                      after.outcome == .failed && appThere && next.outcome == .alreadyPresent && installLeftovers(.chrome).isEmpty,
                      "\(describe(after)) \(describe(next)) \(installLeftovers(.chrome))")
            }
        }
    }

    func runInstallConcurrency() {
        run("install concurrency") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg, chunk: 4096, pauseMicros: 2000))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)])
                let ann = MacAppsCounter()
                let results = MacAppsResults()
                let g = DispatchGroup()
                for _ in 0..<2 {
                    g.enter()
                    Thread.detachNewThread {
                        results.add(self.installApp(.chrome, announced: ann))
                        g.leave()
                    }
                }
                g.wait()
                let outcomes = results.all.map(\.outcome.rawValue).sorted()
                check("MI70", "two installers at once: one download, one install, the other finds it; one chat line",
                      outcomes == ["already_present", "installed"] && s.hits("/chrome.dmg") == 1 && ann.value == 1,
                      "\(outcomes) hits \(s.hits("/chrome.dmg")) announced \(ann.value)")
                PacksFixture.forceRemove(target(.chrome))
                // The assistant's owner: concurrent needs join one install.
                let said = MacAppsCounter()
                let owner = MacAppInstallOwner()
                let env = installEnvironment()
                let sem = DispatchSemaphore(value: 0)
                let joined = MacAppsResults()
                let binary = selfBinary
                Task {
                    await owner.setChildForSelftest(binary: binary, environment: env)
                    await owner.setAnnouncer { _ in said.bump() }
                    async let a = owner.ensure(.chrome, reason: "browse")
                    async let b = owner.ensure(.chrome, reason: "html-pdf")
                    let (ra, rb) = await (a, b)
                    joined.add(ra); joined.add(rb)
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 120)
                _ = waitFor(5) { said.value >= 1 }
                check("MI71", "owner: two needs in one assistant share one install and one chat line",
                      joined.all.count == 2 && joined.all.allSatisfy { $0.outcome == .installed } && s.hits("/chrome.dmg") == 2 && said.value == 1,
                      "\(joined.all.map(\.outcome.rawValue)) hits \(s.hits("/chrome.dmg")) said \(said.value)")
            }
        }
    }

    func waitFor(_ seconds: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; usleep(50_000) }
        return cond()
    }

    func runInstallRequests() {
        run("install requests") {
            // Plan §30.9: a child process asks its assistant over the app
            // socket (`macapp_request`); the socket is replaced in process by
            // the assistant's own handler, whose install start is recorded.
            final class Asked: @unchecked Sendable {
                private let lock = NSLock(); private var items: [String] = []; private var types: [String] = []
                func start(_ app: MacAppID, _ reason: String) { lock.lock(); items.append("\(app.rawValue):\(reason)"); lock.unlock() }
                func sent(_ type: String) { lock.lock(); types.append(type); lock.unlock() }
                var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
                var sentTypes: [String] { lock.lock(); defer { lock.unlock() }; return types }
                func clear() { lock.lock(); items = []; types = []; lock.unlock() }
            }
            let asked = Asked()
            MacAppInstallRequests.startForTesting = { asked.start($0, $1) }
            OwnerSocket.transportForTesting = { o in asked.sent(o["type"] as? String ?? ""); return MacAppInstallRequests.handle(o) }
            defer { MacAppInstallRequests.startForTesting = nil; OwnerSocket.transportForTesting = nil }
            let posted = MacAppInstallRequests.post(.chrome, reason: "html-pdf")
            check("MI80", "requests: a request goes to the assistant over the app socket (macapp_request) and starts that app's install",
                  posted && asked.sentTypes == ["macapp_request"] && asked.all == ["chrome:html-pdf"], "\(posted) \(asked.sentTypes) \(asked.all)")
            asked.clear()
            let unknown = MacAppInstallRequests.handle(["type": "macapp_request", "app": "safari", "reason": "x"])
            let missing = MacAppInstallRequests.handle(["type": "macapp_request"])
            let odd = MacAppInstallRequests.handle(["type": "macapp_request", "app": "libreoffice", "reason": "../x y"])
            check("MI81", "requests: an unknown or missing app starts nothing; an odd reason is replaced",
                  unknown["state"] as? String == "failed" && missing["state"] as? String == "failed"
                    && odd["state"] as? String == "started" && asked.all == ["libreoffice:request"], "\(unknown) \(missing) \(odd) \(asked.all)")
            asked.clear()
            let input = group.appendingPathComponent("in.html")
            try Data("<p>x</p>".utf8).write(to: input)
            // v7.8 (§31.1 item 3): Chrome no longer prints, so HTML→PDF never
            // asks for a Chrome install (Browse still does).
            let facts = HTMLPDFFacts(pack: .unusable(reason: "r", failure: HTMLPDFFailure(error: "render_isolation_unavailable")),
                                     webkitBuild: "1", webkitAdmitted: false)
            let res = HTMLPDFRender.render(input: input, output: group.appendingPathComponent("out.pdf"), paper: "a4", facts: facts)
            check("MI82", "requests: HTML→PDF never asks the assistant to install Chrome (v7.8)",
                  asked.sentTypes.isEmpty && asked.all.isEmpty && res.error == "render_isolation_unavailable", "\(res) \(asked.all)")
            OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.unavailable }
            check("MI84", "requests: with no running assistant a request is not delivered",
                  !MacAppInstallRequests.post(.chrome, reason: "browse") && asked.all.isEmpty)
        }
    }

    func runInstallStatus() {
        run("install status") {
            // Plan §30.9: `/status` and doctor through PackStatusHooks.
            MacAppStatus.register(); MacAppStatus.register()
            check("MI95", "status: the hook is registered once (by id)",
                  PackStatusHooks.all.filter { $0.id == MacAppStatus.hookId }.count == 1)
            try PackFS.writeJSON(HTMLPDFResult(ok: true, engine: "webkit", engineVersion: "22625.1", reason: "Chrome not installed yet", pdf: "/x.pdf", pages: 1),
                                 MacAppRecords.lastRender)
            let hook = PackStatusHooks.all.first { $0.id == MacAppStatus.hookId }
            let st = hook?.statusLines() ?? [], dr = hook?.doctorLines() ?? []
            check("MI96", "status: /status and doctor show the last HTML→PDF engine with WebKit's reason",
                  st.contains("🖨️ Last HTML→PDF: Apple WebKit 22625.1 (Chrome not installed yet)")
                    && dr.contains("· last HTML→PDF: Apple WebKit 22625.1 (Chrome not installed yet)"), "\(st) \(dr)")
            try PackFS.writeJSON(HTMLPDFResult(ok: false, reason: "no engine proven", error: "render_isolation_unavailable"), MacAppRecords.lastRender)
            let refused = MacAppStatus.lastEngine()
            try PackFS.writeJSON(HTMLPDFResult(ok: false, engine: "webkit", engineVersion: "22625.1", reason: "Chrome not installed yet", error: "timeout"),
                                 MacAppRecords.lastRender)
            let failed = MacAppStatus.lastEngine()
            check("MI97", "status: a refusal, and a failed render of a known engine, are shown as such with the fallback reason",
                  refused == "refused: render_isolation_unavailable (no engine proven)"
                    && failed == "Apple WebKit 22625.1 failed: timeout (Chrome not installed yet)", "\(refused ?? "nil") | \(failed ?? "nil")")
            let ref = MacAppInstallRef.ref(.chrome)
            try PackFS.writeJSON(PackProgressRecord(phase: "download", bytes: 50, total: 200, updatedAt: Date()), MacAppInstallRef.progress(.chrome))
            let dead = MacAppStatus.installing(.chrome)
            try PackFS.writeJSON(PackAttemptRecord(attemptId: "st", bootId: RuntimeProcessIdentity.bootId(), coordinator: .current,
                                                   supervisor: .current, generation: 0, startedAt: Date()),
                                 PackStorePaths.pinFile(ref, "attempt.json"))
            guard case .locked(let held) = PackFlock.take(PackStorePaths.pinFile(ref, "lock"), mode: .exclusive, create: true) else {
                throw PackStoreError("could not take the install lock")
            }
            let live = MacAppStatus.statusLines()
            held.release()
            try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "attempt.json"))
            try? PackFS.unlinkFile(MacAppInstallRef.progress(.chrome))
            check("MI98", "status: a live install shows its progress; a progress file without a live supervisor shows nothing",
                  dead == nil && live.contains("📦 Installing Google Chrome: downloading, 25 %"), "\(dead ?? "nil") \(live)")
            try PackFS.writeJSON(MacAppReceipt(app: "chrome", path: "/Users/x/Applications/Google Chrome.app", version: "158.0.1.1", cdhash: "ab",
                                               source: "https://dl.google.com/x.dmg", installedAt: Date(timeIntervalSince1970: 1_796_040_000)),
                                 MacAppInstallRef.receipt(.chrome))
            let rec = MacAppStatus.doctorLines()
            try? PackFS.unlinkFile(MacAppInstallRef.receipt(.chrome))
            try? PackFS.unlinkFile(MacAppRecords.lastRender)
            check("MI99", "status: doctor lists what Briglia installed (the receipt)",
                  rec.contains("· Google Chrome 158.0.1.1: installed by Briglia at /Users/x/Applications/Google Chrome.app on 2026-11-30"), "\(rec)")
        }
    }

    func runInstallTextAndSeams() {
        run("install text and seams") {
            check("MI90", "text: the Chrome line names Google and links Google's terms (§28.1)",
                  MacAppInstallText.announcement(.chrome) == "Installing Google Chrome from Google to do this (about a minute). Chrome is Google software under Google's terms: https://www.google.com/chrome/terms/")
            check("MI91", "text: the LibreOffice line (§26.1)", MacAppInstallText.announcement(.libreoffice) == "Installing LibreOffice to convert this, about a minute.")
            let c = MacAppSource.production(.chrome), l = MacAppSource.production(.libreoffice)
            check("MI92", "sources: upstream hosts only, https, Chrome as a 100–600 MB range, LibreOffice pinned",
                  c.urls == ["https://dl.google.com/chrome/mac/universal/stable/GGRO/googlechrome.dmg"] && c.downloadSize == .range(100_000_000...600_000_000)
                    && c.imageRequirement?.contains("EQHXZ8M8AV") == true && c.notarizationCombined
                    && l.urls.count == 2 && l.urls[0].hasPrefix("https://download.documentfoundation.org/")
                    && l.urls[1].hasPrefix("https://downloadarchive.documentfoundation.org/") && l.downloadSize == .exact(300_731_117)
                    && l.sha256 == "66524a2350123ab7dfd48c76be86f3e8e371fb2e2acb606cd0e734e9aa455454" && !l.notarizationCombined)
            check("MI93", "lock: one constant installer lock per app across releases",
                  MacAppInstallRef.ref(.chrome) == MacAppInstallRef.ref(.chrome) && MacAppInstallRef.ref(.chrome).pack == "macapps"
                    && MacAppInstallRef.ref(.chrome).pin32 != MacAppInstallRef.ref(.libreoffice).pin32)
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)], installDir: false)
                let r = installApp(.chrome)
                check("MI94", "seams: a dev seam without an install folder installs nothing anywhere",
                      r.outcome == .failed && s.hits("/chrome.dmg") == 0 && RuntimeFS.kind(target(.chrome).path) == .absent, describe(r))
            }
        }
    }
}

// MARK: - Round-1 corrections (announce order, refusal notice, hosts, size, volume, cleanup)

extension MacAppsHarness {
    func runInstallRound1() {
        run("install round1 announce") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)])
                let owner = MacAppInstallOwner()
                let entered = MacAppsCounter()
                let gate = DispatchSemaphore(value: 0)
                let done = MacAppsResults()
                let env = installEnvironment(), binary = selfBinary
                Task {
                    await owner.setChildForSelftest(binary: binary, environment: env)
                    await owner.setAnnouncer { _ in
                        entered.bump()
                        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                            DispatchQueue.global().async { gate.wait(); c.resume() }
                        }
                    }
                    done.add(await owner.ensure(.chrome, reason: "browse"))
                }
                let reached = waitFor(60) { entered.value == 1 }
                usleep(1_500_000)
                let hitsWhileBlocked = s.hits("/chrome.dmg")
                gate.signal()
                _ = waitFor(120) { done.all.count == 1 }
                check("MI72", "announce: nothing is downloaded until the chat line has been sent",
                      reached && hitsWhileBlocked == 0 && done.all.first?.outcome == .installed && s.hits("/chrome.dmg") == 1,
                      "reached \(reached) hits-while-blocked \(hitsWhileBlocked) \(done.all.first.map(describe) ?? "no result")")
            }
        }
        run("install round1 refusal notice") {
            try withAppServer { s in
                let bad = try makeAppImage(.chrome, version: "158.0.1.1", image: .other)
                s.set("/chrome.dmg", .init(body: bad))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: bad)])
                let owner = MacAppInstallOwner()
                let said = MacAppsSaid()
                let done = MacAppsResults()
                let env = installEnvironment(), binary = selfBinary
                let sem = DispatchSemaphore(value: 0)
                Task {
                    await owner.setChildForSelftest(binary: binary, environment: env)
                    await owner.setAnnouncer { said.add($0) }
                    done.add(await owner.ensure(.chrome, reason: "html-pdf"))
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 120)
                let lines = said.all
                check("MI73", "refusal: an install the assistant started tells the owner once (install line, then the refusal)",
                      done.all.first?.report?.cause == .hash_mismatch_repeated && lines.count == 2
                        && lines.first == MacAppInstallText.announcement(.chrome) && lines.last?.contains("refused a download") == true, "\(lines)")
            }
        }
        run("install round1 hosts") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/real.dmg", .init(body: dmg))
                s.set("/hop", .init(redirect: "http://localhost:\(s.port)/real.dmg"))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg, paths: ["/hop"])])
                let r = installApp(.chrome)
                check("MI28", "hosts: a Chrome redirect to another host is refused before it is followed",
                      r.report?.cause == .network_blocked && r.report?.details["network_error"]?.contains("host not allowed") == true
                        && s.hits("/real.dmg") == 0 && installLeftovers(.chrome).isEmpty, describe(r))
                s.set("/hop", .init(redirect: s.url("/real.dmg")))
                let ok = installApp(.chrome)
                check("MI29", "hosts: a redirect within the allowed host is followed", ok.outcome == .installed && s.hits("/real.dmg") == 1, describe(ok))
            }
        }
        run("install round1 size and volume") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg))
                var small = fixtureSource(.chrome, server: s, dmg: dmg)
                small.installedBound = 1000
                try writeInstallSeam([small])
                let big = installApp(.chrome)
                check("MI44", "size: a copy larger than its bound is refused even when it finishes before the poll",
                      big.report?.cause == .archive_unsafe && big.report?.details["reason"]?.contains("larger") == true
                        && RuntimeFS.kind(target(.chrome).path) == .absent && installLeftovers(.chrome).isEmpty, describe(big))
                let hits = s.hits("/chrome.dmg")
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)], installFree: 1000)
                let full = installApp(.chrome)
                check("MI45", "volume: too little space where the app goes is disk_full before any download",
                      full.report?.cause == .disk_full && full.report?.step == .disk && s.hits("/chrome.dmg") == hits, describe(full))
            }
        }
        run("install round1 cleanup") {
            try withAppServer { s in
                let dmg = try makeAppImage(.chrome, version: "158.0.1.1")
                s.set("/chrome.dmg", .init(body: dmg))
                try writeInstallSeam([fixtureSource(.chrome, server: s, dmg: dmg)])
                let ref = MacAppInstallRef.ref(.chrome)
                let killed = installApp(.chrome, env: ["BRIGLIA_PACK_TEST_CRASH": "macapp-mid-cleanup"])
                let scratchLeft = PackFS.names(in: PackStorePaths.tmpDir).contains { $0.hasPrefix(ref.pin32) }
                let recordLeft = RuntimeFS.kind(PackStorePaths.pinFile(ref, "attempt.json").path) == .regular
                let next = installApp(.chrome)
                check("MI64", "cleanup: a crash after the commit keeps the record until scratch and image state are gone; the next request cleans",
                      killed.outcome == .failed && scratchLeft && recordLeft && next.outcome == .alreadyPresent
                        && installLeftovers(.chrome).isEmpty && RuntimeFS.kind(MacAppInstallRef.committed(.chrome).path) == .absent,
                      "scratch \(scratchLeft) record \(recordLeft) \(describe(next)) \(installLeftovers(.chrome))")
                PacksFixture.forceRemove(target(.chrome))
                let gate = group.appendingPathComponent("pause-after-commit")
                let done = MacAppsResults()
                Thread.detachNewThread { done.add(self.installApp(.chrome, env: ["BRIGLIA_PACK_TEST_PAUSE": "macapp-after-commit:" + gate.path])) }
                let reached = waitFor(90) { RuntimeFS.kind(gate.path + ".reached") != .absent }
                let late = try? PackCancel.request(ref)
                FileManager.default.createFile(atPath: gate.path, contents: Data())
                _ = waitFor(90) { done.all.count == 1 }
                let markerFail = MacAppsResults()
                let gate2 = group.appendingPathComponent("pause-before-commit")
                PacksFixture.forceRemove(target(.chrome))
                Thread.detachNewThread { markerFail.add(self.installApp(.chrome, env: ["BRIGLIA_PACK_TEST_PAUSE": "macapp-before-commit:" + gate2.path])) }
                let reached2 = waitFor(90) { RuntimeFS.kind(gate2.path + ".reached") != .absent }
                try FileManager.default.createDirectory(at: MacAppInstallRef.committed(.chrome), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: gate2.path, contents: Data())
                _ = waitFor(90) { markerFail.all.count == 1 }
                let failedCommit = markerFail.all.first
                let nothingMoved = RuntimeFS.kind(target(.chrome).path) == .absent
                try FileManager.default.removeItem(at: MacAppInstallRef.committed(.chrome))
                let after = installApp(.chrome)
                check("MI66", "cleanup: without a commit marker nothing is moved into place; the next request installs",
                      reached2 && failedCommit?.outcome == .failed && nothingMoved && after.outcome == .installed && installLeftovers(.chrome).isEmpty,
                      "\(failedCommit.map(describe) ?? "no result") moved \(!nothingMoved) \(describe(after)) \(installLeftovers(.chrome))")
                check("MI65", "cleanup: a cancel request after the commit reads already_complete",
                      reached && late == .alreadyComplete(generation: 0) && done.all.first?.outcome == .installed
                        && installLeftovers(.chrome).isEmpty, "\(String(describing: late)) \(done.all.first.map(describe) ?? "no result")")
            }
        }
    }
}

final class MacAppsSaid: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
#endif
