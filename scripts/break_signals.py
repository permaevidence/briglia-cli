"""Planted-bug runners: a signal ends the run cleanly (0.2.76, follow-up 8).

A runner calls `install()` once, before its main(). From then on:

- **Everything the runner starts runs in one process group of its own.** A
  small keeper process leads a new process group, and every child the runner
  starts through `subprocess` joins it, unless the caller chose a session or
  group of its own; unless the caller gave one, such a child reads its input
  from /dev/null (a group in the background of a terminal must not read from
  it). The keeper stays the runner's child, and is collected only
  after the clean-up, so the group's number cannot belong to any other process
  while the runner may signal it. Signals go to that group only, never to a
  process id read from a listing. A process that starts a session or group of
  its own leaves the group and is not signalled.
- **Writes are atomic, and the first content of every file the run writes in
  the repository is remembered.**
  - `Path.write_text` and `Path.write_bytes` write a temporary file beside the
    target and rename it into place, keeping the mode. An interruption never
    leaves a file truncated or half written.
  - Before the first write to an existing file under the repository (outside
    `.build` and `.git`), its content is remembered.
  - A link, or anything that is not a plain file, is written as before.
- **Scratch folders made with `tempfile.mkdtemp` are noted.** Any still present
  when an interrupted run exits are removed, including one made before the
  runner's own `try` began.

On SIGINT, SIGTERM or SIGHUP the runner:
1. ignores further signals, so a second Ctrl-C cannot cut the clean-up short;
2. says what it does, when it can. A closed output does not stop the clean-up:
   later output then goes to /dev/null;
3. sends SIGINT to the group (as a terminal's Ctrl-C does), then SIGTERM, each
   followed by up to 2 s for its members to end, then SIGKILL. That reaches
   members whose parent left them behind too, since they stay in the group;
4. puts every remembered file back to its first content. When the run wrote a
   Swift source in the repository, it removes the repository's
   `.build/debug/briglia`, so no planted build can still run; the next build
   makes it again;
5. raises KeyboardInterrupt in the main thread, so the runner's own `finally`
   blocks run. Their restores find the files already put back.
"""
import atexit
import os
import pathlib
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
GRACE = 2.0
MAX_REMEMBERED = 64 << 20

_state = {"installed": False, "root": None, "umask": 0o022, "base_popen": None, "keeper": None,
          "group": None, "journal": {}, "scratch": [], "interrupted": False}

_KEEPER = r'''
import os, signal, time
for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(s, signal.SIG_IGN)
parent = os.getppid()
while os.getppid() == parent:
    time.sleep(0.5)
'''


def _say(text):
    """Best effort: a closed output must not stop the clean-up, nor the runner's own later output."""
    try:
        print(text, flush=True)
    except Exception:
        try:
            devnull = open(os.devnull, "w")
            sys.stdout = devnull
            sys.stderr = devnull
        except OSError:
            pass


def _umask():
    old = os.umask(0o022)
    os.umask(old)
    return old


# --- the group ------------------------------------------------------------------------------------

def _start_keeper():
    kw = dict(stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, close_fds=True)
    if sys.version_info >= (3, 11):
        kw["process_group"] = 0
    else:
        kw["preexec_fn"] = lambda: os.setpgid(0, 0)
    try:
        keeper = _state["base_popen"]([sys.executable, "-c", _KEEPER], **kw)
    except Exception as e:
        _say(f"· break_signals: no process group for this run ({e}); a signal then ends nothing it started")
        return
    try:
        led = os.getpgid(keeper.pid) == keeper.pid
    except OSError:
        led = False
    if not led:
        keeper.kill()
        keeper.wait()
        _say("· break_signals: the keeper does not lead a group; a signal then ends nothing this run started")
        return
    _state["keeper"], _state["group"] = keeper, keeper.pid


def _usable_group():
    keeper, group = _state["keeper"], _state["group"]
    if group is None or keeper is None or keeper.poll() is not None:
        return None
    return group


def _patch_popen():
    base = subprocess.Popen
    _state["base_popen"] = base

    class GroupedPopen(base):
        def __init__(self, *args, **kwargs):
            group = _usable_group()
            if (group is not None and not kwargs.get("start_new_session")
                    and kwargs.get("process_group") in (None, -1) and kwargs.get("preexec_fn") is None):
                if sys.version_info >= (3, 11):
                    kwargs["process_group"] = group
                else:
                    kwargs["preexec_fn"] = lambda: os.setpgid(0, group)
                if "stdin" not in kwargs and len(args) < 4:     # stdin is Popen's fourth parameter
                    kwargs["stdin"] = subprocess.DEVNULL
            super().__init__(*args, **kwargs)

    subprocess.Popen = GroupedPopen


