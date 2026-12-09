#!/usr/bin/env python3
"""Planted bugs for the pinned HTML-to-PDF engine (toolchain plan v7.8 §31,
M5a): the print copy, the engine's arguments and process handling, the
isolation self-test, the engine order, pack facts, the Linux libraries,
AppArmor and Browse pieces, the PDF checks and the status line.

Each mutation edits ONE source location, rebuilds incrementally, runs
`briglia __htmlpdf-selftest --only <group>` and requires the witness check to
fail (judged by break_matcher: `✖ <ID> ` must appear; a `✖ SETUP-` line makes
the run inconclusive). The file is restored afterwards, also on error or
Ctrl-C. Platform-specific bugs carry the platform they can be caught on and
are skipped elsewhere. Local review tool (one debug rebuild per break): run it
under ~/Desktop/briglia-app/tools/heavy.sh with a `tc-` label (Mac), or in the
Linux build container.

Usage: htmlpdf_break_test.py [--only H3,H7] [--list]
"""
import argparse
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / ".build" / "debug" / "briglia"
H = "TelegramConcierge/Services/ToolPacks/HTMLPDF/"
M = "TelegramConcierge/Services/ToolPacks/MacApps/"
COPY, ENG, ST, LIN, STATUS = H + "HTMLPrintCopy.swift", H + "HeadlessShellPDF.swift", H + "HTMLPDFIsolationSelfTest.swift", H + "LinuxChromiumSystem.swift", H + "HTMLPDFStatus.swift"
RENDER, GROUP, BROWSE = M + "HTMLPDFRender.swift", M + "GroupProcess.swift", M + "MacAppBrowse.swift"
ANY, MAC, LINUX = "any", "darwin", "linux"

