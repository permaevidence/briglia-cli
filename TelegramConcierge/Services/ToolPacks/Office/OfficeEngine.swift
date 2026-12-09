import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Which LibreOffice runs, and whether it can (plan §32.5, §32.6)
//
// Linux: the `libreoffice` pack (admitted with its closure for the whole
// run), after the system-library preflight (§32.4). macOS: the official app
// (§26.2), executed directly and checked against its detected code; a
// missing app is requested from the running assistant (§30 item 8). There
// is no second engine on either platform.

/// A structured refusal: what `__office-convert` answers and the raw
/// launcher prints (with its exit code).
struct OfficeFailure: Equatable, Sendable {
    var error: String
    var cause: String?
    var detail: String?
    var userAction: String?
    var next: [String] = []
    /// `briglia_pack_status`-style progress while installing.
    var progress: String?
    /// A cooling-down install (plan §35.3): when Briglia tries again (ISO 8601).
    var retryAfter: String?
    /// The pack's own failure report, when there is one.
    var report: PackFailureReport?
    /// The user must act before a retry can help: a step needing them
    /// (sudo, an app to open), or a pack report saying so.
    var userMustAct: Bool { userAction != nil || report?.userMustAct == true }
    /// 75 (installing, try again) or 69 (a failure) for launchers.
    var launcherExit: Int32 { error == "engine_installing" ? 75 : 69 }
}

final class OfficeEngine {
    let executable: String
    let version: String
    /// "pack" (Linux) or "app" (macOS).
    let source: String
    /// Self-test identity: Linux `<pin digest>-g<N>`, macOS `<exe>|<version>|<cdhash>`.
    let identity: String
    /// Added to the engine's environment.
    let env: [String: String]
    /// macOS: the fonts generation for `profile/user/fonts`, when ready.
    let fontsDir: String?
    /// Self-test key part: the fonts generation in use, or "system".
    let fontsKey: String
    /// macOS: checks the suspended child against the detected code.
    let verify: ((pid_t) -> String?)?
    /// macOS: the first use of this app version needs the launch check.
    let needsLaunchCheck: Bool
    /// Held for the run (the pack's closure on Linux; the fonts on macOS).
    private var leases: [PackUseLease]

    init(executable: String, version: String, source: String, identity: String, env: [String: String], fontsDir: String?, fontsKey: String,
         verify: ((pid_t) -> String?)?, needsLaunchCheck: Bool, leases: [PackUseLease]) {
        self.executable = executable; self.version = version; self.source = source; self.identity = identity; self.env = env
        self.fontsDir = fontsDir; self.fontsKey = fontsKey; self.verify = verify; self.needsLaunchCheck = needsLaunchCheck; self.leases = leases
    }

    /// Released only after the engine's group is proven gone (§32.6).
    func release() { for l in leases { l.release() }; leases.removeAll() }
    deinit { release() }

    enum Resolution { case ready(OfficeEngine), unavailable(OfficeFailure) }

    /// Never downloads: a missing engine is asked of the running assistant.
    /// `mayAsk`: false for a launcher written by another release (it never
    /// asks for an install on that release's behalf, as `__pack-run`).
    static func resolve(table: PackPinTable = PackPinTable.compiled, origin: String, mayAsk: Bool = true) -> Resolution {
        #if os(macOS)
        return resolveMac(origin: origin, mayAsk: mayAsk)
        #else
        return resolveLinux(table: table, origin: origin, mayAsk: mayAsk)
        #endif
    }

    // MARK: Linux

