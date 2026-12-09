#!/usr/bin/env python3
"""Checks for scripts/break_signals.py (0.2.76, follow-up 8).

A planted-bug runner stopped by SIGINT, SIGTERM or SIGHUP must:
- end its "build" and every process in its group, members a parent left behind
  included, and signal nothing outside that group;
- put back every file it changed in the repository (also one changed before the
  runner's own `try`, and also when the signal lands during a restore), keeping
  local edits that were there before the run;
- remove a planted build and every scratch folder it made;
- do all this even when its output is closed, and when a second signal arrives
  during the clean-up.

The "runner" here is a small script in the shape of the real ones, with a fake
repository. Everything lives in a temporary folder whose name holds a space, and
every path reaches the stand-ins as an argument, never inside shell source. The
test signals only its own stand-in runner and its own decoy (its direct
children), and every process of the fixture ends by itself within a minute.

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
import os, shutil, subprocess, sys, tempfile, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import break_signals
work = Path(sys.argv[2]); mode = sys.argv[3]
root = work / "repo"
break_signals.install(root=str(root))
(work / "group").write_text(str(break_signals._state["group"]))
victim = root / "Sources" / "victim.swift"
if mode == "decoy":
    decoy = int(sys.argv[4])
    break_signals.members = lambda group: [decoy]      # a stale listing: the decoy's number, never in the group
if mode == "gap":
    victim.write_text("planted")                       # before the try: only the remembered content can put it back
    (work / "ready").write_text("1")
    time.sleep(60)
scratch = Path(tempfile.mkdtemp(prefix="bs-scratch-", dir=str(work)))
(work / "scratch").write_text(str(scratch))
if mode == "scratch":
    (scratch / "copy").write_text("copy")              # setup outside any try
    (work / "ready").write_text("1")
    time.sleep(60)
original = victim.read_text()
try:
    victim.write_text("planted")
    # A "build": a shell whose own child (the "compiler") is the grandchild.
    child = subprocess.Popen(["/bin/sh", "-c", 'sleep 60 & echo $! > "$1"; wait', "sh", str(work / "grandchild.pid")])
    (work / "child.pid").write_text(str(child.pid))
    if mode == "orphan":
        # A member whose parent leaves at once: reparented, it ignores SIGINT and SIGTERM and stays in the group.
        subprocess.run(["/bin/sh", "-c",
                        '"$2" -c "import signal,time; [signal.signal(s, signal.SIG_IGN) for s in (signal.SIGINT, signal.SIGTERM)]; time.sleep(60)" & echo $! > "$1"',
                        "sh", str(work / "orphan.pid"), sys.executable])
    alone = subprocess.Popen(["/bin/sh", "-c", "sleep 60"], start_new_session=True)
    (work / "alone.pid").write_text(str(alone.pid))
    while not (work / "grandchild.pid").exists():
        time.sleep(0.05)
    (work / "ready").write_text("1")
    subprocess.run(["/bin/sh", "-c", "sleep 1" if mode == "big" else "sleep 60"])   # like `swift build`
finally:
    if mode == "slow":
        (work / "restoring").write_text("1")
        time.sleep(1.0)                                # a second signal lands during the restore
    elif mode == "big":
        (work / "restoring").write_text("1")
        big = original * 100000
        for _ in range(40):                            # the first signal lands during these writes
            victim.write_text(big)
    victim.write_text(original)
    shutil.rmtree(scratch, ignore_errors=True)
    try:
        alone.kill(); alone.wait()                     # the runner's own handle on a child outside the group
    except NameError:
        pass
'''

DECOY = r'''
import signal, sys, time
log = sys.argv[1]
def note(signum, _frame):
    open(log, "a").write(signal.Signals(signum).name + "\n")
signal.signal(signal.SIGTERM, note)
signal.signal(signal.SIGINT, note)
time.sleep(60)
'''


def check(label, ok, detail=""):
    print(("✔ " if ok else "✖ ") + label + ("" if ok or not detail else " — " + str(detail)))
    if not ok:
        FAILS.append(label)


def state(pid):
    """'' when absent, else the ps state (a zombie starts with Z)."""
    return subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()


def gone(pid):
    s = state(pid)
    return s == "" or s.startswith("Z")


def wait_for(cond, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if cond():
            return True
        time.sleep(0.05)
    return cond()


def leftovers(folder):
    return sorted(p.name for p in Path(folder).iterdir() if p.name.startswith(".break-signals-"))


def stop(proc, timeout=15):
    """Bounded: our own child only; SIGTERM runs its clean-up, SIGKILL if it does not end."""
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def case(name, sig, mode="plain", second=None, closed_output=False):
    with tempfile.TemporaryDirectory(prefix="break signals ") as tmp:
        w = Path(tmp)
        repo = w / "repo"
        (repo / "Sources").mkdir(parents=True)
        (repo / ".build" / "debug").mkdir(parents=True)
        (repo / ".build" / "debug" / "briglia").write_text("planted build")
        victim = repo / "Sources" / "victim.swift"
        victim.write_text("original\n// a local edit made before the run\n")
        os.chmod(victim, 0o640)
        before = victim.read_text()
        (w / "runner.py").write_text(RUNNER)
        decoy = None
        args = [sys.executable, str(w / "runner.py"), str(HERE), str(w), mode]
        if mode == "decoy":
            decoy = subprocess.Popen([sys.executable, "-c", DECOY, str(w / "decoy.log")])
            args.append(str(decoy.pid))
        out_path = w / "runner.out"
        if closed_output:
            r, wfd = os.pipe()
            runner = subprocess.Popen(args, stdout=wfd, stderr=wfd)
            os.close(wfd)
        else:
            out = open(out_path, "w")
            runner = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT)
            out.close()
        try:
            marker = "restoring" if mode == "big" else "ready"
            if not wait_for(lambda: (w / marker).exists(), 20):
                stop(runner)
                check(f"{name}: the stand-in runner started", False, out_path.read_text()[-800:] if out_path.exists() else "")
                return
            if closed_output:
                os.close(r)                              # nobody reads the runner's output any more
            group = int((w / "group").read_text())
            child = int((w / "child.pid").read_text()) if (w / "child.pid").exists() else None
            grandchild = int((w / "grandchild.pid").read_text().strip()) if (w / "grandchild.pid").exists() else None
            orphan = int((w / "orphan.pid").read_text().strip()) if (w / "orphan.pid").exists() else None
            alone = int((w / "alone.pid").read_text()) if (w / "alone.pid").exists() else None
            if child:
                check(f"{name}: the build runs in the run's own group", os.getpgid(child) == group, f"{os.getpgid(child)} vs {group}")
            if alone:
                check(f"{name}: a child that starts a session of its own is outside the group", os.getpgid(alone) != group)
            os.kill(runner.pid, sig)
            if second:
                wait_for(lambda: (w / "restoring").exists(), 10)    # the clean-up has reached the restore
                os.kill(runner.pid, second)
            try:
                runner.wait(timeout=40)
            except subprocess.TimeoutExpired:
                stop(runner)
                check(f"{name}: the runner ended", False)
                return
            text = "" if closed_output else out_path.read_text()
            check(f"{name}: the runner ends with a failure status after the signal", runner.returncode != 0, runner.returncode)
            check(f"{name}: the file is back as it was before the run, local edit included",
                  victim.read_text() == before and (victim.stat().st_mode & 0o777) == 0o640,
                  repr(victim.read_text()[:60]))
            check(f"{name}: no temporary file is left beside it", not leftovers(victim.parent), leftovers(victim.parent))
            scratch = Path((w / "scratch").read_text()) if (w / "scratch").exists() else None
            check(f"{name}: the scratch folder is removed", scratch is None or not scratch.exists(), scratch)
            if mode == "scratch":
                check(f"{name}: a run that wrote no source keeps the build", (repo / ".build" / "debug" / "briglia").exists())
            else:
                check(f"{name}: the planted build is removed", not (repo / ".build" / "debug" / "briglia").exists())
            if child:
                check(f"{name}: the build and its own child are ended", wait_for(lambda: gone(child) and gone(grandchild), 5),
                      f"{child}:{state(child)} {grandchild}:{state(grandchild)}")
            if orphan:
                check(f"{name}: a member that ignores SIGINT and SIGTERM after its parent left is ended", wait_for(lambda: gone(orphan), 5),
                      f"{orphan}:{state(orphan)}")
            if alone and mode != "big":
                # (In "big" the signal cuts the runner's own finally short, so its own kill of that child
                # never runs: a child outside the group is the runner's to end; it ends by itself in 60 s.)
                check(f"{name}: the runner's own clean-up ends its child outside the group", wait_for(lambda: gone(alone), 5))
            if decoy:
                check(f"{name}: a process outside the group gets no signal, though the listing named it",
                      decoy.poll() is None and not (w / "decoy.log").exists(),
                      (w / "decoy.log").read_text() if (w / "decoy.log").exists() else f"exit {decoy.poll()}")
            if not closed_output:
                check(f"{name}: the runner says what it is doing", "restoring every planted file" in text, text[-400:])
        finally:
            stop(runner)
            if decoy is not None:
                decoy.kill()
                decoy.wait()


def write_checks():
    """The atomic write keeps what write_text and write_bytes did, for plain files and for links."""
    code = r'''
import os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import break_signals
w = Path(sys.argv[2])
break_signals.install(root=str(w))
f = w / "a.txt"; f.write_text("x"); os.chmod(f, 0o604)
n = f.write_text("héllo\n", encoding="utf-8")
print("mode", oct(f.stat().st_mode & 0o777), "bytes", f.read_bytes() == "héllo\n".encode(), "count", n)
g = w / "new.bin"; g.write_bytes(b"\x00\x01")
print("new", oct(g.stat().st_mode & 0o777), g.read_bytes() == b"\x00\x01")
t = w / "target.txt"; t.write_text("t"); l = w / "link.txt"; os.symlink(t, l)
l.write_text("through")
print("link", os.path.islink(l), t.read_text())
print("left", sorted(p.name for p in w.iterdir() if p.name.startswith(".break-signals-")))
import subprocess, time
t0 = time.monotonic()
r = subprocess.run(["/bin/cat"], capture_output=True, timeout=20)   # the runner's own input stays open
print("stdin", r.returncode, round(time.monotonic() - t0) < 5)
fed = subprocess.run(["/bin/cat"], input=b"fed", capture_output=True, timeout=20)
print("input", fed.stdout == b"fed")
'''
    with tempfile.TemporaryDirectory(prefix="break signals ") as tmp:
        (Path(tmp) / "w.py").write_text(code)
        held_r, held_w = os.pipe()               # the runner's input: open, never written, closed only at the end
        try:
            p = subprocess.Popen([sys.executable, str(Path(tmp) / "w.py"), str(HERE), tmp], stdin=held_r,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            os.close(held_r)
            try:
                o_, e_ = p.communicate(timeout=60)
            except subprocess.TimeoutExpired:
                p.kill()
                o_, e_ = p.communicate()
        finally:
            os.close(held_w)
        r = subprocess.CompletedProcess(p.args, p.returncode, o_, e_)
        o = r.stdout
        umask = os.umask(0o022)
        os.umask(umask)
        check("write_text: same bytes and return value, the file keeps its mode", "mode 0o604 bytes True count 6" in o, o + r.stderr)
        check("write_bytes: a new file gets the ordinary mode", f"new {oct(0o666 & ~umask)} True" in o, o)
        check("a link is written through, as before", "link True through" in o, o)
        check("no temporary file is left", "left []" in o, o)
        check("a child of the run reads /dev/null unless given an input", "stdin 0 True" in o, o + r.stderr)
        check("a child given an input still gets it", "input True" in o, o)


def runner_checks():
    """Every planted-bug runner installs the shared handling before main(), and none registers a handler of its
    own for SIGINT, SIGTERM or SIGHUP, which would skip the group's end and the restore (round-1 note 3)."""
    import ast
    runners = sorted(HERE.glob("*_break_test.py"))
    check("the planted-bug runners are found", len(runners) >= 20, len(runners))
    for path in runners:
        tree = ast.parse(path.read_text(), str(path))
        installs = own = 0
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Attribute):
                continue
            f = node.func
            if f.attr == "install" and isinstance(f.value, ast.Name) and f.value.id == "break_signals":
                installs += 1
            if f.attr == "signal" and isinstance(f.value, ast.Name) and f.value.id == "signal" and node.args:
                first = node.args[0]
                named = first.attr if isinstance(first, ast.Attribute) else None
                if named is None or named in ("SIGINT", "SIGTERM", "SIGHUP"):
                    own += 1
        check(f"{path.name}: installs the shared handling once and keeps it", installs == 1 and own == 0,
              f"install() {installs}x, own handlers {own}")


def main():
    runner_checks()
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        case(signal.Signals(sig).name, sig)
    case("SIGTERM then SIGINT during the restore", signal.SIGTERM, mode="slow", second=signal.SIGINT)
    case("signal during the runner's own restore writes", signal.SIGTERM, mode="big")
    case("planted before the runner's try", signal.SIGTERM, mode="gap")
    case("scratch made before the runner's try", signal.SIGTERM, mode="scratch")
    case("a member that ignores SIGINT and SIGTERM", signal.SIGTERM, mode="orphan")
    case("a stale listing naming another process", signal.SIGTERM, mode="decoy")
    case("closed output", signal.SIGTERM, closed_output=True)
    write_checks()
    print(f"\nbreak_signals: {'all checks passed' if not FAILS else f'{len(FAILS)} failed'}")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
