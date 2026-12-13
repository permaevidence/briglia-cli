#!/usr/bin/env python3
"""Planted bugs for the macOS official-app track (toolchain plan v7.4 §26–§28: B1 detection and Browse, B2 HTML→PDF,
B3 unattended install).

Each mutation edits ONE source location, rebuilds incrementally, runs
`briglia __macapps-selftest --only <group>` and requires the witness check to
fail (judged by break_matcher: `✖ <ID> ` must appear; a `✖ SETUP-` line makes
the run inconclusive). The file is restored afterwards, also on error or
Ctrl-C. Local review tool (one debug rebuild per break): run it under
~/Desktop/briglia-app/tools/heavy.sh with a `tc-` label.

M5a (plan v7.8 §31.1 item 3: the official Chrome no longer prints PDFs):
Q20–Q23, Q25–Q30, Q36–Q38, Q40, Q41 and Q86 were removed together with the
Chrome printing code they targeted (ChromeHTMLPDF.swift, the Chrome proven
list and self-test records, the running-code check, the Chrome install
request of __html-pdf). Their successors for the pinned engine are H1–H47 in
scripts/htmlpdf_break_test.py (decision H29–H31, flags H15–H18, process
group H19/H20, self-test H25–H28, publication H33/H34).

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
NODE = "TelegramConcierge/Services/NodeRuntime.swift"
STATUS, HOOKS = T + "MacAppStatus.swift", "TelegramConcierge/Services/ToolPacks/PackStatusText.swift"
HTMLSTATUS = "TelegramConcierge/Services/ToolPacks/HTMLPDF/HTMLPDFStatus.swift"
MATRIX, MDNS, MRUN = T + "WebKitMatrix.swift", T + "WebKitMatrix+DNS.swift", T + "WebKitMatrix+Run.swift"
MATRIXTEST = "TelegramConcierge/CLI/MacAppsSelftest+Matrix.swift"
ADMIT, RENDER, WK, GROUP = (T + "HTMLPDFAdmission.swift", T + "HTMLPDFRender.swift", T + "WebKitPDF.swift", T + "GroupProcess.swift")
# M6c (plan §35): fresh-Mac gate fixes.
OUTCOME, CODECHECK, OFFICE = T + "MacAppOutcome.swift", T + "MacCodeCheck.swift", "TelegramConcierge/Services/ToolPacks/Office/OfficeEngine.swift"
QSRV, QCMD = "TelegramConcierge/CLI/QuickSetup/QuickSetupHTTPServer.swift", "TelegramConcierge/CLI/QuickSetup/QuickSetupCommand.swift"
TCCMD = "TelegramConcierge/CLI/ToolchainCommand.swift"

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
     [("        var env = [executableKey: detection?.selected?.executable ?? notInstalledPath, sandboxKey: \"1\"]",
       "        guard let exe = detection?.selected?.executable else { return [sandboxKey: \"1\"] }\n        var env = [executableKey: exe, sandboxKey: \"1\"]")]),
    ("Q8", "the saved entry's values win over the runtime choice", "MA52", "browse", REG,
     [("        for (k, v) in runtime { env[k] = v }", "        for (k, v) in runtime where env[k] == nil { env[k] = v }")]),
    ("Q9", "an unreadable seam falls back to the real folders", "MA43", "seams", SPEC,
     [("            return MacAppSeamFile(roots: [], launchServices: false, specs: nil, floors: nil, proven: nil)", "            return nil")]),
    # B2: HTML→PDF
    ("Q24", "the proven list matches by major version", "MB21", "webkit admission", ADMIT,
     [("effective.contains { $0.engine == engine && $0.version == version && $0.isolationConfigId == configId }",
       "effective.contains { $0.engine == engine && $0.version.split(separator: \".\").first == version.split(separator: \".\").first && $0.isolationConfigId == configId }")]),
    ("Q31", "page JavaScript allowed in the WebKit helper", "ME3", "webkit helper", WK,
     [("cfg.defaultWebpagePreferences.allowsContentJavaScript = args.variant == .control", "cfg.defaultWebpagePreferences.allowsContentJavaScript = true")]),
    ("Q32", "the block-all rule list is not installed", "ME5", "webkit helper", WK,
     [("            cfg.userContentController.add(list)\n", "")]),
    ("Q33", "the GUI-session check is skipped", "MD5", "render request", WK,
     [("        guard hasGUISession() else {", "        guard hasGUISession() || true else {")]),
    ("Q34", "the WebKit deadline is ignored", "ME8", "webkit helper", RENDER,
     [("env: env, cwd: run.path, deadline: deadline, outputDir: run)", "env: env, cwd: run.path, deadline: 60, outputDir: run)")]),
    ("Q35", "the injected CSS keeps contextual alternates", "MB13", "webkit admission", WK,
     [('"calt" 0, ', "")]),
    # Round-1 corrections
    ("Q39", "the helper's own watchdog reported as render_failed", "ME9", "webkit helper", RENDER,
     [('            case "timeout": error = "timeout"            // the helper\'s own watchdog\n', "")]),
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
    ("Q81", "an older pin's refusal blocks a new pin", "MI53", "install libreoffice", SRC,
     # MI53 changes only the version. Omitting it reuses the old refusal's digest.
     [('minText, maxText, version ?? "-", imageRequirement ?? "-"', 'minText, maxText, "-", imageRequirement ?? "-"')]),
    ("Q82", "recovery leaves the dead attempt's staging folder", "MI60", "install crash", SUP,
     [("        MacAppStaging.sweep(app: id, root: stagingRoot, keep: PackRecovery.parkedListing(ref).keepIds)\n", "")]),
    ("Q83", "the installer does not re-detect under its lock", "MI7", "install chrome", SUP,
     [("        if let sel = MacAppDetector.detect(id).selected {", "        if let sel = MacAppDetector.detect(id).selected, false {")]),
    ("Q84", "concurrent needs in one assistant do not join", "MI71", "install concurrency", INST,
     [("        if let running = inFlight[app] { return await running.value }\n", "")]),
    ("Q85", "a request naming an unknown app starts an install (re-aimed: the request file became the app socket)", "MI81", "install requests", INST,
     [("guard let raw = o[\"app\"] as? String, let app = MacAppID(rawValue: raw) else {",
       "guard let raw = o[\"app\"] as? String, let app = Optional(MacAppID(rawValue: raw) ?? .chrome) else {")]),
    ("Q87", "the pinned architecture is ignored", "MI55", "install libreoffice", SUP,
     [("if let archs = source.architectures, !archs.contains(MacAppInstallPaths.architecture) {",
       "if let archs = source.architectures, false, !archs.contains(MacAppInstallPaths.architecture) {")]),
    ("Q88", "the chat line is announced for every ANNOUNCE line", "MI3", "install chrome", INST,
     [("                    if !announced { announced = true; onAnnounce?() }", "                    announced = true; onAnnounce?(); onAnnounce?()")]),
    # B3 round-1 corrections
    ("Q89", "the download starts before the chat line was sent", "MI72", "install round1 announce", SUP,
     [("        while !MacAppSupervisor.announced {\n            try check()\n            usleep(50_000)\n        }\n", "")]),
    ("Q90", "an automatic install does not tell the owner about a refusal", "MI73", "install round1 refusal", INST,
     [("        if let notice = r.refusalNotice, let announce = announcer {", "        if let notice = r.refusalNotice, let announce = announcer, false {")]),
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
     [('        let reply = try? OwnerSocket.request(["type": "macapp_request", "app": app.rawValue, "reason": reason, "v": 2], timeout: 5)',
       '        let reply: [String: Any]? = ["state": "started"]')]),
    ("Q99", "a progress file without a live supervisor is shown as an install", "MI98", "install status", STATUS,
     [("        guard PackCancel.liveAttempt(MacAppInstallRef.ref(app)) != nil else { return nil }",
       "        guard PackCancel.liveAttempt(MacAppInstallRef.ref(app)) != nil || true else { return nil }")]),
    ("Q100", "the last HTML→PDF line drops WebKit's reason (re-aimed: the line moved to HTMLPDFStatus)", "MI96", "install status", HTMLSTATUS,
     [('        let why = r.reason.map { " (\\($0))" } ?? ""', '        let why = ""')]),
    ("Q102", "a failed render of a known engine drops the fallback reason (review note; re-aimed: HTMLPDFStatus)", "MI97", "install status", HTMLSTATUS,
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
    # M6c (plan §35.1–§35.9; P700+)
    ("P700", "F1: no Gatekeeper assessment when the requirement fails", "MO21", "install outcome notarization", SUP,
     [("        if !(notarized.ok && notarized.cdhash == cdhash) {\n            progress(\"notarization\", 0, 0)",
       "        if false {\n            progress(\"notarization\", 0, 0)")]),
    ("P701", "F1: an assessment label 'Notarized' admits the app without the requirement", "MO22", "install outcome notarization", SUP,
     [("            assessment = a\n            notarized = notarizationCheck()",
       "            assessment = a\n            notarized = notarizationCheck()\n            if a.notarizedSource { notarized.ok = true; notarized.cdhash = cdhash }")]),
    ("P702", "F1: the assessment wait ignores its deadline", "MO32", "install outcome assessment wait", CODECHECK,
     [("            if Date().timeIntervalSince(started) >= timeout { return Assessment(end: .timedOut, seconds: Date().timeIntervalSince(started)) }",
       "            _ = timeout")]),
    ("P734", "F1: a cancellation during the assessment wait is ignored", "MO33", "install outcome assessment wait", CODECHECK,
     [("            if cancelled() { return Assessment(end: .cancelled, seconds: Date().timeIntervalSince(started)) }\n            _ = timeout" if False else
       "            if cancelled() { return Assessment(end: .cancelled, seconds: Date().timeIntervalSince(started)) }\n            if Date().timeIntervalSince(started) >= timeout",
       "            if false { return Assessment(end: .cancelled, seconds: Date().timeIntervalSince(started)) }\n            if Date().timeIntervalSince(started) >= timeout")]),
    ("P703", "F2: a notarization failure becomes a permanent refusal", "MO1", "install outcome cooldown", OUTCOME,
     [("        default:\n            return Class(kind: .cooldown, dropKept: false)\n        }",
       "        default:\n            return Class(kind: r.cause == .notarization_unconfirmed ? .refused : .cooldown, dropKept: false)\n        }")]),
    ("P704", "F2: the verified download is not kept", "MO2", "install outcome cooldown", SUP,
     [("                MacAppOutcome.keep(app, source: source, file: dmg, sha256: sha.lowercased(), imageIdentifier: nil)", "                _ = sha")]),
    ("P705", "F2: a cool-down does not block the next request", "MO3", "install outcome cooldown", OUTCOME,
     [("            guard let until = rec.retryAfter, until > now else { return nil }", "            guard let until = rec.retryAfter, until > now, false else { return nil }")]),
    ("P706", "F2: a kept image is reused without re-verification", "MO7", "install outcome kept image", SUP,
     [("            guard RuntimeFS.sha256(file: k.url) == sha.lowercased(), source.size == nil || source.size == k.record.size else {",
       "            guard source.size == nil || source.size == k.record.size else {")]),
    ("P707", "F2: a refusal is retried automatically", "MO9", "install outcome refusal", OUTCOME,
     [("        case .refused: return Blocking(report: rec.report, kind: .refused, retryAfter: nil)", "        case .refused: return nil")]),
    ("P708", "F2: an established image property is only a cool-down", "MO8", "install outcome refusal", OUTCOME,
     [('            if let p = r.details["image_property"], p == "no_bundle" || p == "oversize" { return Class(kind: .refused, dropKept: true) }', "")]),
    ("P709", "F2: records are shared across pins (digest ignored)", "MO11", "install outcome per digest", OUTCOME,
     [('        PackStorePaths.pinFile(MacAppInstallRef.ref(app), "last-\\(digest16(digest)).json")', '        PackStorePaths.pinFile(MacAppInstallRef.ref(app), "last-shared.json")'),
      ("guard let rec = (try? PackFS.readJSON(MacAppOutcomeRecord.self, url)) ?? nil, rec.sourceDigest == source.digest else {",
       "guard let rec = (try? PackFS.readJSON(MacAppOutcomeRecord.self, url)) ?? nil else {")]),
    ("P710", "F2: a legacy refusal of another pin is deleted instead of converted", "MO12", "install outcome per digest", OUTCOME,
     [("        if !(existing?.kind == .refused && existing?.report.cause == .hash_mismatch_repeated) {", "        if false {")]),
    ("P711", "F2: an unreadable record lets a new attempt through", "MO13", "install outcome unreadable", OUTCOME,
     [("        guard until > now else { return nil }\n        return Blocking(report: .make(app.rawValue, ref: MacAppInstallRef.ref(app), step: .install, cause: .store_error,",
       "        guard until > now, false else { return nil }\n        return Blocking(report: .make(app.rawValue, ref: MacAppInstallRef.ref(app), step: .install, cause: .store_error,")]),
    ("P712", "F3: a stored failure in the owner's answer is read as installing", "MO17", "install outcome answers", OFFICE,
     [("        default:\n            var rep: PackFailureReport?", "        default:\n            if true { return .installing }\n            var rep: PackFailureReport?")]),
    ("P713", "F3: a pre-§35 owner's bare `started` is taken as installing", "MO15", "install outcome answers", OFFICE,
     [("            return state == \"started\" ? .legacyStarted : .failed(", "            return state == \"started\" ? .started : .failed(")]),
    ("P714", "F3: the owner's socket answer is not versioned", "MO18", "install outcome answers", INST,
     [('        var out: [String: Any] = ["v": 2, "app": app.rawValue]', '        var out: [String: Any] = ["app": app.rawValue]')]),
    ("P715", "F5: an empty error response stays untyped", "MO19", "menu responses", QSRV,
     [("        if response.status >= 400, response.body.isEmpty,", "        if response.status >= 400, response.body.isEmpty, false,")]),
    ("P716", "F5: a used menu link answers an empty 404", "MO20", "menu responses", QCMD,
     [("let cookie = await workflow.exchange(token: token) else { return Self.usedLinkPage }", "let cookie = await workflow.exchange(token: token) else { return .status(404) }")]),
    ("P717", "F9: Browse without a GUI session is forwarded", "MO25", "browse no gui", REG,
     [("        if isManagedBrowse(config), !WebKitPDFHelper.hasGUISession() { return noGUIRefusal }", "        _ = config")]),
    ("P718", "F11: Node's compile cache stays on (npm writes it to the shared temp folder)", "MO26", "browse environment", NODE,
     [('        env[disableKey] = "1"                       // wins over module.enableCompileCache() (npm)\n', '')]),
    ("P719", "F6: the default assistant keeps Playwright's shared profile", "MO26", "browse environment", REG,
     [('            env["PLAYWRIGHT_MCP_USER_DATA_DIR"] = profile.path', '            _ = profile')]),
    ("P720", "F10: the macOS status shows the legacy poppler toolchain", "MO28", "toolchain status mac", TCCMD,
     [("                if pack == nil {\n                    try ToolchainCommand.runPacks([\"status\"])", "                if pack == nil, false {\n                    try ToolchainCommand.runPacks([\"status\"])")]),
    ("P721", "F10: user-facing lines keep the agent's `briglia-toolchain`", "MO27", "toolchain status mac", TCCMD,
     [('        line.replacingOccurrences(of: "briglia-toolchain ", with: "briglia toolchain ")', '        line')]),

    ("P722", "F6: --test-type passed for every Chrome major", "MO30", "browse quiet launch", BROWSE,
     [("    static func policy(major: Int?) -> LaunchPolicy { major.map { testTypeReviewedMajors.contains($0) } == true ? .reviewed : .fallback }",
       "    static func policy(major: Int?) -> LaunchPolicy { .reviewed }")]),
    ("P723", "F6: Playwright's own disabled features dropped from Briglia's list", "MO29", "browse quiet launch", BROWSE,
     [('let features = "--disable-features=" + (playwrightDisabledFeatures + quietFeatures).joined(separator: ",")',
       'let features = "--disable-features=" + quietFeatures.joined(separator: ",")')]),
    ("P724", "F6: Chrome's crash database left in the default Chrome folder", "MO31", "browse quiet launch", BROWSE,
     [('var env: [String: String] = ["BREAKPAD_DUMP_LOCATION": crash.path, policyKey: p.rawValue]', 'var env: [String: String] = [policyKey: p.rawValue]')]),
    ("P725", "F6: the quiet features are not disabled", "MO29", "browse quiet launch", BROWSE,
     [('    static let quietFeatures = ["MacAppCodeSignClone", "NativeNotifications", "SystemNotifications"]', '    static let quietFeatures: [String] = []')]),
    ("P726", "F3: `ready` without a usable app is answered as installing", "MO16", "install outcome answers", OFFICE,
     [("            // The assistant reports a verified app this process cannot use.\n            return OfficeFailure(error: \"engine_unavailable\", cause: \"not_ready_after_ready\",",
       "            // The assistant reports a verified app this process cannot use.\n            return OfficeFailure(error: \"engine_installing\", cause: \"not_ready_after_ready\",")]),
    ("P727", "F2: a legacy refusal is dropped when its pin has another record", "MO34", "install outcome migration", OUTCOME,
     [("        if !(existing?.kind == .refused && existing?.report.cause == .hash_mismatch_repeated) {",
       "        if existing == nil {")]),
    ("P728", "F2: an unsupported Mac's refusal is not recorded", "MO36", "install outcome unsupported", OUTCOME,
     [("        case .store_error where r.details[\"unsupported\"] == \"1\":\n            return Class(kind: .refused, dropKept: true)",
       "        case .store_error where r.details[\"unsupported\"] == \"1\":\n            return Class(kind: .cooldown, dropKept: true)")]),
    ("P729", "F2: `toolchain remove` leaves kept downloads", "MO35", "install outcome kept remove", TCCMD,
     [("                let (freed, failures) = MacAppOutcome.removeAllKept(app)", "                let (freed, failures): (Int64, [String]) = (MacAppOutcome.keptBytes(app), [])")]),
    ("P730", "F3: an owner-only failure is missing from /status", "MO37", "install outcome memory", STATUS,
     [("            else if let m = MacAppInstallOwner.memoryFailure(app) {", "            else if let m = MacAppInstallOwner.memoryFailure(app), false {")]),
    ("P731", "F6: Chrome replaced in place keeps the old launch policy", "MO38", "browse freshness", BROWSE,
     [('        return "\\(st.st_ino)-\\(st.st_size)-\\(st.st_mtimespec.tv_sec).\\(st.st_mtimespec.tv_nsec)-\\(st.st_ctimespec.tv_sec).\\(st.st_ctimespec.tv_nsec)"',
       '        return "\\(st.st_size)"')]),
    ("P732", "F6: a launch config that cannot be written is silent", "MO38", "browse freshness", BROWSE,
     [("            env[policyKey] = failedPolicy", "            _ = failedPolicy")]),
    ("P733", "F2: a refusal keeps a diagnostic as its next step", "MO8", "install outcome refusal", OUTCOME,
     [('            report.nextActions = report.cause == .briglia_update_required ? ["/upgrade"] : ["briglia toolchain retry \\(app.rawValue)"]', "            _ = 0")]),
    ("P735", "F6: a respawned server without launch settings still gets the call", "MO43", "browse config refusal", REG,
     [("        if isManagedBrowse(config), policy == ManagedBrowseRuntime.failedPolicy {", "        if isManagedBrowse(config), policy == ManagedBrowseRuntime.failedPolicy, false {")]),
    ("P736", "F2: a failed kept-image removal is reported as success", "MO41", "install outcome kept remove", TCCMD,
     [("                if !failures.isEmpty {", "                if !failures.isEmpty, false {")]),
    ("P737", "F3: owner-only failures are missing from doctor", "MO42", "install outcome memory", STATUS,
     [("        var out: [String] = memory", "        var out: [String] = []")]),
    ("P738", "F2: a user's own install leaves the old refusal", "MO39", "install outcome manual", TCCMD,
     [("            if MacAppOutcome.hasRecord(app, source: MacAppSource.compiled(app)) { left = MacAppOutcome.clearIfFree(app) }", "            _ = left")]),
    ("P739", "F2: an unsupported Mac is refused although a verified app is present", "MO40", "install outcome manual", SUP,
     [("        if let sel = MacAppDetector.detect(id).selected {\n            return MacAppInstallResult(outcome: .alreadyPresent, app: id.rawValue, path: sel.bundle, version: sel.version)\n        }\n        // A verified app wins",
       "        if let archs = source.architectures, !archs.contains(MacAppInstallPaths.architecture) { return fail(.download, .store_error, [\"unsupported\": \"1\"]) }\n        if let sel = MacAppDetector.detect(id).selected {\n            return MacAppInstallResult(outcome: .alreadyPresent, app: id.rawValue, path: sel.bundle, version: sel.version)\n        }\n        // A verified app wins")]),
    ("P760", "F2: a verified app leaves a legacy refusal of its digest", "MO44", "install outcome manual", OUTCOME,
     [("           let r = (try? PackFS.readJSON(PackRefusal.self, legacy)) ?? nil, r.pinDigest == source.digest {\n            do { try PackFS.unlinkFile(legacy) }",
       "           let r = (try? PackFS.readJSON(PackRefusal.self, legacy)) ?? nil, r.pinDigest == source.digest, false {\n            do { try PackFS.unlinkFile(legacy) }")]),
    ("P761", "F2: an expired cooldown survives a verified app", "MO45", "install outcome manual", OUTCOME,
     [("        if RuntimeFS.kind(recordURL(app, digest: source.digest).path) != .absent { return true }", "        if false { return true }")]),
    ("P762", "F3: a gone owner's cooldown is still reported", "MO46", "install outcome memory", INST,
     [("              !RuntimeProcessIdentity.gone(pid: pid, start: e.ownerStart, boot: e.bootId) else { return nil }", "              true else { return nil }")]),
    ("P763", "F6: a Chrome replaced during server start still gets the call", "MO47", "browse config refusal", REG,
     [("        (nowStamp ?? \"-\") == (spawnedStamp ?? \"-\") ? nil", "        true ? nil")]),
    ("P764", "F3: after /restart the old owner's cooldowns are still reported", "MO48", "install outcome memory", INST,
     [("        if a != nil { Self.takeOwnership() }", "        if a != nil { }")]),
    ("P765", "F2: a cleanup failure on a verified app is silent", "MO49", "install outcome manual", OUTCOME,
     [("            do { try PackFS.unlinkFile(legacy) } catch { failures.append(\"refused: \\(error)\") }", "            try? PackFS.unlinkFile(legacy)")]),
    ("P649", "doctor names an installed LibreOffice twice (receipt line kept beside Office conversion)", "MO51", "install outcome memory", STATUS,
     [("            if app == .libreoffice && officeHook { continue }\n", "")]),
    ("P766", "F2: a stale refusal is reported although a verified app is present", "MO49", "install outcome manual", STATUS,
     [("    static func verifiedPresent(_ app: MacAppID) -> Bool { MacAppDetector.cached(app).selected != nil }",
       "    static func verifiedPresent(_ app: MacAppID) -> Bool { false }")]),
    ("P767", "F6: the spawn takes the replacement's stamp instead of the verified one", "MO50", "browse config refusal", BROWSE,
     [("env[stampKey] = verifiedStamp ?? stamp(b) ?? \"-\" }", "env[stampKey] = stamp(b) ?? \"-\" }")]),
    # Fresh-Mac gate F1: planted bugs P916-P918.
    # P916 (only Chrome's abandon rule removed) is RETIRED, masked by design: the post-backoff budget check
    # still stops the retry. P920 (outer safeguard only) and P916b (both removed) must be caught instead.
    ("P916b", "F1: Chrome retries a silent address three times (abandon rule and post-backoff budget check both removed)", "MO55", "install stall", SUP,
     [("                    guard f.transient, attempt < 3, !watch.abandons(f) else { break }",
       "                    guard f.transient, attempt < 3 else { break }"),
      ("                    if watch.expired { break }   // F1: no new request once this address's no-data budget is spent\n", "")]),
    ("P917", "F1: the Mac app report keeps the bare cause (no reason, no action)", "MO52", "install stall", SUP,
     [("cause: f.cause, details: f.reportDetails,\n                          userAction: f.userAction)",
       "cause: f.cause, details: f.details,\n                          userAction: nil)")]),
    ("P918", "F1: the install line prints the raw cause", "MO54", "install stall", INST,
     [('            let cause = r.report.map { $0.details["reason"] ?? $0.cause.rawValue } ?? "failed"',
       '            let cause = r.report?.cause.rawValue ?? "failed"')]),
    ("P920", "F1: Chrome retries after the address's no-data budget ran out in the backoff", "MO57", "install stall", SUP,
     [("                    if watch.expired { break }   // F1: no new request once this address's no-data budget is spent\n", "")]),
    ("P921", "F11: the legacy auto-added Playwright entry keeps the shared /tmp compile cache", "MO56", "browse environment", REG,
     [("        return NodeEnvironment.privatized(base)\n    }", "        return base\n    }")]),
    ("P923", "F1: a cancel during Chrome's backoff ends as the saved 503 (cool-down)", "MO59", "install stall", SUP,
     [("                    try check()   // a cancel during the backoff stays a cancel, whatever the budget\n", "")]),
    ("P924", "F11: a user's npx Playwright server under another name loses its cache setting", "MO58", "browse environment", REG,
     [("        guard config.name == ManagedPlaywright.serverName,\n              case .legacyAuto", "        guard case .legacyAuto")]),
    # v0.2.75 public CI: MF41's CI mode (GitHub runner, smoke seam) relaxes admission only, never a leak.
    ("P929", "the CI verdict tolerates every uncovered case, production included", "MF43", "matrix verdict", MATRIXTEST,
     [("        if c.id == \"prefetch\" {", "        if true { return true }\n        if c.id == \"prefetch\" {"),
      ("        for d in dests.sorted() where !r.cases.contains(where: { $0.id == \"production\" && $0.destination == d && $0.covered }) {",
       "        for d in dests.sorted() where false && !r.cases.contains(where: { $0.id == \"production\" && $0.destination == d && $0.covered }) {")]),
    ("P931", "the CI verdict takes any 'inconclusive' reason as a runner gap", "MF44", "matrix verdict", MATRIXTEST,
     [("        if c.id == \"prefetch\" {", "        if c.reason.contains(\"(inconclusive)\") { return true }\n        if c.id == \"prefetch\" {")]),
    ("P932", "the CI verdict checks only destinations that appear in the record", "MF44", "matrix verdict", MATRIXTEST,
     [(".subtracting([\"dns\", \"proxy\"]).union(expected)", ".subtracting([\"dns\", \"proxy\"])")]),
    # End to end in CI mode: the production render without the rule list reaches the canaries
    # at every destination; MF41 must still fail on the real matrix (needs a GUI session).
    ("P930", "CI mode: a real production leak (rule list off) passes MF41c", "MF41c", "matrix real", WK,
     [("        guard !isControl else { open(); return }", "        guard !isControl, false else { open(); return }")],
     {"BRIGLIA_PACK_TEST_CI_RUNNER": "1", "GITHUB_ACTIONS": "true"}),
]


def build():
    # the workflow build (ci.yml): default build system, never --build-system native
    r = subprocess.run(["swift", "build", "-j", "2"], cwd=ROOT, capture_output=True, text=True)
    return r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]


def selftest(group, extra_env=None):
    with tempfile.TemporaryDirectory() as tmp:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_", "GITHUB_ACTIONS"))}
        env.update(HOME=tmp, XDG_CONFIG_HOME=f"{tmp}/c", XDG_DATA_HOME=f"{tmp}/d", **(extra_env or {}))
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
    try:
        for m in MUTATIONS:
            mid, label, witness, group, rel, pairs = m[:6]
            extra = m[6] if len(m) > 6 else None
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
                    rc, out = selftest(group, extra)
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
    finally:
        # Also after an interruption or an error: the restored tree's build replaces a planted one.
        ok, _ = build()
    print(f"\n{caught}/{total} planted bugs caught; restored tree {'builds' if ok else 'DOES NOT BUILD'}"
          + (f"; missed: {','.join(missed)}" if missed else ""))
    return 0 if caught == total and ok else 1


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import test_tool_shims
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(test_tool_shims.guarded(main))