    static func resolveLinux(table: PackPinTable, origin: String, mayAsk: Bool = true) -> Resolution {
        guard let platform = table.platform, let pin = table.pin(OfficePack.id), let pp = pin.platform(platform), pp.provider == .private,
              let cmd = pp.commands.first(where: { $0.name == "soffice" }) else {
            return .unavailable(OfficeFailure(error: "engine_unavailable", cause: "not_on_this_platform",
                                              detail: "this Briglia has no LibreOffice for this computer"))
        }
        for round in 0..<2 {
            switch PackStore.admit(OfficePack.id, table: table) {
            case .admitted(let lease):
                guard let dir = lease.paths[OfficePack.id], let sel = lease.selections[OfficePack.id] else {
                    return .unavailable(OfficeFailure(error: "engine_unavailable", cause: "store_error", detail: "the admitted closure has no LibreOffice"))
                }
                if let why = PackStore.memberProblem(dir: dir, members: [PackMember(path: cmd.member, type: .file)]) {
                    return .unavailable(OfficeFailure(error: "engine_unavailable", cause: "damaged", detail: why, next: ["briglia-toolchain fix \(OfficePack.id)"]))
                }
                var env: [String: String] = [:]
                for (k, v) in cmd.env {
                    var value = v
                    for (p, d) in lease.paths { value = value.replacingOccurrences(of: "{gen:\(p)}", with: d) }
                    env[k] = value
                }
                let missing = OfficeLinuxLibraries.missingHere(platform: platform)
                if !missing.isEmpty {
                    lease.release()
                    return .unavailable(librariesMissing(missing, manager: LinuxPackageMap.detectManager()))
                }
                let fontsKey = lease.selections["fonts"].map { "\($0.gen.digest.prefix(16))-g\($0.gen.generation)" } ?? "system"
                return .ready(OfficeEngine(executable: dir + "/" + cmd.member, version: pin.version, source: "pack",
                                           identity: "\(sel.gen.digest)-g\(sel.gen.generation)", env: env, fontsDir: nil, fontsKey: fontsKey,
                                           verify: nil, needsLaunchCheck: false, leases: [lease]))
            case .failed(let rep):
                return .unavailable(OfficeFailure(error: "engine_unavailable", cause: rep.cause.rawValue, detail: rep.details["reason"],
                                                  userAction: rep.userAction, next: rep.nextActions, report: rep))
            case .notReady(let p, let r):
                if let rep = PackRun.localReport(OfficePack.id, missing: p, r) {
                    return .unavailable(OfficeFailure(error: "engine_unavailable", cause: rep.cause.rawValue, detail: rep.details["reason"],
                                                      userAction: rep.userAction, next: rep.nextActions, report: rep))
                }
                if round == 1 { break }
                guard mayAsk else { return .unavailable(releaseMismatch) }
                switch askOwner(table: table, origin: origin) {
                case .ready: continue
                case .failure(let f): return .unavailable(f)
                }
            }
        }
        // The assistant said ready, yet the pack still cannot be admitted
        // here: not an install in progress (Codex implementation review r2).
        return .unavailable(OfficeFailure(error: "engine_unavailable", cause: "not_ready_after_ready",
                                          detail: "the running Briglia reported LibreOffice ready, but it could not be used here",
                                          next: ["briglia-toolchain status \(OfficePack.id)", "then run the same command again"]))
    }

    static let releaseMismatch = OfficeFailure(error: "engine_unavailable", cause: "release_mismatch",
                                               detail: "this launcher was written by another Briglia release than the one now installed",
                                               next: ["restart Briglia (send /restart)", "briglia toolchain install \(OfficePack.id)"])

    static func librariesMissing(_ missing: [String], manager: String?) -> OfficeFailure {
        let line = OfficeLinuxLibraries.installLine(missing: missing, manager: manager)
        let action = line.map { "LibreOffice needs system libraries this computer lacks. Install them once with `\($0)` (it needs this computer's password), then try again." }
            ?? "LibreOffice needs system libraries this computer lacks (\(missing.joined(separator: ", "))); install them with the package manager (sudo), then try again."
        return OfficeFailure(error: "missing_system_libraries", cause: "missing_system_lib", detail: missing.joined(separator: " "), userAction: action,
                             next: line.map { [$0] } ?? [])
    }

