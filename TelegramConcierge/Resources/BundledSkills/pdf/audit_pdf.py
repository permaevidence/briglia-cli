#!/usr/bin/env python3
"""Audit a PDF programmatically before (not instead of) visual QA.

Emits a JSON report read with PDFium (pypdfium2, part of Briglia's Python;
run it with `briglia-python`). The fields keep Poppler's pdfinfo meaning:
- page count and page size(s)
- per-page extracted-text character counts
- pages flagged near-empty (accidental blanks; covers, dividers, and
  references pages are legitimately sparse — judge the flags)

With --source input.html it also runs a text-completeness check: every
chunk of consecutive words from the HTML's visible text must appear in
the PDF's extracted text. Missing chunks usually mean content was
silently clipped (overflow:hidden on fixed-size pages) or dropped by a
layout bug — failures that a low-DPI thumbnail can hide.

Usage:
  briglia-python audit_pdf.py output.pdf
  briglia-python audit_pdf.py output.pdf --source input.html
  briglia-python audit_pdf.py output.pdf --near-empty-chars 80 --chunk-words 10
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import unicodedata
from html.parser import HTMLParser
from pathlib import Path
from typing import List


class AuditError(Exception):
    pass


def open_pdf(pdf: Path):
    try:
        import pypdfium2 as pdfium
    except ImportError as error:
        raise AuditError(
            "pypdfium2 is not available in this Python. Run this script with briglia-python; if you did, "
            "Briglia's Python is still being set up: run `briglia-toolchain wait python`, then run this again."
        ) from error
    try:
        if pdf.stat().st_size == 0:
            raise AuditError(f"cannot open {pdf}: the file is empty")
        doc = pdfium.PdfDocument(str(pdf))
    except AuditError:
        raise
    except Exception as error:
        raise AuditError(f"cannot open {pdf}: {error}") from error
    try:
        doc.init_forms()  # form field values count as page text, as pdftotext shows them
    except Exception:
        pass
    return doc


def form_values(doc, page) -> str:
    """The values of the form fields on `page` (pdftotext prints them as page text)."""
    import ctypes
    import pypdfium2.raw as raw
    env = getattr(doc, "formenv", None)
    if env is None:
        return ""
    handle = getattr(env, "raw", env)
    values = []
    for i in range(raw.FPDFPage_GetAnnotCount(page.raw)):
        annot = raw.FPDFPage_GetAnnot(page.raw, i)
        if not annot:
            continue
        try:
            if raw.FPDFAnnot_GetSubtype(annot) != raw.FPDF_ANNOT_WIDGET:
                continue
            size = raw.FPDFAnnot_GetFormFieldValue(handle, annot, None, 0)
            if size > 2:
                buf = ctypes.create_string_buffer(size)
                raw.FPDFAnnot_GetFormFieldValue(handle, annot, ctypes.cast(buf, ctypes.POINTER(raw.FPDF_WCHAR)), size)
                values.append(buf.raw[: size - 2].decode("utf-16-le", errors="ignore"))
        finally:
            raw.FPDFPage_CloseAnnot(annot)
    return " ".join(v for v in values if v)


def pdf_version(pdf: Path) -> str | None:
    """The version pdfinfo reports: the header's ("%PDF-1.7"), raised by the
    document catalog's /Version when that is higher. The catalog is found in
    the file's plain objects (a catalog inside a compressed object stream is
    not seen; the header's version stands then)."""
    data = pdf.read_bytes()
    head = re.search(rb"%PDF-(\d+)\.(\d+)", data[:1024])
    best = (int(head.group(1)), int(head.group(2))) if head else None
    for match in re.finditer(rb"/Type\s*/Catalog\b", data):
        start = data.rfind(b"obj", 0, match.start())
        end = data.find(b"endobj", match.end())
        body = data[start if start >= 0 else match.start():end if end >= 0 else match.end() + 4096]
        for v in re.finditer(rb"/Version\s*/(\d+)\.(\d+)", body):
            found = (int(v.group(1)), int(v.group(2)))
            if best is None or found > best:
                best = found
    return f"{best[0]}.{best[1]}" if best else None


def page_size(doc) -> str | None:
    """pdfinfo's "Page size" of page 1: the CropBox in points (rotation not
    applied), %g-formatted, plus a standard-paper name within Poppler's
    tolerances."""
    if len(doc) == 0:
        return None
    page = doc[0]
    try:
        box = page.get_cropbox()
    finally:
        page.close()
    # Single-precision boxes: 4 decimals undo the noise, as pdfinfo's doubles would show them.
    w = round(float(box[2] - box[0]), 4)
    h = round(float(box[3] - box[1]), 4)
    text = "%g x %g pts" % (w, h)
    if (abs(w - 612) < 0.1 and abs(h - 792) < 0.1) or (abs(w - 792) < 0.1 and abs(h - 612) < 0.1):
        return text + " (letter)"
    h_iso = math.sqrt(math.sqrt(2.0)) * 7200 / 2.54
    w_iso = h_iso / math.sqrt(2.0)
    for i in range(7):
        if (abs(w - w_iso) < 1 and abs(h - h_iso) < 1) or (abs(w - h_iso) < 1 and abs(h - w_iso) < 1):
            return text + f" (A{i})"
        h_iso = w_iso
        w_iso = h_iso / math.sqrt(2.0)
    return text