# (id, label, witness check, selftest group filter, file, [(old, new)], platform)
MUTATIONS = [
    # The print copy (§31.3 item 2)
    ("H1", "the CSP lets same-origin scripts run", "HP61", "isolation self-test", COPY,
     [("static let csp = \"script-src 'none';", "static let csp = \"script-src 'self';")], ANY),
    ("H2", "the CSP <meta> is not injected", "HP41", "engine process", COPY,
     [('        var block = "<meta http-equiv=\\"Content-Security-Policy\\" content=\\"\\(csp)\\">"\n', '        var block = ""\n')], ANY),
    ("H3", "TRAP: script turned off by --blink-settings instead of the CSP", "HP40", "engine process", ENG,
     [('        var f = ["--headless", "--no-first-run", "--disable-gpu", "--no-pdf-header-footer"]',
       '        var f = ["--headless", "--no-first-run", "--disable-gpu", "--no-pdf-header-footer", "--blink-settings=scriptEnabled=false"]')], ANY),
    ("H4", "the copy carries no UTF-8 BOM", "HP1", "print copy", COPY,
     [("        var out = Data(utf8BOM)\n", "        var out = Data()\n")], ANY),
    ("H5", "invalid UTF-8 is accepted", "HP10", "print copy", COPY,
     [("guard !b.contains(0), String(bytes: b, encoding: .utf8) != nil else { return .encoding }",
       "guard !b.contains(0) else { return .encoding }")], ANY),
    ("H6", "a declared non-UTF-8 charset is accepted", "HP11", "print copy", COPY,
     [("            if !utf8Labels.contains(trimHTMLSpace(cs).lowercased()) { return .encoding }\n", "")], ANY),
    ("H7", "`<!-->` does not end a comment", "HP4", "print copy", COPY,
     [("                if c == 0x2D { s = .startDash } else if c == 0x3E { return i + 1 } else { s = .comment; continue }",
       "                if c == 0x2D { s = .startDash } else { s = .comment; continue }")], ANY),
    ("H8", "`--!>` does not end a comment", "HP5", "print copy", COPY,
     [("                if c == 0x2D { s = .endDash } else if c == 0x3E { return i + 1 } else { s = .comment; continue }",
       "                if c == 0x2D { s = .endDash } else { s = .comment; continue }")], ANY),
    ("H9", "refresh is on the harmless list", "HP12", "print copy", COPY,
     [('"content-security-policy", "default-style"]', '"content-security-policy", "default-style", "refresh"]')], ANY),
    # H10 retired as masked by design (gate 2026-12-06): an entity-encoded http-equiv can never equal an
    # allow-listed value, so the allow-list refuses it whenever the "&" guard is removed. Replacements:
    ("H10a", "the http-equiv allow-list is removed (outer safeguard)", "HP13", "print copy", COPY,
     [("            if !harmlessHttpEquiv.contains(norm) { return .metaRefresh }\n", "")], ANY),
    ("H10b", "both the allow-list and the character-reference guard are removed", "HP13", "print copy", COPY,
     [("            if v.contains(\"&\") { return .metaRefresh }\n", ""),
      ("            if !harmlessHttpEquiv.contains(norm) { return .metaRefresh }\n", "")], ANY),
    ("H11", "the last duplicate attribute wins", "HP14", "print copy", COPY,
     [("if !n.isEmpty, attrs[n] == nil { attrs[n] = String(decoding: value, as: UTF8.self) }",
       "if !n.isEmpty { attrs[n] = String(decoding: value, as: UTF8.self) }")], ANY),
    ("H12", "the stale-copy sweep ignores the start time (pid reuse)", "HP21", "print copy files", COPY,
     [("            if alive, ProcessStart.token(pid) == String(parts[1]) { continue }", "            if alive { continue }")], ANY),
    ("H13", "the copy is world-readable", "HP20", "print copy files", COPY,
     [("O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)", "O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)")], ANY),
    ("H14", "an unwritable input folder falls back to printing the input itself", "HP22", "print copy files", ENG,
     [('        do { copy = try HTMLPrintCopy.create(next: input, bytes: bytes) } catch { return .folderNotWritable("\\(error)") }',
       '        do { copy = try HTMLPrintCopy.create(next: input, bytes: bytes) } catch { return .done(render(executable: executable, page: input, output: output, isolated: true, fontsConf: fontsConf, part2: part2, deadline: deadline)) }')], ANY),
    # Arguments, environment, process (§31.3 items 3–5, 8)
    ("H15", "--use-mock-keychain dropped on macOS", "HP30", "engine arguments", ENG,
     [('        if platform == .macosArm64 { f.append("--use-mock-keychain") }\n', "")], MAC),
    ("H16", "the WebRTC network-off flag dropped", "HP31", "engine arguments", ENG,
     [('        "--webrtc-ip-handling-policy=disable_non_proxied_udp",\n', "")], ANY),
    ("H17", "the isolationConfigId ignores the CSP", "HP32", "engine arguments", ENG,
     [('"csp": .string(csp), "injection": .int(injectionFormat),', '"injection": .int(injectionFormat),')], ANY),
    ("H18", "the engine inherits Briglia's environment", "HP33", "engine arguments", ENG,
     [('        var env = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "TMPDIR": run.path + "/"]',
       '        var env = ProcessInfo.processInfo.environment; env["TMPDIR"] = run.path + "/"')], ANY),
    ("H19", "only the leader is signalled at the deadline", "HP45b", "engine process", GROUP,
     [("            if cancelled || Date() >= deadline {\n                killpg(pid, SIGTERM)", "            if cancelled || Date() >= deadline {\n                kill(pid, SIGTERM)")], ANY),
    ("H20", "no KILL after TERM at the deadline", "HP46", "engine process", GROUP,
     [("                killpg(pid, SIGKILL)\n                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}\n                return cancelled ? .cancelled : .timedOut",
       "                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}\n                return cancelled ? .cancelled : .timedOut")], ANY),
    ("H21", "'No usable sandbox' is not recognised", "HP47", "engine process", ENG,
     [('        if stderr.contains("No usable sandbox") { return .sandboxUnavailable(String(stderr.suffix(400))) }\n', "")], ANY),
    ("H22", "a missing library is not recognised", "HP48", "engine process", ENG,
     [('        if let r = stderr.range(of: "error while loading shared libraries: ") {', '        if let r = stderr.range(of: "error while loading shared libraries: XX") {')], ANY),
    ("H23", "a quarantined member is not recognised", "HP51", "engine process", ENG,
     [('        return getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0', "        return false")], MAC),
    ("H24", "the print deadline parameter is ignored", "HP45", "engine process", ENG,
     [("        return .done(render(executable: executable, page: copy, output: output, isolated: true, fontsConf: fontsConf, part2: part2, deadline: deadline))",
       "        return .done(render(executable: executable, page: copy, output: output, isolated: true, fontsConf: fontsConf, part2: part2))")], ANY),
    # Isolation self-test (§31.5)
    ("H25", "a silent control counts as a pass", "HP63", "isolation self-test", ST,
     [("        guard ctl.tcpAccepts > 0, ctl.udpPackets > 0 else {", "        guard ctl.tcpAccepts >= 0 else {")], ANY),
    ("H26", "production traffic is ignored", "HP62", "isolation self-test", ST,
     [("        if prod.tcpAccepts > 0 || prod.udpPackets > 0 { return .leaked(tcp: prod.tcpAccepts, udp: prod.udpPackets) }\n", "")], ANY),
    ("H27", "the self-test record ignores the generation", "HP66", "isolation self-test", ST,
     [("$0.digest == e.digest && $0.generation == e.generation && $0.isolationConfigId == configId",
       "$0.digest == e.digest && $0.isolationConfigId == configId")], ANY),
    ("H28", "a failing self-test is cached", "HP67", "isolation self-test", ST,
     [('        case .leaked(let tcp, let udp): return .failed("traffic left the engine (tcp \\(tcp), udp \\(udp))")',
       '        case .leaked(let tcp, let udp): remember(HTMLPDFSelfTestRecord(digest: e.digest, generation: e.generation, isolationConfigId: HeadlessShellPDF.isolationConfigId, version: e.version, passedAt: Date(), productionTcp: tcp, productionUdp: udp, controlTcp: 0, controlUdp: 0)); return .failed("leak")')], ANY),
    # Engine order and the request (§31.1, §31.4)
    ("H29", "installing falls back to WebKit", "HP71", "decision", RENDER,
     [("        case .installing(let s): return .installing(s)", "        case .installing(let s): return f.webkitAdmitted ? .webkit(reason: s) : .installing(s)")], ANY),
    ("H30", "a blocked state falls back", "HP72", "decision", RENDER,
     [("        case .blocked(let failure): return .refuse(reason: nil, failure)", "        case .blocked: return f.webkitAdmitted ? .webkit(reason: \"x\") : .installing(\"x\")")], ANY),
    ("H31", "an unadmitted WebKit prints anyway (macOS)", "HP74", "decision", RENDER,
     [("            guard f.webkitAdmitted else {", "            guard f.webkitAdmitted || true else {")], MAC),
    # H32 retired as masked by design (gate 2026-12-06): the content pre-check refuses the page before any
    # engine runs, so the engine-path refusal mapping is never reached. Replacements:
    ("H32a", "the content pre-check before engine choice is removed (outer safeguard)", "HP82", "render request", RENDER,
     [("        if let why = HTMLPrintCopy.check(content) {", "        if let why = HTMLPrintCopy.check(content), Bool(\"false\") == true {")], ANY),
    ("H32b", "the pre-check is removed and an engine-path refusal is reported as a render failure", "HP82", "render request", RENDER,
     [("        if let why = HTMLPrintCopy.check(content) {", "        if let why = HTMLPrintCopy.check(content), Bool(\"false\") == true {"),
      ('        case .refused(let why): r.error = "bad_request"; r.cause = why.rawValue', '        case .refused(let why): r.error = "render_failed"; r.cause = why.rawValue')], ANY),
    ("H33", "publication may replace an existing file", "HP84", "render request", RENDER,
     [("        return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0", "        return rename(from, to) == 0")], MAC),
    ("H34", "publication may replace an existing file (Linux)", "HP84", "render request", RENDER,
     [("        guard link(from, to) == 0 else { return false }", "        unlink(to); guard link(from, to) == 0 else { return false }")], LINUX),
    ("H35", "the owner is asked as a background request", "HP93", "pack facts", RENDER,
     [('"pins": table.digest, "origin": "launcher"], timeout: 5)', '"pins": table.digest, "origin": "background"], timeout: 5)')], ANY),
    ("H36", "no assistant is treated as installing", "HP91", "pack facts", RENDER,
     [("        } catch OwnerSocket.Failure.unavailable {\n            return .noOwner(", "        } catch OwnerSocket.Failure.unavailable {\n            return .installing(\"x\"); _ = (")], ANY),
    # Linux pieces (§31.7)
    ("H37", "the profile uses a g*/ folder that does not exist", "HP103", "linux pure", LIN,
     [('"\\(r)/\\(HeadlessShellPDF.pack)/*-g[0-9]*/\\(HeadlessShellPDF.member)"', '"\\(r)/\\(HeadlessShellPDF.pack)/*/g*/\\(HeadlessShellPDF.member)"')], ANY),
    ("H38", "AppArmor special characters are not refused", "HP104", "linux pure", LIN,
     [("        if let bad = root.first(where: { specialCharacters.contains($0) ||", "        if let bad = root.first(where: { false &&")], ANY),
    ("H39", "the attachment matcher accepts any generation suffix", "HP106", "linux pure", LIN,
     [("if r.upperBound < gen.endIndex, gen[r.upperBound].isASCII, gen[r.upperBound].isNumber { return true }",
       "if r.upperBound < gen.endIndex { return true }")], ANY),
    ("H40", "a store writable by others gets a profile", "HP107", "linux pure", LIN,
     [("                guard owner == uid, mode & 0o002 == 0, groupOK else { return false }", "                guard owner == uid else { return false }")], ANY),
    ("H41", "ldconfig output is misparsed", "HP102", "linux pure", LIN,
     [('            guard let first = t.split(separator: " ").first, first.contains(".so") else { continue }',
       '            guard let first = t.split(separator: " ").last, first.contains(".so") else { continue }')], ANY),
    ("H42", "Debian 13/Ubuntu 24.04 names lose t64", "HP100", "linux pure", LIN,
     [('            let s = t64 ? "t64" : ""', '            let s = ""')], ANY),
    ("H43", "Browse on the pack without the sandbox switch", "HP108", "linux pure", BROWSE,
     [('                   browserKey: "chromium", ManagedBrowseRuntime.sandboxKey: "1"]', '                   browserKey: "chromium"]')], ANY),
    ("H44", "chromium alone counts as the user's Chrome", "HP109", "linux pure", BROWSE,
     [('        find("google-chrome") ?? find("google-chrome-stable")', '        find("google-chrome") ?? find("google-chrome-stable") ?? find("chromium")')], ANY),
    # PDF checks (§31.3 item 5)
    ("H45", "page objects are counted without the page tree", "HP113", "pdf checks", ENG,
     [("              let count = integer(after: \"/Count\", in: pages), count >= 1 else { return nil }",
       "              let count = integer(after: \"/Count\", in: pages) else { return nil }")], ANY),
    ("H46", "the startxref pointer's target is not checked", "HP112b", "pdf checks", ENG,
     [('        guard at.starts(with: Array("xref".utf8)) || objectHeader(at) != nil else { return nil }',
       '        guard at.starts(with: Array("xref".utf8)) || objectHeader(at) != nil || true else { return nil }')], ANY),
    ("H48", "every <meta candidate is not checked on its own (a false one hides a real one)", "HP17", "print copy", COPY,
     [("                    tags.append(MetaTag(attributes: attrs))\n                }",
       "                    tags.append(MetaTag(attributes: attrs))\n                    i = end\n                    continue\n                }")], ANY),
    ("H49", "content errors are checked only on the pack path", "HP82", "render request", RENDER,
     [("        if let why = HTMLPrintCopy.check(content) {", "        if let why = HTMLPrintCopy.check(content), false {")], ANY),
    ("H50", "cancellation is not honoured while the engine runs", "HP52", "engine process", GROUP,
     [("            let cancelled = cancelRequested\n", "            let cancelled = false\n")], ANY),
    ("H51", "the command installs no cancellation handler", "HP53", "cancel process", "TelegramConcierge/CLI/MacAppCommands.swift",
     [("        let caught = HTMLPDFCancellation.install()\n", "        let caught = HTMLPDFCancellation()\n")], ANY),
    ("H52", "a stale or unloaded AppArmor profile is not reinstalled", "HP103b", "linux pure", LIN,
     [("        existing != desired || loadedSha256 != PackCanonicalJSON.sha256Hex(.string(desired))", "        existing == nil")], ANY),
    ("H54", "cancellation during the self-test reads as a failed test (fallback)", "HP54", "engine process", ST,
     [("        if prodOut == .done(.cancelled) || prodOut == .refused(.cancelled) || GroupProcess.cancelRequested { return .cancelled }\n", "")], ANY),
    ("H55", "cancellation in the control run reads as a failed test", "HP54b", "engine process", ST,
     [("        if ctlOut == .done(.cancelled) || GroupProcess.cancelRequested { return .cancelled }\n", "")], ANY),
    ("H56", "the <meta scan has no work budget", "HP19b", "print copy", COPY,
     [("                    guard let end else { return MetaScan(tags: tags, exhausted: true, cancelled: false) }\n                    left -= end - k",
       "                    guard let end else { return MetaScan(tags: tags, exhausted: false, cancelled: false) }\n                    left = Int.max")], ANY),
    ("H57", "a render cancelled during admission still tries WebKit", "HP75", "decision", RENDER,
     [('        case .cancelled: return .refuse(reason: nil, HTMLPDFFailure(error: "cancelled"))',
       '        case .cancelled: return f.webkitAdmitted ? .webkit(reason: "x") : .refuse(reason: nil, HTMLPDFFailure(error: "cancelled"))')], ANY),
    ("H58", "the engine gets the pack's relative fonts.conf (Linux: Inter never found)", "HP35", "engine process", ENG,
     [("        let conf = fontsConf.map { PackFontsConfig.write(packConf: $0, into: run) }", "        let conf = fontsConf")], LINUX),
    ("H59", "the relative font folder is kept", "HP34", "engine arguments", H + "PackFontsConfig.swift",
     [('        return packText.replacingOccurrences(of: relativeDir, with: "<dir>\\(xmlEscaped(fontsDir))</dir>")', "        return packText")], ANY),
    ("H53", "the proxy row trusts a failed render", "HP68", "isolation self-test", H + "HTMLPDFMatrix.swift",
     [("        if case .done(.pdf) = cr, case .done(.pdf) = pr {\n            verdict = (pt > 0 || pu > 0) ? \"leak\" : (ct > 0 ? \"pass\" : \"inconclusive\")\n            // An unexercised",
       "        if true {\n            verdict = (pt > 0 || pu > 0) ? \"leak\" : (ct > 0 ? \"pass\" : \"inconclusive\")\n            // An unexercised")], ANY),
    # Status (§31.8)
    # --- M6a (plan v7.11 §34.3) ---
    ("H75", "a non-loopback address goes into the record as it is", "HP127", "isolation self-test", H + "HTMLPDFMatrix.swift",
     [('            return "\\(HTMLPDFMatrix.addressClass(host)):\\(id)"', "            return host")], ANY),
    ("H76", "the record names the absolute executable", "HP127", "isolation self-test", H + "HTMLPDFMatrix.swift",
     [("executable: storeRelative(e.executable),\n                                   runner: runner(), excludedDestinations: excluded.map(L)",
       "executable: e.executable,\n                                   runner: runner(), excludedDestinations: excluded.map(L)")], ANY),
    ("H74", "group write by any group counts as private", "HP126", "linux pure", LIN,
     [("            let groupOK = mode & 0o020 == 0 || (owner == uid && isPrivate(UInt32(st.st_gid), uid) && !hasACL(path))",
       "            let groupOK = true")], ANY),
    ("H78", "a loopback alias counts as a non-loopback destination", "HP129", "isolation self-test", H + "HTMLPDFMatrix.swift",
     [('            if b[0] == 127 { return "loopback-ipv4" }                // the whole 127.0.0.0/8 (round-2 review 2)\n', "")], ANY),
    ("H79", "an engine failure's own text goes into the public verdict", "HP129", "isolation self-test", H + "HTMLPDFMatrix.swift",
     [('        case .done(.failed): return "engine failed"', '        case .done(.failed(let s)): return s'),
      ('        case .inputUnreadable: return "input unreadable"', '        case .inputUnreadable(let s): return s')], ANY),
    ("H77", "an access ACL does not void the private-group exception", "HP128", "linux pure", LIN,
     [("(owner == uid && isPrivate(UInt32(st.st_gid), uid) && !hasACL(path))", "(owner == uid && isPrivate(UInt32(st.st_gid), uid))")], ANY),
    ("H70", "the base flags ignore the platform (macOS flags everywhere)", "HP122", "engine arguments", H + "HeadlessShellPDF.swift",
     [("        if platform == .macosArm64 { f.append(\"--use-mock-keychain\") }", "        f.append(\"--use-mock-keychain\")")], ANY),
    ("H71", "the matrix accepts a lease of another pin digest", "HP124", "engine arguments", H + "HTMLPDFMatrix.swift",
     [("        return name.hasPrefix(\"\\(version)-\\(digest.prefix(32))-g\")", "        return name.hasPrefix(\"\\(version)-\")")], ANY),
    ("H72", "the case spec drops the UDP case", "HP123", "engine arguments", H + "HTMLPDFMatrix.swift",
     [("            \"udp\": all.filter(\\.1).map(\\.0),", "            \"udp\": [String](),")], ANY),
    ("H73", "the record no longer states the kernel setting (Linux)", "HP125", "engine arguments", H + "HTMLPDFMatrix.swift",
     [("        r[\"usernsRestriction\"] = (try?", "        r[\"usernsRestrictionX\"] = (try?")], LINUX),
    ("H47", "the status names the wrong engine", "HP120", "status", STATUS,
     [('engine = "Briglia\'s Chrome headless shell"', 'engine = "Google Chrome"')], ANY),
]


