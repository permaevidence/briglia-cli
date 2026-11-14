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

What a text check cannot do (stated so nobody mistakes it for a sandbox): it
does not resolve types, so I/O reached through a name that is not on the list
(a Foundation API nobody thought of) passes; the list is reviewed whenever
BrigliaLink gains an import. The compensating controls are the import and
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
    "fputs", "puts", "printf", "fprintf", "vprintf", "fopen", "fdopen", "freopen", "fwrite", "fread", "fgets",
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
MEMBER_ONLY = {"remove"}                       # allowed as `value.remove(…)` only
CONTENTS_OF_CALLERS = {"append", "insert"}     # `x.append(contentsOf:` / `x.insert(contentsOf:`

IDENT = re.compile(r"[A-Za-z_$][A-Za-z0-9_$]*")


def tokenize(text, line=1):
    """[(value, line)] of identifiers and punctuation. Comments and string
    text are dropped; string interpolations are tokenized as code; an
    identifier in backticks is yielded without them."""
    out = []
    i, n = 0, len(text)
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
            depth, j = 1, i + 2
            while j < n and depth:
                if text[j:j + 2] == "/*":
                    depth, j = depth + 1, j + 2
                elif text[j:j + 2] == "*/":
                    depth, j = depth - 1, j + 2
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
                out.append((c, line))
                i += 1
    return out


def _string(text, i, line, out):
    """Consume one string literal starting at text[i]; tokenize its
    interpolations into `out`. Returns (next index, line)."""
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
            # interpolation: balanced parentheses, nested literals included
            k = j + len(escape) + 1
            begin, depth, inner_line = k, 1, line
            while k < n and depth:
                ch = text[k]
                if ch == '"' or (ch == "#" and re.match(r'#+"', text[k:])):
                    k, line = _string(text, k, line, [])
                    continue
                if ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
                elif ch == "\n":
                    line += 1
                k += 1
            out.extend(tokenize(text[begin:k - 1], inner_line))
            j = k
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


def check_source(text):
    """[(line number, kind, text)] for one Swift source."""
    toks = tokenize(text)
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
        elif tok in MEMBER_ONLY:
            on_value = (prev == "." and prev2 not in MODULE_NAMES
                        and (IDENT.fullmatch(prev2 or "") is not None or prev2 in (")", "]", "?", "!")))
            if not on_value:
                found.append((line, "name", tok + " (only as a member of a value)"))
        elif tok == "contentsOf":
            if not (prev == "(" and prev2 in CONTENTS_OF_CALLERS and nxt == ":"):
                found.append((line, "name", "contentsOf (only append(contentsOf:) / insert(contentsOf:))"))
    return sorted(set(found))


def violations(root=None):
    """[(relative path, line, kind, text)] for every Swift file under BrigliaLink/."""
    root = root or LINK
    out = []
    for dirpath, _, names in os.walk(root):
        for name in sorted(names):
            if name.endswith(".swift"):
                path = os.path.join(dirpath, name)
                with open(path, encoding="utf-8") as f:
                    for line, kind, text in check_source(f.read()):
                        out.append((os.path.relpath(path, ROOT if root == LINK else root), line, kind, text))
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
