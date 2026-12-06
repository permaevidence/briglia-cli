#!/usr/bin/env python3
"""Render local HTML to PDF with Briglia's print engine.

Briglia prints with its own pinned copy of Google's headless Chrome
(`chrome-headless-shell`, installed on first use), with the network OFF:
remote images, stylesheets and fonts are not loaded, and page JavaScript does
not run. On a Mac where that engine cannot be used, Apple's WebKit is the
stand-in. The result is one JSON object naming the engine, its version and
its limitations.

Engine facts that matter for layout:
- CSS paged media works: @page size and margins, @page margin boxes
  (@top-center, @bottom-right, ...) with counter(page) and counter(pages).
- target-counter() page references (tables of contents with page numbers) and
  CSS footnotes are NOT supported.
- Fonts always available: Inter, "Source Serif 4", "DejaVu Sans",
  "DejaVu Serif", "DejaVu Sans Mono".
- The input must be UTF-8; iframes, <object>/<embed> and <meta http-equiv>
  refresh are not supported.

Usage:
  briglia-python render_pdf.py input.html output.pdf
  briglia-python render_pdf.py input.html output.pdf --paper letter
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import uuid
from html.parser import HTMLParser
from pathlib import Path
from typing import List, Optional

INSTALL_WAIT_SECONDS = 100
INSTALL_POLL_SECONDS = 5
REMOTE_LIMIT = 20

_running: Optional[subprocess.Popen] = None
_stopped: Optional[int] = None


def briglia_command() -> Optional[str]:
    """Briglia's own program: $BRIGLIA_BIN in Briglia's shells, else `briglia` on PATH."""
    given = os.environ.get("BRIGLIA_BIN", "")
    if given and os.path.isfile(given) and os.access(given, os.X_OK):
        return given
    return shutil.which("briglia")


_REMOTE = re.compile(r"^\s*(?:https?:)?//", re.IGNORECASE)
_CSS_URL = re.compile(r"""url\(\s*(['"]?)([^'")]+)\1\s*\)|@import\s+(['"])([^'"]+)\3""", re.IGNORECASE)


class RemoteScanner(HTMLParser):
    """Lists references to other machines that the network-off render cannot
    load: resources (img, script, link rel=stylesheet/preload/icon, source,
    video/audio poster, CSS url() and @import), never ordinary <a> links."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.urls: List[str] = []
        self._in_style = False

    def _add(self, value: Optional[str]) -> None:
        if value and _REMOTE.match(value) and value.strip() not in self.urls:
            self.urls.append(value.strip())

    def _css(self, text: str) -> None:
        for match in _CSS_URL.finditer(text):
            self._add(match.group(2) or match.group(4))

    def handle_starttag(self, tag, attrs):
        a = {k.lower(): (v or "") for k, v in attrs}
        if tag != "a":
            for key in ("src", "poster", "data"):
                self._add(a.get(key))
            if tag == "link":
                self._add(a.get("href"))
            for candidate in a.get("srcset", "").split(","):
                self._add(candidate.strip().split(" ")[0] if candidate.strip() else "")
        if "style" in a:
            self._css(a["style"])
        if tag == "style":
            self._in_style = True

    def handle_endtag(self, tag):
        if tag == "style":
            self._in_style = False

    def handle_data(self, data):
        if self._in_style:
            self._css(data)


def remote_references(html: Path) -> List[str]:
    scanner = RemoteScanner()
    try:
        scanner.feed(html.read_text(encoding="utf-8", errors="replace"))
    except Exception:
        return []
    return scanner.urls


def _forward(signum, _frame):
    global _stopped
    _stopped = signum
    if _running is not None and _running.poll() is None:
        _running.send_signal(signum)


def html_pdf(binary: str, html: Path, temporary: Path, paper: str) -> dict:
    """One `__html-pdf` run; its JSON answer (or a structured failure)."""
    global _running
    cmd = [binary, "__html-pdf", str(html), str(temporary), "--paper", paper]
    _running = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if _stopped:                      # a signal while the child was being started
        _running.send_signal(_stopped)
    out, err = _running.communicate()
    code = _running.returncode
    _running = None
    for line in reversed(out.strip().splitlines()):
        if line.strip().startswith("{"):
            try:
                answer = json.loads(line)
                answer["_exit"] = code
                return answer
            except ValueError:
                pass
    return {"ok": False, "error": "render_failed", "detail": (err or out or f"exit {code}").strip()[-500:], "_exit": code}


def main() -> int:
    parser = argparse.ArgumentParser(description="Render local HTML to PDF with Briglia's network-off engine.")
    parser.add_argument("html", type=Path, help="Input HTML file (UTF-8)")
    parser.add_argument("pdf", type=Path, help="Output PDF path (replaced if it exists)")
    parser.add_argument("--paper", choices=["a4", "letter"], default="a4",
                        help="Default paper size when the CSS sets no @page size (default a4)")
    parser.add_argument("--engine", help=argparse.SUPPRESS)
    parser.add_argument("--timeout", help=argparse.SUPPRESS)
    args = parser.parse_args()

    warnings: List[str] = []
    if args.engine or args.timeout:
        warnings.append("--engine and --timeout no longer exist; Briglia chooses the engine and its time limit.")

    html = args.html.expanduser().resolve()
    pdf = args.pdf.expanduser().resolve()
    if not html.is_file():
        print(json.dumps({"ok": False, "error": "bad_request", "detail": f"HTML file not found: {html}"}))
        return 2
    binary = briglia_command()
    if binary is None:
        print(json.dumps({"ok": False, "error": "briglia_not_found",
                          "detail": "run this script from a Briglia shell (BRIGLIA_BIN) or with briglia on PATH"}))
        return 1
    pdf.parent.mkdir(parents=True, exist_ok=True)

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, _forward)

    # The engine never replaces a file: it writes a fresh name next to the
    # output, which then replaces the output (as this script always did).
    temporary = pdf.parent / f".briglia-render-{os.getpid()}-{uuid.uuid4().hex[:12]}.pdf"
    deadline = time.monotonic() + INSTALL_WAIT_SECONDS
    try:
        answer = {"ok": False, "error": "cancelled", "_exit": 1}
        while not _stopped:
            answer = html_pdf(binary, html, temporary, args.paper)
            # Another attempt only while installing, never past the deadline,
            # never after a cancellation (checked again after the pause).
            if answer.get("error") != "engine_installing" or _stopped:
                break
            pause_until = min(time.monotonic() + INSTALL_POLL_SECONDS, deadline)
            while not _stopped and time.monotonic() < pause_until:
                time.sleep(0.1)
            if time.monotonic() >= deadline:  # checked right before another attempt; the last answer stands
                break
        code = answer.pop("_exit", 1)
        if _stopped:
            # A cancelled run publishes nothing, even a finished print.
            answer = {"ok": False, "error": "cancelled", "detail": f"stopped by signal {_stopped}"}
            code = 128 + _stopped
        if answer.get("ok") and temporary.is_file():
            try:
                if _stopped:              # one last check right before publication
                    raise InterruptedError(f"stopped by signal {_stopped}")
                os.replace(temporary, pdf)
                answer["pdf"] = str(pdf)
            except InterruptedError as error:
                answer = {"ok": False, "error": "cancelled", "detail": str(error)}
                code = 128 + (_stopped or 15)
            except OSError as error:
                answer = {"ok": False, "error": "publish_failed",
                          "detail": f"the PDF was printed but could not replace {pdf}: {error}"}
                code = 1
        elif answer.get("ok"):
            answer = {"ok": False, "error": "render_failed", "detail": "the engine reported success but wrote no file"}
            code = 1
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass

    remote = remote_references(html)
    if remote:
        answer["remote_resources_not_loaded"] = remote[:REMOTE_LIMIT]
        answer["remote_resources_note"] = ("The page references files on other machines, which the network-off render "
                                           "does not load. Download them into the working folder, reference them by "
                                           "relative path, then render again.")
    for warning in warnings:
        print(f"warning: {warning}", file=sys.stderr)
    print(json.dumps(answer, indent=2, ensure_ascii=False))
    if answer.get("ok"):
        return 0
    return code if isinstance(code, int) and code != 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
