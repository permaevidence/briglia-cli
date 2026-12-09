#!/usr/bin/env python3
"""Checks for scripts/break_signals.py (0.2.76, follow-up 8): a planted-bug
runner stopped by SIGINT, SIGTERM or SIGHUP while its "build" runs ends that
build and every process below it, puts the planted file back and removes its
scratch tree, also when a second signal arrives during the clean-up.

The "runner" here is a small script in the shape of the real ones: it plants
a change, starts a child with a grandchild (standing in for `swift build`
and its compilers) and waits for it inside try/finally. Everything lives in
a temporary folder; only processes this test started are signalled.

Usage: python3 scripts/break_signals_test.py
"""
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
FAILS = []

RUNNER = r'''
import os, shutil, subprocess, sys, time
sys.path.insert(0, sys.argv[1])
import break_signals
break_signals.install()
work = sys.argv[2]
victim = os.path.join(work, "victim.swift")
scratch = os.path.join(work, "scratch")
original = open(victim).read()
os.makedirs(scratch)
try:
    open(victim, "w").write("planted")
    # A "build": a shell whose own child (the "compiler") is the grandchild.
    child = subprocess.Popen(["/bin/sh", "-c", "sleep 300 & echo $! > " + os.path.join(work, "grandchild.pid") + "; wait"])
    open(os.path.join(work, "child.pid"), "w").write(str(child.pid))
    subprocess.run(["/bin/sh", "-c", "sleep 300"])   # the runner waits here, like for `swift build`
finally:
    if os.environ.get("SLOW_RESTORE"):
        time.sleep(1.0)                               # a second signal lands during the restore
    open(victim, "w").write(original)
    shutil.rmtree(scratch, ignore_errors=True)
'''


def check(label, ok, detail=""):
    print(("✔ " if ok else "✖ ") + label + ("" if ok or not detail else " — " + str(detail)))
    if not ok:
        FAILS.append(label)


def gone(pid):
    """Absent, or a zombie waiting for its new parent to collect it."""
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return out == "" or out.startswith("Z")


def wait_for(cond, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if cond():
            return True
        time.sleep(0.05)
    return cond()


def case(sig, second=None):
    name = signal.Signals(sig).name + (f" then {signal.Signals(second).name}" if second else "")
    with tempfile.TemporaryDirectory(prefix="break-signals-") as work:
        w = Path(work)
        (w / "victim.swift").write_text("original")
        (w / "runner.py").write_text(RUNNER)
        env = dict(os.environ, SLOW_RESTORE="1") if second else dict(os.environ)
        runner = subprocess.Popen([sys.executable, str(w / "runner.py"), str(HERE), work], env=env,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        ready = wait_for(lambda: (w / "child.pid").exists() and (w / "grandchild.pid").exists()
                         and (w / "victim.swift").read_text() == "planted", 20)
        if not ready:
            runner.kill(); runner.wait()
            check(f"{name}: the stand-in runner started", False, runner.stdout.read())
            return
        child = int((w / "child.pid").read_text())
        grandchild = int((w / "grandchild.pid").read_text().strip())
        os.kill(runner.pid, sig)
        if second:
            time.sleep(0.4)
            os.kill(runner.pid, second)
        try:
            out, _ = runner.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            runner.kill()
            out, _ = runner.communicate()
            check(f"{name}: the runner ended", False, out)
            return
        check(f"{name}: the runner ends with a failure status after the signal", runner.returncode != 0, runner.returncode)
        check(f"{name}: the planted file is put back", (w / "victim.swift").read_text() == "original", (w / "victim.swift").read_text())
        check(f"{name}: the scratch tree is removed", not (w / "scratch").exists())
        check(f"{name}: the build and its own child are ended", wait_for(lambda: gone(child) and gone(grandchild), 5), f"{child} {grandchild}")
        check(f"{name}: the runner says what it is doing", "restoring every planted file" in out, out[-400:])


def main():
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        case(sig)
    case(signal.SIGTERM, second=signal.SIGINT)
    print(f"\nbreak_signals: {'all checks passed' if not FAILS else f'{len(FAILS)} failed'}")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
