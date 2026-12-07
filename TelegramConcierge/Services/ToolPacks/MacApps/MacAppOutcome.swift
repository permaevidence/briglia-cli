import Foundation
#if os(macOS)
import Darwin

// MARK: - What an app install attempt left behind (plan §35.2, §35.3)
//
// The fresh-Mac gate found every Office request starting a new ~300 MB
// download after a failure (F2) and the converter answering "installing"
// while the real cause never reached it (F3). Two records fix that, both
// per SOURCE DIGEST (assistants on two Briglia releases never reset each
// other) and written only under the app's install lock:
//
// - `<pin>.last-<digest16>.json`: the last failed attempt's full report and
//   whether it REFUSES (no automatic retry for this digest until `retry`, a
//   new pin or a verified app) or COOLS DOWN (2 min, 10 min, 30 min, then
//   2 h per consecutive failure; one attempt after the deadline).
// - `<pin>.kept-<digest16>.dmg` (+ `.json`): the last verified disk image,
//   reused (after re-verification) instead of downloading again.

struct MacAppOutcomeRecord: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case refused, cooldown }
    var sourceDigest: String
    var report: PackFailureReport
    var at: Date
    var kind: Kind
    var failures: Int
    var retryAfter: Date?
    var noticeSent: Bool
}

struct MacAppKeptImage: Codable, Equatable, Sendable {
    var sourceDigest: String
    var size: Int64
    var sha256: String
    var imageIdentifier: String?
    var keptAt: Date
}

enum MacAppOutcome {
    /// Cool-down steps (plan §35.2); dev builds may shorten them.
    static var schedule: [TimeInterval] {
        if let ms = PackSeams.env("BRIGLIA_PACK_TEST_MACAPP_COOLDOWN_MS"), let v = Double(ms) { return [v / 1000, v / 1000 * 2] }
        return [120, 600, 1800, 7200]
    }
    /// Recovery reports (`survivors_unconfirmed`, `attach_unresolved`) and
    /// an unreadable record: a fixed short wait, then recovery runs again.
    static var shortWait: TimeInterval { schedule[0] }

    static func digest16(_ digest: String) -> String { String(digest.prefix(16)) }
    static func recordURL(_ app: MacAppID, digest: String) -> URL {
        PackStorePaths.pinFile(MacAppInstallRef.ref(app), "last-\(digest16(digest)).json")
    }
    static func keptURL(_ app: MacAppID, digest: String) -> URL {
        PackStorePaths.pinFile(MacAppInstallRef.ref(app), "kept-\(digest16(digest)).dmg")
    }
    static func keptRecordURL(_ app: MacAppID, digest: String) -> URL {
        PackStorePaths.pinFile(MacAppInstallRef.ref(app), "kept-\(digest16(digest)).json")
    }

    // MARK: classification (the §35.2 table)

    struct Class: Equatable {
        var kind: MacAppOutcomeRecord.Kind
        /// The kept image cannot help (it is the image that failed).
        var dropKept: Bool
        /// A fixed wait instead of the schedule.
        var fixedWait: TimeInterval?
    }

    static func classify(_ r: PackFailureReport, app: MacAppID) -> Class? {
        switch r.cause {
        case .cancelled, .cancel_pending: return nil
        case .hash_mismatch_repeated: return Class(kind: .refused, dropKept: true)
        case .briglia_update_required: return Class(kind: .refused, dropKept: true)
        case .below_floor:
            // LibreOffice is pinned: only a Briglia update helps. Chrome:
            // Google can publish new bytes at the same URL.
            return app == .libreoffice ? Class(kind: .refused, dropKept: true) : Class(kind: .cooldown, dropKept: true)
        case .archive_unsafe:
            if app == .chrome { return Class(kind: .cooldown, dropKept: true) }
            // Only an established property of the SHA-pinned image refuses.
            if let p = r.details["image_property"], p == "no_bundle" || p == "oversize" { return Class(kind: .refused, dropKept: true) }
            return Class(kind: .cooldown, dropKept: false)
        case .signature_invalid:
            return app == .chrome ? Class(kind: .cooldown, dropKept: true) : Class(kind: .cooldown, dropKept: false)
        case .survivors_unconfirmed, .attach_unresolved:
            return Class(kind: .cooldown, dropKept: false, fixedWait: shortWait)
        case .store_error where r.details["unsupported"] == "1":
            return Class(kind: .refused, dropKept: true)
        default:
            return Class(kind: .cooldown, dropKept: false)
        }
    }

