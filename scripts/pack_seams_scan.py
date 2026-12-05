#!/usr/bin/env python3
"""Every BRIGLIA_PACK_TEST_* seam read by the pack code must be listed in
PacksSelftest.seamKeys, which `__packs-selftest --release-config` checks is
inert in a release build (private toolchain plan §11.2). No build needed."""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
used = set()
for path in (ROOT / "TelegramConcierge").rglob("*.swift"):
    if path.name.startswith("PacksSelftest"):
        continue
    used |= set(re.findall(r'"(BRIGLIA_PACK_TEST_[A-Z_]+)"', path.read_text(encoding="utf-8", errors="replace")))
listed_src = (ROOT / "TelegramConcierge/CLI/PacksSelftest.swift").read_text(encoding="utf-8")
m = re.search(r"static let seamKeys = \[(.*?)\]", listed_src, re.S)
listed = set(re.findall(r'"(BRIGLIA_PACK_TEST_[A-Z_]+)"', m.group(1) if m else ""))
missing = sorted(used - listed)
stale = sorted(listed - used)
for k in missing:
    print(f"UNLISTED {k}: read by the pack code but not in PacksSelftest.seamKeys (release check would not cover it)")
for k in stale:
    print(f"STALE {k}: listed but no longer read")
print(f"pack seams: {len(used)} read, {len(listed)} listed, {len(missing) + len(stale)} problem(s)")
sys.exit(1 if missing or stale else 0)
