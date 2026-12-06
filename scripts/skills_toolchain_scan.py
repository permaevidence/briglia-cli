#!/usr/bin/env python3
"""No-build scanner for the skills on Briglia's toolchain (plan §33.1 item 2,
§33.8). Standard library only.

Checks:
  S1  no shipped file names PyMuPDF, fitz or WeasyPrint as something Briglia
      uses (exceptions: the `weasyprint` hint command and its selftest,
      comment lines, absence tests);
  S2  skill files: no brew/apt/apt-get, --break-system-packages,
      `python-env install`, skills_doctor, /Applications/, fitz, pymupdf;
      skill scripts: no shutil.which of an engine;
  S3  docx/pptx render_doc_pages.py byte-identical; the shared renderer block
      identical in the three render scripts; the conversion block identical
      in render_doc_pages.py (both) and xlsx/office_convert.py;
  S4  every bundled `requires:` is well formed, uses known IDs, and covers
      every tool the skill's scripts and text call (declared needs complete);
  S5  the one agent-shell environment builder applies the toolchain
      variables;
  S6  the legacy lock and the pack lock pin neither PyMuPDF nor WeasyPrint.
Usage: skills_toolchain_scan.py [--root DIR]   Exit 0 = clean.
"""
import argparse
import os
import re
import sys

VOCAB = {"python", "fonts", "ffmpeg", "ripgrep", "pandoc", "chromium", "chrome-headless-shell", "libreoffice"}
CANON = {"chromium": "chrome-headless-shell"}

problems = []


def bad(code, msg):
    problems.append(f"{code}: {msg}")


def read(p):
    with open(p, encoding="utf-8", errors="replace") as f:
        return f.read()


def block(text, begin, end):
    a, b = text.find(begin), text.find(end)
    return text[a:b + len(end)] if a >= 0 and b > a else None


