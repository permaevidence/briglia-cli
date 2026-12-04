#!/usr/bin/env python3
"""Nightly flake hunt (CI_PUBLIC_ONLY_PLAN §4.2, rule §3c): repeat the smoke
sections whose selftests produced timing-row failures in recent releases.

Usage: python3 scripts/flake_hunt.py path/to/briglia

The list lives in scripts/fixtures/flake-hunt.json ({"repeat": N, "sections":
[...]}). Each named section of scripts/smoke_test.py runs N times in this one
process, with the same isolation the smoke suite uses (a differently named
hard link of the binary, never `briglia`; private scratch roots inside each
selftest; the throwaway preference domain purged at the end). The release
tier already runs every one of these sections once; this only repeats them.
Exit 1 if any repetition recorded a failed check.
"""
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)


def main(argv):
    if len(argv) != 1:
        print(__doc__)
        return 2
    import smoke_test
    with open(os.path.join(HERE, "fixtures", "flake-hunt.json"), encoding="utf-8") as f:
        spec = json.load(f)
    names = dict(smoke_test.SECTIONS)
    unknown = [s for s in spec["sections"] if s not in names]
    if unknown or not isinstance(spec.get("repeat"), int) or spec["repeat"] < 1:
        print(f"flake-hunt: bad fixture (unknown sections {unknown})")
        return 2
    smoke_test.ADA = smoke_test._smoke_executable(argv[0])
    rows = []
    try:
        for name in spec["sections"]:
            for i in range(1, spec["repeat"] + 1):
                before = smoke_test.failed
                t0 = time.time()
                smoke_test._run_part("section", name, names[name], False)
                bad = smoke_test.failed - before
                rows.append((name, i, bad, time.time() - t0))
                print(f"[flake-hunt] {name} run {i}: {'FAILED ' + str(bad) + ' check(s)' if bad else 'ok'} "
                      f"({time.time() - t0:.1f}s)", flush=True)
    finally:
        smoke_test._purge_smoke_prefs_domain()
    failures = [r for r in rows if r[2]]
    print(f"\nflake-hunt: {len(rows) - len(failures)}/{len(rows)} repetitions clean")
    for name, i, bad, _ in failures:
        print(f"  {name} run {i}: {bad} failed check(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
