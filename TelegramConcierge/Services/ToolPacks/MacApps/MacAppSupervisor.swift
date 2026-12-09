import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Unattended install of the official apps (plan §26.3, §28.1)
//
// `briglia __macapp-supervise` is dispatched first in `main`, like
// `__pack-supervise`, and speaks the same protocol: one request line on
// stdin (EOF later = the coordinator died = cancel), `PROGRESS` lines, one
// `ANNOUNCE` line right before the download starts (the coordinator turns it
// into the one chat line of §28.1), one `RESULT` line.
//
// One installer per app per machine: the M1b install lock of a synthetic
// pin (`macapps/<app>-<pin32>.lock`, constant across releases), with M1b's
// attempt record, worker groups, recovery, reservation, disk-image state
// and cancel handshake. Under the lock:
//   recover a dead attempt (workers, disk image, scratch, reservation) and
//   delete its leftover staging folder; re-detect (a verified app now present
//   = done); refusal and floor checks; never touch an existing
//   `~/Applications/<App>.app` (`user_app_conflict`); reserve the disk;
//   download (Chrome: https from dl.google.com, size range, the image's own
//   signature against Google's Team ID before it is attached; LibreOffice:
//   pinned size and SHA-256, current path then archive); attach read-only;
//   `ditto --norsrc --noextattr` into `~/Library/Caches/briglia-install/
//   <app>-<attempt>/`; detach; strict signature, then notarization (Chrome:
//   one combined requirement; LibreOffice: a separate `notarized` check, any
//   failure refuses); version ≥ floor; no quarantine; then the commit:
//   `renamex_np(RENAME_EXCL)` into `~/Applications` (created 0755 if
//   missing), which never replaces anything. A crash before the rename leaves
//   only staging (recovery deletes it); after it, a complete app that
//   detection verifies. Nothing is ever opened, registered or quarantined.

struct MacAppInstallRequest: Codable, Equatable, Sendable {
    var app: String
    var retryRefusal: Bool = false
}

struct MacAppInstallResult: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable { case installed, alreadyPresent = "already_present", failed, cancelled }
    var outcome: Outcome
    var app: String
    /// The verified app's bundle (installed or already present).
    var path: String?
    var version: String?
    /// Chrome: the disk image's signing identifier (`GoogleChrome-<v>-GGRO`).
    var imageIdentifier: String?
    var report: PackFailureReport?
    /// Set once per refusal (§7.3): the owner notice text.
    var refusalNotice: String?
    var attemptId: String?
    var seconds: Double?
    /// Plan §35.2–§35.3: answered from the outcome record without an
    /// attempt (refused, or cooling down until `retryAfter`).
    var blocked: Bool?
    var retryAfter: Date?
    /// false when the failure could not be recorded (the owner keeps it).
    var recorded: Bool?
}

/// `macapps/<app>.json`: for status only. Briglia never updates, moves or
/// removes the app afterwards (§26.3).
struct MacAppReceipt: Codable, Equatable, Sendable {
    var app: String
    var path: String
    var version: String
    var cdhash: String
    var source: String
    var imageIdentifier: String?
    var installedAt: Date
}

enum MacAppInstallRef {
    /// The synthetic pin of an app's installer: constant across releases,
    /// so two Briglia versions never install the same app at once.
    static func ref(_ app: MacAppID) -> PackPinRef {
        PackPinRef(pack: "macapps", version: app.rawValue, digest: RuntimeFS.sha256(Data("briglia-macapp:\(app.rawValue)".utf8)))
    }
    static func receipt(_ app: MacAppID) -> URL { MacAppRecords.dir.appendingPathComponent("\(app.rawValue).json") }
    static func progress(_ app: MacAppID) -> URL { PackStorePaths.pinFile(ref(app), "progress") }
    /// `<stem>-g0.complete`: the app was moved into place; what PackCancel
    /// reads as `already_complete` (an app attempt has no generation folder,
    /// and g0 is never a pack generation).
    static func committed(_ app: MacAppID) -> URL { PackStorePaths.genSidecar(ref(app), 0, "complete") }
}