    static func installing(_ a: PackOwner.Answer?) -> OfficeFailure {
        var progress = "installing"
        if let a { progress = "installing \(a.percent ?? 0) % (\(a.phase ?? "starting"))" }
        return OfficeFailure(error: "engine_installing", cause: nil, detail: "LibreOffice is being installed (it installs on first use)",
                             next: ["briglia-toolchain wait \(OfficePack.id)", "then run the same command again"], progress: progress)
    }

    enum OwnerAnswer { case ready, failure(OfficeFailure) }

    /// The same request a pack launcher makes (§6.4): never downloads here.
    static func askOwner(table: PackPinTable, origin: String) -> OwnerAnswer {
        var reply: [String: Any]?
        // A lost answer or a timeout says nothing about whether the request
        // arrived. The request is idempotent, so it is sent once more; only
        // an answer from the assistant counts (installing included). Local
        // progress of a shared dependency never does (Codex r1 and r2, P2).
        for attempt in 0..<2 {
            do {
                reply = try OwnerSocket.request(["type": "pack_request", "pack": OfficePack.id, "pins": table.digest, "origin": origin], timeout: 5)
                break
            } catch OwnerSocket.Failure.unavailable where attempt == 0 {
                return .failure(OfficeFailure(error: "assistant_not_running", cause: "assistant_not_running",
                                              detail: "no running Briglia answered, and conversions never download",
                                              next: ["briglia toolchain install \(OfficePack.id)"]))
            } catch OwnerSocket.Failure.nack(_) {
                return .failure(OfficeFailure(error: "engine_unavailable", cause: "release_mismatch",
                                              detail: "the running Briglia does not know tool packs (it was updated and not restarted)",
                                              next: ["restart Briglia (send /restart)", "briglia toolchain install \(OfficePack.id)"]))
            } catch {
                continue
            }
        }
        guard let reply else {
            return .failure(OfficeFailure(error: "engine_unavailable", cause: "owner_reply_lost",
                                          detail: "the running Briglia did not confirm the request (asked twice)",
                                          next: ["briglia toolchain install \(OfficePack.id)", "then run the same command again"]))
        }
        guard let a = PackOwner.Answer.decode(reply) else {
            return .failure(OfficeFailure(error: "engine_unavailable", cause: "store_error", detail: "the running Briglia gave an unreadable answer"))
        }
        switch a.state {
        case .ready: return .ready
        case .installing: return .failure(installing(a))
        case .failed, .releaseMismatch, .unsupported, .notInstalled:
            let rep = a.report
            return .failure(OfficeFailure(error: "engine_unavailable", cause: rep?.cause.rawValue ?? a.state.rawValue, detail: rep?.details["reason"],
                                          userAction: rep?.userAction, next: rep?.nextActions ?? [], report: rep))
        }
    }

    // MARK: macOS

    #if os(macOS)
    static func resolveMac(origin: String, mayAsk: Bool = true) -> Resolution {
        var det = MacAppDetector.detect(.libreoffice)
        if det.selected == nil {
            guard mayAsk else { return .unavailable(releaseMismatch) }
            let installing = MacAppStatus.installing(.libreoffice)
            var answer: PostOutcome?
            if installing == nil { answer = postInstall(reason: origin == "launcher" ? "soffice" : "convert") }
            if answer == .ready {
                // Installed meanwhile (plan §35.3, review r1): detect again
                // and go on with the conversion.
                MacAppDetector.invalidate(.libreoffice)
                det = MacAppDetector.detect(.libreoffice)
            }
            if det.selected == nil {
                return .unavailable(requestInstall(reason: origin == "launcher" ? "soffice" : "convert", installing: installing,
                                                   post: { _ in answer ?? .noAssistant }))
            }
        }
        guard let app = det.selected else { return .unavailable(releaseMismatch) }
        // A verified app (installed by the user, too) ends an earlier
        // failure of this pin (review r2).
        if MacAppOutcome.hasRecord(.libreoffice, source: MacAppSource.compiled(.libreoffice)) { MacAppOutcome.clearIfFree(.libreoffice) }
        var leases: [PackUseLease] = []
        var fontsDir: String?
        var fontsKey = "system"
        if case .admitted(let lease) = PackStore.admit("fonts", table: PackPinTable.compiled), let d = lease.paths["fonts"], let s = lease.selections["fonts"] {
            leases.append(lease)
            fontsDir = d
            fontsKey = "\(s.gen.digest.prefix(16))-g\(s.gen.generation)"
        }
        let identity = "\(app.executable)|\(app.version)|\(app.cdhash)"
        return .ready(OfficeEngine(executable: app.executable, version: app.version, source: "app", identity: identity, env: [:],
                                   fontsDir: fontsDir, fontsKey: fontsKey,
                                   verify: { pid in
                                       let v = MacCodeCheck.validateRunning(pid: pid, requirement: app.requirement, cdhash: app.cdhash)
                                       if !v.ok { MacAppDetector.invalidate(.libreoffice) }
                                       return v.ok ? nil : v.message
                                   },
                                   needsLaunchCheck: !OfficeRecords.hasLaunched(identity), leases: leases))
    }
    #endif

