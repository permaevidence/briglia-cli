#!/usr/bin/env python3
"""Behaviour tests of the skill scripts against fake Briglia engines (toolchain
plan §33.10): render_pdf.py, render_doc_pages.py and office_convert.py with a
fake `$BRIGLIA_BIN` answering `__html-pdf` / `__office-convert`, and the
renderer's bridge-interval message. No network, no real engine.

Usage: skills_scripts_test.py --python PY   (Briglia's python pack: PIL, pypdfium2)
Exit 0 when every check passes.
"""
import argparse
import json
import re
import os
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SKILLS = os.path.join(ROOT, "TelegramConcierge", "Resources", "BundledSkills")
sys.path.insert(0, HERE)
import skills_pdf_fixtures as fx  # noqa: E402

FAILS = []
TOTAL = [0]


def check(cid, text, ok, detail=""):
    TOTAL[0] += 1
    if ok:
        print(f"✔ {cid} {text}")
    else:
        FAILS.append(cid)
        print(f"✖ {cid} {text} — {str(detail)[:500]}")


# The fake engine: one Python file standing in for the Briglia binary.
FAKE = r'''#!PYTHON
import json, os, sys, time, signal
log = os.environ["FAKE_LOG"]
mode = os.environ.get("FAKE_MODE", "ok")
pdf_bytes = open(os.environ["FAKE_PDF"], "rb").read()
def note(o):
    with open(log, "a") as f: f.write(json.dumps(o) + "\n")
argv = sys.argv[1:]
cmd = argv[0]
if cmd in ("__html-pdf", "__office-convert"):
    src, out = argv[1], argv[2]
    note({"cmd": cmd, "src": src, "out": out, "out_existed": os.path.exists(out), "argv": argv})
    count_file = log + ".count"
    n = int(open(count_file).read()) if os.path.exists(count_file) else 0
    open(count_file, "w").write(str(n + 1))
    if mode.startswith("installing"):
        k = int(mode.split(":")[1])
        if n < k:
            print(json.dumps({"ok": False, "error": "engine_installing", "pack_status": "installing 40 %"})); sys.exit(1)
        mode = "ok"
    if mode == "touch":
        print(json.dumps({"ok": False, "error": "engine_unavailable", "cause": "not_on_this_platform", "detail": "no engine here"})); sys.exit(1)
    if mode == "fail":
        print(json.dumps({"ok": False, "error": "render_failed", "cause": "x", "detail": "boom"})); sys.exit(1)
    if mode == "existing" and os.path.exists(out):
        print(json.dumps({"ok": False, "error": "bad_request", "cause": "output_exists"})); sys.exit(1)
    if mode == "sleep":
        def term(sig, frame):
            note({"signal": sig}); sys.exit(128 + sig)
        signal.signal(signal.SIGTERM, term)
        time.sleep(30); sys.exit(0)
    if mode == "okbutnofile":
        print(json.dumps({"ok": True, "engine": "chrome-headless-shell", "pdf": out})); sys.exit(0)
    with open(out, "wb") as f: f.write(pdf_bytes)
    if cmd == "__html-pdf":
        print(json.dumps({"ok": True, "engine": "chrome-headless-shell", "engine_version": "158.0.8127.107", "pdf": out, "pages": 1,
                          "limitations": ["page JavaScript does not run"]}))
    else:
        print(json.dumps({"ok": True, "engine": "libreoffice", "engine_version": "26.8.3.1", "source": "pack", "output": out, "pages": 1}))
    sys.exit(0)
print("unknown command", file=sys.stderr); sys.exit(64)
'''

