#!/usr/bin/env python3
"""Stage S9a of the phone channel (plan §14.1 row S9a): the canary run's
captured output.

Runs `__phone-channel-selftest --only manager-canary` (two synthetic keys
followed through their whole life from the phone, every check answered by a
loopback fake provider; the group itself scans the scratch home, the data
and config roots, the phone channel's files, the conversation, the model's
requests and what the phone was shown) and checks what that group cannot see
from inside: its own standard output and error. Every canary carries a marker
that no label or log line of the test contains; the marker must not appear
anywhere in the captured output.

usage: phone_keys_canary_test.py <briglia binary>
Exit 0 when the group passed and the marker is absent; 1 otherwise.
"""
import subprocess
import sys

MARKER = "s9a" + "canary"


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    binary = sys.argv[1]
    run = subprocess.run([binary, "__phone-channel-selftest", "--only", "manager-canary"],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1800)
    out = run.stdout.decode("utf-8", "replace")
    lines = out.splitlines()
    summary = next((line for line in reversed(lines) if "phone channel check" in line), "")
    passed = run.returncode == 0 and summary.startswith("All ") and "FAILED" not in out
    hits = out.count(MARKER)
    checks = sum(1 for line in lines if line.startswith("✔ CN"))
    failed = [line[:160] for line in lines if line.startswith("✖")]
    for line in failed:
        print(line)
    print(f"canary group: rc={run.returncode} :: {summary.strip()} :: {checks} CN checks passed")
    print(f"canary marker in the captured output: {hits} occurrence(s) in {len(out)} bytes")
    ok = passed and hits == 0 and checks >= 14
    print("phone keys canary: PASS" if ok else "phone keys canary: FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