    /// The assistant's structured answer to an install request (§32.12,
    /// plan §35.3): ready, accepted (started or joined), failed with the
    /// stored report, or nobody answered / an assistant from before §35.
    enum PostOutcome: Equatable {
        case ready, started, installing
        case failed(PackFailureReport?, retryAfter: String?, error: String?)
        case legacyStarted
        case noAssistant
    }

    /// `macapp_request` over the profile's socket (§30 item 8), `v: 2`.
    static func postInstall(reason: String) -> PostOutcome {
        do {
            let reply = try OwnerSocket.request(["type": "macapp_request", "app": "libreoffice", "reason": reason, "v": 2], timeout: 5)
            return decodePost(reply)
        } catch OwnerSocket.Failure.unavailable {
            return .noAssistant
        } catch OwnerSocket.Failure.nack(let m) {
            return .failed(nil, retryAfter: nil, error: "the running Briglia does not take install requests (\(m)); restart it")
        } catch {
            return .noAssistant
        }
    }

    static func decodePost(_ reply: [String: Any]) -> PostOutcome {
        let state = reply["state"] as? String
        guard (reply["v"] as? Int) == 2 else {
            return state == "started" ? .legacyStarted : .failed(nil, retryAfter: nil, error: (reply["error"] as? String) ?? state ?? "no answer")
        }
        switch state {
        case "ready": return .ready
        case "started": return .started
        case "installing": return .installing
        default:
            var rep: PackFailureReport?
            if let j = reply["report"], let d = try? JSONSerialization.data(withJSONObject: j) { rep = try? JSONDecoder().decode(PackFailureReport.self, from: d) }
            return .failed(rep, retryAfter: reply["retry_after"] as? String, error: reply["error"] as? String)
        }
    }

    /// 0.2.76 (follow-up 6): the plain-language line `/status` and doctor
    /// print for a failed LibreOffice install (`MacAppOutcome.statusLine`,
    /// without its sign): the reason, then what to do and, while it cools
    /// down, when Briglia tries again.
    static func installFailedLine(_ rep: PackFailureReport, retryAfter: String?) -> String {
        let why = rep.details["reason"] ?? rep.cause.rawValue
        guard let retryAfter else {
            return "LibreOffice could not be installed: \(why) — \(rep.userAction ?? "run `briglia toolchain retry libreoffice`")"
        }
        return "LibreOffice could not be installed: \(why) — " + (rep.userAction.map { "\($0) " } ?? "") + "Briglia tries again after \(localTime(retryAfter))."
    }

