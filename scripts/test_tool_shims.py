#!/usr/bin/env python3
"""Keep test runs away from the real package managers.

A planted bug once re-enabled `brew install ffmpeg` inside a packs selftest,
and the real Homebrew relinked ffmpeg and its dependencies on the
developer's Mac (2026-12-05). Every break-test and selftest runner therefore:

1. puts a shim folder first on PATH with `brew`, `apt-get`, `apt` and `dnf`
   scripts that refuse, print a loud marker and exit 97, and points
   Briglia's absolute Homebrew lookup at the shim through the dev-only
   seam BRIGLIA_PACK_TEST_BREW (ToolchainService.brewPath);
2. fails when a mutating shim call (install, upgrade, link, …) shows up in
   a run that should never make one (a control run, an unbroken tree);
3. on macOS compares the modification times of the Homebrew folders
   (/opt/homebrew/bin, /opt/homebrew/opt, the Cellar and Caskroom and every
   entry in them; the same under /usr/local where present) before and after,
   and fails on any change.

Library use (break runners):

    guard = test_tool_shims.Guard.install()      # sets os.environ
    ...
    hits = guard.take()                          # mutating calls since the last take
    ...
    problems = guard.finish()                    # [] when clean

Command-line use (gate steps, selftests run by hand):

    python3 scripts/test_tool_shims.py run [--allow-mutating] -- <command> [args…]

exits with the command's status, or 3 when the command passed but the guard
found a mutating shim call or a changed Homebrew folder.

    python3 scripts/test_tool_shims.py selftest

checks the shims and the folder comparison without touching anything real.
"""
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tempfile

MARKER = "BRIGLIA-TEST-SHIM"
SHIMMED = ("brew", "apt-get", "apt", "dnf")
SEAM = "BRIGLIA_PACK_TEST_BREW"
LOG_VAR = "BRIGLIA_TEST_SHIM_LOG"
DIR_VAR = "BRIGLIA_TEST_SHIM_DIR"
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

SHIM_SCRIPT = r"""#!/bin/sh
# Briglia test shim: never the real package manager (scripts/test_tool_shims.py).
name=$(basename "$0")
kind=read-only
for a in "$@"; do
  case "$a" in
    {verbs}) kind=MUTATING; break ;;
  esac
done
line="{marker} $kind refused: $name $*"
printf '%s\n' "$line" >&2
if [ -n "${log_var}" ]; then printf '%s\n' "$line" >> "${log_var}"; fi
exit {status}
"""

HOMEBREW_ROOTS = ("/opt/homebrew", "/usr/local")
HOMEBREW_TOP = ("bin", "sbin", "opt", "Cellar", "Caskroom", "lib")
HOMEBREW_DEEP = ("Cellar", "Caskroom", "opt")


def write_shims(folder: pathlib.Path) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    verbs = "|".join(sorted(MUTATING))
    text = (SHIM_SCRIPT.replace("{verbs}", verbs).replace("{marker}", MARKER)
            .replace("{log_var}", LOG_VAR).replace("{status}", str(REFUSED_STATUS)))
    for name in SHIMMED:
        p = folder / name
        p.write_text(text)
        p.chmod(0o755)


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
    def __init__(self, folder: pathlib.Path, log: pathlib.Path, owned: bool, roots=HOMEBREW_ROOTS):
        self.folder, self.log, self.owned, self.roots = folder, log, owned, roots
        self.offset = 0
        self.before = homebrew_state(roots)
        self.unexpected = []

    @classmethod
    def install(cls, environ=os.environ, roots=HOMEBREW_ROOTS):
        """Create the shims (or reuse an outer runner's) and point PATH and
        the brew seam at them in `environ`."""
        inherited = environ.get(DIR_VAR)
        if inherited and environ.get(LOG_VAR) and pathlib.Path(inherited, "brew").exists():
            folder, log, owned = pathlib.Path(inherited), pathlib.Path(environ[LOG_VAR]), False
        else:
            folder = pathlib.Path(tempfile.mkdtemp(prefix="briglia-test-shims-"))
            write_shims(folder / "bin")
            folder = folder / "bin"
            log = folder.parent / "calls.log"
            log.touch()
            owned = True
        path = environ.get("PATH", "/usr/bin:/bin")
        parts = [p for p in path.split(":") if p and p != str(folder)]
        environ["PATH"] = ":".join([str(folder)] + parts)
        environ[SEAM] = str(folder / "brew")
        environ[DIR_VAR] = str(folder)
        environ[LOG_VAR] = str(log)
        g = cls(folder, log, owned, roots)
        if log.exists():
            g.offset = log.stat().st_size
        return g

    def _read_new(self) -> list:
        try:
            with open(self.log, "r", encoding="utf-8", errors="replace") as f:
                f.seek(self.offset)
                data = f.read()
                self.offset = f.tell()
        except FileNotFoundError:
            return []
        return [l for l in data.splitlines() if l.startswith(MARKER)]

    def take(self) -> list:
        """Mutating shim calls since the last take (read-only ones dropped)."""
        return [l for l in self._read_new() if f"{MARKER} MUTATING" in l]

    def expect_none(self, label: str) -> list:
        """Record mutating calls from a run that must make none."""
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