def page_text(doc, index: int) -> str:
    page = doc[index]
    try:
        textpage = page.get_textpage()
        try:
            text = textpage.get_text_bounded()
        finally:
            textpage.close()
        fields = form_values(doc, page)
        return text + ("\n" + fields if fields else "")
    finally:
        page.close()


def normalize(text: str) -> str:
    # Fold ligatures/accents pdftotext may emit differently than the source,
    # then keep only lowercase alphanumerics and single spaces.
    text = unicodedata.normalize("NFKD", text)
    text = "".join(c for c in text if not unicodedata.combining(c))
    text = re.sub(r"[^a-z0-9]+", " ", text.lower())
    return re.sub(r"\s+", " ", text).strip()


class VisibleTextExtractor(HTMLParser):
    SKIP = {"script", "style", "head", "title", "noscript", "template"}

    def __init__(self) -> None:
        super().__init__()
        self.parts: List[str] = []
        self._skip_depth = 0

    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self._skip_depth += 1

    def handle_endtag(self, tag):
        if tag in self.SKIP and self._skip_depth > 0:
            self._skip_depth -= 1

    def handle_data(self, data):
        if self._skip_depth == 0:
            self.parts.append(data)


def html_visible_text(path: Path) -> str:
    parser = VisibleTextExtractor()
    parser.feed(path.read_text(encoding="utf-8", errors="replace"))
    return " ".join(parser.parts)


def completeness_check(doc, source: Path, page_count: int, chunk_words: int) -> dict:
    pdf_text = normalize(" ".join(page_text(doc, p) for p in range(page_count)))
    words = normalize(html_visible_text(source)).split()
    if not words:
        return {"error": "no visible text extracted from the HTML source"}

    chunks = [words[i:i + chunk_words] for i in range(0, len(words), chunk_words)]
    missing = []
    for index, chunk in enumerate(chunks):
        if " ".join(chunk) not in pdf_text:
            missing.append({
                "chunk_index": index,
                "approx_position": f"{index * chunk_words}/{len(words)} words in",
                "text": " ".join(chunk),
            })

    coverage = 1 - len(missing) / len(chunks)
    return {
        "source": str(source),
        "chunk_words": chunk_words,
        "chunks_total": len(chunks),
        "chunks_missing": len(missing),
        "coverage": round(coverage, 4),
        "missing": missing[:20],
        "missing_truncated": len(missing) > 20,
        "note": "Missing chunks = source text absent from the PDF (clipped, overflowed, or dropped). "
                "Isolated misses can be hyphenation/word-break artifacts — verify visually; "
                "clusters of consecutive misses are almost always real clipping.",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Audit a PDF: structure report + optional text-completeness check.")
    parser.add_argument("pdf", type=Path, help="PDF to audit")
    parser.add_argument("--source", type=Path, help="HTML source to check text completeness against")
    parser.add_argument("--near-empty-chars", type=int, default=120,
                        help="Flag pages with fewer extracted characters than this (default 120)")
    parser.add_argument("--chunk-words", type=int, default=8,
                        help="Words per completeness chunk (default 8)")
    args = parser.parse_args()

    pdf = args.pdf.expanduser().resolve()
    if not pdf.exists():
        print(f"error: PDF not found: {pdf}", file=sys.stderr)
        return 2
    try:
        doc = open_pdf(pdf)
    except AuditError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    page_count = len(doc)

    pages = []
    near_empty = []
    try:
        for page in range(1, page_count + 1):
            chars = len(normalize(page_text(doc, page - 1)))
            pages.append({"page": page, "text_chars": chars})
            if chars < args.near_empty_chars:
                near_empty.append(page)
        size = page_size(doc)
    except Exception as error:
        doc.close()
        print(f"error: cannot read {pdf}: {error}", file=sys.stderr)
        return 1

    report: dict = {
        "pdf": str(pdf),
        "pages": page_count,
        "page_size": size,
        "pdf_version": pdf_version(pdf),
        "per_page_text_chars": pages,
        "near_empty_pages": near_empty,
        "near_empty_note": "Below threshold of "
                           f"{args.near_empty_chars} chars. Covers, section dividers, references and "
                           "image-only pages are legitimately sparse — flag, don't auto-fail.",
    }

    if args.source:
        source = args.source.expanduser().resolve()
        if not source.exists():
            report["completeness"] = {"error": f"source not found: {source}"}
        else:
            report["completeness"] = completeness_check(doc, source, page_count, args.chunk_words)
    doc.close()

    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
