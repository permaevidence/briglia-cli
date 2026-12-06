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
     [('    m = re.search(rb"/Version\\s*/(\\d+)\\.(\\d+)", root or b"")', "    m = None")]),
    ("P508b", "/Version read from any catalog-looking text (not the active root)", "[pdf] k24_unused_catalog.pdf: audit pdf_version", "truth", AUDIT,
     [("        root = _active_root(data)\n", "        root = data\n")]),
    ("P508c", "a root inside an object stream is not followed", "[pdf] k23_compressed_root.pdf: audit pdf_version", "truth", AUDIT,
     [("                    elif f[0] == 2:", "                    elif False:")]),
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
    ("P514", "the engine_installing loop ignores the deadline", "RP11", "scripts", RPDF,
     [(" or _stopped or time.monotonic() + INSTALL_POLL_SECONDS > deadline:", " or _stopped:")]),
    ("P514b", "another attempt after a cancellation", "RP18", "scripts", RPDF,
     [("        while not _stopped:\n            answer = html_pdf", "        while True:\n            answer = html_pdf"),
      ('engine_installing" or _stopped or time', 'engine_installing" or time')]),
    ("P515", "signals are not forwarded to the engine", "RP15", "scripts", RPDF,
     [("    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):\n        signal.signal(sig, _forward)\n", "")]),
    ("P516", "the remote-resource pre-scan is dropped", "RP4", "scripts", RPDF,
     [("    remote = remote_references(html)\n", "    remote = []\n")]),
    # The conversion block (docx copy) and the scanner's own checks.
    ("P517", "a script starts LibreOffice itself", "RD4-docx", "scripts", DOCX,
     [('        proc = subprocess.Popen([binary, "__office-convert",', '        import shutil as _s\n        proc = subprocess.Popen([_s.which("soffice") or binary, "__office-convert",')]),
    ("P517b", "the conversion block does not pass signals on", "RD7", "scripts", DOCX,
     [("    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):\n        signal.signal(sig, _office_signal)\n", "")]),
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
            p = subprocess.run([str(BIN), "__skills-requires-selftest", "--only", group], capture_output=True, text=True, env=env, timeout=900)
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
    sys.exit(main())
