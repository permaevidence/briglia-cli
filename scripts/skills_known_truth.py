#!/usr/bin/env python3
"""Known-truth checks of the bundled skills' scripts (toolchain plan §8.1 item 1,
§8.3, §33.8). The fixtures' answers are known by construction; the scripts are
run exactly as the agent runs them.

Groups (each needs its engine; an unavailable engine makes the group SKIPPED,
never passed):
  pdf     render_pdf_pages.py and audit_pdf.py on hand-written PDFs (needs only
          the python pack: --python)
  html    render_pdf.py through `__html-pdf` (--briglia with a ready
          chrome-headless-shell in its store)
  office  render_doc_pages.py and office_convert.py through `__office-convert`
          (--briglia with LibreOffice available to it)
  pandoc  pandoc from PATH (Briglia's launcher)
  media   probe_video.py, drawtext and subtitles with Briglia's fonts
          (--ffmpeg/--ffprobe, --fonts-dir)

Usage:
  skills_known_truth.py --python PY [--briglia BIN] [--groups pdf,html,office,pandoc,media]
                        [--require GROUPS] [--ffmpeg F --ffprobe P] [--fonts-dir D] [--work DIR] [--json OUT]
Exit 0 when nothing failed and every --require group ran; 1 otherwise.
"""
import argparse
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SKILLS = os.path.join(ROOT, "TelegramConcierge", "Resources", "BundledSkills")
sys.path.insert(0, HERE)
import skills_pdf_fixtures as fx  # noqa: E402

results = []  # (group, id, ok, detail)


def check(group, cid, ok, detail=""):
    results.append((group, cid, bool(ok), str(detail)[:400]))
    print(("✔ " if ok else "✖ ") + f"[{group}] {cid}" + ("" if ok else f" — {str(detail)[:400]}"))


def run(cmd, env=None, timeout=300, cwd=None):
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout, cwd=cwd)
    return p.returncode, p.stdout, p.stderr


# ---------- colour difference (CIEDE2000, §8.3: known-colour patches ΔE ≤ 3)

def _lab(rgb):
    def lin(c):
        c /= 255.0
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    r, g, b = (lin(v) for v in rgb)
    x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
    y = (0.2126 * r + 0.7152 * g + 0.0722 * b)
    z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
    f = lambda t: t ** (1 / 3) if t > 216 / 24389 else (24389 / 27 * t + 16) / 116
    return 116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z))


def delta_e2000(c1, c2):
    L1, a1, b1 = _lab(c1)
    L2, a2, b2 = _lab(c2)
    C1, C2 = math.hypot(a1, b1), math.hypot(a2, b2)
    Cm = (C1 + C2) / 2
    G = 0.5 * (1 - math.sqrt(Cm ** 7 / (Cm ** 7 + 25 ** 7)))
    a1p, a2p = (1 + G) * a1, (1 + G) * a2
    C1p, C2p = math.hypot(a1p, b1), math.hypot(a2p, b2)
    h1p = math.degrees(math.atan2(b1, a1p)) % 360
    h2p = math.degrees(math.atan2(b2, a2p)) % 360
    dLp, dCp = L2 - L1, C2p - C1p
    dhp = 0 if C1p * C2p == 0 else (h2p - h1p if abs(h2p - h1p) <= 180 else h2p - h1p - 360 if h2p > h1p else h2p - h1p + 360)
    dHp = 2 * math.sqrt(C1p * C2p) * math.sin(math.radians(dhp / 2))
    Lpm, Cpm = (L1 + L2) / 2, (C1p + C2p) / 2
    hpm = h1p + h2p if C1p * C2p == 0 else ((h1p + h2p) / 2 if abs(h1p - h2p) <= 180 else (h1p + h2p + 360) / 2 if h1p + h2p < 360 else (h1p + h2p - 360) / 2)
    T = 1 - 0.17 * math.cos(math.radians(hpm - 30)) + 0.24 * math.cos(math.radians(2 * hpm)) + 0.32 * math.cos(math.radians(3 * hpm + 6)) - 0.20 * math.cos(math.radians(4 * hpm - 63))
    Sl = 1 + 0.015 * (Lpm - 50) ** 2 / math.sqrt(20 + (Lpm - 50) ** 2)
    Sc, Sh = 1 + 0.045 * Cpm, 1 + 0.015 * Cpm * T
    Rt = -2 * math.sqrt(Cpm ** 7 / (Cpm ** 7 + 25 ** 7)) * math.sin(math.radians(60 * math.exp(-(((hpm - 275) / 25) ** 2))))
    return math.sqrt((dLp / Sl) ** 2 + (dCp / Sc) ** 2 + (dHp / Sh) ** 2 + Rt * (dCp / Sc) * (dHp / Sh))


