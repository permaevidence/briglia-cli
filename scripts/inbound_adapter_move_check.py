#!/usr/bin/env python3
"""Moved-lines checker for the inbound adapter split (phone channel stage S1, commit 1).

Commit 1 of stage S1 must be purely mechanical: the Telegram-specific members
of `ConversationManager+Inbound.swift` (the attachment helpers and
`processUpdate`, base lines 527-1123) are cut from the immutable base
(`6197e201:TelegramConcierge/Services/ConversationManager+Inbound.swift`,
SHA-256 pinned below) and pasted unchanged into the new file
`ConversationManager+TelegramInbound.swift`. Nothing else in Swift changes.

Generated strings, and nothing more:
- the new file's header H = base lines 1-15 (the imports),
- `extension ConversationManager {\\n` and the closing `}\\n`.

One blank separator line of the base (line 1124) is dropped.

This tool builds the EXPECTED bytes of both files from the BASE and compares
the candidate with them (never the other way round). Both sides are pinned
git objects in `--verify-commit`; nothing is compared with the working tree
there.

Modes
  --tree DIR                    candidate working tree against the base object
  --verify-commit C1            the immutable base -> C1 transformation
  --materialize --tree DIR      write the two files the base describes (tooling)
  --selftest                    deliberate breaks: each must be detected
"""
import argparse
import hashlib
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASE_COMMIT = "6197e201ef933abd54083f3a35373ba01331d142"
SERVICES = "TelegramConcierge/Services"
OLD_PATH = SERVICES + "/ConversationManager+Inbound.swift"
NEW_PATH = SERVICES + "/ConversationManager+TelegramInbound.swift"
BASE_SHA256 = "699787e9ffb45b3ba613d286f8b9bdce17ba8a1bd197830891cb724c67fb3203"
BASE_LINES = 1351
HEADER = (1, 15)
MOVED = (527, 1123)
DROPPED_BLANK = 1124
OPENER = "extension ConversationManager {\n"
CLOSER = "}\n"
FIRST_MOVED = "    private func formatMegabytes(_ bytes: Int) -> String {"
LAST_MEMBER = "    func processUpdate(_ update: TelegramUpdate) async {"

# The one test adaptation of commit 1: the deliberate break D22 of
# siwc_break_test.py names the file that holds `processUpdate`.
SIWC_TEST = "scripts/siwc_break_test.py"
SIWC_OLD = ('    ("D22 the paste interceptor is bypassed", "interceptor: a callback paste with nothing waiting", '
            'S + "ConversationManager+Inbound.swift",\n')
SIWC_NEW = ('    ("D22 the paste interceptor is bypassed", "interceptor: a callback paste with nothing waiting", '
            'S + "ConversationManager+TelegramInbound.swift",\n')
SELF = "scripts/inbound_adapter_move_check.py"
ALLOWED_PATHS = {OLD_PATH, NEW_PATH, SIWC_TEST, SELF}


class CheckFailure(Exception):
    pass


def fail(message):
    raise CheckFailure(message)


def git(*args, binary=False):
    out = subprocess.check_output(["git", *args], cwd=ROOT, stderr=subprocess.PIPE)
    return out if binary else out.decode()


def load_base():
    raw = git("show", f"{BASE_COMMIT}:{OLD_PATH}", binary=True)
    return check_base(raw)


def check_base(raw):
    if hashlib.sha256(raw).hexdigest() != BASE_SHA256:
        fail("base bytes do not match the pinned SHA-256")
    text = raw.decode("utf-8")
    if not text.endswith("\n"):
        fail("base does not end with a newline")
    lines = text.split("\n")[:-1]
    if len(lines) != BASE_LINES:
        fail(f"unexpected base line count {len(lines)}")
    if lines[MOVED[0] - 1] != FIRST_MOVED:
        fail("the moved range does not start at the first Telegram attachment helper")
    if lines[MOVED[0] - 2] != "":
        fail("the line before the moved range is not blank")
    if lines[MOVED[1] - 1] != "    }":
        fail("the moved range does not end at a member's closing brace")
    if lines[DROPPED_BLANK - 1] != "":
        fail("the dropped separator line is not blank")
    if lines[HEADER[1]] != OPENER.rstrip("\n"):
        fail("the base header is not followed by the extension opener")
    if LAST_MEMBER not in lines[MOVED[0] - 1:MOVED[1]]:
        fail("processUpdate is not inside the moved range")
    return lines


