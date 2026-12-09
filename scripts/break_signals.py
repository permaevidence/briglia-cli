"""Planted-bug runners: a signal ends the run cleanly (0.2.76, follow-up 8).

On SIGINT, SIGTERM or SIGHUP every process below the runner (its build, its
selftest, their children) is ended first: SIGTERM, then SIGKILL to anything
still there after a short grace. Then KeyboardInterrupt is raised in the
runner's main thread, so its own `finally` blocks put every planted file
back and remove their scratch trees. Further signals are ignored while that
clean-up runs, so a second Ctrl-C cannot cut a restore short.

A runner calls `install()` once, before its main().
"""
import os
import signal
import subprocess
import time

SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
_installed = False


def _table():
    """{ppid: [pid, …]} and the zombies, from one `ps` listing."""
    try:
        out = subprocess.run(["ps", "-A", "-o", "pid=", "-o", "ppid=", "-o", "stat="],
                             capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return {}, set()
    kids, zombies = {}, set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[0].isdigit() and parts[1].isdigit():
            kids.setdefault(int(parts[1]), []).append(int(parts[0]))
            if parts[2].startswith("Z"):
                zombies.add(int(parts[0]))
    return kids, zombies


def descendants(pid):
    """Every live process below `pid`, parents before their children."""
    kids, zombies = _table()
    found, todo = [], [pid]
    while todo:
        for k in kids.get(todo.pop(0), []):
            if k not in found:
                found.append(k)
                todo.append(k)
    return [p for p in found if p not in zombies]


def end_descendants(grace=3.0):
    """SIGTERM to every process below this one (children before their
    parents, so nothing is orphaned first), then SIGKILL to whatever is still
    below it after `grace` seconds. Only processes listed as descendants at
    that moment are signalled, never a pid remembered from earlier."""
    me = os.getpid()
    for p in reversed(descendants(me)):
        try:
            os.kill(p, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline and descendants(me):
        time.sleep(0.1)
    for p in reversed(descendants(me)):
        try:
            os.kill(p, signal.SIGKILL)
        except OSError:
            pass


def install():
    global _installed
    if _installed:
        return
    _installed = True

    def handler(signum, _frame):
        for s in SIGNALS:
            signal.signal(s, signal.SIG_IGN)
        name = signal.Signals(signum).name
        print(f"\n✖ {name}: ending the build and tests, then restoring every planted file…", flush=True)
        end_descendants()
        raise KeyboardInterrupt(name)

    for s in SIGNALS:
        signal.signal(s, handler)