enum MacAppSupervisor {
    static func readRequest() -> MacAppInstallRequest? {
        var buf = [UInt8]()
        var byte: UInt8 = 0
        while buf.count < 1 << 16 {
            let n = read(STDIN_FILENO, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            if byte == 0x0a { break }
            buf.append(byte)
        }
        return try? JSONDecoder().decode(MacAppInstallRequest.self, from: Data(buf))
    }

    /// Set when the coordinator writes `ANNOUNCED` (its chat line was sent).
    nonisolated(unsafe) static var announcedFlag = false
    static let announcedLock = NSLock()
    static var announced: Bool { announcedLock.lock(); defer { announcedLock.unlock() }; return announcedFlag }

    /// stdin after the request: `ANNOUNCED` lines from the coordinator; EOF =
    /// the coordinator is gone (cancel), as `__pack-supervise`.
    static func watchParent() {
        Thread.detachNewThread {
            var line = [UInt8]()
            var byte: UInt8 = 0
            while true {
                let n = read(STDIN_FILENO, &byte, 1)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { PackSupervisor.flags.parentGone = true; return }
                if byte == 0x0a {
                    if String(decoding: line, as: UTF8.self) == "ANNOUNCED" { announcedLock.lock(); announcedFlag = true; announcedLock.unlock() }
                    line.removeAll()
                } else if line.count < 256 { line.append(byte) }
            }
        }
    }

    static func finish(_ r: MacAppInstallResult) -> Never {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        PackSupervisor.emit("RESULT", (try? enc.encode(r)) ?? Data("{}".utf8))
        exit(r.outcome == .failed ? 1 : r.outcome == .cancelled ? 2 : 0)
    }

    static func main(_ args: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        termSource.setEventHandler { PackSupervisor.flags.term = true }
        termSource.resume()
        guard let req = readRequest() else {
            finish(MacAppInstallResult(outcome: .failed, app: "", report: .make("macapps", step: .download, cause: .store_error,
                                                                               details: ["reason": "no install request on stdin"])))
        }
        watchParent()
        PackSeams.crash("macapp-supervisor-start")
        let started = Date()
        var r = MacAppSupervisorRun(request: req).run()
        r.seconds = Date().timeIntervalSince(started)
        finish(r)
    }
}

final class MacAppSupervisorRun {
    let request: MacAppInstallRequest
    var app: MacAppID = .chrome
    var spec: MacAppSpec!
    var source: MacAppSource!
    var ref: PackPinRef!
    var lock: PackInstallLock!
    var attemptId: String?
    var runner: PackWorkerRunner?
    var seenRequests = Set<String>()
    let seenLock = NSLock()
    var finalState: (PackCancelAck.State, [Int32])?
    var lastProgress = Date.distantPast
    var imageIdentifier: String?
    let selfPath = PackInstaller.selfPath

    init(request: MacAppInstallRequest) { self.request = request }

    var cancelled: Bool { PackSupervisor.flags.cancel }

    func report(_ step: PackFailureReport.Step, _ cause: PackFailureReport.Cause, _ details: [String: String] = [:],
                userAction: String? = nil, next: [String] = []) -> PackFailureReport {
        var rep = PackFailureReport.make("macapps", ref: ref, step: step, cause: cause, details: details, userAction: userAction, next: next)
        rep.pack = app.rawValue
        rep.name = spec?.displayName
        rep.version = source?.version
        if rep.nextActions.isEmpty { rep.nextActions = ["briglia __macapp-detect \(app.rawValue)"] }
        return rep
    }

    func fail(_ step: PackFailureReport.Step, _ cause: PackFailureReport.Cause, _ details: [String: String] = [:],
              userAction: String? = nil, next: [String] = []) -> MacAppInstallResult {
        MacAppInstallResult(outcome: cause == .cancelled ? .cancelled : .failed, app: request.app,
                            report: report(step, cause, details, userAction: userAction, next: next), attemptId: attemptId)
    }

