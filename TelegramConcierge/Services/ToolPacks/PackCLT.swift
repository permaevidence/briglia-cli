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
// path logic over `readlink` and `lstat`, and while no developer directory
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
                      // stat (not lstat) on purpose for the leaf: Xcode's git
                      // can itself be a link inside the developer directory;
                      // the directory chosen is what must exist. Never run.
                      guard stat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
                      return access(p, X_OK) == 0
                  })
        }
    }

    static let selectLink = "/var/db/xcode_select_link"
    static let cltDir = "/Library/Developer/CommandLineTools"

    /// The validated `git` of the active developer directory, or nil when the
    /// Mac has none (the shims would open Apple's dialog). Order (§25.3 item
    /// 15): a set `DEVELOPER_DIR` decides alone; otherwise the
    /// `xcode-select` link; otherwise the Command Line Tools folder. Each
    /// candidate counts only when `<dir>/usr/bin/git` is a regular
    /// executable file. Nothing is executed.
    static func developerGit(_ probe: Probe = .live) -> String? {
        #if os(macOS)
        func git(in dir: String) -> String? {
            var d = dir
            while d.count > 1 && d.hasSuffix("/") { d.removeLast() }
            if d.hasSuffix(".app") { d += "/Contents/Developer" }
            let g = d + "/usr/bin/git"
            return probe.isRegularExecutable(g) ? g : nil
        }
        if let dev = probe.developerDir, !dev.isEmpty {
            return git(in: dev)          // decides alone, valid or not
        }
        if let target = probe.readLink(selectLink), target.hasPrefix("/"), let g = git(in: target) { return g }
        return git(in: cltDir)
        #else
        return nil
        #endif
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
