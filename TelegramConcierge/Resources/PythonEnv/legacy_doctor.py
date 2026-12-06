#!/usr/bin/env python3
"""Tools check of the bundled skills on a computer without Briglia's own
toolchain (Ubuntu Touch, plan §33.1 item 3). Briglia's setup runs it; no skill
names it. Elsewhere the check is computed by Briglia itself from the skills'
`requires:` declarations.

Prints one JSON report: what is present, what is missing, and which skills
degrade without it. Python packages are checked in Briglia's environment of
this computer: the interpreter named by BRIGLIA_PYTHON_ENV (Briglia sets it;
empty = not set up), else `briglia-python`, else this interpreter.

Usage:
  python3 legacy_doctor.py
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys

BINARIES = [
    {
        "name": "ffmpeg",
        "install": "the system's package manager (ffmpeg)",
        "skills": ["video-edit", "transcribe_media tool"],
        "impact": "required for all video editing; without it transcribe_media only accepts plain audio files",
    },
    {
        "name": "ffprobe",
        "install": "the system's package manager (ffmpeg, included)",
        "skills": ["video-edit"],
        "impact": "required for media inspection and QA",
    },
    {
        "name": "pandoc",
        "install": "the system's package manager (pandoc)",
        "skills": ["docx"],
        "impact": "optional: quick Markdown-to-DOCX drafts",
    },
]

PYTHON_PACKAGES = [
    {
        "module": "openpyxl",
        "install": "briglia python-env install",
        "skills": ["xlsx"],
        "impact": "required for all spreadsheet work",
    },
    {
        "module": "docx",
        "package": "python-docx",
        "install": "briglia python-env install",
        "skills": ["docx"],
        "impact": "required for all Word-document work",
    },
    {
        "module": "pptx",
        "package": "python-pptx",
        "install": "briglia python-env install",
        "skills": ["pptx"],
        "impact": "required for all PowerPoint work",
    },
    {
        "module": "PIL",
        "package": "pillow",
        "install": "briglia python-env install",
        "skills": ["pdf", "docx", "pptx"],
        "impact": "required for page images and the contact sheet",
    },
    {
        "module": "pypdfium2",
        "install": "briglia python-env install",
        "skills": ["pdf", "docx", "pptx"],
        "impact": "required for page images and the PDF audit",
    },
    {
        "module": "formulas",
        "install": "briglia python-env install",
        "skills": ["xlsx"],
        "impact": "optional but recommended: enables true formula evaluation in verify_xlsx.py check",
    },
]


def check_binary(name: str) -> bool:
    return shutil.which(name) is not None


def briglia_interpreter() -> str | None:
    """The interpreter whose packages count: Briglia's private environment."""
    if "BRIGLIA_PYTHON_ENV" in os.environ:
        return os.environ["BRIGLIA_PYTHON_ENV"] or None
    return os.environ.get("BRIGLIA_PYTHON") or shutil.which("briglia-python") or sys.executable


ENV_NOT_SET_UP = "Briglia's Python environment is not set up (run `briglia python-env install`)"


def check_module(module: str) -> str:
    """Return ok | missing | broken | unavailable. Probe in a subprocess so
    partially installed packages (native libraries missing) can't
    crash or pollute this process. Runs from a neutral cwd and rejects bare
    namespace packages — otherwise a stray directory named like the
    module (e.g. a skill folder called 'pptx') counts as installed."""
    interpreter = briglia_interpreter()
    if interpreter is None:
        return "unavailable"
    probe = subprocess.run(
        [
            interpreter, "-c",
            f"import {module}, sys; "
            f"sys.exit(0 if getattr(sys.modules['{module}'], '__file__', None) else 3)",
        ],
        capture_output=True,
        timeout=60,
        cwd="/",
    )
    if probe.returncode == 0:
        return "ok"
    if probe.returncode == 3:
        return "missing"
    stderr = probe.stderr.decode(errors="replace")
    if "Python environment" in stderr and probe.returncode == 1:
        return "unavailable"
    return "missing" if "ModuleNotFoundError" in stderr else "broken"


def main() -> int:
    present: list = []
    missing: list = []

    for spec in BINARIES:
        entry = {
            "name": spec["name"],
            "kind": "binary",
            "install": spec["install"],
            "skills": spec["skills"],
            "impact": spec["impact"],
        }
        (present if check_binary(spec["name"]) else missing).append(entry)

    for spec in PYTHON_PACKAGES:
        status = check_module(spec["module"])
        entry = {
            "name": spec.get("package", spec["module"]),
            "kind": "python",
            "install": spec["install"],
            "skills": spec["skills"],
            "impact": spec["impact"],
        }
        if status == "ok":
            present.append(entry)
        else:
            if status == "unavailable":
                entry["impact"] = ENV_NOT_SET_UP + ". " + entry["impact"]
            if status == "broken":
                entry["impact"] = "BROKEN INSTALL (imports but fails): rebuild Briglia's environment. " + entry["impact"]
            missing.append(entry)

    required_missing = [
        m["name"] for m in missing
        if "required" in str(m.get("impact", ""))
    ]
    print(json.dumps({
        "present": present,
        "missing": missing,
        "summary": {
            "missing_total": len(missing),
            "missing_required": required_missing,
            "advice": "Optional tools can wait until a task actually needs them.",
        },
    }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
