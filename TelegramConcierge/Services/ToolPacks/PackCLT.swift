import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Apple's developer-tool placeholders (plan §6.7, R8, §25.3 item 15)
//
// On a Mac without the Command Line Tools, `/usr/bin/git`, `python3`,
// `make`, the compilers and ~90 other names are shims that open Apple's
// "install developer tools" dialog. Briglia never runs one: detection is
// path logic over `readlink`, `realpath`, `stat` and `access`. When no target
// is found, Briglia puts its own front launchers for every shim name in
// `binDir` (first on the agent's PATH). They print one line instead of
// opening the dialog; `python3` points to Briglia's Python.

enum PackCLT {
    /// The 78 BSD-tool shims and 16 Xcode-tool shims of `/usr/bin` (M0 report
    /// §10, found with `otool -L` without executing any), plus `xcrun`.
    static let placeholderNames: [String] = [
        "ar", "as", "asa", "bison", "bm4", "c++", "c++filt", "c89", "c99", "cc", "clang", "clang++", "clangd", "cmpdylib",
        "codesign_allocate", "cpp", "ctags", "ctf_insert", "DeRez", "dsymutil", "dwarfdump", "dyld_info", "flex", "flex++",
        "g++", "gatherheaderdoc", "gcc", "gcov", "GetFileInfo", "git", "git-receive-pack", "git-shell", "git-upload-archive",
        "git-upload-pack", "gm4", "gnumake", "gperf", "hdxml2manxml", "headerdoc2html", "indent", "install_name_tool", "ld",
        "lex", "libtool", "lipo", "lldb", "llvm-g++", "llvm-gcc", "lorder", "m4", "make", "mig", "nm", "nmedit", "objdump",
        "otool", "pagestuff", "pip3", "python3", "ranlib", "ResMerger", "resolveLinks", "Rez", "rpcgen", "segedit", "SetFile",
        "size", "sourcekit-lsp", "SplitForks", "strings", "strip", "swift", "swiftc", "unifdef", "unifdefall", "vtool",
        "xml2man", "yacc",
        "actool", "agvtool", "desdp", "genstrings", "ibtool", "ictool", "opendiff", "sdef", "sdp", "stapler", "xcdebug",
        "xcodebuild", "xcscontrol", "xcsdiagnose", "xctrace", "xed",
        "xcrun",
    ]

    /// The file system the detection reads (injectable: unit tests use fake
    /// roots; production reads the real paths and the real environment).
    struct Probe {
        var developerDir: String?
        var readLink: (String) -> String?
        var isRegularExecutable: (String) -> Bool

        static var live: Probe { child(ProcessInfo.processInfo.environment) }

        static func child(_ environment: [String: String]) -> Probe {
            var selection = environment["DEVELOPER_DIR"]
            // An isolated child's default selection (including env -i/-u)
            // must never fall back to the host's Xcode or standalone CLT.
            if let bin = PackCLT.testBin, (selection ?? "").isEmpty {
                selection = bin + "/default"
            }
            return Probe(
                  developerDir: selection,
                  readLink: { p in
                      var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                      let n = readlink(p, &buf, buf.count - 1)
                      guard n > 0 else { return nil }
                      return String(decoding: buf[0..<n].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                  },
                  isRegularExecutable: { p in
                      var st = stat()
                      // Follow links within Xcode, but never a link back
                      // to a shim (or DEVELOPER_DIR=/).
                      guard stat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
                            let real = PackStore.realPath(p), PackCLT.shimName(real) == nil else { return false }
                      return access(p, X_OK) == 0
                  })
        }
    }

    static let selectLink = "/var/db/xcode_select_link"
    static let cltDir = "/Library/Developer/CommandLineTools"

    // Include older Python aliases without changing the inventory of 95
    // launchers. The test directory is additional; it never exempts /usr/bin.
    static let shimNames = Set(placeholderNames.map { $0.lowercased() } + ["python", "pip"])
    static let testBin = PackSeams.env("BRIGLIA_PACK_TEST_CLT_BIN").flatMap { PackStore.realPath($0) }