    #if os(macOS)
    /// Called with the install lock held, on every return of `run()` after
    /// the lock was taken: records failures, clears on success.
    func finishLocked(_ r: MacAppInstallResult) -> MacAppInstallResult {
        var r = r
        guard let source, r.blocked != true else { return r }
        switch r.outcome {
        case .installed, .alreadyPresent:
            MacAppOutcome.clear(app, source: source)
            MacAppOutcome.dropKept(app, digest: source.digest)
        case .cancelled: break
        case .failed:
            guard let rep = r.report else { break }
            let (rec, persisted) = MacAppOutcome.recordFailure(app, source: source, report: rep)
            r.recorded = persisted
            if let rec {
                r.report = rec.report
                r.retryAfter = rec.retryAfter
                if rec.kind == .refused, !rec.noticeSent {
                    r.refusalNotice = r.refusalNotice ?? "Briglia could not install \(spec.displayName): \(rec.report.details["reason"] ?? rec.report.cause.rawValue). Nothing was installed. " + (rec.report.userAction ?? "When you want to try again: `briglia toolchain retry \(app.rawValue)`.")
                    MacAppOutcome.markNoticeSent(app, source: source)
                }
            }
        }
        return r
    }
    #endif

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func run() -> MacAppInstallResult {
        #if os(macOS)
        guard let id = MacAppID(rawValue: request.app) else {
            return MacAppInstallResult(outcome: .failed, app: request.app,
                                       report: .make(request.app, step: .download, cause: .store_error, details: ["reason": "unknown app"]))
        }
        app = id
        spec = MacAppSpec.compiled(id)
        source = MacAppSource.compiled(id)
        ref = MacAppInstallRef.ref(id)
        // Unusable sources and unsupported Macs are decided under the lock
        // (runLocked), so their refusal is recorded (§35.2, review r1).
        let size = source.app == id && !source.urls.isEmpty ? source.downloadSize : nil
        guard let appsDir = MacAppInstallPaths.applicationsDir, let stagingRoot = MacAppInstallPaths.stagingRoot else {
            return fail(.install, .store_error, ["reason": "a development seam is set without an install folder; nothing is installed"])
        }
        // The install lock: wait while another installer (any assistant,
        // any Briglia version) has it, relaying its progress.
        while true {
            if cancelled { return fail(.download, .cancelled) }
            switch PackInstallLock.acquire(ref, timeout: 0.5) {
            case .acquired(let l): lock = l
            case .busy:
                if let p = try? PackFS.readJSON(PackProgressRecord.self, MacAppInstallRef.progress(id)) { progress(p.phase, p.bytes, p.total, write: false) }
                continue
            case .failed(let why): return fail(.permission, .no_permission, ["reason": why])
            }
            break
        }
        defer { lock.release() }
        return finishLocked(runLocked(size: size, appsDir: appsDir, stagingRoot: stagingRoot))
        #else
        return MacAppInstallResult(outcome: .failed, app: request.app,
                                   report: .make(request.app, step: .download, cause: .store_error, details: ["reason": "macOS only"]))
        #endif
    }

