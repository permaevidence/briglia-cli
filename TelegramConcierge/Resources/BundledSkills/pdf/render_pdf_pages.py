#!/usr/bin/env python3
"""Render PDF pages to PNGs for visual QA.

Pages are rendered with PDFium (pypdfium2, part of Briglia's Python), so run
this with `briglia-python`. Output: page-<n>.png per page and, with --sheet,
one labelled contact sheet.

Usage:
  briglia-python render_pdf_pages.py output.pdf --out-dir pdf_qa --sheet
  briglia-python render_pdf_pages.py output.pdf --first-page 3 --last-page 5 --dpi 220
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path


# --- BEGIN briglia page renderer (identical in pdf/render_pdf_pages.py, docx/ and pptx/render_doc_pages.py) ---
# Pages are rendered with PDFium (pypdfium2, in Briglia's Python) the way
# Poppler's pdftoppm rendered them before:
# - the MediaBox, not the CropBox, inherited from the page tree like every
#   page box (in memory only, the CropBox is widened so PDFium's effective box
#   is the MediaBox; the file is never written);
# - forms drawn (fields without appearance streams included);
# - pixel size ceil(points x dpi / 72) in exact arithmetic (pypdfium2's own
#   `scale` overshoots by one pixel at exact integers), rotation applied;
# - files named like pdftoppm's: page-<n>.png, <n> zero-padded to the number
#   of digits of the document's page count.


class PageRenderError(Exception):
    """A PDF that cannot be opened or rendered (one line for the agent)."""


def _exact_pixels(points, dpi):
    from fractions import Fraction
    import math
    # PDFium hands out single-precision boxes: 4 decimals undo that noise
    # and keep values such as 300.1 or 792 exact.
    value = Fraction(str(round(float(points), 4))) * dpi / 72
    return max(1, math.ceil(value))


def open_pdf(path):
    try:
        import pypdfium2 as pdfium
    except ImportError as error:
        raise PageRenderError(
            "pypdfium2 is not available in this Python. Run this script with briglia-python; if you did, "
            "Briglia's Python is still being set up: run `briglia-toolchain wait python`, then run this again."
        ) from error
    try:
        if path.stat().st_size == 0:
            raise PageRenderError(f"cannot open {path}: the file is empty")
        doc = pdfium.PdfDocument(str(path))
    except PageRenderError:
        raise
    except Exception as error:  # pypdfium2.PdfiumError and OS errors
        raise PageRenderError(f"cannot open {path}: {error}") from error
    try:
        doc.init_forms()
    except Exception:
        pass  # a document without forms renders the same way
    return doc


def page_file_name(number, page_count):
    return f"page-{number:0{len(str(max(1, page_count)))}d}.png"


def _media_page(doc, index):
    """Page `index` whose effective box is its MediaBox. PDFium's box getters
    do not inherit from the page tree, but its effective box (CropBox within
    MediaBox, both inherited) does: widening the CropBox in memory and loading
    the page again leaves exactly the MediaBox."""
    import pypdfium2.raw as raw

    page = doc[index]
    try:
        raw.FPDFPage_SetCropBox(page.raw, -1e7, -1e7, 1e7, 1e7)
    finally:
        page.close()
    return doc[index]


def render_page(doc, index, dpi):
    """Returns a PIL RGB image of page `index` (0-based)."""
    import ctypes
    import pypdfium2.raw as raw
    from PIL import Image

    page = _media_page(doc, index)
    try:
        box = page.get_bbox()
        rotation = page.get_rotation()
        width_pt = box[2] - box[0]
        height_pt = box[3] - box[1]
        if rotation in (90, 270):
            width_pt, height_pt = height_pt, width_pt
        width, height = _exact_pixels(width_pt, dpi), _exact_pixels(height_pt, dpi)
        bitmap = raw.FPDFBitmap_Create(width, height, 0)
        if not bitmap:
            raise PageRenderError(f"page {index + 1}: cannot allocate a {width}x{height} image")
        try:
            raw.FPDFBitmap_FillRect(bitmap, 0, 0, width, height, 0xFFFFFFFF)
            raw.FPDF_RenderPageBitmap(bitmap, page.raw, 0, 0, width, height, 0, raw.FPDF_ANNOT)
            formenv = getattr(doc, "formenv", None)
            if formenv is not None:
                raw.FPDF_FFLDraw(getattr(formenv, "raw", formenv), bitmap, page.raw, 0, 0, width, height, 0, raw.FPDF_ANNOT)
            stride = raw.FPDFBitmap_GetStride(bitmap)
            data = ctypes.string_at(raw.FPDFBitmap_GetBuffer(bitmap), stride * height)
            return Image.frombuffer("RGBX", (width, height), data, "raw", "BGRX", stride, 1).convert("RGB")
        finally:
            raw.FPDFBitmap_Destroy(bitmap)
    finally:
        page.close()


def render_pages(pdf, out_dir, dpi, first=None, last=None):
    """Renders pages first..last (1-based, inclusive) into out_dir."""
    doc = open_pdf(pdf)
    try:
        count = len(doc)
        start = 1 if first is None else first
        stop = count if last is None else min(last, count)
        if count == 0 or start > stop:
            raise PageRenderError(f"empty page range: first={first}, last={last}, pages={count}")
        pages = []
        for number in range(start, stop + 1):
            try:
                image = render_page(doc, number - 1, dpi)
            except PageRenderError:
                raise
            except Exception as error:
                raise PageRenderError(f"page {number}: {error}") from error
            output = out_dir / page_file_name(number, count)
            image.save(output)
            image.close()
            pages.append(output)
        return pages
    finally:
        doc.close()


def renderer_name():
    try:
        import pypdfium2
        pdfium = str(getattr(pypdfium2, "PDFIUM_INFO", "")).split("@")[0]
        return f"PDFium {pdfium} (pypdfium2 {getattr(pypdfium2, 'PYPDFIUM_INFO', '?')})" if pdfium else "PDFium"
    except Exception:
        return "PDFium"


def build_contact_sheet(pages, out_dir, cols):
    from PIL import Image, ImageDraw

    cols = max(1, cols)
    rows = (len(pages) + cols - 1) // cols
    thumb_width = 280
    label_height = 18
    gap = 6

    thumbs = []
    for page in pages:
        with Image.open(page) as img:
            ratio = thumb_width / img.width
            thumb = img.resize((thumb_width, max(1, int(img.height * ratio))))
            thumbs.append(thumb.copy())

    cell_height = max(t.height for t in thumbs) + label_height
    sheet = Image.new(
        "RGB",
        (cols * (thumb_width + gap) + gap, rows * (cell_height + gap) + gap),
        "#666666",
    )
    draw = ImageDraw.Draw(sheet)
    for index, thumb in enumerate(thumbs):
        x = gap + (index % cols) * (thumb_width + gap)
        y = gap + (index // cols) * (cell_height + gap)
        sheet.paste(thumb, (x, y))
        draw.rectangle([x, y + cell_height - label_height, x + thumb_width, y + cell_height], fill="#222222")
        draw.text((x + 6, y + cell_height - label_height + 3), f"p{index + 1}", fill="white")

    out = out_dir / "contact_sheet.png"
    sheet.save(out)
    for thumb in thumbs:
        thumb.close()
    return {"image": str(out), "pages": len(pages), "grid": f"{cols}x{rows}"}
# --- END briglia page renderer ---


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Render PDF pages to PNG files.")
    parser.add_argument("pdf", type=Path, help="Input PDF path")
    parser.add_argument("--out-dir", type=Path, default=Path("pdf_qa"), help="Output directory")
    parser.add_argument("--dpi", type=int, default=180, help="Render DPI")
    parser.add_argument("--first-page", type=int, help="First 1-indexed page to render")
    parser.add_argument("--last-page", type=int, help="Last 1-indexed page to render")
    parser.add_argument("--sheet", nargs="?", const=5, default=None, type=int, metavar="COLS",
                        help="Also tile all rendered pages into ONE labelled contact-sheet image "
                             "(default 5 columns). Inspect the sheet first; read full pages only "
                             "where it shows problems.")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    pdf = args.pdf.expanduser().resolve()
    out_dir = args.out_dir.expanduser().resolve()

    if not pdf.exists():
        print(f"error: PDF not found: {pdf}", file=sys.stderr)
        return 2
    if args.first_page is not None and args.first_page < 1:
        print("error: --first-page must be >= 1", file=sys.stderr)
        return 2
    if args.last_page is not None and args.last_page < 1:
        print("error: --last-page must be >= 1", file=sys.stderr)
        return 2
    if args.first_page and args.last_page and args.first_page > args.last_page:
        print("error: --first-page cannot be greater than --last-page", file=sys.stderr)
        return 2
    if args.dpi < 1 or args.dpi > 1200:
        print("error: --dpi must be between 1 and 1200", file=sys.stderr)
        return 2

    out_dir.mkdir(parents=True, exist_ok=True)
    for old_png in out_dir.glob("page-*.png"):
        old_png.unlink()

    try:
        pages = render_pages(pdf, out_dir, args.dpi, args.first_page, args.last_page)
    except PageRenderError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    print(f"Rendered {len(pages)} page(s) with {renderer_name()}:")
    for page in pages:
        print(page)

    if args.sheet is not None:
        result = build_contact_sheet(pages, out_dir, args.sheet)
        print(f"Contact sheet ({result['grid']}, {result['pages']} pages): {result['image']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
