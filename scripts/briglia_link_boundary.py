#!/usr/bin/env python3
"""BrigliaLink does no I/O and opens no connection.

BrigliaLink/ holds the phone link's crypto and wire protocol and is shared
with the iOS app. The host (the CLI, the app) supplies every file, socket and
log; the module itself may only compute. This check enforces that on the
SOURCE TEXT, and both source scans (private_storage_scan.py,
model_request_scan.py) run it. A violation cannot be allowlisted.

It works on tokens, not lines. Comments are dropped; string literals are
dropped EXCEPT their interpolations, which are code and are checked; an
identifier written in backticks is the same identifier. So a call split over
lines, a module-qualified name (`Swift.print`, `Foundation.socket`), a bare
function reference (`let f = send`) and an expression inside `"\\(...)"` are
all seen. The rules:

  * imports: only ALLOWED_IMPORTS, whatever precedes the module name;
  * attributes: only ALLOWED_ATTRIBUTES (so no `@_exported`, `@_silgen_name`,
    `@_cdecl`, `@objc`, `@testable`, …);
  * FORBIDDEN identifiers may not appear at all, in any position: as a call,
    a reference, a member, a label or a declaration. BrigliaLink therefore
    cannot NAME its own functions, properties, cases or labels `read`,
    `write`, `open`, `close`, `send`, `connect`, `print` and the like. That
    is deliberate: use `transmit`, `encode`, `shut`, …;
  * `remove` only as a member of a value (`set.remove(x)`), never bare and
    never module-qualified (libc `remove(path)`);
  * `contentsOf` only as `append(contentsOf:` / `insert(contentsOf:`.

  * a bare call (`name(`, not through `.`) must be to something declared in
    BrigliaLink or on the CALLABLE allowlist. The C library is too large to
    list, so every C function is refused by default when called directly;
  * a name reached through a module (`Foundation.x`, `Swift.x`, …) is held
    to the same allowlist, called or not: module qualification is not a way
    around the bare-call rule;
  * a capitalized name that is not a member must be declared in BrigliaLink
    or be an allowed type: an unlisted Foundation type is refused by default.

What a text check cannot do (stated so nobody mistakes it for a sandbox): it
does not resolve types or scopes. Three things would pass: a member of an
ALLOWED type that does I/O under a name not on the forbidden list; a
lower-case C function that is only referenced, not called (`let f = name`),
under a name not on the list; and a call under a name that BrigliaLink also
declares somewhere (a decoy). The lists
are reviewed whenever BrigliaLink gains an import. The compensating controls are the import and
attribute allowlists, which close the generic escape routes (other modules,
foreign symbols, the Objective-C runtime), and the stage reviews of every
BrigliaLink diff.

Standard library only. Usage: briglia_link_boundary.py   (exit 1 on a problem)
"""
import os
import re
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LINK = os.path.join(ROOT, "BrigliaLink")

ALLOWED_IMPORTS = {"Foundation", "P256K", "CryptoKit", "Crypto"}
MODULE_NAMES = ALLOWED_IMPORTS | {"Swift", "Darwin", "Glibc", "Musl", "Dispatch", "CoreFoundation", "BrigliaLink"}
IMPORT_KINDS = {"struct", "class", "enum", "protocol", "func", "var", "let", "typealias"}

ALLOWED_ATTRIBUTES = {
    "available", "discardableResult", "inlinable", "inline", "usableFromInline", "frozen", "escaping",
    "autoclosure", "Sendable", "unchecked", "unknown", "preconcurrency", "retroactive",
}