    /// The local time of an ISO-8601 instant, for `next`.
    static func localTime(_ iso: String) -> String {
        guard let d = ISO8601DateFormatter().date(from: iso) else { return iso }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    /// Plan §35.3 item 2: `engine_installing` only for a live install or one
    /// the assistant accepted now; a stored failure answers with its cause.
    /// `installing`: the live install's phase (the install lock is held).
    static func requestInstall(reason: String, installing: String?, post: (String) -> PostOutcome) -> OfficeFailure {
        if let phase = installing {
            return OfficeFailure(error: "engine_installing", detail: "Briglia is installing LibreOffice (\(phase))",
                                 next: ["run the same command again in a minute"], progress: phase)
        }
        switch post(reason) {
        case .ready:
            // The assistant reports a verified app this process cannot use.
            return OfficeFailure(error: "engine_unavailable", cause: "not_ready_after_ready",
                                 detail: "the running Briglia reported LibreOffice installed, but it could not be used here",
                                 next: ["briglia toolchain status libreoffice", "then run the same command again"])
        case .started, .installing:
            return OfficeFailure(error: "engine_installing", detail: "LibreOffice is not installed; Briglia is installing the official app now (about a minute)",
                                 next: ["run the same command again in a minute"], progress: "starting")
        case .legacyStarted:
            return OfficeFailure(error: "engine_unavailable", cause: "release_mismatch",
                                 detail: "the running Briglia was started before this version and cannot report the install's outcome",
                                 next: ["restart Briglia (send /restart)", "then run the same command again"])
        case .failed(let rep, let retryAfter, let error):
            guard let rep else {
                return OfficeFailure(error: "engine_unavailable", cause: "install_request_failed", detail: "LibreOffice is not installed: \(error ?? "unknown")",
                                     next: ["briglia toolchain install libreoffice"])
            }
            var next = rep.nextActions
            if let retryAfter {
                next = ["run the same command again after \(localTime(retryAfter))"]
            } else if next.isEmpty {
                next = ["briglia toolchain retry libreoffice"]
            }
            var f = OfficeFailure(error: "engine_unavailable", cause: rep.cause.rawValue,
                                  detail: installFailedLine(rep, retryAfter: retryAfter),
                                  userAction: rep.userAction, next: next, report: rep)
            f.retryAfter = retryAfter
            return f
        case .noAssistant:
            return OfficeFailure(error: "assistant_not_running", cause: "assistant_not_running",
                                 detail: "LibreOffice is not installed and no running Briglia answered the install request",
                                 next: ["briglia toolchain install libreoffice"])
        }
    }
}

/// Per-profile records: first-launch checks and self-test passes (§32.5).
enum OfficeRecords {
    static var dir: URL { RuntimePaths.dataRoot.appendingPathComponent("office", isDirectory: true) }
    static var launched: URL { dir.appendingPathComponent("launched.json") }
    static var selfTests: URL { dir.appendingPathComponent("selftest.json") }
    static var last: URL { dir.appendingPathComponent("last.json") }

    struct Keys: Codable { var entries: [String] }

    static func contains(_ url: URL, _ key: String) -> Bool {
        guard let d = FileManager.default.contents(atPath: url.path), let k = try? JSONDecoder().decode(Keys.self, from: d) else { return false }
        return k.entries.contains(key)
    }

    static func add(_ url: URL, _ key: String) {
        var k = (FileManager.default.contents(atPath: url.path).flatMap { try? JSONDecoder().decode(Keys.self, from: $0) }) ?? Keys(entries: [])
        guard !k.entries.contains(key) else { return }
        k.entries = Array((k.entries + [key]).suffix(32))
        try? PrivateStorage.ensureDirectory(dir)
        if let d = try? JSONEncoder().encode(k) { _ = try? PrivateStorage.writeAtomically(d, to: url, mode: 0o600) }
    }

    static func hasLaunched(_ identity: String) -> Bool { contains(launched, identity) }
    static func recordLaunch(_ identity: String) { add(launched, identity) }
    /// v2: the Inter check now needs an embedded font stream (Codex
    /// implementation review r5), so a v1 pass no longer counts.
    static let selfTestVersion = "v2"
    static func selfTestKey(_ e: OfficeEngine) -> String { "\(e.identity)|fonts:\(e.fontsKey)|\(selfTestVersion)" }
    static func passed(_ e: OfficeEngine) -> Bool { contains(selfTests, selfTestKey(e)) }
    static func recordPass(_ e: OfficeEngine) { add(selfTests, selfTestKey(e)) }
}
