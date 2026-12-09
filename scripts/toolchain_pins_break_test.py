#!/usr/bin/env python3
"""Planted bugs for scripts/toolchain_pins.py and scripts/isolation_records.py
(plan v7.11 §34; M6a). Each mutant runs `toolchain_pins.py --self-test` in a
repository-shaped copy (scripts/, packs/, the generated Swift table) in a fresh
folder, so no cached bytecode of another copy is reused; an unchanged control
must pass in the same layout first. Exit 0 only when every mutant is caught.

  toolchain_pins_break_test.py [--only P634,…] [--list]
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TP, IR = "scripts/toolchain_pins.py", "scripts/isolation_records.py"
GEN = "TelegramConcierge/Services/ToolPacks/PackPins.generated.swift"
COPY = ["scripts", "packs", GEN, "TelegramConcierge/Services/ToolPacks/MacApps/MacAppSource.swift"]

# (id, what it breaks, witness check (a substring of its label), file, old, new)
BREAKS = [
    ("P625", "an executable member counts as inert", "(P625)", TP,
     'if e.kind != "file" or e.perm is None or e.perm & 0o111:', 'if e.kind != "file" or e.perm is None:'),
    ("P626", "a Chromium-family pin may carry acceptsPrevious", "(P626)", TP,
     'if pid in CHROMIUM_FAMILY and pp.get("acceptsPrevious"):', "if False:"),
    ("P627", "production traffic in a record is ignored", "(P627)", IR,
     "            if pt or pu:", "            if False:"),
    ("P633", "a record made with the restriction relaxed counts", "(P633)", IR,
     '        if userns not in ("1", "absent"):', "        if False:"),
    # Two layers refuse a raw destination (privacy_problem, then C3's own
    # kinds); removing one alone is masked by design, so P634 removes both.
    ("P634", "a raw address in a record counts (both layers)", "(P634)", IR,
     ['        if isinstance(d, str) and _ip_kind(d) == "raw":', '    if any(k == "raw" for k in kinds.values()):'],
     ["        if False:", "    if False:"]),
    ("P646", "only the selected record is checked for privacy", "(P646)", IR,
     "    for i, r in enumerate(doc[\"records\"]):\n        why = privacy_problem(r)", "    for i, r in enumerate([]):\n        why = privacy_problem(r)"),
    ("P648", "the self-test takes the first record of a platform, not the proving one", "(P648)", TP,
     "                     and iso.record_problem(r, plat_want, spec) is None), None)", "                     ), None)"),
    ("P635", "C3 blocks --generate again", "(P635)", TP,
     "    return validate(src, True, isolation=False)", "    return validate(src, True)"),
    ("P642", "a platform-only mirror of a shared file is not probed", "(P642)", TP,
     '                if (url, a["size"]) in probed:\n                    continue\n                probed.add((url, a["size"]))',
     '                if a["sha256"] in probed:\n                    continue\n                probed.add(a["sha256"])'),
    ("P643", "a mistyped --only passes", "(P643)", TP,
     "    if only and only not in known:", "    if False:"),
]


def layout(tmp, mutate=None):
    root = tempfile.mkdtemp(dir=tmp)
    for rel in COPY:
        src, dst = os.path.join(ROOT, rel), os.path.join(root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if os.path.isdir(src):
            shutil.copytree(src, dst, ignore=shutil.ignore_patterns("__pycache__", "fixtures"))
        else:
            shutil.copy(src, dst)
    if mutate:
        f, old, new = mutate
        p = os.path.join(root, f)
        text = open(p, encoding="utf-8").read()
        for o, n in (zip(old, new) if isinstance(old, list) else [(old, new)]):
            text = text.replace(o, n, 1)
        open(p, "w", encoding="utf-8").write(text)
    return root


def run(root):
    p = subprocess.run([sys.executable, "-B", os.path.join(root, TP), "--self-test"], capture_output=True, text=True,
                       timeout=1800, cwd=root, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
    return p.returncode, p.stdout + p.stderr


def main():
    only = None
    if "--only" in sys.argv:
        only = set(sys.argv[sys.argv.index("--only") + 1].split(","))
    if "--list" in sys.argv:
        for b in BREAKS:
            print(f"{b[0]}  {b[1]}")
        return 0
    for b in BREAKS:
        src = open(os.path.join(ROOT, b[3]), encoding="utf-8").read()
        for anchor in (b[4] if isinstance(b[4], list) else [b[4]]):
            if src.count(anchor) != 1:
                print(f"✖ {b[0]}: anchor found {src.count(anchor)} times in {b[3]}")
                return 1
    tmp = tempfile.mkdtemp(prefix="pins-breaks-")
    try:
        rc, out = run(layout(tmp))
        if rc != 0:
            print("✖ the unchanged scripts fail their self-test in the mutation layout: breaks would prove nothing\n" + out[-1500:])
            return 1
        print("✔ the unchanged scripts pass in the mutation layout")
        caught = total = 0
        for bid, what, witness, f, old, new in BREAKS:
            if only and bid not in only:
                continue
            total += 1
            rc, out = run(layout(tmp, (f, old, new)))
            failing = [l for l in out.splitlines() if l.startswith("✖")]
            ok = rc != 0 and any(witness in l for l in failing)
            caught += ok
            print(f"{'✔' if ok else '✖'} {bid} {what}: " + ("caught by its witness" if ok else
                  f"NOT caught by its witness (exit {rc}; failing: {failing[:2] or out[-300:]})"))
        print(f"\n{caught}/{total} planted bugs caught by their witnesses")
        return 0 if caught == total else 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