# ---------- helpers run in the python pack (PIL, pypdfium2)

PIXELS = r'''
import json, sys
from PIL import Image
img = Image.open(sys.argv[1]).convert("RGB")
pts = json.loads(sys.argv[2])
out = {"size": list(img.size), "pixels": [list(img.getpixel((x, y))) for x, y in pts]}
if len(sys.argv) > 3 and sys.argv[3]:
    x0, y0, x1, y1 = json.loads(sys.argv[3])
    out["blue"] = sum(1 for x in range(x0, x1) for y in range(y0, y1) if (lambda p: p[2] > 150 and p[0] < 120 and p[1] < 120)(img.getpixel((x, y))))
g = img.convert("L").point(lambda v: 255 if v < 200 else 0)
out["ink"] = list(g.getbbox()) if g.getbbox() else None
print(json.dumps(out))
'''

PAGE_TEXT = r'''
import json, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import audit_pdf
doc = audit_pdf.open_pdf(Path(sys.argv[2]))
print(json.dumps([audit_pdf.page_text(doc, 0)]))
'''


def pdf_group(a, work):
    g = "pdf"
    fix = os.path.join(work, "pdf-fixtures")
    os.makedirs(fix, exist_ok=True)
    pages_script = os.path.join(SKILLS, "pdf", "render_pdf_pages.py")
    audit_script = os.path.join(SKILLS, "pdf", "audit_pdf.py")
    for name, data, truth in fx.fixtures():
        path = os.path.join(fix, name)
        with open(path, "wb") as f:
            f.write(data)
        out = os.path.join(work, "pdf-out", name[:-4])
        os.makedirs(out, exist_ok=True)
        dpi = 150
        args = [a.python, pages_script, path, "--out-dir", out, "--dpi", str(dpi)]
        if truth["pages"] > 1:
            args += ["--first-page", "1", "--last-page", "1"]
        rc, so, se = run(args)
        if not truth["opens"]:
            check(g, f"{name}: refused with one error line, exit 1, no traceback",
                  rc == 1 and se.strip().count("\n") == 0 and se.startswith("error: ") and "Traceback" not in se, (rc, se))
            rc2, so2, se2 = run([a.python, audit_script, path])
            check(g, f"{name}: audit refused the same way", rc2 == 1 and se2.startswith("error: ") and "Traceback" not in se2, (rc2, se2))
            continue
        width = len(str(truth["pages"]))
        png = os.path.join(out, f"page-{1:0{width}d}.png")
        check(g, f"{name}: rendered, exit 0", rc == 0 and os.path.isfile(png), (rc, se, os.listdir(out)))
        if rc != 0 or not os.path.isfile(png):
            continue
        x0, y0 = truth["mediabox"][0], truth["mediabox"][1]
        H = truth["size_150"][1]
        pts = []
        for (x, y, w, h, rgb) in truth.get("boxes", []):
            cx, cy = x + w / 2, y + h / 2
            pts.append((int((cx - x0) * dpi / 72), int(H - (cy - y0) * dpi / 72)))
        form = truth.get("form_pixels")
        extra = [""]
        if form:
            fx0, fy0, fx1, fy1 = form
            extra = [json.dumps([int(fx0 * dpi / 72), int(H - fy1 * dpi / 72), int(fx1 * dpi / 72), int(H - fy0 * dpi / 72)])]
        rc, so, se = run([a.python, "-c", PIXELS, png, json.dumps(pts)] + extra)
        info = json.loads(so) if rc == 0 else {"size": None, "pixels": []}
        check(g, f"{name}: exact pixel size {truth['size_150']}", tuple(info["size"] or ()) == tuple(truth["size_150"]), info["size"])
        for (box, px) in zip(truth.get("boxes", []), info["pixels"]):
            d = delta_e2000(box[4], px)
            check(g, f"{name}: box {box[4]} at its known place (ΔE2000 {d:.2f} ≤ 3)", d <= 3, px)
        if form:
            check(g, f"{name}: the form value is drawn (forms initialised)", info.get("blue", 0) > 300, info.get("blue"))
        if truth.get("ink"):
            ix0, iy0, ix1, iy1 = truth["ink"]
            want = (round((ix0 - x0) * dpi / 72), round(H - (iy1 - y0) * dpi / 72), round((ix1 - x0) * dpi / 72), round(H - (iy0 - y0) * dpi / 72))
            got = info.get("ink") or (0, 0, 0, 0)
            inter = max(0, min(want[2], got[2]) - max(want[0], got[0])) * max(0, min(want[3], got[3]) - max(want[1], got[1]))
            union = (want[2] - want[0]) * (want[3] - want[1]) + (got[2] - got[0]) * (got[3] - got[1]) - inter
            iou = inter / union if union else 0
            check(g, f"{name}: ink bounding box IoU {iou:.3f} ≥ 0.95", iou >= 0.95, (want, got))
        rc, so, se = run([a.python, audit_script, path])
        try:
            rep = json.loads(so)
        except ValueError:
            rep = None
        # The audit's own checks count only on a report the audit produced
        # (a crash must not pass as a wrong value).
        if rc != 0 or not isinstance(rep, dict) or "pages" not in rep:
            check(g, f"{name}: audit ran and produced its report", False, (rc, so[-200:], se[-300:]))
        else:
            check(g, f"{name}: audit page count {truth['pages']}", rep.get("pages") == truth["pages"], rep.get("pages"))
            check(g, f"{name}: audit page size '{truth['page_size']}' (pdfinfo's string)", rep.get("page_size") == truth["page_size"], rep.get("page_size"))
            check(g, f"{name}: audit pdf_version {truth['pdf_version']}", rep.get("pdf_version") == truth["pdf_version"], rep.get("pdf_version"))
            if "chars" in truth:
                got = [p["text_chars"] for p in rep.get("per_page_text_chars", [])]
                check(g, f"{name}: audit text characters {truth['chars']}", got[:1] == [truth["chars"]], got)
        if truth.get("text") or truth.get("letters"):
            rc, so, se = run([a.python, "-c", PAGE_TEXT, os.path.join(SKILLS, "pdf"), path])
            text = json.loads(so)[0] if rc == 0 else ""
            for s in truth.get("text", []):
                check(g, f"{name}: sentinel {s!r} extracted", s in text, repr(text[:120]))
            for ch in truth.get("letters", []):
                check(g, f"{name}: letter {ch!r} extracted", ch in text, repr(text[:120]))
    # Page subsets keep pdftoppm's padding from the document's page count.
    sub = os.path.join(work, "pdf-out", "subset")
    os.makedirs(sub, exist_ok=True)
    rc, so, se = run([a.python, pages_script, os.path.join(fix, "k11_twelve_pages.pdf"), "--out-dir", sub, "--first-page", "3", "--last-page", "4", "--dpi", "36"])
    check(g, "subset 3–4 of 12 → page-03.png, page-04.png", rc == 0 and sorted(os.listdir(sub)) == ["page-03.png", "page-04.png"], sorted(os.listdir(sub)))
    # Page identity: page n's square sits at x = 40·n pt (rendered at 36 dpi: px = pt / 2).
    for n in (3, 4):
        f = os.path.join(sub, f"page-{n:02d}.png")
        if os.path.isfile(f):
            pts = [(40 * k // 2 + 5, (792 - 710) // 2) for k in (3, 4)]
            rc2, so2, se2 = run([a.python, "-c", PIXELS, f, json.dumps(pts)])
            px = json.loads(so2)["pixels"] if rc2 == 0 else [[255] * 3] * 2
            dark = [sum(p) < 150 for p in px]
            check(g, f"page identity: page-{n:02d}.png is page {n}", dark == [n == 3, n == 4], px)
    big = os.path.join(work, "pdf-out", "last")
    os.makedirs(big, exist_ok=True)
    rc, so, se = run([a.python, pages_script, os.path.join(fix, "k12_300_pages.pdf"), "--out-dir", big, "--first-page", "300", "--dpi", "24"])
    check(g, "the last page of 300 → page-300.png", rc == 0 and os.listdir(big) == ["page-300.png"], os.listdir(big))
    sheet = os.path.join(work, "pdf-out", "sheet")
    os.makedirs(sheet, exist_ok=True)
    rc, so, se = run([a.python, pages_script, os.path.join(fix, "k11_twelve_pages.pdf"), "--out-dir", sheet, "--dpi", "24", "--sheet", "4"])
    check(g, "contact sheet of 12 pages (4x3)", rc == 0 and "4x3" in so and os.path.isfile(os.path.join(sheet, "contact_sheet.png")), so[-200:])
    # Text completeness against an HTML source.
    src = os.path.join(work, "pdf-src.html")
    with open(src, "w") as f:
        f.write("<html><body><p>SENTINEL 7731</p></body></html>")
    rc, so, se = run([a.python, audit_script, os.path.join(fix, "k01_plain.pdf"), "--source", src, "--chunk-words", "2"])
    rep = json.loads(so) if rc == 0 else {}
    check(g, "completeness: the sentinel source is fully present", rep.get("completeness", {}).get("coverage") == 1.0, rep.get("completeness"))
    with open(src, "w") as f:
        f.write("<html><body><p>SENTINEL 7731 missing words here</p></body></html>")
    rc, so, se = run([a.python, audit_script, os.path.join(fix, "k01_plain.pdf"), "--source", src, "--chunk-words", "2"])
    rep = json.loads(so) if rc == 0 else {}
    check(g, "completeness: absent words are reported missing", rep.get("completeness", {}).get("chunks_missing", 0) >= 1, rep.get("completeness"))


# ---------- html (Briglia's __html-pdf)

HTML_COUNTERS = """<!doctype html><html><head><meta charset="utf-8"><style>
@page { size: A4; margin: 2cm; @bottom-right { content: "Page " counter(page) " of " counter(pages); font-family: Inter; } }
body { font-family: Inter; font-size: 12pt; } .b { page-break-after: always; }
</style></head><body><p class="b">FIRSTPAGE SENTINEL</p><p>SECONDPAGE SENTINEL</p></body></html>"""

CLIP_CASES = {
    "c0_control": ("<p>alpha bravo charlie delta echo foxtrot golf hotel</p>", False),
    "c1_overflow_hidden": ("<div style='height:20pt;overflow:hidden'><p>visible line</p><p>alpha bravo charlie delta echo foxtrot golf hotel</p></div>", True),
    "c2_nowrap_clip": ("<div style='width:60pt;white-space:nowrap;overflow:hidden'>visible alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima</div>", True),
    "c3_offpage": ("<p>visible line</p><p style='position:absolute;left:-2000pt'>alpha bravo charlie delta echo foxtrot golf hotel</p>", True),
    "c4_hidden": ("<p>visible line</p><p style='visibility:hidden'>alpha bravo charlie delta echo foxtrot golf hotel</p>", True),
    "c5_fixed_slide": ("<div style='width:200pt;height:40pt;overflow:hidden;font-size:30pt'>visible alpha bravo charlie delta echo foxtrot golf hotel india juliet</div>", True),
}


def html_group(a, work, env):
    g = "html"
    rp = os.path.join(SKILLS, "pdf", "render_pdf.py")
    d = os.path.join(work, "html")
    os.makedirs(d, exist_ok=True)

    def render(name, html, out=None, extra=()):
        src = os.path.join(d, name + ".html")
        with open(src, "w", encoding="utf-8") as f:
            f.write(html)
        out = out or os.path.join(d, name + ".pdf")
        rc, so, se = run([a.python, rp, src, out] + list(extra), env=env, timeout=400)
        try:
            ans = json.loads(so)
        except ValueError:
            ans = {"raw": so[-300:], "stderr": se[-300:]}
        return rc, ans, src, out

    rc, ans, src, out = render("counters", HTML_COUNTERS)
    if rc != 0 and ans.get("error") in ("engine_installing", "render_isolation_unavailable", "missing_system_libraries", "briglia_not_found", "assistant_not_running"):
        check(g, "SKIPPED: the engine is not available here", False, ans)
        return "skipped"
    check(g, "two-page document printed with Briglia's engine", rc == 0 and ans.get("ok") and ans.get("pdf") == out, ans)
    if rc == 0:
        rc2, so, se = run([a.python, "-c", PAGE_TEXT.replace("doc, 0", "doc, int(sys.argv[3])"), os.path.join(SKILLS, "pdf"), out, "1"])
        t2 = json.loads(so)[0] if rc2 == 0 else ""
        rc1, so, se = run([a.python, "-c", PAGE_TEXT, os.path.join(SKILLS, "pdf"), out])
        t1 = json.loads(so)[0] if rc1 == 0 else ""
        check(g, "margin-box counters: 'Page 1 of 2' and 'Page 2 of 2'", "Page 1 of 2" in t1 and "Page 2 of 2" in t2, (t1[-60:], t2[-60:]))
        raw = open(out, "rb").read()
        check(g, "font-family Inter is embedded (/BaseFont …+Inter)", b"Inter" in raw and b"/BaseFont" in raw)
        check(g, "engine and version reported", ans.get("engine") in ("chrome-headless-shell", "webkit") and ans.get("engine_version"), ans)
        before = os.stat(out).st_mtime_ns
        rc3, ans3, _, _ = render("counters", HTML_COUNTERS, out=out)
        check(g, "an existing output is replaced (published path reported)", rc3 == 0 and ans3.get("pdf") == out and os.stat(out).st_mtime_ns != before, ans3)
        left = [n for n in os.listdir(d) if n.startswith(".briglia-render-")]
        check(g, "no temporary file left next to the output", not left, left)
    rc, ans, _, out = render("remote", "<!doctype html><meta charset='utf-8'><img src='https://example.invalid/logo.png'><p>REMOTE TEST</p>")
    check(g, "remote references listed (remote_resources_not_loaded)", ans.get("remote_resources_not_loaded") == ["https://example.invalid/logo.png"], ans)
    audit = os.path.join(SKILLS, "pdf", "audit_pdf.py")
    for cid, (body, clipped) in CLIP_CASES.items():
        rc, ans, src, out = render(cid, "<!doctype html><html><head><meta charset='utf-8'></head><body style='font-family:Inter'>" + body + "</body></html>")
        if rc != 0:
            check(g, f"{cid}: printed", False, ans)
            continue
        rc, so, se = run([a.python, audit, out, "--source", src, "--chunk-words", "2"])
        rep = json.loads(so) if rc == 0 else {}
        missing = rep.get("completeness", {}).get("chunks_missing", -1)
        check(g, f"{cid}: audit {'reports clipped text' if clipped else 'reports nothing missing'}",
              (missing > 0) if clipped else (missing == 0), rep.get("completeness"))
    return "ran"


# ---------- office (__office-convert)

MAKE_OFFICE = r'''
import sys
from pathlib import Path
d = Path(sys.argv[1])
import docx, openpyxl, pptx
doc = docx.Document(); doc.add_heading("DOCXSENTINEL heading", 1); doc.add_paragraph("DOCXSENTINEL body text 7731"); doc.save(d / "t.docx")
wb = openpyxl.Workbook(); ws = wb.active; ws["A1"] = "XLSXSENTINEL"; ws["A2"] = 20; ws["A3"] = 22; ws["A4"] = "=A2+A3"; wb.save(d / "t.xlsx")
p = pptx.Presentation(); s = p.slides.add_slide(p.slide_layouts[1]); s.shapes.title.text = "PPTXSENTINEL title"; s.placeholders[1].text = "PPTXSENTINEL body"; p.save(d / "t.pptx")
'''

READ_XLSX = r'''
import sys, openpyxl
wb = openpyxl.load_workbook(sys.argv[1], data_only=True)
print(wb.active["A4"].value)
'''


def office_group(a, work, env):
    g = "office"
    rc, so, se = run([a.briglia, "__office-convert", "--help"], env=env)
    if rc != 0:
        check(g, "SKIPPED: this Briglia has no __office-convert (M5b not merged)", False, se[-200:])
        return "skipped"
    d = os.path.join(work, "office")
    os.makedirs(d, exist_ok=True)
    rc, so, se = run([a.python, "-c", MAKE_OFFICE, d])
    check(g, "fixtures made by the python pack (python-docx, openpyxl, python-pptx)", rc == 0, se[-300:])
    for skill, name, sentinel in (("docx", "t.docx", "DOCXSENTINEL"), ("pptx", "t.pptx", "PPTXSENTINEL")):
        out = os.path.join(d, f"{name}-pages")
        rc, so, se = run([a.python, os.path.join(SKILLS, skill, "render_doc_pages.py"), os.path.join(d, name), "--out-dir", out, "--keep-pdf"], env=env, timeout=400)
        pngs = sorted(n for n in os.listdir(out) if n.startswith("page-")) if os.path.isdir(out) else []
        check(g, f"{skill}: converted and rendered (≥ 1 page)", rc == 0 and pngs, (rc, so[-300:], se[-300:]))
        pdf = os.path.join(out, name.rsplit(".", 1)[0] + ".pdf")
        if os.path.isfile(pdf):
            rc, so, se = run([a.python, "-c", PAGE_TEXT, os.path.join(SKILLS, "pdf"), pdf])
            text = json.loads(so)[0] if rc == 0 else ""
            check(g, f"{skill}: the sentinel is in the converted text", sentinel in text, text[:200])
    oc = os.path.join(SKILLS, "xlsx", "office_convert.py")
    rc, so, se = run([a.python, oc, os.path.join(d, "t.xlsx"), os.path.join(d, "t.pdf")], env=env, timeout=400)
    check(g, "xlsx: PDF view", rc == 0 and os.path.isfile(os.path.join(d, "t.pdf")), so[-300:])
    rc, so, se = run([a.python, oc, os.path.join(d, "t.xlsx"), os.path.join(d, "recalc.xlsx"), "--to", "xlsx"], env=env, timeout=400)
    rc2, so2, se2 = run([a.python, "-c", READ_XLSX, os.path.join(d, "recalc.xlsx")])
    check(g, "xlsx: headless recalculation computes =A2+A3 = 42", rc == 0 and so2.strip() in ("42", "42.0"), (so[-200:], so2, se2[-200:]))
    rc, so, se = run([a.python, oc, os.path.join(d, "t.xlsx"), os.path.join(d, "t.pdf")], env=env)
    check(g, "an existing output is refused, never replaced", rc != 0 and "bad_request" in so, so[-200:])
    return "ran"


# ---------- pandoc

def pandoc_group(a, work, env):
    g = "pandoc"
    pandoc = shutil.which("pandoc", path=env.get("PATH"))
    if not pandoc:
        check(g, "SKIPPED: no pandoc on PATH", False)
        return "skipped"
    d = os.path.join(work, "pandoc")
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "in.md"), "w") as f:
        f.write("# PANDOCSENTINEL\n\nBody 7731.\n")
    rc, so, se = run([pandoc, os.path.join(d, "in.md"), "-o", os.path.join(d, "out.docx")], env=env)
    rc2, so2, se2 = run([a.python, "-c", "import sys,docx;print('\\n'.join(p.text for p in docx.Document(sys.argv[1]).paragraphs))", os.path.join(d, "out.docx")])
    check(g, "Markdown → DOCX with the heading and body", rc == 0 and "PANDOCSENTINEL" in so2 and "Body 7731." in so2, (se[-200:], so2))
    return "ran"


