#!/usr/bin/env python3
"""Run a command as a child subreaper (Linux), reaping every orphan it leaves.

GitHub's job containers run `tail -f /dev/null` as PID 1, which never reaps:
an orphaned test process that dies stays a zombie, and the pack and Office
self-tests that prove a process group is gone would see it alive. Under this
wrapper (PR_SET_CHILD_SUBREAPER) orphans re-parent here and are reaped at
once, as on a normal host. Elsewhere (macOS) it simply runs the command.

  subreaper.py -- <command> [args…]      exits with the command's status
"""
import ctypes
import os
import signal
import subprocess
import sys

PR_SET_CHILD_SUBREAPER = 36


def main():
    argv = sys.argv[1:]
    if argv[:1] == ["--"]:
        argv = argv[1:]
    if not argv:
        print("usage: subreaper.py -- <command> [args…]", file=sys.stderr)
        return 64
    if not sys.platform.startswith("linux"):
        return subprocess.call(argv)
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
        print("subreaper: prctl failed; running without it", file=sys.stderr)
        return subprocess.call(argv)
    child = subprocess.Popen(argv)
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(s, lambda n, f: child.send_signal(n))
    status = None
    while status is None:
        try:
            pid, st = os.waitpid(-1, 0)        # the command or any orphan
        except ChildProcessError:
            break
        except InterruptedError:
            continue
        if pid == child.pid:
            status = os.waitstatus_to_exitcode(st)
    # Reap whatever already ended; leave live descendants to their own tests.
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            break
        if pid == 0:
            break
    return 128 - status if status is not None and status < 0 else (status or 0)


if __name__ == "__main__":
    sys.exit(main())
