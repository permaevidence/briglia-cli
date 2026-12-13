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
        #if os(macOS)
        runM2bGitRebuild()
        #endif
        runM2bSystemPython()
        runM2bChanges()
        runM2bLate()
        runM2bSources()
        runM2bFallback()
        runM2bPublish()
    }

    /// Round 8, TV72 in a group of its own (gate 2026-12-06): a failure after
    /// the rename of `current` (the folder sync) keeps the new environment.
    func runM2bPublish() {
        run("m2b python env publish") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let child = group.appendingPathComponent("briglia")
                let pip = try launcher(PythonPack.id, "pip")
                _ = try runTool(pip, ["install", "foo==1.2"])
                var fx2 = try pythonPin(server: s)
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                let before = withDataRoot(child) { PythonUserEnv.current()?.id }
                let (proc6, out6) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_USER_ENV_FSYNC_FAIL": "1"])
                let res6 = childResult(proc6, out6)
                let now6 = withDataRoot(child) { PythonUserEnv.current() }
                check("TV72", "the switch is published but the folder sync fails: `current` still names a complete environment on the new Python",
                      res6.contains("rebuilt(") && now6 != nil && now6?.id != before && now6?.info.base == PythonPack.readySelection(table)?.gen
                      && now6.map { PythonUserEnv.userLayer($0.dir) } == ["foo==1.2"], "\(res6) \(String(describing: now6?.id))")
            }
        }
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
                // Native stand-ins: shell wrappers are ineligible on macOS.
                for n in ["python3", "pip"] {
                    try FileManager.default.createSymbolicLink(atPath: sys.appendingPathComponent(n).path, withDestinationPath: "/bin/echo")
                }
                let path = sys.path                              // nothing else: a failing fake must not fall through to the host's

                let py = try launcher(PythonPack.id, "python3")
                let pip = try launcher(PythonPack.id, "pip")
                let off = try runTool(py, ["x"], env: ["PATH": path])
                let offPip = try runTool(pip, ["install", "y"], env: ["PATH": path])
                let on = try runTool(py, ["x"], env: ["PATH": path, "BRIGLIA_PACK_TEST_SYSTEM_FALLBACK": "1"])
                check("TV62", "until the pack is installed python3 is the computer's own (with the test switch, a fake); a development build without it never runs a system python3 or pip",
                      off.status != 0 && offPip.status != 0 && on.status == 0 && on.out == "x\n",
                      off.out + off.err + offPip.out + on.out + on.err)
            }
        }
    }

    func distInfo(_ env: URL?, _ name: String, _ version: String, direct: String? = nil) throws {
        guard let env, let sp = PythonUserEnv.sitePackages(env) else { throw PackStoreError("no site-packages in \(String(describing: env))") }
        let d = sp.appendingPathComponent("\(name)-\(version).dist-info", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("Name: \(name)\nVersion: \(version)\n\n".utf8).write(to: d.appendingPathComponent("METADATA"))
        if let direct { try Data(direct.utf8).write(to: d.appendingPathComponent("direct_url.json")) }
        // An installer's finish (round 13): INSTALLER, then the installed RECORD listing it.
        try Data("pip\n".utf8).write(to: d.appendingPathComponent("INSTALLER"))
        try Data("\(name)-\(version).dist-info/INSTALLER,,\n".utf8).write(to: d.appendingPathComponent("RECORD"))
    }

    /// Validation of successful reinstalls (round 3, R1), the small
    /// completion record and an unreadable one (round 4, R1).
    func runM2bSources() {
        run("m2b python env sources") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let child = group.appendingPathComponent("briglia")
                let pip = try launcher(PythonPack.id, "pip")
                _ = try runTool(pip, ["install", "foo==1.2", "app==1.0"])
                // The new base breaks app's requirement; the reinstall itself succeeds.
                var fx2 = try pythonPin(server: s, extraInterp: [.file("python/dep-2", "dep 2\n")])
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                var notices: [String] = []
                let k = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { notices.append($0) }) }
                check("TV53", "a reinstall that succeeds but leaves a dependency the new Python breaks is not a success (pip check, compared with before)",
                      k == .keptOld(failed: ["app==1.0"]) && notices.count == 1 && notices.first?.contains("app") == true, "\(k) \(notices)")
                let e1 = withDataRoot(child) { PythonUserEnv.current() }
                // Round 16b: with --accept-missing, app stays installed with a broken dependency, and the notice says so.
                var notices96: [String] = []
                let k96 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true, notify: { notices96.append($0) }) }
                let now96 = withDataRoot(child) { PythonUserEnv.current() }
                let lay96 = now96.map { PythonUserEnv.userLayer($0.dir) } ?? []
                check("TV96", "--accept-missing with a project whose dependency the new Python breaks: it stays installed and the notice says its dependencies no longer fit (never \"without\" it)",
                      k96 == .switchedWithout(["app==1.0"]) && lay96.contains("app==1.0") && notices96.count == 1
                      && notices96.first?.contains("dependencies no longer fit") == true && notices96.first?.contains("without app") == false,
                      "\(k96) \(lay96) \(notices96)")
                if let sp = now96.flatMap({ PythonUserEnv.sitePackages($0.dir) }) { PacksFixture.forceRemove(sp.appendingPathComponent("app-1.0.dist-info")) }
                var fx3 = try pythonPin(server: s)
                fx3.pin.version = "3.14.12"
                use([fx3.pin])
                _ = try install(PythonPack.id)
                // The completion record stays small however many packages there are, and an
                // unreadable one for `current` is never replaced or deleted.
                let many = (0..<120).map { "pkg_with_a_rather_long_name_for_the_record_test_\($0)==1.0" }
                _ = try runTool(pip, ["install"] + many)
                let r4 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                let e4 = withDataRoot(child) { PythonUserEnv.current() }
                let recSize = e4.map { (try? FileManager.default.attributesOfItem(atPath: $0.dir.appendingPathComponent(PythonUserEnv.completeName).path)[.size] as? Int) ?? 0 } ?? -1
                check("TV57", "the completion record stays small and the environment stays current",
                      { if case .rebuilt = r4 { return true }; return false }() && e4 != nil && e4?.id != e1?.id && recSize > 0 && recSize < 2048, "\(r4) \(recSize)")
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

    /// An exact replica (round 2, R2); nothing merged afterwards: what the
    /// previous environment has that the current lacks is shown (round 8);
    /// removal while the lock is held (round 2, R3).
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
                      r == .rebuilt(reinstalled: 2) && args.contains("--no-deps") && args.contains("--force-reinstall") && now?.info.from == first?.id,
                      "\(r) \(args) \(String(describing: now?.info))")
                // A change made outside the launchers that finishes after the switch is never merged; status shows it.
                let lateNames = ["late", "latea", "lateb", "latec", "lated", "latee"]
                if let f = first {
                    for n in lateNames { try distInfo(f.dir, n, "2.0") }
                }
                let layerNow = now.map { PythonUserEnv.userLayer($0.dir) } ?? []
                let lines = withDataRoot(child) { PythonUserEnv.detailLines(table: table) }
                let line = lines.first { $0.contains("in your previous Python environment but not in this one") } ?? ""
                check("TV67", "a change finished in the previous environment after the switch is not merged; status names every such project (round 8: all six, no \"more\")",
                      layerNow == ["foo==1.2", "gone==3.0"] && Set(lateNames).isSubset(of: Set((line.components(separatedBy: "): ").last ?? "").components(separatedBy: ", "))) && !line.contains("more")
                      && !line.contains("changed there"), "\(layerNow) \(lines)")
                // Explicit removal while a rebuild holds the lifecycle lock: refused and said, not "nothing to remove".
                let holding = withDataRoot(child) { UserEnvLock.take(PythonUserEnv.lockFile, exclusive: true) }
                var out: [String] = []
                let code = withDataRoot(child) { PackToolchainCLI.remove(PythonPack.id, old: true, table: table, emit: { out.append($0) }) }
                holding?.release()
                check("TV52", "`remove python --old` while a rebuild holds the environment lock fails (busy_in_use) instead of reporting nothing to remove",
                      holding != nil && code != 0 && out.contains { $0.contains("busy_in_use") } && !out.contains { $0.contains("No old versions") }, "\(out)")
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
                #if os(macOS)
                try checkUnavailableProject(installed: false)
                #endif
                _ = try install(PythonPack.id)
                // (b) the shadowed python3 is recorded: Briglia's own folders and scripts skipped.
                let sys = group.appendingPathComponent("sysbin", isDirectory: true)
                let fake = group.appendingPathComponent("brigliaish", isDirectory: true)
                for d in [sys, fake] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
                try FileManager.default.createSymbolicLink(atPath: sys.appendingPathComponent("python3").path, withDestinationPath: "/bin/echo")
                try Data("#!/bin/sh\n# briglia-launcher v1\nexit 0\n".utf8).write(to: fake.appendingPathComponent("python3"))
                chmod(fake.appendingPathComponent("python3").path, 0o755)
                let ctx = PackLaunchers.Context(table: table, binary: selfPath, profile: "default", binDir: group.appendingPathComponent("b"),
                                                fallbackDir: group.appendingPathComponent("f"), developerToolsMissing: false)
                let agentPath = [ctx.binDir.path, PythonUserEnv.currentBin.path, fake.path, sys.path].joined(separator: ":")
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
                check("TV41", "a project venv made from the computer's own Python runs that Python", pr.status == 0 && pr.out == "x\n", pr.out + pr.err)
                // (c) an activated project venv wins over Briglia's python3 and pip; briglia-python stays Briglia's.
                let venv = group.appendingPathComponent("act/.venv", isDirectory: true)
                try FileManager.default.createDirectory(at: venv.appendingPathComponent("bin"), withIntermediateDirectories: true)
                try Data("home = /usr/bin\n".utf8).write(to: venv.appendingPathComponent("pyvenv.cfg"))
                try Data("\(TestToolShims.pythonHeader)echo \"project-venv $0 $* VIRTUAL_ENV=$VIRTUAL_ENV\"\n".utf8).write(to: venv.appendingPathComponent("bin/python3"))
                try Data("\(TestToolShims.pythonHeader)echo \"project-venv-python $*\"\n".utf8).write(to: venv.appendingPathComponent("bin/python"))
                for n in ["python3", "python"] { chmod(venv.appendingPathComponent("bin/\(n)").path, 0o755) }
                let act = ["VIRTUAL_ENV": venv.path, "BRIGLIA_PYTHON_TEST_BASE_DIRS": venv.path + "/bin"]
                let a = try runTool(try launcher(PythonPack.id, "python3"), ["y"], env: act)
                let p = try runTool(try launcher(PythonPack.id, "pip"), ["install", "z"], env: act)
                let b = try runTool(try launcher(PythonPack.id, PythonPack.command), ["w"], env: act)
                let mine = try runTool(try launcher(PythonPack.id, "python3"), ["v"], env: ["VIRTUAL_ENV": withDataRoot(group.appendingPathComponent("briglia")) { PythonUserEnv.current()?.dir.path ?? "/none" }])
                check("TV42", "an activated project venv (VIRTUAL_ENV) wins: python3 and pip run it, untouched; briglia-python stays Briglia's; Briglia's own env as VIRTUAL_ENV is not a project",
                      a.out.contains("project-venv \(venv.path)/bin/python3 y VIRTUAL_ENV=\(venv.path)") && p.out.contains("project-venv-python -m pip install z")
                      && b.out.contains("fakepy w") && !b.out.contains("project-venv") && mine.out.contains("fakepy v"), a.out + p.out + b.out + mine.out + a.err)
                #if os(macOS)
                try checkUnavailableProject(installed: true)
                #endif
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

    #if os(macOS)
    private func checkShellPip(installed: Bool, root: URL, shim: URL, environment: [String: String]) throws {
        let fm = FileManager.default
        let project = root.appendingPathComponent("My Project/.venv")
        let bin = project.appendingPathComponent("bin")
        let later = root.appendingPathComponent("later")
        for dir in [bin, later] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("home = \(root.path)\n".utf8).write(to: project.appendingPathComponent("pyvenv.cfg"))
        let marker = later.appendingPathComponent("ran")
        for name in ["python", "python3", "pip", "pip3"] {
            let file = later.appendingPathComponent(name)
            try Data("\(TestToolShims.pythonHeader): > \(RuntimeFS.shellQuote(marker.path))\n".utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        var env = environment
        env.removeValue(forKey: "VIRTUAL_ENV")
        env["PATH"] = bin.path + ":" + later.path
        env["BRIGLIA_PYTHON_TEST_BASE_DIRS"] = later.path
        var active = env
        active["VIRTUAL_ENV"] = project.path
        let environments = installed ? [active] : [active, env]
        let args = ["install", "demo==1.0"]
        for name in ["pip", "pip3"] {
            let command = try launcher(PythonPack.id, name)
            let pip = bin.appendingPathComponent(name)
            let python = bin.appendingPathComponent(name == "pip" ? "python" : "python3")
            try fm.createSymbolicLink(atPath: python.path, withDestinationPath: "/bin/echo")
            func entryPoint(_ interpreter: URL) throws {
                let script = "#!/bin/sh\n'''exec' \"\(interpreter.path)\" \"$0\" \"$@\"\n' '''\n"
                try Data(script.utf8).write(to: pip)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pip.path)
            }
            try entryPoint(python)
            let good = try environments.map { try runTool(command, args, env: $0) }
            try fm.removeItem(at: python)
            try fm.createSymbolicLink(at: python, withDestinationURL: shim)
            var bad = try environments.map { try runTool(command, args, env: $0) }
            try entryPoint(later.appendingPathComponent("python3"))
            bad.append(try runTool(command, args, env: active))
            let id = (installed ? "TV42e" : "TV42d") + (name == "pip" ? "1" : "2")
            check(id, "\(name) in a path with spaces uses only its validated Python (installed=\(installed))",
                  good.allSatisfy { $0.status == 0 && $0.out == "-m pip install demo==1.0\n" }
                  && bad.allSatisfy { $0.status == PackRun.exitFailure && $0.out.isEmpty }
                  && !fm.fileExists(atPath: marker.path) && !fm.fileExists(atPath: root.appendingPathComponent("ran").path),
                  (good + bad).map { $0.out + $0.err }.joined())
        }
    }

    private func checkUnavailableProject(installed: Bool) throws {
        let fm = FileManager.default
        let root = group.appendingPathComponent(installed ? "installed" : "missing")
        let shimBin = root.appendingPathComponent("usr/bin")
        let project = root.appendingPathComponent("project")
        let fallback = root.appendingPathComponent("system")
        for dir in [shimBin, project.appendingPathComponent("bin"), fallback] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let shim = shimBin.appendingPathComponent("python3")
        let marker = root.appendingPathComponent("ran")
        try Data("#!/bin/sh\n: > \(RuntimeFS.shellQuote(marker.path))\n".utf8).write(to: shim)
        try Data("home = \(shimBin.path)\n".utf8).write(to: project.appendingPathComponent("pyvenv.cfg"))
        try fm.createSymbolicLink(at: project.appendingPathComponent("bin/python3"), withDestinationURL: shim)
        let pip = project.appendingPathComponent("bin/pip")
        try Data("#!\(shim.path)\n".utf8).write(to: pip)
        for file in [shim, pip] { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        var env = ["VIRTUAL_ENV": project.path, "BRIGLIA_PACK_TEST_CLT_BIN": shimBin.path,
                   "DEVELOPER_DIR": root.appendingPathComponent("absent").path]
        if !installed {
            // Only the two echo stand-ins can receive a system fallback.
            for name in ["python3", "pip"] {
                try fm.createSymbolicLink(atPath: fallback.path + "/" + name, withDestinationPath: "/bin/echo")
            }
            env["PATH"] = fallback.path
            env["BRIGLIA_PACK_TEST_SYSTEM_FALLBACK"] = "1"
        }
        let current = withDataRoot(group.appendingPathComponent("briglia")) { PythonUserEnv.current() }
        if installed { try distInfo(current?.dir, "keepme", "1.0") }
        let py = try runTool(try launcher(PythonPack.id, "python3"), ["-m", "pip", "install", "wrong==1.0"], env: env)
        let rm = try runTool(try launcher(PythonPack.id, "pip"), ["uninstall", "keepme"], env: env)
        // Even a usable developer target would change sys.prefix if
        // substituted for the project's own invocation path.
        let dev = root.appendingPathComponent("developer")
        try fm.createDirectory(at: dev.appendingPathComponent("usr/bin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: dev.path + "/usr/bin/python3", withDestinationPath: "/bin/echo")
        env["DEVELOPER_DIR"] = dev.path
        let redirected = try runTool(try launcher(PythonPack.id, "python3"), ["-m", "pip", "install", "wrong==1.0"], env: env)
        let redirectedPip = try runTool(try launcher(PythonPack.id, "pip"), ["uninstall", "keepme"], env: env)
        let refused = [py, rm, redirected, redirectedPip].allSatisfy {
            $0.status == PackRun.exitFailure && $0.out.isEmpty && $0.err.contains("activated project environment")
        }
        // Repair the project in place. The pip script must now reach this
        // interpreter with its own path and package arguments intact.
        let python = project.appendingPathComponent("bin/python3")
        try fm.removeItem(at: python)
        try fm.createSymbolicLink(atPath: python.path, withDestinationPath: "/bin/echo")
        try Data("#!\(python.path)\n".utf8).write(to: pip)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pip.path)
        let repaired = try runTool(try launcher(PythonPack.id, "pip"), ["uninstall", "keepme"], env: env)
        check(installed ? "TV42c" : "TV42b", "unavailable project Python and pip never redirect package changes (installed=\(installed))",
              refused && !fm.fileExists(atPath: marker.path)
              && repaired.status == 0 && repaired.out == pip.path + " uninstall keepme\n"
              && (!installed || current.map { PythonUserEnv.userLayer($0.dir) } == ["keepme==1.0"]),
              [py, rm, redirected, redirectedPip, repaired].map { $0.out + $0.err }.joined())
        try checkShellPip(installed: installed, root: root, shim: shim, environment: env)
    }
    #endif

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
                (["--", script.path], true), (["-c", script.path], false), (["-Ic", script.path], false),
            ]
            let bad = cases.filter { PythonUserEnv.isBrigliaSkillRun($0.0, skillsRoot: root, cwd: group.path) != $0.1 }.map { "\($0.0)" }
            let rel = PythonUserEnv.isBrigliaSkillRun(["audit_pdf.py"], skillsRoot: root, cwd: skills.appendingPathComponent("pdf").path)
            check("TV1", "routing: only a script inside Briglia's BundledSkills (real path, after interpreter options) runs the bare pack",
                  bad.isEmpty && rel, "\(bad) rel=\(rel)")
            // Round 12: requirements come from Python's own metadata reader; a
            // recorded source pip cannot install again exactly is named, not guessed.
            func req(_ d: Any?) -> String {
                switch PythonUserEnv.requirement(name: "demo", version: "1.0", direct: d) {
                case .success(let l): return l
                case .failure(let f): return "NO: " + f.reason
                }
            }
            func obj(_ j: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(j.utf8)) }
            let reqCases: [(Any?, String)] = [
                (nil, "demo==1.0"), (NSNull(), "demo==1.0"),
                (obj(#"{"url":"https://example.invalid/gitpkg.zip","archive_info":{}}"#), "demo @ https://example.invalid/gitpkg.zip"),
                (obj(#"{"url":"file:///w/repo","dir_info":{}}"#), "demo @ file:///w/repo"),
                (obj(#"{"url":"https://example.invalid/repo.git","vcs_info":{"vcs":"git","commit_id":"0123456789abcdef0123456789abcdef01234567"}}"#),
                 "demo @ git+https://example.invalid/repo.git@0123456789abcdef0123456789abcdef01234567"),
                (obj(#"{"url":"file:///w/mylib","dir_info":{"editable":true}}"#), "NO: an editable install"),
                (obj(#"{"url":"https://example.invalid/a.zip","archive_info":{},"subdirectory":"pkg"}"#), "NO: installed from a subdirectory"),
                (obj(#"{"url":"https://example.invalid/repo.git","vcs_info":{"vcs":"git"}}"#), "NO: installed from version control without a recorded commit"),
                (obj(#"{"url":"x y"}"#), "NO: its recorded source cannot be read"), (obj(#"[1]"#), "NO: its recorded source cannot be read"),
            ]
            let reqBad = reqCases.enumerated().filter { req($0.element.0) != $0.element.1 }.map { "\($0.offset): \(req($0.element.0))" }
            check("TV2", "requirements: name==version, `name @ url` for an archive or folder, `name @ vcs+url@commit`; editable, subdirectory, VCS without commit and unusable sources are refused by name",
                  reqBad.isEmpty, "\(reqBad)")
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
                // Both resource-bundle layouts are recognised (the release
                // build's `Contents/Resources` and the flat one).
                let layouts = group.appendingPathComponent("layouts")
                let nested = layouts.appendingPathComponent("a/briglia-cli_briglia.bundle/Contents/Resources/BundledSkills/pdf")
                let flat = layouts.appendingPathComponent("b/briglia-cli_briglia.bundle/BundledSkills/pdf")
                try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
                let foundNested = PythonUserEnv.bundledSkillsRoot(bundle: layouts.appendingPathComponent("a/briglia-cli_briglia.bundle"))
                let foundFlat = PythonUserEnv.bundledSkillsRoot(bundle: layouts.appendingPathComponent("b/briglia-cli_briglia.bundle"))
                let foundNone = PythonUserEnv.bundledSkillsRoot(bundle: layouts.appendingPathComponent("c/briglia-cli_briglia.bundle"))
                check("TV98", "skills root: found in a `Contents/Resources` bundle (release build) and in a flat one; none without",
                      foundNested == nested.deletingLastPathComponent().path && foundFlat == flat.deletingLastPathComponent().path && foundNone == nil,
                      "\(foundNested ?? "nil") \(foundFlat ?? "nil")")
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

    #if os(macOS)
    func runM2bGitRebuild() {
        run("m2b python env rebuild git") {
            try withServer { s in
                let fx = try pythonPin(server: s)
                use([fx.pin])
                _ = try install(PythonPack.id)
                let py = try launcher(PythonPack.id, "python3")
                _ = try runTool(py, ["hi"])
                let child = group.appendingPathComponent("briglia")
                guard let old = withDataRoot(child, { PythonUserEnv.current() }) else { throw PackStoreError("no old env") }
                try distInfo(old.dir, "demo", "1.0", direct: #"{"url":"file:///fixture/repo","vcs_info":{"vcs":"git","commit_id":"abc123"}}"#)
                var next = try pythonPin(server: s)
                next.pin.version = "3.14.11"
                use([next.pin])
                _ = try install(PythonPack.id)
                let base = try XCTUnwrapGen(PythonPack.readySelection(table))

                let bin = group.appendingPathComponent("apple")
                let git = bin.appendingPathComponent("git")
                let ran = group.appendingPathComponent("shim-ran")
                try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
                try Data("#!/bin/sh\necho ran > \(RuntimeFS.shellQuote(ran.path))\n".utf8).write(to: git)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
                var env = [
                    "PATH": bin.path + ":/usr/bin:/bin", "BRIGLIA_PACK_TEST_CLT_BIN": bin.path,
                    "DEVELOPER_DIR": group.appendingPathComponent("absent").path
                ]
                let result = try runChild(["--op", "user-env-auto-rebuild"], env: env)
                let lookups = try String(contentsOf: group.appendingPathComponent("git-lookup"), encoding: .utf8)
                let state = withDataRoot(child) { PythonUserEnv.loadState() }
                let kept = withDataRoot(child) { PythonUserEnv.current()?.id == old.id && PythonUserEnv.ids() == [old.id] }
                check("TV99", "automatic rebuild refuses bare git without developer tools and retains the old environment",
                      result.status == 0 && result.out.contains("keptOld") && kept && state?.base == base
                      && state?.failed == ["demo @ git+file:///fixture/repo@abc123"]
                      && lookups == "127\n127\n" && RuntimeFS.kind(ran.path) == .absent, result.out + lookups)
                // Force a retry through the failure hold, this time with a
                // usable native Git ahead of the shim on a relative PATH.
                let tools = group.appendingPathComponent("tools")
                try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: false)
                try FileManager.default.createSymbolicLink(atPath: tools.path + "/git", withDestinationPath: "/bin/echo")
                env["PATH"] = "tools:" + bin.path + ":/usr/bin:/bin"
                let retry = try runChild(["--op", "user-env-rebuild"], env: env, cwd: group)
                let retried = try String(contentsOf: group.appendingPathComponent("git-lookup"), encoding: .utf8)
                let switched = withDataRoot(child) { PythonUserEnv.current()?.info.base == base && PythonUserEnv.loadState() == nil }
                check("TV99b", "a rebuild uses the earlier relative Git and reinstalls the recorded dependency",
                      retry.status == 0 && retry.out.contains("rebuilt(reinstalled: 1)") && switched
                      && retried == lookups + "0\n" && RuntimeFS.kind(ran.path) == .absent, retry.out + retried)
            }
        }
    }
    #endif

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
                let r = withDataRoot(child) { PythonUserEnv.rebuild(table: table, notify: { notices.append($0) }) }
                // Taken only after the rebuild (gate fix, P309): nothing may have deleted the old one meanwhile.
                let busy = first.flatMap { e in withDataRoot(child) { UserEnvLock.take(PythonUserEnv.useFile(e.id), exclusive: false) } }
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
                if sp != nil { try distInfo(now?.dir, "nowheel_thing", "1.0") }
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
                // Round 8: one lock order (`.lock`, then `.change.lock`). A removal holding
                // `.lock` and then waiting for `.change.lock` never waits on a first pip.
                PacksFixture.forceRemove(child.appendingPathComponent("runtime/python-user"))
                let (lockURL, changeURL) = withDataRoot(child) { (PythonUserEnv.lockFile, PythonUserEnv.changeLockFile) }
                try RuntimeFS.ensureDir(lockURL.deletingLastPathComponent())
                final class Box: @unchecked Sendable { var held: UserEnvLock?; var gotChange = false }
                let box = Box()
                box.held = UserEnvLock.take(lockURL, exclusive: true)
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    usleep(1_500_000)
                    let c = UserEnvLock.take(changeURL, exclusive: true, timeout: 5)
                    box.gotChange = c != nil
                    c?.release()
                    box.held?.release()
                    done.signal()
                }
                let firstPip = try runTool(try launcher(PythonPack.id, "pip"), ["install", "first==1.0"])
                done.wait()
                let made = withDataRoot(child) { PythonUserEnv.current() }
                check("TV73", "a first pip on an empty profile does not hold the change lock while it waits for the environment lock (one lock order with removal)",
                      box.held != nil && box.gotChange && firstPip.status == 0 && made.map { PythonUserEnv.userLayer($0.dir) } == ["first==1.0"],
                      "\(box.gotChange) \(firstPip.status) \(firstPip.err)")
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
                // Round 8: an interpreter option that takes a value before `-m pip`.
                let p4 = try runTool(py, ["--check-hash-based-pycs", "always", "-m", "pip", "install", "bar"])
                let p5 = try runTool(py, ["-X", "dev", "--unknown-long", "x", "-m", "pip", "install", "bar"])
                // Round 10 (coordinator): interpreter options read like CPython's;
                // a script's or `-c` code's own `-m pip` arguments are not pip.
                let q1 = try runTool(py, ["tool.py", "-m", "pip"])
                let q2 = try runTool(py, ["-X", "dev", "-m", "pip", "install", "bar"])
                let q3 = try runTool(py, ["-c", "x", "-m", "pip"])
                let q4 = try runTool(py, ["-Ibm", "pip", "install", "bar"])
                let q5 = try runTool(py, ["-m", "ensurepip", "--upgrade"])
                let q6 = try runTool(py, ["-m", "ensurepip.__main__", "--upgrade"])
                rebuilding?.release()
                check("TV44", "while a rebuild holds the change lock, pip, `python3 -m pip` and `python3 --check-hash-based-pycs always -m pip` exit 75 with the reason; python3 still runs",
                      rebuilding != nil && p1.status == PackRun.exitInstalling && p1.err.contains("being moved") && p2.status == PackRun.exitInstalling
                      && p4.status == PackRun.exitInstalling && p5.status == PackRun.exitInstalling
                      && p3.status == 0 && p3.out.contains("fakepy ok"), p1.err + p2.err + p3.out + p4.out + p4.err + p5.out + p5.err)
                let units: [([String], Bool)] = [
                    (["-m", "pip"], true), (["-mpip"], true), (["-Ibm", "pip"], true), (["-Wignore", "-m", "pip"], true),
                    (["-W", "ignore", "-m", "pip"], true), (["-X", "dev", "-mpip"], true), (["--check-hash-based-pycs", "always", "-m", "pip"], true),
                    (["-m", "ensurepip"], true), (["-m", "ensurepip.__main__", "--upgrade"], true), (["-m", "pip.__main__"], true), (["-m", "pip._internal.cli.main"], true), (["-m", "pip3"], true),
                    (["-Z", "-m", "json.tool"], true), (["--bogus", "tool.py"], true), (["-Iq", "-J"], true),
                    (["tool.py", "-m", "pip"], false), (["-c", "x", "-m", "pip"], false), (["-Ic", "x", "-m", "pip"], false),
                    (["-", "-m", "pip"], false), (["--", "-m", "pip"], false), (["-m", "pipx"], false), (["-m", "json.tool", "-m", "pip"], false),
                    (["-W", "-m", "x.py"], false), ([], false), (["-I"], false), (["--version"], false),
                ]
                let wrong = units.filter { PythonUserEnv.changesPackages("python3", $0.0) != $0.1 }.map { "\($0.0)" }
                check("TV74", "interpreter options read like CPython's: only pip modules in interpreter position (or an unknown option) are a package change; a script's or -c code's `-m pip` arguments run normally during a rebuild",
                      wrong.isEmpty && q1.status == 0 && q1.out.contains("fakepy tool.py -m pip") && q3.status == 0 && q3.out.contains("fakepy -c x -m pip")
                      && q2.status == PackRun.exitInstalling && q4.status == PackRun.exitInstalling
                      && q5.status == PackRun.exitInstalling && q6.status == PackRun.exitInstalling,
                      "\(wrong) q1=\(q1.status) q2=\(q2.status) q3=\(q3.status) q4=\(q4.status) q5=\(q5.status) q6=\(q6.status) \(q1.err) \(q3.err)")
                // A package change running (change lock shared): a rebuild does not start.
                var fx2 = try pythonPin(server: s)
                fx2.pin.version = "3.14.11"
                use([fx2.pin])
                _ = try install(PythonPack.id)
                let changing = withDataRoot(child) { UserEnvLock.take(PythonUserEnv.changeLockFile, exclusive: false) }
                let before = withDataRoot(child) { PythonUserEnv.current()?.id }
                let venvLog = group.appendingPathComponent("venv-calls-tv45.log")
                try? FileManager.default.removeItem(at: venvLog)
                setenv("FAKEPY_VENV_LOG", venvLog.path, 1)
                let r = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                unsetenv("FAKEPY_VENV_LOG")
                let venvCalls = (try? String(contentsOf: venvLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
                changing?.release()
                check("TV45", "while a package change runs, a rebuild does not start (busy, no environment built at all; nothing switched, no half environment)",
                      r == .busy && venvCalls == 0 && withDataRoot(child) { PythonUserEnv.current()?.id == before && PythonUserEnv.ids() == [before ?? "-"] }, "\(r)")
                // Round 8: a change while the rebuild builds (outside the launchers, then through one)
                // moves the snapshot; the rebuild starts again from a fresh one, nothing is merged.
                let gate = group.appendingPathComponent("switch-gate").path
                let (proc, out) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_PAUSE": "user-env-before-switch:\(gate)"])
                let reached = waitFor(30) { FileManager.default.fileExists(atPath: gate + ".reached") }
                if let cur = withDataRoot(child, { PythonUserEnv.current() }) { try distInfo(cur.dir, "sneaky", "1.0") }
                FileManager.default.createFile(atPath: gate, contents: Data())
                let res = childResult(proc, out)
                let after = withDataRoot(child) { PythonUserEnv.current() }
                check("TV46", "a change made outside the launchers while the rebuild builds: that build is not switched; the rebuild starts again and the new environment has it",
                      reached && res.contains("rebuilt(reinstalled: 2)") && after?.id != before && after.map { PythonUserEnv.userLayer($0.dir) } == ["foo==1.2", "sneaky==1.0"],
                      "\(res) \(String(describing: after?.id)) \(after.map { PythonUserEnv.userLayer($0.dir) } ?? [])")
                // Through a launcher: the generation moves (the metadata might not differ yet).
                var fx3 = try pythonPin(server: s)
                fx3.pin.version = "3.14.12"
                use([fx3.pin])
                _ = try install(PythonPack.id)
                let gate2 = group.appendingPathComponent("switch-gate2").path
                let before2 = withDataRoot(child) { PythonUserEnv.current() }
                let g0 = before2.map { e in withDataRoot(child) { PythonUserEnv.generation(e.id) } } ?? -1
                let (proc2, out2) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_PAUSE": "user-env-before-switch:\(gate2)"])
                let reached2 = waitFor(30) { FileManager.default.fileExists(atPath: gate2 + ".reached") }
                let during = try runTool(pip, ["install", "mid==1.0"])
                let g1 = before2.map { e in withDataRoot(child) { PythonUserEnv.generation(e.id) } } ?? -1
                FileManager.default.createFile(atPath: gate2, contents: Data())
                let res2 = childResult(proc2, out2)
                let after2 = withDataRoot(child) { PythonUserEnv.current() }
                check("TV66", "pip through a launcher while the rebuild builds is allowed, moves the generation, and the rebuild starts again with it",
                      reached2 && during.status == 0 && g1 == g0 + 1 && res2.contains("rebuilt(reinstalled: 3)")
                      && after2.map { PythonUserEnv.userLayer($0.dir) } == ["foo==1.2", "mid==1.0", "sneaky==1.0"],
                      "\(during.status) \(g0)->\(g1) \(res2) \(after2.map { PythonUserEnv.userLayer($0.dir) } ?? [])")
                // Round 8: a launcher run that moves only the generation (no package
                // metadata changes) still discards the first candidate.
                var fx5 = try pythonPin(server: s)
                fx5.pin.version = "3.14.15"
                use([fx5.pin])
                _ = try install(PythonPack.id)
                let gate3 = group.appendingPathComponent("switch-gate3").path
                let before3 = withDataRoot(child) { PythonUserEnv.current() }
                let meta0 = before3.flatMap { e in withDataRoot(child) { try? PythonUserEnv.snapshot(e, python: e.python).get().listing } }
                let (proc3, out3) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_PAUSE": "user-env-before-switch:\(gate3)"])
                let reached3 = waitFor(30) { FileManager.default.fileExists(atPath: gate3 + ".reached") }
                // The retry pauses at the same point again: it recreates `.reached`.
                try? FileManager.default.removeItem(atPath: gate3 + ".reached")
                let genOnly = try runTool(pip, ["--version"])
                let meta1 = before3.flatMap { e in withDataRoot(child) { try? PythonUserEnv.snapshot(e, python: e.python).get().listing } }
                // The retry pauses again at the same point: let it through.
                FileManager.default.createFile(atPath: gate3, contents: Data())
                let res3 = childResult(proc3, out3)
                let again = FileManager.default.fileExists(atPath: gate3 + ".reached")
                check("TV68", "a launcher run that moves only the generation while the rebuild builds: the first candidate is discarded and the rebuild starts again",
                      reached3 && genOnly.status == 0 && meta0 != nil && meta0 == meta1 && again && res3.contains("rebuilt(reinstalled: 3)"),
                      "\(genOnly.status) meta-same=\(meta0 == meta1) retried=\(again) \(res3)")
                // Round 8: an in-place edit of a direct_url.json while the rebuild
                // builds changes the user layer: the switch uses the final one.
                if let cur = withDataRoot(child, { PythonUserEnv.current() }) {
                    try distInfo(cur.dir, "demo", "1.0", direct: #"{"url":"https://example.invalid/a.zip"}"#)
                }
                var fx6 = try pythonPin(server: s)
                fx6.pin.version = "3.14.16"
                use([fx6.pin])
                _ = try install(PythonPack.id)
                let gate4 = group.appendingPathComponent("switch-gate4").path
                let (proc4, out4) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_PAUSE": "user-env-before-switch:\(gate4)"])
                let reached4 = waitFor(30) { FileManager.default.fileExists(atPath: gate4 + ".reached") }
                if let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    let f = sp.appendingPathComponent("demo-1.0.dist-info/direct_url.json")
                    if let h = FileHandle(forWritingAtPath: f.path) {       // same file, same folder entries
                        h.truncateFile(atOffset: 0)
                        h.write(Data(#"{"url":"https://example.invalid/b.zip"}"#.utf8))
                        h.closeFile()
                    }
                }
                FileManager.default.createFile(atPath: gate4, contents: Data())
                let res4 = childResult(proc4, out4)
                let layer4 = withDataRoot(child) { PythonUserEnv.current().map { PythonUserEnv.userLayer($0.dir) } } ?? []
                check("TV69", "an in-place direct_url.json edit while the rebuild builds: the new environment has the edited requirement, not the snapshot's",
                      reached4 && res4.contains("rebuilt(") && layer4.contains("demo @ https://example.invalid/b.zip")
                      && !layer4.contains("demo @ https://example.invalid/a.zip"), "\(res4) \(layer4)")
                // Round 8: a failure is not recorded from an obsolete snapshot.
                if let cur = withDataRoot(child, { PythonUserEnv.current() }) { try distInfo(cur.dir, "nowheel_thing", "1.0") }
                var fx7 = try pythonPin(server: s)
                fx7.pin.version = "3.14.17"
                use([fx7.pin])
                _ = try install(PythonPack.id)
                withDataRoot(child) { PythonUserEnv.saveState(nil) }
                let gate5 = group.appendingPathComponent("switch-gate5").path
                let (proc5, out5) = try startChild(["--op", "user-env-rebuild"], env: ["BRIGLIA_PACK_TEST_PAUSE": "user-env-before-switch:\(gate5)"])
                let reached5 = waitFor(30) { FileManager.default.fileExists(atPath: gate5 + ".reached") }
                let un = try runTool(pip, ["uninstall", "-y", "nowheel_thing"])
                FileManager.default.createFile(atPath: gate5, contents: Data())
                let res5 = childResult(proc5, out5)
                let state5 = withDataRoot(child) { PythonUserEnv.loadState() }
                let auto = withDataRoot(child) { PythonUserEnv.rebuild(table: table) }
                check("TV70", "a reinstall failure for a package uninstalled while the rebuild built is not recorded: the rebuild starts again and switches; no hold",
                      reached5 && un.status == 0 && res5.contains("rebuilt(") && state5 == nil && auto != .held, "\(un.status) \(res5) \(String(describing: state5)) \(auto)")
                // Round 8: an unreadable package listing is never read as "no packages".
                var fx8 = try pythonPin(server: s)
                fx8.pin.version = "3.14.18"
                use([fx8.pin])
                _ = try install(PythonPack.id)
                if getuid() != 0, let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    // Each case: the rebuild fails, says why, and `current` stays.
                    func refused(_ what: String, _ path: String, _ mode: mode_t, _ restore: mode_t) {
                        chmod(path, mode)
                        let r = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                        let still = withDataRoot(child) { PythonUserEnv.current()?.id }
                        chmod(path, restore)
                        check("TV71\(what)", "a package listing that cannot be read completely (\(what)): the rebuild fails and the environment stays as it is (never an empty or changed one)",
                              { if case .failed(let w) = r { return w.contains("cannot be read completely") }; return false }() && still == cur.id,
                              "\(r) \(String(describing: still))")
                    }
                    refused("a", sp.path, 0o311, 0o755)                                                    // site-packages not listable
                    refused("b", sp.deletingLastPathComponent().path, 0o600, 0o755)                         // its parent not searchable
                    let du = sp.appendingPathComponent("demo-1.0.dist-info/direct_url.json").path
                    refused("c", du, 0o000, 0o600)                                                          // a direct_url.json not readable
                } else {
                    check("TV71a", "a package listing that cannot be read completely (skipped: running as root, where permissions do not block reading)", true, "")
                }
                // Round 9: an empty sibling `lib/python3.*` does not hide the real site-packages.
                func snapOf(_ e: PythonUserEnv.Env) -> Result<PythonUserEnv.Snapshot, PythonUserEnv.ListFailure> {
                    withDataRoot(child) { PythonUserEnv.snapshot(e, python: e.python) }
                }
                func refusal(_ r: Result<PythonUserEnv.Snapshot, PythonUserEnv.ListFailure>) -> String? {
                    if case .failure(let f) = r { return f.reason }
                    return nil
                }
                if let cur = withDataRoot(child, { PythonUserEnv.current() }) {
                    let sib = cur.dir.appendingPathComponent("lib/python3.13", isDirectory: true)
                    try FileManager.default.createDirectory(at: sib, withIntermediateDirectories: true)
                    let snap = try? snapOf(cur).get()
                    let layer = PythonUserEnv.layer(cur.dir)
                    try? FileManager.default.removeItem(at: sib)
                    check("TV75", "an empty sibling lib/python3.13 beside the real site-packages: the listing reads the same, non-empty layer status shows",
                          snap != nil && snap?.listing.entries == layer && layer.contains { $0.name == "demo" }, "\(String(describing: snap?.listing.entries)) \(layer)")
                }
                // Round 12: states the environment's own metadata reader reports as
                // incomplete or inconsistent are refused cleanly, by name.
                if let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    // A project folder without its METADATA (a pip interrupted mid-install).
                    let half = sp.appendingPathComponent("halfdone-1.0.dist-info", isDirectory: true)
                    try FileManager.default.createDirectory(at: half, withIntermediateDirectories: true)
                    let s1 = snapOf(cur)
                    let r1 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                    let still1 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(half)
                    check("TV76", "a project folder without METADATA (an interrupted install): the listing fails naming it, the rebuild fails and `current` stays",
                          refusal(s1)?.contains("halfdone") == true && { if case .failed(let w) = r1 { return w.contains("halfdone") }; return false }() && still1 == cur.id,
                          "\(s1) \(r1)")
                    // Two metadata folders for one project.
                    try distInfo(cur.dir, "twin", "1.0")
                    try distInfo(cur.dir, "twin", "2.0")
                    let s7 = snapOf(cur)
                    PacksFixture.forceRemove(sp.appendingPathComponent("twin-1.0.dist-info"))
                    PacksFixture.forceRemove(sp.appendingPathComponent("twin-2.0.dist-info"))
                    check("TV79", "two metadata folders for one project (twin 1.0 and 2.0): the listing fails naming it instead of choosing one",
                          refusal(s7)?.contains("twin") == true, "\(s7)")
                    // Sources pip cannot install again exactly: named, never guessed.
                    try distInfo(cur.dir, "subpkg", "1.0", direct: #"{"url":"file:///w/repo","dir_info":{},"subdirectory":"packages/core"}"#)
                    try distInfo(cur.dir, "edpkg", "1.0", direct: #"{"url":"file:///w/ed","dir_info":{"editable":true}}"#)
                    let s8 = try? snapOf(cur).get()
                    let count8 = PythonUserEnv.installedCount(cur.dir)
                    let r8 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                    let still8 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(sp.appendingPathComponent("subpkg-1.0.dist-info"))
                    PacksFixture.forceRemove(sp.appendingPathComponent("edpkg-1.0.dist-info"))
                    check("TV80", "an editable install and one from a subdirectory are not requirements; the listing names them, and the rebuild keeps the environment naming them as not reinstalled",
                          s8 != nil && !(s8?.listing.entries.contains { $0.name == "subpkg" || $0.name == "edpkg" } ?? true)
                          && s8?.listing.unreproducible == ["edpkg (an editable install)", "subpkg (installed from a subdirectory)"]
                          && { if case .keptOld(let f) = r8 { return f.contains("edpkg (an editable install)") && f.contains("subpkg (installed from a subdirectory)") }; return false }()
                          && still8 == cur.id && count8 == (s8?.listing.entries.count ?? -9) + 2,
                          "\(String(describing: s8?.listing)) \(r8)")
                    // The counter must end within its limit, and its increment cannot overflow.
                    let gfile = withDataRoot(child) { PythonUserEnv.generationFile(cur.id) }
                    let saved = FileManager.default.contents(atPath: gfile.path)
                    try Data(("1" + String(repeating: " ", count: 16 * 1024) + "x").utf8).write(to: gfile)
                    let padded = withDataRoot(child) { try? PythonUserEnv.generationChecked(cur.id) }
                    try Data("\(Int.max)\n".utf8).write(to: gfile)
                    let atMax = withDataRoot(child) { PythonUserEnv.bumpGeneration(cur.id) }
                    let stillMax = withDataRoot(child) { try? PythonUserEnv.generationChecked(cur.id) }
                    if let saved { try saved.write(to: gfile) } else { try? FileManager.default.removeItem(at: gfile) }
                    check("TV81", "a counter that does not end within its limit is unreadable (never a prefix); an increment at the largest value fails instead of trapping",
                          padded == nil && !atMax && stillMax == Int.max, "\(String(describing: padded)) \(atMax) \(String(describing: stillMax))")
                    // A stray file named like a project folder.
                    let ghost = sp.appendingPathComponent("ghost-1.0.dist-info")
                    FileManager.default.createFile(atPath: ghost.path, contents: Data())
                    let s3 = snapOf(cur)
                    try? FileManager.default.removeItem(at: ghost)
                    check("TV77", "a regular file named ghost-1.0.dist-info: the listing fails naming it (never a requirement)",
                          refusal(s3)?.contains("ghost") == true, "\(s3)")
                    // An unreadable change counter never reads as 0.
                    if getuid() != 0 {
                        _ = try runTool(pip, ["--version"])
                        let gf = withDataRoot(child) { PythonUserEnv.generationFile(cur.id) }
                        chmod(gf.path, 0o000)
                        let s4 = snapOf(cur)
                        let bump = try runTool(pip, ["--version"])
                        chmod(gf.path, 0o600)
                        let g4 = withDataRoot(child) { try? PythonUserEnv.generationChecked(cur.id) }
                        check("TV78", "an unreadable change counter: the snapshot fails and a launcher pip run is refused; the counter is never restarted from 0",
                              refusal(s4)?.contains("change counter") == true && bump.status == PackRun.exitInstalling && bump.err.contains("change counter") && (g4 ?? 0) >= 1,
                              "\(s4) \(bump.status) \(bump.err) \(String(describing: g4))")
                    } else {
                        check("TV78", "an unreadable change counter (skipped: running as root)", true, "")
                    }
                    // Round 12: a pip install cut off after METADATA but before RECORD.
                    let cutoff = sp.appendingPathComponent("cutoff-1.0.dist-info", isDirectory: true)
                    try FileManager.default.createDirectory(at: cutoff, withIntermediateDirectories: true)
                    try Data("Metadata-Version: 2.1\nName: cutoff\nVersion: 1.0\n\n".utf8).write(to: cutoff.appendingPathComponent("METADATA"))
                    let s82 = snapOf(cur)
                    let r82 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                    let still82 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(cutoff)
                    // Round 13: a later cutoff, the wheel's own RECORD copied but the install not finished.
                    let late = sp.appendingPathComponent("latecut-1.0.dist-info", isDirectory: true)
                    try FileManager.default.createDirectory(at: late, withIntermediateDirectories: true)
                    try Data("Metadata-Version: 2.1\nName: latecut\nVersion: 1.0\n\n".utf8).write(to: late.appendingPathComponent("METADATA"))
                    try Data("latecut/__init__.py,sha256=x,0\nlatecut-1.0.dist-info/METADATA,,\n".utf8).write(to: late.appendingPathComponent("RECORD"))
                    let s82b = snapOf(cur)
                    PacksFixture.forceRemove(late)
                    check("TV82", "an install cut off after METADATA (no RECORD): the listing refuses naming it; the rebuild fails and `current` stays",
                          refusal(s82)?.contains("cutoff") == true && refusal(s82)?.contains("RECORD") == true
                          && refusal(s82b)?.contains("latecut") == true && refusal(s82b)?.contains("not finished") == true
                          && { if case .failed(let w) = r82 { return w.contains("cutoff") }; return false }() && still82 == cur.id, "\(s82) \(r82)")
                    // Round 12: a local project that moved on to 2.0 is not "reinstalled" as 1.0.
                    try distInfo(cur.dir, "localpkg", "1.0", direct: #"{"url":"file:///w/localpkg-v2","dir_info":{}}"#)
                    let r83 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                    let still83 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(sp.appendingPathComponent("localpkg-1.0.dist-info"))
                    check("TV83", "a direct install whose source now builds another version: not counted as reinstalled; the environment stays, naming it",
                          { if case .keptOld(let f) = r83 { return f.contains("localpkg @ file:///w/localpkg-v2") }; return false }() && still83 == cur.id, "\(r83)")
                    // Round 12: the recorded archive digest is enforced.
                    let aaaa = String(repeating: "a", count: 64)
                    try distInfo(cur.dir, "hashpkg", "1.0", direct: #"{"url":"https://example.invalid/otherbuild/h.whl","archive_info":{"hashes":{"sha256":""# + aaaa + #""}}}"#)
                    let s84 = try? snapOf(cur).get()
                    let r84 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                    PacksFixture.forceRemove(sp.appendingPathComponent("hashpkg-1.0.dist-info"))
                    check("TV84", "an archive install keeps its recorded digest (`#sha256=` in the requirement); another build with the same name and version is not counted as reinstalled",
                          s84?.listing.entries.contains { $0.line == "hashpkg @ https://example.invalid/otherbuild/h.whl#sha256=\(aaaa)" } == true
                          && { if case .keptOld(let f) = r84 { return f.contains { $0.hasPrefix("hashpkg @ ") } }; return false }(), "\(String(describing: s84?.listing.entries)) \(r84)")
                    // Round 14: a pip setting that adds a project (PIP_REQUIREMENT) fails the build.
                    let extraReq = group.appendingPathComponent("extra-requirements.txt")
                    try Data("extrapkg==1.0\n".utf8).write(to: extraReq)
                    setenv("PIP_REQUIREMENT", extraReq.path, 1)
                    let r92 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    unsetenv("PIP_REQUIREMENT")
                    let still92 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    check("TV92", "a pip setting adds a project nobody recorded (PIP_REQUIREMENT): the rebuild fails naming it, also with --accept-missing",
                          { if case .failed(let w) = r92 { return w.contains("extrapkg") }; return false }() && still92 == cur.id, "\(r92)")
                    if getuid() != 0 {
                        // Round 12: an unreadable candidate is a failed build, even with --accept-missing.
                        try distInfo(cur.dir, "zlocksp", "1.0")
                        let r85 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                        let still85 = withDataRoot(child) { PythonUserEnv.current()?.id }
                        PacksFixture.forceRemove(sp.appendingPathComponent("zlocksp-1.0.dist-info"))
                        for id in withDataRoot(child, { PythonUserEnv.ids() }) {
                            if let csp = withDataRoot(child, { PythonUserEnv.sitePackages(PythonUserEnv.envDir(id)) }) { chmod(csp.path, 0o755) }
                            let lib = withDataRoot(child) { PythonUserEnv.envDir(id).appendingPathComponent("lib/python3.14/site-packages") }
                            chmod(lib.path, 0o755)
                        }
                        check("TV85", "a new environment whose packages cannot be listed is a failed build (never published as \"nothing installed\"), also with --accept-missing",
                              { if case .failed(let w) = r85 { return w.contains("cannot be read") }; return false }() && still85 == cur.id, "\(r85)")
                        // Round 12: an error checking the old Python is not a confirmed removal.
                        let use = PackStorePaths.genSidecar(cur.info.base.pin, cur.info.base.generation, "use")
                        try distInfo(cur.dir, "edpkg2", "1.0", direct: #"{"url":"file:///w/ed2","dir_info":{"editable":true}}"#)
                        chmod(use.path, 0o000)
                        let r86 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                        chmod(use.path, 0o600)
                        let still86 = withDataRoot(child) { PythonUserEnv.current()?.id }
                        PacksFixture.forceRemove(sp.appendingPathComponent("edpkg2-1.0.dist-info"))
                        check("TV86", "the old Python's lock cannot be opened: the rebuild fails naming the check and keeps the environment (never drops the editable project)",
                              { if case .failed(let w) = r86 { return w.contains("could not be checked") }; return false }() && still86 == cur.id, "\(r86)")
                    } else {
                        check("TV85", "an unreadable new environment (skipped: running as root)", true, "")
                        check("TV86", "an unreadable old-Python lock (skipped: running as root)", true, "")
                    }
                }
                // (TV72, the failed folder sync after the rename, has its own group since the gate: its
                // planted bug deletes the live environment, which would break the setup of later checks.)
                _ = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                // Round 12: with --accept-missing, a project present as another version is removed, not published.
                var fx9 = try pythonPin(server: s)
                fx9.pin.version = "3.14.19"
                use([fx9.pin])
                _ = try install(PythonPack.id)
                if let cur = withDataRoot(child, { PythonUserEnv.current() }) {
                    try distInfo(cur.dir, "localpkg", "1.0", direct: #"{"url":"file:///w/localpkg-v2","dir_info":{}}"#)
                }
                let r87 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                let now87 = withDataRoot(child) { PythonUserEnv.current() }
                let have87 = now87.map { PythonUserEnv.layer($0.dir).map(\.name) } ?? ["?"]
                check("TV87", "--accept-missing with a project that rebuilt as another version: it is removed from the new environment and named, never published as 2.0",
                      { if case .switchedWithout(let f) = r87 { return f.contains("localpkg @ file:///w/localpkg-v2") }; return false }() && !have87.contains("localpkg")
                      && now87?.info.base == PythonPack.readySelection(table)?.gen, "\(r87) \(have87)")
                // Round 13: the old Python checked from its known paths (a pack folder that cannot be listed is not "gone").
                if getuid() != 0, let base = withDataRoot(child, { PythonUserEnv.current()?.info.base }) {
                    let pdir = PackStorePaths.packDir(base.pin.pack)
                    var st = stat(); _ = stat(pdir.path, &st)
                    chmod(pdir.path, 0o311)
                    let state = PythonUserEnv.baseState(base)
                    chmod(pdir.path, st.st_mode & 0o7777)
                    check("TV90", "the old Python's pack folder cannot be listed but its known paths can: still usable (never \"gone\")", state == .usable, "\(state)")
                } else {
                    check("TV90", "an unlistable pack folder (skipped: running as root)", true, "")
                }
                var fx10 = try pythonPin(server: s)
                fx10.pin.version = "3.14.20"
                use([fx10.pin])
                _ = try install(PythonPack.id)
                if getuid() != 0, let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    // Round 13: the listing after removing a mismatched project must succeed too.
                    try distInfo(cur.dir, "zlockun", "1.0", direct: #"{"url":"file:///w/zlockun-v2","dir_info":{}}"#)
                    let r89 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    let still89 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(sp.appendingPathComponent("zlockun-1.0.dist-info"))
                    for id in withDataRoot(child, { PythonUserEnv.ids() }) {
                        chmod(withDataRoot(child) { PythonUserEnv.envDir(id).appendingPathComponent("lib/python3.14/site-packages") }.path, 0o755)
                    }
                    check("TV89", "the final listing (after removing a mismatched project) fails: a failed build, never published, also with --accept-missing",
                          { if case .failed(let w) = r89 { return w.contains("after the reinstall") }; return false }() && still89 == cur.id, "\(r89)")
                } else {
                    check("TV89", "an unlistable candidate after removal (skipped: running as root)", true, "")
                }
                if let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    // Round 13: a pip check that cannot run is not a clean check.
                    try distInfo(cur.dir, "zcheckerr", "1.0")
                    let r91 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    let still91 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(sp.appendingPathComponent("zcheckerr-1.0.dist-info"))
                    check("TV91", "pip check cannot run (and names no problem): the rebuild fails and the environment stays, also with --accept-missing",
                          { if case .failed(let w) = r91 { return w.contains("pip check") }; return false }() && still91 == cur.id, "\(r91)")
                    // Round 14: a pip check stopped by a signal after one (old) problem is not a result.
                    try distInfo(cur.dir, "zcheckkill", "1.0")
                    let r93 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    let still93 = withDataRoot(child) { PythonUserEnv.current()?.id }
                    PacksFixture.forceRemove(sp.appendingPathComponent("zcheckkill-1.0.dist-info"))
                    check("TV93", "pip check killed after reporting one problem: an unfinished check, the rebuild fails and the environment stays",
                          { if case .failed(let w) = r93 { return w.contains("did not finish") }; return false }() && still93 == cur.id, "\(r93)")
                    // Round 14: a versions folder that cannot be listed never gives the id `current` names.
                    if getuid() != 0 {
                        let vdir = withDataRoot(child) { PythonUserEnv.versionsDir }
                        var vst = stat(); _ = stat(vdir.path, &vst)
                        chmod(vdir.path, 0o300)
                        let r94 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true) }
                        chmod(vdir.path, vst.st_mode & 0o7777)
                        let now94 = withDataRoot(child) { PythonUserEnv.current() }
                        check("TV94", "the folder of environments cannot be listed: the rebuild fails before making anything, and `current` still names its complete environment",
                              { if case .failed(let w) = r94 { return w.contains("cannot be listed") }; return false }() && now94?.id == cur.id, "\(r94) \(String(describing: now94?.id))")
                    } else {
                        check("TV94", "an unlistable folder of environments (skipped: running as root)", true, "")
                    }
                    // Round 13: a retry that installed another version and then failed is still compared and removed.
                    try distInfo(cur.dir, "localfail", "1.0", direct: #"{"url":"file:///w/localfail-v2fail","dir_info":{}}"#)
                    try distInfo(cur.dir, "nowheel_q", "1.0")
                    let r88 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    let now88 = withDataRoot(child) { PythonUserEnv.current() }
                    let have88 = now88.map { PythonUserEnv.layer($0.dir).map(\.name) } ?? ["?"]
                    check("TV88", "a one-at-a-time retry that half-installed 2.0 and failed: compared anyway, removed, and named; never published as 2.0",
                          { if case .switchedWithout(let f) = r88 { return f.contains("localfail @ file:///w/localfail-v2fail") && f.contains("nowheel_q==1.0") }; return false }()
                          && !have88.contains("localfail") && now88?.info.base == PythonPack.readySelection(table)?.gen, "\(r88) \(have88)")
                }
                // Round 16: a pip setting installs an editable copy of a recorded project; with
                // --accept-missing it is removed, never published while reported omitted.
                var fx11 = try pythonPin(server: s)
                fx11.pin.version = "3.14.21"
                use([fx11.pin])
                _ = try install(PythonPack.id)
                if let cur = withDataRoot(child, { PythonUserEnv.current() }) {
                    try distInfo(cur.dir, "edsame", "1.0")
                    try distInfo(cur.dir, "keepme", "1.0")
                    let edReq = group.appendingPathComponent("editable-requirements.txt")
                    try Data("editable:edsame\nkeepme==1.0\n".utf8).write(to: edReq)
                    setenv("PIP_REQUIREMENT", edReq.path, 1)
                    let r95 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    unsetenv("PIP_REQUIREMENT")
                    let now95 = withDataRoot(child) { PythonUserEnv.current() }
                    let names95: [String] = now95.flatMap { e in (try? PythonUserEnv.listing(e.dir, python: e.python).get())?.names } ?? ["?"]
                    check("TV95", "a pip setting installs an editable copy of a recorded project: with --accept-missing it is removed and named, never published while reported omitted",
                          { if case .switchedWithout(let f) = r95 { return f.contains("edsame==1.0") && !f.contains("keepme==1.0") }; return false }() && !names95.contains("edsame")
                          && names95.contains("keepme")
                          && now95?.info.base == PythonPack.readySelection(table)?.gen, "\(r95) \(names95)")
                }
                // Round 16b (final review): a requirement in pip's configuration file never widens the cleanup.
                var fx12 = try pythonPin(server: s)
                fx12.pin.version = "3.14.22"
                use([fx12.pin])
                _ = try install(PythonPack.id)
                // Never the person's real pip.conf: on a Mac the selftest's home must be a scratch one.
                var scratchHome = true
                #if os(macOS)
                if let pw = getpwuid(getuid()), NSHomeDirectory() == String(cString: pw.pointee.pw_dir) { scratchHome = false }
                #endif
                if !scratchHome { setupFailed("m2b python env changes", "TV97 needs a scratch home (HOME/CFFIXED_USER_HOME)") }
                if scratchHome, let cur = withDataRoot(child, { PythonUserEnv.current() }) {
                    try distInfo(cur.dir, "keepme2", "1.0")
                    try distInfo(cur.dir, "cfgpkg", "1.0", direct: #"{"url":"file:///w/cfgpkg-v2","dir_info":{}}"#)
                    let cfReq = group.appendingPathComponent("config-requirements.txt")
                    try Data("keepme2==1.0\n".utf8).write(to: cfReq)
                    // The user's own pip.conf (HOME is the selftest's scratch home).
                    let confDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".config/pip", isDirectory: true)
                    try FileManager.default.createDirectory(at: confDir, withIntermediateDirectories: true)
                    let conf = confDir.appendingPathComponent("pip.conf")
                    try Data("[global]\nrequirement = \(cfReq.path)\n".utf8).write(to: conf)
                    let r97 = withDataRoot(child) { PythonUserEnv.rebuild(table: table, force: true, acceptMissing: true) }
                    try? FileManager.default.removeItem(at: conf)
                    let now97 = withDataRoot(child) { PythonUserEnv.current() }
                    let names97: [String] = now97.flatMap { e in (try? PythonUserEnv.listing(e.dir, python: e.python).get())?.names } ?? ["?"]
                    check("TV97", "a requirement in the user's pip configuration file never widens the cleanup: the mismatched cfgpkg is removed, keepme2 stays",
                          { if case .switchedWithout(let f) = r97 { return f.contains("cfgpkg @ file:///w/cfgpkg-v2") && !f.contains("keepme2==1.0") }; return false }()
                          && names97.contains("keepme2") && !names97.contains("cfgpkg"), "\(r97) \(names97)")
                }
                // One-at-a-time installs that undo each other are not a success.
                var fx4 = try pythonPin(server: s)
                fx4.pin.version = "3.14.13"
                use([fx4.pin])
                _ = try install(PythonPack.id)
                if let cur = withDataRoot(child, { PythonUserEnv.current() }), let sp = PythonUserEnv.sitePackages(cur.dir) {
                    PacksFixture.forceRemove(sp.appendingPathComponent("mid-1.0.dist-info"))
                    PacksFixture.forceRemove(sp.appendingPathComponent("sneaky-1.0.dist-info"))
                    for (n, v) in [("zbumper", "1.0"), ("nowheel_x", "1.0")] { try distInfo(cur.dir, n, v) }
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
