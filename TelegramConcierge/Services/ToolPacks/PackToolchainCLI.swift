import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - `briglia-toolchain` and `briglia toolchain <verb> <pack>` (plan §7.2)
//
//   status [pack] [--json] | install <pack> | wait <pack> [--timeout N]
//   | fix <pack> | retry <pack> | remove <pack> [--old]
//
// Pack IDs only: never a URL, a hash or a file. `install` and `retry` ask
// the profile's running assistant first and create a foreground owner with
// this program's own pins when none answers (§6.4). `wait` never downloads.
// `fix`, `remove` and the status run in this process against the shared
// store (its locks serialise them with every installer).

enum PackToolchainCLI {
    static let verbs: Set<String> = ["status", "install", "wait", "fix", "retry", "remove", "python-env"]
    static let defaultWait: TimeInterval = 100

    struct Output {
        var lines: [String] = []
        var code: Int32 = 0
    }

    /// `__pack-toolchain --profile <id> --pins <digest> -- <verb> …`, the
    /// `briglia-toolchain` launcher's entry (dispatched first in `main`).
    static func launcherMain(_ argv: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        setvbuf(stdout, nil, _IOLBF, 0)
        var profile: String?
        var i = 0
        while i < argv.count, argv[i] != "--" {
            guard i + 1 < argv.count else { break }
            if argv[i] == "--profile" { profile = argv[i + 1] }
            i += 2
        }
        guard i < argv.count, let profile, PackRun.selectProfile(profile) else {
            PackRun.printErr("briglia __pack-toolchain: usage: --profile <id> --pins <digest> -- <verb> [pack]")
            exit(PackRun.exitUsage)
        }
        exit(run(Array(argv[(i + 1)...]), table: PackPinTable.compiled, emit: { print($0) }))
    }

    static func usage() -> String {
        "usage: briglia-toolchain status [pack] [--json] | install <pack> | wait <pack> [--timeout N] | fix <pack> | retry <pack> | remove <pack> [--old]"
            + " | python-env [status | rebuild [--accept-missing]]"
    }

