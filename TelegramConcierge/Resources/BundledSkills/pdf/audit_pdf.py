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
            # A hidden field is not on the page: its value is not page text.
            if raw.FPDFAnnot_GetFlags(annot) & (raw.FPDF_ANNOT_FLAG_HIDDEN | raw.FPDF_ANNOT_FLAG_NOVIEW | raw.FPDF_ANNOT_FLAG_INVISIBLE):
                continue
            size = raw.FPDFAnnot_GetFormFieldValue(handle, annot, None, 0)
            if size > 2:
                buf = ctypes.create_string_buffer(size)
                raw.FPDFAnnot_GetFormFieldValue(handle, annot, ctypes.cast(buf, ctypes.POINTER(raw.FPDF_WCHAR)), size)
                values.append(buf.raw[: size - 2].decode("utf-16-le", errors="ignore"))
        finally:
            raw.FPDFPage_CloseAnnot(annot)
    return " ".join(v for v in values if v)


_MAX_STREAM = 32 * 1024 * 1024
_MAX_SECTIONS = 256
_MAX_ENTRIES = 1_000_000
_MAX_OBJECT = 4 * 1024 * 1024
_entry_table = dict      # the cross-reference entry map (a test may count its peak size)


def _png_unpredict(data: bytes, columns: int) -> bytes:
    """PNG row predictors (/Predictor >= 10) of an xref stream."""
    out, prev, i, row = bytearray(), bytearray(columns), 0, columns + 1
    while i + row <= len(data):
        kind, line = data[i], bytearray(data[i + 1:i + row])
        for x in range(columns):
            left = line[x - 1] if x else 0
            up, upleft = prev[x], (prev[x - 1] if x else 0)
            if kind == 1:
                line[x] = (line[x] + left) & 255
            elif kind == 2:
                line[x] = (line[x] + up) & 255
            elif kind == 3:
                line[x] = (line[x] + ((left + up) >> 1)) & 255
            elif kind == 4:
                pa, pb, pc = abs(up - upleft), abs(left - upleft), abs(left + up - 2 * upleft)
                line[x] = (line[x] + (left if pa <= pb and pa <= pc else up if pb <= pc else upleft)) & 255
        out += line
        prev = line
        i += row
    return bytes(out)


def _stream_bytes(data: bytes, at: int) -> tuple:
    """(dictionary text, decoded stream bytes) of the stream object starting at `at`."""
    import zlib
    start = data.index(b"stream", at)
    head = data[at:start]
    body = data[start + 6:]
    body = body[2:] if body.startswith(b"\r\n") else body[1:]
    body = body[:body.index(b"endstream")]
    if b"/FlateDecode" in head:
        body = zlib.decompressobj().decompress(body, _MAX_STREAM)   # bounded: never more than this
    m = re.search(rb"/Predictor\s+(\d+)", head)
    if m and int(m.group(1)) >= 10:
        cols = re.search(rb"/Columns\s+(\d+)", head)
        columns = int(cols.group(1)) if cols else 1
        if not 1 <= columns <= 64:
            raise ValueError("unexpected predictor columns")
        body = _png_unpredict(body, columns)
    return head, body


def _active_root(data: bytes) -> bytes | None:
    """The body of the document catalog the newest trailer names, following
    /Prev sections and compressed object streams (newest definition wins)."""
    entries = _entry_table()
    root = None
    off = int(list(re.finditer(rb"startxref\s+(\d+)", data))[-1].group(1))
    seen = set()
    while off not in seen and len(seen) < _MAX_SECTIONS and 0 <= off < len(data):
        seen.add(off)
        if data[off:off + 4] == b"xref":
            t = data.index(b"trailer", off)
            for sub in re.finditer(rb"(\d+) (\d+)\s*[\r\n]+((?:\d{10} \d{5} [nf]\s*[\r\n]+)+)", data[off:t]):
                first = int(sub.group(1))
                for k, e in enumerate(re.finditer(rb"(\d{10}) \d{5} ([nf])", sub.group(3))):
                    if e.group(2) == b"n" and first + k not in entries:
                        if len(entries) >= _MAX_ENTRIES:
                            return None
                        entries[first + k] = ("plain", int(e.group(1)))
            trailer = data[t:data.find(b"startxref", t) if data.find(b"startxref", t) > 0 else t + 4096]
        else:
            head, body = _stream_bytes(data, off)
            w = [int(v) for v in re.search(rb"/W\s*\[\s*(\d+)\s+(\d+)\s+(\d+)\s*\]", head).groups()]
            if any(v > 8 for v in w) or sum(w) == 0:
                return None
            size = int(re.search(rb"/Size\s+(\d+)", head).group(1))
            idx = re.search(rb"/Index\s*\[([\d\s]+)\]", head)
            nums = [int(v) for v in idx.group(1).split()] if idx else [0, size]
            pos, step = 0, sum(w)
            rows = len(body) // step                    # never trust the declared counts beyond the data
            for j in range(0, len(nums) - 1, 2):
                for k in range(min(nums[j + 1], rows)):
                    if pos + step > len(body):
                        break
                    f = [int.from_bytes(body[pos + sum(w[:c]):pos + sum(w[:c + 1])], "big") if w[c] else (1 if c == 0 else 0) for c in range(3)]
                    pos += step
                    if f[0] in (1, 2) and nums[j] + k not in entries:
                        if len(entries) >= _MAX_ENTRIES:
                            return None
                        entries[nums[j] + k] = ("plain", f[1]) if f[0] == 1 else ("packed", f[1], f[2])
            trailer = head
        if root is None:
            m = re.search(rb"/Root\s+(\d+)\s+\d+\s+R", trailer)
            root = int(m.group(1)) if m else None
        prev = re.search(rb"/Prev\s+(\d+)", trailer)
        if not prev:
            break
        off = int(prev.group(1))
    where = entries.get(root)
    if where is None:
        return None
    if where[0] == "plain":
        # The tokenizer reads the dictionary to its own closing ">>" (an
        # "endobj" inside a comment or a string does not end it).
        return data[where[1]:where[1] + _MAX_OBJECT]
    head, body = _stream_bytes(data, entries[where[1]][1])
    first = int(re.search(rb"/First\s+(\d+)", head).group(1))
    pairs = [int(v) for v in body[:first].split()]
    offsets = pairs[1::2]
    k = where[2]
    return body[first + offsets[k]:first + offsets[k + 1] if k + 1 < len(offsets) else len(body)]