def parse_requires(text):
    m = re.search(r"(?m)^requires:(.*)$", text.split("\n---", 1)[0] if text.startswith("---") else "")
    if not m:
        return None, "no requires: line"
    raw = m.group(1).strip()
    if not (raw.startswith("[") and raw.endswith("]")):
        return None, f"not an inline list: {raw}"
    items, seen = [], set()
    inner = raw[1:-1].strip()
    for tok in ([t.strip() for t in inner.split(",")] if inner else []):
        mm = re.fullmatch(r"([a-z0-9-]+)(@(render|onuse))?", tok)
        if not mm:
            return None, f"bad item {tok!r}"
        key = CANON.get(mm.group(1), mm.group(1))
        if key in seen:
            return None, f"duplicate {key}"
        if mm.group(1) not in VOCAB:
            return None, f"unknown id {mm.group(1)}"
        seen.add(key)
        items.append(key)
    return set(items), None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    root = ap.parse_args().root
    src = os.path.join(root, "TelegramConcierge")
    skills = os.path.join(src, "Resources", "BundledSkills")

    # S1
    allowed_files = {os.path.join("Services", "ToolPacks", "PackLaunchers.swift"),
                     os.path.join("CLI", "PacksSelftest+M1cPins.swift")}
    word = re.compile(r"(?i)\b(pymupdf|weasyprint|fitz)\b")
    for base, dirs, files in os.walk(src):
        for name in files:
            if not name.endswith((".swift", ".py", ".md", ".in", ".lock", ".js", ".json", ".html", ".txt", ".sh")):
                continue
            path = os.path.join(base, name)
            rel = os.path.relpath(path, src)
            if rel in allowed_files:
                continue
            for i, line in enumerate(read(path).splitlines(), 1):
                if word.search(line) and not line.lstrip().startswith(("#", "//", "///")):
                    bad("S1", f"{rel}:{i}: {line.strip()[:120]}")
    for lock in (os.path.join(src, "Resources", "PythonEnv", "requirements.lock"),
                 *[os.path.join(root, "packs", "python", f) for f in os.listdir(os.path.join(root, "packs", "python")) if f.endswith(".lock")]):
        if re.search(r"(?mi)^(pymupdf|weasyprint|pymupdf-layout|pymupdf4llm)==", read(lock)):
            bad("S6", f"{os.path.relpath(lock, root)} pins PyMuPDF or WeasyPrint")

    # S2
    banned = [(r"\bbrew\b", "brew"), (r"\bapt(-get)?\b", "apt"), (r"--break-system-packages", "--break-system-packages"),
              (r"python-env install", "python-env install"), (r"skills_doctor", "skills_doctor"), (r"/Applications/", "/Applications/"),
              (r"(?i)\bfitz\b|pymupdf", "PyMuPDF")]
    engines = r"shutil\.which\(\s*['\"](soffice|libreoffice|chrome|chromium|chromium-browser|google-chrome|pdftoppm|pdftotext|pdfinfo|weasyprint)['\"]"
    for base, dirs, files in os.walk(skills):
        for name in files:
            path = os.path.join(base, name)
            rel = os.path.relpath(path, skills)
            text = read(path)
            for pat, label in banned:
                for m in re.finditer(pat, text):
                    line = text[:m.start()].count("\n") + 1
                    bad("S2", f"{rel}:{line}: {label}")
            if name.endswith(".py") and re.search(engines, text):
                bad("S2", f"{rel}: looks up an engine with shutil.which")
            if name == "skills_doctor.py":
                bad("S2", f"{rel}: skills_doctor.py is still shipped")

    # S3
    d = read(os.path.join(skills, "docx", "render_doc_pages.py"))
    p = read(os.path.join(skills, "pptx", "render_doc_pages.py"))
    if d != p:
        bad("S3", "docx/ and pptx/render_doc_pages.py differ")
    rb = ("# --- BEGIN briglia page renderer", "# --- END briglia page renderer ---")
    cb = ("# --- BEGIN briglia office conversion", "# --- END briglia office conversion ---")
    pdfp = read(os.path.join(skills, "pdf", "render_pdf_pages.py"))
    oc = read(os.path.join(skills, "xlsx", "office_convert.py"))
    blocks = {block(t, *rb) for t in (pdfp, d)}
    if None in blocks or len(blocks) != 1:
        bad("S3", "the page renderer block differs (or is missing) between pdf/render_pdf_pages.py and render_doc_pages.py")
    cblocks = {block(t, *cb) for t in (d, oc)}
    if None in cblocks or len(cblocks) != 1:
        bad("S3", "the office conversion block differs (or is missing) between render_doc_pages.py and xlsx/office_convert.py")

    # S4: declared needs are complete.
    uses = [(r"__html-pdf|render_pdf\.py", "chrome-headless-shell"), (r"__office-convert|render_doc_pages\.py|office_convert\.py", "libreoffice"),
            (r"\bffmpeg\b|\bffprobe\b", "ffmpeg"), (r"\bpandoc\b", "pandoc"), (r"BRIGLIA_FONTS_DIR|font-family: Inter|\bInter\b", "fonts"),
            (r"briglia-python|^\s*import (PIL|pypdfium2|docx|pptx|openpyxl|formulas)|^from (PIL|pypdfium2|docx|pptx|openpyxl)", "python"),
            (r"\brg\b ", "ripgrep")]
    for skill in sorted(os.listdir(skills)):
        sd = os.path.join(skills, skill)
        md = os.path.join(sd, "SKILL.md")
        if not os.path.isfile(md):
            continue
        declared, err = parse_requires(read(md))
        if err:
            bad("S4", f"{skill}: requires: {err}")
            continue
        corpus = "\n".join(read(os.path.join(b, f)) for b, _, fs in os.walk(sd) for f in fs)
        corpus = "\n".join(l for l in corpus.splitlines() if not l.startswith("# --- "))  # the shared-block markers name files
        for pat, need in uses:
            if re.search(pat, corpus, re.M) and need not in declared:
                bad("S4", f"{skill}: uses {need} without declaring it")

    # S5
    bt = read(os.path.join(src, "Services", "BashTools.swift"))
    m = re.search(r'env\["BRIGLIA_PATH_FRONT"\][\s\S]{0,800}?process\.environment = env', bt)
    if not m or "BashTools.applyToolchainEnv(&env)" not in m.group(0):
        bad("S5", "the agent-shell environment builder does not apply the toolchain variables")
    if bt.count('env["BRIGLIA_PATH_FRONT"]') != 1:
        bad("S5", "more than one agent-shell environment builder")

    for line in problems:
        print("✖ " + line)
    print(f"skills toolchain scan: {'clean' if not problems else f'{len(problems)} problem(s)'}")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
