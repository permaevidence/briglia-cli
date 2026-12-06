import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M2b: the user's Python environment (owner msg 9152/9153)
//
// The fake interpreter of M2 makes venvs (`-m venv … DIR`: pyvenv.cfg and a
// bin/python link to itself) and, run from a venv, `-m pip install` writes
// `*.dist-info` into that venv (`nowheel*` fails like a package without a
// wheel). Every run prints `prefix=<folder it runs from>`: the generation's
// `python/` folder for the bare pack, the venv for the user's environment.

extension PacksHarness {
    func runM2b() {
        runM2bUnits()
        runM2bLaunchers()
        runM2bRebuild()
        runM2bSystemPython()
        runM2bChanges()
        runM2bLate()
        runM2bSources()
        runM2bFallback()
    }

    /// Before the pack is installed, python3/pip are the computer's own; in a
    /// development build only with the test switch, so no test can reach a
    /// real system or Homebrew Python (coordinator rule 2026-12-05).
    func runM2bFallback() {
        run("m2b python env fallback") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])                                   // not installed
                let sys = group.appendingPathComponent("sysbin", isDirectory: true)
                try FileManager.default.createDirectory(at: sys, withIntermediateDirectories: true)
                for n in ["python3", "pip"] {
                    try Data("#!/bin/sh\necho \"fake-system-\(n) $*\"\n".utf8).write(to: sys.appendingPathComponent(n))
                    chmod(sys.appendingPathComponent(n).path, 0o755)
                }
                let path = sys.path + ":/usr/bin:/bin"
                let py = try launcher(PythonPack.id, "python3")
                let pip = try launcher(PythonPack.id, "pip")
                let off = try runTool(py, ["x"], env: ["PATH": path])
                let offPip = try runTool(pip, ["install", "y"], env: ["PATH": path])
                let on = try runTool(py, ["x"], env: ["PATH": path, "BRIGLIA_PACK_TEST_SYSTEM_FALLBACK": "1"])
                check("TV62", "until the pack is installed python3 is the computer's own (with the test switch, a fake); a development build without it never runs a system python3 or pip",
                      !off.out.contains("fake-system") && !offPip.out.contains("fake-system") && off.status != 0 && offPip.status != 0
                      && on.out.contains("fake-system-python3 x"), off.out + off.err + offPip.out + on.out + on.err)
            }
        }
    }

    func distInfo(_ env: URL?, _ name: String, _ version: String, direct: String? = nil) throws {
        guard let env, let sp = PythonUserEnv.sitePackages(env) else { throw PackStoreError("no site-packages in \(String(describing: env))") }
        let d = sp.appendingPathComponent("\(name)-\(version).dist-info", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("Name: \(name)\nVersion: \(version)\n\n".utf8).write(to: d.appendingPathComponent("METADATA"))
        if let direct { try Data(direct.utf8).write(to: d.appendingPathComponent("direct_url.json")) }
    }

    /// Round 3: validation of successful reinstalls (R1), late changes across
    /// several switches (R2), back to an earlier version (R3), removal of an
    /// editable install (R4).
    func runM2bSources() {
        run("m2b python env sources") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let child = group.appendingPathComponent("briglia")
                let pip = try launcher(PythonPack.id, "pip")
                _ = try runTool(pip, ["install", "foo==1.2", "app==1.0"])
                // R1: the new base breaks app's requirement; the reinstall itself succeeds.
                var fx2 = try pythonPin(server: s, extraInterp: [.file("python/dep-2", "dep 2\n")])
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                var notices: [String] = []
                let k = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { notices.append($0) }) }
                check("TV53", "a reinstall that succeeds but leaves a dependency the new Python breaks is not a success (pip check, compared with before)",
                      k == .keptOld(failed: ["app==1.0"]) && notices.count == 1 && notices.first?.contains("app") == true, "\(k) \(notices)")
                // Without app, the move succeeds: e1 → e2.
                let e1 = withDataRoot(child) { PythonUserEnv.current() }
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("app-1.0.dist-info")) }
                let r2 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                let e2 = withDataRoot(child) { PythonUserEnv.current() }
                // A change finishes in e1 after the switch, and nothing reconciles before the next move.
                try distInfo(e1?.dir, "late", "2.0")
                var fx3 = try pythonPin(server: s, extraInterp: [.file("python/dep-2", "dep 2\n")])
                fx3.pin.version = "3.14.12"
                use([fx3.pin])
                _ = try install(PythonPack.id)
                let r3 = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                let e3 = withDataRoot(child) { PythonUserEnv.current() }
                let late = withDataRoot(child) { PythonUserEnv.syncLate() }
                let l3 = e3.map { PythonUserEnv.userLayer($0.dir) } ?? []
                let src3 = withDataRoot(child) { e3.flatMap { PythonUserEnv.envState($0.id)?.sources } }
                check("TV54", "a change finished in an older environment after one switch is still applied after the next one (states carried over)",
                      r2 == .rebuilt(reinstalled: 1) && r3 == .rebuilt(reinstalled: 1) && src3?[e1?.id ?? "-"] != nil
                      && src3?[e2?.id ?? "-"] != nil && late == .applied(["late==2.0"]) && l3 == ["foo==1.2", "late==2.0"],
                      "\(r2) \(r3) \(late) \(l3) \(String(describing: src3))")
                // R3: back to the earlier version there is a change too.
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("late-2.0.dist-info")) }
                try distInfo(e1?.dir, "late", "1.0")
                let back = withDataRoot(child) { PythonUserEnv.syncLate() }
                let l3b = e3.map { PythonUserEnv.userLayer($0.dir) } ?? []
                // A full cycle 1 → 2 → 1: both later changes are applied (round 4 note).
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("late-1.0.dist-info")) }
                try distInfo(e1?.dir, "late", "2.0")
                let up = withDataRoot(child) { PythonUserEnv.syncLate() }
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("late-2.0.dist-info")) }
                try distInfo(e1?.dir, "late", "1.0")
                let down = withDataRoot(child) { PythonUserEnv.syncLate() }
                let l3d = e3.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV55", "a later change back to an earlier version is applied too, also around a full 1→2→1 cycle (per-project state)",
                      back == .applied(["late==1.0"]) && l3b == ["foo==1.2", "late==1.0"] && up == .applied(["late==2.0"])
                      && down == .applied(["late==1.0"]) && l3d == ["foo==1.2", "late==1.0"], "\(back) \(up) \(down) \(l3d)")
                // R4: an editable install removed in the older environment is removed here by its name.
                let editable = #"{"url":"file:///w/edpkg","dir_info":{"editable":true}}"#
                try distInfo(e1?.dir, "edpkg", "0.1", direct: editable)
                try distInfo(e3?.dir, "edpkg", "0.1", direct: editable)
                if let e = withDataRoot(child, { PythonUserEnv.current() }), let id = e1?.id, var st = withDataRoot(child, { PythonUserEnv.envState(e.id) }) {
                    st.sources?[id]?["edpkg"] = "-e file:///w/edpkg"
                    try withDataRoot(child) { try PythonUserEnv.writeState(e.id, st) }
                }
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("edpkg-0.1.dist-info")) }
                let rm = withDataRoot(child) { PythonUserEnv.syncLate() }
                let l3c = e3.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV56", "an editable install removed in an older environment is uninstalled here by its distribution name",
                      rm == .applied(["-edpkg"]) && !l3c.contains { $0.contains("edpkg") }, "\(rm) \(l3c)")
                // Round 4, R2: a removal there never removes a different installation here.
                try distInfo(e1?.dir, "demo", "1.0")
                _ = withDataRoot(child) { PythonUserEnv.syncLate() }                  // demo 1.0 applied and handled
                if let sp = e3.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("demo-1.0.dist-info")) }
                try distInfo(e3?.dir, "demo", "2.0")                                   // the user's own newer install here
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("demo-1.0.dist-info")) }
                let keep = withDataRoot(child) { PythonUserEnv.syncLate() }
                let l3e = e3.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV58", "a late removal of an older installation does not remove a different (newer) installation in the current environment",
                      keep == .none && l3e.contains("demo==2.0"), "\(keep) \(l3e)")
                // Round 4, R3: two sources changing one project: the newer wins and it is not a failure.
                try distInfo(e1?.dir, "multi", "1.0")
                try distInfo(e2?.dir, "multi", "1.0")
                _ = withDataRoot(child) { PythonUserEnv.syncLate() }
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("multi-1.0.dist-info")) }
                if let sp = e2.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("multi-1.0.dist-info")) }
                try distInfo(e1?.dir, "multi", "2.0")
                try distInfo(e2?.dir, "multi", "3.0")
                var n2: [String] = []
                let both = withDataRoot(child) { PythonUserEnv.syncLate(notify: { n2.append($0) }) }
                let l3f = e3.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV59", "changes to one project in two previous environments: the newer one wins, only it is applied and validated, no failure",
                      both == .applied(["multi==3.0"]) && l3f.contains("multi==3.0") && !l3f.contains("multi==2.0") && n2.isEmpty, "\(both) \(l3f) \(n2)")
                // Round 4, R1: the completion record stays small however many packages there are, and an
                // unreadable one for `current` is never replaced or deleted.
                let many = (0..<120).map { "pkg_with_a_rather_long_name_for_the_record_test_\($0)==1.0" }
                _ = try runTool(pip, ["install"] + many)
                var fx4 = try pythonPin(server: s, extraInterp: [.file("python/dep-2", "dep 2\n")])
                fx4.pin.version = "3.14.13"
                use([fx4.pin])
                _ = try install(PythonPack.id)
                let r4 = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                let e4 = withDataRoot(child) { PythonUserEnv.current() }
                let recSize = e4.map { (try? FileManager.default.attributesOfItem(atPath: $0.dir.appendingPathComponent(PythonUserEnv.completeName).path)[.size] as? Int) ?? 0 } ?? -1
                check("TV57", "the completion record stays small (the package states live beside it) and the environment stays current",
                      { if case .rebuilt = r4 { return true }; return false }() && e4 != nil && recSize > 0 && recSize < 2048
                      && (withDataRoot(child) { e4.flatMap { PythonUserEnv.envState($0.id)?.sources?.count } } ?? 0) >= 3, "\(r4) \(recSize)")
                if let e = e4 { try Data("{broken".utf8).write(to: e.dir.appendingPathComponent(PythonUserEnv.completeName)) }
                let py = try launcher(PythonPack.id, "python3")
                let c = try runTool(py, ["x"])
                let after = withDataRoot(child) { (PythonUserEnv.currentID(), PythonUserEnv.ids()) }
                withDataRoot(child) { PythonUserEnv.removeIncomplete() }
                let stillThere = e4.map { RuntimeFS.kind($0.dir.path) == .directory } ?? false
                check("TV57b", "an unreadable completion record of the current environment: nothing replaces or deletes it; python3 runs Briglia's Python with a note",
                      after.0 == e4?.id && after.1.contains(e4?.id ?? "-") && stillThere && c.status == 0 && c.err.contains("cannot be read"),
                      "\(after) \(stillThere) \(c.err)")
            }
        }
    }

    /// Round 2: an exact replica of the user layer (R2), late changes in the
    /// previous environment (R1), removal while a rebuild runs (R3).
    func runM2bLate() {
        run("m2b python env late") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let child = group.appendingPathComponent("briglia")
                let pip = try launcher(PythonPack.id, "pip")
                _ = try runTool(pip, ["install", "foo==1.2", "gone==3.0"])
                let first = withDataRoot(child) { PythonUserEnv.current() }
                var fx2 = try pythonPin(server: s)
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                let r = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                let now = withDataRoot(child) { PythonUserEnv.current() }
                let args = now.map { read($0.dir.appendingPathComponent("last-pip-args.txt")) } ?? ""
                check("TV50", "a rebuild installs an exact replica of the user layer into the environment itself (--no-deps --force-reinstall), recording where it came from",
                      r == .rebuilt(reinstalled: 2) && args.contains("--no-deps") && args.contains("--force-reinstall")
                      && now?.info.from == first?.id
                      && withDataRoot(child, { now.flatMap { PythonUserEnv.envState($0.id)?.sources?[first?.id ?? "-"] } }) == ["foo": "foo==1.2", "gone": "gone==3.0"],
                      "\(r) \(args) \(String(describing: now?.info))")
                // A change that bypassed the launcher and ended after the switch.
                if let f = first, let sp = PythonUserEnv.sitePackages(f.dir) {
                    try FileManager.default.createDirectory(at: sp.appendingPathComponent("late-2.0.dist-info"), withIntermediateDirectories: true)
                    try Data("Name: late\nVersion: 2.0\n\n".utf8).write(to: sp.appendingPathComponent("late-2.0.dist-info/METADATA"))
                    PacksFixture.forceRemove(sp.appendingPathComponent("gone-3.0.dist-info"))
                }
                var notices: [String] = []
                let late = withDataRoot(child) { PythonUserEnv.syncLate(notify: { notices.append($0) }) }
                let layer = withDataRoot(child) { PythonUserEnv.current().map { PythonUserEnv.userLayer($0.dir) } ?? [] }
                let again = withDataRoot(child) { PythonUserEnv.syncLate() }
                check("TV51", "a change finished in the previous environment after the switch is applied to the new one (install and removal), once, without a notice",
                      late == .applied(["late==2.0", "-gone"]) && layer == ["foo==1.2", "late==2.0"] && again == .none && notices.isEmpty,
                      "\(late) \(layer) \(again) \(notices)")
                // A late change that cannot be applied: named once.
                if let f = first, let sp = PythonUserEnv.sitePackages(f.dir) {
                    try FileManager.default.createDirectory(at: sp.appendingPathComponent("nowheel_late-1.0.dist-info"), withIntermediateDirectories: true)
                    try Data("Name: nowheel_late\nVersion: 1.0\n\n".utf8).write(to: sp.appendingPathComponent("nowheel_late-1.0.dist-info/METADATA"))
                }
                notices = []
                let bad = withDataRoot(child) { PythonUserEnv.syncLate(notify: { notices.append($0) }) }
                let badAgain = withDataRoot(child) { PythonUserEnv.syncLate(notify: { notices.append($0) }) }
                check("TV51b", "a late change that cannot be applied is named in ONE notice and not retried",
                      bad == .failed(["nowheel_late==1.0"]) && badAgain == .none && notices.count == 1, "\(bad) \(badAgain) \(notices)")
                // Explicit removal while a rebuild holds the lifecycle lock: refused and said, not "nothing to remove".
                let holding = withDataRoot(child) { UserEnvLock.take(PythonUserEnv.lockFile, exclusive: true) }
                var lines: [String] = []
                let code = withDataRoot(child) { PackToolchainCLI.remove(PythonPack.id, old: true, table: table, emit: { lines.append($0) }) }
                holding?.release()
                check("TV52", "`remove python --old` while a rebuild holds the environment lock fails (busy_in_use) instead of reporting nothing to remove",
                      holding != nil && code != 0 && lines.contains { $0.contains("busy_in_use") } && !lines.contains { $0.contains("No old versions") }, "\(lines)")
                // Round 5: the handled states are saved before anything is applied; when they cannot be, nothing is.
                let e1 = first
                let cur = withDataRoot(child) { PythonUserEnv.current() }
                try distInfo(e1?.dir, "lim", "1.0")
                var n5: [String] = []
                let savedLimit = PythonUserEnv.stateMaxBytes
                PythonUserEnv.stateMaxBytes = 100
                let big = withDataRoot(child) { PythonUserEnv.syncLate(notify: { n5.append($0) }) }
                PythonUserEnv.stateMaxBytes = savedLimit
                let afterBig = cur.map { PythonUserEnv.userLayer($0.dir) } ?? []
                if let c = cur { chmod(c.dir.path, 0o555) }
                let ro = withDataRoot(child) { PythonUserEnv.syncLate(notify: { n5.append($0) }) }
                if let c = cur { chmod(c.dir.path, 0o755) }
                let afterRo = cur.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV60", "late changes whose state cannot be saved (over the size limit, or a write error) are not applied, and say so",
                      { if case .stateUnsaved = big { return true }; return false }() && { if case .stateUnsaved = ro { return true }; return false }()
                      && !afterBig.contains("lim==1.0") && !afterRo.contains("lim==1.0") && n5.count == 2, "\(big) \(ro) \(afterRo) \(n5)")
                let ok = withDataRoot(child) { PythonUserEnv.syncLate() }
                try distInfo(cur?.dir, "lim", "3.0")                    // the user's own newer install here
                if let sp = cur.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("lim-1.0.dist-info")) }
                let again2 = withDataRoot(child) { PythonUserEnv.syncLate() }
                let final = cur.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV60b", "once saved, the change is applied once and never replayed over the user's later install",
                      ok == .applied(["lim==1.0"]) && again2 == .none && final.contains("lim==3.0"), "\(ok) \(again2) \(final)")
                // Round 6: a source change with nothing to apply (the same version already here) is saved too, or reported.
                if let sp = e1.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("lim-1.0.dist-info")) }
                try distInfo(e1?.dir, "lim", "3.0")                    // e1 moves to 3.0; here is already 3.0
                if let c = cur { chmod(c.dir.path, 0o555) }
                var n6: [String] = []
                let noop = withDataRoot(child) { PythonUserEnv.syncLate(notify: { n6.append($0) }) }
                if let c = cur { chmod(c.dir.path, 0o755) }
                if let sp = cur.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("lim-3.0.dist-info")) }
                try distInfo(cur?.dir, "lim", "4.0")                    // the user's own newer install here
                let next = withDataRoot(child) { PythonUserEnv.syncLate() }   // e1's 3.0 is not applied over the user's 4.0
                let l6 = cur.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV61", "an unsaved advance with nothing to apply is reported (stateUnsaved, a notice), not reported as reconciled",
                      { if case .stateUnsaved = noop { return true }; return false }() && n6.count == 1
                      && next == .none && l6.contains("lim==4.0"), "\(noop) \(n6) \(next) \(l6)")
            }
        }
    }

    /// The coordinator's requirements for python3 on the agent's PATH:
    /// (a) the user's shell is never changed, (b) the computer's own Python
    /// stays reachable and is named, (c) a project's venv wins when used.
    func runM2bSystemPython() {
        run("m2b python env system python") {
            let t0 = Date()
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                // (b) the shadowed python3 is recorded: Briglia's own folders and scripts skipped.
                let sys = group.appendingPathComponent("sysbin", isDirectory: true)
                let fake = group.appendingPathComponent("brigliaish", isDirectory: true)
                for d in [sys, fake] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
                try Data("#!/bin/sh\necho \"system-python $*\"\n".utf8).write(to: sys.appendingPathComponent("python3"))
                try Data("#!/bin/sh\n# briglia-launcher v1\nexit 0\n".utf8).write(to: fake.appendingPathComponent("python3"))
                for f in [sys, fake] { chmod(f.appendingPathComponent("python3").path, 0o755) }
                let ctx = PackLaunchers.Context(table: table, binary: selfPath, profile: "default", binDir: group.appendingPathComponent("b"),
                                                fallbackDir: group.appendingPathComponent("f"), developerToolsMissing: false)
                let agentPath = [ctx.binDir.path, PythonUserEnv.currentBin.path, fake.path, sys.path, "/usr/bin", "/bin"].joined(separator: ":")
                PythonUserEnv.recordSystemPython(ctx, agentPath: agentPath)
                let recorded = PythonUserEnv.systemPython()
                let env = BashTools.pythonAgentEnv()
                let skill = PythonUserEnv.bundledSkillsRoot().flatMap { FileManager.default.contents(atPath: $0 + "/pdf/SKILL.md") }
                    .map { String(decoding: $0, as: UTF8.self) } ?? ""
                check("TV40", "the shadowed python3 is recorded (Briglia's folders and scripts skipped), exported as $BRIGLIA_SYSTEM_PYTHON, named by status and the skill text",
                      recorded == sys.appendingPathComponent("python3").path && env["BRIGLIA_SYSTEM_PYTHON"] == recorded
                      && PythonUserEnv.systemPythonLine.contains(recorded ?? "-") && skill.contains("$BRIGLIA_SYSTEM_PYTHON"),
                      "\(String(describing: recorded)) \(env) \(skill.contains("$BRIGLIA_SYSTEM_PYTHON"))")
                // A project venv made from the computer's Python keeps running it (Briglia's launchers are not involved).
                let projPy = group.appendingPathComponent("proj/.venv/bin", isDirectory: true)
                try FileManager.default.createDirectory(at: projPy, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: projPy.appendingPathComponent("python").path, withDestinationPath: recorded ?? "/nonexistent")
                try Data("home = \(sys.path)\n".utf8).write(to: group.appendingPathComponent("proj/.venv/pyvenv.cfg"))
                let pr = try runTool(projPy.appendingPathComponent("python").path, ["x"])
                check("TV41", "a project venv made from the computer's own Python runs that Python", pr.out.contains("system-python x"), pr.out + pr.err)
                // (c) an activated project venv wins over Briglia's python3 and pip; briglia-python stays Briglia's.
                let venv = group.appendingPathComponent("act/.venv", isDirectory: true)
                try FileManager.default.createDirectory(at: venv.appendingPathComponent("bin"), withIntermediateDirectories: true)
                try Data("home = /usr/bin\n".utf8).write(to: venv.appendingPathComponent("pyvenv.cfg"))
                try Data("#!/bin/sh\necho \"project-venv $0 $* VIRTUAL_ENV=$VIRTUAL_ENV\"\n".utf8).write(to: venv.appendingPathComponent("bin/python3"))
                try Data("#!/bin/sh\necho \"project-venv-python $*\"\n".utf8).write(to: venv.appendingPathComponent("bin/python"))
                for n in ["python3", "python"] { chmod(venv.appendingPathComponent("bin/\(n)").path, 0o755) }
                let act = ["VIRTUAL_ENV": venv.path]
                let a = try runTool(try launcher(PythonPack.id, "python3"), ["y"], env: act)
                let p = try runTool(try launcher(PythonPack.id, "pip"), ["install", "z"], env: act)
                let b = try runTool(try launcher(PythonPack.id, PythonPack.command), ["w"], env: act)
                let mine = try runTool(try launcher(PythonPack.id, "python3"), ["v"], env: ["VIRTUAL_ENV": withDataRoot(group.appendingPathComponent("briglia")) { PythonUserEnv.current()?.dir.path ?? "/none" }])
                check("TV42", "an activated project venv (VIRTUAL_ENV) wins: python3 and pip run it, untouched; briglia-python stays Briglia's; Briglia's own env as VIRTUAL_ENV is not a project",
                      a.out.contains("project-venv \(venv.path)/bin/python3 y VIRTUAL_ENV=\(venv.path)") && p.out.contains("project-venv-python -m pip install z")
                      && b.out.contains("fakepy w") && !b.out.contains("project-venv") && mine.out.contains("fakepy v"), a.out + p.out + b.out + mine.out + a.err)
                // (a) the user's shell is never changed: nothing outside Briglia's folders was written in HOME.
                let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
                let rc = [".zshrc", ".zprofile", ".bashrc", ".bash_profile", ".profile", ".config/fish/config.fish"]
                let touched = rc.filter { RuntimeFS.kind(home + "/" + $0) != .absent && (try? FileManager.default.attributesOfItem(atPath: home + "/" + $0)[.modificationDate] as? Date).map { $0 > t0 } == true }
                let sh = BashTools.augmentedPath("/usr/bin:/bin").split(separator: ":").map(String.init)
                check("TV43", "the user's shell is never changed (no shell start-up file written); Briglia's python3 is on the agent's PATH only",
                      touched.isEmpty && sh.first == RuntimePaths.binDir.path,
                      "\(touched)")
            }
        }
    }

    func runM2bUnits() {
        run("m2b python env units") {
            // Skill scripts run the bare pack: only a script inside BundledSkills.
            let skills = group.appendingPathComponent("bundle/BundledSkills", isDirectory: true)
            try FileManager.default.createDirectory(at: skills.appendingPathComponent("pdf"), withIntermediateDirectories: true)
            let script = skills.appendingPathComponent("pdf/audit_pdf.py")
            try Data("# skill\n".utf8).write(to: script)
            let sibling = group.appendingPathComponent("bundle/BundledSkillsX", isDirectory: true)
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            try Data("#\n".utf8).write(to: sibling.appendingPathComponent("x.py"))
            let link = group.appendingPathComponent("linked.py")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: script.path)
            let root = skills.path
            let cases: [([String], Bool)] = [
                ([script.path], true), (["-u", script.path, "a"], true), (["-X", "dev", script.path], true), (["-Xdev", "-B", script.path], true),
                (["pdf/audit_pdf.py"], false), (["-c", "x", script.path], false), (["-m", "venv", script.path], false),
                ([sibling.appendingPathComponent("x.py").path], false), ([link.path], true), (["-"], false), ([], false),
                (["--", script.path], true),
            ]
            let bad = cases.filter { PythonUserEnv.isBrigliaSkillRun($0.0, skillsRoot: root, cwd: group.path) != $0.1 }.map { "\($0.0)" }
            let rel = PythonUserEnv.isBrigliaSkillRun(["audit_pdf.py"], skillsRoot: root, cwd: skills.appendingPathComponent("pdf").path)
            check("TV1", "routing: only a script inside Briglia's BundledSkills (real path, after interpreter options) runs the bare pack",
                  bad.isEmpty && rel, "\(bad) rel=\(rel)")
            // The user layer is read from the env's dist-info, without Python.
            let env = group.appendingPathComponent("env", isDirectory: true)
            let sp = env.appendingPathComponent("lib/python3.14/site-packages", isDirectory: true)
            func dist(_ dir: String, _ meta: String?, direct: String? = nil) throws {
                let d = sp.appendingPathComponent(dir, isDirectory: true)
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
                if let meta { try Data(meta.utf8).write(to: d.appendingPathComponent("METADATA")) }
                if let direct { try Data(direct.utf8).write(to: d.appendingPathComponent("direct_url.json")) }
            }
            try dist("Requests-2.32.0.dist-info", "Metadata-Version: 2.1\nName: Requests\nVersion: 2.32.0\n\nbody Name: x\n")
            try dist("tiny_pkg-0.1.dist-info", nil)
            try dist("mylib-1.0.dist-info", "Name: mylib\nVersion: 1.0\n\n", direct: #"{"url":"file:///w/mylib","dir_info":{"editable":true}}"#)
            try dist("gitpkg-2.0.dist-info", "Name: gitpkg\nVersion: 2.0\n\n", direct: #"{"url":"https://example.invalid/gitpkg.zip"}"#)
            // Round 1, R4: VCS (scheme, commit, subdirectory), archive subdirectory, local folder subdirectory.
            try dist("demo-1.0.dist-info", "Name: demo\nVersion: 1.0\n\n",
                     direct: #"{"url":"https://example.invalid/repo.git","vcs_info":{"vcs":"git","commit_id":"0123456789012345678901234567890123456789"},"subdirectory":"python"}"#)
            try dist("arch-2.0.dist-info", "Name: arch\nVersion: 2.0\n\n", direct: #"{"url":"https://example.invalid/a.zip","archive_info":{},"subdirectory":"pkg"}"#)
            try dist("localpkg-0.3.dist-info", "Name: localpkg\nVersion: 0.3\n\n", direct: #"{"url":"file:///w/repo","dir_info":{},"subdirectory":"sub"}"#)
            try FileManager.default.createDirectory(at: sp.appendingPathComponent("requests"), withIntermediateDirectories: true)
            let layer = PythonUserEnv.userLayer(env)
            check("TV2", "user layer: name==version from METADATA (or the folder name), `-e` for editable installs, `name @ url` for direct URLs",
                  layer == ["arch @ https://example.invalid/a.zip#subdirectory=pkg",
                            "demo @ git+https://example.invalid/repo.git@0123456789012345678901234567890123456789#subdirectory=python",
                            "gitpkg @ https://example.invalid/gitpkg.zip", "localpkg @ file:///w/repo/sub", "-e file:///w/mylib",
                            "Requests==2.32.0", "tiny_pkg==0.1"], "\(layer)")
            check("TV3", "env IDs: e<N> only", PythonUserEnv.validID("e1") && PythonUserEnv.validID("e42") && !PythonUserEnv.validID("e")
                  && !PythonUserEnv.validID("x1") && !PythonUserEnv.validID("e1/..") && !PythonUserEnv.validID("e-1"))
            check("TV4", "notice names: at most five, then a count",
                  PythonUserEnv.names(["a==1", "b @ u", "-e file:///c", "d==1", "e==1", "f==1", "g==2"]) == "a, b, file:///c, d, e and 2 more",
                  PythonUserEnv.names(["a==1", "b @ u", "-e file:///c", "d==1", "e==1", "f==1", "g==2"]))
        }
    }

    func runM2bLaunchers() {
        run("m2b python env launchers") {
            // Launchers: python3, python, pip, pip3 on every platform with the pack;
            // the pip hints are gone.
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                let ctx = PackLaunchers.Context(table: table, binary: selfPath, profile: "default", binDir: group.appendingPathComponent("b"),
                                                fallbackDir: group.appendingPathComponent("f"), developerToolsMissing: false)
                let front = PackLaunchers.desiredFront(ctx)
                check("TV10", "launchers: python3, python, pip and pip3 run the python pack (developer tools present or not); no pip hints",
                      ["python3", "python", "pip", "pip3"].allSatisfy { front[$0]?.contains("__pack-run 'python' '\($0)'") == true }
                      && !PackLaunchers.hintNames.contains("pip") && !PackLaunchers.hintNames.contains("pip3"), "\(front.keys.sorted())")
                _ = try install(PythonPack.id)
                let gen = try XCTUnwrapGen(PythonPack.readySelection(table))
                let genDir = PackStorePaths.genDir(gen.pin, gen.generation).path
                let py = try launcher(PythonPack.id, "python3")
                let a = try runTool(py, ["hello"])
                let env = withDataRoot(group.appendingPathComponent("briglia")) { PythonUserEnv.current() }
                check("TV11", "first python3 run makes the user's environment on the selected generation and runs in it",
                      a.status == 0 && env != nil && env?.info.base == gen && a.out.contains("prefix=\(env?.dir.path ?? "-")")
                      && a.out.contains("PYTHONNOUSERSITE=1"), a.out + a.err)
                let cfg = env.map { read($0.dir.appendingPathComponent("pyvenv.cfg")) } ?? ""
                check("TV11b", "the environment sees the pack's packages (--system-site-packages)",
                      cfg.contains("include-system-site-packages = true"), cfg)
                check("TV12", "the environment is recorded with its base before it is made (the base is never old)",
                      PackStore.derivedRecords().contains { $0.path == env?.dir.standardizedFileURL.path && $0.base == gen }
                      && !PackStore.status(table: table).generations.contains { $0.cls == .old }, "\(PackStore.derivedRecords().map(\.path))")
                let pip = try launcher(PythonPack.id, "pip")
                let p = try runTool(pip, ["install", "foo==1.2"])
                let layer = env.map { PythonUserEnv.userLayer($0.dir) } ?? []
                let packSP = PackStorePaths.genDir(gen.pin, gen.generation).appendingPathComponent("python/lib/python3.14/site-packages/foo-1.2.dist-info")
                check("TV13", "pip installs into the user's environment (python -m pip there), never into the pack",
                      p.status == 0 && p.out.contains("pip-ran prefix=\(env?.dir.path ?? "-")") && layer == ["foo==1.2"]
                      && RuntimeFS.kind(packSP.path) == .absent, p.out + p.err + "\(layer)")
                check("TV14", "pip: no version check and a short network timeout unless the user set one",
                      p.out.contains("timeout=15 check=1"), p.out)
                let p2 = try runTool(pip, ["install", "bar"], env: ["PIP_DEFAULT_TIMEOUT": "60"])
                check("TV15", "pip: the user's own PIP_DEFAULT_TIMEOUT is kept", p2.out.contains("timeout=60"), p2.out)
                let bp = try runTool(try launcher(PythonPack.id, PythonPack.command), ["x.py"])
                check("TV16", "briglia-python runs the user's environment too", bp.out.contains("prefix=\(env?.dir.path ?? "-")"), bp.out + bp.err)
                // A Briglia skill script runs the bare pack.
                if let skills = PythonUserEnv.bundledSkillsRoot(), let skill = PackFS.namesAnywhere(URL(fileURLWithPath: skills + "/pdf")).first(where: { $0.hasSuffix(".py") }) {
                    let sk = try runTool(try launcher(PythonPack.id, PythonPack.command), [skills + "/pdf/" + skill])
                    check("TV17", "a Briglia skill script runs the bare pack (no user packages)",
                          sk.out.contains("prefix=\(genDir)/python") && !sk.out.contains("prefix=\(env?.dir.path ?? "-")"), sk.out + sk.err)
                } else {
                    check("TV17", "a Briglia skill script runs the bare pack (no user packages)", false, "no BundledSkills/pdf next to \(selfPath)")
                }
                // `-m venv` from the user's environment records the environment's base.
                let v = try runTool(py, ["-m", "venv", group.appendingPathComponent("proj/.venv").path])
                check("TV18", "python3 -m venv from the user's environment is recorded with its base generation",
                      v.status == 0 && PackStore.derivedRecords().contains { $0.path.hasSuffix("/proj/.venv") && $0.base == gen }, v.out + v.err)
                let pathText = BashTools.augmentedPath("/usr/bin:/bin").split(separator: ":").map(String.init)
                check("TV19", "agent PATH: the user's environment's bin right after Briglia's bin",
                      pathText.count > 2 && pathText[0] == RuntimePaths.binDir.path && pathText[1] == PythonUserEnv.currentBin.path, "\(pathText.prefix(3))")
                withDataRoot(group.appendingPathComponent("briglia")) {
                    let lines = PythonUserEnv.detailLines(table: table)
                    check("TV20", "status: the environment, its package count and size, and its python generation",
                          lines.first?.contains("2 packages you installed") == true && lines.first?.contains("g\(gen.generation)") == true
                          && PythonUserEnv.statusLine()?.contains("2 packages") == true, "\(lines)")
                }
            }
        }
    }

    func runM2bRebuild() {
        run("m2b python env rebuild") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let old = try XCTUnwrapGen(PythonPack.readySelection(table))
                let py = try launcher(PythonPack.id, "python3")
                let pip = try launcher(PythonPack.id, "pip")
                _ = try runTool(pip, ["install", "foo==1.2"])
                let child = group.appendingPathComponent("briglia")
                let first = withDataRoot(child) { PythonUserEnv.current() }
                // A new python version: the launcher keeps the old environment.
                var fx2 = try pythonPin(server: s)
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                let new = try XCTUnwrapGen(PythonPack.readySelection(table))
                let a = try runTool(py, ["hi"])
                let oldKept = !PackStore.status(table: table).generations.contains { $0.cls == .old && $0.info.genRef == old }
                check("TV30", "after a Python update the launcher keeps the old environment (its base admitted, never classified old) until the rebuild",
                      new != old && a.status == 0 && a.out.contains("prefix=\(first?.dir.path ?? "-")") && oldKept, a.out + a.err)
                let pv = try runTool(py, ["-m", "venv", group.appendingPathComponent("proj2/.venv").path])
                check("TV30b", "a venv made from an environment still on the old Python is recorded with THAT base",
                      pv.status == 0 && PackStore.derivedRecords().contains { $0.path.hasSuffix("/proj2/.venv") && $0.base == old }, pv.out + pv.err)
                var notices: [String] = []
                // A run still in the old environment (its use lock held): kept until it ends.
                let busy = first.flatMap { e in withDataRoot(child) { UserEnvLock.take(PythonUserEnv.useFile(e.id), exclusive: false) } }
                let r = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { notices.append($0) }) }
                let now = withDataRoot(child) { PythonUserEnv.current() }
                // Round 1, R2/R6: the previous environment is never deleted automatically
                // (a console script may still run from it); it is listed as old and
                // removed explicitly, refused while a run holds it.
                let kept = first.map { RuntimeFS.kind($0.dir.path) == .directory } ?? false
                let listed = withDataRoot(child) { PythonUserEnv.detailLines(table: table).contains { $0.contains("old: your previous Python environment") }
                    && (PackStore.status(table: table).extraOld[PythonPack.id] ?? 0) > 0 }
                let refused = withDataRoot(child) { PythonUserEnv.removeOld() }
                busy?.release()
                let removed = withDataRoot(child) { PythonUserEnv.removeOld() }
                let gone = first.map { RuntimeFS.kind($0.dir.path) == .absent } ?? false
                check("TV31", "rebuild: a new environment on the new Python with the user's packages reinstalled; the old one kept and listed as old; explicit removal refused while a run holds it, then done; no notice",
                      r == .rebuilt(reinstalled: 1) && now?.info.base == new && now.map { PythonUserEnv.userLayer($0.dir) } == ["foo==1.2"]
                      && kept && listed && refused.inUse == [first?.id ?? "-"] && removed.removed.map(\.id) == [first?.id ?? "-"] && gone
                      && !PackStore.derivedRecords().contains { $0.path == first?.dir.standardizedFileURL.path } && notices.isEmpty,
                      "\(r) \(kept) \(listed) \(refused) \(removed.removed.map(\.id)) \(gone) \(notices)")
                let b = try runTool(py, ["hi"])
                check("TV32", "the launcher then runs the new environment", b.out.contains("prefix=\(now?.dir.path ?? "-")"), b.out)
                // A package that cannot be reinstalled: the old environment stays, one notice.
                let sp = now.flatMap { PythonUserEnv.sitePackages($0.dir) }
                if let sp {
                    try FileManager.default.createDirectory(at: sp.appendingPathComponent("nowheel_thing-1.0.dist-info"), withIntermediateDirectories: true)
                    try Data("Name: nowheel_thing\nVersion: 1.0\n\n".utf8).write(to: sp.appendingPathComponent("nowheel_thing-1.0.dist-info/METADATA"))
                }
                var fx3 = try pythonPin(server: s)
                fx3.pin.version = "3.14.12"
                use([fx3.pin])
                _ = try install(PythonPack.id)
                let third = try XCTUnwrapGen(PythonPack.readySelection(table))
                notices = []
                let k = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { notices.append($0) }) }
                let still = withDataRoot(child) { PythonUserEnv.current() }
                let leftovers = withDataRoot(child) { PythonUserEnv.ids() }
                check("TV33", "rebuild with a package that cannot be reinstalled keeps the old environment, names it in ONE notice, leaves no half env",
                      k == .keptOld(failed: ["nowheel_thing==1.0"]) && still?.id == now?.id && notices.count == 1
                      && notices.first?.contains("nowheel_thing") == true && leftovers == [now?.id ?? "-"], "\(k) \(notices) \(leftovers)")
                notices = []
                let again = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { notices.append($0) }) }
                check("TV34", "a background rebuild soon after a failure for the same Python waits (no retry storm, no second notice)",
                      again == .held && notices.isEmpty, "\(again) \(notices)")
                let retried = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, notify: { notices.append($0) }) }
                check("TV34b", "an explicit retry that fails the same way keeps the old environment without repeating the notice",
                      retried == .keptOld(failed: ["nowheel_thing==1.0"]) && notices.isEmpty, "\(retried) \(notices)")
                let accepted = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true, notify: { notices.append($0) }) }
                let after = withDataRoot(child) { PythonUserEnv.current() }
                check("TV35", "--accept-missing switches without the failed package, keeps the rest, says so once, and status lists it",
                      accepted == .switchedWithout(["nowheel_thing==1.0"]) && after?.info.base == third
                      && withDataRoot(child, { after.flatMap { PythonUserEnv.envState($0.id)?.missing } }) == ["nowheel_thing==1.0"]
                      && after.map { PythonUserEnv.userLayer($0.dir) } == ["foo==1.2"] && notices.count == 1
                      && withDataRoot(child) { PythonUserEnv.detailLines(table: table).contains { $0.contains("not reinstalled") } }, "\(accepted) \(notices)")
                // The base gone (an explicit removal): python runs the bare pack with one line; pip refuses.
                var fx4 = try pythonPin(server: s)
                fx4.pin.version = "3.14.13"
                use([fx4.pin])
                _ = try install(PythonPack.id)
                if let base = after?.info.base {
                    PacksFixture.forceRemove(PackStorePaths.genDir(base.pin, base.generation))
                    for side in ["use", "complete"] { unlink(PackStorePaths.genSidecar(base.pin, base.generation, side).path) }
                }
                let c = try runTool(py, ["hi"])
                let d = try runTool(pip, ["install", "zed"])
                check("TV36", "an environment whose Python was removed: python3 runs Briglia's Python with one note; pip refuses (exit 75) with the reason",
                      c.status == 0 && c.err.contains("being rebuilt") && c.out.contains("/python") && !c.out.contains("prefix=\(after?.dir.path ?? "-")")
                      && d.status == PackRun.exitInstalling && d.err.contains("pip:"), c.out + c.err + d.err)
                let fix = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { _ in }) }
                check("TV37", "rebuild of an environment whose Python is gone switches (nothing to keep) and reinstalls",
                      fix == .rebuilt(reinstalled: 1), "\(fix)")
            }
            // A crash before completion leaves an env nobody selects; the next lock holder deletes it.
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let gen = try XCTUnwrapGen(PythonPack.readySelection(table))
                let child = group.appendingPathComponent("briglia")
                PacksFixture.forceRemove(child.appendingPathComponent("runtime/python-user"))
                let crashed = try runChild(["--op", "user-env-create"], env: ["BRIGLIA_PACK_TEST_CRASH": "user-env-before-complete"])
                let half = withDataRoot(child) { (PythonUserEnv.current(), PythonUserEnv.ids()) }
                let py = try launcher(PythonPack.id, "python3")
                let a = try runTool(py, ["x"])
                let after = withDataRoot(child) { (PythonUserEnv.current(), PythonUserEnv.ids()) }
                check("TV38", "a crash before the completion file: nothing selected; the next run deletes the half env (and its record) and makes a new one",
                      crashed.killed && half.0 == nil && half.1.count == 1 && after.0?.info.base == gen && after.1 == [after.0?.id ?? "-"]
                      && a.out.contains("prefix=\(after.0?.dir.path ?? "-")")
                      && PackStore.derivedRecords().filter { $0.path.contains("/python-user/v/") }.count == 1, "\(half) \(after) \(a.out)")
            }
        }
    }


    /// Round 1: package changes and rebuilds coordinate (R1), the old base is
    /// admitted for real (R3), one-at-a-time installs are validated (R5), the
    /// hold never blocks recovery from a gone base (R7).
    func runM2bChanges() {
        run("m2b python env changes") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let child = group.appendingPathComponent("briglia")
                let py = try launcher(PythonPack.id, "python3")
                let pip = try launcher(PythonPack.id, "pip")
                _ = try runTool(pip, ["install", "foo==1.2"])
                // A rebuild in progress (change lock exclusive): pip and `python3 -m pip` refuse; python3 runs.
                let rebuilding = withDataRoot(child) { UserEnvLock.take(PythonUserEnv.changeLockFile, exclusive: true) }
                let p1 = try runTool(pip, ["install", "bar"])
                let p2 = try runTool(py, ["-m", "pip", "install", "bar"])
                let p3 = try runTool(py, ["ok"])
                rebuilding?.release()
                check("TV44", "while a rebuild holds the change lock, pip and `python3 -m pip` exit 75 with the reason; python3 still runs",
                      rebuilding != nil && p1.status == PackRun.exitInstalling && p1.err.contains("being moved") && p2.status == PackRun.exitInstalling
                      && p3.status == 0 && p3.out.contains("fakepy ok"), p1.err + p2.err + p3.out)
                // A package change running (change lock shared): a rebuild does not start.
                var fx2 = try pythonPin(server: s)
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                let changing = withDataRoot(child) { UserEnvLock.take(PythonUserEnv.changeLockFile, exclusive: false) }
                let before = withDataRoot(child) { PythonUserEnv.current()?.id }
                let r = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                changing?.release()
                check("TV45", "while a package change runs, a rebuild does not start (busy; nothing switched, no half environment)",
                      r == .busy && withDataRoot(child) { PythonUserEnv.current()?.id == before && PythonUserEnv.ids() == [before ?? "-"] }, "\(r)")
                // A change that bypasses the lock while the rebuild runs: nothing is switched.
                let gate = group.appendingPathComponent("switch-gate").path
                let (proc, out) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_PAUSE": "user-env-before-switch:\(gate)"])
                let reached = waitFor(30) { FileManager.default.fileExists(atPath: gate + ".reached") }
                if let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    try FileManager.default.createDirectory(at: sp.appendingPathComponent("sneaky-1.0.dist-info"), withIntermediateDirectories: true)
                    try Data("Name: sneaky\nVersion: 1.0\n\n".utf8).write(to: sp.appendingPathComponent("sneaky-1.0.dist-info/METADATA"))
                }
                FileManager.default.createFile(atPath: gate, contents: Data())
                let res = childResult(proc, out)
                let after = withDataRoot(child) { (PythonUserEnv.current()?.id, PythonUserEnv.ids()) }
                check("TV46", "a package change that bypassed the lock during a rebuild: nothing is switched, the new environment is deleted",
                      reached && res.contains("busy") && after.0 == before && after.1 == [before ?? "-"], "\(res) \(after)")
                // One-at-a-time installs that undo each other are not a success.
                if let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    PacksFixture.forceRemove(sp.appendingPathComponent("sneaky-1.0.dist-info"))
                    for (n, v) in [("zbumper", "1.0"), ("nowheel_x", "1.0")] {
                        try FileManager.default.createDirectory(at: sp.appendingPathComponent("\(n)-\(v).dist-info"), withIntermediateDirectories: true)
                        try Data("Name: \(n)\nVersion: \(v)\n\n".utf8).write(to: sp.appendingPathComponent("\(n)-\(v).dist-info/METADATA"))
                    }
                }
                var notices: [String] = []
                let k = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, notify: { notices.append($0) }) }
                check("TV48", "one-at-a-time reinstalls are checked at the end: a package another install replaced counts as not reinstalled",
                      { if case .keptOld(let f) = k { return f.contains("foo==1.2") && f.contains("nowheel_x==1.0") && !f.contains("zbumper==1.0") }; return false }()
                      && notices.count == 1, "\(k) \(notices)")
                // The hold never blocks recovery when the environment's Python is gone.
                var gone = false
                if let base = withDataRoot(child, { PythonUserEnv.current()?.info.base }) {
                    // The payload goes but the use lock and marker stay (a removal interrupted after the payload).
                    let pyDir = PackStorePaths.genDir(base.pin, base.generation).appendingPathComponent("python")
                    chmod(pyDir.path, 0o755)          // the payload is read-only (Linux enforces it for the owner too)
                    PacksFixture.forceRemove(pyDir.appendingPathComponent("bin"))
                    gone = RuntimeFS.kind(pyDir.appendingPathComponent("bin/python3.14").path) == .absent
                }
                if !gone { setupFailed("m2b python env changes", "could not remove the old base's interpreter") }
                let c = try runTool(py, ["hi"])
                let pp = try runTool(pip, ["install", "zed"])
                check("TV47", "an old base whose lock file survives but whose interpreter is gone is not admitted: python3 runs Briglia's Python with a note, pip exits 75",
                      c.status == 0 && c.err.contains("being rebuilt") && pp.status == PackRun.exitInstalling, c.out + c.err + pp.err)
                let held = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                check("TV49", "with the old base gone, a background rebuild runs despite the failure hold and switches",
                      { if case .switchedWithout = held { return true }; if case .rebuilt = held { return true }; return false }()
                      && withDataRoot(child) { PythonUserEnv.current()?.info.base } == PythonPack.readySelection(table)?.gen, "\(held)")
            }
        }
    }

    /// `__packs-selftest --op …` in a child that a test can pause.
    func startChild(_ args: [String], env extra: [String: String] = [:]) throws -> (Process, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = ["__packs-selftest"] + args
        p.environment = try installEnv(extra)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        return (p, out)
    }

    /// A ready selection or a thrown setup failure.
    func XCTUnwrapGen(_ sel: PackStore.Selection?) throws -> PackGenRef {
        guard let sel else { throw PackStoreError("the python pack is not ready") }
        return sel.gen
    }
}

extension PacksSelftestOps {
    /// `--op user-env-rebuild`: a rebuild in a child (pause seams).
    static func userEnvRebuild(_ table: PackPinTable) {
        print("RESULT \(PythonUserEnv.rebuild(table: table, force: true))")
        fflush(stdout)
    }

    /// `--op user-env-create`: the user's environment made in a child (the
    /// default profile of `XDG_DATA_HOME`), so a test can crash it.
    static func userEnvCreate(_ table: PackPinTable) {
        guard case .admitted(let lease) = PackStore.admit(PythonPack.id, table: table), let sel = lease.selections[PythonPack.id],
              let dir = lease.paths[PythonPack.id] else { print("RESULT not-ready"); return }
        let r = PythonUserEnv.create(base: sel.gen, baseDir: dir, lockTimeout: 5)
        print("RESULT \(r)")
        fflush(stdout)
    }
}
