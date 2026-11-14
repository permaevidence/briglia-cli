#!/usr/bin/env python3
"""BrigliaLink does no I/O and opens no connection.

BrigliaLink/ holds the phone link's crypto and wire protocol and is shared
with the iOS app. The host (the CLI, the app) supplies every file, socket and
log; the module itself may only compute. This check enforces that, and both
source scans (private_storage_scan.py, model_request_scan.py) run it. A
violation cannot be allowlisted.

How it checks (comments and string literals are removed first, and every
pattern tolerates line breaks, so splitting a call over lines hides nothing):

  * imports: only ALLOWED_IMPORTS, whatever attributes (`@_exported`,
    `@testable`, `@preconcurrency`, …) or kind (`import struct X.Y`) precede
    the module name;
  * forbidden names as whole tokens anywhere (FileManager, URLSession,
    Process, ProcessInfo, Darwin, Glibc, stdout, …);
  * forbidden free-function calls (print, fopen, open, read, write, socket,
    getenv, …): a call not preceded by `.`. BrigliaLink's own methods must
    therefore not be called unqualified under these names (use `self.` or
    another name);
  * forbidden member spellings (`.write(to:`, `contentsOf:`, …).

Standard library only. Usage: briglia_link_boundary.py   (exit 1 on a problem)
"""
import os
import re
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LINK = os.path.join(ROOT, "BrigliaLink")

ALLOWED_IMPORTS = {"Foundation", "P256K", "CryptoKit", "Crypto"}

IMPORT = re.compile(
    r"(?:@\w+(?:\([^)]*\))?\s+)*\bimport\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?([A-Za-z_]\w*)")

FORBIDDEN_NAMES = [
    "FileManager", "FileHandle", "Process", "Pipe", "ProcessInfo", "Bundle", "UserDefaults",
    "URLSession", "URLRequest", "URLSessionWebSocketTask", "NWConnection", "NWListener",
    "InputStream", "OutputStream", "Stream", "CFSocket", "CFStream", "DispatchIO", "DispatchSource",
    "NSXPCConnection", "NSLog", "Darwin", "Glibc", "Musl", "WinSDK", "Bionic",
    "stdin", "stdout", "stderr", "STDIN_FILENO", "STDOUT_FILENO", "STDERR_FILENO", "environ",
]
NAMES = re.compile(r"(?<![\w.])(?:" + "|".join(FORBIDDEN_NAMES) + r")\b")

FORBIDDEN_CALLS = [
    "print", "debugPrint", "dump", "readLine", "fputs", "puts", "printf", "fprintf", "fopen", "fdopen", "fwrite",
    "fread", "fclose", "fflush", "open", "openat", "creat", "read", "write", "pread", "pwrite", "close", "dup",
    "dup2", "pipe", "fileno", "socket", "connect", "bind", "listen", "accept", "recv", "recvfrom", "send",
    "sendto", "getaddrinfo", "gethostbyname", "mkdir", "mkdirat", "rmdir", "unlink", "rename", "remove",
    "stat", "lstat", "fstat", "access", "opendir", "readdir", "getenv", "setenv", "putenv", "system", "popen",
    "posix_spawn", "fork", "execv", "execve", "dlopen", "dlsym", "mmap", "syslog", "os_log",
]
CALLS = re.compile(r"(?<![\w.])(?:" + "|".join(FORBIDDEN_CALLS) + r")\s*\(")

MEMBERS = re.compile(
    r"\.write\s*\(\s*to(?:File)?\s*:|\bcontentsOf(?:File|URL)?\s*:|\bcreateFile\s*\(|\bcreateDirectory\s*\(|"
    r"\bremoveItem\s*\(|\bcopyItem\s*\(|\bmoveItem\s*\(|\.standard(?:Output|Error|Input)\b|"
    r"\bforWritingTo\s*:|\bforReadingFrom\s*:|\bforUpdating\s*:")


def strip_comments_and_strings(text):
    """Replace comments and string literals by spaces, keeping every newline
    (so positions still map to source lines)."""
    out = []
    i, n = 0, len(text)

    def blank(chunk):
        return "".join(c if c == "\n" else " " for c in chunk)

    while i < n:
        two = text[i:i + 2]
        if two == "//":
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(blank(text[i:j]))
            i = j
        elif two == "/*":
            depth, j = 1, i + 2
            while j < n and depth:
                if text[j:j + 2] == "/*":
                    depth += 1
                    j += 2
                elif text[j:j + 2] == "*/":
                    depth -= 1
                    j += 2
                else:
                    j += 1
            out.append(blank(text[i:j]))
            i = j
        elif text[i] == '"' or (text[i] == "#" and re.match(r'#+"', text[i:])):
            hashes = len(re.match(r"#*", text[i:]).group(0))
            start = i + hashes
            triple = text[start:start + 3] == '"""'
            close = ('"""' if triple else '"') + "#" * hashes
            j = start + (3 if triple else 1)
            while j < n:
                if text.startswith(close, j):
                    j += len(close)
                    break
                if not hashes and text[j] == "\\":
                    j += 2
                    continue
                if not triple and text[j] == "\n":
                    break   # unterminated single-line literal: stop at the line end
                j += 1
            out.append(blank(text[i:j]))
            i = j
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def check_source(text):
    """[(line number, kind, matched text)] for one Swift source."""
    code = strip_comments_and_strings(text)
    found = []

    def line_of(pos):
        return code.count("\n", 0, pos) + 1

    for m in IMPORT.finditer(code):
        if m.group(1) not in ALLOWED_IMPORTS:
            found.append((line_of(m.start(1)), "import", " ".join(m.group(0).split())))
    for kind, pattern in (("name", NAMES), ("call", CALLS), ("member", MEMBERS)):
        for m in pattern.finditer(code):
            found.append((line_of(m.start()), kind, " ".join(m.group(0).split())))
    return sorted(found)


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
    ("bare POSIX open", 'let fd = open("/tmp/example", 0)'),
    ("write to descriptor 1", "_ = write(1, bytes, count)"),
    ("testable import of the CLI", "@testable import briglia"),
    ("kind import", "import struct NIOCore.ByteBuffer"),
    ("preconcurrency import", "@preconcurrency import Network"),
    ("print", "print(secret)"),
    ("print split over lines", "print\n(secret)"),
    ("process", "let p = Process()"),
    ("environment", 'let v = ProcessInfo.processInfo.environment["X"]'),
    ("getenv", 'let v = getenv("X")'),
    ("url session", "let s = URLSession.shared"),
    ("url request", "var r = URLRequest(url: u)"),
    ("file manager", "FileManager.default.fileExists(atPath: x)"),
    ("data from a file", "let d = try Data(contentsOf: url)"),
    ("data from a file, split", "let d = try Data(\n    contentsOf:\n    url)"),
    ("standard error handle", "FileHandle.standardError.write(d)"),
    ("socket", "let s = socket(AF_INET, SOCK_STREAM, 0)"),
]
CLEAN = '''import Foundation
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
    FileManager.default in a multi-line string
    """
    func encode(_ value: [UInt8]) -> String { value.map { String(format: "%02x", $0) }.joined() }
    func relay(_ c: Connection) { c.send(frame); c.close(); self.write(frame) }
}
'''


def selfcheck():
    """Names of the deliberate breaks that were NOT caught (empty = all caught)."""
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
