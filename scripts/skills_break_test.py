#!/usr/bin/env python3
"""Planted bugs for the skills on Briglia's toolchain (plan §33.10, M4; P500+).

Two kinds:
- script bugs (skill scripts, scanner inputs): edit one file, run the Python
  witness suite (skills_scripts_test.py, skills_known_truth.py --groups pdf,
  or skills_toolchain_scan.py) with the python pack; no rebuild;
- Swift bugs: edit one source location, rebuild incrementally, run
  `briglia __skills-requires-selftest --only <group>`.
A bug is caught when a `✖ <witness>` line appears (a `✖ SETUP-` line makes
the run inconclusive). Every file is restored afterwards, also on error or
Ctrl-C, and the tree is rebuilt at the end when a Swift bug ran. Run Swift
bugs under ~/Desktop/briglia-app/tools/heavy.sh with a `tc-m4-` label (Mac).

Usage: skills_break_test.py --python PY [--only P500,P530] [--list]
"""
import argparse
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / ".build" / "debug" / "briglia"
SK = "TelegramConcierge/Resources/BundledSkills/"
REND, DOCX, PPTX = SK + "pdf/render_pdf_pages.py", SK + "docx/render_doc_pages.py", SK + "pptx/render_doc_pages.py"
AUDIT, RPDF, VIDEO = SK + "pdf/audit_pdf.py", SK + "pdf/render_pdf.py", SK + "video-edit/SKILL.md"
XLSXC = SK + "xlsx/office_convert.py"
REQ = "TelegramConcierge/Services/Skills/SkillRequirements.swift"
PRE = "TelegramConcierge/Services/Skills/MacAppPrefetch.swift"
BTT = "TelegramConcierge/Services/Skills/BashTools+Toolchain.swift"
TCS = "TelegramConcierge/Services/ToolchainService.swift"
QSE = "TelegramConcierge/CLI/QuickSetup/QuickSetupEnvironment.swift"
BASH = "TelegramConcierge/Services/BashTools.swift"
LEGACY_IN = "TelegramConcierge/Resources/PythonEnv/requirements.in"

