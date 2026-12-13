import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - `briglia __pack-run` (plan §4.1 "Admission", §6.4, §6.5)
//
//   <binary> __pack-run <pack> <command> --profile <id> --pins <digest> -- args…
//
// Dispatched first in `main` (no profile bootstrap, no settings, no
// assistant start-up). It resolves the selection at each run, takes the
// `.use` admission locks of the pack and its dependsOn closure (inherited
// across exec), re-validates, and execs the member. When the pack is not
// ready it never downloads: it asks the profile's running assistant over its
// socket and exits 75 with the status JSON (`installing NN %`), or 69 with a
// failure report.

enum PackRun {
    static let exitInstalling: Int32 = 75     // EX_TEMPFAIL
    static let exitFailure: Int32 = 69        // EX_UNAVAILABLE
    static let exitUsage: Int32 = 64

    struct Invocation: Equatable {
        var pack: String
        var command: String
        var profile: String
        var pins: String
        var args: [String]
    }

    /// `<pack> <command> --profile <id> --pins <digest> -- args…`
    static func parse(_ argv: [String]) -> Invocation? {
        guard argv.count >= 2 else { return nil }
        var profile: String?, pins: String?
        var i = 2
        while i < argv.count, argv[i] != "--" {
            guard i + 1 < argv.count else { return nil }
            switch argv[i] {
            case "--profile": profile = argv[i + 1]
            case "--pins": pins = argv[i + 1]
            default: return nil
            }
            i += 2
        }
        guard i < argv.count, let profile, let pins else { return nil }
        return Invocation(pack: argv[0], command: argv[1], profile: profile, pins: pins, args: Array(argv[(i + 1)...]))
    }

    /// Selects the launcher's profile before anything reads a storage path
    /// (the socket path and the store root follow the profile).
    static func selectProfile(_ name: String) -> Bool {
        guard name == AssistantProfile.defaultName || (AssistantProfile.isValidName(name) && !AssistantProfile.reservedNames.contains(name)) else {
            return false
        }
        AssistantProfile.select(name)
        return true
    }

    static func printErr(_ s: String) {
        FileHandle.standardError.write(Data((s.hasSuffix("\n") ? s : s + "\n").utf8))
    }

    static func fail(_ r: PackFailureReport) -> Never {
        printErr(r.json)
        exit(exitFailure)
    }