FORBIDDEN = {
    # Foundation / system types and globals that do I/O or reach the process
    "FileManager", "FileHandle", "Process", "Pipe", "ProcessInfo", "Bundle", "UserDefaults",
    "URLSession", "URLSessionConfiguration", "URLRequest", "URLSessionWebSocketTask", "NWConnection",
    "NWListener", "InputStream", "OutputStream", "Stream", "CFSocket", "CFStream", "DispatchIO",
    "DispatchSource", "NSXPCConnection", "Host", "NSLog", "NSFileCoordinator", "NSTask",
    "Darwin", "Glibc", "Musl", "WinSDK", "Bionic", "Android", "ucrt",
    "stdin", "stdout", "stderr", "STDIN_FILENO", "STDOUT_FILENO", "STDERR_FILENO", "environ",
    # the Objective-C / dynamic escape routes
    "NSClassFromString", "NSSelectorFromString", "Selector", "perform", "dlopen", "dlsym", "unsafeBitCast",
    # Swift standard library output and input
    "print", "debugPrint", "dump", "readLine",
    # C library
    "fputs", "puts", "printf", "fprintf", "vprintf", "vfprintf", "dprintf", "getchar", "putchar", "getc", "putc",
    "fgetc", "fputc", "gets", "getline", "getdelim", "scanf", "fscanf", "perror", "tmpfile", "tmpnam", "mktemp",
    "mkstemp", "rewind", "fseek", "ftell", "ungetc", "getw", "putw", "getchar_unlocked", "putchar_unlocked",
    "getc_unlocked", "putc_unlocked", "lseek", "fsync", "sync", "kill", "signal", "raise", "exit", "_exit",
    "atexit", "putwchar", "getwchar", "fputwc", "fgetwc", "putwc", "getwc", "wprintf", "fwprintf", "wscanf",
    "tcdrain", "tcflush", "tcflow", "tcsetattr", "tcgetattr", "tcsendbreak", "isatty", "ttyname", "fopen", "fdopen", "freopen", "fwrite", "fread", "fgets",
    "fclose", "fflush", "open", "openat", "creat", "read", "write", "pread", "pwrite", "readv", "writev",
    "close", "dup", "dup2", "pipe", "fileno", "socket", "socketpair", "connect", "bind", "listen", "accept",
    "recv", "recvfrom", "recvmsg", "send", "sendto", "sendmsg", "getaddrinfo", "gethostbyname", "mkdir",
    "mkdirat", "rmdir", "unlink", "unlinkat", "rename", "renameat", "stat", "lstat", "fstat", "access",
    "opendir", "readdir", "getenv", "setenv", "putenv", "unsetenv", "system", "popen", "posix_spawn",
    "posix_spawnp", "fork", "vfork", "execv", "execve", "execvp", "mmap", "syslog", "os_log", "ioctl", "fcntl",
    "chmod", "chown", "truncate", "ftruncate", "symlink", "link", "readlink", "realpath", "getcwd", "chdir",
    # Foundation file and stream spellings
    "contentsOfFile", "contentsOfURL", "createFile", "createDirectory", "removeItem", "copyItem", "moveItem",
    "standardOutput", "standardError", "standardInput", "forWritingTo", "forReadingFrom", "forUpdating",
    "forWritingAtPath", "forReadingAtPath", "checkResourceIsReachable", "resourceValues", "bookmarkData",
    "toFile", "atomically",
}
# A BARE CALL (`name(` not reached through `.`) is an allowlist, because the C
# library is far too large to enumerate: the name must be declared somewhere
# in BrigliaLink or be one of these Swift / Foundation / crypto names.
CALLABLE = {
    # Swift standard library functions
    "min", "max", "abs", "zip", "stride", "swap", "precondition", "preconditionFailure", "assert",
    "assertionFailure", "fatalError", "withUnsafeBytes", "withUnsafeMutableBytes", "withUnsafePointer",
    "withUnsafeMutablePointer", "withExtendedLifetime", "type", "sequence", "repeatElement", "numericCast",
    # types constructed by a bare call
    "String", "Substring", "Character", "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16",
    "UInt32", "UInt64", "Double", "Float", "Bool", "Array", "ArraySlice", "ContiguousArray", "Dictionary",
    "Set", "Range", "ClosedRange", "Data", "Date", "UUID", "URLComponents", "JSONEncoder", "JSONDecoder",
    "CharacterSet", "SymmetricKey", "SystemRandomNumberGenerator", "HMAC", "SHA256", "Self",
    # compiler conditions and checks written with parentheses
    "canImport", "os", "arch", "swift", "compiler", "targetEnvironment", "hasFeature", "available", "unavailable",
}
KEYWORDS_BEFORE_PAREN = {
    "if", "guard", "while", "switch", "return", "catch", "in", "case", "for", "where", "throw", "try", "await",
    "init", "subscript", "some", "any", "is", "as", "else", "repeat", "let", "var", "inout", "throws", "rethrows",
    "async", "self", "super", "nil", "true", "false", "func", "do", "defer", "default", "break", "continue",
    "fallthrough", "consume", "copy", "borrowing", "consuming", "sending", "each",
}
DECLARING = {"func", "struct", "class", "enum", "actor", "protocol", "typealias", "associatedtype", "case",
             "let", "var", "for"}