    #if os(macOS)
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func runLocked(size sizeOrNil: PackDownloadSize?, appsDir: String, stagingRoot: String) -> MacAppInstallResult {
        let id = app
        // A dead attempt first: its workers, disk image, scratch and
        // reservation (M1b), then its staging folder.
        let rec = PackRecovery.recover(lock)
        if var rep = rec.report {
            rep.pack = id.rawValue; rep.name = spec.displayName
            return MacAppInstallResult(outcome: .failed, app: id.rawValue, report: rep)
        }
        MacAppStaging.sweep(app: id, root: stagingRoot, keep: PackRecovery.parkedListing(ref).keepIds)
        // With the dead attempt recovered, a commit marker it left is stale;
        // it would answer a cancel request for a new attempt with
        // already_complete.
        do { try PackFS.unlinkFile(MacAppInstallRef.committed(id)) } catch {
            return fail(.install, .store_error, ["reason": "\(error)"])
        }
        PackRecovery.sweepStaleReservations(except: ref)
        // Re-detect: a verified app anywhere (the user's, or one an earlier
        // or another installer committed) ends the request.
        MacAppDetector.invalidate(id)
        if let sel = MacAppDetector.detect(id).selected {
            return MacAppInstallResult(outcome: .alreadyPresent, app: id.rawValue, path: sel.bundle, version: sel.version)
        }
        // A verified app wins over an unusable source or Mac (review r2);
        // otherwise these refusals are recorded (§35.2).
        guard let size = sizeOrNil else {
            return fail(.download, .store_error, ["reason": "this release carries no usable download for \(spec.displayName)", "unsupported": "1"])
        }
        if let archs = source.architectures, !archs.contains(MacAppInstallPaths.architecture) {
            return fail(.download, .store_error, ["reason": "\(spec.displayName) is pinned for \(archs.joined(separator: ", ")) Macs only",
                                                  "architecture": MacAppInstallPaths.architecture, "unsupported": "1"],
                        userAction: "Install \(spec.displayName) yourself from its official website; Briglia will use it.")
        }
        // Plan §35.2: a legacy `refused` file becomes its own digest's
        // record; then this digest's record decides.
        MacAppOutcome.migrateLegacyRefusal(id)
        var strict = false
        if request.retryRefusal {
            // `briglia toolchain retry <app>`: one verified attempt. After a
            // fingerprint refusal the first mismatch refuses again; Chrome
            // always fetches fresh bytes.
            let prior = MacAppOutcome.blocking(id, source: source)
            strict = prior?.report.cause == .hash_mismatch_repeated
            MacAppOutcome.clear(id, source: source)
            if id == .chrome { MacAppOutcome.dropKept(id, digest: source.digest) }
        } else if let b = MacAppOutcome.blocking(id, source: source) {
            var r = MacAppInstallResult(outcome: .failed, app: id.rawValue, report: b.report)
            r.blocked = true
            r.retryAfter = b.retryAfter
            return r
        }
        if let pinned = source.version, let floor = MacAppFloors.floor(id), MacAppVersion.compare(pinned, floor) == .orderedAscending {
            return fail(.download, .briglia_update_required, ["pinned_version": pinned, "safe_minimum": floor],
                        userAction: "This Briglia's \(spec.displayName) \(pinned) is no longer safe (minimum \(floor)); update Briglia.",
                        next: ["/upgrade"])
        }
        let target = (appsDir as NSString).appendingPathComponent(spec.bundleName)
        if RuntimeFS.kind(target) != .absent {
            // Detection found no verified app, so whatever is there is not
            // one Briglia may use: it is never deleted, repaired or replaced.
            return fail(.install, .user_app_conflict, ["path": target],
                        userAction: "\(target) exists but is not a verified \(spec.displayName). Check it (move or delete it yourself if it is not wanted); Briglia never changes it.")
        }
        if let why = MacAppStaging.sameVolumeProblem(stagingRoot: stagingRoot, applicationsDir: appsDir) {
            return fail(.install, .store_error, ["reason": why])
        }
        // The install volume (staging and ~/Applications) may differ from the
        // store's, whose reservation covers the download: the app itself
        // must fit there too.
        if let free = MacAppStaging.freeBytes(stagingRoot), free < source.installedBound + PackStore.diskMargin {
            let needed = source.installedBound + PackStore.diskMargin
            let mb = (needed - free + 999_999) / 1_000_000
            return fail(.disk, .disk_full, ["free_bytes": "\(free)", "needed_bytes": "\(needed)", "volume_of": stagingRoot],
                        userAction: "Free at least \(mb) MB on the disk that holds your home folder; Briglia tries again the next time a task needs \(spec.displayName).")
        }
        let aid = RuntimeFS.randomHex(8)
        attemptId = aid
        // §35.2 item 1: a kept, re-verified image replaces the download, so
        // only the installed app is reserved.
        reuse = verifiedKeptImage()
        switch PackStore.reserve(lock, attemptId: aid, peakBytes: (reuse == nil ? source.downloadBytes : 0) + source.installedBound) {
        case .admitted: break
        case .diskFull(var rep), .blocked(var rep):
            rep.pack = id.rawValue; rep.name = spec.displayName
            return MacAppInstallResult(outcome: .failed, app: id.rawValue, report: rep, attemptId: aid)
        case .failed(let why): return fail(.disk, .store_error, ["reason": why])
        }
        do {
            try PackFS.writeJSON(PackAttemptRecord(attemptId: aid, bootId: RuntimeProcessIdentity.bootId(), coordinator: .current,
                                                   supervisor: .current, generation: 0, startedAt: Date()),
                                 PackStorePaths.pinFile(ref, "attempt.json"))
        } catch {
            try? PackStore.releaseReservation(lock, attemptId: aid)
            return fail(.download, .store_error, ["reason": "\(error)"])
        }
        PackSeams.crash("macapp-after-record")
        let scratch = PackRecovery.scratchDir(ref, attemptId: aid)
        let staging = MacAppStaging.dir(app: id, root: stagingRoot, attemptId: aid)
        watchCancelRequests()
        let runner = PackWorkerRunner(lock: lock, selfPath: selfPath, shouldCancel: { PackSupervisor.flags.cancel })
        self.runner = runner
        // The chat line comes first (§26.3, §28.1): exactly once, by the
        // installer that actually downloads.
        PackSupervisor.emit("ANNOUNCE", Data(#"{"app":"\#(id.rawValue)"}"#.utf8))
        do {
            try PackFS.ensureDir(scratch)
            try MacAppStaging.ensureRoot(stagingRoot)
            try MacAppStaging.makeDir(staging)
            let staged = try build(size: size, strict: strict, scratch: scratch, staging: staging, runner: runner)
            return try commit(staged: staged, target: target, appsDir: appsDir, scratch: scratch, staging: staging)
        } catch let f as PackRecipeFailure {
            return abandon(scratch: scratch, staging: staging, failure: f)
        } catch let r as MacAppRefusalRaised {
            return abandon(scratch: scratch, staging: staging, failure: r.failure, refusal: r)
        } catch {
            return abandon(scratch: scratch, staging: staging,
                           failure: PackRecipeFailure(step: .install, cause: .store_error, details: ["reason": "\(error)"]))
        }
    }

    /// The kept image of this digest, re-verified exactly as a download
    /// is (§35.2 item 1); nil = download. A failed re-check deletes it.
    var reuse: (url: URL, identifier: String?)?
    func verifiedKeptImage() -> (url: URL, identifier: String?)? {
        guard let k = MacAppOutcome.keptCandidate(app, source: source) else { return nil }
        if let sha = source.sha256 {
            guard RuntimeFS.sha256(file: k.url) == sha.lowercased(), source.size == nil || source.size == k.record.size else {
                MacAppOutcome.dropKept(app, digest: source.digest)
                return nil
            }
            return (k.url, nil)
        }
        guard let requirement = source.imageRequirement else { return nil }
        let check = MacCodeCheck.validate(k.url.path, requirement: requirement, depth: .strict)
        guard check.ok else {
            MacAppOutcome.dropKept(app, digest: source.digest)
            return nil
        }
        return (k.url, check.identifier)
    }
    #endif

    #if os(macOS)
    // MARK: download, image, copy, verification

    func build(size: PackDownloadSize, strict: Bool, scratch: URL, staging: URL, runner: PackWorkerRunner) throws -> URL {
        // The chat line comes first: nothing is fetched until the coordinator
        // confirms it was sent (or gave up on it); cancellable.
        while !MacAppSupervisor.announced {
            try check()
            usleep(50_000)
        }
        let dmg = scratch.appendingPathComponent("download.dmg")
        if let reuse {
            // The attempt attaches its own name (§35.2 item 1). Only the
            // installed size was reserved, so a failed link never falls
            // back to a download in this attempt (review r1).
            guard link(reuse.url.path, dmg.path) == 0 else {
                let why = String(cString: strerror(errno))
                MacAppOutcome.dropKept(app, digest: source.digest)
                throw PackRecipeFailure(step: .download, cause: .store_error, details: ["reason": "the kept download could not be used (\(why))"])
            }
            imageIdentifier = reuse.identifier
            progress("download", 1, 1)
        } else {
            try download(size: size, strict: strict, to: dmg)
            if let sha = source.sha256 {
                MacAppOutcome.keep(app, source: source, file: dmg, sha256: sha.lowercased(), imageIdentifier: nil)
            } else if let sha = RuntimeFS.sha256(file: dmg) {
                MacAppOutcome.keep(app, source: source, file: dmg, sha256: sha, imageIdentifier: imageIdentifier)
            }
        }
        PackSeams.crash("macapp-after-download")
        try check()
        progress("copy", 0, 0)
        let staged = try MacAppDiskImage.copyApp(dmg, bundleName: spec.bundleName, scratch: scratch, staging: staging,
                                                  bound: source.installedBound, runner: runner)
        PackSeams.crash("macapp-after-copy")
        try check()
        progress("verify", 0, 0)
        try verify(staged)
        return staged
    }

    func check() throws {
        if cancelled || cancelRequested() { throw PackRecipeFailure(step: .download, cause: .cancelled, details: [:]) }
    }

    /// 0.2.76 (follow-up 13): a cancel request written since the watcher's
    /// last look (it polls once a second) counts at once; the flag then
    /// stops every other wait too.
    func cancelRequested() -> Bool {
        guard let aid = attemptId, let ref, !PackCancel.requests(ref, attemptId: aid).isEmpty else { return false }
        PackSupervisor.flags.requested = true
        return true
    }

    /// Chrome: the moving URL within its size range, then the image's own
    /// signature; one clean re-download after a signature mismatch, a second
    /// is a refusal. LibreOffice: M1b's pinned fetch (exact size, SHA-256,
    /// current path then archive, mismatch counting per pin).
    func download(size: PackDownloadSize, strict: Bool, to dmg: URL) throws {
        progress("download", 0, size.upper)
        if let sha = source.sha256, case .exact(let n) = size {
            let artifact = PackArtifact(name: dmg.lastPathComponent, urls: source.urls, sha256: sha, size: n, kind: "dmg", extract: [])
            switch PackFetch.run(artifact, hints: [], to: dmg, strict: strict, shouldCancel: { PackSupervisor.flags.cancel },
                                 progress: { [weak self] p in self?.progress("download", p.bytes, p.total) }) {
            case .verified: return
            case .refused(let actual, let urls):
                throw MacAppRefusalRaised(details: ["sha256_expected": sha, "sha256_actual": actual.joined(separator: ","), "url": urls.joined(separator: " ")],
                                          what: "did not match its fingerprint")
            case .failed(let f):
                // A cancel that came during the fetch is a cancel, not this
                // failure; one the download itself saw keeps its own report.
                if f.cause != .cancelled { try check() }
                throw downloadFailure(f)
            }
        }
        guard let requirement = source.imageRequirement else {
            throw PackRecipeFailure(step: .download, cause: .store_error, details: ["reason": "a moving download needs an image signature requirement"])
        }
        var mismatches: [String] = []
        while true {
            try fetchMoving(size: size, to: dmg)
            let check = MacCodeCheck.validate(dmg.path, requirement: requirement, depth: .strict)
            if check.ok {
                imageIdentifier = check.identifier
                return
            }
            try? FileManager.default.removeItem(at: dmg)
            mismatches.append("\(check.status): \(check.message)")
            if strict || mismatches.count >= 2 {
                throw MacAppRefusalRaised(details: ["image_signature": mismatches.joined(separator: " | "), "url": source.urls.joined(separator: " ")],
                                          what: "was not signed by its publisher")
            }
        }
    }

    /// Every address in order, up to 3 attempts each for transient failures.
    func fetchMoving(size: PackDownloadSize, to dmg: URL) throws {
        var last: PackDownloadFailure?
        for url in source.urls where PackDownloader.allowed(url) {
            let watch = PackStallWatch()   // F1: one no-data budget per address
            for attempt in 1...3 {
                try check()
                let d = PackDownloader(size: size, destination: dmg, shouldCancel: { PackSupervisor.flags.cancel },
                                       onProgress: { [weak self] p in self?.progress("download", p.bytes, p.total) })
                if let hosts = source.hosts.map({ Set($0.map { $0.lowercased() }) }) { d.hostAllowed = { hosts.contains($0) } }
                d.stall = watch
                switch d.fetch(url) {
                case .success: return
                case .failure(let f):
                    if f.cause == .cancelled { throw downloadFailure(f) }
                    last = f
                    guard f.transient, attempt < 3, !watch.abandons(f) else { break }
                    Thread.sleep(forTimeInterval: PackFetch.backoff[min(attempt - 1, PackFetch.backoff.count - 1)])
                    try check()   // a cancel during the backoff stays a cancel, whatever the budget
                    if watch.expired { break }   // F1: no new request once this address's no-data budget is spent
                    continue
                }
                break
            }
        }
        try? FileManager.default.removeItem(at: dmg)
        try check()   // a cancel that came during the last attempt or its backoff is a cancel, not that failure
        throw downloadFailure(last ?? .init(cause: .upstream_gone, transient: false, details: ["network_error": "no usable address"]))
    }

    func downloadFailure(_ f: PackDownloadFailure) -> PackRecipeFailure {
        PackRecipeFailure(step: f.cause == .hash_mismatch ? .hash : .download, cause: f.cause, details: f.reportDetails,
                          userAction: f.userAction)
    }

    var receiptCdhash = ""
    var stagedVersion = ""

    /// All checks on the staged copy, before anything is moved (§26.3).
    func verify(_ staged: URL) throws {
        let strictCheck = MacCodeCheck.validate(staged.path, requirement: spec.requirement, depth: .strict)
        guard strictCheck.ok else {
            throw PackRecipeFailure(step: .verify, cause: .signature_invalid,
                                    details: ["status": "\(strictCheck.status)", "reason": strictCheck.message, "requirement": spec.requirement])
        }
        guard strictCheck.bundleId == spec.bundleId, let version = strictCheck.version, MacAppVersion.parse(version) != nil,
              let cdhash = strictCheck.cdhash, let exe = strictCheck.mainExecutable.flatMap(MacAppDetector.realPath),
              let bundle = MacAppDetector.realPath(staged.path), exe.hasPrefix(bundle + "/Contents/MacOS/") else {
            throw PackRecipeFailure(step: .verify, cause: .signature_invalid,
                                    details: ["reason": "the signed app is not a \(spec.bundleId) bundle with a version and a main executable"])
        }
        // Plan §35.1: the `notarized` requirement on the same code is the
        // only proof. When the local ticket cache cannot answer it (a
        // LibreOffice never assessed on this Mac), one Gatekeeper assessment
        // fetches the ticket, then the requirement is checked once more.
        func notarizationCheck() -> MacCodeCheck.Outcome {
            if source.notarizationCombined {
                return MacCodeCheck.validate(staged.path, requirement: "\(spec.requirement) and \(source.notarization)", depth: .strict)
            }
            return MacCodeCheck.validate(staged.path, requirement: source.notarization, depth: .strict)
        }
        var notarized = notarizationCheck()
        var assessment: MacGatekeeper.Assessment?
        if !(notarized.ok && notarized.cdhash == cdhash) {
            progress("notarization", 0, 0)
            let a = MacGatekeeper.assess(staged.path, cancelled: { PackSupervisor.flags.cancel })
            if a.end == .cancelled { throw PackRecipeFailure(step: .verify, cause: .cancelled, details: [:]) }
            assessment = a
            notarized = notarizationCheck()
        }
        guard notarized.ok, notarized.cdhash == cdhash else {
            var d = ["status": "\(notarized.status)", "reason": notarized.ok ? "the app changed between checks" : notarized.message]
            for (k, v) in assessment?.details ?? [:] { d[k] = v }
            // Only a network-class assessment error asks the user to act; a
            // plain "Developer ID" answer (as offline, fresh-Mac probe) names
            // connectivity as one possible cause, in the hint (review r1).
            let networkError = assessment?.errorDomain == (NSURLErrorDomain as String)
            if assessment?.source == "Developer ID" {
                d["hint"] = "Gatekeeper accepted the signature but could not confirm notarization; one possible cause is that this Mac could not reach Apple. Briglia tries again later."
            }
            throw PackRecipeFailure(step: .verify, cause: .notarization_unconfirmed, details: d,
                                    userAction: networkError ? "Apple's notarization service could not be reached; check the internet connection. Briglia tries again later." : nil)
        }
        if let floor = MacAppFloors.floor(app), MacAppVersion.compare(version, floor) == .orderedAscending {
            throw PackRecipeFailure(step: .verify, cause: .below_floor, details: ["version": version, "safe_minimum": floor])
        }
        if let left = try PackQuarantine.remaining(staged) {
            throw PackRecipeFailure(step: .permission, cause: .no_permission, details: ["reason": "the copy carries a quarantine attribute", "path": left])
        }
        receiptCdhash = cdhash
        stagedVersion = version
    }

    // MARK: commit (serialised with cancel requests, §6.4)

    func commit(staged: URL, target: String, appsDir: String, scratch: URL, staging: URL) throws -> MacAppInstallResult {
        if let left = runner?.unconfirmed, !left.isEmpty {
            return abandon(scratch: scratch, staging: staging,
                           failure: PackRecipeFailure(step: .install, cause: .survivors_unconfirmed,
                                                      details: ["pids": left.map { "\($0.pid)" }.joined(separator: ",")]))
        }
        PackSeams.pause("macapp-before-commit")
        let cl = try PackCancel.takeCancelLock(ref)
        if !PackCancel.requests(ref, attemptId: attemptId!).isEmpty || cancelled {
            cl.release()
            return abandon(scratch: scratch, staging: staging, failure: PackRecipeFailure(step: .install, cause: .cancelled, details: [:]))
        }
        // The commit marker is published BEFORE the rename, in the same
        // critical section: once the app is in place, a cancel request always
        // reads `already_complete`. If the marker cannot be written nothing is
        // moved; if the rename fails the marker is withdrawn (or, failing
        // that, the attempt keeps it and its record for recovery).
        let marker = MacAppInstallRef.committed(app)
        do {
            try MacAppStaging.ensureApplicationsDir(appsDir)
            do { try PackFS.write(Data("{}".utf8), to: marker) } catch {
                throw PackRecipeFailure(step: .install, cause: .store_error,
                                        details: ["reason": "the commit marker cannot be written: \(error)"])
            }
            PackSeams.crash("macapp-before-rename")
            do { try MacAppStaging.exclusiveRename(staged.path, to: target) } catch {
                try PackFS.unlinkFile(marker)
                throw error
            }
        } catch {
            cl.release()
            throw error
        }
        // The commit point. The attempt record stays until its scratch,
        // staging folder and reservation are gone (after a crash the next
        // installer's recovery finishes them).
        PackSeams.crash("macapp-after-rename")
        cl.release()
        PackSeams.crash("macapp-after-commit")
        PackSeams.pause("macapp-after-commit")
        // From here the app is the user's: never removed by Briglia.
        try? PackFS.writeJSON(MacAppReceipt(app: app.rawValue, path: target, version: stagedVersion, cdhash: receiptCdhash,
                                            source: source.urls.first ?? "", imageIdentifier: imageIdentifier, installedAt: Date()),
                              MacAppInstallRef.receipt(app))
        var cleaned = true
        do { try MacAppStaging.remove(staging, root: staging.deletingLastPathComponent()) } catch { cleaned = false }
        PackSeams.crash("macapp-mid-cleanup")
        do { try PackRecovery.removeScratch(scratch) } catch { cleaned = false }
        do { try PackStore.releaseReservation(lock, attemptId: attemptId!) } catch { cleaned = false }
        try? PackFS.unlinkFile(MacAppInstallRef.progress(app))
        if cleaned, let cl = try? PackCancel.takeCancelLock(ref) {
            // Only now does the attempt end; anything left keeps its record.
            if (try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "attempt.json"))) != nil {
                try? PackFS.unlinkFile(MacAppInstallRef.committed(app))
            }
            cl.release()
        }
        MacAppDetector.invalidate(app)
        let d = MacAppDetector.detect(app)
        guard let sel = d.selected, MacAppDetector.realPath(sel.bundle) == MacAppDetector.realPath(target) else {
            var r = fail(.install, .store_error, ["reason": "the installed app is not what detection now selects", "path": target,
                                                  "selected": d.selected?.bundle ?? "none"])
            r.path = target; r.version = stagedVersion
            return r
        }
        return MacAppInstallResult(outcome: .installed, app: app.rawValue, path: sel.bundle, version: sel.version,
                                   imageIdentifier: imageIdentifier, attemptId: attemptId)
    }
    #endif