    /// A LibreOffice floor failure after the copy reads as the update it
    /// needs (plan §35.2): the pinned version can never pass.
    static func normalise(_ r: PackFailureReport, app: MacAppID) -> PackFailureReport {
        guard app == .libreoffice, r.cause == .below_floor else { return r }
        var n = r
        n.cause = .briglia_update_required
        n.userMustAct = true
        n.userAction = "This Briglia's LibreOffice is no longer safe (\(r.details["version"] ?? "?") is below \(r.details["safe_minimum"] ?? "the safe minimum")); update Briglia."
        n.nextActions = ["/upgrade"]
        return n
    }

    // MARK: records (callers hold the install lock)

    /// Writes the record for a failed attempt; returns it, or nil when the
    /// report needs none (cancelled) or the write failed (`persisted` false
    /// then; the owner keeps the result in memory, §35.2 item 3).
    static func recordFailure(_ app: MacAppID, source: MacAppSource, report: PackFailureReport, now: Date = Date())
        -> (record: MacAppOutcomeRecord?, persisted: Bool) {
        var report = normalise(report, app: app)
        guard let c = classify(report, app: app) else { return (nil, true) }
        if c.dropKept { dropKept(app, digest: source.digest) }
        let url = recordURL(app, digest: source.digest)
        let previous = (try? PackFS.readJSON(MacAppOutcomeRecord.self, url)) ?? nil
        let failures = (previous?.kind == .cooldown ? previous!.failures : 0) + 1
        let wait = c.fixedWait ?? schedule[min(failures - 1, schedule.count - 1)]
        if c.kind == .refused {
            // The actionable command, never a diagnostic (review r1).
            report.nextActions = report.cause == .briglia_update_required ? ["/upgrade"] : ["briglia toolchain retry \(app.rawValue)"]
        }
        let rec = MacAppOutcomeRecord(sourceDigest: source.digest, report: report, at: now, kind: c.kind,
                                      failures: c.kind == .refused ? 1 : failures,
                                      retryAfter: c.kind == .cooldown ? now.addingTimeInterval(wait) : nil,
                                      noticeSent: previous?.kind == .refused && previous?.report.cause == report.cause ? previous!.noticeSent : false)
        do { try PackFS.writeJSON(rec, url); return (rec, true) } catch { return (rec, false) }
    }

    static func markNoticeSent(_ app: MacAppID, source: MacAppSource) {
        let url = recordURL(app, digest: source.digest)
        guard var r = (try? PackFS.readJSON(MacAppOutcomeRecord.self, url)) ?? nil else { return }
        r.noticeSent = true
        try? PackFS.writeJSON(r, url)
    }

    /// A verified app found outside an install (the user installed it):
    /// clears this digest's record when the install lock is free.
    @discardableResult
    static func clearIfFree(_ app: MacAppID) -> [String] {
        guard case .acquired(let lock) = PackInstallLock.acquire(MacAppInstallRef.ref(app), timeout: 0) else { return [] }
        defer { lock.release() }
        return clear(app, source: MacAppSource.compiled(app))
    }