# kind: "scripts" (skills_scripts_test), "truth" (known-truth pdf), "scan" (scanner), "swift:<group>"
# (id, label, witness, kind, file, [(old, new)])
MUTATIONS = [
    # The renderer block (pdf/render_pdf_pages.py; the docx/pptx copies are the scanner's).
    ("P500", "the MediaBox is not taken (CropBox not widened)", "[pdf] k02_cropbox.pdf: box", "truth", REND,
     [("        raw.FPDFPage_SetCropBox(page.raw, -1e7, -1e7, 1e7, 1e7)\n", "        pass\n")]),
    ("P500b", "the MediaBox read without page-tree inheritance", "[pdf] k25_inherited_mediabox.pdf: exact pixel size", "truth", REND,
     [("        box = page.get_bbox()\n        rotation = page.get_rotation()", "        box = page.get_mediabox()\n        rotation = page.get_rotation()")]),
    ("P501", "float pixel size (pypdfium2-style overshoot)", "[pdf] k01_plain.pdf: exact pixel size", "truth", REND,
     [("    value = Fraction(str(round(float(points), 4))) * dpi / 72", "    value = float(points) * dpi / 72 + 0.0001")]),
    ("P502", "the box value turned into a Fraction without rounding", "[pdf] k07_width_300_48.pdf: exact pixel size", "truth", REND,
     [("    value = Fraction(str(round(float(points), 4))) * dpi / 72", "    value = Fraction(float(points)) * dpi / 72")]),
    ("P503", "forms not initialised", "[pdf] k09_form_noap.pdf: the form value is drawn", "truth", REND,
     [("        doc.init_forms()\n", "        pass\n")]),
    ("P504", "/Rotate does not swap width and height", "[pdf] k05_rotate90.pdf: exact pixel size", "truth", REND,
     [("        if rotation in (90, 270):\n            width_pt, height_pt = height_pt, width_pt\n", "")]),
    ("P505", "file-name padding from the rendered subset", "[pdf] subset 3–4 of 12", "truth", REND,
     [("            output = out_dir / page_file_name(number, count)", "            output = out_dir / page_file_name(number, stop)")]),
    ("P506", "audit's normalize changed (case kept)", "RR3", "scripts", AUDIT,
     [('    text = re.sub(r"[^a-z0-9]+", " ", text.lower())', '    text = re.sub(r"[^a-zA-Z0-9]+", " ", text)')]),
    ("P507", "audit page size without page-tree inheritance", "[pdf] k26_inherited_cropbox.pdf: audit page size", "truth", AUDIT,
     [("        box = page.get_bbox()\n    finally:", "        box = page.get_cropbox()\n    finally:")]),
    ("P508", "the catalog /Version is ignored", "[pdf] k10_catalog_version.pdf: audit pdf_version", "truth", AUDIT,
     [("        found = _catalog_version(root) if root else None\n", "        found = None\n")]),
    ("P508b", "/Version read from the last catalog-looking object (not the active root)", "[pdf] k24_unused_catalog.pdf: audit pdf_version", "truth", AUDIT,
     [("        root = _active_root(data)\n", "        root = ([m.group(0) for m in re.finditer(rb\"<<\\s*/Type\\s*/Catalog.*?>>\", data, re.S)] or [None])[-1]\n")]),
    ("P508c", "a root inside an object stream is not followed", "[pdf] k23_compressed_root.pdf: audit pdf_version", "truth", AUDIT,
     [("                    if f[0] in (1, 2) and nums[j] + k not in entries:", "                    if f[0] == 1 and nums[j] + k not in entries:")]),
    ("P509", "a damaged file gives a traceback, not one error line", "[pdf] k20_truncated.pdf: refused", "truth", REND,
     [("    except PageRenderError:\n        raise\n    except Exception as error:  # pypdfium2.PdfiumError and OS errors\n        raise PageRenderError(f\"cannot open {path}: {error}\") from error\n",
       "    except PageRenderError:\n        raise\n")]),
    ("P523", "form field values left out of the audit text", "[pdf] k09_form_noap.pdf: sentinel 'FORMVALUE 42'", "truth", AUDIT,
     [('        return text + ("\\n" + fields if fields else "")', "        return text")]),
    ("P518", "the bridge-interval message is lost", "RR1", "scripts", REND,
     [("            \"Briglia's Python is still being set up: run `briglia-toolchain wait python`, then run this again.\"\n", "            \"\"\n")]),
    # render_pdf.py
    ("P510", "the engine is handed the output path itself", "RP3", "scripts", RPDF,
     [('    temporary = pdf.parent / f".briglia-render-{os.getpid()}-{uuid.uuid4().hex[:12]}.pdf"', "    temporary = pdf")]),
    ("P511", "success reports the temporary path", "RP2", "scripts", RPDF,
     [('                os.replace(temporary, pdf)\n                answer["pdf"] = str(pdf)\n', '                os.replace(temporary, pdf)\n')]),
    ("P512", "the temporary PDF is left after a failed replacement", "RP8", "scripts", RPDF,
     [("        try:\n            temporary.unlink()\n        except FileNotFoundError:\n            pass\n", "        pass\n")]),
    ("P513", "the previous PDF is deleted before rendering", "RP7", "scripts", RPDF,
     [("    deadline = time.monotonic() + INSTALL_WAIT_SECONDS\n    try:\n", "    deadline = time.monotonic() + INSTALL_WAIT_SECONDS\n    if pdf.is_file():\n        pdf.unlink()\n    try:\n")]),
    ("P514", "a retry starts although the deadline passed during the pause", "RP20", "scripts", RPDF,
     [("            if time.monotonic() >= deadline:  # checked right before another attempt; the last answer stands\n                break\n", "")]),
    # P514b (the loop's cancellation guards removed) is retired as masked by design: the
    # start-window check stops the extra attempt's engine at once, so its answer ends the
    # loop. P514d removes that check alone, P514e removes both.
    ("P514d", "a signal while the engine is being started is not passed on", "RP21", "scripts", RPDF,
     [("    if _stopped:                      # a signal while the child was being started\n        _running.send_signal(_stopped)\n", "")]),
    ("P514e", "another attempt after a cancellation (loop guards and start-window check removed)", "RP18", "scripts", RPDF,
     [("        while not _stopped:\n            answer = html_pdf", "        while True:\n            answer = html_pdf"),
      ('engine_installing" or _stopped:\n                break', 'engine_installing":\n                break'),
      ("    if _stopped:                      # a signal while the child was being started\n        _running.send_signal(_stopped)\n", "")]),
    ("P514c", "the conversion block retries although the deadline passed during the pause", "OC8", "scripts", XLSXC,
     [("            if time.monotonic() >= deadline:  # checked right before another attempt\n                break\n", "")]),
    ("P515", "signals are not forwarded to the engine", "RP15", "scripts", RPDF,
     [("    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):\n        signal.signal(sig, _forward)\n", "")]),
    ("P516", "the remote-resource pre-scan is dropped", "RP4", "scripts", RPDF,
     [("    remote = remote_references(html)\n", "    remote = []\n")]),
    # The conversion block (docx copy) and the scanner's own checks.
    ("P517", "a script starts LibreOffice itself", "RD4-docx", "scripts", DOCX,
     [('            proc = subprocess.Popen([binary, "__office-convert",', '            import shutil as _s\n            proc = subprocess.Popen([_s.which("soffice") or binary, "__office-convert",')]),
    ("P517b", "the conversion block installs no signal handlers", "RD9", "scripts", DOCX,
     [("    previous = {sig: signal.signal(sig, _office_signal) for sig in signals}\n", "    previous = {}\n")]),
    ("P517h", "a signal while __office-convert is being started is not passed on", "OC9", "scripts", XLSXC,
     [('            if _office_state["stopped"]:          # a signal while the child was being started\n                proc.send_signal(_office_state["stopped"])\n', "")]),
    ("P517c", "a signal is recorded but not passed to the running __office-convert", "OC7", "scripts", XLSXC,
     [("    if proc is not None and proc.poll() is None:\n        proc.send_signal(signum)\n", "    pass\n")]),
    ("P517d", "page rendering after the conversion ignores signals", "RD8", "scripts", DOCX,
     [("        with stop_on_signal():\n", "        if True:\n")]),
    ("P517e", "the conversion's handlers are not restored afterwards", "RD8", "scripts", DOCX,
     [("    finally:\n        for sig, handler in previous.items():\n            signal.signal(sig, handler)\n", "    finally:\n        pass\n")]),
    ("P517f", "hidden form fields count as page text", "[pdf] k28_hidden_field.pdf: audit text characters 0", "truth", AUDIT,
     [("            if raw.FPDFAnnot_GetFlags(annot) & (raw.FPDF_ANNOT_FLAG_HIDDEN", "            if False and raw.FPDFAnnot_GetFlags(annot) & (raw.FPDF_ANNOT_FLAG_HIDDEN")]),
    ("P517g", "/Version found anywhere in the catalog text (strings, nested dictionaries)", "[pdf] k27_nested_version_text.pdf: audit pdf_version", "truth", AUDIT,
     [("        found = _catalog_version(root) if root else None\n", "        m = re.search(rb\"/Version\\s*/(\\d+)\\.(\\d+)\", root or b\"\")\n        found = (int(m.group(1)), int(m.group(2))) if m else None\n")]),
    ("P519", "PyMuPDF reintroduced in the legacy requirements", "S1", "scan", LEGACY_IN,
     [("pypdfium2\n", "pypdfium2\npymupdf<2\n")]),
    ("P520", "the render_doc_pages.py copies diverge", "S3", "scan", PPTX,
     [("INSTALL_POLL_SECONDS = 5\n", "INSTALL_POLL_SECONDS = 6\n")]),
    ("P521", "video-edit uses the fonts without declaring them", "S4", "scan", VIDEO,
     [("requires: [ffmpeg, fonts, python]", "requires: [ffmpeg, python]")]),
    ("P522", "the shell builder does not apply the toolchain variables", "S5", "scan", BASH,
     [("        BashTools.applyToolchainEnv(&env)\n", "")]),
    # The requirement layer (Swift).
    ("P530", "the load requests a usable requirement", "SR30", "swift:load", REQ,
     [("                if r.item.scope == .onuse || env.usable(p) { continue }", "                if r.item.scope == .onuse { continue }")]),
    ("P531", "one deadline per requirement", "SR34", "swift:load", REQ,
     [("env.now().timeIntervalSince(start) < env.deadline, !Task.isCancelled {",
       "env.now().timeIntervalSince(start) < env.deadline * Double(max(1, waiting.count)), !Task.isCancelled {")]),
    ("P532", "the load wait is not cancellable", "SR36", "swift:load", REQ,
     [(", env.now().timeIntervalSince(start) < env.deadline, !Task.isCancelled {", ", env.now().timeIntervalSince(start) < env.deadline {"),
      ("            await env.sleep(env.poll)\n            if Task.isCancelled { break }\n", "            await env.sleep(env.poll)\n")]),
    ("P533", "the render scope is waited for", "SR50", "swift:render", REQ,
     [('                        clauses.append("getting \\(name(p, t)) ready in the background\\(size)")\n                    }\n                    continue',
       '                        clauses.append("getting \\(name(p, t)) ready in the background\\(size)")\n                    }\n                    waiting.append((order, p))\n                    continue')]),
    ("P534", "a render clause for a joined job", "SR52", "swift:render", REQ,
     [("                    if a.startedNow, a.state == .installing {", "                    if a.state == .installing {")]),
    ("P535", "a ready skill's output changes", "SR30", "swift:load", REQ,
     [('        guard !clauses.isEmpty else { return nil }', '        guard !clauses.isEmpty else { return "" }')]),
    ("P536", "two lines instead of one", "SR35", "swift:load", REQ,
     [('        return "Briglia: " + clauses.joined(separator: "; ")', '        return "Briglia: " + clauses.joined(separator: "\\n")')]),
    ("P552", "a blank line between the requirement line and the skill", "SR111", "swift:entry", REQ,
     [('        return line + "\\n" + result', '        return line + "\\n\\n" + result')]),
    ("P553", "the clause names the declared pack, not what was installed", "SR112", "swift:entry", REQ,
     [('                    let installed = (components[w.pack] ?? []).isEmpty ? [w.pack] : components[w.pack]!', '                    let installed = [w.pack]')]),
    ("P555", "the real shell builder skips the toolchain variables", "SR113", "swift:entry", BASH,
     [("        BashTools.applyToolchainEnv(&env)\n", "")]),
    ("P537", "a render failure reported at load", "SR53", "swift:render", REQ,
     [("                    let a = env.request(p, .background)\n", "                    let a = env.request(p, .background)\n                    if a.state == .failed { failures.append((order, failureJSON(p, a))) }\n")]),
    ("P538", "the last failure wins instead of the first declared", "SR38", "swift:load", REQ,
     [("failures.min(by: { $0.order < $1.order })", "failures.max(by: { $0.order < $1.order })")]),
    ("P539", "@onuse requested at load", "SR40", "swift:load", REQ,
     [("                if r.item.scope == .onuse || env.usable(p) { continue }", "                if env.usable(p) { continue }")]),
    ("P540", "the macOS prefetch ignores the network cost", "SR69", "swift:macapp", PRE,
     [("        let cheap = !hooks.constrained()", "        let cheap = true")]),
    ("P541", "a prefetch start uses a fresh stamp (a failed conversion attempt is retried)", "SR69e", "swift:macapp", PRE,
     [("                _ = await hooks.startIfNoAttempt(app, stamp)", "                _ = await hooks.startIfNoAttempt(app, await hooks.stamp(app) ?? stamp)")]),
    ("P542", "Ubuntu Touch not inert (both guards removed; SR25 uses a recording owner, so no download)", "SR25", "swift:resolution", REQ,
     [("        guard table.platform != nil, let rawRequires else { return nil }", "        guard let rawRequires else { return nil }"),
      ("        guard let platform = table.platform else { return .notOffered }", "        let platform = table.platform ?? .linuxArm64")]),
    ("P542b", "Ubuntu Touch resolution offers packs (inner guard removed)", "SR24", "swift:resolution", REQ,
     [("        guard let platform = table.platform else { return .notOffered }", "        let platform = table.platform ?? .linuxArm64")]),
    ("P543", "BRIGLIA_BIN missing from the shells", "SR90", "swift:shell", BTT,
     [("        env[brigliaBinKey] = toolchainBinaryForTesting ?? PackInstaller.selfPath\n", "")]),
    ("P544", "an inherited fonts variable is kept", "SR91", "swift:shell", BTT,
     [("        } else {\n            env.removeValue(forKey: fontsDirKey)\n        }", "        }")]),
    ("P545", "the doctor makes render rows mandatory", "SR72", "swift:doctor", TCS,
     [('impact: "\\(what) \\(row.skills.joined(separator: ", "))", firstUse: row.scope != .load)',
       'impact: "\\(what) \\(row.skills.joined(separator: ", "))", firstUse: false)')]),
    ("P546", "a missing python row schedules nothing", "SR80", "swift:setup", QSE,
     [('        if missing.contains("python"), !jobs.contains(where: { $0.command == pythonEnvJob.command }) { jobs.append(pythonEnvJob) }\n', "")]),
    ("P547", "Quick Setup installs first-use rows", "SR82", "swift:setup", QSE,
     [('        var packRows = status.mandatoryMissing.filter { $0 != "python" && packApplies($0) }',
       '        var packRows = status.missing.filter { $0 != "python" && packApplies($0) }')]),
    ("P548", "first-use rows are auto-installable", "SR73", "swift:doctor", TCS,
     [("        guard !entry.firstUse else { return false }\n", "")]),
    ("P549", "pack rows lose their pack (the bulk list drops python)", "SR84", "swift:setup", TCS,
     [('        let pack = entryName == "ffprobe" ? "ffmpeg" : SkillRequirements.canonical(entryName)',
       '        let pack = entryName == "ffprobe" ? "ffmpeg" : (entryName == "ffmpeg" ? "ffmpeg" : "")')]),
    ("P550", "an alias duplicate is accepted", "SR7", "swift:grammar", REQ,
     [("            guard seen.insert(canonical(pieces[0])).inserted else", "            guard seen.insert(pieces[0]).inserted else")]),
    ("P551", "a missing dependency is reported under the declared requirement", "SR75", "swift:doctor", TCS,
     [("            if row.kind != \"app\", let dep = component(row.id) {", "            if row.kind == \"never\", let dep = component(row.id) {")]),
    ("P556", "a fresh load after a failed attempt keeps the older stamp", "SR69i", "swift:macapp", PRE,
     [("        lock.lock(); pending[app] = max(pending[app] ?? stamp, stamp); lock.unlock()", "        lock.lock(); if pending[app] == nil { pending[app] = stamp }; lock.unlock()")]),
    ("P557", "a pass removes a newer load's entry", "SR69k", "swift:macapp", PRE,
     [("        lock.lock(); if pending[app] == stamp { pending[app] = nil }; lock.unlock()", "        lock.lock(); pending[app] = nil; lock.unlock()")]),
    ("P558", "a skill load sends a model request", "SR117", "swift:entry", "TelegramConcierge/Services/ToolExecutor.swift",
     [("import Foundation\n", "import Foundation\n#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n"),
      ("        let result = skillBody(skill)\n", "        let result = skillBody(skill)\n        if let p = ProviderProfiles.activeProfile(), let e = ProviderProfiles.configuredEndpoint(p), let u = URL(string: e + \"/chat/completions\") {\n            var q = URLRequest(url: u); q.httpMethod = \"POST\"; q.timeoutInterval = 2; _ = try? await URLSession(configuration: .ephemeral).data(for: q)\n        }\n")]),
    ("P559", "scripts on the earlier release's venv lose the bridge line", "SR118", "swift:entry", REND,
     [("            \"Briglia's Python is still being set up: run `briglia-toolchain wait python`, then run this again.\"", "            \"Python packages missing\"")]),
    ("P514f", "the last pause is not capped at the deadline", "RP19", "scripts", RPDF,
     [("            pause_until = min(time.monotonic() + INSTALL_POLL_SECONDS, deadline)\n", "            pause_until = time.monotonic() + INSTALL_POLL_SECONDS\n")]),
    ("P517i", "the kept PDF is copied straight into the output folder", "RD8c", "scripts", DOCX,
     [("                    shutil.copyfile(pdf, stage / pdf.name)\n", "                    shutil.copyfile(pdf, out_dir / pdf.name)\n                    shutil.copyfile(pdf, stage / pdf.name)\n")]),
    ("P517j", "pages are rendered straight into the output folder", "RD8", "scripts", DOCX,
     [("                    staged_pages = render_pages(pdf, stage, args.dpi)\n", "                    staged_pages = render_pages(pdf, out_dir, args.dpi)\n                    staged_pages = render_pages(pdf, stage, args.dpi)\n")]),
    ("P517k", "the outcome is decided before the handlers are restored", "OC10", "scripts", XLSXC,
     [("    finally:\n        for sig, handler in previous.items():\n            signal.signal(sig, handler)\n    # Decided",
       "        if not _office_state[\"stopped\"]:\n            for sig, handler in previous.items():\n                signal.signal(sig, handler)\n            return code, answer\n    finally:\n        for sig, handler in previous.items():\n            signal.signal(sig, handler)\n    # Decided")]),
    ("P517l", "the outcome is decided before the handlers are restored (render_doc_pages)", "RD10", "scripts", DOCX,
     [("    finally:\n        for sig, handler in previous.items():\n            signal.signal(sig, handler)\n    # Decided",
       "        if not _office_state[\"stopped\"]:\n            for sig, handler in previous.items():\n                signal.signal(sig, handler)\n            return code, answer\n    finally:\n        for sig, handler in previous.items():\n            signal.signal(sig, handler)\n    # Decided")]),
    ("P517m", "the final renames are not shielded from signals", "RD14", "scripts", DOCX,
     [("                    signal.pthread_sigmask(signal.SIG_BLOCK, held)\n                    _publish(moves, out_dir, stage)\n", "                    _publish(moves, out_dir, stage)\n")]),
    ("P517n", "a failed publication is not rolled back", "RD13", "scripts", DOCX,
     [("    except OSError as error:\n        unrestored = []\n", "    except ZeroDivisionError as error:\n        unrestored = []\n")]),
    ("P517o", "the run's staging folder is left behind", "RD12", "scripts", DOCX,
     [("            shutil.rmtree(stage, ignore_errors=True)\n", "            pass\n")]),
    ("P508e", "the catalog is cut at the first \"endobj\" (even inside a comment)", "[pdf] k30_endobj_in_comment.pdf: audit pdf_version", "truth", AUDIT,
     [("        return data[where[1]:where[1] + _MAX_OBJECT]\n", "        end = data.find(b\"endobj\", where[1])\n        return data[where[1]:end if end > 0 else where[1] + 4096]\n")]),
    ("P508f", "the cross-reference entry limit is not enforced (classic table)", "RR5", "scripts", AUDIT,
     [("                        if len(entries) >= _MAX_ENTRIES:\n                            return None\n                        entries[first + k] = (\"plain\", int(e.group(1)))",
       "                        entries[first + k] = (\"plain\", int(e.group(1)))")]),
    ("P508d", "comments are not skipped inside nested dictionaries", "[pdf] k29_comment_in_nested_dict.pdf: audit pdf_version", "truth", AUDIT,
     [('        if c == b"%":\n            while i < n and body[i] not in b"\\r\\n":', '        if False:\n            while i < n and body[i] not in b"\\r\\n":')]),
    ("P560", "a load served by a running install drops a newer load's entry", "SR69m", "swift:macapp", PRE,
     [("        guard !hooks.valid(app), let stamp = await hooks.stamp(app) else { return }\n",
       "        guard !hooks.valid(app), let stamp = await hooks.stamp(app) else { lock.lock(); pending[app] = nil; lock.unlock(); return }\n")]),
    ("P562", "the doctor's skill lines create the user skills folder", "SR122", "swift:doctor", REQ,
     [("        for skill in skills ?? SkillsRegistry.allSkillsReadOnly() {", "        for skill in skills ?? SkillsRegistry.allSkills() {")]),
    ("P561", "the legacy venv counts as the python pack at skill load", "SR120", "swift:entry", REQ,
     [("                usable: { p in if case .ok = PackStore.resolveClosure(p, table: table) { return true }; return false },",
       "                usable: { p in if p == PythonPack.id, PythonPack.legacyBridgeAllowed() { return true }; if case .ok = PackStore.resolveClosure(p, table: table) { return true }; return false },")]),
    ("P517p", "no lock on the output folder during publication", "RD15", "scripts", DOCX,
     [("                lock = _lock_folder(out_dir)            # waiting here can still be stopped\n", "                lock = os.open(out_dir, os.O_RDONLY)\n")]),
    ("P517q", "a set-aside earlier file that cannot be put back is deleted", "RD13b", "scripts", DOCX,
     [("        if unrestored:\n", "        if False:\n")]),
    ("P517r", "signals are not held back before the previous handlers return", "RD16", "scripts", DOCX,
     [("            finally:\n                # Held back before the previous handlers return (any exit).\n                signal.pthread_sigmask(signal.SIG_BLOCK, held)\n",
       "            finally:\n                pass\n")]),
    ("P517s", "backup names derive from the destination name", "RD17", "scripts", DOCX,
     [("        keep = aside / str(len(done))\n", "        keep = aside / (\"kept-\" + path.name)\n")]),
    ("P508g", "the entry limit is checked after each table is read", "RR5", "scripts", AUDIT,
     [("                        if len(entries) >= _MAX_ENTRIES:\n                            return None\n                        entries[first + k] = (\"plain\", int(e.group(1)))",
       "                        entries[first + k] = (\"plain\", int(e.group(1)))\n                if len(entries) > _MAX_ENTRIES:\n                    return None")]),
    ("P517t", "a set-aside file is recorded only after it is inspected", "RD19", "scripts", DOCX,
     [("        entry = [path, keep, None]\n        done.append(entry)                     # recorded before anything can fail\n        if _real_dir(keep):",
       "        entry = [path, keep, None]\n        if _real_dir(keep):"),
      ("            raise PublishFailed(f\"{path} is a folder; nothing was published\")\n        return keep",
       "            raise PublishFailed(f\"{path} is a folder; nothing was published\")\n        done.append(entry)\n        return keep")]),
    ("P517u", "a placed file's identity is taken after it moves", "RD21", "scripts", DOCX,
     [("            done[-1][2] = (st.st_dev, st.st_ino)\n            os.replace(src, dst)\n",
       "            os.replace(src, dst)\n            st = os.lstat(dst)\n            done[-1][2] = (st.st_dev, st.st_ino)\n")]),
    ("P517v", "the intermediate PDF goes to the system temporary folder", "RD8", "scripts", DOCX,
     [("                convert_dir = stage / \"convert\"\n                convert_dir.mkdir()\n",
       "                import tempfile as _tf\n                convert_dir = Path(_tf.mkdtemp(prefix=\"briglia-doc-pages-\"))\n")]),
    ("P517w", "a failed look at a destination counts as \"nothing there\"", "RD22", "scripts", DOCX,
     [("            try:\n                os.lstat(dst)                      # a failed look is an error, never \"nothing there\"\n                taken = True\n            except FileNotFoundError:\n                taken = False\n",
       "            taken = os.path.lexists(dst)\n")]),
]