    // MARK: failure and cancellation

    func abandon(scratch: URL, staging: URL, failure: PackRecipeFailure, refusal: MacAppRefusalRaised? = nil) -> MacAppInstallResult {
        var result = fail(failure.step, failure.cause, failure.details, userAction: failure.userAction)
        let left = runner?.unconfirmed ?? []
        if failure.cause == .survivors_unconfirmed || !left.isEmpty {
            let pids = left.map(\.pid) + (failure.details["pids"] ?? "").split(separator: ",").compactMap { Int32($0) }
            if failure.cause != .survivors_unconfirmed {
                result = fail(.install, .survivors_unconfirmed, ["pids": pids.map(String.init).joined(separator: ","), "ended_by": failure.cause.rawValue],
                              userAction: PackRecoveryOutcome(kind: .survivors(left)).report?.userAction)
            }
            finalAcks(.survivorsUnconfirmed, pids: pids, clear: false)
            return result
        }
        if let unresolved = PackRecovery.resolveDiskImage(scratch, lock: lock, record: PackStorePaths.pinFile(ref, "attempt.json")) {
            finalAcks(.stoppedRetained, clear: false)
            return fail(.unpack, .attach_unresolved, ["reason": unresolved],
                        userAction: "An interrupted disk-image install may still be completing. Restarting the Mac resolves it.")
        }
        PackSeams.crash("macapp-abandon-start")
        do {
            try PackFS.unlinkFile(MacAppInstallRef.committed(app))
            try MacAppStaging.remove(staging, root: staging.deletingLastPathComponent())
            try PackRecovery.removeScratch(scratch)
            try PackStore.releaseReservation(lock, attemptId: attemptId!)
            try? PackFS.unlinkFile(MacAppInstallRef.progress(app))
            if let refusal {
                // The refusal itself is the outcome record (§35.2), written
                // by `finishLocked`; only its notice text is set here.
                result.refusalNotice = "Briglia refused a download of \(spec.displayName): it \(refusal.what) twice. This can mean tampering or a network problem. Nothing was installed."
            }
        } catch {
            finalAcks(.stoppedRetained, clear: false)
            return fail(.install, .store_error, ["reason": "cleanup after \(failure.cause.rawValue) failed: \(error)"])
        }
        finalAcks(.stopped, clear: true)
        return result
    }