def carry(env: dict, source=os.environ) -> dict:
    """Put the shims back into an environment a runner rebuilt (for example
    one that drops every BRIGLIA_* variable before starting a selftest)."""
    folder = source.get(DIR_VAR)
    if not folder:
        return env
    for k in (DIR_VAR, LOG_VAR, SEAM):
        if k in source:
            env[k] = source[k]
    parts = [p for p in env.get("PATH", "/usr/bin:/bin").split(":") if p and p != folder]
    env["PATH"] = ":".join([folder] + parts)
    return env


def note(hits: list) -> str:
    """One line for a break runner's per-bug result."""
    if not hits:
        return ""
    return f" [shim refused {len(hits)} package-manager call(s): {hits[0].split('refused: ', 1)[-1][:80]}]"


def report(problems: list, out=sys.stdout) -> None:
    for p in problems:
        print(f"✖ {MARKER} guard: {p}", file=out)


def guarded(main) -> int:
    """A break runner's entry point: shims on for everything it starts, the
    Homebrew folders compared before and after. Selftests started by the
    runner create their own shims (TestToolShims.swift, since runners drop
    BRIGLIA_* variables) and fail their run on any install attempt, so an
    unmodified control run that tries one fails there; calls refused by the
    runner's own shims are listed here."""
    guard = Guard.install()
    try:
        rc = main()
    finally:
        hits = guard.take()
        problems = guard.finish()
        for h in hits:
            print(f"note: {h}")
        report(problems)
    if problems:
        print(f"✖ {MARKER} guard: the Homebrew folders changed during this run; investigate before trusting it")
        return rc if rc else 3
    return rc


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
    hits = guard.take()
    if not allow:
        guard.unexpected += [f"{argv[0]}: {h}" for h in hits]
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
    for name in SHIMMED:
        p = subprocess.run([name, "install", "ffmpeg"], env=env, capture_output=True, text=True)
        check(f"shim {name}: install refused loudly", p.returncode == REFUSED_STATUS and f"{MARKER} MUTATING" in p.stderr,
              f"rc={p.returncode} {p.stderr!r}")
    p = subprocess.run([env[SEAM], "--prefix"], env=env, capture_output=True, text=True)
    check("seam brew: read-only call refused, not mutating", p.returncode == REFUSED_STATUS and "read-only" in p.stderr, p.stderr)
    hits = g.take()
    check("take(): exactly the four mutating calls", len(hits) == 4, repr(hits))
    subprocess.run(["brew", "upgrade"], env=env, capture_output=True)
    g.expect_none("control")
    problems = g.finish()
    check("finish(): an unexpected mutating call is a problem", len(problems) == 1 and "control" in problems[0], repr(problems))
    check("finish(): owned shim folder removed", not g.folder.exists())

    # Nested runners reuse the outer shims and log.
    outer_env = {"PATH": "/usr/bin:/bin"}
    outer = Guard.install(outer_env, roots=())
    inner_env = dict(outer_env)
    inner = Guard.install(inner_env, roots=())
    check("nested install reuses the outer shims", inner.folder == outer.folder and not inner.owned)
    check("PATH carries the shim folder once", inner_env["PATH"].split(":").count(str(outer.folder)) == 1, inner_env["PATH"])
    inner.finish()
    check("an inner finish leaves the outer shims", outer.folder.exists())
    outer.finish()

    # The Homebrew folder comparison, on a scratch tree.
    with tempfile.TemporaryDirectory() as t:
        root = pathlib.Path(t) / "hb"
        for d in ("bin", "Cellar/ffmpeg", "Cellar/dav1d", "opt", "Caskroom"):
            (root / d).mkdir(parents=True)
        (root / "bin" / "brew").write_text("")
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

    # The `run` wrapper's exit status.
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

    # The Swift side (selftests started on their own) uses the same verbs.
    import re
    swift = (pathlib.Path(__file__).resolve().parent.parent / "TelegramConcierge/CLI/TestToolShims.swift").read_text()
    m = re.search(r"static let mutatingVerbs = \[(.*?)\]", swift, re.S)
    swift_verbs = set(re.findall(r'"([^"]+)"', m.group(1))) if m else set()
    check("TestToolShims.swift lists the same mutating verbs", swift_verbs == MUTATING,
          f"only Swift: {sorted(swift_verbs - MUTATING)} only Python: {sorted(MUTATING - swift_verbs)}")
    check("TestToolShims.swift shims the same tools",
          all(f'"{n}"' in swift.split("static let names")[1].split("\n")[0] for n in SHIMMED))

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