def build():
    # the workflow build (ci.yml): default build system, never --build-system native
    r = subprocess.run(["swift", "build", "-j", "2"], cwd=ROOT, capture_output=True, text=True)
    return r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]


def selftest(group):
    """A hanging run is stopped (its whole session) and judged inconclusive,
    never left to abort the suite (round-1 review, H20)."""
    with tempfile.TemporaryDirectory() as tmp:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_"))}
        env.update(HOME=tmp, XDG_CONFIG_HOME=f"{tmp}/c", XDG_DATA_HOME=f"{tmp}/d")
        p = subprocess.Popen([str(BIN), "__htmlpdf-selftest", "--only", group], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, env=env, start_new_session=True)
        try:
            out, _ = p.communicate(timeout=600)
            return p.returncode, out
        except subprocess.TimeoutExpired:
            # Every process of the run's session, including engine groups the
            # run created (setpgid keeps the session): round-2 review.
            subprocess.run(["pkill", "-KILL", "-s", str(p.pid)])
            try:
                os.killpg(p.pid, 9)
            except ProcessLookupError:
                pass
            out, _ = p.communicate()
            subprocess.run(["pkill", "-KILL", "-f", "^/bin/sleep 297$"])
            return -9, (out or "") + "\n(selftest timed out after 600 s)"
        finally:
            # A normal end can still leave a stand-in engine group behind when
            # a planted bug broke the cleanup: the whole session goes.
            subprocess.run(["pkill", "-KILL", "-s", str(p.pid)], capture_output=True)