RUN_MODULE = r'''
import runpy, sys, os
script = sys.argv[1]
if os.environ.get("NO_PDFIUM") == "1":
    sys.modules["pypdfium2"] = None
if os.environ.get("T_SIGNAL_IN_POPEN"):
    # Deterministic "a signal arrives while the child is being started":
    # SIGTERM to this process right after the child exists, before the
    # script has stored it.
    import subprocess as _sp, signal as _sg
    class _LatePopen(_sp.Popen):
        def __init__(self, *a, **k):
            super().__init__(*a, **k)
            import time as _tm
            _tm.sleep(0.8)             # the child is up (and records signals)
            os.kill(os.getpid(), _sg.SIGTERM)
    _sp.Popen = _LatePopen
if os.environ.get("T_SIGNAL_BEFORE_RESTORE"):
    # Deterministic "a signal at the conversion-to-rendering handoff": SIGTERM
    # right before the first handler restoration after the conversion.
    import signal as _sg2
    _real_signal, _st = _sg2.signal, {"armed": False, "fired": False}
    def _hooked_signal(sig, handler):
        if getattr(handler, "__name__", "") == "_office_signal":
            _st["armed"] = True
        elif _st["armed"] and not _st["fired"]:
            _st["fired"] = True
            os.kill(os.getpid(), _sg2.SIGTERM)
        return _real_signal(sig, handler)
    _sg2.signal = _hooked_signal
if os.environ.get("T_SIGNAL_IN_COPY"):
    # Deterministic "a signal while the kept PDF is being copied": half the
    # bytes written, then SIGTERM.
    import shutil as _sh, signal as _sg3
    def _half_copy(src, dst, *a, **k):
        data = open(src, "rb").read()
        with open(dst, "wb") as f:
            f.write(data[:len(data) // 2])
            f.flush()
            os.kill(os.getpid(), _sg3.SIGTERM)
            f.write(data[len(data) // 2:])
        return dst
    _sh.copyfile = _half_copy
if os.environ.get("T_FAIL_LSTAT"):
    # An inspection that fails right after a rename: "aside" fails every look
    # at a set-aside file; "staged" fails the second look at a staged output.
    import os as _o7
    _real_lstat7, _c7 = _o7.lstat, {"n": 0}
    def _hooked_lstat7(path, *a, **k):
        sp, mode = str(path), os.environ["T_FAIL_LSTAT"]
        if mode == "aside" and "/previous/" in sp:
            raise PermissionError(13, "injected", sp)
        if mode == "dest" and ".briglia-doc-" not in sp and sp.endswith("/t.pdf"):
            _c7["dest"] = _c7.get("dest", 0) + 1
            if _c7["dest"] == 2:                    # the look just before t.pdf would be replaced
                raise PermissionError(13, "injected", sp)
        if mode == "placed" and ".briglia-doc-" not in sp and sp in _placed7 and not _c7.get("fired"):
            _c7["fired"] = True
            raise PermissionError(13, "injected", sp)
        if mode == "staged" and ".briglia-doc-" in sp and "/previous/" not in sp and sp.endswith((".png", ".pdf")):
            _c7["n"] += 1
            if _c7["n"] == 2:
                raise PermissionError(13, "injected", sp)
        return _real_lstat7(path, *a, **k)
    _o7.lstat = _hooked_lstat7
    _placed7, _real_replace7 = set(), _o7.replace
    def _hooked_replace7(src, dst, *a, **k):
        out = _real_replace7(src, dst, *a, **k)
        if ".briglia-doc-" in str(src) and ".briglia-doc-" not in str(dst):
            _placed7.add(str(dst))                 # a file just moved into the output folder
        return out
    _o7.replace = _hooked_replace7
if os.environ.get("T_SIGNAL_AFTER_RESTORE"):
    # SIGTERM right after stop_on_signal() gives TERM back its previous handler.
    import signal as _sg6
    _real_signal6, _getsig6 = _sg6.signal, _sg6.getsignal
    def _hooked_signal6(sig, handler):
        before = _getsig6(sig)
        out = _real_signal6(sig, handler)
        if sig == _sg6.SIGTERM and getattr(before, "__name__", "") == "_raise":
            os.kill(os.getpid(), _sg6.SIGTERM)
        return out
    _sg6.signal = _hooked_signal6
if os.environ.get("T_FOLDER_AT_ASIDE") or os.environ.get("T_PAUSE_AFTER_FIRST_PUBLISH"):
    # Publication hooks: a folder takes t.pdf's name right after the earlier
    # t.pdf was set aside; or a pause after the first file moves in.
    import os as _os5, time as _tm5
    _real_replace5, _seen5 = _os5.replace, {"n": 0}
    def _hooked_replace5(src, dst, *a, **k):
        out = _real_replace5(src, dst, *a, **k)
        if os.environ.get("T_FOLDER_AT_ASIDE") and ".briglia-doc-" not in str(src) and ".briglia-doc-" in str(dst) \
                and _os5.path.basename(str(src)) == "t.pdf":
            _os5.makedirs(str(src))
        if os.environ.get("T_PAUSE_AFTER_FIRST_PUBLISH") and ".briglia-doc-" in str(src) and ".briglia-doc-" not in str(dst):
            _seen5["n"] += 1
            if _seen5["n"] == 1:
                _tm5.sleep(float(os.environ["T_PAUSE_AFTER_FIRST_PUBLISH"]))
        return out
    _os5.replace = _hooked_replace5
if os.environ.get("T_FOLDER_AT_SECOND_PUBLISH") or os.environ.get("T_SIGNAL_BETWEEN_RENAMES"):
    # Publication hooks: after the first rename into the output folder,
    # either a folder takes the next destination's name or SIGTERM arrives.
    import os as _os2, signal as _sg4
    _real_replace, _seen = _os2.replace, {"n": 0}
    def _hooked_replace(src, dst, *a, **k):
        out = _real_replace(src, dst, *a, **k)
        if ".briglia-doc-" not in str(dst) and ".briglia-doc-" in str(src):
            _seen["n"] += 1
            if _seen["n"] == 1:
                if os.environ.get("T_FOLDER_AT_SECOND_PUBLISH"):
                    _os2.makedirs(_os2.path.join(_os2.path.dirname(str(dst)), "contact_sheet.png"), exist_ok=True)
                else:
                    _os2.kill(_os2.getpid(), _sg4.SIGTERM)
        return out
    _os2.replace = _hooked_replace
if os.environ.get("T_CLOCK_JUMP"):
    # Deterministic "the process resumed late": after the first sleep the
    # monotonic clock is T_CLOCK_JUMP seconds further on.
    import time as _t
    _mono, _sleep, _off = _t.monotonic, _t.sleep, [0.0]
    def _late_sleep(s):
        _sleep(s)
        _off[0] = float(os.environ["T_CLOCK_JUMP"])
    _t.sleep = _late_sleep
    _t.monotonic = lambda: _mono() + _off[0]
sys.argv = [script] + sys.argv[2:]
g = runpy.run_path(script, run_name="briglia_test")
for k in ("INSTALL_WAIT_SECONDS", "INSTALL_POLL_SECONDS"):
    if k in g and os.environ.get("T_" + k):
        g[k] = float(os.environ["T_" + k])
        g["main"].__globals__[k] = g[k]
        for f in ("office_convert", "html_pdf"):
            if f in g: g[f].__globals__[k] = g[k]
sys.exit(g["main"]())
'''


