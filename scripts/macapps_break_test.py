#!/usr/bin/env python3
"""Planted bugs for the macOS official-app track (toolchain plan v7.4 §26–§28: B1 detection and Browse, B2 HTML→PDF,
B3 unattended install).

Each mutation edits ONE source location, rebuilds incrementally, runs
`briglia __macapps-selftest --only <group>` and requires the witness check to
fail (judged by break_matcher: `✖ <ID> ` must appear; a `✖ SETUP-` line makes
the run inconclusive). The file is restored afterwards, also on error or
Ctrl-C. Local review tool (one debug rebuild per break): run it under
~/Desktop/briglia-app/tools/heavy.sh with a `tc-` label.

Usage: macapps_break_test.py [--only P3,P7] [--list]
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
T = "TelegramConcierge/Services/ToolPacks/MacApps/"
SPEC, DET, BROWSE, REG = T + "MacAppSpec.swift", T + "MacAppDetection.swift", T + "MacAppBrowse.swift", "TelegramConcierge/Services/MCPRegistry.swift"
SUP, SUPPORT, INST, SRC = T + "MacAppSupervisor.swift", T + "MacAppInstallSupport.swift", T + "MacAppInstaller.swift", T + "MacAppSource.swift"
DL = "TelegramConcierge/Services/ToolPacks/PackDownload.swift"
STATUS, HOOKS = T + "MacAppStatus.swift", "TelegramConcierge/Services/ToolPacks/PackStatusText.swift"
MATRIX, MDNS, MRUN = T + "WebKitMatrix.swift", T + "WebKitMatrix+DNS.swift", T + "WebKitMatrix+Run.swift"
CHROME, ADMIT, RENDER, WK, GROUP = (T + "ChromeHTMLPDF.swift", T + "HTMLPDFAdmission.swift", T + "HTMLPDFRender.swift",
                                    T + "WebKitPDF.swift", T + "GroupProcess.swift")

# (id, label, witness check, selftest group filter, file, [(old, new)])
MUTATIONS = [
    # B1: detection and Browse
    ("Q1", "Chrome's compiled TeamID changed", "MA1", "specs", SPEC,
     [('leaf[subject.OU] = "EQHXZ8M8AV""#,\n        displayName: "Google Chrome")', 'leaf[subject.OU] = "EQHXZ8M8AW""#,\n        displayName: "Google Chrome")')]),
    ("Q2", "detection skips the signature check", "MA20", "reject impostor", DET,
     [("        guard check.ok else {", "        guard check.ok || true else {")]),
    ("Q3", "the lowest version wins", "MA13", "detect both", DET,
     [("if MacAppVersion.compare(c.version, b.version) == .orderedDescending { best = c }",
       "if MacAppVersion.compare(c.version, b.version) == .orderedAscending { best = c }")]),
    ("Q4", "an executable name with a slash is accepted", "MA27", "reject shapes", DET,
     [('guard let exeName = info["CFBundleExecutable"] as? String, !exeName.isEmpty, !exeName.contains("/"),',
       'guard let exeName = info["CFBundleExecutable"] as? String, !exeName.isEmpty,')]),
    ("Q5", "the detection cache never expires", "MA41", "cache", DET,
     [("now.timeIntervalSince(hit.checkedAt) < cacheSeconds", "now.timeIntervalSince(hit.checkedAt) < cacheSeconds * 1000")]),
    ("Q6", "Browse launches without the sandbox variable", "MA50", "browse", BROWSE,
     [('?? notInstalledPath, sandboxKey: "1"]', '?? notInstalledPath]')]),
    ("Q7", "no executable passed when Chrome is missing (Playwright searches by itself)", "MA51", "browse", BROWSE,
     [("        return [executableKey: detection?.selected?.executable ?? notInstalledPath, sandboxKey: \"1\"]",
       "        guard let exe = detection?.selected?.executable else { return [sandboxKey: \"1\"] }\n        return [executableKey: exe, sandboxKey: \"1\"]")]),
    ("Q8", "the saved entry's values win over the runtime choice", "MA52", "browse", REG,
     [("        for (k, v) in runtime { env[k] = v }", "        for (k, v) in runtime where env[k] == nil { env[k] = v }")]),
    ("Q9", "an unreadable seam falls back to the real folders", "MA43", "seams", SPEC,
     [("            return MacAppSeamFile(roots: [], launchServices: false, specs: nil, floors: nil, proven: nil)", "            return nil")]),
    # B2: HTML→PDF
    ("Q20", "WebKit chosen although Chrome is admitted", "MB1", "decision", RENDER,
     [("        case .admitted(let c): return .chrome(c)", "        case .admitted: why = \"x\"")]),
    ("Q21", "an unadmitted WebKit prints anyway", "MB4", "decision", RENDER,
     [("        guard f.webkitAdmitted else {", "        guard f.webkitAdmitted || true else {")]),
    ("Q22", "the WebRTC isolation flag is dropped", "MB11", "chrome flags", CHROME,
     [('        "--webrtc-ip-handling-policy=disable_non_proxied_udp",\n', "")]),
    ("Q23", "--use-mock-keychain dropped", "MB10", "chrome flags", CHROME,
     [('"--use-mock-keychain", "--no-pdf-header-footer",', '"--no-pdf-header-footer",')]),
    ("Q24", "the proven list matches by major version", "MB21", "proven list", ADMIT,
     [("effective.contains { $0.engine == engine && $0.version == version && $0.isolationConfigId == configId }",
       "effective.contains { $0.engine == engine && $0.version.split(separator: \".\").first == version.split(separator: \".\").first && $0.isolationConfigId == configId }")]),
    ("Q25", "the self-test cache ignores the executable path", "MB23", "selftest cache", ADMIT,
     [("(r.version == version && r.executable == executable && r.cdhash == cdhash && r.isolationConfigId == configId)",
       "(r.version == version && r.cdhash == cdhash && r.isolationConfigId == configId)")]),
    ("Q26", "a silent control counts as a pass", "MC12", "chrome selftest", CHROME,
     [("        guard ctl.tcpAccepts > 0, ctl.udpPackets > 0 else {", "        guard ctl.tcpAccepts >= 0 else {")]),
    ("Q27", "a non-zero Chrome exit is a failure even with a valid PDF", "MC3", "chrome render", CHROME,
     [("        case .exited, .signaled:\n            if let pages = validPDF(output) {",
       "        case .exited, .signaled:\n            if r.end == .exited(0), let pages = validPDF(output) {")]),
    ("Q28", "first launches get the normal deadline", "MC6", "chrome deadlines", CHROME,
     [("deadline: first ? deadlines.first : deadlines.normal", "deadline: deadlines.normal")]),
    ("Q29", "only the leader is killed at the deadline", "MC7", "chrome deadlines", GROUP,
     [("        let end = wait(pid, until: t0.addingTimeInterval(deadline))\n        stopGroup(pid)\n",
       "        let end = wait(pid, until: t0.addingTimeInterval(deadline))\n"), ("                killpg(pid, SIGTERM)\n", "                kill(pid, SIGTERM)\n"),
      ("                killpg(pid, SIGKILL)\n                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}\n                return .timedOut",
       "                kill(pid, SIGKILL)\n                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}\n                return .timedOut")]),
    ("Q30", "an existing output is overwritten", "MC2", "chrome render", CHROME,
     [('        guard RuntimeFS.kind(output.path) == .absent else { return .failed("the output already exists") }\n',
       '        unlink(output.path)\n')]),
    ("Q31", "page JavaScript allowed in the WebKit helper", "ME3", "webkit helper", WK,
     [("cfg.defaultWebpagePreferences.allowsContentJavaScript = args.variant == .control", "cfg.defaultWebpagePreferences.allowsContentJavaScript = true")]),
    ("Q32", "the block-all rule list is not installed", "ME5", "webkit helper", WK,
     [("            cfg.userContentController.add(list)\n", "")]),
    ("Q33", "the GUI-session check is skipped", "MD5", "render request", WK,
     [("        guard hasGUISession() else {", "        guard hasGUISession() || true else {")]),
    ("Q34", "the WebKit deadline is ignored", "ME8", "webkit helper", RENDER,
     [("env: env, cwd: run.path, deadline: deadline, outputDir: run)", "env: env, cwd: run.path, deadline: HTMLPDFRender.webkitDeadline, outputDir: run)")]),
    ("Q35", "the injected CSS keeps contextual alternates", "MB13", "chrome flags", WK,
     [('"calt" 0, ', "")]),
    # Round-1 corrections
    ("Q36", "Chrome started without the suspended code check", "MC20", "chrome replaced", GROUP,
     [("        if verify != nil { flags |= Int16(POSIX_SPAWN_START_SUSPENDED) }\n", ""),
      ("        if let verify {\n", "        if let verify, false {\n")]),
    ("Q37", "the running code's cdhash is not compared", "MC20", "chrome replaced", T + "MacCodeCheck.swift",
     [("        guard running == cdhash else {", "        guard running == cdhash || true else {")]),
    ("Q38", "the self-test cache ignores the code (cdhash)", "MB23", "selftest cache", ADMIT,
     [("&& r.cdhash == cdhash && r.isolationConfigId", "&& r.isolationConfigId")]),
    ("Q39", "the helper's own watchdog reported as render_failed", "ME9", "webkit helper", RENDER,
     [('            case "timeout": error = "timeout"            // the helper\'s own watchdog\n', "")]),
    ("Q40", "publication replaces an existing file", "MD7", "render request", RENDER,
     [("renamex_np(tmp.path, destination.path, UInt32(RENAME_EXCL))", "rename(tmp.path, destination.path)")]),
    ("Q41", "a linked destination folder is rejected", "MD6", "render request", RENDER,
     [("guard let folder = MacAppDetector.realPath(output.deletingLastPathComponent().path), isDirectory(folder) else {",
       "guard RuntimeFS.kind(output.deletingLastPathComponent().path) == .directory, let folder = MacAppDetector.realPath(output.deletingLastPathComponent().path) else {")]),
    # Round-2 correction
    ("Q42", "detection takes the version from the separate file read, not the validated code", "MA32", "swap during detection", DET,
     [("guard let cdhash = check.cdhash, check.bundleId == spec.bundleId, check.version == version,",
       "guard let cdhash = check.cdhash, check.bundleId == spec.bundleId,")]),
    # B3: unattended install (§26.3)
    ("Q70", "a declared length outside the range is accepted", "MI21", "install size", DL,
     [("if declaredLength >= 0 && !size.admits(declaredLength) {", "if declaredLength >= 0 && size.isExact && !size.admits(declaredLength) {")]),
    ("Q71", "bytes beyond the range do not abort", "MI22", "install size", DL,
     [("if received > size.upper || (declared >= 0 && received > declared) {", "if size.isExact && received > size.upper {")]),
    ("Q72", "a close-delimited body below the range counts as complete", "MI26", "install size", DL,
     [("received == declared : received >= r.lowerBound", "received == declared : received > 0")]),
    ("Q73", "an existing app at the target is not checked before the download", "MI10", "install conflict", SUP,
     [("        if RuntimeFS.kind(target) != .absent {", "        if false {")]),
    ("Q74", "the commit replaces what is at the target", "MI14", "install conflict", SUPPORT,
     [("guard renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 else {", "guard rename(from, to) == 0 else {")]),
    ("Q75", "the disk image's signature is not checked", "MI30", "install image signature", SUP,
     [("            if check.ok {\n                imageIdentifier = check.identifier", "            if check.ok || true {\n                imageIdentifier = check.identifier")]),
    ("Q76", "a refusal is not recorded", "MI30", "install image signature", SUP,
     [("            if let refusal {", "            if let refusal, false {")]),
    ("Q77", "the strict check does not use the publisher requirement", "MI40", "install verify", SUP,
     [("MacCodeCheck.validate(staged.path, requirement: spec.requirement, depth: .strict)",
       'MacCodeCheck.validate(staged.path, requirement: "always", depth: .strict)')]),
    ("Q78", "notarization is not confirmed", "MI41", "install verify", SUP,
     [("        guard notarized.ok, notarized.cdhash == cdhash else {", "        guard notarized.cdhash != nil || true else {")]),
    ("Q79", "a download below the security floor is installed", "MI42", "install verify", SUP,
     [("if let floor = MacAppFloors.floor(app), MacAppVersion.compare(version, floor) == .orderedAscending {",
       "if let floor = MacAppFloors.floor(app), MacAppVersion.compare(version, floor) == .orderedDescending {")]),
    ("Q80", "a LibreOffice pin below the floor is downloaded", "MI54", "install libreoffice", SUP,
     [("if let pinned = source.version, let floor = MacAppFloors.floor(id), MacAppVersion.compare(pinned, floor) == .orderedAscending {",
       "if let pinned = source.version, let floor = MacAppFloors.floor(id), MacAppVersion.compare(pinned, floor) == .orderedDescending {")]),
    ("Q81", "an older pin's refusal blocks a new pin", "MI53", "install libreoffice", SUP,
     [("        if r.pinDigest != source.digest {", "        if false {")]),
    ("Q82", "recovery leaves the dead attempt's staging folder", "MI60", "install crash", SUP,
     [("        MacAppStaging.sweep(app: id, root: stagingRoot, keep: PackRecovery.parkedListing(ref).keepIds)\n", "")]),
    ("Q83", "the installer does not re-detect under its lock", "MI7", "install chrome", SUP,
     [("        if let sel = MacAppDetector.detect(id).selected {", "        if let sel = MacAppDetector.detect(id).selected, false {")]),
    ("Q84", "concurrent needs in one assistant do not join", "MI71", "install concurrency", INST,
     [("        if let running = inFlight[app] { return await running.value }\n", "")]),
    ("Q85", "a request naming an unknown app starts an install (re-aimed: the request file became the app socket)", "MI81", "install requests", INST,
     [("guard let raw = o[\"app\"] as? String, let app = MacAppID(rawValue: raw) else {",
       "guard let raw = o[\"app\"] as? String, let app = Optional(MacAppID(rawValue: raw) ?? .chrome) else {")]),
    ("Q86", "HTML→PDF without Chrome does not ask for the install", "MI82", "install requests", RENDER,
     [('        if requested { MacAppInstallRequests.post(.chrome, reason: "html-pdf") }\n', "")]),
    ("Q87", "the pinned architecture is ignored", "MI55", "install libreoffice", SUP,
     [("if let archs = source.architectures, !archs.contains(MacAppInstallPaths.architecture) {",
       "if let archs = source.architectures, false, !archs.contains(MacAppInstallPaths.architecture) {")]),
    ("Q88", "the chat line is announced for every ANNOUNCE line", "MI3", "install chrome", INST,
     [("                    if !announced { announced = true; onAnnounce?() }", "                    announced = true; onAnnounce?(); onAnnounce?()")]),
    # B3 round-1 corrections
    ("Q89", "the download starts before the chat line was sent", "MI72", "install round1 announce", SUP,
     [("        while !MacAppSupervisor.announced {\n            try check()\n            usleep(50_000)\n        }\n", "")]),
    ("Q90", "an automatic install does not tell the owner about a refusal", "MI73", "install round1 refusal", INST,
     [("                    if let notice = r.refusalNotice, let announce {", "                    if let notice = r.refusalNotice, let announce, false {")]),
    ("Q91", "Chrome redirects are not limited to Google's host", "MI28", "install round1 hosts", SUP,
     [("                if let hosts = source.hosts.map({ Set($0.map { $0.lowercased() }) }) { d.hostAllowed = { hosts.contains($0) } }\n", "")]),
    ("Q92", "the finished copy is not measured", "MI44", "install round1 size", SUPPORT,
     [("            if size > bound {", "            if size > bound * 1_000_000 {")]),
    ("Q93", "the install volume's free space is not checked", "MI45", "install round1 size", SUP,
     [("free < source.installedBound + PackStore.diskMargin {", "free < 0 {")]),
    ("Q94", "the attempt record ends before its cleanup", "MI64", "install round1 cleanup", SUP,
     [("        PackSeams.crash(\"macapp-after-commit\")\n", "        try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, \"attempt.json\"))\n        PackSeams.crash(\"macapp-after-commit\")\n")]),
    ("Q95", "no commit marker for late cancel requests", "MI65", "install round1 cleanup", SUP,
     [("            do { try PackFS.write(Data(\"{}\".utf8), to: marker) } catch {", "            do { _ = marker } catch {")]),
    # B3 round-2 correction
    ("Q96", "a failed commit marker is ignored and the app moved anyway", "MI66", "install round1 cleanup", SUP,
     [("            do { try PackFS.write(Data(\"{}\".utf8), to: marker) } catch {", "            do { try? PackFS.write(Data(\"{}\".utf8), to: marker) } catch {")]),
    # Toolchain integration (plan §30.9): app socket requests and the /status hook
    ("Q97", "an odd request reason is passed through unchecked", "MI81", "install requests", INST,
     [('            ? given : "request"', "            ? given : given")]),
    ("Q98", "the request is never sent over the app socket", "MI80", "install requests", INST,
     [('        let reply = try? OwnerSocket.request(["type": "macapp_request", "app": app.rawValue, "reason": reason], timeout: 2)',
       '        let reply: [String: Any]? = ["state": "started"]')]),
    ("Q99", "a progress file without a live supervisor is shown as an install", "MI98", "install status", STATUS,
     [("        guard PackCancel.liveAttempt(MacAppInstallRef.ref(app)) != nil else { return nil }",
       "        guard PackCancel.liveAttempt(MacAppInstallRef.ref(app)) != nil || true else { return nil }")]),
    ("Q100", "the last HTML→PDF line drops WebKit's reason", "MI96", "install status", STATUS,
     [('        let why = r.reason.map { " (\\($0))" } ?? ""', '        let why = ""')]),
    ("Q102", "a failed render of a known engine drops the fallback reason (review note)", "MI97", "install status", STATUS,
     [('        if let engine { return "\\(engine) failed: \\(r.error ?? \"render_failed\")" + why }',
       '        if let engine { return "\\(engine) failed: \\(r.error ?? \"render_failed\")" }')]),
    ("Q101", "a second registration adds a duplicate status hook", "MI95", "install status", HOOKS,
     [("        providers.removeAll { $0.id == p.id }\n        providers.append(p)", "        providers.append(p)")]),
    # B2b: the local WebKit matrix (§27.3, §29)
    ("Q50", "a silent control counts as covered", "MF2", "matrix evaluation", MATRIX,
     [('add(id, c.paths.contains(path), c.paths.contains(path) ? "control fired; production silent"',
       'add(id, true, c.paths.contains(path) ? "control fired; production silent"')]),
    ("Q51", "production UDP ignored", "MF3", "matrix evaluation", MATRIX,
     [("let silent = p.paths.isEmpty && p.tcpAccepts == 0 && p.udpPackets == 0 && p.preconnectAccepts == 0",
       "let silent = p.paths.isEmpty && p.tcpAccepts == 0 && p.preconnectAccepts == 0")]),
    ("Q52", "a script mechanism covered although it fires with JavaScript off", "MF4", "matrix evaluation", MATRIX,
     [("let ok = c.paths.contains(path) && !n.paths.contains(path)", "let ok = c.paths.contains(path)")]),
    ("Q53", "a silent prefetch control is admitted (the withdrawn fallback)", "MF12", "matrix prefetch", MATRIX,
     [("let prefetchOK = switchesOn && fired", "let prefetchOK = switchesOn")]),
    ("Q60", "prefetch admitted without the switches read back on", "MF11", "matrix prefetch", MATRIX,
     [("let prefetchOK = switchesOn && fired", "let prefetchOK = fired")]),
    ("Q61", "the image-by-host-name control is not required", "MF13", "matrix prefetch", MATRIX,
     [('let ok = c.paths.contains("/host.png")', "let ok = true")]),
    ("Q62", "the matrix's own commands run without their deadline", "MF9", "matrix evaluation", MATRIX,
     [("                                 deadline: deadline, outputDir: dir, verify: { pid = $0; return nil })",
       "                                 deadline: 3600, outputDir: dir, verify: { pid = $0; return nil })")]),
    ("Q54", "favicon covered without the icon-delegate control", "MF5", "matrix evaluation", MATRIX,
     [('let icon = c.iconDelegate && c.paths.contains("/fav.ico")', 'let icon = c.paths.contains("/fav.ico")')]),
    ("Q55", "any output mentioning 'not in table' counts as no route", "MF8", "matrix evaluation", MATRIX,
     [("return text.trimmingCharacters(in: .whitespacesAndNewlines) != noRouteDiagnostic", 'return !text.contains("not in table")')]),
    ("Q56", "calibration takes any dscacheutil lookup in the window, not the one launched", "MF21", "matrix dns", MDNS,
     [("lines.first { $0.calibrationPid == pid && $0.at >= from && $0.at < to }?.tag",
       "lines.first { $0.fromCalibration && $0.at >= from && $0.at < to }?.tag")]),
    ("Q57", "a record for another network environment is reused", "MF31", "matrix admission", MRUN,
     [("r.isolationConfigId == WebKitIsolation.isolationConfigId, r.network == env.fingerprint {",
       "r.isolationConfigId == WebKitIsolation.isolationConfigId {")]),
    ("Q59", "the production render runs without the rule list (control path used)", "ME5", "webkit helper", WK,
     [("        guard !isControl else { open(); return }", "        guard !isControl, false else { open(); return }")]),
    ("Q58", "an old refusal is reused forever", "MF32", "matrix admission", MRUN,
     [("if Date().timeIntervalSince(r.at) < negativeCacheSeconds {", "if true {")]),
]


def build():
    r = subprocess.run(["swift", "build", "--build-system", "native"], cwd=ROOT, capture_output=True, text=True)
    return r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]


def selftest(group):
    with tempfile.TemporaryDirectory() as tmp:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_"))}
        env.update(HOME=tmp, XDG_CONFIG_HOME=f"{tmp}/c", XDG_DATA_HOME=f"{tmp}/d")
        r = subprocess.run([str(BIN), "__macapps-selftest", "--only", group], capture_output=True, text=True, env=env, timeout=900)
        return r.returncode, r.stdout + r.stderr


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
            print(f"{m[0]:4} {m[2]:5} {m[1]}")
        return 0
    pre = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/MacAppsSelftest*.swift"])
    caught = total = 0
    missed = []
    for mid, label, witness, group, rel, pairs in MUTATIONS:
        if chosen and mid not in chosen:
            continue
        total += 1
        path = ROOT / rel
        original = path.read_text()
        mutated, err = apply(path, pairs)
        if err:
            print(f"✖ {mid} {label}: {err}")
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
        finally:
            path.write_text(original)
    ok, _ = build()
    print(f"\n{caught}/{total} planted bugs caught; restored tree {'builds' if ok else 'DOES NOT BUILD'}"
          + (f"; missed: {','.join(missed)}" if missed else ""))
    return 0 if caught == total and ok else 1


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import test_tool_shims
    sys.exit(test_tool_shims.guarded(main))