def expected(lines):
    """(old file bytes, new file bytes) built from the base lines."""
    def join(part):
        return "".join(l + "\n" for l in part)
    old = join(lines[:MOVED[0] - 1]) + join(lines[DROPPED_BLANK:])
    new = join(lines[HEADER[0] - 1:HEADER[1]]) + OPENER + join(lines[MOVED[0] - 1:MOVED[1]]) + CLOSER
    return old.encode("utf-8"), new.encode("utf-8")


def first_difference(want, got):
    w, g = want.split(b"\n"), got.split(b"\n")
    for i, (a, b) in enumerate(zip(w, g), 1):
        if a != b:
            return f"line {i}: expected {a[:90]!r}, found {b[:90]!r}"
    return f"length differs: expected {len(w)} lines, found {len(g)}"


def compare(lines, old_bytes, new_bytes):
    want_old, want_new = expected(lines)
    if old_bytes != want_old:
        fail(f"{OLD_PATH} is not the base minus the moved lines ({first_difference(want_old, old_bytes)})")
    if new_bytes != want_new:
        fail(f"{NEW_PATH} is not header + opener + moved lines + closer ({first_difference(want_new, new_bytes)})")
    # Independent accounting: every base line is in exactly one place.
    old_n = old_bytes.count(b"\n")
    new_n = new_bytes.count(b"\n")
    moved_n = MOVED[1] - MOVED[0] + 1
    if old_n != BASE_LINES - moved_n - 1:
        fail("old file line count is not base - moved - 1")
    if new_n != (HEADER[1] - HEADER[0] + 1) + 1 + moved_n + 1:
        fail("new file line count is not header + opener + moved + closer")


def check_siwc(before, after):
    if before.count(SIWC_OLD) != 1 or SIWC_NEW in before:
        fail("siwc_break_test.py base does not hold the D22 path line exactly once")
    if after != before.replace(SIWC_OLD, SIWC_NEW):
        fail("siwc_break_test.py changed beyond the D22 path line")


def verify_tree(tree):
    lines = load_base()
    tree = Path(tree)
    compare(lines, (tree / OLD_PATH).read_bytes(), (tree / NEW_PATH).read_bytes())
    print(f"OK: {tree} holds the mechanical move (moved lines {MOVED[0]}-{MOVED[1]}, {MOVED[1] - MOVED[0] + 1} lines)")


def verify_commit(c1):
    lines = load_base()
    c1_full = git("rev-parse", "--verify", c1 + "^{commit}").strip()
    parents = git("rev-list", "--parents", "-n", "1", c1_full).split()[1:]
    if parents != [BASE_COMMIT]:
        fail(f"{c1_full} is not a single commit directly on the base {BASE_COMMIT[:8]}")
    changed = {p for p in git("diff", "--name-only", "--no-renames", BASE_COMMIT, c1_full).split("\n") if p}
    if changed != ALLOWED_PATHS:
        fail("commit 1 changes other paths than the move: " + ", ".join(sorted(changed ^ ALLOWED_PATHS)))
    compare(lines, git("show", f"{c1_full}:{OLD_PATH}", binary=True), git("show", f"{c1_full}:{NEW_PATH}", binary=True))
    check_siwc(git("show", f"{BASE_COMMIT}:{SIWC_TEST}"), git("show", f"{c1_full}:{SIWC_TEST}"))
    try:
        git("cat-file", "-e", f"{BASE_COMMIT}:{NEW_PATH}")
        fail("the new file already exists on the base")
    except subprocess.CalledProcessError:
        pass
    print(f"OK: {c1_full[:8]} is the mechanical move on {BASE_COMMIT[:8]} "
          f"(moved lines {MOVED[0]}-{MOVED[1]}, {MOVED[1] - MOVED[0] + 1} lines; 4 paths changed)")


def materialize(tree):
    lines = load_base()
    old, new = expected(lines)
    tree = Path(tree)
    (tree / OLD_PATH).write_bytes(old)
    (tree / NEW_PATH).write_bytes(new)
    print(f"wrote {OLD_PATH} and {NEW_PATH}")