def members(group):
    """Live processes in the group, the keeper aside. Only used to know whether to keep waiting."""
    try:
        p = _state["base_popen"](["ps", "-A", "-o", "pid=", "-o", "pgid=", "-o", "stat="], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        out, _ = p.communicate(timeout=10)
    except Exception:
        return []
    keeper = _state["keeper"].pid if _state["keeper"] else None
    found = []
    for line in out.splitlines():
        parts = line.split()
        if (len(parts) >= 3 and parts[0].isdigit() and parts[1] == str(group)
                and int(parts[0]) != keeper and not parts[2].startswith("Z")):
            found.append(int(parts[0]))
    return found


def end_group(grace=GRACE):
    """SIGINT, then SIGTERM, to the group, each followed by up to `grace` seconds for its members to end, then
    SIGKILL to the group. The keeper (which ignores the first two) is collected last, so the group's number
    stays this run's until no signal is left to send."""
    group, keeper = _state["group"], _state["keeper"]
    _state["group"] = None                     # children started from now on run outside it
    if group is None:
        return
    for sig in (signal.SIGINT, signal.SIGTERM):
        if not members(group):
            break
        try:
            os.killpg(group, sig)
        except OSError:
            pass
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline and members(group):
            time.sleep(0.1)
    try:
        os.killpg(group, signal.SIGKILL)       # the keeper too: it is still ours, so the number is still reserved
    except OSError:
        pass
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline and members(group):
        time.sleep(0.05)
    try:
        keeper.wait(timeout=5)
    except Exception:
        pass


# --- writes ---------------------------------------------------------------------------------------

def _remember(path):
    root = _state["root"]
    if root is None:
        return
    try:
        full = os.path.realpath(path)
    except OSError:
        return
    if not full.startswith(root + os.sep) or full in _state["journal"]:
        return
    rel = full[len(root) + 1:]
    if rel.split(os.sep, 1)[0] in (".build", ".git"):
        return
    try:
        st = os.lstat(full)
        if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_REMEMBERED:
            return
        with open(full, "rb") as f:
            data = f.read()
    except OSError:
        return
    _state["journal"][full] = (data, stat.S_IMODE(st.st_mode))


def _atomic(original):
    def write(self, *args, **kwargs):
        target = os.fspath(self)
        _remember(target)
        try:
            st = os.lstat(target)
        except FileNotFoundError:
            st = None
        except OSError:
            return original(self, *args, **kwargs)
        if st is not None and not stat.S_ISREG(st.st_mode):
            return original(self, *args, **kwargs)      # a link or a special file: written as before
        folder = os.path.dirname(os.path.abspath(target))
        try:
            fd, tmp = tempfile.mkstemp(prefix=".break-signals-", dir=folder)
        except OSError:
            return original(self, *args, **kwargs)
        os.close(fd)
        try:
            result = original(pathlib.Path(tmp), *args, **kwargs)
            os.chmod(tmp, stat.S_IMODE(st.st_mode) if st is not None else (0o666 & ~_state["umask"]))
            os.replace(tmp, target)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        return result
    write.__name__ = original.__name__
    write.__doc__ = original.__doc__
    return write


def restore_remembered():
    """Every remembered file back to its first content (atomically). Returns the paths put back."""
    back = []
    for full, (data, mode) in list(_state["journal"].items()):
        try:
            with open(full, "rb") as f:
                if f.read() == data:
                    continue
        except OSError:
            pass
        tmp = None
        try:
            fd, tmp = tempfile.mkstemp(prefix=".break-signals-", dir=os.path.dirname(full))
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            os.chmod(tmp, mode)
            os.replace(tmp, full)
            back.append(full)
        except OSError as e:
            _say(f"✖ could not put back {full}: {e}")
            if tmp:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
    return back


def remove_planted_build():
    """When this run wrote a Swift source in the repository, its build may hold the planted code."""
    root = _state["root"]
    if root is None or not any(p.endswith(".swift") for p in _state["journal"]):
        return False
    product = os.path.join(root, ".build", "debug", "briglia")
    try:
        os.unlink(product)
        return True
    except OSError:
        return False


# --- scratch folders ------------------------------------------------------------------------------

def _patch_mkdtemp():
    original = tempfile.mkdtemp

    def mkdtemp(*args, **kwargs):
        path = original(*args, **kwargs)
        _state["scratch"].append(path)
        return path

    tempfile.mkdtemp = mkdtemp


def _remove_scratch():
    for path in _state["scratch"]:
        shutil.rmtree(path, ignore_errors=True)


# --- the handler ----------------------------------------------------------------------------------

def _handler(signum, _frame):
    for s in SIGNALS:
        try:
            signal.signal(s, signal.SIG_IGN)
        except (OSError, ValueError):
            pass
    _state["interrupted"] = True
    name = signal.Signals(signum).name
    _say(f"\n✖ {name}: ending the build and tests, then restoring every planted file…")
    end_group()
    for full in restore_remembered():
        _say(f"  put back {os.path.relpath(full, _state['root'])}")
    if remove_planted_build():
        _say("  removed .build/debug/briglia (it may hold a planted change; the next build makes it again)")
    atexit.register(_remove_scratch)
    raise KeyboardInterrupt(name)


def install(root=None):
    """Once, before the runner's main(). `root` is the repository (default: this file's parent folder's parent)."""
    if _state["installed"]:
        return
    _state["installed"] = True
    base = root if root is not None else os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir)
    _state["root"] = os.path.realpath(base)
    _state["umask"] = _umask()
    _patch_popen()
    _start_keeper()
    pathlib.Path.write_text = _atomic(pathlib.Path.write_text)
    pathlib.Path.write_bytes = _atomic(pathlib.Path.write_bytes)
    _patch_mkdtemp()
    for s in SIGNALS:
        signal.signal(s, _handler)