    func finalAcks(_ state: PackCancelAck.State, pids: [Int32] = [], clear: Bool) {
        guard let aid = attemptId, let cl = try? PackCancel.takeCancelLock(ref) else { return }
        defer { cl.release() }
        seenLock.lock(); finalState = (state, pids); seenLock.unlock()
        if !clear { PackCancel.writeFinal(ref, attemptId: aid, PackCancelAck(state: state, pids: pids, at: Date())) }
        for r in PackCancel.requests(ref, attemptId: aid) {
            PackCancel.ack(ref, requestId: r.requestId, state, pids: pids, holdingCancelLock: true)
        }
        if clear { try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, "attempt.json")) }
    }

    func watchCancelRequests() {
        guard let aid = attemptId, let ref else { return }
        if PackSeams.env("BRIGLIA_PACK_TEST_NO_CANCEL_WATCHER") != nil { return }
        Thread.detachNewThread { [self] in
            while self.lock.isHeld {
                for r in PackCancel.requests(ref, attemptId: aid) {
                    self.seenLock.lock()
                    let fresh = self.seenRequests.insert(r.requestId).inserted
                    let final = self.finalState
                    self.seenLock.unlock()
                    if let final { PackCancel.ack(ref, requestId: r.requestId, final.0, pids: final.1) }
                    else if fresh { PackCancel.ack(ref, requestId: r.requestId, .accepted) }
                    PackSupervisor.flags.requested = true
                }
                sleep(1)
            }
        }
    }

    func progress(_ phase: String, _ bytes: Int64, _ total: Int64, write: Bool = true) {
        guard Date().timeIntervalSince(lastProgress) >= 1 || (bytes == total && bytes > 0) || phase != "download" else { return }
        lastProgress = Date()
        let p = PackProgressRecord(phase: phase, bytes: bytes, total: total, attemptId: attemptId, updatedAt: Date())
        if write, ref != nil { try? PackFS.writeJSON(p, MacAppInstallRef.progress(app)) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(p) { PackSupervisor.emit("PROGRESS", d) }
    }
}

struct MacAppRefusalRaised: Error {
    var details: [String: String]
    /// "did not match its fingerprint" / "was not signed by its publisher".
    var what: String
    var failure: PackRecipeFailure {
        PackRecipeFailure(step: .refused, cause: .hash_mismatch_repeated, details: details,
                          userAction: "Briglia refused this download: it \(what) twice. This can mean tampering or a network problem. Check the network, then try again with `--retry`.")
    }
}