# A name reached through a MODULE (`Foundation.x`, `Swift.x`, `CryptoKit.x`) is
# a global of that module, not a member of a value, so it is held to the same
# allowlist as a bare call, whether it is called or only referenced. P256K is
# exempt: it is also the name of that package's namespace type, and the
# package is pure computation.
QUALIFYING_MODULES = (MODULE_NAMES | {"Darwin", "Glibc", "Musl"}) - {"P256K"}
QUALIFIED_OK = {"SHA256", "SHA384", "SHA512", "HMAC", "HKDF", "SymmetricKey", "AES", "ChaChaPoly"}

# TYPE NAMES are an allowlist too. A capitalized identifier that is not a
# member (`x.Name`) must be declared in BrigliaLink, be an allowed module, or
# be on this list. So a Foundation type nobody listed (FileWrapper,
# NotificationCenter, Timer, …) is refused by default, also when it only
# appears in a type annotation.
TYPE_OK = {
    "Error", "Sendable", "Equatable", "Hashable", "Comparable", "Codable", "Encodable", "Decodable", "CodingKey",
    "Identifiable", "CustomStringConvertible", "CustomDebugStringConvertible",
    "Sequence", "Collection", "RandomAccessCollection",
    "MutableCollection", "BidirectionalCollection", "RangeReplaceableCollection", "IteratorProtocol",
    "ContiguousBytes", "DataProtocol", "FixedWidthInteger", "BinaryInteger", "UnsignedInteger", "RawRepresentable",
    "CaseIterable", "OptionSet", "Never", "Void", "Any", "AnyObject", "AnyHashable", "Optional", "Result",
    "Unicode", "UTF8", "StaticString", "MemoryLayout", "RandomNumberGenerator", "TimeInterval",
    "UnsafeRawBufferPointer", "UnsafeMutableRawBufferPointer", "UnsafeBufferPointer", "UnsafeMutableBufferPointer",
    "UnsafePointer", "UnsafeMutablePointer", "UnsafeRawPointer", "UnsafeMutableRawPointer",
    "JSONSerialization", "NSNull", "NSNumber", "DecodingError", "EncodingError", "CryptoKitError",
    "Element", "Index", "Key", "Value", "Iterator", "SubSequence", "T", "U", "V", "D", "S", "E", "Bytes",
    "DEBUG",
}

MEMBER_ONLY = {"remove"}                       # allowed as `value.remove(…)` only
CONTENTS_OF_CALLERS = {"append", "insert"}     # `x.append(contentsOf:` / `x.insert(contentsOf:`

IDENT = re.compile(r"[A-Za-z_$][A-Za-z0-9_$]*")


def tokenize(text, line=1):
    """[(value, line)] of identifiers and punctuation. Comments and string
    text are dropped; string interpolations are tokenized as code; an
    identifier in backticks is yielded without them."""
    out = []
    _lex(text, 0, line, out, until_close_paren=False)
    return out


def _lex(text, i, line, out, until_close_paren):
    """The one lexer. With `until_close_paren` it lexes an interpolation's
    expression: it stops after the parenthesis that closes it, and because it
    is the same lexer, a `)` inside a comment or a nested string is not that
    parenthesis. Returns (next index, line)."""
    n = len(text)
    depth = 1
    while i < n:
        c = text[i]
        two = text[i:i + 2]
        if c == "\n":
            line += 1
            i += 1
        elif c.isspace():
            i += 1
        elif two == "//":
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif two == "/*":
            nest, j = 1, i + 2
            while j < n and nest:
                if text[j:j + 2] == "/*":
                    nest, j = nest + 1, j + 2
                elif text[j:j + 2] == "*/":
                    nest, j = nest - 1, j + 2
                else:
                    line += text[j] == "\n"
                    j += 1
            i = j
        elif c == '"' or (c == "#" and re.match(r'#+"', text[i:])):
            i, line = _string(text, i, line, out)
        elif c == "`":
            j = text.find("`", i + 1)
            if j < 0:
                i += 1
            else:
                out.append((text[i + 1:j], line))
                i = j + 1
        else:
            m = IDENT.match(text, i)
            if m:
                out.append((m.group(0), line))
                i = m.end()
            elif c.isdigit():
                m = re.match(r"[0-9][0-9A-Za-z_.]*", text[i:])
                i += len(m.group(0))
            else:
                if until_close_paren:
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                        if depth == 0:
                            return i + 1, line
                out.append((c, line))
                i += 1
    return n, line


