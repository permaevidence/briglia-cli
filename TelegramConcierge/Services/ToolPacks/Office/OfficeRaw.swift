import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - The `soffice` and `libreoffice` launchers (plan §32.6)
//
// `__pack-run libreoffice soffice …` never execs the engine: it resolves it
// (the pack on Linux, the official app on macOS), adds a fresh profile
// unless the caller names one, runs it as a recorded process group with the
// caller's stdio, and waits. Normal running time is unlimited; cancellation
// is bounded (the signal forwarded, KILL after 5 s, the group proven gone,
// then the admission released and the run folder removed).

enum OfficeRaw {
    static func hasOwnProfile(_ args: [String]) -> Bool {
        args.contains { $0.hasPrefix("-env:UserInstallation=") }
    }

    /// The engine's arguments: the run's profile first unless given.
    static func arguments(_ args: [String], profile: URL) -> [String] {
        hasOwnProfile(args) ? args : ["-env:UserInstallation=\(profile.absoluteString)"] + args
    }

    /// The launcher's exit status for how the leader ended.
    static func exitStatus(_ e: OfficeProcess.Result.End?) -> Int32 {
        switch e {
        case .exited(let c)?: return c
        case .signaled(let s)?: return 128 + s
        default: return 70
        }
    }

    static func report(_ f: OfficeFailure) -> PackFailureReport {
        if var r = f.report {
            // Plan §35.3: the stored report, plus when Briglia tries again.
            if let t = f.retryAfter { r.details["retry_after"] = t; r.nextActions = f.next }
            return r
        }
        let cause: PackFailureReport.Cause
        switch f.error {
        case "missing_system_libraries": cause = .missing_system_lib
        case "assistant_not_running": cause = .assistant_not_running
        case "user_app_needs_first_open": cause = .selftest_failed
        default: cause = PackFailureReport.Cause(rawValue: f.cause ?? "") ?? .store_error
        }
        var d: [String: String] = ["reason": f.detail ?? f.error]
        if let c = f.cause { d["cause"] = c }
        return .make(OfficePack.id, step: .dependency, cause: cause, details: d, userAction: f.userAction, next: f.next)
    }

    static func printFailure(_ f: OfficeFailure) -> Never {
        if f.error == "engine_installing" {
            var body: [String: Any] = ["state": "installing", "pack": OfficePack.id, "phase": f.progress ?? "starting",
                                       "name": "Office document conversion (LibreOffice)"]
            if !f.next.isEmpty { body["next"] = f.next }
            if let d = try? JSONSerialization.data(withJSONObject: ["briglia_pack_status": body], options: [.sortedKeys, .withoutEscapingSlashes]) {
                PackRun.printErr(String(decoding: d, as: UTF8.self))
            }
        } else {
            PackRun.printErr(report(f).json)
        }
        exit(f.launcherExit)
    }

    static func main(_ inv: PackRun.Invocation, sameRelease: Bool) -> Never {
        let cancel = OfficeCancel()
        cancel.installHandlers()
        let engine: OfficeEngine
        switch OfficeEngine.resolve(origin: "launcher", mayAsk: sameRelease) {
        case .unavailable(let f): printFailure(f)
        case .ready(let e): engine = e
        }
        if engine.needsLaunchCheck {
            if let f = OfficeConvert.launchCheck(engine, cancel: cancel) { engine.release(); printFailure(f) }
            OfficeRecords.recordLaunch(engine.identity)
        }
        let r = run(engine, args: inv.args, cancel: cancel)
        switch r {
        case .failed(let f): printFailure(f)
        case .ended(let status): exit(status)
        }
    }

    enum Ended: Equatable { case ended(Int32), failed(OfficeFailure) }

    /// One raw run with a resolved engine; releases the engine's admission
    /// only after the group is proven gone (§32.6, §32.12).
    static func run(_ engine: OfficeEngine, args: [String], cancel: OfficeCancel,
                    environment: [String: String] = ProcessInfo.processInfo.environment) -> Ended {
        let folder: OfficeRunFolder
        do { folder = try OfficeRunFolder.create() } catch {
            engine.release()
            return .failed(OfficeFailure(error: "engine_unavailable", cause: "run_folder", detail: "\(error)"))
        }
        if let fonts = engine.fontsDir {
            let user = folder.profile.appendingPathComponent("user", isDirectory: true)
            if mkdir(user.path, 0o700) == 0 { _ = symlink(fonts, user.appendingPathComponent("fonts").path) }
        }
        var env = environment
        for k in env.keys where k.hasPrefix("BRIGLIA_") { env.removeValue(forKey: k) }
        for (k, v) in engine.env { env[k] = v }
        for (k, v) in OfficeFonts.prepare(engine, run: folder) { env[k] = v }
        for (k, v) in OfficeConvert.bytecodeEnv(folder) { env[k] = v }
        let r = OfficeProcess.run(engine.executable, arguments(args, profile: folder.profile), env: env,
                                  cwd: FileManager.default.currentDirectoryPath, stdio: .inherit, deadline: nil, cancel: cancel,
                                  record: folder.recordEngine, verify: engine.verify)
        folder.remove(engineProvenGone: r.survivors.isEmpty)
        engine.release()
        switch r.end {
        case .notStarted(let why), .refused(let why):
            return .failed(OfficeFailure(error: "engine_unavailable", cause: "not_started", detail: why))
        default: break
        }
        if !r.survivors.isEmpty {
            PackRun.printErr("briglia: LibreOffice processes \(r.survivors.map { "\($0.pid)" }.joined(separator: ",")) could not be proven gone")
        }
        return .ended(exitStatus(r.leaderEnd))
    }
}
