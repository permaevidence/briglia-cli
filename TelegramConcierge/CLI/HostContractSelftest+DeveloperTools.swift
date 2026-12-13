import Foundation

/// Exercise the actual command entry points, including anything run before
/// dispatch. Both the shims and the developer targets are fixtures.
enum HostContractDeveloperTools {
    static func run(_ log: HostCheckLog) {
        #if os(macOS)
        guard PackSeams.isDev else {
            log.check("DT0 developer-tools isolation requires a development build", false)
            return
        }
        do { try checkCommands(log) }
        catch { log.check("DT0 developer tool fixture", false, "\(error)") }
        #else
        log.check("DT0 Linux keeps its normal executable paths", PackCLT.resolved("/usr/bin/python3") == "/usr/bin/python3")
        #endif
    }

    #if os(macOS)
    private static func checkCommands(_ log: HostCheckLog) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dt-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let bin = root.appendingPathComponent("usr/bin")
        let aliases = root.appendingPathComponent("links")
        let dev = root.appendingPathComponent("Xcode.app/Contents/Developer/usr/bin")
        let opened = root.appendingPathComponent("shim-ran")
        let ran = root.appendingPathComponent("python-ran")
        for dir in [bin, aliases] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }

        func executable(_ file: URL, _ body: String) throws {
            try Data((body + "\n").utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        func script(_ file: URL, recording: URL) throws {
            try executable(file, TestToolShims.pythonHeader + "echo \"$*\" >> \(RuntimeFS.shellQuote(recording.path))\necho 3")
        }
        for name in PackCLT.placeholderNames + ["python", "pip"] {
            try script(bin.appendingPathComponent(name), recording: opened)
        }
        try fm.createSymbolicLink(at: aliases.appendingPathComponent("python3.14"),
                                  withDestinationURL: bin.appendingPathComponent("python3"))

        TestToolShims.ensure()
        var env = HostContractLab.cleanEnvironment(root: root.path)
        env["CFFIXED_USER_HOME"] = root.path
        env["XDG_CACHE_HOME"] = root.path + "/cache"
        env["DEVELOPER_DIR"] = root.path + "/Xcode.app"
        env.removeValue(forKey: "VIRTUAL_ENV")
        env["PATH"] = bin.path + ":" + aliases.path
        env["BRIGLIA_PYTHON_TEST_BASE_DIRS"] = env["PATH"]
        env["BRIGLIA_PACK_TEST_CLT_BIN"] = bin.path
        env["BRIGLIA_TOOLCHAIN_PATH"] = bin.path
        env["BRIGLIA_NODE_TEST_SHARED_DIRS"] = bin.path
        let apps = root.appendingPathComponent("apps.json")
        try Data(#"{"roots":[],"launchServices":false}"#.utf8).write(to: apps)
        env[MacAppSeams.key] = apps.path
        TestToolShims.carry(into: &env)

        func child(_ args: [String], input: String? = nil) -> HostContractLab.Result {
            HostContractLab.run([HostContractLab.selfPath] + args, environment: env, input: input, timeout: 30)
        }
        func untouched() -> Bool { !fm.fileExists(atPath: opened.path) }
        func python(_ result: HostContractLab.Result, present: Bool) -> Bool {
            guard result.status == 0,
                  let row = HostContractLab.lastJSONLine(result.output)?["python3"] as? [String: Bool] else { return false }
            return row["present"] == present && row["pip_ok"] == present
        }
        let status = child(["setup-api", "status"])
        log.check("DT1 setup-api status reports no Python or pip without running Apple's shim",
                  python(status, present: false) && untouched(), status.output)
        let discover = child(["setup-api", "discover"])
        log.check("DT2 discover reads stored facts without a tool probe",
                  discover.status == 0 && HostContractLab.lastJSONLine(discover.output)?["ok"] as? Bool == true && untouched(), discover.output)
        // Missing the required key: exercises probe dispatch and validation,
        // with no address or credentials and no possible HTTP request.
        let probe = child(["setup-api", "probe"], input: #"{"kind":"openai"}"#)
        log.check("DT3 probe rejects the incomplete request without a shim",
                  HostContractProviderOps.code(HostContractLab.lastJSONLine(probe.output)) == "missing_field" && untouched(), probe.output)
        let doctor = child(["doctor", "--read-only"])
        log.check("DT4 read-only doctor reads machine records without a shim",
                  doctor.status == 0 && doctor.output.contains("Assistants and updates (read-only)") && untouched(), doctor.output)
        let service = child(["service", "status"])
        log.check("DT4b service status reports Linux only without a shim",
                  service.status == 1 && service.output.contains("Linux only") && untouched(), service.output)
        let git = child(["__setsid-exec", "--", "/usr/bin/env", "git", "--version"])
        let swift = child(["__setsid-exec", "--", bin.appendingPathComponent("swift").path, "--version"])
        log.check("DT4c detached launches reject bare git and absolute swift",
                  git.status == 127 && swift.status == 127 && untouched(), git.output + swift.output)
        let server = root.appendingPathComponent("server")
        let direct = root.appendingPathComponent("direct")
        let shim = bin.appendingPathComponent("python3")
        try executable(server, "#!/usr/bin/env python3")
        try executable(direct, "#!\(shim.path)")
        let viaEnv = child(["__setsid-exec", "--", server.path])
        let viaPath = child(["__setsid-exec", "--", direct.path])
        log.check("DT4d script interpreters cannot reach an absent tool through env or an absolute path",
                  viaEnv.status == 127 && viaPath.status == 127 && untouched(), viaEnv.output + viaPath.output)

        let local = root.appendingPathComponent(".venv/bin/python3")
        try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try executable(local, "#!/bin/sh\necho \"local $*\"")
        // As in MCPClient, resolve for a different working directory before
        // handing the command to the detached launcher.
        let relative = ["/usr/bin/env", "PATH=.venv/bin:\(bin.path)", "python3", "server.py"]
        guard let argv = PackCLT.launch(relative, environment: env, cwd: root) else {
            throw PackStoreError("relative PATH did not resolve the local interpreter")
        }
        let project = child(["__setsid-exec", "--"] + argv)
        log.check("DT4e relative PATH uses the child's venv before a later shim",
                  project.status == 0 && project.output.contains("local server.py") && untouched(), project.output)

        let wrapper = aliases.appendingPathComponent("python3")
        let forwarded = root.appendingPathComponent("wrapper-ran")
        try executable(wrapper, "#!/bin/sh\n: > \(RuntimeFS.shellQuote(forwarded.path))\nexec \(RuntimeFS.shellQuote(shim.path)) \"$@\"")
        let wrapped = child(["setup-api", "status"])
        log.check("DT4f passive Python discovery skips a forwarding wrapper",
                  python(wrapped, present: false) && !fm.fileExists(atPath: forwarded.path) && untouched(), wrapped.output)
        try fm.removeItem(at: wrapper)
        if PythonPack.applies() {
            // A previous launch may have recorded the shim while the
            // developer tools were installed. Recheck it on every read.
            let cache = root.appendingPathComponent("d/briglia/runtime/python-user/system-python.json")
            try fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            let stale = PythonUserEnv.SystemPython(path: bin.appendingPathComponent("python3").path, recordedAt: Date())
            try PythonUserEnv.coding.encoder.encode(stale).write(to: cache)
            let pack = child(["toolchain", "status", "python"])
            log.check("DT5 toolchain status sees neither a private pack nor a system Python",
                      pack.status == 0 && pack.output.contains("not installed") && pack.output.contains("system Python: none found")
                      && untouched(), pack.output)
            let json = child(["setup-api", "packs.status"])
            let rows = HostContractLab.lastJSONLine(json.output)?["packs"] as? [[String: Any]]
            log.check("DT6 setup pack readiness reports the absent private Python",
                      json.status == 0 && rows?.first(where: { $0["id"] as? String == "python" })?["state"] as? String == "not_installed"
                      && untouched(), json.output)
            env["BRIGLIA_PACK_TEST_SYSTEM_FALLBACK"] = "1"
            try executable(aliases.appendingPathComponent("pip"), "#!/usr/bin/env python3")
            for name in PythonUserEnv.aliases {
                let fallback = child(["__pack-run", "python", name, "--profile", "default", "--pins", "other", "--", "--version"])
                log.check("DT6b \(name) fallback skips the Apple shim before the pack is installed",
                          fallback.status == PackRun.exitFailure && untouched(), fallback.output)
            }
            env.removeValue(forKey: "BRIGLIA_PACK_TEST_SYSTEM_FALLBACK")
        }

        try fm.createDirectory(at: dev, withIntermediateDirectories: true)
        try script(dev.appendingPathComponent("git"), recording: opened)
        let partial = child(["setup-api", "status"])
        log.check("DT7 git alone does not make the Python shim usable", python(partial, present: false) && untouched(), partial.output)
        let target = dev.appendingPathComponent("python3")
        try fm.createSymbolicLink(at: target, withDestinationURL: bin.appendingPathComponent("python3"))
        let loop = child(["setup-api", "status"])
        log.check("DT8 a developer target linking back to the shim is unavailable", python(loop, present: false) && untouched(), loop.output)
        try fm.removeItem(at: target)
        try script(target, recording: ran)
        let installed = child(["setup-api", "status"])
        let calls = try String(contentsOf: ran, encoding: .utf8)
        log.check("DT9 status runs the selected Python for the version and pip probes",
                  python(installed, present: true) && calls.contains("sys.version_info") && calls.contains("-m pip --version")
                  && untouched(), installed.output)
        let dispatched = child(["__setsid-exec", "--", server.path, "arg"])
        let absolute = child(["__setsid-exec", "--", direct.path, "arg"])
        let scripts = try String(contentsOf: ran, encoding: .utf8)
        log.check("DT9d script interpreters use the installed target and preserve arguments",
                  dispatched.status == 0 && absolute.status == 0 && scripts.contains(server.path + " arg")
                  && scripts.contains(direct.path + " arg") && untouched(), dispatched.output + absolute.output)
        let compiler = root.appendingPathComponent("Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift")
        try fm.createDirectory(at: compiler.deletingLastPathComponent(), withIntermediateDirectories: true)
        try script(compiler, recording: ran)
        let xcode = child(["__setsid-exec", "--", "/usr/bin/env", "swift", "--version"])
        log.check("DT9c bare swift runs the compiler in Xcode's toolchain",
                  xcode.status == 0 && xcode.output.contains("3") && untouched(), xcode.output)
        if PythonPack.applies() {
            let pack = child(["toolchain", "status", "python"])
            log.check("DT9b the same cache entry now names the developer target",
                      pack.status == 0 && pack.output.contains("system Python: " + target.path) && untouched(), pack.output)
        }
    }
    #endif
}