    /// A success, an explicit retry or a verified app: this digest starts
    /// clean, including a legacy `refused` file for the same digest (review
    /// r3); a legacy refusal of another digest is kept.
    /// Returns what could not be removed (review r4: never silent).
    @discardableResult
    static func clear(_ app: MacAppID, source: MacAppSource) -> [String] {
        var failures: [String] = []
        let rec = recordURL(app, digest: source.digest)
        if RuntimeFS.kind(rec.path) != .absent {
            do { try PackFS.unlinkFile(rec) } catch { failures.append("\(rec.lastPathComponent): \(error)") }
        }
        let legacy = PackStorePaths.pinFile(MacAppInstallRef.ref(app), "refused")
        if RuntimeFS.kind(legacy.path) != .absent,
           let r = (try? PackFS.readJSON(PackRefusal.self, legacy)) ?? nil, r.pinDigest == source.digest {
            do { try PackFS.unlinkFile(legacy) } catch { failures.append("refused: \(error)") }
        }
        return failures
    }

    /// Any record (refusal, cooldown, expired or not) or a legacy refusal of
    /// this digest exists: a verified app should reconcile it.
    static func hasRecord(_ app: MacAppID, source: MacAppSource) -> Bool {
        if RuntimeFS.kind(recordURL(app, digest: source.digest).path) != .absent { return true }
        let legacy = PackStorePaths.pinFile(MacAppInstallRef.ref(app), "refused")
        guard RuntimeFS.kind(legacy.path) != .absent else { return false }
        return ((try? PackFS.readJSON(PackRefusal.self, legacy)) ?? nil)?.pinDigest == source.digest
    }

    struct Blocking: Equatable {
        var report: PackFailureReport
        var kind: MacAppOutcomeRecord.Kind
        var retryAfter: Date?
    }

    /// The legacy `refused` file (one per app, any digest) is converted
    /// into its own digest's record before it is removed (§35.2), so a
    /// process on that digest still finds it. Callers hold the install lock.
    static func migrateLegacyRefusal(_ app: MacAppID) {
        let url = PackStorePaths.pinFile(MacAppInstallRef.ref(app), "refused")
        guard RuntimeFS.kind(url.path) != .absent, let r = (try? PackFS.readJSON(PackRefusal.self, url)) ?? nil else { return }
        let target = recordURL(app, digest: r.pinDigest)
        // The refusal is authoritative: it replaces whatever record its digest
        // has unless that record already is the same refusal (review r1).
        let existing = (try? PackFS.readJSON(MacAppOutcomeRecord.self, target)) ?? nil
        if !(existing?.kind == .refused && existing?.report.cause == .hash_mismatch_repeated) {
            let rep = PackFailureReport.make(app.rawValue, ref: MacAppInstallRef.ref(app), step: .refused, cause: .hash_mismatch_repeated,
                                             details: ["sha256_actual": r.actualSha256.joined(separator: ","), "url": r.urls.joined(separator: " ")],
                                             userAction: "Briglia refused this download twice. Check the network, then run `briglia toolchain retry \(app.rawValue)`.",
                                             next: ["briglia toolchain retry \(app.rawValue)"])
            let rec = MacAppOutcomeRecord(sourceDigest: r.pinDigest, report: rep, at: r.at, kind: .refused, failures: 1, retryAfter: nil, noticeSent: true)
            guard (try? PackFS.writeJSON(rec, target)) != nil else { return }
        }
        try? PackFS.unlinkFile(url)
    }