class World:
    def __init__(self, py, tmp):
        self.py = py
        self.tmp = tmp
        self.fake = os.path.join(tmp, "fake-briglia")
        with open(self.fake, "w") as f:
            f.write(FAKE.replace("PYTHON", py))
        os.chmod(self.fake, 0o755)
        self.pdf = os.path.join(tmp, "fixture.pdf")
        with open(self.pdf, "wb") as f:
            f.write(fx.doc([(b"/MediaBox [0 0 612 792]", fx.boxes_content(fx.BOXES))]))
        self.bin = os.path.join(tmp, "bin")
        os.makedirs(self.bin, exist_ok=True)
        self.soffice_log = os.path.join(tmp, "soffice.log")
        for name in ("soffice", "libreoffice", "pdftoppm", "weasyprint", "chromium", "google-chrome"):
            p = os.path.join(self.bin, name)
            with open(p, "w") as f:
                f.write(f"#!/bin/sh\necho {name} \"$@\" >> {self.soffice_log}\nexit 0\n")
            os.chmod(p, 0o755)
        self.n = 0

    def run(self, script, args, mode="ok", env_extra=None, wait=None, timeout=120):
        self.n += 1
        log = os.path.join(self.tmp, f"log{self.n}")
        env = dict(os.environ, BRIGLIA_BIN=self.fake, FAKE_LOG=log, FAKE_MODE=mode, FAKE_PDF=self.pdf,
                   PATH=self.bin + os.pathsep + "/usr/bin:/bin")
        if wait:
            env["T_INSTALL_WAIT_SECONDS"], env["T_INSTALL_POLL_SECONDS"] = str(wait[0]), str(wait[1])
        env.update(env_extra or {})
        try:
            p = subprocess.run([self.py, "-c", RUN_MODULE, script] + args, capture_output=True, text=True, env=env, timeout=timeout)
            rc, so, se = p.returncode, p.stdout, p.stderr
        except subprocess.TimeoutExpired as e:
            rc, so, se = -9, (e.stdout or b"").decode() if isinstance(e.stdout, bytes) else (e.stdout or ""), "(timed out)"
        calls = [json.loads(l) for l in open(log)] if os.path.exists(log) else []
        return rc, so, se, calls