    static func main(_ argv: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        guard let inv = parse(argv) else {
            printErr("briglia __pack-run: usage: <pack> <command> --profile <id> --pins <digest> -- args")
            exit(exitUsage)
        }
        guard selectProfile(inv.profile) else {
            fail(.make(inv.pack, step: .admission, cause: .store_error, details: ["reason": "the launcher names an invalid profile \(inv.profile)"]))
        }
        // M2b: an activated project venv wins over Briglia's python3/pip
        // (VIRTUAL_ENV is the user's; it is never set or replaced here).
        if inv.pack == PythonPack.id, PythonUserEnv.aliases.contains(inv.command) {
            switch PythonUserEnv.activatedVenvProgram(inv.command, args: inv.args) {
            case .none: break
            case .run(let launch):
                var cargs: [UnsafeMutablePointer<CChar>?] = launch.map { strdup($0) }
                cargs.append(nil)
                execv(launch[0], cargs)
                #if os(macOS)
                fallthrough
                #endif
            case .unavailable:
                printErr("\(inv.command): cannot run the activated project environment. Repair or deactivate VIRTUAL_ENV before retrying.")
                exit(exitFailure)
            }
        }
        let table = PackPinTable.compiled
        // LibreOffice (plan §32.6): never an exec; the pack on Linux, the
        // official app on macOS, a throw-away profile, the group waited for.
        if inv.pack == OfficePack.id, OfficePack.commands.contains(inv.command) {
            OfficeRaw.main(inv, sameRelease: inv.pins == table.digest)
        }
        // A launcher written by another release of the binary at this path:
        // this binary still runs only its own pins (it is what a fresh
        // launcher would run), but never asks for an install on the old
        // release's behalf.
        let sameRelease = inv.pins == table.digest
        // python3, python, pip and pip3 are the python pack's briglia-python
        // command running the user's environment (M2b).
        let cmdName = inv.pack == PythonPack.id && PythonUserEnv.aliases.contains(inv.command) ? PythonPack.command : inv.command
        guard let platform = table.platform, let pin = table.pin(inv.pack), let pp = pin.platform(platform),
              let cmd = pp.commands.first(where: { $0.name == cmdName }) else {
            fail(.make(inv.pack, step: .admission, cause: sameRelease ? .store_error : .release_mismatch,
                       details: ["reason": "this Briglia has no command \(inv.command) in pack \(inv.pack)"],
                       next: ["restart Briglia (it rewrites its launchers)", "briglia-toolchain status"]))
        }
        for round in 0..<2 {
            switch PackStore.admit(inv.pack, table: table, inheritable: true) {
            case .admitted(let lease):
                exec(inv, cmd: cmd, lease: lease, pp: pp, ownDigest: pin.digest(for: platform) ?? "")
            case .failed(let rep):
                notifyOwner(["type": "pack_invalidate", "pack": inv.pack])
                fail(rep)
            case .notReady(let p, let r):
                if round == 1 { break }
                // §9 item 3: until the python pack is complete, the
                // profile's venv of earlier releases keeps serving
                // briglia-python; the assistant is asked to install the pack.
                if inv.pack == PythonPack.id, sameRelease, inv.command == PythonPack.command { legacyBridge(inv) }
                // Until Briglia's Python is installed, python3/pip are this
                // computer's own (as before the pack existed), when it has them.
                if inv.pack == PythonPack.id, PythonUserEnv.aliases.contains(inv.command) { systemFallback(inv) }
                // Answers that need no assistant: reported here.
                if let rep = localReport(inv.pack, missing: p, r) { fail(rep) }
                guard sameRelease else {
                    fail(.make(inv.pack, step: .download, cause: .release_mismatch,
                               details: ["reason": "this launcher was written by another Briglia release than the one now installed"],
                               next: ["restart Briglia (send /restart)", "briglia toolchain install \(inv.pack)"]))
                }
                if askOwner(inv, table: table) { continue }     // ready meanwhile: admit again
            }
        }
        printStatus(PackOwner.Answer(state: .installing, pack: inv.pack, phase: "starting"))
        exit(exitInstalling)
    }

    /// A not-ready state the launcher reports itself (an install would not
    /// help, or it needs a person): nil when the assistant should install.
    static func localReport(_ pack: String, missing p: String, _ r: PackReadiness) -> PackFailureReport? {
        switch r {
        case .notInstalled:
            return nil
        case .ready, .distroReady:
            return nil                // raced with a publication: admit again
        case .unsupported, .unknownPack:
            return .make(pack, step: .dependency, cause: .store_error, details: ["reason": "\(p) is not available on this platform"])
        case .distroMissing(let tools):
            return .distroMissing(pack, tools: tools, statusOf: p)
        case .refused(let ref):
            return .make(pack, ref: ref, step: .refused, cause: .hash_mismatch_repeated,
                         details: ["reason": "a download of \(p) did not match its fingerprint twice"],
                         userAction: "Briglia refused this download twice. Check the network, then run `briglia-toolchain retry \(p)`.",
                         next: ["briglia-toolchain retry \(p)"])
        case .damaged(let sel, let why):
            return .make(pack, ref: sel.gen.pin, step: .unpack, cause: .store_error,
                         details: ["reason": "the installed version of \(p) is damaged: \(why)", "generation": "g\(sel.gen.generation)"],
                         next: ["briglia-toolchain fix \(p)"])
        }
    }