    /// What blocks a new attempt of `source` now: a refusal, or a cooldown
    /// whose deadline is in the future. Read-only (also for `/status`).
    static func blocking(_ app: MacAppID, source: MacAppSource, now: Date = Date()) -> Blocking? {
        let legacy = PackStorePaths.pinFile(MacAppInstallRef.ref(app), "refused")
        if RuntimeFS.kind(legacy.path) != .absent {
            if let r = (try? PackFS.readJSON(PackRefusal.self, legacy)) ?? nil {
                if r.pinDigest == source.digest {
                    return Blocking(report: .make(app.rawValue, ref: MacAppInstallRef.ref(app), step: .refused, cause: .hash_mismatch_repeated,
                                                  details: ["url": r.urls.joined(separator: " ")],
                                                  userAction: "Briglia refused this download twice. Check the network, then run `briglia toolchain retry \(app.rawValue)`.",
                                                  next: ["briglia toolchain retry \(app.rawValue)"]),
                                    kind: .refused, retryAfter: nil)
                }
            } else {
                return unreadable(app, legacy, now: now)
            }
        }
        let url = recordURL(app, digest: source.digest)
        guard RuntimeFS.kind(url.path) != .absent else { return nil }
        guard let rec = (try? PackFS.readJSON(MacAppOutcomeRecord.self, url)) ?? nil, rec.sourceDigest == source.digest else {
            return unreadable(app, url, now: now)
        }
        switch rec.kind {
        case .refused: return Blocking(report: rec.report, kind: .refused, retryAfter: nil)
        case .cooldown:
            guard let until = rec.retryAfter, until > now else { return nil }
            return Blocking(report: rec.report, kind: .cooldown, retryAfter: until)
        }
    }