def selftest():
    lines = load_base()
    good_old, good_new = expected(lines)
    compare(lines, good_old, good_new)  # positive control

    def lines_of(b):
        return b.decode("utf-8").split("\n")[:-1]

    def bytes_of(ls):
        return "".join(l + "\n" for l in ls).encode("utf-8")

    old_l, new_l = lines_of(good_old), lines_of(good_new)
    body0 = HEADER[1] + 1  # index of the first moved line in the new file
    breaks = []

    def add(name, old, new):
        breaks.append((name, old, new))

    # 1 one character of a moved line edited
    m = list(new_l); m[body0 + 120] = m[body0 + 120] + " "
    add("a moved line gains a trailing space", good_old, bytes_of(m))
    # 2 a moved line edited inside a string
    idx = next(i for i, l in enumerate(new_l) if "I couldn't transcribe your voice message" in l)
    m = list(new_l); m[idx] = m[idx].replace("couldn't", "could not")
    add("a user-visible text in a moved line is reworded", good_old, bytes_of(m))
    # 3 a moved line also left behind in the old file
    m = list(old_l); m.insert(MOVED[0] - 1, lines[MOVED[0] - 1])
    add("a moved line is left behind in the old file", bytes_of(m), good_new)
    # 4 a moved line dropped from the new file
    m = list(new_l); del m[body0 + 300]
    add("a moved line is missing from the new file", good_old, bytes_of(m))
    # 5 two moved lines swapped
    m = list(new_l); m[body0 + 200], m[body0 + 201] = m[body0 + 201], m[body0 + 200]
    if m != new_l:
        add("two moved lines are swapped", good_old, bytes_of(m))
    # 6 an extra line in the new file
    m = list(new_l); m.insert(body0 + 50, "        error = nil")
    add("an extra statement is added to the new file", good_old, bytes_of(m))
    # 7 the header differs
    m = list(new_l); m[0] = "import Foundation // changed"
    add("the new file's header is not the base header", good_old, bytes_of(m))
    # 8 a kept (not moved) line edited in the old file
    idx = next(i for i, l in enumerate(old_l) if "func dispatchUserTurn(" in l)
    m = list(old_l); m[idx] = m[idx].replace("telegramMessageId: Int? = nil", "telegramMessageId: Int?")
    add("a line that stays is edited in the old file", bytes_of(m), good_new)
    # 9 a kept line removed from the old file
    idx = next(i for i, l in enumerate(old_l) if "inboundDurabilityFailure = true" in l)
    m = list(old_l); del m[idx]
    add("a line that stays is removed from the old file", bytes_of(m), good_new)
    # 10 an access modifier changed on a moved member
    m = list(new_l); m[body0] = m[body0].replace("private func", "func")
    add("a moved member's access modifier is changed", good_old, bytes_of(m))
    # 11 the dropped separator kept
    m = list(old_l); m.insert(MOVED[0] - 1, "")
    add("the dropped blank separator is kept", bytes_of(m), good_new)
    # 12 the closing brace of the extension is missing
    add("the new file's closing brace is missing", good_old, bytes_of(new_l[:-1]))

    caught = 0
    for name, old, new in breaks:
        try:
            compare(lines, old, new)
            print(f"MISSED: {name}")
        except CheckFailure:
            caught += 1
    # 13/14 the test-script adaptation
    base_siwc = git("show", f"{BASE_COMMIT}:{SIWC_TEST}")
    good_siwc = base_siwc.replace(SIWC_OLD, SIWC_NEW)
    check_siwc(base_siwc, good_siwc)  # positive control
    extra = [("siwc_break_test.py is left unchanged", base_siwc),
             ("siwc_break_test.py changes a second line", good_siwc.replace("D22 the paste", "D22 a paste", 1))]
    for name, after in extra:
        try:
            check_siwc(base_siwc, after)
            print(f"MISSED: {name}")
        except CheckFailure:
            caught += 1
    # 15 a wrong base
    try:
        check_base(git("show", f"{BASE_COMMIT}:{OLD_PATH}", binary=True) + b"\n")
        print("MISSED: a base with other bytes")
    except CheckFailure:
        caught += 1
    total = len(breaks) + len(extra) + 1
    print(f"{caught}/{total} deliberate breaks caught")
    if caught != total:
        sys.exit(1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tree")
    ap.add_argument("--verify-commit")
    ap.add_argument("--materialize", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    try:
        if args.selftest:
            selftest()
        elif args.materialize:
            if not args.tree:
                ap.error("--materialize needs --tree")
            materialize(args.tree)
        elif args.verify_commit:
            verify_commit(args.verify_commit)
        elif args.tree:
            verify_tree(args.tree)
        else:
            ap.error("nothing to do")
    except CheckFailure as e:
        print(f"FAIL: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
