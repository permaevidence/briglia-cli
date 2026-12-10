#!/usr/bin/env python3
"""Toolchain release configuration (private toolchain plan §11.2, v7.11 §34.5).

Builds the checked-out commit as a RELEASE (version without `-dev`) in a
temporary copy, then proves every development seam is inert there:

  * `__packs-selftest --release-config`, with every BRIGLIA_PACK_TEST_* seam
    of PacksSelftest.seamKeys set in the environment;
  * `__htmlpdf-selftest --release-config`;
  * on macOS `__macapps-selftest --release-config`;
  * `__skills-requires-selftest` refuses to run in a release build.

The working tree is never modified (the copy comes from `git archive HEAD`).
Every binary runs under a private name with temporary HOME/XDG folders.

  release_config_test.py [--keep]
Exit 0 when every check passes.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import ci_build_jobs  # noqa: E402

VERSION_FILE = "TelegramConcierge/CLI/AdaMain.swift"
VERSION_RE = re.compile(r'^let adaCLIVersion = "([^"]+)-dev"$', re.M)
PRIVATE_NAME = "briglia-tc-relconfig"


def seam_keys():
    src = open(os.path.join(ROOT, "TelegramConcierge/CLI/PacksSelftest.swift"), encoding="utf-8").read()
    m = re.search(r"static let seamKeys = \[(.*?)\]", src, re.S)
    keys = re.findall(r'"(BRIGLIA_PACK_TEST_[A-Z_]+)"', m.group(1) if m else "")
    if not keys:
        raise SystemExit("✖ PacksSelftest.seamKeys not found")
    return keys


def main():
    keep = "--keep" in sys.argv
    work = tempfile.mkdtemp(prefix="briglia-relconfig-")
    ok = True
    try:
        tree = os.path.join(work, "tree")
        os.makedirs(tree)
        tar = os.path.join(work, "head.tar")
        subprocess.run(["git", "-C", ROOT, "archive", "--format=tar", "-o", tar, "HEAD"], check=True)
        subprocess.run(["tar", "-xf", tar, "-C", tree], check=True)   # git's own archive of HEAD (python 3.10 on jammy)
        os.unlink(tar)
        vf = os.path.join(tree, VERSION_FILE)
        text = open(vf, encoding="utf-8").read()
        if not VERSION_RE.search(text):
            print(f"✖ {VERSION_FILE}: the development version line was not found")
            return 1
        open(vf, "w", encoding="utf-8").write(VERSION_RE.sub(lambda m: f'let adaCLIVersion = "{m.group(1)}"', text, count=1))
        build = ["swift", "build"] + ci_build_jobs.linux_jobs()
        print("$ " + " ".join(build) + "   (release version, temporary copy)", flush=True)
        r = subprocess.run(build, cwd=tree)
        if r.returncode != 0:
            print(f"✖ release build failed (exit {r.returncode})")
            return 1
        home = os.path.join(work, "home")
        os.makedirs(home)
        exe = os.path.join(tree, ".build", "debug", PRIVATE_NAME)
        os.link(os.path.join(tree, ".build", "debug", "briglia"), exe)
        base = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_"))}
        base.update(HOME=home, CFFIXED_USER_HOME=home, XDG_CONFIG_HOME=os.path.join(home, "c"),
                    XDG_DATA_HOME=os.path.join(home, "d"), TMPDIR=os.path.join(work, "tmp") + "/")
        os.makedirs(base["TMPDIR"])
        seams = dict(base, **{k: "1" for k in seam_keys()})
        # The Mac app lab's development sign-in issuer (0.2.78): inert too.
        seams["BRIGLIA_DEV_SIWC_ISSUER"] = "http://127.0.0.1:9"
        steps = [("packs selftest --release-config (every pack seam set)", [exe, "__packs-selftest", "--release-config"], seams, 0),
                 ("htmlpdf selftest --release-config", [exe, "__htmlpdf-selftest", "--release-config"], seams, 0),
                 ("skills-requires selftest refuses a release build", [exe, "__skills-requires-selftest"], base, 1),
                 ("the lab pack generator refuses a release build", [exe, "__pack-lab", "--dir", os.path.join(work, "lab"),
                                                                      "--base", "http://127.0.0.1:9"], base, 1)]
        if sys.platform == "darwin":
            steps.insert(2, ("macapps selftest --release-config", [exe, "__macapps-selftest", "--release-config"], seams, 0))
        for label, cmd, env, want in steps:
            p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=600)
            out = (p.stdout + p.stderr).strip()
            good = p.returncode == want and (want == 0 or "development build required" in out)
            ok &= good
            print(f"{'✔' if good else '✖'} {label} (exit {p.returncode})" + ("" if good else f"\n{out[-1500:]}"))
            if not good:
                for _line in [l.strip() for l in str(out).splitlines() if l.lstrip().startswith("✖")][:10]:
                    print("    failing: " + _line[:300])
        lab_left = os.path.exists(os.path.join(work, "lab"))
        ok &= not lab_left
        print(f"{'✖' if lab_left else '✔'} the refused lab pack generator wrote nothing")
        if sys.platform == "darwin":
            subprocess.run(["defaults", "delete", PRIVATE_NAME], capture_output=True)
    finally:
        if not keep:
            shutil.rmtree(work, ignore_errors=True)
    print("✔ toolchain release configuration: all seams inert" if ok else "✖ toolchain release configuration FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
