#!/usr/bin/env python3
"""Convert a workbook (or any office document) with Briglia's own LibreOffice.

Uses for the xlsx skill:
  briglia-python office_convert.py book.xlsx book.pdf                   # PDF view (then the pdf skill's render_pdf_pages.py)
  briglia-python office_convert.py book.xlsx recalculated.xlsx --to xlsx # headless recalculation of every formula

`briglia __office-convert` converts a copy of the input with a throw-away
profile and a time limit, never replaces an existing output, and installs
LibreOffice on first use if it is missing. Prints its JSON result.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


# --- BEGIN briglia office conversion (identical in docx/ and pptx/render_doc_pages.py and xlsx/office_convert.py) ---
# Office documents are converted by Briglia's own command, `__office-convert`:
# it converts a copy of the input with a throw-away LibreOffice profile, a time
# limit and its own cleanup, and installs LibreOffice on first use. This
# script never starts LibreOffice itself.

INSTALL_WAIT_SECONDS = 100
INSTALL_POLL_SECONDS = 5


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


def office_convert(source, target, fmt):
    """(exit code, answer) of `__office-convert`, re-asked every
    INSTALL_POLL_SECONDS while it answers `engine_installing`, for at most
    INSTALL_WAIT_SECONDS. Every other answer is final and passed through."""
    import subprocess
    import time

    binary = briglia_command()
    if binary is None:
        return 1, {"ok": False, "error": "briglia_not_found",
                   "detail": "run this script from a Briglia shell (BRIGLIA_BIN) or with briglia on PATH"}
    deadline = time.monotonic() + INSTALL_WAIT_SECONDS
    while True:
        proc = subprocess.run([binary, "__office-convert", str(source), str(target), "--to", fmt],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True)
        answer = last_json(proc.stdout) or {
            "ok": False, "error": "conversion_failed",
            "detail": (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip()[-500:],
        }
        if answer.get("error") != "engine_installing" or time.monotonic() >= deadline:
            return proc.returncode, answer
        time.sleep(INSTALL_POLL_SECONDS)
# --- END briglia office conversion ---


FORMATS = ["pdf", "docx", "odt", "rtf", "txt", "html", "xlsx", "ods", "csv", "pptx", "odp"]


def main() -> int:
    parser = argparse.ArgumentParser(description="Convert an office document with Briglia's LibreOffice.")
    parser.add_argument("input", type=Path, help="Input document")
    parser.add_argument("output", type=Path, help="Output file (must not exist yet)")
    parser.add_argument("--to", choices=FORMATS, help="Output format (default: the output's extension)")
    args = parser.parse_args()
    source = args.input.expanduser().resolve()
    target = args.output.expanduser().resolve()
    if not source.is_file():
        print(json.dumps({"ok": False, "error": "bad_request", "detail": f"input not found: {source}"}))
        return 2
    fmt = args.to or target.suffix.lstrip(".").lower()
    if fmt not in FORMATS:
        print(json.dumps({"ok": False, "error": "bad_request", "detail": f"unknown output format {fmt!r}; use --to"}))
        return 2
    target.parent.mkdir(parents=True, exist_ok=True)
    code, answer = office_convert(source, target, fmt)
    print(json.dumps(answer, indent=2, ensure_ascii=False))
    return 0 if answer.get("ok") else (code or 1)


if __name__ == "__main__":
    raise SystemExit(main())