def run_witness(kind, py):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_"))}
    if kind == "scripts":
        cmd = [sys.executable, str(ROOT / "scripts" / "skills_scripts_test.py"), "--python", py]
    elif kind == "truth":
        cmd = [sys.executable, str(ROOT / "scripts" / "skills_known_truth.py"), "--python", py, "--groups", "pdf",
               "--work", tempfile.mkdtemp(prefix="skills-break-")]
    elif kind == "scan":
        cmd = [sys.executable, str(ROOT / "scripts" / "skills_toolchain_scan.py")]
    else:
        group = kind.split(":", 1)[1]
        with tempfile.TemporaryDirectory() as tmp:
            env.update(HOME=tmp, XDG_CONFIG_HOME=f"{tmp}/c", XDG_DATA_HOME=f"{tmp}/d")
            p = subprocess.run([str(BIN), "__skills-requires-selftest", "--only", group, "--real-python", py],
                               capture_output=True, text=True, env=env, timeout=900)
            return p.returncode, p.stdout + p.stderr
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=900)
        return p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired as e:
        return -9, str(e.stdout or "") + "\n(witness timed out)"


def build():
    r = subprocess.run(["swift", "build", "--build-system", "native"], cwd=ROOT, capture_output=True, text=True)
    return r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]


def apply(path, pairs):
    text = path.read_text()
    for old, new in pairs:
        if text.count(old) != 1:
            return None, f"anchor found {text.count(old)}×: {old[:70]!r}"
        text = text.replace(old, new, 1)
    return text, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--python")
    ap.add_argument("--only")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    if a.list:
        for m in MUTATIONS:
            print(f"{m[0]:6} {m[3]:16} {m[2]:40} {m[1]}")
        return 0
    if not a.python:
        ap.error("--python is required")
    chosen = set(a.only.split(",")) if a.only else None
    caught = total = 0
    missed = []
    swift_ran = False
    for mid, label, witness, kind, rel, pairs in MUTATIONS:
        if chosen and mid not in chosen:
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
            if kind.startswith("swift:"):
                swift_ran = True
                ok, out = build()
                if not ok:
                    print(f"✖ {mid} {label}: mutated tree does not compile (break not meaningful)\n{out[-600:]}")
                    missed.append(mid)
                    continue
            verdict = "missed"
            for _ in range(2):
                rc, out = run_witness(kind, a.python)
                if "✖ SETUP-" in out:
                    verdict = "inconclusive"
                    continue
                hit = next((l for l in out.splitlines() if l.startswith(f"✖ {witness}")), None)
                verdict = "caught" if (rc != 0 and hit) else "missed"
                break
            if verdict == "caught":
                caught += 1
                print(f"✔ {mid} caught by {witness}: {label} — {hit[:120]}", flush=True)
            else:
                missed.append(mid)
                print(f"✖ {mid} {verdict.upper()}: {label} (witness {witness})", flush=True)
        except Exception as e:  # noqa: BLE001
            missed.append(mid)
            print(f"✖ {mid} ERROR: {label}: {e!r}", flush=True)
        finally:
            path.write_text(original)
    ok = True
    if swift_ran:
        ok, _ = build()
    print(f"\n{caught}/{total} planted bugs caught" + ("" if not swift_ran else f"; restored tree {'builds' if ok else 'DOES NOT BUILD'}")
          + (f"; missed: {','.join(missed)}" if missed else ""))
    return 0 if caught == total and ok else 1


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
