#!/usr/bin/env python3
"""Deliberate breaks for the r13 toolchain-hint step (0.2.76, follow-up 11).

Copies scripts/ and the three Swift files the test reads into a scratch
directory, applies one mutation at a time, and requires the NAMED test of
scripts/toolchain_hint_migration_test.py to fail there. No build, no binary;
the repository is never modified.

Usage: python3 scripts/toolchain_hint_break_test.py [--only T1,T2] [--verbose] [--check-anchors]
"""
import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PREP = "TelegramConcierge/Services/OpenRouterService+Preparation.swift"
SWIFT = [PREP, "TelegramConcierge/Services/OpenRouterService.swift", "TelegramConcierge/Services/ActiveTurnCompaction.swift"]
MIG = "scripts/toolchain_hint_migration.py"
RULE = "scripts/fixtures/chat-wire/toolchain-hint-r1.json"

# (id label, failing test, [(file, old, new)])
BREAKS = [
    ("T1 the Swift bullet's wording drifts from the reviewed rule", "test_rule_matches_the_source",
     [(PREP, "lists every tool and where it comes from.\\n", "lists every tool.\\n")]),
    ("T2 the bullet moves below the blank line", "test_rule_matches_the_source",
     [(PREP, "use the gh CLI.\n            \\(Self.shellToolsBullet(lane: lane))\n            For simple questions",
       "use the gh CLI.\n\n            \\(Self.shellToolsBullet(lane: lane))For simple questions")]),
    ("T3 the bullet is sent on every platform", "test_rule_matches_the_source",
     [(PREP, '        guard lane == .main, PackPlatform.current != nil else { return "" }\n', '        guard lane == .main else { return "" }\n')]),
    ("T9 the bullet is sent to subagents too", "test_rule_matches_the_source",
     [(PREP, '        guard lane == .main, PackPlatform.current != nil else { return "" }\n', '        guard PackPlatform.current != nil else { return "" }\n')]),
    ("T10 the token estimate builds a prompt without the bullet", "test_rule_matches_the_source",
     [("TelegramConcierge/Services/ActiveTurnCompaction.swift", "persona: persona, editing: editing, lane: .main)", "persona: persona, editing: editing)")]),
    ("T4 an unlisted wire capture may carry the bullet", "test_inventory_changes_fail",
     [(MIG, "        elif ANCHOR in body or MARKER in body:\n            raise RuntimeError(f'{name}: tool-use guidance on an unreviewed wire capture')\n", "")]),
    ("T5 the insertion lands anywhere the anchor is", "test_the_insertion_alone_and_in_context",
     [(MIG, "    if body.count(ANCHOR + FOLLOW) != 1 or body.count(ANCHOR) != 1 or MARKER in body:",
       "    if body.count(ANCHOR) < 1:")]),
    ("T6 the reverse removes a bullet found anywhere", "test_the_insertion_alone_and_in_context",
     [(MIG, "    if body.count(ANCHOR + BULLET + FOLLOW) != 1 or body.count(ANCHOR) != 1 or body.count(MARKER) != 1:",
       "    if body.count(BULLET) != 1:"),
      (MIG, "    return body.replace(ANCHOR + BULLET + FOLLOW, ANCHOR + FOLLOW, 1)", "    return body.replace(BULLET, b'', 1)")]),
    ("T7 a lifecycle capture outside the inventory may carry the bullet", "test_lifecycle_reverse_over_the_frozen_captures",
     [(MIG, "        elif MARKER in body or body.count(ANCHOR) != body.count(ANCHOR + FOLLOW):", "        elif False:")]),
    ("T11 the reverse accepts a second, bare anchor", "test_the_insertion_alone_and_in_context",
     [(MIG, " or body.count(ANCHOR) != 1 or body.count(MARKER) != 1:", " or body.count(MARKER) != 1:")]),
    ("T8 the wire inventory loses a fixture", "test_rule_is_one_exact_insertion",
     [(RULE, '  "anthropic_claude-sonnet-4-10",\n', "")]),
    ("T12 a subagent capture is listed again", "test_rule_is_one_exact_insertion",
     [(RULE, '  "midturn-no-tools-1"\n', '  "midturn-no-tools-1",\n  "subagent-midrun-0"\n')]),
]


def anchors():
    bad = 0
    for label, _, edits in BREAKS:
        for rel, old, new in edits:
            n = (ROOT / rel).read_text().count(old)
            if n != 1 or old == new:
                bad += 1
                print(f"✖ anchor {label}: {rel}: found {n}")
    ids = [b[0].split()[0] for b in BREAKS]
    if len(ids) != len(set(ids)):
        bad += 1
        print("✖ duplicate break ids")
    print(f"{len(BREAKS)} breaks, {bad} bad anchor(s)")
    return 1 if bad else 0


def run_test(tree):
    return subprocess.run([sys.executable, "scripts/toolchain_hint_migration_test.py", "-v"], cwd=tree,
                          capture_output=True, text=True, timeout=600)


def failed_tests(output):
    return {line.split(" ")[0] for line in output.splitlines() if line.endswith("... FAIL") or line.endswith("... ERROR")}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    args = ap.parse_args()
    if args.check_anchors:
        return anchors()
    work = Path(tempfile.mkdtemp(prefix="briglia-toolchain-hint-breaks-"))
    try:
        tree = work / "tree"
        shutil.copytree(ROOT / "scripts", tree / "scripts")
        (tree / PREP).parent.mkdir(parents=True)
        for rel in SWIFT:          # the Swift files the migration test reads
            shutil.copy2(ROOT / rel, tree / rel)
        control = run_test(tree)
        ok = control.returncode == 0
        print(("✔" if ok else "✖") + " positive control: the unmodified copy passes the migration test", flush=True)
        if not ok:
            print((control.stdout + control.stderr)[-3000:])
            return 1
        caught = total = 0
        for label, test, edits in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            originals = {}
            try:
                for rel, old, new in edits:
                    text = originals.setdefault(rel, (tree / rel).read_text())
                    current = (tree / rel).read_text()
                    if current.count(old) != 1:
                        raise RuntimeError(f"break anchor moved: {label}: {rel}")
                    (tree / rel).write_text(current.replace(old, new))
                r = run_test(tree)
                hit = r.returncode != 0 and test in failed_tests(r.stderr + r.stdout)
                print(("✔" if hit else "✖") + f" {label}: {test} fails", flush=True)
                caught += hit
                total += 1
                if not hit and args.verbose:
                    print((r.stdout + r.stderr)[-4000:])
            finally:
                for rel, text in originals.items():
                    (tree / rel).write_text(text)
        print(f"\n{caught}/{total} deliberate breaks caught")
        return 0 if caught == total else 1
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    import os
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
