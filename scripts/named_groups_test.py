#!/usr/bin/env python3
"""The self-test groups that run only when they are named.

Usage: python3 scripts/named_groups_test.py path/to/briglia short|long

A plain run of these selftests leaves the groups below out. Many of them check
that they were started alone, by a program with a private name and in folders
of its own, so each one gets that here, one after the other. Each must end
with its own positive summary. `long` are the two that need several minutes.
Left out on purpose: the second half of manager-kill, and the partners of the
iPhone app's own tests, which wait for a phone (host-computer-*).
"""
import json
import os
import pwd
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import test_tool_shims  # noqa: E402

MAC = sys.platform == "darwin"
PHONE, STAGE4, HOST = "__phone-channel-selftest", "__stage4-selftest", "__host-contract-selftest"
SHORT = [
    (PHONE, "--only", ["host-management-picker-read-controls", "host-management-picker-association-controls",
                       "host-main-picker-controls", "host-main-picker-preparation-controls", "host-main-proposed-hosts",
                       "host-main-picker-refresh", "host-main-picker-hosted", "host-main-enrollment-live",
                       "host-main-store-read", "host-main-directory", "host-extra-picker-live"]),
    ("__phone-transport-selftest", "--only", ["link-persisted-restart", "link-retry-clock", "link-pair-grace"]),
    (STAGE4, "--only", ["host-creation-basis", "peer-migration"]),
    ("__multi-assistant-selftest", "--only", ["ordinary-shared-read", "ordinary-host-read", "ordinary-status-read",
                                              "ordinary-worker-locks", "assistants-upgrade-restart"]),
    ("__siwc-selftest", "--only", ["shared-switch", "account-choice", "menu-account"]),
    (HOST, "--group", ["legacy-provider", "picker-request", "picker-listing", "picker-choice", "picker-owner",
                       "picker-attachment", "picker-restart", "work-choice", "display-roster", "display-offer",
                       "display-activity"]),
    ("__setup-mode-selftest", None, [None]),
]
MAC_ONLY = [   # not in the Linux build
    (STAGE4, "--only", ["local-creation", "local-creation-hosts", "local-deletion", "local-identity", "local-picker",
                        "local-solo-edit", "worker-picker", "worker-public"]),
    (HOST, "--group", ["local-extra-picker", "display-activity-socket"]),
]
LONG = [(PHONE, "--only", ["host-own-runner-saves", "host-own-runner-links"])]
LIMIT = 1200   # seconds for one group; only there for one that hangs
PASSED = re.compile(r"^(?:All [1-9]\d* [\w -]+ checks passed(?: \([\w-]+\))?"
                    r"|([1-9]\d*)/\1 [\w -]+ checks passed|SIWC selftest: ([1-9]\d*)/\2)$", re.M)


def folders(root, *names):
    for name in names:
        (root / name).mkdir(mode=0o700)


def layout(selftest, group, name):
    """The private folders a group insists on: (environment, home, folder to remove, words before the selftest)."""
    before = []
    if group == "display-activity-socket":
        private = Path("/Users/Shared") / f"bp-{secrets.token_hex(4).upper()}-{secrets.token_hex(2)[:3].upper()}"
        home = private / "home"
        folders(private.parent, private.name)
        folders(private, "home")
        folders(home, ".config", ".local", ".local/share", ".local/state", ".cache", "tmp")
        config, data, state, cache, tmp = (home / n for n in (".config", ".local/share", ".local/state", ".cache", "tmp"))
    elif selftest == HOST:
        private = home = Path(tempfile.mkdtemp(prefix="bhc-", dir="/tmp"))
        folders(home, "c", "d", "t")
        config, data, state, cache, tmp = (home / n for n in "cdskt")
    else:
        private = Path(tempfile.mkdtemp(prefix="briglia-iso4.", dir=os.path.realpath("/tmp")))
        tmp = Path(tempfile.mkdtemp(prefix="briglia-iso4.", dir=private))
        home, config, data, state, cache = (tmp / n for n in ("home", "config", "data", "state", "cache"))
        folders(tmp, "home", "config", "data", "state", "cache")
    env = {k: os.environ[k] for k in ("PATH", "LANG", "LC_ALL") if k in os.environ}
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=f"{tmp}/", XDG_CONFIG_HOME=str(config),
               XDG_DATA_HOME=str(data), XDG_STATE_HOME=str(state), XDG_CACHE_HOME=str(cache), BRIGLIA_BLOB_GUARD="1",
               BRIGLIA_TEST_PREFS_SUITE_PREFIX=name + "-", BRIGLIA_RELEASE_TRUST_FILE=str(home / "trust.json"))
    if selftest == "__phone-transport-selftest":
        env["BRIGLIA_EXPERIMENTAL_PROFILES"] = "1"
    if selftest == HOST:
        env.update(BRIGLIA_IGNORE_LEGACY_SETUP_FLAG="1", BRIGLIA_DEV_QUICKSETUP_STUBS="1", BRIGLIA_QUICKSETUP_NO_BROWSER="1",
                   BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP="1", BRIGLIA_TEST_LEASE_GRACE="0.5")
    if group == "work-choice":   # a second assistant, Work, beside a first one whose files must stay as they are
        before = ["--profile", "work"]
        env["BRIGLIA_EXPERIMENTAL_PROFILES"] = "1"
        folders(home, "work-home")
        for base in (config, data):
            folders(base, "briglia", "briglia-profiles", "briglia-profiles/work")
            (base / "briglia/sentinel").write_bytes(secrets.token_bytes(32))
        (config / "briglia/secrets.json").write_text(json.dumps({"computer_web_backend_migrated": "1"}))
        (config / "briglia/secrets.lock").touch()
        (config / "briglia-profiles/work/profile.json").write_text(json.dumps(dict(
            version=1, name="work", displayName="Work", createdAt="2026-01-01T00:00:00Z", homeFolder=str(home / "work-home"))))
    return test_tool_shims.carry(env), home, private, before


