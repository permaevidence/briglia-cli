#!/usr/bin/env python3
"""One section of the smoke test alone, with its preamble and epilogue, as
smoke_test.main runs it: a planted-bug witness, or a quick local check of
one area. CI never runs this; it runs scripts/smoke_test.py.

A failed check is listed at the end as `✖ [<section>] <label>`.

Usage: python3 scripts/smoke_section.py <binary> <section>
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke_test as s  # noqa: E402


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    binary, name = sys.argv[1], sys.argv[2]
    sections = dict(s.SECTIONS)
    if name not in sections:
        sys.exit(f"✖ no smoke section {name!r} (known: {', '.join(sorted(sections))})")
    s.ADA = binary
    s.MODE = "all"
    s._run_part("preamble", "preamble", s._preamble, True)
    s._run_part("section", name, sections[name], True)
    s._run_part("epilogue", "epilogue", s._epilogue, True)
    for fc in s._failed_checks:
        print(f"✖ [{fc['section']}] {fc['label']}")
    print(f"\n{s.passed} passed, {s.failed} failed")
    return 1 if s.failed else 0


if __name__ == "__main__":
    sys.exit(main())
