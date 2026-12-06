#!/usr/bin/env python3
"""Keep test runs away from the real package managers.

A planted bug once re-enabled `brew install ffmpeg` inside a packs selftest,
and the real Homebrew relinked ffmpeg and its dependencies on the
developer's Mac (2026-12-05). Every break-test and selftest runner therefore:

1. puts a shim folder first on PATH with `brew`, `apt-get`, `apt`, `dnf`,
   `pacman` and `sudo` scripts that refuse, print a loud marker and exit 97,
   and names it in the dev-only seam BRIGLIA_PACK_TEST_SHIMS, under which a
   development build resolves those tools only to the shims, never to a host
   copy (PackageManagerGuard in PlatformCompat.swift). Each shim appends
   every call to `calls.log` beside its folder, a path written into the
   script, so a child that drops the environment is still recorded;
2. fails when a mutating call (install, upgrade, link, …; simulations such
   as `apt-get -s` are read-only) shows up where none may: a positive
   control, an unbroken tree (`expect_none`, `run` without
   `--allow-mutating`);
3. on macOS compares the modification times of the Homebrew folders
   (bin, sbin, opt, lib, Cellar, Caskroom and every entry of Cellar,
   Caskroom and opt, under /opt/homebrew and /usr/local where Homebrew lives)
   before and after, and fails on any change (a backstop: the shims are the
   protection).

Selftests started on their own create the same shims themselves
(TestToolShims.swift).

Library use (break runners):

    sys.exit(test_tool_shims.guarded(main))     # shims on, folders compared
    test_tool_shims.take()                        # drop calls so far (before a control)
    test_tool_shims.expect_none("positive control")   # calls since then fail the run

Command-line use (gate steps, scripts run by hand):

    python3 scripts/test_tool_shims.py run [--allow-mutating] -- <command> [args…]

exits with the command's status, or 3 when the command passed but the guard
found a mutating call or a changed Homebrew folder.

    python3 scripts/test_tool_shims.py selftest
"""
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

MARKER = "BRIGLIA-TEST-SHIM"
SHIMMED = ("brew", "apt-get", "apt", "dnf", "pacman", "sudo")
DIR_VAR = "BRIGLIA_PACK_TEST_SHIMS"
REFUSED_STATUS = 97

# Verbs that change what is installed or linked. Anything else (list, info,
# --prefix, --version, config, search, show, policy) is read-only: still
# refused and logged, but not a failure on its own.
MUTATING = {
    "install", "reinstall", "upgrade", "uninstall", "remove", "rm", "purge",
    "autoremove", "link", "unlink", "ln", "update", "tap", "untap", "cleanup",
    "pin", "unpin", "switch", "postinstall", "bundle", "migrate", "dist-upgrade",
    "full-upgrade", "build-dep", "download", "erase", "downgrade",
    "swap", "distro-sync", "makecache", "fetch",
}

# Kept identical to TestToolShims.script(log:) (the selftest checks every
# line without a placeholder appears there).
SHIM_SCRIPT = r"""#!/bin/sh
# Briglia test shim: never the real package manager (scripts/test_tool_shims.py, TestToolShims.swift).
name=$(basename "$0")
tool=$name
kind=read-only
sim=no
for a in "$@"; do
  if [ "$name" = sudo ] && [ "$tool" = sudo ]; then
    case "$a" in
      */brew|brew|*/apt-get|apt-get|*/apt|apt|*/dnf|dnf|*/pacman|pacman) tool=$(basename "$a") ;;
    esac
    continue
  fi
  case "$a" in
    -s|--simulate|--just-print|--no-act|--recon) case "$tool" in apt|apt-get) sim=yes ;; esac ;;
    --dry-run|-n) case "$tool" in apt|apt-get|brew) sim=yes ;; esac ;;
    {verbs}) kind=MUTATING ;;
    -S|-S[!sigl]*|-R*|-U*) if [ "$tool" = pacman ]; then kind=MUTATING; fi ;;
  esac
done
if [ "$sim" = yes ]; then kind=read-only; fi
line="{marker} $kind refused: $name $*"
printf '%s\n' "$line" >&2
printf '%s\n' "$line" >> '{log}'
exit {status}
"""

HOMEBREW_ROOTS = ("/opt/homebrew", "/usr/local")
HOMEBREW_TOP = ("bin", "sbin", "opt", "lib", "Cellar", "Caskroom")
HOMEBREW_DEEP = ("Cellar", "Caskroom", "opt")


