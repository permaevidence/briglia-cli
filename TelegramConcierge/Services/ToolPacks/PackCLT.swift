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

        static var live: Probe {
            Probe(developerDir: ProcessInfo.processInfo.environment["DEVELOPER_DIR"],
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
    static func resolved(_ path: String) -> String? {
        #if os(macOS)
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              let real = PackStore.realPath(path) else { return nil }
        guard let name = shimName(path) ?? shimName(real) else { return path }
        return developerTool(name)
        #else
        return path
        #endif
    }

    /// A passive probe cannot establish where a shell wrapper will forward
    /// its arguments. Only probe native or universal binaries on macOS.
    static func pythonForProbe(_ candidate: String) -> String? {
        guard let tool = resolved(candidate) else { return nil }
        #if os(macOS)
        guard let file = FileHandle(forReadingAtPath: tool) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 128), head.count >= 4 else { return nil }
        if RuntimeSeams.env("BRIGLIA_PYTHON_TEST_BASE_DIRS") != nil,
           head.starts(with: TestToolShims.pythonHeader.utf8) { return tool }
        switch head.prefix(4).reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) {
        case 0xcffaedfe, 0xfeedfacf, 0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca: break
        default: return nil
        }
        #endif
        return tool
    }

    static func find(_ name: String, on path: String, cwd: URL? = nil) -> String? {
        for dir in path.split(separator: ":", omittingEmptySubsequences: false) {
            let candidate: String
            if dir.hasPrefix("/") { candidate = "\(dir)/\(name)" }
            else if let cwd { candidate = cwd.appendingPathComponent(String(dir)).appendingPathComponent(name).path }
            else { continue }
            if FileManager.default.isExecutableFile(atPath: candidate),
               let tool = resolved(candidate), !PackLaunchers.isLineScript(tool) { return tool }
        }
        return nil
    }

    #if os(macOS)
    /// Pip runs its own subprocesses (e.g. git for a recorded VCS source).
    /// Shadow only lookups that would hit a shim. Keep earlier user tools
    /// and do not depend on launcher sync having succeeded for every name.
    static func workerPath(_ path: String, front: URL) throws -> String {
        // A build can change directories. A relative entry cannot prove
        // that a later system shim will stay shadowed.
        let dirs = path.split(separator: ":").filter { $0.hasPrefix("/") }
        for name in placeholderNames + ["python", "pip"] {
            guard let first = dirs.lazy.map({ "\($0)/\(name)" }).first(where: { candidate in
                var st = stat()
                return stat(candidate, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && access(candidate, X_OK) == 0
            }) else { continue }
            let target = resolved(first)
            if target == first { continue }
            let script: String
            if let target {
                script = "#!/bin/sh\nexec \(PackLaunchers.shQuote(target)) \"$@\"\n"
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
        // env -S in a shebang splits simple words. Leave no second split
        // (quotes, escapes or variable substitutions) for env to perform.
        if PackStore.realPath(exe) == "/usr/bin/env", words.dropFirst().first == "-S" {
            guard !line.contains(where: { "'\"\\$".contains($0) }) else { return nil }
            words.remove(at: 1)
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
        var result = argv
        let directory = cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let systemPath = "/usr/bin:/bin"
        var path = environment["PATH"] ?? systemPath
        var i = 0
        var scripts = 0
        while i < result.count {
            let command = result[i]
            let tool = command.contains("/")
                ? resolved(URL(fileURLWithPath: command, relativeTo: directory).path)
                : find(command, on: path, cwd: directory)
            guard let tool, let words = interpreter(tool) else { return nil }
            result[i] = tool
            if !words.isEmpty {
                scripts += 1
                guard scripts <= 8 else { return nil }
                result.insert(contentsOf: words, at: i)
                continue
            }
            guard PackStore.realPath(tool) == "/usr/bin/env" else { break }
            i += 1
            while i < result.count {
                let arg = result[i]
                if arg == "--" { i += 1; break }
                if arg == "-i" || arg == "-" { path = systemPath }
                else if arg == "-u", i + 1 < result.count {
                    i += 1
                    if result[i] == "PATH" { path = systemPath }
                } else if arg.hasPrefix("PATH=") { path = String(arg.dropFirst(5)) }
                else if !arg.contains("=") && arg != "-v" { break }
                i += 1
            }
        }
        return result
        #else
        return argv
        #endif
    }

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