def popen_between_attempts(w, script, args, signal_after=1.0, mode="installing:1000", wait_for=None):
    """Starts `script` against an engine that keeps answering engine_installing
    (polling every 3 s), sends SIGTERM during the pause after the first answer,
    and returns (exit code, stdout, stderr, engine calls)."""
    w.n += 1
    log = os.path.join(w.tmp, f"log{w.n}")
    env = dict(os.environ, BRIGLIA_BIN=w.fake, FAKE_LOG=log, FAKE_MODE=mode, FAKE_PDF=w.pdf,
               PATH=w.bin + os.pathsep + "/usr/bin:/bin", T_INSTALL_WAIT_SECONDS="60", T_INSTALL_POLL_SECONDS="3")
    p = subprocess.Popen([w.py, "-c", RUN_MODULE, script] + args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if wait_for:                       # signal as soon as a file matching this pattern exists
        import glob as _glob
        end = time.time() + 30
        while not _glob.glob(wait_for) and time.time() < end and p.poll() is None:
            time.sleep(0.005)
    else:
        time.sleep(signal_after)
    p.send_signal(signal.SIGTERM)
    try:
        so, se = p.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        p.kill()
        so, se = p.communicate()
    calls = [json.loads(l) for l in open(log)] if os.path.exists(log) else []
    return p.returncode, so, se, calls


def jload(s):
    try:
        return json.loads(s)
    except ValueError:
        for line in reversed(s.strip().splitlines()):
            try:
                return json.loads(line)
            except ValueError:
                continue
    return {}


def render_pdf_tests(w):
    rp = os.path.join(SKILLS, "pdf", "render_pdf.py")
    html = os.path.join(w.tmp, "in.html")
    with open(html, "w") as f:
        f.write("<!doctype html><meta charset=utf-8><link rel=stylesheet href='https://cdn.example/x.css'>"
                "<style>@import 'https://cdn.example/y.css'; body{background:url(//img.example/bg.png)}</style>"
                "<img srcset='https://img.example/a.png 1x, local.png 2x'><a href='https://link.example/page'>link</a>"
                "<img src='images/local.png'><p>text</p>")
    out = os.path.join(w.tmp, "new", "deep", "out.pdf")
    rc, so, se, calls = w.run(rp, [html, out])
    a = jload(so)
    check("RP1", "missing parent folders are created and the PDF is published", rc == 0 and os.path.isfile(out), (rc, so, se))
    check("RP2", "success reports the published path and keeps the engine fields",
          os.path.realpath(a.get("pdf", "")) == os.path.realpath(out) and a.get("engine") == "chrome-headless-shell" and a.get("engine_version") and a.get("limitations"), a)
    check("RP3", "the engine never receives an existing path", calls and not calls[0]["out_existed"]
          and os.path.realpath(calls[0]["out"]) != os.path.realpath(out), calls)
    check("RP4", "remote references listed (link, @import, url(//…), srcset), never <a href>",
          sorted(a.get("remote_resources_not_loaded", [])) == sorted(["https://cdn.example/x.css", "https://cdn.example/y.css", "//img.example/bg.png", "https://img.example/a.png"]),
          a.get("remote_resources_not_loaded"))
    with open(out, "wb") as f:
        f.write(b"OLD")
    rc, so, se, calls = w.run(rp, [html, out], mode="existing")
    check("RP5", "an existing output is replaced (through a fresh name the engine accepts)", rc == 0 and open(out, "rb").read() != b"OLD", (rc, so))
    left = [n for n in os.listdir(os.path.dirname(out)) if n.startswith(".briglia-render-")]
    check("RP6", "no temporary file left after success", not left, left)
    with open(out, "wb") as f:
        f.write(b"OLD")
    rc, so, se, calls = w.run(rp, [html, out], mode="fail")
    left = [n for n in os.listdir(os.path.dirname(out)) if n.startswith(".briglia-render-")]
    kept = open(out, "rb").read() if os.path.isfile(out) else None
    check("RP7", "a failed render keeps the previous PDF, removes the temporary file, passes the answer through",
          rc == 1 and kept == b"OLD" and not left and jload(so).get("error") == "render_failed", (rc, so, left, kept))
    blocked = os.path.join(w.tmp, "blocked.pdf")
    os.makedirs(os.path.join(blocked, "inner"))
    rc, so, se, calls = w.run(rp, [html, blocked])
    left = [n for n in os.listdir(w.tmp) if n.startswith(".briglia-render-")]
    check("RP8", "a failed replacement → publish_failed, the existing entry untouched, temporary file removed",
          rc == 1 and jload(so).get("error") == "publish_failed" and os.path.isdir(os.path.join(blocked, "inner")) and not left, (rc, so, left))
    rc, so, se, calls = w.run(rp, [html, out], mode="okbutnofile")
    check("RP9", "'ok' without a file is a failure", rc == 1 and jload(so).get("error") == "render_failed", so)
    rc, so, se, calls = w.run(rp, [html, out], mode="installing:2", wait=(10, 0.05))
    check("RP10", "engine_installing → asked again until ready", rc == 0 and len(calls) == 3, (rc, len(calls)))
    t0 = time.time()
    rc, so, se, calls = w.run(rp, [html, out], mode="installing:1000", wait=(0.6, 0.05), timeout=30)
    check("RP11", "the installing wait is bounded and answers engine_installing", rc == 1 and jload(so).get("error") == "engine_installing" and time.time() - t0 < 10, (rc, so))
    rc, so, se, calls = w.run(rp, [html, out], mode="touch")
    a = jload(so)
    check("RP12", "Ubuntu Touch: the structured refusal is passed through cleanly", rc == 1 and a.get("cause") == "not_on_this_platform" and "Traceback" not in se, (so, se))
    rc, so, se, calls = w.run(rp, [html, out, "--engine", "weasyprint", "--timeout", "5"])
    check("RP13", "old --engine/--timeout: warning on stderr only, JSON clean", rc == 0 and "warning:" in se and "warnings" not in jload(so), (so, se))
    bad = os.path.join(w.tmp, "bad.html")
    with open(bad, "wb") as f:
        f.write(b"<p>\xff\xfe not utf-8 <img src='https://x.example/i.png'></p>")
    rc, so, se, calls = w.run(rp, [bad, out])
    check("RP14", "an undecodable input never crashes the pre-scan", "Traceback" not in se and jload(so).get("ok") is True, se[-300:])
    # Signals reach the running engine; the script exits 128 + signal.
    log = os.path.join(w.tmp, "sig.log")
    env = dict(os.environ, BRIGLIA_BIN=w.fake, FAKE_LOG=log, FAKE_MODE="sleep", FAKE_PDF=w.pdf, PATH=w.bin + ":/usr/bin:/bin")
    p = subprocess.Popen([w.py, rp, html, out], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(1.5)
    p.send_signal(signal.SIGTERM)
    try:
        so, se = p.communicate(timeout=40)
    except subprocess.TimeoutExpired:
        p.kill()
        so, se = p.communicate()
    notes = [json.loads(l) for l in open(log)] if os.path.exists(log) else []
    left = [n for n in os.listdir(os.path.dirname(out)) if n.startswith(".briglia-render-")]
    check("RP15", "SIGTERM is forwarded to the engine and the script exits 143", p.returncode == 143 and any(n.get("signal") == 15 for n in notes) and not left,
          (p.returncode, notes, left))
    with open(out, "wb") as f:
        f.write(b"OLD")
    rc, so, se, calls = popen_between_attempts(w, rp, [html, out])
    left = [n for n in os.listdir(os.path.dirname(out)) if n.startswith(".briglia-render-")]
    check("RP18", "SIGTERM between attempts: no further attempt, previous PDF kept, no temporary file, exit 143",
          rc == 143 and len(calls) == 1 and open(out, "rb").read() == b"OLD" and not left and jload(so).get("error") == "cancelled",
          (rc, len(calls), so[-200:], left))
    t0 = time.time()
    rc, so, se, calls = w.run(rp, [html, out], mode="installing:1000", wait=(2.0, 1.8), timeout=30)
    took = time.time() - t0
    check("RP19", "no attempt starts past the deadline, and the last pause ends at it (2 s wait, 1.8 s pause → 2 attempts, < 3.2 s)",
          rc == 1 and len(calls) == 2 and took < 3.2, (rc, len(calls), round(took, 2)))
    rc, so, se, calls = w.run(rp, [html, out], mode="installing:1000", env_extra={"T_CLOCK_JUMP": "200"}, timeout=30)
    check("RP20", "resumed past the deadline during the pause: no further attempt, the last engine_installing answer stands",
          rc == 1 and len(calls) == 1 and jload(so).get("error") == "engine_installing", (rc, len(calls), so[-200:]))
    t0 = time.time()
    rc, so, se, calls = w.run(rp, [html, out], mode="sleep", env_extra={"T_SIGNAL_IN_POPEN": "1"}, timeout=60)
    notes = [json.loads(l) for l in open(os.path.join(w.tmp, f"log{w.n}"))] if os.path.exists(os.path.join(w.tmp, f"log{w.n}")) else []
    check("RP21", "a signal while the engine is being started still reaches it: exit 143 at once",
          rc == 143 and time.time() - t0 < 20 and any(n.get("signal") == 15 for n in notes), (rc, round(time.time() - t0, 1), notes))
    check("RP16", "no stand-in engine on PATH was ever started", not os.path.exists(w.soffice_log), open(w.soffice_log).read() if os.path.exists(w.soffice_log) else "")
    rc, so, se, calls = w.run(rp, [html, out], env_extra={"BRIGLIA_BIN": "", "PATH": "/usr/bin:/bin"})
    check("RP17", "no Briglia anywhere → briglia_not_found", rc == 1 and jload(so).get("error") == "briglia_not_found", so)


def doc_tests(w):
    for skill in ("docx", "pptx"):
        rd = os.path.join(SKILLS, skill, "render_doc_pages.py")
        doc = os.path.join(w.tmp, f"t.{skill}")
        with open(doc, "wb") as f:
            f.write(b"PK\x03\x04 fake")
        out = os.path.join(w.tmp, f"{skill}-qa")
        rc, so, se, calls = w.run(rd, [doc, "--out-dir", out, "--sheet"])
        check(f"RD1-{skill}", "converted through __office-convert and rendered with PDFium",
              rc == 0 and calls and calls[0]["cmd"] == "__office-convert" and os.path.isfile(os.path.join(out, "page-1.png"))
              and "PDFium" in so and os.path.isfile(os.path.join(out, "contact_sheet.png")), (rc, so, se))
        conv = os.path.realpath(calls[0]["out"]) if calls else ""
        rel = os.path.relpath(conv, os.path.realpath(out)).split(os.sep) if conv else []
        check(f"RD2-{skill}", "asked for PDF, into the run's own folder (out/.briglia-doc-*/convert/<name>.pdf)",
              calls and calls[0]["argv"][-2:] == ["--to", "pdf"] and len(rel) == 3 and rel[0].startswith(".briglia-doc-")
              and rel[1] == "convert" and rel[2] == f"t.pdf", calls)
        rc, so, se, calls = w.run(rd, [doc, "--out-dir", out], mode="fail")
        check(f"RD3-{skill}", "a failure is passed through verbatim", rc == 1 and jload(so).get("error") == "render_failed" and jload(so).get("detail") == "boom", so)
        rc, so, se, calls = w.run(rd, [doc, "--out-dir", out], mode="touch")
        check(f"RD4-{skill}", "Ubuntu Touch: refusal passed through, LibreOffice never started", rc == 1 and jload(so).get("cause") == "not_on_this_platform"
              and not os.path.exists(w.soffice_log), so)
        rc, so, se, calls = w.run(rd, [doc, "--out-dir", out], mode="installing:1000", wait=(0.5, 0.05), timeout=30)
        check(f"RD5-{skill}", "engine_installing wait bounded", rc == 1 and jload(so).get("error") == "engine_installing", so)
        rc, so, se, calls = w.run(rd, [doc, "--out-dir", out], mode="okbutnofile")
        check(f"RD6-{skill}", "'ok' without a PDF is a failure", rc == 1 and jload(so).get("error") in ("conversion_failed",), so)
    for skill in ("docx",):
        rd = os.path.join(SKILLS, skill, "render_doc_pages.py")
        rc, so, se, calls = popen_between_attempts(w, rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", os.path.join(w.tmp, "sigqa")])
        check("RD7", "render_doc_pages.py: SIGTERM between attempts → no further attempt, exit 143",
              rc == 143 and len(calls) == 1 and jload(so).get("error") == "cancelled", (rc, len(calls), so[-200:]))
        rc, so, se, calls = popen_between_attempts(w, rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", os.path.join(w.tmp, "sigqa2")],
                                                   signal_after=1.5, mode="sleep")
        notes = [json.loads(l) for l in open(os.path.join(w.tmp, f"log{w.n}"))] if os.path.exists(os.path.join(w.tmp, f"log{w.n}")) else []
        check("RD9", "render_doc_pages.py: SIGTERM while __office-convert runs reaches it; exit 143, cancelled",
              rc == 143 and any(n.get("signal") == 15 for n in notes) and jload(so).get("error") == "cancelled", (rc, notes, so[-200:]))
        # Cancelled after the conversion, while pages are rendered: stops, cleans up, no contact sheet.
        many = os.path.join(w.tmp, "many.pdf")
        with open(many, "wb") as f:
            f.write(fx.doc([(b"/MediaBox [0 0 612 792]", fx.boxes_content(fx.BOXES))] * 40))
        qa = os.path.join(w.tmp, "sigqa3")
        os.makedirs(qa, exist_ok=True)
        with open(os.path.join(qa, "contact_sheet.png"), "wb") as f:
            f.write(b"EARLIER SHEET")
        tmpdir = os.path.join(w.tmp, "rd8tmp")
        os.makedirs(tmpdir, exist_ok=True)
        saved = w.pdf
        w.pdf = many
        os.environ["TMPDIR"], old_tmp = tmpdir, os.environ.get("TMPDIR")
        try:
            rc, so, se, calls = popen_between_attempts(w, rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa, "--dpi", "200"],
                                                       mode="ok", wait_for=os.path.join(qa, ".briglia-doc-*", "page-01.png"))
        finally:
            w.pdf = saved
            if old_tmp is None:
                os.environ.pop("TMPDIR")
            else:
                os.environ["TMPDIR"] = old_tmp
        left = sorted(os.listdir(qa)) if os.path.isdir(qa) else []
        left = [n for n in left if n != "contact_sheet.png"]
        check("RD8", "render_doc_pages.py: SIGTERM while pages render → exit 143, cancelled, no pages or sheet left, temporary folder gone",
              rc == 143 and jload(so).get("error") == "cancelled" and not left and not os.listdir(tmpdir), (rc, so[-200:], left, os.listdir(tmpdir)))
        check("RD8b", "…and an earlier contact sheet in that folder (no --sheet this run) is left alone",
              os.path.isfile(os.path.join(qa, "contact_sheet.png")) and open(os.path.join(qa, "contact_sheet.png"), "rb").read() == b"EARLIER SHEET")
        # Cancelled half-way through copying the kept PDF: no partial PDF is left.
        qa2 = os.path.join(w.tmp, "sigqa4")
        os.makedirs(qa2, exist_ok=True)
        with open(os.path.join(qa2, "page-1.png"), "wb") as f:
            f.write(b"ANOTHER RUN'S PAGE")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa2, "--keep-pdf"], env_extra={"T_SIGNAL_IN_COPY": "1"})
        left = sorted(os.listdir(qa2)) if os.path.isdir(qa2) else []
        check("RD8c", "SIGTERM while the kept PDF is copied → exit 143, cancelled, no partial PDF or staging left, a page this run did not write untouched",
              rc == 143 and jload(so).get("error") == "cancelled" and left == ["page-1.png"]
              and open(os.path.join(qa2, "page-1.png"), "rb").read() == b"ANOTHER RUN'S PAGE", (rc, so[-200:], left))
        qa4 = os.path.join(w.tmp, "keepqa")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa4, "--keep-pdf", "--sheet"])
        left = sorted(os.listdir(qa4)) if os.path.isdir(qa4) else []
        check("RD12", "--keep-pdf --sheet: the PDF and the sheet are published under their names, no staging names left",
              rc == 0 and f"t.pdf" in left and "contact_sheet.png" in left and not [n for n in left if n.startswith(".briglia-doc-")]
              and f"PDF: {os.path.join(os.path.realpath(qa4), 't.pdf')}" in so, (rc, left, so[-300:]))
        # Publication fails half-way (the sheet's name is taken by a folder after the PDF moved): all or nothing.
        qa5 = os.path.join(w.tmp, "pubfail")
        os.makedirs(qa5, exist_ok=True)
        for n, data in (("t.pdf", b"PREVIOUS PDF"), ("page-1.png", b"PREVIOUS PAGE")):
            with open(os.path.join(qa5, n), "wb") as f:
                f.write(data)
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa5, "--keep-pdf", "--sheet"],
                                  env_extra={"T_FOLDER_AT_SECOND_PUBLISH": "1"})
        left = sorted(os.listdir(qa5))
        check("RD13", "a failed second rename → output_failed, the earlier PDF and page back in place, no staging left",
              rc == 1 and jload(so).get("error") == "output_failed" and left == ["contact_sheet.png", "page-1.png", "t.pdf"]
              and open(os.path.join(qa5, "t.pdf"), "rb").read() == b"PREVIOUS PDF"
              and open(os.path.join(qa5, "page-1.png"), "rb").read() == b"PREVIOUS PAGE"
              and os.path.isdir(os.path.join(qa5, "contact_sheet.png")), (rc, so[-300:], left))
        # A folder takes t.pdf's name right after the earlier t.pdf was set aside: that earlier PDF is never lost.
        qa7 = os.path.join(w.tmp, "pubaside")
        os.makedirs(qa7, exist_ok=True)
        with open(os.path.join(qa7, "t.pdf"), "wb") as f:
            f.write(b"PREVIOUS PDF")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa7, "--keep-pdf"],
                                  env_extra={"T_FOLDER_AT_ASIDE": "1"})
        a = jload(so)
        kept = [k.get("kept_as") for k in a.get("kept", []) if k.get("file") == "t.pdf"]
        check("RD13b", "an earlier PDF that cannot be put back is kept and named (output_failed), the folder untouched",
              rc == 1 and a.get("error") == "output_failed" and os.path.isdir(os.path.join(qa7, "t.pdf"))
              and len(kept) == 1 and os.path.isfile(kept[0]) and open(kept[0], "rb").read() == b"PREVIOUS PDF", (rc, so[-400:]))
        # A failed conversion, then SIGTERM just after the previous handlers return: the run's folder is still removed.
        qa9 = os.path.join(w.tmp, "earlyret")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa9], mode="fail",
                                  env_extra={"T_SIGNAL_AFTER_RESTORE": "1"})
        left = sorted(os.listdir(qa9)) if os.path.isdir(qa9) else []
        check("RD16", "early return + SIGTERM right after the handlers are restored → no staging folder left",
              not left and rc in (1, -15, 143), (rc, left, so[-200:]))
        # A kept PDF whose name is 251 bytes: replacing it on a second run still works (short set-aside names).
        stem = "x" * 247
        longdoc = os.path.join(w.tmp, stem + f".{skill}")
        with open(longdoc, "wb") as f:
            f.write(b"PK\x03\x04 fake")
        qa10 = os.path.join(w.tmp, "longname")
        r1 = w.run(rd, [longdoc, "--out-dir", qa10, "--keep-pdf"])
        r2 = w.run(rd, [longdoc, "--out-dir", qa10, "--keep-pdf"])
        left = sorted(os.listdir(qa10)) if os.path.isdir(qa10) else []
        check("RD17", "a 251-byte kept-PDF name is replaced on a second run (no name-too-long backup)",
              r1[0] == 0 and r2[0] == 0 and stem + ".pdf" in left and not [n for n in left if n.startswith(".briglia-doc-")], (r1[0], r2[0], r2[1][-300:]))
        # An inspection failing right after a rename (of an earlier file, or of a staged output): all earlier files back.
        for mode, cid in (("aside", "RD19"), ("staged", "RD20")):
            qd = os.path.join(w.tmp, f"inspect-{mode}")
            os.makedirs(qd, exist_ok=True)
            for n, data in (("t.pdf", b"PREVIOUS PDF"), ("page-1.png", b"PREVIOUS PAGE")):
                with open(os.path.join(qd, n), "wb") as f:
                    f.write(data)
            rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qd, "--keep-pdf"], env_extra={"T_FAIL_LSTAT": mode})
            left = sorted(os.listdir(qd))
            check(cid, f"a failed look after a rename ({mode}) → output_failed, the earlier PDF and page back with their bytes, nothing else left",
                  rc == 1 and jload(so).get("error") == "output_failed" and left == ["page-1.png", "t.pdf"]
                  and open(os.path.join(qd, "t.pdf"), "rb").read() == b"PREVIOUS PDF"
                  and open(os.path.join(qd, "page-1.png"), "rb").read() == b"PREVIOUS PAGE", (rc, so[-300:], left))
        # Any look at a file right after it moved in fails: publication needs none (identities are taken before).
        qp = os.path.join(w.tmp, "inspect-placed")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qp, "--keep-pdf", "--sheet"], env_extra={"T_FAIL_LSTAT": "placed"})
        left = sorted(os.listdir(qp)) if os.path.isdir(qp) else []
        check("RD21", "publication never looks at a file after moving it in (a failing look there changes nothing): all published",
              rc == 0 and left == ["contact_sheet.png", "page-1.png", "t.pdf"], (rc, so[-300:], left))
        # A failed look at an existing destination is an error, never "nothing there".
        qe = os.path.join(w.tmp, "inspect-dest")
        os.makedirs(qe, exist_ok=True)
        with open(os.path.join(qe, "t.pdf"), "wb") as f:
            f.write(b"PREVIOUS PDF")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qe, "--keep-pdf"], env_extra={"T_FAIL_LSTAT": "dest"})
        left = sorted(os.listdir(qe))
        check("RD22", "a failed look at the earlier t.pdf → output_failed, the earlier PDF untouched, nothing else left",
              rc == 1 and jload(so).get("error") == "output_failed" and left == ["t.pdf"]
              and open(os.path.join(qe, "t.pdf"), "rb").read() == b"PREVIOUS PDF", (rc, so[-300:], left))
        # Two renders into one folder at once: one complete result, never a mix.
        qa8 = os.path.join(w.tmp, "pubrace")
        two = os.path.join(w.tmp, "two-boxes.pdf")
        with open(two, "wb") as f:
            f.write(fx.doc([(b"/MediaBox [0 0 612 792]", fx.boxes_content(fx.BOXES[:1]))]))
        refs = {}
        for tag, src in (("A", w.pdf), ("B", two)):
            ref = os.path.join(w.tmp, f"ref{tag}")
            w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", ref, "--sheet"], env_extra={"FAKE_PDF": src})
            refs[tag] = (open(os.path.join(ref, "page-1.png"), "rb").read(), open(os.path.join(ref, "contact_sheet.png"), "rb").read())
        def start(tag, src, extra):
            w.n += 1
            env = dict(os.environ, BRIGLIA_BIN=w.fake, FAKE_LOG=os.path.join(w.tmp, f"log{w.n}"), FAKE_MODE="ok", FAKE_PDF=src,
                       PATH=w.bin + os.pathsep + "/usr/bin:/bin", **extra)
            return subprocess.Popen([w.py, "-c", RUN_MODULE, rd, os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa8, "--sheet"],
                                    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        pa = start("A", w.pdf, {"T_PAUSE_AFTER_FIRST_PUBLISH": "3"})
        end = time.time() + 30
        while not os.path.exists(os.path.join(qa8, "page-1.png")) and time.time() < end:
            time.sleep(0.01)
        pb = start("B", two, {})
        pb.communicate(timeout=60)
        pa.communicate(timeout=60)
        got = (open(os.path.join(qa8, "page-1.png"), "rb").read(), open(os.path.join(qa8, "contact_sheet.png"), "rb").read())
        check("RD15", "two renders publishing into one folder: the page and the sheet come from the same run",
              pa.returncode == 0 and pb.returncode == 0 and got in (refs["A"], refs["B"]) and refs["A"] != refs["B"],
              (pa.returncode, pb.returncode, [got[0] == refs["A"][0], got[1] == refs["A"][1]]))
        # SIGTERM between two renames: held back until the result is complete.
        qa6 = os.path.join(w.tmp, "pubsig")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa6, "--keep-pdf", "--sheet"],
                                  env_extra={"T_SIGNAL_BETWEEN_RENAMES": "1"})
        left = sorted(os.listdir(qa6)) if os.path.isdir(qa6) else []
        check("RD14", "SIGTERM between the final renames → the result is complete (page, PDF, sheet), no staging left, then the signal ends the run",
              rc in (-15, 143) and left == ["contact_sheet.png", "page-1.png", "t.pdf"], (rc, so[-200:], left))
        # A signal at the handoff (right before the conversion's handlers are restored).
        qa3 = os.path.join(w.tmp, "sigqa5")
        rc, so, se, calls = w.run(rd, [os.path.join(w.tmp, f"t.{skill}"), "--out-dir", qa3, "--sheet"], env_extra={"T_SIGNAL_BEFORE_RESTORE": "1"})
        left = sorted(os.listdir(qa3)) if os.path.isdir(qa3) else []
        check("RD10", "SIGTERM right before the conversion's handlers are restored → cancelled, exit 143, no pages rendered",
              rc == 143 and jload(so).get("error") == "cancelled" and not left, (rc, so[-200:], left))
    oc = os.path.join(SKILLS, "xlsx", "office_convert.py")
    book = os.path.join(w.tmp, "b.xlsx")
    with open(book, "wb") as f:
        f.write(b"PK\x03\x04 fake")
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "x", "b.pdf")])
    check("OC1", "office_convert: PDF view through __office-convert", rc == 0 and calls and calls[0]["argv"][-1] == "pdf" and jload(so).get("ok"), (so, calls))
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "r.xlsx"), "--to", "xlsx"])
    check("OC2", "office_convert: recalculation asks for xlsx", rc == 0 and calls and calls[0]["argv"][-1] == "xlsx", calls)
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "r.weird")])
    check("OC3", "office_convert: an unknown format is a bad_request before any run", rc == 2 and not calls, (so, calls))
    rc, so, se, calls = popen_between_attempts(w, oc, [book, os.path.join(w.tmp, "sig.pdf")])
    check("OC5", "office_convert: SIGTERM between attempts → no further attempt, exit 143", rc == 143 and len(calls) == 1, (rc, len(calls), so[-200:]))
    t0 = time.time()
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "t2.pdf")], mode="installing:1000", wait=(2.0, 1.8), timeout=30)
    took = time.time() - t0
    check("OC6", "office_convert: no attempt past the deadline, the last pause ends at it (< 3.2 s)",
          rc == 1 and len(calls) == 2 and took < 3.2, (rc, len(calls), round(took, 2)))
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "t3.pdf")], mode="installing:1000", env_extra={"T_CLOCK_JUMP": "200"}, timeout=30)
    check("OC8", "office_convert: resumed past the deadline during the pause → one attempt, engine_installing stands",
          rc == 1 and len(calls) == 1 and jload(so).get("error") == "engine_installing", (rc, len(calls), so[-200:]))
    t0 = time.time()
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "t4.pdf")], mode="sleep", env_extra={"T_SIGNAL_IN_POPEN": "1"}, timeout=60)
    notes = [json.loads(l) for l in open(os.path.join(w.tmp, f"log{w.n}"))] if os.path.exists(os.path.join(w.tmp, f"log{w.n}")) else []
    check("OC9", "office_convert: a signal while __office-convert is being started still reaches it: exit 143 at once",
          rc == 143 and time.time() - t0 < 20 and any(n.get("signal") == 15 for n in notes), (rc, round(time.time() - t0, 1), notes))
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "t5.pdf")], env_extra={"T_SIGNAL_BEFORE_RESTORE": "1"})
    check("OC10", "office_convert: SIGTERM right before the handlers are restored → cancelled, exit 143",
          rc == 143 and jload(so).get("error") == "cancelled", (rc, so[-200:]))
    rc, so, se, calls = popen_between_attempts(w, oc, [book, os.path.join(w.tmp, "sig2.pdf")], signal_after=1.5, mode="sleep")
    notes = [json.loads(l) for l in open(os.path.join(w.tmp, f"log{w.n}"))] if os.path.exists(os.path.join(w.tmp, f"log{w.n}")) else []
    check("OC7", "office_convert: SIGTERM while __office-convert runs reaches it; exit 143",
          rc == 143 and any(n.get("signal") == 15 for n in notes), (rc, notes, so[-200:]))
    rc, so, se, calls = w.run(oc, [book, os.path.join(w.tmp, "t.pdf")], mode="touch")
    check("OC4", "office_convert: Ubuntu Touch refusal passed through, no LibreOffice started", rc == 1 and jload(so).get("cause") == "not_on_this_platform"
          and not os.path.exists(w.soffice_log), so)