def _string(text, i, line, out):
    """Consume one string literal starting at text[i]; its interpolations are
    lexed as code into `out`. Returns (next index, line)."""
    n = len(text)
    hashes = len(re.match(r"#*", text[i:]).group(0))
    start = i + hashes
    triple = text[start:start + 3] == '"""'
    close = ('"""' if triple else '"') + "#" * hashes
    escape = "\\" + "#" * hashes
    j = start + (3 if triple else 1)
    while j < n:
        if text.startswith(close, j):
            return j + len(close), line
        if text.startswith(escape + "(", j):
            j, line = _lex(text, j + len(escape) + 1, line, out, until_close_paren=True)
            continue
        if text.startswith(escape, j) and j + len(escape) < n:
            j += len(escape) + 1
            continue
        if text[j] == "\n":
            if not triple:
                return j, line      # unterminated single-line literal
            line += 1
        j += 1
    return n, line


def declared_names(toks):
    """Names a source declares: after a declaring keyword, before a `:`
    (parameters, typed bindings), and closure parameters before `in`. This is
    deliberately generous; it only decides which bare calls are BrigliaLink's
    own. A forbidden name stays forbidden even when it is declared."""
    names = set()
    for k, (tok, _) in enumerate(toks):
        nxt = toks[k + 1][0] if k + 1 < len(toks) else ""
        prev = toks[k - 1][0] if k >= 1 else ""
        if tok in DECLARING and IDENT.fullmatch(nxt):
            names.add(nxt)
        if IDENT.fullmatch(tok) and nxt in (":", "in", ","):
            names.add(tok)
        if IDENT.fullmatch(tok) and prev in ("{", ",", "(") and nxt in ("in", ",", ":"):
            names.add(tok)
    return names


# These two whole directives use the package flag. It is not a type, and
# the code in every branch still goes through the normal token checks.
PACKAGE_GUARDS = {"#if SWIFT_PACKAGE", "#if os(macOS) && SWIFT_PACKAGE"}


def _is_setter_modifier(toks, k, line):
    """Match only the modifier in a public internal(set) var declaration."""
    syntax = ("public", "internal", "(", "set", ")", "var")
    return k > 0 and toks[k - 1:k + 5] == [(part, line) for part in syntax]


def check_source(text, declared=None):
    """[(line number, kind, text)] for one Swift source. `declared` is the
    set of names declared anywhere in BrigliaLink (default: in this source)."""
    toks = tokenize(text)
    lines = text.split("\n")
    declared = declared_names(toks) if declared is None else declared
    found = []
    for k, (tok, line) in enumerate(toks):
        prev = toks[k - 1][0] if k >= 1 else ""
        prev2 = toks[k - 2][0] if k >= 2 else ""
        nxt = toks[k + 1][0] if k + 1 < len(toks) else ""
        if tok == "import":
            j = k + 1
            if j < len(toks) and toks[j][0] in IMPORT_KINDS:
                j += 1
            module = toks[j][0] if j < len(toks) else "?"
            if module not in ALLOWED_IMPORTS:
                found.append((line, "import", "import " + module))
        elif tok == "@":
            if not IDENT.fullmatch(nxt) or nxt not in ALLOWED_ATTRIBUTES:
                found.append((line, "attribute", "@" + nxt))
        elif tok in FORBIDDEN:
            if prev == "@":
                continue    # reported by the attribute rule
            found.append((line, "name", tok))
        elif (prev == "." and prev2 in QUALIFYING_MODULES and IDENT.fullmatch(tok)
              and tok not in CALLABLE and tok not in QUALIFIED_OK
              and not (prev2 == "BrigliaLink" and tok in declared)):
            found.append((line, "qualified", f"{prev2}.{tok} is not an allowed name of that module"))
        elif tok in MEMBER_ONLY:
            on_value = (prev == "." and prev2 not in MODULE_NAMES
                        and (IDENT.fullmatch(prev2 or "") is not None or prev2 in (")", "]", "?", "!")))
            if not on_value:
                found.append((line, "name", tok + " (only as a member of a value)"))
        elif tok == "contentsOf":
            if not (prev == "(" and prev2 in CONTENTS_OF_CALLERS and nxt == ":"):
                found.append((line, "name", "contentsOf (only append(contentsOf:) / insert(contentsOf:))"))
        elif (tok[:1].isupper() and prev not in (".", "@", "#") and tok not in declared and tok not in CALLABLE
              and tok not in TYPE_OK and tok not in QUALIFIED_OK and tok not in ALLOWED_IMPORTS and tok != "Swift"
              and not (tok == "SWIFT_PACKAGE" and lines[line - 1].strip() in PACKAGE_GUARDS)):
            found.append((line, "type", tok + " is neither declared in BrigliaLink nor an allowed type"))
        elif (nxt == "(" and prev not in (".", "@", "#") and IDENT.fullmatch(tok)
              and tok not in KEYWORDS_BEFORE_PAREN and not tok.startswith("$")
              and tok not in declared and tok not in CALLABLE
              and not (tok == "internal" and _is_setter_modifier(toks, k, line))):
            found.append((line, "call", tok + "( is neither declared in BrigliaLink nor an allowed Swift/Foundation call"))
    return sorted(set(found))