    /// Asks the profile's assistant; returns true when it says the pack is
    /// ready (the caller admits again), otherwise exits.
    static func askOwner(_ inv: Invocation, table: PackPinTable) -> Bool {
        let reply: [String: Any]
        do {
            reply = try OwnerSocket.request(["type": "pack_request", "pack": inv.pack, "pins": table.digest, "origin": "launcher"], timeout: 5)
        } catch OwnerSocket.Failure.unavailable {
            fail(.make(inv.pack, step: .download, cause: .assistant_not_running,
                       details: ["reason": "no running Briglia answered on this profile's socket, and launchers never download"],
                       next: ["start Briglia", "briglia toolchain install \(inv.pack)"]))
        } catch OwnerSocket.Failure.nack(_) {
            // An assistant from before tool packs: it cannot install them.
            fail(.make(inv.pack, step: .download, cause: .release_mismatch,
                       details: ["reason": "the running Briglia does not know tool packs (it was updated and not restarted)"],
                       next: ["restart Briglia (send /restart)", "briglia toolchain install \(inv.pack)"]))
        } catch {
            printStatus(PackOwner.Answer(state: .installing, pack: inv.pack, phase: "unknown"))
            exit(exitInstalling)
        }
        guard let a = PackOwner.Answer.decode(reply) else {
            fail(.make(inv.pack, step: .download, cause: .store_error, details: ["reason": "the running Briglia gave an unreadable answer"]))
        }
        switch a.state {
        case .ready: return true
        case .installing:
            printStatus(a)
            exit(exitInstalling)
        case .failed, .releaseMismatch, .unsupported, .notInstalled:
            fail(a.report ?? .make(inv.pack, step: .download, cause: .store_error, details: ["reason": a.state.rawValue]))
        }
    }