def program_copy(program, folder, name):
    """A copy, not a link: the groups compare the path they were started with to the one the system reports."""
    if MAC:
        subprocess.run(["/bin/cp", "-c", str(program), str(folder / name)], check=True)
    else:
        shutil.copyfile(program, folder / name)
    (folder / name).chmod(0o700)
    bundle = program.parent / ("briglia-cli_briglia." + ("bundle" if MAC else "resources"))
    shutil.copytree(bundle, folder / bundle.name, symlinks=True)
    return folder / name


def forget_preferences(name):
    library = Path(pwd.getpwuid(os.getuid()).pw_dir) / "Library"
    for file in (library / "Preferences").glob(name + "*.plist"):
        subprocess.run(["/usr/bin/defaults", "delete", file.stem], capture_output=True)
        file.unlink(missing_ok=True)
    for folder in ("Caches", "HTTPStorages"):
        shutil.rmtree(library / folder / name, ignore_errors=True)


def run(program, selftest, option, group):
    """None when the group passed, otherwise why not."""
    name = "briglia-mw-p" + secrets.token_hex(7)
    env, home, private, before = layout(selftest, group, name)
    # On a Mac not in /tmp: some groups compare their program's path, and Foundation shortens /private/tmp to /tmp.
    image = Path(tempfile.mkdtemp(prefix="briglia-image.", dir="/Users/Shared" if MAC else os.path.realpath("/tmp")))
    try:
        command = [str(program_copy(program, image, name))] + before + [selftest] + ([option, group] if group else [])
        child = subprocess.Popen(command, cwd=home, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, start_new_session=True)
        why = None
        try:
            output = child.communicate(timeout=LIMIT)[0]
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            output = child.communicate()[0]
            why = f"no end after {LIMIT} s"
        text = output.decode("utf-8", "replace")
        if why is None and child.returncode != 0:
            why = f"exit {child.returncode}"
        elif why is None and (re.search(r"^\s*[✖✗]", text, re.M) or not PASSED.search(text)):
            why = "exit 0 without a positive summary, or with a failed check"
        if why:
            print(text, flush=True)
        return why
    finally:
        shutil.rmtree(image, ignore_errors=True)
        shutil.rmtree(private, ignore_errors=True)
        if MAC:
            forget_preferences(name)


def main(argv):
    if len(argv) != 2 or argv[1] not in ("short", "long"):
        sys.exit(__doc__)
    program = Path(argv[0]).resolve()
    chosen = LONG if argv[1] == "long" else SHORT + (MAC_ONLY if MAC else [])
    failed = 0
    for selftest, option, groups in chosen:
        for group in groups:
            began = time.monotonic()
            why = run(program, selftest, option, group)
            failed += why is not None
            print(f"{'✖' if why else '✔'} {selftest} {group or ''} {time.monotonic() - began:.1f} s{': ' + why if why else ''}", flush=True)
    print(f"{failed} named group(s) FAILED" if failed else "All named groups passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
