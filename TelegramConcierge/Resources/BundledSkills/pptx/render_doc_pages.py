#!/usr/bin/env python3
"""Render an office document (docx/pptx/xlsx/odt…) to page PNGs for visual QA.

The document is converted to PDF by Briglia's own LibreOffice
(`briglia __office-convert`: a copy of the document, a throw-away profile, a
time limit; LibreOffice is installed on first use if it is missing), then the
pages are rendered with PDFium (pypdfium2, part of Briglia's Python). Run it
with `briglia-python`.

Usage:
  briglia-python render_doc_pages.py output.docx --out-dir doc_qa
  briglia-python render_doc_pages.py deck.pptx --out-dir deck_qa --dpi 120
  briglia-python render_doc_pages.py deck.pptx --out-dir deck_qa --sheet
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import signal
import uuid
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


# --- BEGIN briglia office conversion (identical in docx/ and pptx/render_doc_pages.py and xlsx/office_convert.py) ---
# Office documents are converted by Briglia's own command, `__office-convert`:
# it converts a copy of the input with a throw-away LibreOffice profile, a time
# limit and its own cleanup, and installs LibreOffice on first use. This
# script never starts LibreOffice itself. While a conversion runs, SIGTERM,
# SIGINT and SIGHUP are passed to `__office-convert` (which stops its
# LibreOffice and cleans up) and no further attempt starts; the previous
# handlers are restored when the conversion ends, before the outcome is
# decided. `stop_on_signal()` turns
# these signals into OfficeCancelled for work that follows (page rendering).

INSTALL_WAIT_SECONDS = 100
INSTALL_POLL_SECONDS = 5
_office_state = {"stopped": None, "running": None}


def briglia_command():
    """Briglia's own program: $BRIGLIA_BIN in Briglia's shells, else `briglia` on PATH."""
    import os
    import shutil

    given = os.environ.get("BRIGLIA_BIN", "")
    if given and os.path.isfile(given) and os.access(given, os.X_OK):
        return given
    return shutil.which("briglia")


def last_json(text):
    import json

    for line in reversed(text.strip().splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                return json.loads(line)
            except ValueError:
                continue
    return None


def _office_signal(signum, _frame):
    _office_state["stopped"] = signum
    proc = _office_state["running"]
    if proc is not None and proc.poll() is None:
        proc.send_signal(signum)


def office_convert(source, target, fmt):
    """(exit code, answer) of `__office-convert`, asked again every
    INSTALL_POLL_SECONDS while it answers `engine_installing`; no attempt
    starts past INSTALL_WAIT_SECONDS (the last answer stands) or after a
    signal (exit 128 + signal)."""
    import signal
    import subprocess
    import time

    binary = briglia_command()
    if binary is None:
        return 1, {"ok": False, "error": "briglia_not_found",
                   "detail": "run this script from a Briglia shell (BRIGLIA_BIN) or with briglia on PATH"}
    signals = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
    previous = {sig: signal.signal(sig, _office_signal) for sig in signals}
    try:
        deadline = time.monotonic() + INSTALL_WAIT_SECONDS
        code, answer = 1, {"ok": False, "error": "cancelled"}
        while not _office_state["stopped"]:
            proc = subprocess.Popen([binary, "__office-convert", str(source), str(target), "--to", fmt],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            _office_state["running"] = proc
            if _office_state["stopped"]:          # a signal while the child was being started
                proc.send_signal(_office_state["stopped"])
            out, err = proc.communicate()
            _office_state["running"] = None
            code = proc.returncode
            answer = last_json(out) or {
                "ok": False, "error": "conversion_failed",
                "detail": (err or out or f"exit {code}").strip()[-500:],
            }
            if answer.get("error") != "engine_installing" or _office_state["stopped"]:
                break
            pause_until = min(time.monotonic() + INSTALL_POLL_SECONDS, deadline)
            while not _office_state["stopped"] and time.monotonic() < pause_until:
                time.sleep(0.1)
            if time.monotonic() >= deadline:  # checked right before another attempt
                break
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    # Decided only once the previous handlers are back: a signal that reached
    # _office_signal at any point is seen here; a later one is the caller's.
    if _office_state["stopped"]:
        sig = _office_state["stopped"]
        return 128 + sig, {"ok": False, "error": "cancelled", "detail": f"stopped by signal {sig}"}
    return code, answer


class OfficeCancelled(BaseException):
    """Raised inside `stop_on_signal()` when TERM, INT or HUP arrives."""

    def __init__(self, signum):
        super().__init__(signum)
        self.signum = signum


class stop_on_signal:
    """Inside this block TERM, INT and HUP raise OfficeCancelled, so `with`
    blocks (temporary folders) clean up and the caller can answer
    `cancelled`; the previous handlers come back on exit."""

    def __enter__(self):
        import signal

        def _raise(signum, _frame):
            raise OfficeCancelled(signum)

        self._previous = {sig: signal.signal(sig, _raise) for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
        return self

    def __exit__(self, *_exc):
        import signal

        for sig, handler in self._previous.items():
            signal.signal(sig, handler)
        return False
# --- END briglia office conversion ---


def main() -> int:
    parser = argparse.ArgumentParser(description="Render an office document to page PNGs.")
    parser.add_argument("document", type=Path, help="Input document (docx/pptx/xlsx/odt…)")
    parser.add_argument("--out-dir", type=Path, default=Path("doc_qa"), help="Output directory")
    parser.add_argument("--dpi", type=int, default=150, help="Render DPI")
    parser.add_argument("--keep-pdf", action="store_true", help="Also copy the intermediate PDF to the output directory")
    parser.add_argument("--sheet", nargs="?", const=5, default=None, type=int, metavar="COLS",
                        help="Also tile all pages into ONE labelled contact-sheet image (default 5 columns)")
    args = parser.parse_args()

    doc = args.document.expanduser().resolve()
    out_dir = args.out_dir.expanduser().resolve()
    if not doc.is_file():
        print(f"error: document not found: {doc}", file=sys.stderr)
        return 2
    if args.dpi < 1 or args.dpi > 1200:
        print("error: --dpi must be between 1 and 1200", file=sys.stderr)
        return 2

    out_dir.mkdir(parents=True, exist_ok=True)

    # Everything this run writes goes into its own hidden folder inside the
    # output folder (pages, the kept PDF, the sheet) and is published at the
    # end as one unit: under a lock on the output folder (one publication at
    # a time), with TERM/INT/HUP held back from the end of the work until the
    # cleanup is done. A stop, an error or a failed publication removes that
    # folder only (earlier files that could not be put back are kept there and
    # named); nothing else in the output folder changes unless publication
    # succeeds.
    stage = out_dir / f".briglia-doc-{os.getpid()}-{uuid.uuid4().hex[:8]}"
    held = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
    old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, [])
    keep_previous = False
    try:
        with stop_on_signal():
            try:
                stage.mkdir()
                # The intermediate PDF lives in the run's folder too, so the one
                # cleanup below (signals held) removes it on every exit.
                convert_dir = stage / "convert"
                convert_dir.mkdir()
                pdf = convert_dir / (doc.stem + ".pdf")
                code, answer = office_convert(doc, pdf, "pdf")
                if not answer.get("ok") or not pdf.is_file():
                    if answer.get("ok"):
                        answer = {"ok": False, "error": "conversion_failed", "detail": "the converter reported success but wrote no PDF"}
                    print(json.dumps(answer))
                    return code or 1
                engine = f"{answer.get('engine', 'libreoffice')} {answer.get('engine_version', '')}".strip()
                if args.keep_pdf:
                    shutil.copyfile(pdf, stage / pdf.name)
                try:
                    staged_pages = render_pages(pdf, stage, args.dpi)
                except PageRenderError as error:
                    print(f"error: {error}", file=sys.stderr)
                    return 1
                result = None
                if args.sheet is not None:
                    sheet_dir = stage / "sheet"
                    sheet_dir.mkdir()
                    result = build_contact_sheet(staged_pages, sheet_dir, args.sheet)
                moves = [(p, out_dir / p.name) for p in staged_pages]
                if args.keep_pdf:
                    moves.append((stage / pdf.name, out_dir / pdf.name))
                if result is not None:
                    moves.append((Path(result["image"]), out_dir / Path(result["image"]).name))
                lock = _lock_folder(out_dir)            # waiting here can still be stopped
                try:
                    signal.pthread_sigmask(signal.SIG_BLOCK, held)
                    _publish(moves, out_dir, stage)
                finally:
                    os.close(lock)
            finally:
                # Held back before the previous handlers return (any exit).
                signal.pthread_sigmask(signal.SIG_BLOCK, held)
    except OfficeCancelled as stop:
        print(json.dumps({"ok": False, "error": "cancelled", "detail": f"stopped by signal {stop.signum}"}))
        return 128 + stop.signum
    except OSError as error:
        kept = getattr(error, "kept", None) or []
        keep_previous = bool(kept)
        answer = {"ok": False, "error": "output_failed", "detail": str(getattr(error, "reason", error))[-500:]}
        if kept:                                # every earlier file not put back, and where it is now
            answer["kept"] = [{"file": name, "kept_as": path} for name, path in kept]
        print(json.dumps(answer))
        return 1
    finally:
        signal.pthread_sigmask(signal.SIG_BLOCK, held)
        if keep_previous:                       # only the earlier files stay (named in the answer)
            for child in list(stage.iterdir()) if stage.is_dir() else []:
                if child.name == "previous":
                    continue
                if child.is_dir() and not child.is_symlink():
                    shutil.rmtree(child, ignore_errors=True)
                else:
                    child.unlink(missing_ok=True)
        else:
            shutil.rmtree(stage, ignore_errors=True)
        signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)

    pages = [out_dir / p.name for p in staged_pages]
    if args.keep_pdf:
        print(f"PDF: {out_dir / pdf.name}")
    print(f"Converted with {engine}; rendered {len(pages)} page(s) with {renderer_name()}:")
    for page in pages:
        print(page)
    for note in answer.get("limitations") or []:
        print(f"note: {note}")
    if result is not None:
        print(f"Contact sheet ({result['grid']}, {result['pages']} pages): {out_dir / Path(result['image']).name}")
    return 0


def _lock_folder(folder):
    """An exclusive lock on the output folder itself (no extra file)."""
    import fcntl

    fd = os.open(folder, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
    except BaseException:
        os.close(fd)
        raise
    return fd


class PublishFailed(OSError):
    """Publication failed. `reason` is the underlying error; `kept` lists
    (original name, path now) for every earlier file that could not be put
    back (empty when everything was restored)."""

    def __init__(self, reason, kept=()):
        super().__init__(str(reason))
        self.reason = reason
        self.kept = list(kept)


def _real_dir(path):
    """A folder itself (not a link to one); never follows links or raises
    for a missing path."""
    import stat

    try:
        return stat.S_ISDIR(os.lstat(path).st_mode)
    except FileNotFoundError:
        return False


def _publish(moves, out_dir, stage):
    """Moves the staged outputs into `out_dir` as one unit. The folder's
    earlier page images and the files being replaced are first set aside in
    the stage (short numbered names) and put back if any step fails. Every
    rename is recorded the moment it succeeds, before anything is inspected,
    and a staged file's identity is taken before it moves: rollback removes
    only what this run placed, and an earlier file is never left unrecorded.
    A destination that is (or becomes) a folder is never moved or replaced."""
    for _src, dst in moves:
        if _real_dir(dst):
            raise PublishFailed(f"{dst} is a folder; nothing was published")
    aside = stage / "previous"
    aside.mkdir()
    targets = {dst for _src, dst in moves}
    done = []                                  # [path, its set-aside copy or None, identity of the file placed or None]

    def set_aside(path):
        keep = aside / str(len(done))
        os.replace(path, keep)
        entry = [path, keep, None]
        done.append(entry)                     # recorded before anything can fail
        if _real_dir(keep):                    # a folder appeared meanwhile: it goes back untouched
            os.replace(keep, path)
            entry[1] = None
            raise PublishFailed(f"{path} is a folder; nothing was published")
        return keep

    try:
        # The folder's earlier page images go too (another page count may
        # have used other names); they come back if publication fails.
        for old in sorted(out_dir.glob("page-*.png")):
            if old not in targets and not _real_dir(old):
                set_aside(old)
        for src, dst in moves:
            st = os.lstat(src)                 # the identity the placed file will have
            try:
                os.lstat(dst)                      # a failed look is an error, never "nothing there"
                taken = True
            except FileNotFoundError:
                taken = False
            if taken:
                set_aside(dst)
            else:
                done.append([dst, None, None])
            done[-1][2] = (st.st_dev, st.st_ino)
            os.replace(src, dst)
    except OSError as error:
        unrestored = []
        for path, keep, placed in reversed(done):
            try:
                if placed is not None:
                    try:
                        st = os.lstat(path)
                    except FileNotFoundError:
                        st = None
                    if st is not None and (st.st_dev, st.st_ino) == placed:
                        os.unlink(path)
                if keep is not None:
                    if os.path.lexists(path):
                        raise OSError(f"{path} is taken")
                    os.replace(keep, path)
            except OSError:
                if keep is not None and os.path.lexists(keep):
                    unrestored.append((path.name, str(keep)))
        if unrestored:
            raise PublishFailed(error, kept=unrestored) from error
        raise

if __name__ == "__main__":
    raise SystemExit(main())