    static func printStatus(_ a: PackOwner.Answer) {
        var body = a.json
        body["name"] = PackPinTable.compiled.pin(a.pack)?.names["en"] ?? a.pack
        let o: [String: Any] = ["briglia_pack_status": body]
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) {
            printErr(String(decoding: d, as: UTF8.self))
        }
    }

    /// The legacy venv serves this run (pack not complete, venv not retired,
    /// receipt verified, lease taken); the assistant is asked, in the
    /// background, to install the pack. Returns only when the venv cannot run.
    static func legacyBridge(_ inv: Invocation) {
        guard PythonPack.legacyBridgeAllowed(), case .run(let python) = PythonRuntime.execDecisionLeased() else { return }
        _ = try? OwnerSocket.request(["type": "pack_request", "pack": inv.pack, "pins": PackPinTable.compiled.digest,
                                      "origin": "background"], timeout: 1)
        var cargs: [UnsafeMutablePointer<CChar>?] = ([python] + inv.args).map { strdup($0) }
        cargs.append(nil)
        execv(python, cargs)
    }

    /// The next `python3`/`pip`… on PATH after Briglia's own folders (a real
    /// program, never a Briglia script); returns only when there is none.
    static func systemFallback(_ inv: Invocation) {
        // Development builds (selftests, planted bugs) never reach the
        // computer's own python3/pip unless a test asks for it with its own
        // fake on PATH: no test may install into a system or Homebrew Python.
        if PackSeams.isDev, PackSeams.env("BRIGLIA_PACK_TEST_SYSTEM_FALLBACK") != "1" { return }
        let own = Set([RuntimePaths.binDir.path, RuntimePaths.fallbackBinDir.path, PythonUserEnv.currentBin.path])
        let path = getenv("PATH").map { String(cString: $0) } ?? "/usr/bin:/bin"
        let pip = PythonUserEnv.isPip(inv.command)
        for d in path.split(separator: ":").map(String.init) where !d.isEmpty && !own.contains(d) {
            let candidate = d + "/" + inv.command
            guard access(candidate, X_OK) == 0, let tool = PackCLT.resolved(candidate),
                  PackLaunchers.header(of: tool) == nil else { continue }
            if let launch = PackCLT.pythonFallback(tool, pip: pip, args: inv.args) {
                var cargs: [UnsafeMutablePointer<CChar>?] = launch.map { strdup($0) }
                cargs.append(nil)
                execv(launch[0], cargs)
            }
            #if os(macOS)
            // Once PATH selects a real pip, neither validation nor exec
            // failure authorizes changing a different installation.
            if pip {
                printErr("\(inv.command): cannot run \(candidate)")
                exit(exitFailure)
            }
            #endif
        }
    }

    /// Best effort, short: the assistant drops its cached readiness.
    static func notifyOwner(_ object: [String: Any]) {
        _ = try? OwnerSocket.request(object, timeout: 1)
    }

    /// The member must be a listed regular file of the admitted generation;
    /// `env` is the recipe's (`{gen:<pack>}` names an admitted generation).
    static func exec(_ inv: Invocation, cmd: PackCommand, lease: PackUseLease, pp: PackPlatformPin, ownDigest: String) -> Never {
        guard let dir = lease.paths[inv.pack], let sel = lease.selections[inv.pack] else {
            fail(.make(inv.pack, step: .admission, cause: .store_error, details: ["reason": "the admitted closure does not contain the pack"]))
        }
        // The member is a listed regular file of the admitted generation; for
        // a pack whose members are recorded at install (python) that list is
        // the launcher commands' files, so the check never decodes ~16 000
        // recorded members on every run (toolchain M2).
        let members = PackStore.readinessMembers(sel, pp, ownDigest: ownDigest)
        guard PackStore.safeRelative(cmd.member), members.contains(where: { $0.path == cmd.member && $0.type == .file }),
              PackStore.memberProblem(dir: dir, members: [PackMember(path: cmd.member, type: .file)]) == nil else {
            fail(.make(inv.pack, ref: sel.gen.pin, step: .admission, cause: .store_error,
                       details: ["reason": "\(cmd.member) is not a file of the selected version", "generation": "g\(sel.gen.generation)"],
                       next: ["briglia-toolchain fix \(inv.pack)"]))
        }
        var path = dir + "/" + cmd.member
        func substituted(_ v: String) -> String {
            var value = v
            for (p, d) in lease.paths { value = value.replacingOccurrences(of: "{gen:\(p)}", with: d) }
            return value
        }
        for (k, v) in cmd.env { setenv(k, substituted(v), 1) }
        // "Unset" includes set-but-empty (an empty SSL_CERT_FILE names no bundle).
        for (k, v) in cmd.envDefault where getenv(k).map({ String(cString: $0).isEmpty }) ?? true { setenv(k, substituted(v), 1) }
        // `briglia-python -m venv DIR…` (§4.2): the venv is recorded BEFORE
        // it is made, with the generation it is based on, so that version is
        // never classified old while the venv exists. A record whose folder
        // never appears is ignored by the classification.
        // M2b: python3/python/pip/pip3/briglia-python run the user's
        // environment (made on first use); Briglia's own skill scripts run
        // the bare pack, so a package the user installed cannot break them.
        var args = inv.args
        var venvBase = sel.gen
        var held: [AnyObject] = []
        if inv.pack == PythonPack.id, PythonUserEnv.runsUserEnv(inv.command) {
            let pip = PythonUserEnv.isPip(inv.command)
            let changes = PythonUserEnv.changesPackages(inv.command, inv.args)
            if pip { args = ["-m", "pip"] + args }
            if pip || !PythonUserEnv.isBrigliaSkillRun(inv.args) {
                switch PythonUserEnv.target(selected: sel.gen, selectedDir: dir, pip: changes) {
                case .env(let env, let locks):
                    path = env.python
                    venvBase = env.info.base
                    held = locks
                    setenv("PIP_DISABLE_PIP_VERSION_CHECK", "1", 1)
                    if getenv("PIP_DEFAULT_TIMEOUT").map({ String(cString: $0).isEmpty }) ?? true { setenv("PIP_DEFAULT_TIMEOUT", "15", 1) }
                case .unavailable(let why):
                    if changes {
                        printErr("pip: \(why).")
                        exit(exitInstalling)
                    }
                    printErr("note: \(why); this run uses Briglia's Python without the packages you installed.")
                }
            }
        }
        if inv.pack == PythonPack.id, let dirs = PythonPack.venvTargets(args) {
            for d in dirs {
                do { try PackStore.recordDerivedEnvironment(path: PythonPack.absolute(d), base: venvBase) } catch {
                    fail(.make(inv.pack, ref: sel.gen.pin, step: .admission, cause: .store_error,
                               details: ["reason": "could not record the virtual environment \(d) (\(error)); nothing was created"]))
                }
            }
        }
        var cargs: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) }
        cargs.append(nil)
        withExtendedLifetime(held) { _ = execv(path, cargs) }
        let e = String(cString: strerror(errno))
        fail(.make(inv.pack, ref: sel.gen.pin, step: .admission, cause: .store_error, details: ["reason": "could not start \(cmd.member): \(e)"]))
    }
}
