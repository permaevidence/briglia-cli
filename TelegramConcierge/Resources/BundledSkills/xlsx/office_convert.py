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