def renderer_tests(w):
    rpp = os.path.join(SKILLS, "pdf", "render_pdf_pages.py")
    out = os.path.join(w.tmp, "pages")
    rc, so, se, _ = w.run(rpp, [w.pdf, "--out-dir", out], env_extra={"NO_PDFIUM": "1"})
    check("RR1", "bridge interval: no pypdfium2 → the 'still being set up' line, exit 1, no traceback",
          rc == 1 and "briglia-toolchain wait python" in se and "Traceback" not in se and se.strip().count("\n") == 0, se)
    audit = os.path.join(SKILLS, "pdf", "audit_pdf.py")
    rc, so, se, _ = w.run(audit, [w.pdf], env_extra={"NO_PDFIUM": "1"})
    check("RR2", "audit in the bridge interval says the same", rc == 1 and "briglia-toolchain wait python" in se and "Traceback" not in se, se)


NORMALIZE = r'''
import sys
sys.path.insert(0, sys.argv[1])
import audit_pdf
print(repr(audit_pdf.normalize("Ligature \ufb01 Café — 42, ÉTÉ!")))
'''


def upgrade_fixture_tests(w):
    """An earlier release's Python environment (a real venv without pypdfium2,
    as the legacy venv of v0.2.72 is) serving the scripts while the python
    pack installs (§33.5 item 7)."""
    old = os.path.join(w.tmp, "legacy-venv")
    p = subprocess.run([w.py, "-m", "venv", "--without-pip", old], capture_output=True, text=True)
    py = os.path.join(old, "bin", "python3")
    if p.returncode != 0 or not os.path.exists(py):
        check("SETUP-RR4", "a legacy-style venv", False, p.stderr[-300:])
        return
    for script, args in ((os.path.join(SKILLS, "pdf", "render_pdf_pages.py"), [w.pdf, "--out-dir", os.path.join(w.tmp, "lv")]),
                         (os.path.join(SKILLS, "pdf", "audit_pdf.py"), [w.pdf]),
                         (os.path.join(SKILLS, "docx", "render_doc_pages.py"), [w.pdf, "--out-dir", os.path.join(w.tmp, "lv2")])):
        env = dict(os.environ, BRIGLIA_BIN=w.fake, FAKE_LOG=os.path.join(w.tmp, "lvlog"), FAKE_MODE="ok", FAKE_PDF=w.pdf, PATH="/usr/bin:/bin")
        r = subprocess.run([py, script] + args, capture_output=True, text=True, env=env, timeout=60)
        check(f"RR4-{os.path.basename(script)}", "an earlier release's venv: the 'still being set up' line, exit 1, no traceback",
              r.returncode == 1 and "briglia-toolchain wait python" in r.stderr and "Traceback" not in r.stderr, (r.returncode, r.stderr[-300:]))


