#!/usr/bin/env python3
"""Refuse to run a harness that launches Briglia binaries unless it is isolated.

On macOS `UserDefaults.standard` of a non-bundled executable uses the domain of
its process name: a binary named `briglia` reads and writes the live
assistant's ~/Library/Preferences/briglia.plist whatever XDG/HOME say (the
2026-12-05 incident: a wire run outside the wrapper added a key to Bree's
preferences). Harnesses that build and launch `.../briglia` therefore require,
on a Mac outside CI:
  - every Briglia launch rewritten to a private name (the privname4 wrapper
    that ~/.cache/briglia-phone-polish/iso.sh puts around `python3 <driver>`),
  - XDG_CONFIG_HOME and XDG_DATA_HOME set, and not the real ~/.config and
    ~/.local/share.
CI runners (GITHUB_ACTIONS=true) and other platforms have no live assistant.
"""
import os
import subprocess
import sys

HINT = "run it as: ~/.cache/briglia-phone-polish/iso.sh python3 " 


def problems(environ=None, platform=None, popen=None, home=None):
    env = os.environ if environ is None else environ
    if (platform or sys.platform) != "darwin" or env.get("GITHUB_ACTIONS") == "true":
        return []
    out = []
    popen = popen or subprocess.Popen
    if getattr(popen, "__name__", "") != "_PrivatePopen":
        out.append("Briglia binaries would run under the name `briglia` (the live assistant's preferences domain)")
    home = home or os.path.expanduser("~")
    real = {"XDG_CONFIG_HOME": os.path.join(home, ".config"), "XDG_DATA_HOME": os.path.join(home, ".local", "share")}
    for key, live in real.items():
        value = env.get(key)
        if not value:
            out.append(f"{key} is not set (the real {live} would be used)")
        elif os.path.realpath(value) == os.path.realpath(live):
            out.append(f"{key} points at the real {live}")
    return out


def require(script):
    found = problems()
    if found:
        sys.stderr.write("REFUSED: this harness is not isolated and would touch the live Briglia:\n")
        for p in found:
            sys.stderr.write(f"  - {p}\n")
        sys.stderr.write(f"Nothing was built or launched; {HINT}{script} ...\n")
        sys.exit(2)


if __name__ == "__main__":
    # Self-test (no launches).
    class _PrivatePopen:  # noqa: N801  (the wrapper's class name is the signal)
        pass
    h = "/Users/x"
    ok_env = {"XDG_CONFIG_HOME": "/tmp/a", "XDG_DATA_HOME": "/tmp/b"}
    cases = [
        ("isolated", problems(ok_env, "darwin", _PrivatePopen, h) == []),
        ("plain Popen refused", len(problems(ok_env, "darwin", subprocess.Popen, h)) == 1),
        ("unset XDG refused", len(problems({}, "darwin", _PrivatePopen, h)) == 2),
        ("real XDG refused", len(problems({"XDG_CONFIG_HOME": h + "/.config", "XDG_DATA_HOME": h + "/.local/share"}, "darwin", _PrivatePopen, h)) == 2),
        ("linux not checked", problems({}, "linux", subprocess.Popen, h) == []),
        ("CI not checked", problems({"GITHUB_ACTIONS": "true"}, "darwin", subprocess.Popen, h) == []),
    ]
    bad = [n for n, ok in cases if not ok]
    for n, ok in cases:
        print(("✔ " if ok else "✖ ") + n)
    sys.exit(1 if bad else 0)