def apply(path, pairs):
    text = path.read_text()
    for old, new in pairs:
        if text.count(old) != 1:
            return None, f"anchor found {text.count(old)}×: {old[:60]!r}"
        text = text.replace(old, new, 1)
    return text, None


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--only")
    p.add_argument("--list", action="store_true")
    a = p.parse_args()
    chosen = set(a.only.split(",")) if a.only else None
    if a.list:
        for m in MUTATIONS:
            print(f"{m[0]:4} {m[2]:5} {m[6]:6} {m[1]}")
        return 0
    pre = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/HTMLPDFSelftest*.swift"])
    caught = total = 0
    missed = []
    here = "darwin" if sys.platform == "darwin" else "linux"
    try:
        for mid, label, witness, group, rel, pairs, plat in MUTATIONS:
            if chosen and mid not in chosen:
                continue
            if plat not in (ANY, here):
                print(f"· {mid} skipped here ({plat} only): {label}")
                continue
            total += 1
            path = ROOT / rel
            original = path.read_text()
            mutated, err = apply(path, pairs)
            if err:
                print(f"✖ {mid} {label}: {err}", flush=True)
                missed.append(mid)
                continue
            try:
                path.write_text(mutated)
                ok, out = build()
                if not ok:
                    print(f"✖ {mid} {label}: mutated tree does not compile (break not meaningful)\n{out[-800:]}")
                    missed.append(mid)
                    continue
                verdict = "inconclusive"
                for _ in range(2):
                    rc, out = selftest(group)
                    verdict = break_matcher.judge(out, rc, witness, pre)
                    if verdict != "inconclusive":
                        break
                if verdict in ("assertion", "precondition"):
                    caught += 1
                    line = next((l for l in out.splitlines() if l.startswith(f"✖ {witness} ")), "")
                    print(f"✔ {mid} caught by {witness} ({verdict}): {label} — {line[:120]}", flush=True)
                else:
                    missed.append(mid)
                    print(f"✖ {mid} {verdict.upper()}: {label} (witness {witness})", flush=True)
            except Exception as e:  # noqa: BLE001 — one broken bug must not skip the restore build
                missed.append(mid)
                print(f"✖ {mid} ERROR: {label}: {e!r}", flush=True)
            finally:
                path.write_text(original)
    finally:
        # Also after an interruption or an error: the restored tree's build replaces a planted one.
        ok, _ = build()
    print(f"\n{caught}/{total} planted bugs caught; restored tree {'builds' if ok else 'DOES NOT BUILD'}"
          + (f"; missed: {','.join(missed)}" if missed else ""))
    return 0 if caught == total and ok else 1


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