LIMIT = r'''
import sys, json
sys.path.insert(0, sys.argv[1])
import audit_pdf
from pathlib import Path
class Peak(dict):
    peak = 0
    def __setitem__(self, k, v):
        super().__setitem__(k, v)
        Peak.peak = max(Peak.peak, len(self))
audit_pdf._entry_table = Peak
out = {}
for name in sys.argv[2:]:
    audit_pdf._MAX_ENTRIES = 1_000_000
    full = audit_pdf.pdf_version(Path(name))
    audit_pdf._MAX_ENTRIES = 3
    Peak.peak = 0
    small = audit_pdf.pdf_version(Path(name))
    out[name] = [full, small, Peak.peak]
print(json.dumps(out))
'''


def limit_tests(w):
    plain = os.path.join(w.tmp, "lim-plain.pdf")
    with open(plain, "wb") as f:
        f.write(fx.doc([(b"/MediaBox [0 0 612 792]", fx.boxes_content(fx.BOXES))], catalog_extra=b" /Version /2.0"))
    packed = os.path.join(w.tmp, "lim-packed.pdf")
    with open(packed, "wb") as f:
        f.write(fx.compressed_root_pdf())
    p = subprocess.run([w.py, "-c", LIMIT, os.path.join(SKILLS, "pdf"), plain, packed], capture_output=True, text=True)
    got = json.loads(p.stdout) if p.returncode == 0 else {}
    check("RR5", "cross-reference entry limit (3 here): never more than 3 entries held, the reader stops and the header's version stands (classic table and xref stream)",
          got.get(plain) == ["2.0", "1.7", 3] and got.get(packed) == ["2.0", "1.7", 3], (got, p.stderr[-300:]))
    # (the third value is the map's peak size: never above the limit, so nothing is allocated past it)


def normalize_tests(w):
    p = subprocess.run([w.py, "-c", NORMALIZE, os.path.join(SKILLS, "pdf")], capture_output=True, text=True)
    check("RR3", "audit's normalize is unchanged (§2.4): ligatures folded, accents dropped, [a-z0-9] kept",
          p.stdout.strip() == repr("ligature fi cafe 42 ete"), p.stdout + p.stderr)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--python", required=True)
    a = ap.parse_args()
    with tempfile.TemporaryDirectory(prefix="skills-scripts-") as tmp:
        w = World(a.python, tmp)
        render_pdf_tests(w)
        doc_tests(w)
        renderer_tests(w)
        normalize_tests(w)
        limit_tests(w)
        upgrade_fixture_tests(w)
    print(f"\n{TOTAL[0] - len(FAILS)}/{TOTAL[0]} skill-script checks passed")
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
