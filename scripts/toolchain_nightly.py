#!/usr/bin/env python3
"""Nightly real-download checks of the private toolchain (plan v7.11 §34.5).

On the CI runner itself (never in production): installs every pack of this
platform for real into a temporary store under a private binary name, then

  * the HTML→PDF network-off matrix of the pinned headless shell
    (`__html-pdf-matrix --json`), the record a pin bump commits to
    packs/isolation/chrome-headless-shell.json;
  * the skill-script tests and the known-truth groups with the real engines
    (`--require` on every group, so a skipped group fails);
  * on Linux the Layer-1 additions the product itself would ask for (system
    libraries, the AppArmor profile): the exact commands Briglia prints in its
    structured refusal, run once with the runner's sudo.

Pack payloads stay in the temporary store and are deleted at the end; only
the JSON report and the matrix record are written to the given paths.

  toolchain_nightly.py <briglia binary> --out REPORT.json [--matrix MATRIX.json]
Exit 0 only when every step passed.
"""
import argparse
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
NAME = "briglia-tc-nightly"
LINUX = sys.platform.startswith("linux")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binary")
    ap.add_argument("--out", required=True)
    ap.add_argument("--matrix")
    a = ap.parse_args()
    work = tempfile.mkdtemp(prefix="briglia-nightly-", dir=os.path.expanduser("~"))
    os.chmod(work, 0o700)
    report = {"platform": sys.platform, "steps": []}
    ok = True

    def step(label, cmd, env, timeout=3600, want=0):
        nonlocal ok
        t0 = time.time()
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout, cwd=ROOT)
            rc, out = p.returncode, (p.stdout + p.stderr)
        except subprocess.TimeoutExpired as e:
            rc, out = -1, f"timeout after {timeout} s: {(e.stdout or b'')[-2000:]!r}"
        good = rc == want
        ok &= good
        report["steps"].append({"label": label, "rc": rc, "ok": good, "seconds": round(time.time() - t0, 1), "tail": out[-3000:]})
        print(f"{'✔' if good else '✖'} {label} (exit {rc}, {time.time() - t0:.0f} s)" + ("" if good else "\n" + out[-3000:]), flush=True)
        return rc, out

    try:
        exe = os.path.join(work, NAME)
        shutil.copy2(a.binary, exe)
        for bundle in glob.glob(os.path.join(os.path.dirname(os.path.abspath(a.binary)), "*.resources")) + \
                glob.glob(os.path.join(os.path.dirname(os.path.abspath(a.binary)), "*.bundle")):
            shutil.copytree(bundle, os.path.join(work, os.path.basename(bundle)), symlinks=True)
        home = os.path.join(work, "home")
        os.makedirs(home)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_", "PLAYWRIGHT_"))}
        env.update(HOME=home, CFFIXED_USER_HOME=home, XDG_CONFIG_HOME=os.path.join(home, "c"), XDG_DATA_HOME=os.path.join(home, "d"))
        packs = ["ripgrep", "python", "fonts", "ffmpeg", "chrome-headless-shell", "pandoc"] + (["libreoffice"] if LINUX else [])
        if LINUX:
            packs.remove("ffmpeg")      # the distribution's ffmpeg (provider distro), installed by the job
        for pk in packs:
            step(f"install {pk}", [exe, "toolchain", "install", pk], env, timeout=1800)
        store = os.path.join(home, "d", "briglia-packs")
        py = (glob.glob(os.path.join(store, "python", "*-g*", "python", "bin", "python3")) or [None])[0]
        fonts = (glob.glob(os.path.join(store, "fonts", "*-g*")) or [None])[0]

        if LINUX:
            # The Layer-1 additions exactly as Briglia states them (libraries, AppArmor profile).
            sample = os.path.join(work, "sample.html")
            with open(sample, "w") as f:
                f.write("<!doctype html><p>hello</p>")
            for attempt in range(3):
                pdf = os.path.join(work, f"sample{attempt}.pdf")
                p = subprocess.run([exe, "__html-pdf", sample, pdf], capture_output=True, text=True, env=env, timeout=600)
                res_json = {}
                for cand in (p.stdout.strip(), (p.stdout.strip().splitlines() or [""])[-1]):
                    try:
                        res_json = json.loads(cand)
                        break
                    except ValueError:
                        continue
                cmd = None
                if res_json.get("error") == "missing_system_libraries" and res_json.get("next"):
                    cmd = res_json["next"][0]
                elif res_json.get("cause") == "sandbox_unavailable" and "once with: " in (res_json.get("user_action") or res_json.get("userAction") or ""):
                    cmd = (res_json.get("user_action") or res_json.get("userAction")).split("once with: ", 1)[1]
                report["steps"].append({"label": f"layer-1 probe {attempt}", "rc": p.returncode, "ok": True, "tail": p.stdout[-1500:]})
                if cmd is None:
                    break
                step(f"layer-1 addition as Briglia states it ({cmd.split()[0]} …)", ["bash", "-c", cmd], env, timeout=900)

        mx = a.matrix or os.path.join(work, "matrix.json")
        step("HTML→PDF network-off matrix (production configuration)", [exe, "__html-pdf-matrix", "--json", mx], env, timeout=1800)
        if a.matrix and os.path.exists(mx):
            report["matrix"] = os.path.basename(mx)
        if py:
            step("skill scripts with the pack's Python", [sys.executable, "scripts/skills_scripts_test.py", "--python", py], env, timeout=1800)
            groups = ["pdf", "html", "media", "pandoc"] + (["office"] if LINUX else [])
            kt = [sys.executable, "scripts/skills_known_truth.py", "--python", py, "--briglia", exe,
                  "--groups", ",".join(groups), "--require", ",".join(groups), "--work", os.path.join(work, "kt")]
            if fonts:
                kt += ["--fonts-dir", os.path.join(fonts, "fonts") if os.path.isdir(os.path.join(fonts, "fonts")) else fonts]
            ff = (glob.glob(os.path.join(store, "ffmpeg", "*-g*", "bin", "ffmpeg")) or [shutil.which("ffmpeg")])[0]
            fp = (glob.glob(os.path.join(store, "ffmpeg", "*-g*", "bin", "ffprobe")) or [shutil.which("ffprobe")])[0]
            if ff and fp:
                kt += ["--ffmpeg", ff, "--ffprobe", fp]
            launchers = glob.glob(os.path.join(home, "**", "bin"), recursive=True)
            kenv = dict(env, PATH=os.pathsep.join(launchers + [env.get("PATH", "")]))
            step("known-truth groups " + ",".join(groups), kt, kenv, timeout=3600)
        else:
            step("the python pack is installed", ["false"], env)
    finally:
        with open(a.out, "w") as f:
            json.dump(report, f, indent=1)
        shutil.rmtree(work, ignore_errors=True)
        if sys.platform == "darwin":
            subprocess.run(["defaults", "delete", NAME], capture_output=True)
    print("✔ toolchain nightly: every step passed" if ok else "✖ toolchain nightly: a step failed")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
