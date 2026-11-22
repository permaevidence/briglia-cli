#!/usr/bin/env python3
"""Stages S9a and S9b of the phone channel (plan §14.1 rows S9a, S9b): the
canary runs' captured output.

Runs `__phone-channel-selftest --only manager-canary` (two synthetic keys
followed through their whole life from the phone, every check answered by a
loopback fake provider; the group itself scans the scratch home, the data
and config roots, the phone channel's files, the conversation, the model's
requests and what the phone was shown) and checks what that group cannot see
from inside: its own standard output and error. Every canary carries a marker
that no label or log line of the test contains; the marker must not appear
anywhere in the captured output.

Stage S9b adds `manager-signin-canary` (a sign-in address whose code is a
canary, sent with `siwc finish`; keys removed with the phone's `remove`),
run and scanned the same way, for its own marker and S9a's.

usage: phone_keys_canary_test.py <briglia binary>
Exit 0 when every group passed and no marker appears; 1 otherwise.
"""
import subprocess
import sys

MARKERS = ["s9a" + "canary", "s9b" + "canary"]
# (group, check prefix, the least number of its checks that must pass)
GROUPS = [("manager-canary", "CN", 14), ("manager-signin-canary", "SC", 8)]


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    binary = sys.argv[1]
    ok = True
    for group, prefix, least in GROUPS:
        run = subprocess.run([binary, "__phone-channel-selftest", "--only", group],
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1800)
        out = run.stdout.decode("utf-8", "replace")
        lines = out.splitlines()
        summary = next((line for line in reversed(lines) if "phone channel check" in line), "")
        passed = run.returncode == 0 and summary.startswith("All ") and "FAILED" not in out
        hits = sum(out.count(marker) for marker in MARKERS)
        checks = sum(1 for line in lines if line.startswith("✔ " + prefix))
        failed = [line[:160] for line in lines if line.startswith("✖")]
        for line in failed:
            print(line)
        print(f"canary group {group}: rc={run.returncode} :: {summary.strip()} :: {checks} {prefix} checks passed")
        print(f"canary markers in the captured output of {group}: {hits} occurrence(s) in {len(out)} bytes")
        ok = ok and passed and hits == 0 and checks >= least
    print("phone keys canary: PASS" if ok else "phone keys canary: FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
