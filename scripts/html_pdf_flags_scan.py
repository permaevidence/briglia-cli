#!/usr/bin/env python3
"""The pinned HTML-to-PDF engine and the Linux Browse fallback never pass
Chromium switches that turn its protections off (toolchain plan v7.8 §31.3):
no `--no-sandbox` anywhere, no `--blink-settings` (with
`scriptEnabled=false` the headless shell exits 0 and writes no PDF; script is
turned off by the print copy's CSP instead), no `--disable-web-security` or
`--allow-file-access-from-files`, and `--use-mock-keychain` stays in the
macOS flag set. No build needed."""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
FILES = sorted((ROOT / "TelegramConcierge/Services/ToolPacks/HTMLPDF").glob("*.swift")) + [
    ROOT / "TelegramConcierge/Services/ToolPacks/MacApps/HTMLPDFRender.swift",
    ROOT / "TelegramConcierge/Services/ToolPacks/MacApps/MacAppBrowse.swift",
]
FORBIDDEN = ["--no-sandbox", "--blink-settings", "--disable-web-security", "--allow-file-access-from-files",
             "--disable-setuid-sandbox", "--no-zygote"]
problems = []
for path in FILES:
    for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        code = line.split("//", 1)[0]
        for lit in re.findall(r'"((?:[^"\\]|\\.)*)"', code):
            for bad in FORBIDDEN:
                if bad in lit:
                    problems.append(f"{path.relative_to(ROOT)}:{n}: forbidden switch {bad}")
engine = (ROOT / "TelegramConcierge/Services/ToolPacks/HTMLPDF/HeadlessShellPDF.swift").read_text(encoding="utf-8")
if 'f.append("--use-mock-keychain")' not in engine:
    problems.append("HeadlessShellPDF.swift: --use-mock-keychain is no longer appended on macOS")
browse = (ROOT / "TelegramConcierge/Services/ToolPacks/MacApps/MacAppBrowse.swift").read_text(encoding="utf-8")
if 'static let sandboxKey = "PLAYWRIGHT_MCP_SANDBOX"' not in browse or browse.count('sandboxKey: "1"') < 2:
    problems.append("MacAppBrowse.swift: PLAYWRIGHT_MCP_SANDBOX=1 is not set for every managed Browse spawn")
for p in problems:
    print(p)
print(f"html-pdf flags: {len(FILES)} files scanned, {len(problems)} problem(s)")
sys.exit(1 if problems else 0)
