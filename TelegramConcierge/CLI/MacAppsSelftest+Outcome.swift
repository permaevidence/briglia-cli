import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

#if os(macOS)
// MARK: - M6c (plan §35.2, §35.3, §35.5): what a failed app install leaves
//
// The fresh-Mac gate found ~300 MB downloaded again on every Office request
// after a refusal (F2) and the converter answering "installing" without the
// real cause (F3). These checks drive the real supervisor against loopback
// fixtures (as B3's checks do) with a cool-down the test chooses.

extension MacAppsHarness {
    func outcomeEnv(cooldownMs: Int) -> [String: String] { ["BRIGLIA_PACK_TEST_MACAPP_COOLDOWN_MS": "\(cooldownMs)"] }

    func record(_ id: MacAppID) -> MacAppOutcomeRecord? {
        let src = MacAppSource.compiled(id)
        return (try? PackFS.readJSON(MacAppOutcomeRecord.self, MacAppOutcome.recordURL(id, digest: src.digest))) ?? nil
    }

    func kept(_ id: MacAppID) -> Bool {
        RuntimeFS.kind(MacAppOutcome.keptURL(id, digest: MacAppSource.compiled(id).digest).path) == .regular
    }

    func runInstallOutcome() {
        run("install outcome cooldown") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                // A notarization that cannot be confirmed: cool-down, never a refusal.
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                let first = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                let rec = record(.libreoffice)
                check("MO1", "outcome: an unconfirmed notarization is a cool-down record with a deadline, never a refusal",
                      first.report?.cause == .notarization_unconfirmed && rec?.kind == .cooldown && rec?.retryAfter != nil
                        && first.retryAfter != nil && first.recorded == true, "\(describe(first)) \(String(describing: rec))")
                check("MO2", "outcome: the verified image is kept for the next attempt", kept(.libreoffice))
                let ann = MacAppsCounter()
                let again = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000), announced: ann)
                check("MO3", "outcome: during the cool-down a request downloads nothing, announces nothing and returns the stored cause",
                      again.blocked == true && again.report?.cause == .notarization_unconfirmed && again.retryAfter != nil
                        && s.hits("/lo-current.dmg") == 1 && ann.value == 0, "\(describe(again)) hits=\(s.hits("/lo-current.dmg")) ann=\(ann.value)")
                // The deadline passes and notarization is now confirmed: the kept image installs without a download.
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                var r = try PackFS.readJSON(MacAppOutcomeRecord.self, MacAppOutcome.recordURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest))!
                r.retryAfter = Date().addingTimeInterval(-1)
                try PackFS.writeJSON(r, MacAppOutcome.recordURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest))
                let after = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                check("MO4", "outcome: after the deadline the kept image is re-verified and installed with no new download",
                      after.outcome == .installed && s.hits("/lo-current.dmg") == 1, "\(describe(after)) hits=\(s.hits("/lo-current.dmg"))")
                check("MO5", "outcome: success clears the record and the kept image", record(.libreoffice) == nil && !kept(.libreoffice))
                check("MO6", "outcome: nothing of the attempts is left", installLeftovers(.libreoffice).isEmpty, "\(installLeftovers(.libreoffice))")
            }
        }
        run("install outcome kept image") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                let keptURL = MacAppOutcome.keptURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest)
                // A damaged kept image is never used: it is re-verified and replaced by a download.
                if let h = FileHandle(forWritingAtPath: keptURL.path) { h.seek(toFileOffset: 100); h.write(Data([0xFF, 0x00, 0xFF])); try? h.close() }
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO7", "kept: a kept image that fails re-verification is dropped and downloaded again",
                      r.outcome == .installed && s.hits("/lo-current.dmg") == 2, "\(describe(r)) hits=\(s.hits("/lo-current.dmg"))")
            }
        }
        run("install outcome refusal") {
            try withAppServer { s in
                let empty = try makeAppImage(.libreoffice, version: "26.8.3.1", withApp: false)
                s.set("/lo-current.dmg", .init(body: empty))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: empty)])
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                let rec = record(.libreoffice)
                check("MO8", "refusal: a pinned image without the app is an established property — refused, image dropped, one notice, `retry` as the next step",
                      r.report?.cause == .archive_unsafe && rec?.kind == .refused && !kept(.libreoffice) && r.refusalNotice != nil
                        && rec?.report.nextActions == ["briglia toolchain retry libreoffice"],
                      "\(describe(r)) \(String(describing: rec))")
                let again = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO9", "refusal: no automatic retry and no second notice", again.blocked == true && again.refusalNotice == nil
                      && s.hits("/lo-current.dmg") == 1, "\(describe(again))")
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let retried = installApp(.libreoffice, retry: true, env: outcomeEnv(cooldownMs: 0))
                check("MO10", "refusal: an explicit retry makes one attempt and clears the refusal",
                      retried.outcome == .installed && record(.libreoffice) == nil, describe(retried))
            }
        }
        run("install outcome per digest") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                var a = fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")
                a.version = "26.8.3.1"
                var b = a; b.version = "26.8.3.2"
                try writeInstallSeam([a])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                try writeInstallSeam([b])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                try writeInstallSeam([a])
                let againA = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                check("MO11", "digest: another pin's attempt never resets this pin's cool-down (A, B, A: A stays blocked)",
                      againA.blocked == true && s.hits("/lo-current.dmg") == 2, "\(describe(againA)) hits=\(s.hits("/lo-current.dmg"))")
                // A legacy `refused` file of pin A seen first by pin B becomes A's record.
                try writeInstallSeam([b])
                let bSrc = MacAppSource.compiled(.libreoffice)
                MacAppOutcome.clear(.libreoffice, source: bSrc)
                try writeInstallSeam([a])
                let aSrc = MacAppSource.compiled(.libreoffice)
                MacAppOutcome.clear(.libreoffice, source: aSrc)
                try PackFS.writeJSON(PackRefusal(pinDigest: aSrc.digest, actualSha256: ["x"], urls: [], at: Date()),
                                     PackStorePaths.pinFile(MacAppInstallRef.ref(.libreoffice), "refused"))
                try writeInstallSeam([b])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                try writeInstallSeam([a])
                let legacy = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO12", "digest: a legacy refusal converted by another pin still refuses its own pin",
                      legacy.blocked == true && legacy.report?.cause == .hash_mismatch_repeated, describe(legacy))
            }
        }
        run("install outcome migration") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let src = MacAppSource.compiled(.libreoffice)
                // A newer assistant recorded a transient failure; an older one then refused by fingerprint.
                _ = MacAppOutcome.recordFailure(.libreoffice, source: src, report: .make("libreoffice", step: .install, cause: .user_app_conflict, details: [:]))
                try PackFS.writeJSON(PackRefusal(pinDigest: src.digest, actualSha256: ["x"], urls: [], at: Date()),
                                     PackStorePaths.pinFile(MacAppInstallRef.ref(.libreoffice), "refused"))
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO34", "migration: a legacy fingerprint refusal replaces a transient record of the same pin (never discarded)",
                      r.blocked == true && r.report?.cause == .hash_mismatch_repeated && record(.libreoffice)?.kind == .refused
                        && s.hits("/lo-current.dmg") == 0, describe(r))
            }
        }
        run("install outcome unsupported") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)], architecture: "x86_64")
                let first = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                let second = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO36", "unsupported: a Mac the pin does not cover is a recorded refusal with one notice; the next request gets the same refusal, no download, no second notice",
                      first.recorded == true && record(.libreoffice)?.kind == .refused && first.refusalNotice != nil
                        && second.report?.details["unsupported"] == "1" && second.refusalNotice == nil && s.hits("/lo-current.dmg") == 0,
                      "\(describe(first)) | \(describe(second))")
            }
        }
        run("install outcome kept remove") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                // An image left without its record (a stop between the two writes).
                let src = MacAppSource.compiled(.libreoffice)
                let orphan = PackStorePaths.packDir(MacAppInstallRef.ref(.libreoffice).pack)
                    .appendingPathComponent(MacAppInstallRef.ref(.libreoffice).stem + ".kept-0123456789abcdef.dmg")
                try Data(repeating: 7, count: 1000).write(to: orphan)
                let before = MacAppOutcome.keptBytes(.libreoffice)
                let status = MacAppStatus.toolchainLines().joined(separator: "\n")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: selfBinary)
                p.arguments = ["toolchain", "remove", "libreoffice"]
                p.environment = installEnvironment()
                let out = Pipe(); p.standardOutput = out; p.standardError = out
                try p.run(); p.waitUntilExit()
                let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                check("MO35", "kept: status counts kept downloads (incomplete pairs too); `briglia toolchain remove libreoffice` deletes them all",
                      before > 1000 && status.contains("kept download") && p.terminationStatus == 0 && text.contains("Removed")
                        && MacAppOutcome.keptDigests(.libreoffice).isEmpty && RuntimeFS.kind(orphan.path) == .absent, "\(before) \(text)")
                // A removal that fails is reported as a failure, never as removed.
                try Data(repeating: 7, count: 2000).write(to: orphan)
                let slot = orphan.deletingLastPathComponent()
                chmod(slot.path, 0o500)
                let q = Process()
                q.executableURL = URL(fileURLWithPath: selfBinary)
                q.arguments = ["toolchain", "remove", "libreoffice"]
                q.environment = installEnvironment()
                let out2 = Pipe(); q.standardOutput = out2; q.standardError = out2
                try q.run(); q.waitUntilExit()
                chmod(slot.path, 0o700)
                let text2 = String(decoding: out2.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                check("MO41", "kept: a removal that cannot delete the file exits non-zero and does not claim it was removed",
                      q.terminationStatus != 0 && !text2.contains("Removed") && RuntimeFS.kind(orphan.path) == .regular, text2)
                try? PackFS.unlinkFile(orphan)
                _ = src
            }
        }
        run("install outcome memory") {
            let rep = PackFailureReport.make("libreoffice", step: .install, cause: .store_error, details: ["reason": "the installer could not start"])
            MacAppInstallOwner.publishMemory(.libreoffice, (rep, Date().addingTimeInterval(120)))
            try FileManager.default.createDirectory(at: PackStorePaths.root, withIntermediateDirectories: true)
            let lines = MacAppStatus.statusLines().joined(separator: "\n")
            MacAppInstallOwner.publishMemory(.libreoffice, nil)
            check("MO37", "status: a failure only the owner remembers (supervisor never ran) is shown with its cause and retry time",
                  lines.contains("the installer could not start") && lines.contains("tries again after"), lines)
            // Before any store exists, and in `briglia doctor` (another process: the file in the data folder).
            MacAppInstallOwner.publishMemory(.libreoffice, (rep, Date().addingTimeInterval(120)))
            let saved = PackStorePaths.rootOverride
            PackStorePaths.rootOverride = group.appendingPathComponent("no-store-here")
            let noStore = MacAppStatus.statusLines().joined(separator: "\n")
            PackStorePaths.rootOverride = saved
            // Doctor in the owner's process reads its memory; another process
            // (`briglia doctor`) reads the file while the owner lives (MO46).
            let dtext = MacAppStatus.doctorLines().joined(separator: "\n")
            MacAppInstallOwner.publishMemory(.libreoffice, nil)
            // An entry written by an owner that is gone (assistant restarted) is
            // not reported; one of a living other owner is (review r3).
            func entry(pid: Int32) throws {
                let e = MacAppInstallOwner.MemoryEntry(report: rep, until: Date().addingTimeInterval(120), ownerPid: pid,
                                                       ownerStart: RuntimeProcessIdentity.startTime(pid: pid), bootId: RuntimeProcessIdentity.bootId())
                try PrivateStorage.ensureDirectory(MacAppInstallOwner.memoryFile.deletingLastPathComponent())
                try JSONEncoder().encode(["libreoffice": e]).write(to: MacAppInstallOwner.memoryFile)
            }
            let dead = Process()
            dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try dead.run(); dead.waitUntilExit()
            try entry(pid: dead.processIdentifier)
            MacAppInstallOwner.forgetLocalMemoryForTesting()
            let afterRestart = MacAppStatus.statusLines().joined(separator: "\n") + MacAppStatus.doctorLines().joined(separator: "\n")
            try entry(pid: getppid())
            let living = MacAppStatus.doctorLines().joined(separator: "\n")
            // `/restart` execs in place (same pid and start time): the new
            // assistant takes ownership and drops the old cooldowns (review r4).
            try entry(pid: getpid())
            let sem = DispatchSemaphore(value: 0)
            let fresh = MacAppInstallOwner()
            Task { await fresh.setAnnouncer { _ in }; sem.signal() }
            sem.wait()
            let afterExec = MacAppStatus.doctorLines().joined(separator: "\n")
            let fileGone = !FileManager.default.fileExists(atPath: MacAppInstallOwner.memoryFile.path)
            // M6a §34.7 item 2 (kept through the M6c merge): doctor names an
            // installed LibreOffice once, in the Office conversion line.
            for app in [MacAppID.chrome, .libreoffice] {
                let r = MacAppReceipt(app: app.rawValue, path: "/Users/x/Applications/\(app.rawValue).app", version: "1.0", cdhash: "00",
                                      source: "test", imageIdentifier: nil, installedAt: Date())
                try PrivateStorage.ensureDirectory(MacAppInstallRef.receipt(app).deletingLastPathComponent())
                try PackFS.writeJSON(r, MacAppInstallRef.receipt(app))        // as the supervisor writes it
            }
            let loName = MacAppSpec.compiled(.libreoffice).displayName, chName = MacAppSpec.compiled(.chrome).displayName
            PackStatusHooks.unregister(OfficeStatus.hookId)
            let noHook = MacAppStatus.doctorLines().joined(separator: "\n")
            OfficeStatus.register()
            let withHook = MacAppStatus.doctorLines().joined(separator: "\n")
            PackStatusHooks.unregister(OfficeStatus.hookId)
            for app in [MacAppID.chrome, .libreoffice] { try? FileManager.default.removeItem(at: MacAppInstallRef.receipt(app)) }
            check("MO51", "doctor: with the Office conversion line registered, the LibreOffice receipt line is left out (one LibreOffice line); Chrome's stays",
                  noHook.contains("\(loName) 1.0: installed by Briglia") && !withHook.contains("\(loName) 1.0: installed by Briglia")
                  && withHook.contains("\(chName) 1.0: installed by Briglia"), "\(noHook) || \(withHook)")
            check("MO48", "status and doctor: after `/restart` (same pid) the new assistant drops the previous owner's published cooldowns",
                  fileGone && !afterExec.contains("the installer could not start"), afterExec)
            try? FileManager.default.removeItem(at: MacAppInstallOwner.memoryFile)
            check("MO46", "status and doctor: a cooldown of an owner that is gone is not reported; a living owner's is",
                  !afterRestart.contains("the installer could not start") && living.contains("the installer could not start"), "\(afterRestart) || \(living)")
            check("MO42", "status and doctor: an owner-only failure shows before the store exists and in doctor",
                  noStore.contains("the installer could not start") && dtext.contains("the installer could not start"), "\(noStore) || \(dtext.suffix(800))")
        }
        run("install outcome manual") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let src = MacAppSource.compiled(.libreoffice)
                // A refusal recorded, then the user installs a verified copy themselves.
                _ = MacAppOutcome.recordFailure(.libreoffice, source: src, report: .make("libreoffice", step: .refused, cause: .hash_mismatch_repeated, details: [:]))
                try MacAppsFixture.makeApp(in: userApps, .libreoffice, version: "26.8.3.1", signing: .valid)
                MacAppDetector.invalidate()
                let p = Process()
                p.executableURL = URL(fileURLWithPath: selfBinary)
                p.arguments = ["toolchain", "install", "libreoffice"]
                p.environment = installEnvironment()
                let out = Pipe(); p.standardOutput = out; p.standardError = out
                try p.run(); p.waitUntilExit()
                check("MO39", "manual: a verified app the user installed clears the old refusal when Briglia sees it",
                      p.terminationStatus == 0 && record(.libreoffice) == nil, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)], architecture: "x86_64")
                let r = installApp(.libreoffice, retry: true, env: outcomeEnv(cooldownMs: 0))
                check("MO40", "manual: a verified app wins over an unsupported Mac: already present, nothing refused",
                      r.outcome == .alreadyPresent && record(.libreoffice) == nil, describe(r))
                // Legacy refusals and expired cooldowns are reconciled too (review r3).
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let cur = MacAppSource.compiled(.libreoffice)
                let legacy = PackStorePaths.pinFile(MacAppInstallRef.ref(.libreoffice), "refused")
                func installCLI() throws -> Int32 {
                    let q = Process()
                    q.executableURL = URL(fileURLWithPath: selfBinary)
                    q.arguments = ["toolchain", "install", "libreoffice"]
                    q.environment = installEnvironment()
                    q.standardOutput = FileHandle.nullDevice; q.standardError = FileHandle.nullDevice
                    try q.run(); q.waitUntilExit(); return q.terminationStatus
                }
                try PackFS.writeJSON(PackRefusal(pinDigest: cur.digest, actualSha256: ["x"], urls: [], at: Date()), legacy)
                let rc1 = try installCLI()
                let sameGone = RuntimeFS.kind(legacy.path) == .absent && MacAppOutcome.blocking(.libreoffice, source: cur) == nil
                let other = String(repeating: "f", count: 64)
                try PackFS.writeJSON(PackRefusal(pinDigest: other, actualSha256: ["x"], urls: [], at: Date()), legacy)
                let rc2 = try installCLI()
                let otherKept = RuntimeFS.kind(legacy.path) == .regular
                try? PackFS.unlinkFile(legacy)
                check("MO44", "manual: a verified app clears a legacy refusal of its own digest and keeps one of another digest",
                      rc1 == 0 && rc2 == 0 && sameGone && otherKept)
                let expired = MacAppOutcomeRecord(sourceDigest: cur.digest, report: .make("libreoffice", step: .download, cause: .offline, details: [:]),
                                                  at: Date().addingTimeInterval(-3600), kind: .cooldown, failures: 3,
                                                  retryAfter: Date().addingTimeInterval(-60), noticeSent: false)
                try PackFS.writeJSON(expired, MacAppOutcome.recordURL(.libreoffice, digest: cur.digest))
                let hadIt = MacAppOutcome.hasRecord(.libreoffice, source: cur)
                let rc3 = try installCLI()
                check("MO45", "manual: an expired cooldown (failure count kept) is cleared by a verified app",
                      hadIt && rc3 == 0 && record(.libreoffice) == nil)
                // A store that cannot be written (review r4): the app stays usable,
                // the failure to clear is said, and the stale record is not reported.
                try PackFS.writeJSON(PackRefusal(pinDigest: cur.digest, actualSha256: ["x"], urls: [], at: Date()), legacy)
                let slot = legacy.deletingLastPathComponent()
                chmod(slot.path, 0o500)
                let q = Process()
                q.executableURL = URL(fileURLWithPath: selfBinary)
                q.arguments = ["toolchain", "install", "libreoffice"]
                q.environment = installEnvironment()
                let qo = Pipe(); q.standardOutput = qo; q.standardError = qo
                try q.run(); q.waitUntilExit()
                let said = String(decoding: qo.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                MacAppDetector.invalidate()
                let statusNow = MacAppStatus.statusLines().joined(separator: "\n") + MacAppStatus.doctorLines().joined(separator: "\n")
                chmod(slot.path, 0o700)
                let rc4 = try installCLI()
                check("MO49", "manual: an unwritable store keeps the app usable, says the record was not cleared, hides the stale refusal; writable again, it is cleared",
                      q.terminationStatus == 0 && said.contains("could not clear") && !statusNow.contains("refused")
                        && rc4 == 0 && RuntimeFS.kind(legacy.path) == .absent, "\(said) || \(statusNow)")
                PacksFixture.forceRemove(target(.libreoffice))
            }
        }
        run("install outcome unreadable") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let url = MacAppOutcome.recordURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest)
                try PackFS.ensureDir(url.deletingLastPathComponent())
                try Data("{not json".utf8).write(to: url)
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                check("MO13", "unreadable: an unreadable record never passes silently (a short cool-down, store_error)",
                      r.blocked == true && r.report?.cause == .store_error && s.hits("/lo-current.dmg") == 0, describe(r))
            }
        }
        run("install outcome answers") {
            let rep = PackFailureReport.make("libreoffice", step: .verify, cause: .notarization_unconfirmed,
                                             details: ["reason": "Apple's notarization service could not be reached"],
                                             userAction: "Check the internet connection.")
            let iso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
            let cool = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .failed(rep, retryAfter: iso, error: nil) })
            let json = OfficeConvertResult.failed(cool).json
            check("MO14", "answers: a cool-down answers engine_unavailable with its cause, action and retry_after (never installing)",
                  cool.error == "engine_unavailable" && cool.cause == "notarization_unconfirmed" && json.contains("\"retry_after\"")
                    && json.contains("\"user_must_act\":true") && cool.launcherExit == 69, json)
            // Through the real reply decoder: an older assistant answers a bare `started`.
            let legacy = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in OfficeEngine.decodePost(["state": "started"]) })
            check("MO15", "answers: a pre-§35 assistant's bare `started` is not reported as installing",
                  legacy.error == "engine_unavailable" && legacy.cause == "release_mismatch", "\(legacy)")
            let live = OfficeEngine.requestInstall(reason: "convert", installing: "downloading, 40 %", post: { _ in .noAssistant })
            let accepted = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .started })
            let ready = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .ready })
            check("MO16", "answers: installing only for a live or just-accepted install; `ready` without a usable app is unavailable, never installing",
                  live.error == "engine_installing" && accepted.error == "engine_installing" && accepted.launcherExit == 75
                    && ready.error == "engine_unavailable" && ready.launcherExit == 69, "\(ready)")
            var v2ok = false
            let offline = PackFailureReport.make("libreoffice", step: .verify, cause: .offline)
            let encoded = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(offline))) ?? [:]
            if case .failed(let r?, let t?, nil) = OfficeEngine.decodePost(["v": 2, "state": "failed", "retry_after": iso, "report": encoded]) {
                v2ok = r.cause == .offline && t == iso
            }
            check("MO17", "answers: a v1 reply is legacy, a v2 failure carries its report",
                  OfficeEngine.decodePost(["state": "started"]) == .legacyStarted && v2ok)
            let blocked = MacAppInstallRequests.encode(.failed(MacAppInstallResult(outcome: .failed, app: "libreoffice", report: rep,
                                                                                    retryAfter: Date().addingTimeInterval(60))), app: .libreoffice)
            check("MO18", "answers: the owner's socket answer is versioned and carries the report",
                  blocked["v"] as? Int == 2 && blocked["state"] as? String == "failed" && blocked["report"] != nil && blocked["retry_after"] != nil,
                  "\(blocked)")
        }
        run("install outcome notarization") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                let offline = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "accept-developer-id"]) { $1 })
                check("MO21", "notarization: when the requirement fails a Gatekeeper assessment runs; a plain Developer ID answer (as offline) is a cool-down naming connectivity as a possible cause, nothing for the user to do",
                      offline.report?.cause == .notarization_unconfirmed && offline.report?.details["assessment_source"] == "Developer ID"
                        && offline.report?.details["hint"]?.contains("could not reach Apple") == true && offline.report?.userMustAct == false
                        && record(.libreoffice)?.kind == .cooldown, describe(offline))
                let labelOnly = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "accept"]) { $1 })
                check("MO22", "notarization: a 'Notarized' assessment label alone never admits the app; the requirement decides",
                      labelOnly.report?.cause == .notarization_unconfirmed && labelOnly.report?.details["assessment_source"] == "Notarized Developer ID"
                        && RuntimeFS.kind(target(.libreoffice).path) == .absent, describe(labelOnly))
                let hung = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "hang:600"]) { $1 })
                check("MO23", "notarization: an assessment that does not answer in time ends as a cool-down (timedOut), nothing installed",
                      hung.report?.cause == .notarization_unconfirmed && hung.report?.details["assessment"] == "timedOut"
                        && installLeftovers(.libreoffice).isEmpty, describe(hung))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let ok = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "reject"]) { $1 })
                check("MO24", "notarization: a requirement that passes needs no assessment (the reject seam is never consulted)",
                      ok.outcome == .installed, describe(ok))
            }
        }
        run("install outcome assessment wait") {
            let slow: @Sendable (String, Date) -> MacGatekeeper.Assessment = { _, s in
                Thread.sleep(forTimeInterval: 5); return MacGatekeeper.Assessment(end: .answered, verdict: true, source: "x", seconds: Date().timeIntervalSince(s))
            }
            let t0 = Date()
            let timed = MacGatekeeper.assess("/nonexistent", timeout: 0.3, cancelled: { false }, worker: slow)
            let t1 = Date()
            let start = Date()
            let cancelled = MacGatekeeper.assess("/nonexistent", timeout: 30, cancelled: { Date().timeIntervalSince(start) > 0.2 }, worker: slow)
            let t2 = Date()
            check("MO32", "assessment: the production wait ends at its deadline (timedOut) without waiting for the worker",
                  timed.end == .timedOut && t1.timeIntervalSince(t0) < 2, "\(timed) \(t1.timeIntervalSince(t0))")
            check("MO33", "assessment: a cancellation during the wait ends it at once (cancelled; cancelled attempts record nothing)",
                  cancelled.end == .cancelled && t2.timeIntervalSince(t1) < 2
                    && MacAppOutcome.classify(.make("libreoffice", step: .verify, cause: .cancelled), app: .libreoffice) == nil, "\(cancelled)")
        }
        run("browse no gui") {
            let token = "0123456789abcdef"
            let inv = ManagedPlaywright.managedInvocation(token: token, layout: ManagedPlaywright.Layout())
            let managed = MCPServerConfig(name: "playwright", command: inv.command, arguments: inv.arguments, environment: [:], disabled: false,
                                          secretRefs: [], description: nil, managed: ManagedPlaywright.managedMarker(token: token))
            let user = MCPServerConfig(name: "playwright", command: "npx", arguments: ["@playwright/mcp@0.0.1"], environment: [:], disabled: false,
                                       secretRefs: [], description: nil, managed: nil)
            setenv("BRIGLIA_PACK_TEST_NO_GUI", "1", 1)
            let refused = MCPRegistry.browseDispatchRefusal(managed)
            let userRefused = MCPRegistry.browseDispatchRefusal(user)
            unsetenv("BRIGLIA_PACK_TEST_NO_GUI")
            let withGUI = MCPRegistry.browseDispatchRefusal(managed)
            let obj = refused.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            check("MO25", "browse: without a GUI session the managed Browse call is a structured refusal (no_gui_session, user_must_act); a user's own server and a GUI session pass",
                  obj?["cause"] as? String == "no_gui_session" && obj?["error"] as? String == "browse_unavailable" && obj?["user_must_act"] as? Bool == true
                    && userRefused == nil && (withGUI == nil || !WebKitPDFHelper.hasGUISession()), "\(String(describing: refused))")
        }
        run("browse environment") {
            let root = group.appendingPathComponent("env-root")
            let env = MCPRegistry.managedPlaywrightEnvironment(base: ["PATH": "/usr/bin"], server: true, dataRoot: root)
            let npm = MCPRegistry.managedPlaywrightEnvironment(base: ["TMPDIR": "/given/"], server: false, dataRoot: root)
            check("MO26", "env: Briglia's Playwright runs keep Node's compile cache off (no cache folder anywhere) and a private TMPDIR; the default assistant's Browse profile is Briglia's own",
                  env[NodeEnvironment.disableKey] == "1" && env["NODE_COMPILE_CACHE"] == nil && npm[NodeEnvironment.disableKey] == "1"
                    && RuntimeFS.kind(root.appendingPathComponent("cache/node-compile-cache").path) == .absent
                    && (env["TMPDIR"] ?? "").hasPrefix("/var/folders/") && !(env["TMPDIR"] ?? "/tmp").hasPrefix("/tmp")
                    && env["PLAYWRIGHT_MCP_USER_DATA_DIR"] == root.appendingPathComponent("browser-profile").path
                    && npm["PLAYWRIGHT_MCP_USER_DATA_DIR"] == nil && npm["TMPDIR"] == "/given/"
                    && RuntimeFS.kind(root.appendingPathComponent("browser-profile").path) == .directory, "\(env) \(npm)")
            // 0.2.76 (follow-up 5): the Browse server runs under umask 077 (its
            // Chrome profile is owner-only from creation); npm's own run sets it
            // separately; a user's own server never gets it.
            let user = MCPRegistry.baseEnvironment()
            check("MO63", "env: the managed Browse server is started with BRIGLIA_CHILD_UMASK=077; the npm environment and a user's own server are not",
                  env["BRIGLIA_CHILD_UMASK"] == "077" && npm["BRIGLIA_CHILD_UMASK"] == nil && user["BRIGLIA_CHILD_UMASK"] == nil, "\(env["BRIGLIA_CHILD_UMASK"] ?? "-") \(npm["BRIGLIA_CHILD_UMASK"] ?? "-")")
            // F11 round 1: an older Briglia's unmodified `npx @playwright/mcp@latest`
            // entry (spawned while the migration is pending or failed) gets the
            // compile cache off; a user's own server keeps its environment. A fake
            // `npx` records what it actually receives.
            let legacy = MCPServerConfig(name: "playwright", command: ManagedPlaywright.legacyCommand, arguments: ManagedPlaywright.legacyArguments,
                                         environment: [:], disabled: false, secretRefs: [], description: nil, managed: nil)
            let mine = MCPServerConfig(name: "playwright", command: "npx", arguments: ["@playwright/mcp@0.0.1"], environment: [:], disabled: false,
                                       secretRefs: [], description: nil, managed: nil)
            let base = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
            let legacyEnv = MCPRegistry.legacyPlaywrightEnvironment(legacy, base: base.merging(["NODE_COMPILE_CACHE": "/tmp/inherited-cache"]) { $1 })
            let fake = group.appendingPathComponent("fake-npx"), rec = group.appendingPathComponent("fake-npx.rec")
            try "#!/bin/sh\nprintf 'NODE_DISABLE_COMPILE_CACHE=%s\\nNODE_COMPILE_CACHE=%s\\nTMPDIR=%s\\n' \"$NODE_DISABLE_COMPILE_CACHE\" \"$NODE_COMPILE_CACHE\" \"$TMPDIR\" > '\(rec.path)'\n".write(to: fake, atomically: true, encoding: .utf8)
            chmod(fake.path, 0o755)
            let p = Process()
            p.executableURL = fake
            p.arguments = ManagedPlaywright.legacyArguments
            p.environment = legacyEnv
            try p.run(); p.waitUntilExit()
            let got = (try? String(contentsOf: rec, encoding: .utf8)) ?? ""
            check("MO56", "env: the legacy auto-added Playwright entry (npx) runs with the compile cache off (an inherited cache folder dropped) and a private TMPDIR; a user's own server is unchanged",
                  got.contains("NODE_DISABLE_COMPILE_CACHE=1\n") && got.contains("NODE_COMPILE_CACHE=\n")
                    && got.contains("TMPDIR=/var/folders/") && MCPRegistry.legacyPlaywrightEnvironment(mine, base: base) == base, got)
            // Round 2: only Briglia's own entry (named `playwright`) is changed; a user's
            // server under another name with the same npx invocation keeps its cache.
            let other = MCPServerConfig(name: "browser-work", command: ManagedPlaywright.legacyCommand, arguments: ManagedPlaywright.legacyArguments,
                                        environment: ["NODE_COMPILE_CACHE": "/Users/someone/my-cache"], disabled: false, secretRefs: [], description: nil, managed: nil)
            let otherBase = base.merging(["NODE_COMPILE_CACHE": "/Users/someone/my-cache"]) { $1 }
            check("MO58", "env: a user's own server under another name with the same npx invocation keeps its configured environment",
                  MCPRegistry.legacyPlaywrightEnvironment(other, base: otherBase) == otherBase)
        }
        run("browse quiet launch") {
            let root = group.appendingPathComponent("quiet-root")
            let reviewed = ManagedBrowseRuntime.quietLaunch(major: 158, dataRoot: root)
            let fallback = ManagedBrowseRuntime.quietLaunch(major: 161, dataRoot: root)
            func args(_ env: [String: String]) -> [String] {
                guard let f = env["PLAYWRIGHT_MCP_CONFIG"], let d = FileManager.default.contents(atPath: f),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let b = o["browser"] as? [String: Any],
                      let l = b["launchOptions"] as? [String: Any] else { return [] }
                return (l["args"] as? [String]) ?? []
            }
            let ra = args(reviewed), fa = args(fallback)
            let features = ra.first { $0.hasPrefix("--disable-features=") } ?? ""
            check("MO29", "quiet launch: a reviewed Chrome major gets --test-type and one --disable-features repeating Playwright's list plus the three quiet features",
                  ra.contains("--test-type") && ManagedBrowseRuntime.playwrightDisabledFeatures.allSatisfy { features.contains($0) }
                    && ["MacAppCodeSignClone", "NativeNotifications", "SystemNotifications"].allSatisfy { features.contains($0) }
                    && ra.filter { $0.hasPrefix("--disable-features=") }.count == 1, "\(ra)")
            check("MO30", "quiet launch: an unreviewed major gets no --test-type and no --disable-blink-features switch, yet stops Playwright from adding one",
                  !fa.contains("--test-type") && !fa.contains { $0.hasPrefix("--disable-blink-features") } && fa.contains { $0.contains("--disable-blink-features") }
                    && reviewed[ManagedBrowseRuntime.policyKey] == "reviewed" && fallback[ManagedBrowseRuntime.policyKey] == "fallback"
                    && ManagedBrowseRuntime.policy(major: nil) == .fallback, "\(fa)")
            check("MO31", "quiet launch: Chrome's crash database goes to Briglia's folder, never the default Chrome folder",
                  reviewed["BREAKPAD_DUMP_LOCATION"] == root.appendingPathComponent("browser-crashpad").path
                    && RuntimeFS.kind(root.appendingPathComponent("browser-crashpad").path) == .directory)
        }
        run("browse freshness") {
            let bundle = group.appendingPathComponent("fresh/Google Chrome.app")
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let plist = bundle.appendingPathComponent("Contents/Info.plist")
            try Data("<plist>158</plist>".utf8).write(to: plist)
            let s1 = ManagedBrowseRuntime.stamp(bundle.path)
            let replacement = group.appendingPathComponent("fresh/new-Info.plist")
            try Data("<plist>161</plist>".utf8).write(to: replacement)
            _ = rename(replacement.path, plist.path)
            let s2 = ManagedBrowseRuntime.stamp(bundle.path)
            let bad = group.appendingPathComponent("fresh-bad")
            try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: bad.appendingPathComponent("browse"))
            let failed = ManagedBrowseRuntime.quietLaunch(major: 158, dataRoot: bad)
            check("MO38", "browse: Chrome replaced in place changes the bundle stamp (the server is respawned); a launch config that cannot be written is never silent",
                  s1 != nil && s2 != nil && s1 != s2 && failed[ManagedBrowseRuntime.policyKey] == ManagedBrowseRuntime.failedPolicy
                    && failed["PLAYWRIGHT_MCP_CONFIG"] == nil, "\(String(describing: s1)) \(String(describing: s2)) \(failed)")
        }
        run("browse config refusal") {
            let token = "0123456789abcdef"
            let inv = ManagedPlaywright.managedInvocation(token: token, layout: ManagedPlaywright.Layout())
            let managed = MCPServerConfig(name: "playwright", command: inv.command, arguments: inv.arguments, managed: ManagedPlaywright.managedMarker(token: token))
            check("MO43", "browse: the final server without launch settings never gets the call; a configured one does",
                  MCPRegistry.browseConfigRefusal(managed, policy: ManagedBrowseRuntime.failedPolicy) != nil
                    && MCPRegistry.browseConfigRefusal(managed, policy: "reviewed") == nil)
            // Chrome replaced while the server was initializing (review r3).
            let bundle = group.appendingPathComponent("Google Chrome.app")
            try MacAppsFixture.makeApp(in: group, .chrome, version: "158.0.8127.108", signing: .valid)
            let spawned = ManagedBrowseRuntime.stamp(bundle.path)
            let sameOK = MCPRegistry.browseStaleRefusal(spawnedStamp: spawned, nowStamp: ManagedBrowseRuntime.stamp(bundle.path)) == nil
            PacksFixture.forceRemove(bundle)
            try MacAppsFixture.makeApp(in: group, .chrome, version: "160.0.1.1", signing: .valid)
            let refused = MCPRegistry.browseStaleRefusal(spawnedStamp: spawned, nowStamp: ManagedBrowseRuntime.stamp(bundle.path)) != nil
            PacksFixture.forceRemove(bundle)
            check("MO47", "browse: a Chrome replaced after spawn (same path) is refused before the call; unchanged is forwarded",
                  spawned != nil && sameOK && refused)
            // Replaced between detection and the spawn's config (review r4): the
            // spawn carries the stamp detection verified, not the new copy's.
            try MacAppsFixture.makeApp(in: group, .chrome, version: "158.0.8127.108", signing: .valid)
            let verified = ManagedBrowseRuntime.stamp(bundle.path)
            PacksFixture.forceRemove(bundle)
            try MacAppsFixture.makeApp(in: group, .chrome, version: "160.0.1.1", signing: .valid)
            let fake = MacAppCandidate(path: bundle.path, bundle: bundle.path, version: "158.0.8127.108",
                                       executable: bundle.path + "/Contents/MacOS/Google Chrome", source: "user-applications",
                                       cdhash: "0", requirement: "")
            let env = ManagedBrowseRuntime.environment(MacAppDetection(app: .chrome, selected: fake, valid: [fake], rejected: [], checkedAt: Date()),
                                                       verifiedStamp: verified, dataRoot: group)
            let caught = MCPRegistry.browseStaleRefusal(spawnedStamp: env[ManagedBrowseRuntime.stampKey], nowStamp: ManagedBrowseRuntime.stamp(bundle.path)) != nil
            PacksFixture.forceRemove(bundle)
            check("MO50", "browse: Chrome replaced between detection and config: the spawn keeps the verified stamp, so dispatch refuses",
                  verified != nil && env[ManagedBrowseRuntime.stampKey] == verified && caught)
        }
        run("toolchain status mac") {
            check("MO27", "status: lines for the user say `briglia toolchain`, lines for the agent keep `briglia-toolchain`",
                  ToolchainCommand.userSpelling("FAILED; `briglia-toolchain retry ffmpeg`") == "FAILED; `briglia toolchain retry ffmpeg`")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: selfBinary)
            p.arguments = ["toolchain", "status"]
            p.environment = installEnvironment()
            let out = Pipe(); p.standardOutput = out; p.standardError = out
            try p.run(); p.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check("MO28", "status: `briglia toolchain status` on a Mac shows packs and the official apps, not the legacy poppler/imagemagick toolchain",
                  !text.contains("poppler") && !text.contains("imagemagick") && !text.contains("rootfs") && text.contains("Official apps:")
                    && !text.contains("briglia-toolchain "), text)
        }
        run("menu responses") {
            let empty = String(decoding: QuickSetupHTTPServer.serialize(.status(404)), as: UTF8.self)
            check("MO19", "menu: an empty error response is typed text, never left for the browser to sniff",
                  empty.contains("Content-Type: text/plain; charset=utf-8") && empty.contains("404 Not Found\n"), empty)
            // Through the real router: `/start` with a token that is not (or no longer) valid.
            let auth = try PageAuthorizer(runner: SetupJobRunner(secrets: [:]))
            let router = QuickSetupRouter(workflow: auth, pageDirectory: group) { 1 }
            let sem = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var r: QuickSetupHTTPServer.Response? }
            let box = Box()
            Task {
                box.r = await router.handle(.init(method: "GET", path: "/start", query: "t=" + String(repeating: "a", count: 43),
                                                  headers: ["host": "127.0.0.1:1"], body: Data(), cookieBQS: nil, contentLength: 0))
                sem.signal()
            }
            sem.wait()
            let page = box.r.map { String(decoding: QuickSetupHTTPServer.serialize($0), as: UTF8.self) } ?? "no response"
            check("MO20", "menu: a used menu link answers a small HTML page with status 404",
                  page.hasPrefix("HTTP/1.1 404") && page.contains("Content-Type: text/html; charset=utf-8") && page.contains("already used"), page)
        }
    }
}
#endif