    /// Runs one verb; lines go to `emit` as they come (install progress).
    static func run(_ args: [String], table: PackPinTable, emit: @escaping (String) -> Void) -> Int32 {
        guard let verb = args.first, verbs.contains(verb) else { emit(usage()); return PackRun.exitUsage }
        if verb == "python-env" { return pythonEnv(Array(args.dropFirst()), table: table, emit: emit) }
        var pack: String?
        var json = false, old = false
        var timeout = defaultWait
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--json": json = true
            case "--old": old = true
            case "--timeout":
                guard i + 1 < args.count, let t = TimeInterval(args[i + 1]), t >= 0, t <= 3600 else { emit(usage()); return PackRun.exitUsage }
                timeout = t; i += 1
            default:
                guard pack == nil, !args[i].hasPrefix("-") else { emit(usage()); return PackRun.exitUsage }
                pack = args[i]
            }
            i += 1
        }
        if let p = pack, !PackPin.validID(p) {
            emit("briglia-toolchain takes pack IDs only (for example `ripgrep`); \(p) is not one.")
            return PackRun.exitUsage
        }
        if verb != "status", pack == nil { emit(usage()); return PackRun.exitUsage }
        switch verb {
        case "status":
            if json {
                if let d = try? JSONSerialization.data(withJSONObject: PackStatusText.json(table: table, owner: nil), options: [.sortedKeys]) {
                    emit(String(decoding: d, as: UTF8.self))
                }
                return 0
            }
            for l in PackStatusText.toolchainLines(table: table, pack: pack, owner: { ownerStatus($0, table: table) }) { emit(l) }
            return 0
        case "install", "retry": return install(pack!, retry: verb == "retry", table: table, emit: emit)
        case "wait": return wait(pack!, timeout: timeout, table: table, emit: emit)
        case "fix": return fix(pack!, table: table, emit: emit)
        default: return remove(pack!, old: old, table: table, emit: emit)
        }
    }

    // MARK: the user's Python environment (M2b)

    /// `python-env [status]` and `python-env rebuild [--accept-missing]`.
    static func pythonEnv(_ args: [String], table: PackPinTable, emit: @escaping (String) -> Void) -> Int32 {
        guard PythonPack.applies(table) else { emit("Briglia's Python is not available on this platform."); return 1 }
        switch args {
        case [], ["status"]:
            for l in PythonUserEnv.detailLines(table: table) { emit(l.trimmingCharacters(in: .whitespaces)) }
            return 0
        case ["rebuild"], ["rebuild", "--accept-missing"]:
            let accept = args.count == 2
            switch PythonUserEnv.rebuild(table: table, force: true, acceptMissing: accept, notify: { emit($0) }, log: { emit($0) }) {
            case .noEnv: emit("There is no Python environment yet: the first python3, pip or briglia-python run makes it."); return 0
            case .upToDate: emit("Your Python environment already runs on the selected Python."); return 0
            case .packNotReady: emit("Briglia's Python is not installed: `briglia-toolchain install python`."); return 1
            case .busy: emit("Your Python environment is being changed by another run; try again in a moment."); return PackRun.exitInstalling
            case .held: return 0
            case .rebuilt(let n): emit("Your Python environment now runs on the selected Python (\(n) package\(n == 1 ? "" : "s") reinstalled)."); return 0
            case .switchedWithout: return 0
            case .keptOld: return 1
            case .failed(let why): emit("Your Python environment could not be rebuilt: \(why)"); return 1
            }
        default:
            emit(usage()); return PackRun.exitUsage
        }
    }

    // MARK: talking to the assistant

    /// Progress of an install the assistant runs, read from the store while
    /// its supervisor works (no socket traffic); the assistant is asked only
    /// when nothing runs here (between dependencies, or for the outcome).
    static func observe(_ pack: String, table: PackPinTable) -> PackOwner.Answer? {
        if closureReady(pack, table: table) {
            if case .ready(let sel, _) = PackStore.isReady(pack, table: table), !sel.viaPrevious {
                return PackOwner.Answer(state: .ready, pack: pack, generation: sel.gen.generation)
            }
            if case .distroReady = PackStore.isReady(pack, table: table) { return PackOwner.Answer(state: .ready, pack: pack) }
        }
        for p in [pack] + PackOwner(table: table).closure(of: pack).subtracting([pack]).sorted() {
            if let lp = PackStatusText.localProgress(p, table: table) {
                return PackOwner.Answer(state: .installing, pack: pack, phase: p == pack ? lp.phase : "\(lp.phase) \(p)", percent: lp.percent)
            }
        }
        return ownerStatus(pack, table: table)
    }

    /// The pack and its whole dependsOn closure are ready (round-1 review,
    /// R3): what "installed" means for every completion answer.
    static func closureReady(_ pack: String, table: PackPinTable) -> Bool {
        guard PackStore.isReady(pack, table: table).isReady else { return false }
        if case .ok = PackStore.resolveClosure(pack, table: table) { return true }
        return false
    }

    static func ownerStatus(_ pack: String, table: PackPinTable) -> PackOwner.Answer? {
        guard let r = try? OwnerSocket.request(["type": "pack_status", "pack": pack, "pins": table.digest], timeout: 3) else { return nil }
        return PackOwner.Answer.decode(r)
    }

    static func describe(_ a: PackOwner.Answer, table: PackPinTable) -> String {
        let name = PackStatusText.name(a.pack, table)
        switch a.state {
        case .ready: return "✔ \(name) is ready."
        case .notInstalled: return "✖ \(name) is not installed and nothing is installing it: `briglia-toolchain install \(a.pack)`."
        case .installing:
            if a.phase == "waiting_for_network" { return "… \(name): waiting for a network that is not metered" }
            return "… installing \(name): \(a.percent ?? 0) % (\(a.phase ?? "starting"))\(a.etaSeconds.map { ", about \($0) s left" } ?? "")"
        default: return a.report?.json ?? "✖ \(name): \(a.state.rawValue)"
        }
    }

    // MARK: verbs

    static func install(_ pack: String, retry: Bool, table: PackPinTable, emit: @escaping (String) -> Void) -> Int32 {
        install(pack, retry: retry, table: table, emit: emit, answers: nil)
    }

    /// `install`, also handing every answer (installing with its phase and
    /// percent, then the final one) to `answers`: setup-api `packs.setup`.
    static func install(_ pack: String, retry: Bool, table: PackPinTable, emit: @escaping (String) -> Void,
                        answers: ((PackOwner.Answer) -> Void)?) -> Int32 {
        guard table.pin(pack) != nil else { emit("This Briglia has no pack called \(pack)."); return PackRun.exitFailure }
        var req: [String: Any] = ["type": "pack_request", "pack": pack, "pins": table.digest, "origin": "explicit"]
        if retry { req["retry_refusal"] = true }
        do {
            let reply = try OwnerSocket.request(req, timeout: 10)
            if let a = PackOwner.Answer.decode(reply), a.state != .releaseMismatch {
                return follow(a, table: table, emit: emit, next: { observe(pack, table: table) }, answers: answers)
            }
            emit("note: the running Briglia is another release; installing here, with this program's own pins.")
        } catch OwnerSocket.Failure.lost {
            emit("The running Briglia took the request but the answer was lost; `briglia-toolchain status \(pack)` shows its progress.")
            return PackRun.exitInstalling
        } catch {
            emit("note: no running Briglia answered; installing here (this window must stay open until it finishes).")
        }
        // The foreground owner (§6.4 path b): this program's own pins.
        let owner = PackOwner(table: table)
        owner.refusalSink = { emit("⚠️ \($0)") }
        let first = owner.request(pack, pins: table.digest, origin: .explicit, retryRefusal: retry)
        return follow(first, table: table, emit: emit, next: {
            _ = owner.waitForJob(pack, timeout: 2)
            return owner.status(pack)
        }, answers: answers)
    }

    /// Prints progress until a final answer.
    static func follow(_ first: PackOwner.Answer, table: PackPinTable, emit: (String) -> Void,
                       next: () -> PackOwner.Answer?, answers: ((PackOwner.Answer) -> Void)? = nil) -> Int32 {
        var a = first
        var last = ""
        var misses = 0
        while a.state == .installing {
            answers?(a)
            let line = describe(a, table: table)
            if line != last { emit(line); last = line }
            usleep(2_000_000)
            guard let n = next() else {
                misses += 1
                if misses >= 5 { emit("Lost contact with the running Briglia; `briglia-toolchain status \(a.pack)` shows its progress."); return PackRun.exitInstalling }
                continue
            }
            misses = 0
            a = n
        }
        answers?(a)
        emit(describe(a, table: table))
        return a.state == .ready ? 0 : PackRun.exitFailure
    }

    static func wait(_ pack: String, timeout: TimeInterval, table: PackPinTable, emit: (String) -> Void) -> Int32 {
        guard let pin = table.pin(pack) else { emit("This Briglia has no pack called \(pack)."); return PackRun.exitFailure }
        let end = Date().addingTimeInterval(timeout)
        var idle = 0
        var last = ""
        while true {
            switch PackStore.isReady(pack, table: table) {
            case .ready, .distroReady:
                if closureReady(pack, table: table) { emit("✔ \(pin.names["en"] ?? pack) is ready."); return 0 }
                if case .notReady(let dep, let dr) = PackStore.resolveClosure(pack, table: table),
                   let rep = PackRun.localReport(pack, missing: dep, dr) {
                    emit(rep.json); return PackRun.exitFailure
                }
                if case .failed(let rep) = PackStore.resolveClosure(pack, table: table) { emit(rep.json); return PackRun.exitFailure }
            case .notInstalled: break
            case .unsupported, .unknownPack, .distroMissing, .refused, .damaged:
                emit(PackStatusText.stateLine(pin, table: table)); return PackRun.exitFailure
            }
            if PackOwner(table: table).closure(of: pack).contains(where: { PackStatusText.localProgress($0, table: table) != nil }),
               let a = observe(pack, table: table), a.state == .installing {
                idle = 0
                let l = describe(a, table: table)
                if l != last { emit(l); last = l }
            } else if installRunning(pack, table: table) {
                idle = 0
            } else if let a = ownerStatus(pack, table: table) {
                if a.state == .failed { emit(describe(a, table: table)); return PackRun.exitFailure }
                if a.state == .installing { idle = 0; let l = describe(a, table: table); if l != last { emit(l); last = l } } else { idle += 1 }
            } else {
                idle += 1
            }
            // Nothing is installing it: waiting would never end.
            if idle >= 5 {
                emit("\(pin.names["en"] ?? pack) is not installed and nothing is installing it: `briglia-toolchain install \(pack)`.")
                return PackRun.exitInstalling
            }
            if Date() >= end {
                emit("Still installing after \(Int(timeout)) s: run `briglia-toolchain wait \(pack)` again.")
                return PackRun.exitInstalling
            }
            usleep(1_000_000)
        }
    }

    /// A live supervisor for the pack or any pack of its dependsOn closure.
    static func installRunning(_ pack: String, table: PackPinTable) -> Bool {
        guard let platform = table.platform else { return false }
        var seen = Set<String>(), todo = [pack]
        while let p = todo.popLast() {
            guard seen.insert(p).inserted, let pin = table.pin(p) else { continue }
            if let d = pin.digest(for: platform), PackCancel.liveAttempt(PackPinRef(pack: p, version: pin.version, digest: d)) != nil { return true }
            todo += pin.dependsOn
        }
        return false
    }

    static func fix(_ pack: String, table: PackPinTable, emit: @escaping (String) -> Void) -> Int32 {
        guard let pin = table.pin(pack), let platform = table.platform, pin.platform(platform)?.provider == .private else {
            emit("\(pack) is not a pack Briglia installs on this computer."); return PackRun.exitFailure
        }
        let before = PackStore.select(pin, platform: platform)
        emit("Checking every file of \(pin.names["en"] ?? pack) against its pinned fingerprint…")
        let r = PackInstaller.install(pack, table: table, repair: true, onProgress: { p in
            if p.phase == "download" { emit("… downloading: \(p.total > 0 ? Int(Double(p.bytes) / Double(p.total) * 100) : 0) %") }
        })
        PackRun.notifyOwner(["type": "pack_invalidate", "pack": pack])
        switch r.outcome {
        case .alreadyComplete:
            emit("✔ every file of g\(r.generation ?? 0) matches its pinned fingerprint; nothing to repair.")
            return 0
        case .installed:
            if let b = before, b.gen.generation != r.generation {
                emit("✔ repaired: installed g\(r.generation ?? 0); g\(b.gen.generation) is retired (it stays until `briglia-toolchain remove \(pack) --old`).")
            } else {
                emit("✔ installed g\(r.generation ?? 0).")
            }
            return 0
        case .failed, .cancelled:
            if let n = r.refusalNotice { emit("⚠️ \(n)") }
            emit(r.report?.json ?? "✖ the repair failed")
            return PackRun.exitFailure
        }
    }

    static func remove(_ pack: String, old: Bool, table: PackPinTable, emit: (String) -> Void) -> Int32 {
        // The assistant's jobs for this pack (or for packs that need it) are
        // cancelled first, also while they still wait (for a network, for a
        // dependency) and nothing is on disk yet (round-1 review, R2).
        var pending = false
        if !old {
            let c = cancelOwnerJobs(pack)
            if !c.cancelled.isEmpty { emit("· cancelled the running Briglia's install of \(c.cancelled.joined(separator: ", "))") }
            if !c.ended {
                // Not finished: never reported as a successful removal.
                pending = true
                emit(PackFailureReport.make(pack, step: .removal, cause: .cancel_pending,
                                            details: ["reason": "the running Briglia's install of \(c.cancelled.joined(separator: ", ")) has not stopped yet"],
                                            next: ["briglia-toolchain remove \(pack)", "briglia-toolchain status \(pack)"]).json)
            }
        }
        // The python pack's old versions include the retired venv of earlier
        // releases (§4.2 "Migration"); one that still serves is left alone.
        var legacyRemoved = false, legacyRefused = false
        if pack == PythonPack.id, PythonPack.applies(table) {
            switch PythonPack.removeRetiredLegacy() {
            case .removed(let b):
                legacyRemoved = true
                emit("✔ removed the Python environment of earlier releases (\(PackStatusText.mb(b)))")
            case .busyLease:
                legacyRefused = true
                emit("✖ " + PackFailureReport.make(pack, step: .removal, cause: .busy_in_use,
                                                    details: ["reason": "a running briglia-python still uses the Python environment of earlier releases"],
                                                    next: ["briglia-toolchain remove python --old"]).json)
            case .failed(let why):
                legacyRefused = true
                emit("✖ " + PackFailureReport.make(pack, step: .removal, cause: .store_error,
                                                    details: ["reason": "the Python environment of earlier releases could not be removed: \(why)"]).json)
            case .notRetired:
                emit("· left the Python environment of earlier releases: it serves briglia-python until the python pack is installed")
            case .absent:
                break
            }
        }
        // M2b: previous user Python environments go first, so their records no
        // longer keep the Python versions they ran on.
        if pack == PythonPack.id, PythonPack.applies(table) {
            let r = PythonUserEnv.removeOld()
            if r.busy {
                legacyRefused = true
                emit("✖ " + PackFailureReport.make(pack, step: .removal, cause: .busy_in_use,
                                                    details: ["reason": "your Python environment is being rebuilt; its previous environments were not looked at"],
                                                    next: ["briglia-toolchain remove python --old (again in a few minutes)"]).json)
            }
            for e in r.removed {
                legacyRemoved = true
                emit("✔ removed your previous Python environment \(e.id) (\(PackStatusText.mb(e.bytes)))")
            }
            for id in r.inUse {
                legacyRefused = true
                emit("✖ " + PackFailureReport.make(pack, step: .removal, cause: .busy_in_use,
                                                    details: ["reason": "a running program still uses your previous Python environment \(id)"],
                                                    next: ["briglia-toolchain remove python --old"]).json)
            }
        }
        guard RuntimeFS.kind(PackStorePaths.packDir(pack).path) == .directory else {
            if !pending && !legacyRemoved && !legacyRefused { emit("Nothing of \(pack) is installed.") }
            if legacyRefused { return PackRun.exitFailure }
            return pending ? PackRun.exitInstalling : 0
        }
        let res = PackStore.remove(pack, oldOnly: old, table: table)
        PackRun.notifyOwner(["type": "pack_invalidate", "pack": pack])
        for item in res.items {
            switch item.outcome {
            case .removed(let b): emit("✔ removed \(item.generation)\(b > 0 ? " (\(PackStatusText.mb(b)))" : "")")
            case .refused(let rep): emit("✖ \(item.generation): \(rep.json)")
            case .leftInPlace(let why): emit("· left \(item.generation): \(why)")
            }
        }
        if res.items.isEmpty && !legacyRemoved && !legacyRefused { emit(old ? "No old versions of \(pack) to remove." : "Nothing of \(pack) to remove.") }
        if res.freedBytes > 0 { emit("Freed \(PackStatusText.mb(res.freedBytes)).") }
        for v in res.dependentVenvs { emit("note: the virtual environment \(v) was based on a removed version and stops working; recreate it with `briglia-python -m venv`.") }
        for g in res.dependentGenerations { emit("note: \(g) was built with a removed version; `briglia-toolchain fix` reinstalls it.") }
        if res.refusedCount > 0 || legacyRefused { return PackRun.exitFailure }
        return pending ? PackRun.exitInstalling : 0
    }

    /// `pack_cancel` to the profile's assistant. Confirmed only by an answer
    /// that says the jobs ended (round-4 review): no assistant (nothing was
    /// sent) or one that does not know tool packs has nothing of its to
    /// cancel; a lost answer, a timeout or an answer without `ended` is an
    /// unconfirmed cancellation.
    static func cancelOwnerJobs(_ pack: String) -> (cancelled: [String], ended: Bool) {
        let r: [String: Any]
        do {
            r = try OwnerSocket.request(["type": "pack_cancel", "pack": pack], timeout: 30)
        } catch OwnerSocket.Failure.unavailable {
            return ([], true)
        } catch OwnerSocket.Failure.nack(_) {
            return ([], true)
        } catch {
            return (["(the running Briglia's answer was lost)"], false)
        }
        guard let ended = r["ended"] as? Bool else { return ((r["cancelled"] as? [String]) ?? [], false) }
        return ((r["cancelled"] as? [String]) ?? [], ended)
    }
}