    /// An unreadable record never passes silently: a short cooldown counted
    /// from its last change, then one attempt (which rewrites it).
    static func unreadable(_ app: MacAppID, _ url: URL, now: Date) -> Blocking? {
        var st = stat()
        let changed = lstat(url.path, &st) == 0 ? Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)) : now
        let until = changed.addingTimeInterval(shortWait)
        guard until > now else { return nil }
        return Blocking(report: .make(app.rawValue, ref: MacAppInstallRef.ref(app), step: .install, cause: .store_error,
                                      details: ["reason": "the record of the last install attempt cannot be read", "path": url.path]),
                        kind: .cooldown, retryAfter: until)
    }

    // MARK: kept images

    static func dropKept(_ app: MacAppID, digest: String) {
        try? PackFS.unlinkFile(keptURL(app, digest: digest))
        try? PackFS.unlinkFile(keptRecordURL(app, digest: digest))
    }

    static func fileSize(_ url: URL) -> Int64? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(st.st_size)
    }

    static func maxAge(_ app: MacAppID) -> TimeInterval { app == .chrome ? 24 * 3600 : 7 * 24 * 3600 }

    /// A kept image whose record matches `source` and is young enough, or
    /// nil (stale ones are deleted). The caller re-verifies the bytes.
    static func keptCandidate(_ app: MacAppID, source: MacAppSource, now: Date = Date()) -> (url: URL, record: MacAppKeptImage)? {
        let url = keptURL(app, digest: source.digest), rec = keptRecordURL(app, digest: source.digest)
        guard RuntimeFS.kind(url.path) == .regular, let k = (try? PackFS.readJSON(MacAppKeptImage.self, rec)) ?? nil,
              k.sourceDigest == source.digest, now.timeIntervalSince(k.keptAt) < maxAge(app), now >= k.keptAt,
              let size = fileSize(url), size == k.size else {
            dropKept(app, digest: source.digest)
            return nil
        }
        return (url, k)
    }

    /// Keeps a verified download: a second hard link in the app's slot (the
    /// attempt keeps attaching its own scratch name, §35.2 item 1). At most
    /// two digests are kept; the oldest beyond that is deleted.
    static func keep(_ app: MacAppID, source: MacAppSource, file: URL, sha256: String, imageIdentifier: String?, now: Date = Date()) {
        let url = keptURL(app, digest: source.digest)
        dropKept(app, digest: source.digest)
        guard link(file.path, url.path) == 0, let size = fileSize(url) else { return }
        let k = MacAppKeptImage(sourceDigest: source.digest, size: size, sha256: sha256, imageIdentifier: imageIdentifier, keptAt: now)
        guard (try? PackFS.writeJSON(k, keptRecordURL(app, digest: source.digest))) != nil else {
            try? PackFS.unlinkFile(url)
            return
        }
        trimKept(app, keep: source.digest)
    }

    /// Every kept digest of `app` on disk (image or record present).
    static func keptDigests(_ app: MacAppID) -> Set<String> {
        let stem = MacAppInstallRef.ref(app).stem + ".kept-"
        var out = Set<String>()
        for name in PackFS.names(in: PackStorePaths.packDir(MacAppInstallRef.ref(app).pack)) where name.hasPrefix(stem) {
            if name.hasSuffix(".json") { out.insert(String(name.dropFirst(stem.count).dropLast(5))) }
            if name.hasSuffix(".dmg") { out.insert(String(name.dropFirst(stem.count).dropLast(4))) }
        }
        return out
    }

    /// Bytes of kept images (for status, review r1).
    static func keptBytes(_ app: MacAppID) -> Int64 {
        let stem = MacAppInstallRef.ref(app).stem + ".kept-"
        let dir = PackStorePaths.packDir(MacAppInstallRef.ref(app).pack)
        return keptDigests(app).reduce(Int64(0)) { $0 + (fileSize(dir.appendingPathComponent(stem + $1 + ".dmg")) ?? 0) }
    }

    /// `briglia toolchain remove <app>` (macOS): every kept image of the
    /// app, complete or not. Callers hold the install lock. Returns the bytes
    /// actually removed and the failures (review r2: never report a removal
    /// that did not happen).
    static func removeAllKept(_ app: MacAppID) -> (freed: Int64, failures: [String]) {
        let stem = MacAppInstallRef.ref(app).stem + ".kept-"
        let dir = PackStorePaths.packDir(MacAppInstallRef.ref(app).pack)
        var failures: [String] = []
        if RuntimeFS.kind(dir.path) != .absent, (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) == nil {
            return (0, ["cannot list \(dir.path)"])
        }
        var freed: Int64 = 0
        for d16 in keptDigests(app) {
            let image = dir.appendingPathComponent(stem + d16 + ".dmg")
            let size = fileSize(image) ?? 0
            do {
                try PackFS.unlinkFile(image)
                freed += size
                try PackFS.unlinkFile(dir.appendingPathComponent(stem + d16 + ".json"))
            } catch { failures.append("\(image.lastPathComponent): \(error)") }
        }
        return (freed, failures)
    }

    static func trimKept(_ app: MacAppID, keep digest: String) {
        let stem = MacAppInstallRef.ref(app).stem + ".kept-"
        let dir = PackStorePaths.packDir(MacAppInstallRef.ref(app).pack)
        var kept: [(String, Date)] = []
        for d16 in keptDigests(app) where d16 != digest16(digest) {
            // An image without its record (a stop between the two writes)
            // counts as the oldest and goes first.
            let at = ((try? PackFS.readJSON(MacAppKeptImage.self, dir.appendingPathComponent(stem + d16 + ".json"))) ?? nil)?.keptAt ?? .distantPast
            kept.append((d16, at))
        }
        for (d16, _) in kept.sorted(by: { $0.1 > $1.1 }).dropFirst(1) {
            try? PackFS.unlinkFile(dir.appendingPathComponent(stem + d16 + ".dmg"))
            try? PackFS.unlinkFile(dir.appendingPathComponent(stem + d16 + ".json"))
        }
    }

    // MARK: text

    /// One line for `/status` and doctor while something blocks (§35.3).
    static func statusLine(_ app: MacAppID, _ b: Blocking, now: Date = Date()) -> String {
        let name = MacAppSpec.compiled(app).displayName
        let why = b.report.details["reason"] ?? b.report.cause.rawValue
        if b.kind == .refused {
            return "⚠️ \(name) could not be installed: \(why) — \(b.report.userAction ?? "run `briglia toolchain retry \(app.rawValue)`")"
        }
        let when = b.retryAfter.map { localTime($0) } ?? "later"
        return "⚠️ \(name) could not be installed: \(why) — " + (b.report.userAction.map { "\($0) " } ?? "") + "Briglia tries again after \(when)."
    }

    static func localTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }
}
#endif