def violations(root=None):
    """[(relative path, line, kind, text)] for every Swift file under BrigliaLink/."""
    root = root or LINK
    sources = []
    for dirpath, _, names in os.walk(root):
        for name in sorted(names):
            if name.endswith(".swift"):
                path = os.path.join(dirpath, name)
                with open(path, encoding="utf-8") as f:
                    sources.append((path, f.read()))
    declared = set()
    for _, text in sources:
        declared |= declared_names(tokenize(text))
    out = []
    for path, text in sources:
        for line, kind, what in check_source(text, declared):
            out.append((os.path.relpath(path, ROOT if root == LINK else root), line, kind, what))
    return out


BREAKS = [
    ("single-line file write", "try data.write(to: url)"),
    ("file write split over lines (Codex S0 r1)", "try data.write(\n to: url)"),
    ("exported import (Codex S0 r1)", "@_exported import NIOCore"),
    ("import split over lines (Codex S0 r1)", "import\n NIOPosix"),
    ("module-qualified POSIX open (Codex S0 r1)", 'Darwin.open("/tmp/example", O_RDONLY)'),
    ("module-qualified print (Codex S0 r2)", 'Swift.print("boundary proof")'),
    ("module-qualified type (Codex S0 r2)", 'let exists = Foundation.FileManager.default.fileExists(atPath: "/tmp")'),
    ("module-qualified socket (Codex S0 r2)", "_ = Foundation.socket(AF_INET, SOCK_STREAM, 0)"),
    ("call inside a string interpolation (Codex S0 r2)", r'let message = "side effect: \(print(42))"'),
    ("bare function reference (Codex S0 r2)", "let transmit = send\n_ = transmit(-1, nil, 0, 0)"),
    ("backtick-escaped call (Codex S0 r2)", "`print`(42)"),
    ("comment with a parenthesis inside an interpolation (Codex S0 r3)", r'let message = "side effect: \(/* ) */print(42))"'),
    ("the same in a raw string (Codex S0 r3)", r'let message = #"side effect: \#(/* ) */Swift.print(42))"#'),
    ("nested block comment inside an interpolation", r'let message = "x \(/* a /* ) */ b ) */ getenv("HOME"))"'),
    ("line comment inside a multi-line interpolation", 'let m = """\n  \\(1 // )\n  + Int(getchar()))\n  """'),
    ("module-qualified wide-character output (Codex S0 r4)", "_ = Foundation.putwchar(65)"),
    ("module-qualified wide-character input (Codex S0 r4)", "let byte = Foundation.getwchar()"),
    ("module-qualified terminal call (Codex S0 r4)", "_ = Foundation.tcdrain(0)"),
    ("module-qualified C function nobody listed", "let t = Foundation.clock_gettime_nsec_np(1)"),
    ("module-qualified reference to a C function nobody listed", "let f = Foundation.mach_absolute_time"),
    ("module-qualified type nobody listed", "let c = Foundation.NotificationCenter.default"),
    ("unlisted type in an annotation, used through implicit members", "let w: FileWrapper = try .init(url: u, options: [])\nlet d = w.regularFileContents"),
    ("unlisted type as a bare reference", "let c: NotificationCenter = .default"),
    ("unlisted type in a generic argument", "var t: Array<Timer> = []"),
    ("unlisted type behind a typealias", "typealias W = FileWrapper"),
    ("extension of an unlisted type", "extension FileWrapper { }"),
    ("C standard input (Codex S0 r3)", "let byte = getchar()"),
    ("C standard output (Codex S0 r3)", "_ = putchar(65)"),
    ("a C function nobody listed", "let t = clock_gettime_nsec_np(1)"),
    ("another C function nobody listed", "_ = tcgetattr(0, &state)"),
    ("interpolation inside a multi-line string", 'let m = """\n  a \\(FileManager.default.currentDirectoryPath)\n  """'),
    ("interpolation inside a raw string", 'let m = #"x \\#(getenv("HOME"))"#'),
    ("nested interpolation", r'let m = "a \("b \(readLine() ?? "")")"'),
    ("bare POSIX open", 'let fd = open("/tmp/example", 0)'),
    ("write to descriptor 1", "_ = write(1, bytes, count)"),
    ("libc remove", 'remove("/tmp/x")'),
    ("module-qualified libc remove", 'Foundation.remove("/tmp/x")'),
    ("testable import of the CLI", "@testable import briglia"),
    ("kind import", "import struct NIOCore.ByteBuffer"),
    ("preconcurrency import of another module", "@preconcurrency import Network"),
    ("foreign symbol by name", '@_silgen_name("open") func o(_ p: UnsafePointer<CChar>, _ f: Int32) -> Int32'),
    ("objc attribute", "@objc class X: NSObject {}"),
    ("print split over lines", "print\n(secret)"),
    ("process", "let p = Process()"),
    ("environment", 'let v = ProcessInfo.processInfo.environment["X"]'),
    ("getenv", 'let v = getenv("X")'),
    ("url session", "let s = URLSession.shared"),
    ("url request", "var r = URLRequest(url: u)"),
    ("data from a file", "let d = try Data(contentsOf: url)"),
    ("data from a file through a typealias", "typealias D = Data\nlet d = try D(contentsOf: url)"),
    ("data from a file, split", "let d = try Data(\n    contentsOf:\n    url)"),
    ("string from a file", "let s = try String(contentsOfFile: path)"),
    ("standard error handle", "FileHandle.standardError.write(d)"),
    ("write to a path", 'try text.write(toFile: "/tmp/x", atomically: true, encoding: .utf8)'),
    ("a method named after a forbidden call", "struct Codec { func write(_ bytes: [UInt8]) {} }"),
    ("dynamic class lookup", 'let c: AnyClass? = NSClassFromString("NSFileManager")'),
]
CLEAN = r'''import Foundation
import P256K
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
// print(x), FileManager and import NIOCore in a comment
/* open("/tmp/x") in a block comment
   spanning lines */
protocol Connection { func transmit(_ frame: [UInt8]); func shut() }
extension Array where Element == UInt8 { var hexText: String { map { String(format: "%02x", $0) }.joined() } }
public enum Sample {
    static let note = "print(secret) and URLSession inside a string"
    static let text = """
    FileManager.default in a multi-line string, value \(1 + 2)
    """
    @discardableResult
    static func pack(_ parts: [[UInt8]], into out: inout [UInt8], seen: inout Set<String>) -> Int {
        for part in parts { out.append(contentsOf: part) }
        out.insert(contentsOf: [0], at: 0)
        seen.remove("x")
        var copy = out
        copy.remove(at: 0)
        return out.count
    }
    @available(macOS 14, *)
    func label(_ value: [UInt8]) -> String { "hex \(value.map { String(format: "%02x", $0) }.joined())" }
    func relay(_ c: Connection) { c.transmit(frame); c.shut() }
    func digest(_ d: Foundation.Data) -> Int { Swift.max(CryptoKit.SHA256.byteCount, Swift.min(1, 2)) }
    func key() throws -> P256K.Schnorr.PrivateKey { try P256K.Schnorr.PrivateKey(dataRepresentation: [1]) }
}
'''