def shim_text(log: str) -> str:
    return (SHIM_SCRIPT.replace("{verbs}", "|".join(sorted(MUTATING))).replace("{marker}", MARKER)
            .replace("{log}", log).replace("{status}", str(REFUSED_STATUS)))


def write_shims(folder: pathlib.Path) -> pathlib.Path:
    """Shims in `folder`, logging to `folder/../calls.log`; returns the log."""
    folder.mkdir(parents=True, exist_ok=True)
    log = folder.parent / "calls.log"
    log.touch()
    for name in SHIMMED:
        p = folder / name
        p.write_text(shim_text(str(log)))
        p.chmod(0o755)
    return log


def complete(folder) -> bool:
    """Every shim present and executable, the log a writable regular file."""
    if not folder:
        return False
    d = pathlib.Path(folder)
    log = d.parent / "calls.log"
    if not d.is_dir() or not log.is_file() or log.is_symlink() or not os.access(log, os.W_OK):
        return False
    return all((d / n).is_file() and not (d / n).is_symlink() and os.access(d / n, os.X_OK) for n in SHIMMED)


def homebrew_state(roots=HOMEBREW_ROOTS) -> dict:
    """Modification times (ns) of the Homebrew folders that a brew install,
    link or cleanup changes. Empty off macOS or without Homebrew."""
    state = {}
    if sys.platform != "darwin":
        return state
    for root in roots:
        r = pathlib.Path(root)
        if not (r / "bin" / "brew").exists() and not (r / "Cellar").is_dir():
            continue
        for top in HOMEBREW_TOP:
            d = r / top
            try:
                state[str(d)] = os.lstat(d).st_mtime_ns
            except FileNotFoundError:
                continue
            if top in HOMEBREW_DEEP:
                try:
                    entries = list(os.scandir(d))
                except OSError:
                    continue
                for e in entries:
                    try:
                        state[e.path] = e.stat(follow_symlinks=False).st_mtime_ns
                    except OSError:
                        pass
    return state


def compare_state(before: dict, after: dict) -> list:
    problems = []
    for k in sorted(set(before) | set(after)):
        b, a = before.get(k), after.get(k)
        if b == a:
            continue
        if b is None:
            problems.append(f"Homebrew folder appeared: {k}")
        elif a is None:
            problems.append(f"Homebrew folder disappeared: {k}")
        else:
            problems.append(f"Homebrew folder changed: {k}")
    return problems


class Guard:
    def __init__(self, folder: pathlib.Path, owned: bool, roots=HOMEBREW_ROOTS):
        self.folder, self.owned, self.roots = folder, owned, roots
        self.log = folder.parent / "calls.log"
        self.offset = self.log.stat().st_size if self.log.exists() else 0
        self.before = homebrew_state(roots)
        self.unexpected = []

    @classmethod
    def install(cls, environ=os.environ, roots=HOMEBREW_ROOTS):
        """Create the shims (or reuse an outer runner's complete ones) and
        point PATH and the seam at them in `environ`."""
        inherited = environ.get(DIR_VAR)
        if complete(inherited):
            folder, owned = pathlib.Path(inherited), False
        else:
            folder = pathlib.Path(tempfile.mkdtemp(prefix="briglia-test-shims-")) / "bin"
            write_shims(folder)
            if not complete(folder):
                raise SystemExit(f"✖ {MARKER} guard: could not create complete test shims in {folder}")
            owned = True
        carry(environ, {DIR_VAR: str(folder)})
        return cls(folder, owned, roots)

    def _read_new(self) -> list:
        try:
            with open(self.log, "r", encoding="utf-8", errors="replace") as f:
                f.seek(self.offset)
                data = f.read()
                self.offset = f.tell()
        except OSError as e:
            return [f"{MARKER} MUTATING refused: (the call log could not be read: {e})"]
        return [l for l in data.splitlines() if l.startswith(MARKER)]

    def take(self) -> list:
        """Mutating calls since the last take (read-only ones dropped)."""
        return [l for l in self._read_new() if f"{MARKER} MUTATING" in l]

    def expect_none(self, label: str) -> list:
        """Record mutating calls since the last take as failures of `label`."""
        hits = self.take()
        for h in hits:
            self.unexpected.append(f"{label}: {h}")
        return hits

    def finish(self) -> list:
        problems = list(self.unexpected)
        problems += compare_state(self.before, homebrew_state(self.roots))
        if self.owned:
            shutil.rmtree(self.folder.parent, ignore_errors=True)
        return problems