# ---------- media

def media_group(a, work, env):
    g = "media"
    if not (a.ffmpeg and a.ffprobe and os.path.isfile(a.ffmpeg) and a.fonts_dir and os.path.isdir(a.fonts_dir)):
        check(g, "SKIPPED: the media group needs --ffmpeg, --ffprobe and --fonts-dir", False)
        return "skipped"
    d = os.path.join(work, "media")
    os.makedirs(d, exist_ok=True)
    clip = os.path.join(d, "clip.mp4")
    rc, so, se = run([a.ffmpeg, "-y", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=2",
                      "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2", "-ac", "2",
                      "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest", clip], env=env)
    check(g, "fixture clip made (lavfi test pattern + 440 Hz tone)", rc == 0, se[-200:])
    bin_dir = os.path.join(d, "bin")
    os.makedirs(bin_dir, exist_ok=True)
    for tool, path in (("ffmpeg", a.ffmpeg), ("ffprobe", a.ffprobe)):
        dst = os.path.join(bin_dir, tool)
        if not os.path.exists(dst):
            os.symlink(path, dst)
    menv = dict(env, PATH=bin_dir + os.pathsep + env.get("PATH", "/usr/bin:/bin"))
    if a.fonts_dir:
        menv["BRIGLIA_FONTS_DIR"] = a.fonts_dir
    probe = os.path.join(SKILLS, "video-edit", "probe_video.py")
    rc, so, se = run([a.python, probe, clip], env=menv)
    try:
        rep = json.loads(so)
    except ValueError:
        rep = {}
    dur = rep.get("duration_s")
    check(g, "probe: duration 2.000 s ± 30 ms", isinstance(dur, (int, float)) and abs(dur - 2.0) <= 0.03, rep)
    streams = rep.get("streams", [])
    v = next((s for s in streams if s.get("type") == "video"), {})
    au = next((s for s in streams if s.get("type") == "audio"), {})
    check(g, "probe: video h264 320x240 at 25 fps", (v.get("codec"), v.get("width"), v.get("height"), v.get("fps")) == ("h264", 320, 240, "25/1"), v)
    check(g, "probe: audio aac 48000 Hz, 2 channels", (au.get("codec"), str(au.get("sample_rate")), au.get("channels")) == ("aac", "48000", 2), au)
    rc, so, se = run([a.python, probe, clip, "--sheet", "2x2", "--out-dir", os.path.join(d, "qa")], env=menv)
    try:
        sheet = json.loads(so).get("contact_sheet", {})
    except ValueError:
        sheet = {}
    check(g, "probe: contact sheet written, labelled with Briglia's Inter",
          rc == 0 and "error" not in sheet and os.path.isfile(sheet.get("image", "")) and sheet.get("timestamps_burned_in") is True
          and sheet.get("label_font", "").startswith("Inter"), sheet or so[-300:])
    if a.fonts_dir:
        srt = os.path.join(d, "s.srt")
        with open(srt, "w") as f:
            f.write("1\n00:00:00,000 --> 00:00:02,000\nSUBTITLE SENTINEL\n")
        frame_sub, frame_plain = os.path.join(d, "sub.png"), os.path.join(d, "plain.png")
        vf = f"subtitles={srt}:fontsdir={a.fonts_dir}:force_style='FontName=Inter,FontSize=28'"
        rc, so, se = run([a.ffmpeg, "-y", "-v", "verbose", "-ss", "1", "-i", clip, "-vf", vf, "-frames:v", "1", frame_sub], env=menv)
        check(g, "libass selects Inter from Briglia's fonts folder (fontselect → Inter-Regular)",
              "-> Inter-Regular" in se, [l for l in se.splitlines() if "fontselect" in l][:3])
        rc2, so2, se2 = run([a.ffmpeg, "-y", "-v", "error", "-ss", "1", "-i", clip, "-frames:v", "1", frame_plain], env=menv)
        diff = r'''
import sys
from PIL import Image, ImageChops
a = Image.open(sys.argv[1]).convert("RGB"); b = Image.open(sys.argv[2]).convert("RGB")
d = ImageChops.difference(a, b).convert("L")
w, h = d.size
print(sum(1 for y in range(h // 2, h) for x in range(w) if d.getpixel((x, y)) > 64), sum(1 for y in range(0, h // 2) for x in range(w) if d.getpixel((x, y)) > 64))
'''
        rc3, so3, se3 = run([a.python, "-c", diff, frame_sub, frame_plain])
        low, high = (int(v) for v in so3.split()) if rc3 == 0 else (0, 0)
        check(g, "subtitles burned in with Briglia's fonts (pixels change in the lower half only)", rc == 0 and low > 200 and high < low / 10, (se[-200:], low, high))
        dt = os.path.join(d, "drawtext.png")
        rc, so, se = run([a.ffmpeg, "-y", "-v", "error", "-ss", "1", "-i", clip, "-vf",
                          f"drawtext=fontfile={a.fonts_dir}/Inter-Regular.ttf:text='DRAW 7731':fontsize=40:fontcolor=white:x=10:y=150",
                          "-frames:v", "1", dt], env=menv)
        rc4, so4, se4 = run([a.python, "-c", diff, dt, frame_plain])
        low4, high4 = (int(v) for v in so4.split()) if rc4 == 0 else (0, 0)
        check(g, "drawtext with $BRIGLIA_FONTS_DIR/Inter-Regular.ttf draws the text where asked (lower half only)",
              rc == 0 and low4 > 200 and high4 < low4 / 10, (se[-200:], low4, high4))
    return "ran"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--python", required=True)
    p.add_argument("--briglia")
    p.add_argument("--groups", default="pdf,html,office,pandoc,media")
    p.add_argument("--require", default="")
    p.add_argument("--ffmpeg")
    p.add_argument("--ffprobe")
    p.add_argument("--fonts-dir")
    p.add_argument("--work")
    p.add_argument("--json")
    a = p.parse_args()
    work = a.work or tempfile.mkdtemp(prefix="skills-known-truth-")
    os.makedirs(work, exist_ok=True)
    env = dict(os.environ)
    if a.briglia:
        env["BRIGLIA_BIN"] = a.briglia
    state = {}
    for group in [s for s in a.groups.split(",") if s]:
        print(f"\n— {group}")
        fn = {"pdf": lambda: pdf_group(a, work) or "ran", "html": lambda: html_group(a, work, env) if a.briglia else "skipped",
              "office": lambda: office_group(a, work, env) if a.briglia else "skipped",
              "pandoc": lambda: pandoc_group(a, work, env), "media": lambda: media_group(a, work, env)}[group]
        state[group] = fn()
        if state[group] == "skipped":
            # The skip line was recorded as a failure-free note: drop its ✖ from the counts.
            while results and results[-1][1].startswith("SKIPPED"):
                results.pop()
            print(f"  (group {group} SKIPPED: not passed)")
    failed = [r for r in results if not r[2]]
    missing = [g for g in a.require.split(",") if g and state.get(g) != "ran"]
    print(f"\n{len(results) - len(failed)}/{len(results)} known-truth checks passed; groups: "
          + ", ".join(f"{k} {v}" for k, v in state.items()) + (f"; REQUIRED BUT NOT RUN: {missing}" if missing else ""))
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"groups": state, "results": results}, f, indent=1)
    sys.exit(1 if failed or missing else 0)


if __name__ == "__main__":
    main()