_MAX_TOKENS = 200_000
_MAX_DEPTH = 64


def _pdf_tokens(body: bytes):
    """PDF tokens of `body`, the same rules at every nesting level: comments
    are skipped; strings (escapes, balanced parentheses), hex strings, names,
    `<<`, `>>`, `[`, `]` and other words are single tokens. At most
    _MAX_TOKENS tokens (then ValueError)."""
    space, delims = b" \t\r\n\x0c\x00", b"()<>[]{}/%"
    i, n, count = 0, len(body), 0
    while i < n:
        c = body[i:i + 1]
        if c in (b" ", b"\t", b"\r", b"\n", b"\x0c", b"\x00"):
            i += 1
            continue
        if c == b"%":
            while i < n and body[i] not in b"\r\n":
                i += 1
            continue
        count += 1
        if count > _MAX_TOKENS:
            raise ValueError("too many tokens")
        if body[i:i + 2] in (b"<<", b">>"):
            yield body[i:i + 2]
            i += 2
        elif c in (b"[", b"]", b"{", b"}"):
            yield c
            i += 1
        elif c == b"(":
            depth, j = 1, i + 1
            while j < n and depth:
                if body[j:j + 1] == b"\\":
                    j += 2
                    continue
                depth += 1 if body[j:j + 1] == b"(" else -1 if body[j:j + 1] == b")" else 0
                j += 1
            yield b"(string)"
            i = j
        elif c == b"<":
            j = body.find(b">", i)
            j = n if j < 0 else j + 1
            yield b"<hex>"
            i = j
        else:
            j = i + 1 if c == b"/" else i
            while j < n and body[j] not in space and body[j] not in delims:
                j += 1
            yield body[i:max(j, i + 1)]
            i = max(j, i + 1)


def _catalog_version(body: bytes) -> tuple | None:
    """The catalog dictionary's own top-level /Version (a name such as
    /1.7). Only keys of the outermost dictionary count: a /Version inside a
    nested dictionary, an array, a string or a comment is not the catalog's.
    Unreadable, too deep or too long → None (the header's version stands)."""
    try:
        m = re.match(rb"\s*\d+\s+\d+\s+obj", body)     # "1 0 obj" before a plain object's dictionary
        toks = _pdf_tokens(body[m.end():] if m else body)
        if next(toks, None) != b"<<":
            return None
        depth = 1                       # 1 = inside the catalog dictionary
        expecting_key = True
        key = None
        pending = []                    # a number that may start "n g R"
        for t in toks:
            if depth == 1 and pending:
                if len(pending) == 1:
                    if re.fullmatch(rb"\d+", t):
                        pending.append(t)   # maybe "n g R"
                        continue
                    pending = []            # a plain number value: t is what follows it
                    expecting_key = True
                else:
                    pending = []
                    if t == b"R":
                        expecting_key = True
                        continue
                    return None             # "n g" not followed by R: not a dictionary
            if t in (b"<<", b"["):
                depth += 1
                if depth > _MAX_DEPTH:
                    return None
                continue
            if t in (b">>", b"]"):
                depth -= 1
                if depth == 0:
                    return None         # end of the catalog: no /Version
                if depth == 1:
                    expecting_key = True
                continue
            if depth > 1:
                continue
            if expecting_key:
                if not t.startswith(b"/"):
                    return None
                key, expecting_key = t[1:], False
                continue
            # A value at the catalog's top level.
            if key == b"Version" and t.startswith(b"/"):
                m = re.fullmatch(rb"(\d+)\.(\d+)", t[1:])
                return (int(m.group(1)), int(m.group(2))) if m else None
            if re.fullmatch(rb"[+-]?\d+", t):
                pending = [t]           # maybe "n g R"
                expecting_key = False
                continue
            expecting_key = True
        return None
    except (ValueError, RecursionError):
        return None


def pdf_version(pdf: Path) -> str | None:
    """The version pdfinfo reports: the header's ("%PDF-1.7"), raised by the
    active document catalog's /Version (the catalog the newest trailer names,
    also inside a compressed object stream) when that is higher. If the
    catalog cannot be read, the header's version stands."""
    data = pdf.read_bytes()
    head = re.search(rb"%PDF-(\d+)\.(\d+)", data[:1024])
    best = (int(head.group(1)), int(head.group(2))) if head else None
    try:
        root = _active_root(data)
        found = _catalog_version(root) if root else None
    except Exception:
        found = None
    if found and (best is None or found > best):
        best = found
    return f"{best[0]}.{best[1]}" if best else None


def page_size(doc) -> str | None:
    """pdfinfo's "Page size" of page 1: the effective CropBox in points (rotation not
    applied), %g-formatted, plus a standard-paper name within Poppler's
    tolerances."""
    if len(doc) == 0:
        return None
    page = doc[0]
    try:
        # The effective CropBox (within the MediaBox, both inherited from the
        # page tree): PDFium's other box getters do not inherit.
        box = page.get_bbox()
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