def carry(env: dict, source=None) -> dict:
    """Put the shims into an environment a script rebuilt (for example one
    that drops every BRIGLIA_* variable before starting Briglia): the seam,
    and the shim folder first on PATH."""
    source = os.environ if source is None else source
    folder = source.get(DIR_VAR)
    if not folder:
        return env
    env[DIR_VAR] = folder
    parts = [p for p in env.get("PATH", "/usr/bin:/bin").split(":") if p and p != folder]
    env["PATH"] = ":".join([folder] + parts)
    return env


def report(problems: list, out=sys.stdout) -> None:
    for p in problems:
        print(f"✖ {MARKER} guard: {p}", file=out)


GUARD = None


def take() -> list:
    """Drop the calls recorded so far (call before a positive control)."""
    return GUARD.take() if GUARD else []


def expect_none(label: str) -> list:
    """After a positive control: any mutating call since `take()` fails the run."""
    return GUARD.expect_none(label) if GUARD else []


def guarded(main, strict: bool = False) -> int:
    """A runner's entry point: shims on for everything it starts, the
    Homebrew folders compared before and after, positive controls checked
    through take()/expect_none(). Selftests the runner starts with BRIGLIA_*
    removed create their own shims and fail their own run on an install
    attempt (TestToolShims.swift)."""
    global GUARD
    GUARD = Guard.install()
    owned = GUARD.owned
    try:
        try:
            rc = main()
        except SystemExit as e:
            rc = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
    finally:
        # strict (an end-to-end script): run on its own, every install
        # attempt fails it; under a runner the calls stay in the runner's
        # log for its own interval check.
        hits = GUARD.take() if owned or not strict else []
        if strict and owned:
            GUARD.unexpected += [f"{sys.argv[0]}: {h}" for h in hits]
            hits = []
        problems = GUARD.finish()
        GUARD = None
        for h in hits:
            print(f"note: {h}")
        report(problems)
    if problems:
        print(f"✖ {MARKER} guard: a control tried to change installed packages, or the Homebrew folders changed")
        return rc if rc else 3
    return rc or 0


def cmd_run(argv: list) -> int:
    allow = False
    if argv and argv[0] == "--allow-mutating":
        allow, argv = True, argv[1:]
    if argv and argv[0] == "--":
        argv = argv[1:]
    if not argv:
        print("usage: test_tool_shims.py run [--allow-mutating] -- <command> [args…]", file=sys.stderr)
        return 64
    env = dict(os.environ)
    guard = Guard.install(env)
    rc = subprocess.call(argv, env=env)
    if allow:
        guard.take()
    else:
        guard.expect_none(argv[0])
    problems = guard.finish()
    report(problems)
    if problems:
        return rc if rc != 0 else 3
    return rc