def selfcheck():
    """Labels of the deliberate breaks that were NOT caught (empty = all caught)."""
    missed = []
    for label, sample in BREAKS:
        if not check_source("import Foundation\n" + sample + "\n"):
            missed.append(label)
    if check_source(CLEAN):
        missed.append("clean sample flagged: " + repr(check_source(CLEAN)))
    with tempfile.TemporaryDirectory() as d:
        os.makedirs(os.path.join(d, "Sources", "Nested", "Deeper"))
        with open(os.path.join(d, "Sources", "Nested", "Deeper", "V.swift"), "w", encoding="utf-8") as f:
            f.write("import\n NIOPosix\n")
        if not violations(d):
            missed.append("violation in a nested directory")

    for sample in (
        "    #if SWIFT_PACKAGE\n    package struct Sample {}\n    #endif",
        "#if os(macOS) && SWIFT_PACKAGE\npackage struct Sample {}\n#endif",
        "public struct Sample { public internal(set) var value: Int = 0 }",
        'struct Sample: CustomDebugStringConvertible { var debugDescription: String { "sample" } }',
        "enum HostChoice { case automatic, preset, remembered\ncase company(String) }",
    ):
        issues = check_source(sample)
        if issues:
            missed.append(f"clean syntax flagged in {sample!r}: {issues!r}")

    # Require the specific rejection so an error in the surrounding syntax
    # cannot mask a missed operation. Check each sample in its own scope.
    for sample, expected_kind, expected_name in (
        ("#if SWIFT_PACKAGE\nread(0, buffer, count)\n#endif", "name", "read"),
        ("#if os(macOS) && SWIFT_PACKAGE\nlink(a, b)\n#endif", "name", "link"),
        ("#if SWIFT_PACKAGE\n#else\nprint(1)\n#endif", "name", "print"),
        ("#if SWIFT_PACKAGE\n#endif\nopen(path, 0)", "name", "open"),
        ("#if SWIFT_PACKAGE\nlet value = unlistedCall()\n#endif", "call", "unlistedCall("),
        ("#if SWIFT_PACKAGE_EXTRA\n#endif", "type", "SWIFT_PACKAGE_EXTRA"),
        ("#if SWIFT_PACKAGE && DEBUG\n#endif", "type", "SWIFT_PACKAGE"),
        ("#if os(iOS) && SWIFT_PACKAGE\n#endif", "type", "SWIFT_PACKAGE"),
        ("let value: SWIFT_PACKAGE? = nil", "type", "SWIFT_PACKAGE"),
        ("public internal(set) var value = readLine()", "name", "readLine"),
        ("public internal(set) var value = internal(set)", "call", "internal("),
        ("public internal(get) var value: Int", "call", "internal("),
        ("internalValue(set)", "call", "internalValue("),
        ('struct Sample: CustomDebugStringConvertible { var debugDescription: String { readLine() ?? "" } }',
         "name", "readLine"),
        ("CustomDebugStringConvertible()", "call", "CustomDebugStringConvertible("),
        ("struct Sample: CustomDebugStringConvertibleExtra {}", "type", "CustomDebugStringConvertibleExtra"),
        ('company("sample")', "call", "company("),
    ):
        issues = check_source(sample)
        if [(kind, message.split()[0]) for _, kind, message in issues] != [(expected_kind, expected_name)]:
            missed.append(f"expected {expected_kind} {expected_name} in {sample!r}, got {issues!r}")
    return missed


def report(prefix="BRIGLIALINK-BOUNDARY"):
    """Print problems; return their number. Used by both scans."""
    problems = 0
    for rel, line, kind, text in violations():
        print(f"{prefix}  {rel}:{line}  forbidden {kind}: {text}  (BrigliaLink does no I/O; not allowlistable)")
        problems += 1
    for label in selfcheck():
        print(f"{prefix}-SELFCHECK  not caught: {label}")
        problems += 1
    return problems


if __name__ == "__main__":
    n = report()
    print(f"BrigliaLink boundary: {len(BREAKS)} deliberate breaks, {n} problem(s)")
    sys.exit(1 if n else 0)
