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
    static func childRole() async {
        let env = ProcessInfo.processInfo.environment
        guard PackSeams.isDev, let home = env["HOME"], let bin = PackCLT.testBin,
              bin == PackStore.realPath(home + "/usr/bin"), bin != "/usr/bin",
              env["DEVELOPER_DIR"] == home + "/Xcode.app", env["XDG_DATA_HOME"] == home + "/d",
              FileManager.default.changeCurrentDirectoryPath(home) else { Foundation.exit(1) }
        let root = URL(fileURLWithPath: home, isDirectory: true)
        let log = HostCheckLog()
        let wrapper = home + "/links/python3"
        log.check("DT4f discovery, cache and agent export reject a forwarding Python",
                  PythonUserEnv.findSystemPython(path: home + "/links", own: []) == nil
                  && PythonUserEnv.loadSystemPython()?.path == wrapper && PythonUserEnv.systemPython() == nil
                  && BashTools.pythonAgentEnv()["BRIGLIA_SYSTEM_PYTHON"] == nil)
        PythonUserEnv.recordSystemPython(PackLaunchers.liveContext(), agentPath: home + "/links:" + bin)
        let refreshed = PythonUserEnv.loadSystemPython()
        log.check("DT4f launcher refresh clears the stale wrapper", refreshed != nil && refreshed?.path == nil)
        let relative = PackCLT.find("python3", on: ".venv/bin")
        log.check("DT4i a relative-only PATH defaults to the current directory",
                  relative != nil && relative.flatMap(PackStore.realPath) == PackStore.realPath(home + "/.venv/bin/python3"))

        guard let pin = NodeRuntime.runtimePin else { Foundation.exit(1) }
        let (candidate, reasons) = await NodeRuntime.acceptableShared(pin: pin, candidates: [bin + "/node", home + "/other/node"])
        log.check("DT4j startup checks both node's env interpreter and npm's absolute interpreter",
                  candidate == nil && reasons == [bin + "/node: version unknown", home + "/other/npm does not run"]
                  && !FileManager.default.fileExists(atPath: home + "/shim-ran"), "\(reasons)")
        let project = RuntimeProcess.runBlocking(bin + "/node", ["--version"], env: ["PATH": "bin"],
                                                 cwd: root.appendingPathComponent(".venv", isDirectory: true), timeout: 5)
        log.check("DT4j runtime probes use the child's PATH and working directory",
                  project.status == 0 && project.stdout == "local \(bin)/node --version\n", project.stdout + project.stderr)
        do {
            try await checkShellProbes(log, root: root, bin: bin, pin: pin)
            let front = root.appendingPathComponent("worker")
            try FileManager.default.createDirectory(at: front, withIntermediateDirectories: false)
            var worker = env
            worker["PATH"] = home + "/other:" + bin
            let path = try PackCLT.workerPath(worker, front: front)
            let git = RuntimeProcess.runBlocking("/bin/sh", ["-c", "exec git --version"], env: ["PATH": path], cwd: root, timeout: 5)
            log.check("DT4k an earlier worker git cannot use an unavailable interpreter",
                      git.status == 127 && git.stderr.contains("git is not installed")
                      && !FileManager.default.fileExists(atPath: home + "/shim-ran"), git.stderr)
            let worktree = WorktreeCommand.git(["status"], in: home, timeout: 5, environment: worker)
            log.check("DT4k worktree Git rejects the same unavailable interpreter",
                      !worktree.ok && worktree.detail == "git is not installed"
                      && !FileManager.default.fileExists(atPath: home + "/shim-ran"), worktree.detail)
            let localGit = root.appendingPathComponent("local-git")
            try FileManager.default.createDirectory(at: localGit, withIntermediateDirectories: false)
            try executable(localGit.appendingPathComponent("git"), "#!/usr/bin/env python3")
            worker["PATH"] = localGit.path + ":" + home + "/shell-good:" + bin
            let usable = WorktreeCommand.git(["status"], in: home, timeout: 5, environment: worker)
            log.check("DT4k worktree Git keeps a usable earlier interpreter and arguments",
                      usable.ok && usable.out == localGit.path + "/git -C " + home + " status", usable.out + usable.detail)
            let links = home + "/links:" + bin
            try await checkServer(log, root: root, path: bin, label: "blocked")
            try await checkServer(log, root: root, path: links, label: "forwarding")
            try await checkServer(log, root: root, path: home + "/.venv/bin:" + bin, label: "local")
            for command in ["python3", wrapper] {
                let config = MCPServerConfig(name: "forwarding", command: command, arguments: ["server.py"], environment: ["PATH": links])
                var refused = false
                do { _ = try await runServer(config) }
                catch MCPClientError.spawnFailed(let reason) { refused = reason.contains("is not installed") }
                log.check("DT4l forwarding Python as the MCP command is refused",
                          refused && !FileManager.default.fileExists(atPath: home + "/wrapper-ran"), command)
            }
            try await checkDeveloperSelection(log, root: root, bin: bin)
        } catch { log.check("DT4l child launch", false, "\(error)") }
        guard log.failures == 0 else { Foundation.exit(1) }
        print("developer-tools child passed")
    }

    private static func checkShellProbes(_ log: HostCheckLog, root: URL, bin: String, pin: RuntimePin) async throws {
        let fm = FileManager.default
        let badNode = root.appendingPathComponent("shell-node")
        let badNpm = root.appendingPathComponent("shell-npm")
        let good = root.appendingPathComponent("shell-good")
        for dir in [badNode, badNpm, good] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            // Every lookup has a fixture in the candidate directory even
            // if the protection is removed. Never fall through to /usr/bin.
            for name in ["python3", "git"] {
                let blocked = (dir == badNode && name == "python3") || (dir == badNpm && name == "git")
                try fm.createSymbolicLink(atPath: dir.path + "/" + name,
                                          withDestinationPath: blocked ? bin + "/" + name : "/bin/echo")
            }
            try executable(dir.appendingPathComponent("node"), "#!/bin/sh\nexec python3 v\(pin.version)")
            try executable(dir.appendingPathComponent("npm"), "#!/bin/sh\nexec git \"$@\"")
        }
        let candidates = [badNode, badNpm, good].map { $0.path + "/node" }
        let (selected, reasons) = await NodeRuntime.acceptableShared(pin: pin, candidates: candidates)
        let marker = root.appendingPathComponent("shim-ran").path
        log.check("DT4j shell node and npm probes block delegated Python and Git shims, keeping earlier native tools",
                  selected?.node == candidates[2] && reasons == [candidates[0] + ": version unknown", badNpm.path + "/npm does not run"]
                  && !fm.fileExists(atPath: marker), "\(reasons)")
        for dir in [badNpm, good] {
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = dir.path + ":" + bin
            let result = ManagedPlaywright.runDetached(executable: dir.path + "/npm", arguments: ["ci"], cwd: root,
                                                       environment: env, timeout: 5)
            let expected = dir == good ? result.exitCode == 0 && result.output.contains("ci")
                : result.exitCode == 127 && result.output.contains("git is not installed")
            log.check("DT4j managed npm ci uses protected Git lookup (\(dir.lastPathComponent))",
                      expected && !fm.fileExists(atPath: marker), result.output)
        }
    }

    private static func checkDeveloperSelection(_ log: HostCheckLog, root: URL, bin: String) async throws {
        let fm = FileManager.default
        let parent = root.appendingPathComponent("Xcode.app")
        let child = root.appendingPathComponent("Child Developer")
        func install(_ directory: URL, _ label: String) throws {
            let tools = directory.appendingPathComponent("usr/bin")
            try fm.createDirectory(at: tools, withIntermediateDirectories: true)
            try executable(tools.appendingPathComponent("python3"), TestToolShims.pythonHeader + "echo \(label) > \"$1\"")
        }
        try install(child, "child")
        let shell = root.appendingPathComponent("select-python")
        try executable(shell, "#!/bin/sh\nexec python3 \"$1\"")
        func check(_ label: String, _ command: String, _ args: [String], developer: URL, expected: String) async throws {
            let output = root.appendingPathComponent("selection-" + label)
            let config = MCPServerConfig(name: "selection", command: command, arguments: args + [output.path],
                                         environment: ["PATH": bin, "DEVELOPER_DIR": developer.path])
            let exited = try await runServer(config)
            let result = try String(contentsOf: output, encoding: .utf8)
            log.check("DT4m MCP developer selection \(label)", exited && result == expected + "\n"
                      && !fm.fileExists(atPath: root.appendingPathComponent("shim-ran").path), result)
        }
        try await check("unavailable-parent", "python3", [], developer: child, expected: "child")
        try install(parent.appendingPathComponent("Contents/Developer"), "parent")
        defer { try? fm.removeItem(at: parent.appendingPathComponent("Contents/Developer/usr/bin/python3")) }
        try await check("parent", "python3", [], developer: parent, expected: "parent")
        try await check("override", "python3", [], developer: child, expected: "child")
        try await check("delegated", shell.path, [], developer: child, expected: "child")
        try await check("assignment", "/usr/bin/env", ["-S", "DEVELOPER_DIR=\"\(child.path)\" python3"],
                        developer: parent, expected: "child")
        try await check("reset-override", "/usr/bin/env", ["-i", "PATH=" + bin, "DEVELOPER_DIR=" + child.path, shell.path],
                        developer: parent, expected: "child")
        for options in [["-u", "DEVELOPER_DIR"], ["-i", "PATH=" + bin]] {
            let config = MCPServerConfig(name: "reset", command: "/usr/bin/env", arguments: options + ["python3"],
                                         environment: ["PATH": bin, "DEVELOPER_DIR": child.path])
            var refused = false
            do { _ = try await runServer(config) }
            catch MCPClientError.spawnFailed(let reason) { refused = reason.contains("is not installed") }
            log.check("DT4m env reset clears the selected developer directory", refused, "\(options)")
        }
    }

    private static func runServer(_ config: MCPServerConfig) async throws -> Bool {
        let env = ProcessInfo.processInfo.environment.merging(config.environment) { _, entry in entry }
        let client = MCPClient(config: config, resolvedEnvironment: env)
        try await client.start()
        let deadline = Date().addingTimeInterval(5)
        while await client.isAlive, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        let exited = !(await client.isAlive)
        await client.shutdown()
        return exited
    }

    private static func checkServer(_ log: HostCheckLog, root: URL, path: String, label: String) async throws {
        let output = root.appendingPathComponent("server-" + label)
        let config = MCPServerConfig(name: "fixture", command: root.appendingPathComponent("shell-server").path,
                                     arguments: [output.path], environment: ["PATH": path])
        let exited = try await runServer(config)
        let local = label == "local"
        let lookup = try String(contentsOfFile: output.path + ".lookup", encoding: .utf8)
        let result = try String(contentsOf: output, encoding: .utf8)
        let expected = local ? "local server.py request" : PackLaunchers.placeholderLine("python3")
        let correctPath = local ? lookup == root.path + "/.venv/bin/python3\n" : lookup.hasSuffix("/python3\n")
        log.check("DT4l shell MCP server checks the first Python on PATH (\(label))",
                  exited && correctPath && result == expected + "\n"
                  && !FileManager.default.fileExists(atPath: root.appendingPathComponent("shim-ran").path), lookup + result)
    }

    private static func executable(_ file: URL, _ body: String) throws {
        try Data((body + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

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
        try executable(local, TestToolShims.pythonHeader + "echo \"local $*\"")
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
        // Run in a fresh process so even the resolver's cached test root
        // and the agent's data directory belong to this fixture.
        let cache = root.appendingPathComponent("d/briglia/runtime/python-user/system-python.json")
        try fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cachedWrapper = PythonUserEnv.SystemPython(path: wrapper.path, recordedAt: Date())
        try PythonUserEnv.coding.encoder.encode(cachedWrapper).write(to: cache)
        if PythonPack.applies() {
            let cached = child(["toolchain", "status", "python"])
            log.check("DT4f cached forwarding wrapper is absent from toolchain status",
                      cached.status == 0 && cached.output.contains("system Python: none found") && untouched(), cached.output)
        }
        let node = bin.appendingPathComponent("node")
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try executable(node, "#!/usr/bin/env python3")
        try executable(other.appendingPathComponent("node"), "#!/usr/bin/env fixture-version")
        try executable(other.appendingPathComponent("fixture-version"), "#!/bin/sh\necho v\(NodeRuntime.pinnedVersion)")
        try executable(other.appendingPathComponent("npm"), "#!\(shim.path)")
        try executable(other.appendingPathComponent("git"), "#!\(shim.path)")
        try executable(root.appendingPathComponent("shell-server"), """
        #!/bin/sh
        command -v python3 > "$1.lookup"
        exec python3 server.py request > "$1" 2>&1
        """)
        let checks = child(["__host-contract-selftest", "--role", "developer-tools"])
        log.check("DT4g isolated cache, runtime, relative PATH and MCP child checks",
                  checks.status == 0 && checks.output.contains("developer-tools child passed")
                  && !fm.fileExists(atPath: forwarded.path) && untouched(), checks.output)
        try executable(node, "#!/bin/sh\nprintf '%s\\n' \"$@\"")
        let split = root.appendingPathComponent("split")
        try executable(split, "#!/usr/bin/env -S node --enable-source-maps")
        let ordinary = child(["__setsid-exec", "--", "/usr/bin/env", "-S", "node --enable-source-maps", "server file.js"])
        let shebang = child(["__setsid-exec", "--", split.path, "server file.js"])
        let blocked = child(["__setsid-exec", "--", "/usr/bin/env", "-S", "git --version"])
        log.check("DT4h direct and shebang env -S preserve arguments and reject an absent developer tool",
                  ordinary.status == 0 && ordinary.output.contains("--enable-source-maps\nserver file.js\n")
                  && shebang.status == 0 && shebang.output.contains("--enable-source-maps\n\(split.path)\nserver file.js\n")
                  && blocked.status == 127 && untouched(), ordinary.output + shebang.output + blocked.output)
        let quoted = child(["__setsid-exec", "--", "/usr/bin/env", "-S",
                            #""node" "server file.js" 'single  space' "a\"b" a\_b "c\_d" "" end"#])
        try executable(split, #"#!/usr/bin/env -S node "two  spaces" 'last arg'"#)
        let scriptArgs = child(["__setsid-exec", "--", split.path])
        let denied = [#""git" "some path""#, "'\(shim.path)' --version", #"node "unfinished"#].map {
            child(["__setsid-exec", "--", "/usr/bin/env", "-S", $0])
        }
        log.check("DT4h quoted and escaped split strings preserve argument boundaries and check the decoded executable",
                  quoted.status == 0 && quoted.output.contains("server file.js\nsingle  space\na\"b\na\nb\nc d\n\nend\n")
                  && scriptArgs.status == 0 && scriptArgs.output.contains("two  spaces\nlast arg\n\(split.path)\n")
                  && denied.allSatisfy { $0.status == 127 } && untouched(), quoted.output + scriptArgs.output)
        if PythonPack.applies() {
            // A previous launch may have recorded the shim while the
            // developer tools were installed. Recheck it on every read.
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
                log.check("DT6b \(name) fallback skips shims and the forwarding wrapper before the pack is installed",
                          fallback.status == PackRun.exitFailure && !fm.fileExists(atPath: forwarded.path) && untouched(), fallback.output)
            }
            env.removeValue(forKey: "BRIGLIA_PACK_TEST_SYSTEM_FALLBACK")
        }
        try fm.removeItem(at: wrapper)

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