def cmd_selftest() -> int:
    failures = 0

    def check(label, ok, detail=""):
        nonlocal failures
        print(("✔ " if ok else "✖ ") + label + ("" if ok else f" — {detail}"))
        if not ok:
            failures += 1

    env = {"PATH": "/usr/bin:/bin"}
    g = Guard.install(env, roots=())
    check("PATH starts with the shim folder; the seam names it",
          env["PATH"].split(":")[0] == str(g.folder) and env[DIR_VAR] == str(g.folder), env["PATH"])
    cases = [
        ("brew", ["install", "ffmpeg"], "MUTATING"), ("brew", ["--prefix"], "read-only"),
        ("brew", ["install", "-s", "ffmpeg"], "MUTATING"), ("brew", ["install", "--dry-run", "ffmpeg"], "read-only"),
        ("apt-get", ["-s", "-o", "Debug::NoLocking=true", "dist-upgrade"], "read-only"),
        ("apt-get", ["install", "-y", "x"], "MUTATING"), ("apt", ["upgrade"], "MUTATING"), ("dnf", ["upgrade"], "MUTATING"),
        ("pacman", ["-Ss", "x"], "read-only"), ("pacman", ["-Syu"], "MUTATING"), ("pacman", ["-S", "x"], "MUTATING"),
        ("sudo", ["-n", "true"], "read-only"), ("sudo", ["/x/apt-get", "install", "-y", "x"], "MUTATING"),
        ("sudo", ["/fixture/pacman", "-S", "--noconfirm", "--needed", "ffmpeg"], "MUTATING"),
        ("sudo", ["-n", "/x/apt-get", "-s", "dist-upgrade"], "read-only"), ("sudo", ["-n", "/x/apt-get", "install", "x"], "MUTATING"),
    ]
    for name, args, kind in cases:
        p = subprocess.run([name] + args, env=env, capture_output=True, text=True)
        check(f"shim {name} {' '.join(args)}: {kind}", p.returncode == REFUSED_STATUS and f"{MARKER} {kind} refused: {name}" in p.stderr,
              f"rc={p.returncode} {p.stderr!r}")
    hits = g.take()
    check("take(): exactly the mutating calls", len(hits) == sum(1 for c in cases if c[2] == "MUTATING"), repr(hits))
    # A child that drops the environment is still recorded (the log path is in the script).
    subprocess.run([str(g.folder / "brew"), "upgrade"], env={"PATH": "/usr/bin:/bin"}, capture_output=True)
    g.expect_none("control")
    problems = g.finish()
    check("an install attempt from a child without the environment fails the control",
          len(problems) == 1 and "control" in problems[0], repr(problems))
    check("finish(): owned shim folder removed", not g.folder.exists())

    # Reuse only of complete shims.
    outer_env = {"PATH": "/usr/bin:/bin"}
    outer = Guard.install(outer_env, roots=())
    inner_env = dict(outer_env)
    inner = Guard.install(inner_env, roots=())
    check("nested install reuses complete outer shims", inner.folder == outer.folder and not inner.owned)
    check("PATH carries the shim folder once", inner_env["PATH"].split(":").count(str(outer.folder)) == 1, inner_env["PATH"])
    inner.finish()
    check("an inner finish leaves the outer shims", outer.folder.exists())
    (outer.folder / "apt-get").unlink()
    broken_env = dict(outer_env)
    fresh = Guard.install(broken_env, roots=())
    check("an incomplete inherited folder (apt-get missing) is not reused", fresh.owned and fresh.folder != outer.folder)
    fresh.finish()
    outer.finish()

    # Same script and verbs as the Swift side.
    swift = (pathlib.Path(__file__).resolve().parent.parent / "TelegramConcierge/CLI/TestToolShims.swift").read_text()
    m = re.search(r"static let mutatingVerbs = \[(.*?)\]", swift, re.S)
    swift_verbs = set(re.findall(r'"([^"]+)"', m.group(1))) if m else set()
    check("TestToolShims.swift lists the same mutating verbs", swift_verbs == MUTATING,
          f"only Swift: {sorted(swift_verbs - MUTATING)} only Python: {sorted(MUTATING - swift_verbs)}")
    m = re.search(r"static let names = \[(.*?)\]", swift)
    check("TestToolShims.swift shims the same tools", m is not None and re.findall(r'"([^"]+)"', m.group(1)) == list(SHIMMED))
    swift_lines = {l.strip() for l in swift.splitlines()}
    fixed = [l.strip().replace("\\n", "\\\\n") for l in SHIM_SCRIPT.splitlines() if l.strip() and "{" not in l]
    missing = [l for l in fixed if l not in swift_lines]
    check("every fixed line of the shim script is in TestToolShims.swift", not missing, repr(missing))

    # The Homebrew folder comparison, on a scratch tree.
    with tempfile.TemporaryDirectory() as t:
        root = pathlib.Path(t) / "hb"
        for d in ("bin", "Cellar/ffmpeg", "Cellar/dav1d", "opt", "Caskroom"):
            (root / d).mkdir(parents=True)
        (root / "bin" / "brew").write_text("")
        for d in ("bin", "Cellar/ffmpeg", "Cellar/dav1d", "opt", "Caskroom", "Cellar"):
            os.utime(root / d, (1_000_000, 1_000_000))   # a past time: coarse file-system clocks still see the change
        real_platform = sys.platform
        sys.platform = "darwin"
        try:
            before = homebrew_state((str(root),))
            check("state covers bin and each Cellar entry", str(root / "bin") in before and str(root / "Cellar" / "dav1d") in before, repr(before))
            check("unchanged tree: no problems", compare_state(before, homebrew_state((str(root),))) == [])
            st = os.stat(root / "Cellar" / "ffmpeg")
            os.utime(root / "Cellar" / "ffmpeg", ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))
            (root / "bin" / "python3").symlink_to("x")
            probs = compare_state(before, homebrew_state((str(root),)))
            check("a relinked formula and a changed bin are both reported",
                  any("Cellar/ffmpeg" in p for p in probs) and any(p.endswith("/bin") for p in probs), repr(probs))
        finally:
            sys.platform = real_platform

    # The `run` wrapper and guarded().
    with tempfile.TemporaryDirectory() as t:
        script = pathlib.Path(t) / "s.sh"
        script.write_text("#!/bin/sh\nbrew install ffmpeg >/dev/null 2>&1\nexit 0\n")
        script.chmod(0o755)
        me = str(pathlib.Path(__file__).resolve())
        p = subprocess.run([sys.executable, "-I", me, "run", "--", str(script)], capture_output=True, text=True)
        check("run: a passing command that tried brew install exits 3", p.returncode == 3 and MARKER in p.stdout, p.stdout + p.stderr)
        p = subprocess.run([sys.executable, "-I", me, "run", "--allow-mutating", "--", str(script)], capture_output=True, text=True)
        check("run --allow-mutating: the same command passes", p.returncode == 0, p.stdout + p.stderr)
        script.write_text("#!/bin/sh\nexit 5\n")
        p = subprocess.run([sys.executable, "-I", me, "run", "--", str(script)], capture_output=True, text=True)
        check("run: the command's own failure status is kept", p.returncode == 5, str(p.returncode))
        runner = pathlib.Path(t) / "runner.py"
        runner.write_text(
            "import os, subprocess, sys\n"
            f"sys.path.insert(0, {str(pathlib.Path(me).parent)!r})\n"
            "import test_tool_shims as s\n"
            "def main():\n"
            "    s.take()\n"
            "    subprocess.run(['brew', 'install', 'x'], capture_output=True)\n"
            "    s.expect_none('positive control')\n"
            "    subprocess.run(['brew', 'install', 'y'], capture_output=True)\n"
            "    return 0\n"
            "sys.exit(s.guarded(main))\n")
        p = subprocess.run([sys.executable, "-I", str(runner)], capture_output=True, text=True)
        check("guarded(): an install attempt inside a positive control fails the run; one outside is a note",
              p.returncode == 3 and "positive control" in p.stdout and "note:" in p.stdout and "install y" in p.stdout, p.stdout + p.stderr)

    with tempfile.TemporaryDirectory() as t:
        me = str(pathlib.Path(__file__).resolve())
        e2e = pathlib.Path(t) / "e2e.py"
        e2e.write_text(
            "import subprocess, sys\n"
            f"sys.path.insert(0, {str(pathlib.Path(me).parent)!r})\n"
            "import test_tool_shims as s\n"
            "def main():\n"
            "    subprocess.run(['brew', 'install', 'x'], capture_output=True)\n"
            "    return 0\n"
            "sys.exit(s.guarded(main, strict=True))\n")
        alone = {k: v for k, v in os.environ.items() if k != DIR_VAR}   # "on its own": not under an outer guard
        p = subprocess.run([sys.executable, "-I", str(e2e)], capture_output=True, text=True, env=alone)
        check("guarded(strict): an end-to-end script run on its own fails on an install attempt", p.returncode == 3, p.stdout + p.stderr)
        parent = pathlib.Path(t) / "parent.py"
        parent.write_text(
            "import os, subprocess, sys\n"
            f"sys.path.insert(0, {str(pathlib.Path(me).parent)!r})\n"
            "import test_tool_shims as s\n"
            "def main():\n"
            "    s.take()\n"
            "    env = {k: v for k, v in os.environ.items() if not k.startswith('BRIGLIA_')}\n"
            "    s.carry(env)\n"
            f"    r = subprocess.run([sys.executable, '-I', {str(e2e)!r}], env=env, capture_output=True)\n"
            "    s.expect_none('positive control (e2e)')\n"
            "    return r.returncode\n"
            "sys.exit(s.guarded(main))\n")
        p = subprocess.run([sys.executable, "-I", str(parent)], capture_output=True, text=True, env=alone)
        check("a runner carrying its shims sees an e2e child's install attempt in its positive control",
              p.returncode == 3 and "positive control (e2e)" in p.stdout, p.stdout + p.stderr)

    print(f"\n{'All' if failures == 0 else failures} test-tool shim check(s) {'passed' if failures == 0 else 'FAILED'}")
    return 1 if failures else 0


def main(argv: list) -> int:
    if argv and argv[0] == "run":
        return cmd_run(argv[1:])
    if argv and argv[0] == "selftest":
        return cmd_selftest()
    print(__doc__)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