    private static func shimName(_ real: String) -> String? {
        let dir = (real as NSString).deletingLastPathComponent
        guard dir.lowercased() == "/usr/bin" || dir == testBin else { return nil }
        let name = (real as NSString).lastPathComponent
        return shimNames.contains(name.lowercased()) ? name : nil
    }

    /// Resolve aliases too (including e.g. a versioned Python symlink).
    /// Use the actual tool directly so a child with a different environment
    /// never asks Apple's dispatcher to repeat the selection.
    static func resolved(_ path: String, probe: Probe = .live) -> String? {
        #if os(macOS)
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              let real = PackStore.realPath(path) else { return nil }
        guard let name = shimName(path) ?? shimName(real) else { return path }
        return developerTool(name, probe)
        #else
        return path
        #endif
    }

    /// A passive probe cannot establish where a shell wrapper will forward
    /// its arguments. Only probe native or universal binaries on macOS.
    static func pythonForProbe(_ candidate: String) -> String? {
        guard let tool = resolved(candidate) else { return nil }
        #if os(macOS)
        guard isNative(tool) else { return nil }
        #endif
        return tool
    }

    #if os(macOS)
    private static func isNative(_ tool: String) -> Bool {
        guard let file = FileHandle(forReadingAtPath: tool) else { return false }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 128), head.count >= 4 else { return false }
        if head.starts(with: TestToolShims.pythonHeader.utf8),
           RuntimeSeams.env("BRIGLIA_PYTHON_TEST_BASE_DIRS") != nil { return true }
        switch head.prefix(4).reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) {
        case 0xcffaedfe, 0xfeedfacf, 0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca: return true
        default: return false
        }
    }

    /// distlib uses a shell preamble when the Python path contains spaces
    /// or is too long for a shebang. Take only the literal interpreter path.
    /// Never execute the shell or search PATH for a replacement Python.
    private static func shellPipPython(_ tool: String) -> String? {
        guard let file = FileHandle(forReadingAtPath: tool) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 4096), let head = String(data: data, encoding: .utf8) else { return nil }
        let prefix = "#!/bin/sh\n'''exec' "
        let suffix = " \"$0\" \"$@\"\n' '''\n"
        guard head.hasPrefix(prefix), let end = head.range(of: suffix) else { return nil }
        var path = head[..<end.lowerBound].dropFirst(prefix.count)
        if path.first == "\"", path.last == "\"" {
            path = path.dropFirst().dropLast()
        } else if path.contains(where: { $0.isWhitespace }) { return nil }
        guard path.hasPrefix("/"), !path.contains(where: { "\"\n\0".contains($0) }) else { return nil }
        return String(path)
    }

    private static func pipScriptLaunch(_ argv: [String], environment: [String: String], project: Bool) -> [String]? {
        let tool = argv[0]
        let python: String
        let launch: [String]
        if interpreter(tool) == ["/bin/sh"] {
            guard let path = shellPipPython(tool), resolved(path, probe: .child(environment)) == path,
                  access(path, X_OK) == 0 else { return nil }
            python = path
            launch = [path, "-m", "pip"] + Array(argv.dropFirst())
        } else {
            guard let plan = dispatch(argv, environment: environment, cwd: nil), plan.command < plan.argv.count else { return nil }
            python = plan.argv[plan.command]
            launch = plan.argv
        }
        guard (python as NSString).lastPathComponent.hasPrefix("python"), isNative(python) else { return nil }
        if project {
            guard let bin = PackStore.realPath((tool as NSString).deletingLastPathComponent),
                  PackStore.realPath((python as NSString).deletingLastPathComponent) == bin else { return nil }
        }
        return launch
    }
    #endif

    /// Python itself must pass the same check as the cached interpreter.
    /// A pip entry point can also be a script, but only when its fully
    /// resolved interpreter is a native Python, never a forwarding shell.
    static func pythonFallback(_ tool: String, pip: Bool, args: [String]) -> [String]? {
        #if os(macOS)
        if !isNative(tool) {
            guard pip else { return nil }
            return pipScriptLaunch([tool] + args, environment: ProcessInfo.processInfo.environment, project: false)
        }
        #endif
        return launch([tool] + args)
    }

    private static func directories(_ path: String, cwd: URL?) -> [(path: String, relative: Bool)] {
        path.split(separator: ":", omittingEmptySubsequences: false).compactMap { dir in
            if dir.hasPrefix("/") { return (String(dir), false) }
            guard let cwd else { return nil }
            return (dir.isEmpty ? cwd.path : cwd.appendingPathComponent(String(dir)).path, true)
        }
    }

    static func find(_ name: String, on path: String, cwd: URL? = nil, probe: Probe = .live) -> String? {
        #if os(macOS)
        let directory = cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        #else
        let directory = cwd
        #endif
        for dir in directories(path, cwd: directory) {
            let candidate = "\(dir.path)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate),
               let tool = resolved(candidate, probe: probe), !PackLaunchers.isLineScript(tool) { return tool }
        }
        return nil
    }

    #if os(macOS)
    /// Python locates pyvenv.cfg from the invoked path. Check its directory
    /// without following the last symlink. Neither rewriting a shim to a
    /// developer target nor resolving a pip shebang outside the venv is safe.
    static func projectLaunch(_ argv: [String], environment: [String: String]) -> [String]? {
        let probe = Probe.child(environment)
        guard let program = argv.first, resolved(program, probe: probe) == program else { return nil }
        if isNative(program) { return argv }
        guard PythonUserEnv.isPip((program as NSString).lastPathComponent) else { return nil }
        return pipScriptLaunch(argv, environment: environment, project: true)
    }

    /// A shell interpreter says nothing about where a developer-tool
    /// wrapper forwards. Keep native tools, our launchers and Python entry
    /// points with a checked Python interpreter. Ordinary server scripts
    /// (including node/npm launchers) get the protected PATH below.
    private static func requiresPythonEntryPoint(_ tool: String) -> Bool {
        let name = (tool as NSString).lastPathComponent.lowercased()
        guard shimNames.contains(name) || name.hasPrefix("python3."), !isNative(tool) else { return false }
        if (tool as NSString).deletingLastPathComponent == RuntimePaths.binDir.path,
           let header = PackLaunchers.header(of: tool),
           header == PackLaunchers.launcherHeader || header == PackLaunchers.placeholderHeader { return false }
        return true
    }

    /// Protect delegated lookups using the final command's environment.
    static func workerPath(_ environment: [String: String], front: URL, cwd: URL? = nil) throws -> String {
        let path = environment["PATH"] ?? "/usr/bin:/bin"
        let dirs = directories(path, cwd: cwd)
        for name in placeholderNames + ["python", "pip"] {
            guard let dir = dirs.first(where: { dir in
                let candidate = "\(dir.path)/\(name)"
                var st = stat()
                return stat(candidate, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && access(candidate, X_OK) == 0
            }) else { continue }
            let first = "\(dir.path)/\(name)"
            let target = dispatch([first], environment: environment, cwd: cwd, automatic: true)?.argv
            // Leave an earlier binary or directly usable script in place.
            // If dispatch redirected any interpreter, pin the checked argv.
            if !dir.relative, let target, target.last == first,
               target.count == 1 || interpreter(first) == Array(target.dropLast()) { continue }
            let script: String
            if let target {
                let command = target.map(PackLaunchers.shQuote).joined(separator: " ")
                script = "#!/bin/sh\nexec \(command) \"$@\"\n"
            } else {
                script = PackLaunchers.lineScript(header: PackLaunchers.placeholderHeader, line: PackLaunchers.placeholderLine(name))
            }
            let file = front.appendingPathComponent(name)
            try Data(script.utf8).write(to: file)
            guard chmod(file.path, 0o700) == 0, access(file.path, X_OK) == 0 else {
                throw PackStoreError("could not protect the worker's \(name) lookup")
            }
        }
        return front.path + ":" + path
    }

    struct ProtectedLaunch {
        let argv: [String]
        let environment: [String: String]
        let front: URL
    }

    /// The caller keeps the private PATH entries until its child exits.
    static func protectedLaunch(_ argv: [String], environment: [String: String], cwd: URL? = nil) throws -> ProtectedLaunch? {
        let directory = cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        guard var plan = dispatch(argv, environment: environment, cwd: directory, automatic: true) else { return nil }
        let front = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-tools-\(UUID().uuidString)")
        guard !front.path.contains(":"), mkdir(front.path, 0o700) == 0 else {
            throw PackStoreError("could not prepare the worker's PATH")
        }
        let protected: String
        do { protected = try workerPath(plan.environment, front: front, cwd: directory) }
        catch {
            try? FileManager.default.removeItem(at: front)
            throw error
        }
        var child = environment
        child["PATH"] = protected
        // A nested env may reset PATH after the trampoline starts.
        if plan.command > 0, plan.command < plan.argv.count {
            plan.argv.insert("PATH=" + protected, at: plan.command)
        }
        return ProtectedLaunch(argv: plan.argv, environment: child, front: front)
    }

    /// Empty for a binary. An unreadable or ambiguous interpreter line
    /// cannot safely be left to the kernel for a second, unchecked lookup.
    private static func interpreter(_ tool: String) -> [String]? {
        guard access(tool, X_OK) == 0, let file = FileHandle(forReadingAtPath: tool) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 4096) else { return nil }
        guard head.starts(with: "#!".utf8) else { return [] }
        guard let end = head.firstIndex(of: 10),
              let line = String(data: head[2..<end], encoding: .utf8), !line.contains("\0") else { return nil }
        var words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let exe = words.first, exe.hasPrefix("/") else { return nil }
        // Keep the split string as one operand, just like a direct env -S.
        if PackStore.realPath(exe) == "/usr/bin/env", words.dropFirst().first?.hasPrefix("-S") == true {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            words = [exe, "-S", String(parts[1].dropFirst(2))]
        }
        return words
    }
    #endif

    /// Detached jobs and configured MCP servers can delegate a lookup to
    /// env or a script interpreter. Pin each dispatch using the child's
    /// PATH and cwd. Shell source and arbitrary program arguments stay opaque.
    static func launch(_ argv: [String], environment: [String: String] = ProcessInfo.processInfo.environment,
                       cwd: URL? = nil) -> [String]? {
        #if os(macOS)
        return dispatch(argv, environment: environment, cwd: cwd)?.argv
        #else
        return argv
        #endif
    }

    #if os(macOS)
    /// Decode literal env -S arguments once, before looking up the command.
    /// No shell evaluation or variable substitution. Quotes can cover part
    /// of a word, and an empty quoted argument still occupies an argv slot.
    private static func splitString(_ operand: String) -> [String]? {
        guard !operand.utf8.contains(0) else { return nil }
        var words: [String] = []
        var word = ""
        var started = false
        var quote: Character?
        var chars = operand.makeIterator()
        func finishWord() {
            if started { words.append(word) }
            word = ""
            started = false
        }
        parse: while let ch = chars.next() {
            if quote == nil {
                if ch.isWhitespace { finishWord(); continue }
                if ch == "#" && !started { break }
            }
            if ch == quote {
                quote = nil
            } else if quote == nil && (ch == "'" || ch == "\"") {
                quote = ch
            } else if ch == "\\" {
                guard let next = chars.next() else { return nil }
                if quote == "'" {
                    if next != "'" && next != "\\" { word.append("\\") }
                    word.append(next)
                } else {
                    switch next {
                    case "\\", "\"", "'", "#", "$", " ": word.append(next)
                    case "_":
                        if quote == nil { finishWord(); continue }
                        word.append(" ")
                    case "c" where quote == nil: break parse
                    case "f": word.append("\u{c}")
                    case "n": word.append("\n")
                    case "r": word.append("\r")
                    case "t": word.append("\t")
                    case "v": word.append("\u{b}")
                    default: return nil
                    }
                }
            } else {
                if ch == "$" && quote != "'" { return nil }
                word.append(ch)
            }
            started = true
        }
        guard quote == nil else { return nil }
        finishWord()
        return words.isEmpty ? nil : words
    }

    /// Track both lookup variables across nested env commands and shebangs.
    private static func dispatch(_ argv: [String], environment: [String: String], cwd: URL?, automatic: Bool = false)
        -> (argv: [String], command: Int, environment: [String: String])? {
        var result = argv
        let directory = cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let systemPath = "/usr/bin:/bin"
        var child = environment
        var i = 0
        var scripts = 0
        var splits = 0
        var requiresPython = false
        while i < result.count {
            let command = result[i]
            let probe = Probe.child(child)
            let tool = command.contains("/")
                ? resolved(URL(fileURLWithPath: command, relativeTo: directory).path, probe: probe)
                : find(command, on: child["PATH"] ?? systemPath, cwd: directory, probe: probe)
            guard let tool, let words = interpreter(tool) else { return nil }
            result[i] = tool
            if automatic && requiresPythonEntryPoint(tool) {
                guard !words.isEmpty, !(tool as NSString).lastPathComponent.lowercased().hasPrefix("python") else { return nil }
                requiresPython = true
            }
            if !words.isEmpty {
                scripts += 1
                guard scripts <= 8 else { return nil }
                result.insert(contentsOf: words, at: i)
                continue
            }
            guard PackStore.realPath(tool) == "/usr/bin/env" else { break }
            i += 1
            var options = true
            while i < result.count {
                let arg = result[i]
                if options && arg == "--" { options = false; i += 1; continue }
                if options && arg.hasPrefix("-S") {
                    splits += 1
                    let end = arg == "-S" ? i + 1 : i
                    guard splits <= 8, end < result.count else { return nil }
                    let operand = end == i ? String(arg.dropFirst(2)) : result[end]
                    guard let words = splitString(operand) else { return nil }
                    result.replaceSubrange(i...end, with: words)
                    continue
                }
                if options && (arg == "-i" || arg == "-") { child.removeAll() }
                else if options && arg.hasPrefix("-u") {
                    if arg == "-u" { i += 1 }
                    guard i < result.count else { return nil }
                    child.removeValue(forKey: arg == "-u" ? result[i] : String(arg.dropFirst(2)))
                } else if options && arg.hasPrefix("-") {
                    guard arg == "-v" else { return nil }
                } else if let equals = arg.firstIndex(of: "=") {
                    options = false
                    child[String(arg[..<equals])] = String(arg[arg.index(after: equals)...])
                } else { break }
                i += 1
            }
        }
        if requiresPython {
            guard i < result.count, (result[i] as NSString).lastPathComponent.hasPrefix("python"),
                  isNative(result[i]) else { return nil }
        }
        return (result, i, child)
    }
    #endif

    /// A set DEVELOPER_DIR decides alone. Otherwise use the selected
    /// directory, falling back from a stale link to the standalone CLT.
    /// Check the requested tool itself, including Xcode's compiler tree.
    static func developerTool(_ name: String, _ probe: Probe = .live) -> String? {
        #if os(macOS)
        func tool(in dir: String) -> String? {
            guard dir.hasPrefix("/") else { return nil }
            var d = dir
            while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
            if d.hasSuffix(".app") { d += "/Contents/Developer" }
            for bin in ["/usr/bin/", "/Toolchains/XcodeDefault.xctoolchain/usr/bin/"] {
                let target = d + bin + name
                if probe.isRegularExecutable(target) { return target }
            }
            return nil
        }
        if let dev = probe.developerDir, !dev.isEmpty {
            return tool(in: dev)          // decides alone, valid or not
        }
        if let target = probe.readLink(selectLink), let found = tool(in: target) { return found }
        return tool(in: cltDir)
        #else
        return nil
        #endif
    }

    static func developerGit(_ probe: Probe = .live) -> String? {
        developerTool("git", probe)
    }

    /// True on a Mac with no usable developer directory (front launchers
    /// needed). Always false on Linux.
    static func toolsMissing(_ probe: Probe = .live) -> Bool {
        #if os(macOS)
        return developerGit(probe) == nil
        #else
        return false
        #endif
    }
}
