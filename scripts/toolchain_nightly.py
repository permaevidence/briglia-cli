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
sys.path.insert(0, HERE)


def platform_id():
    import platform as _p
    m = _p.machine().lower()
    if sys.platform == "darwin":
        return "macos-arm64"
    return "linux-arm64" if m in ("aarch64", "arm64") else "linux-x64"


PACKS = json.load(open(os.path.join(ROOT, "packs", "packs.json"), encoding="utf-8"))
PLATFORM = platform_id()


def provider(pack):
    p = next((x for x in PACKS["packs"] if x["id"] == pack), None)
    return ((p or {}).get("platforms") or {}).get(PLATFORM, {}).get("provider")


def generation(store, pack):
    """The installed generation folder of the pinned version (highest number)."""
    p = next(x for x in PACKS["packs"] if x["id"] == pack)
    gens = [d for d in glob.glob(os.path.join(store, pack, f"{p['version']}-*-g*")) if os.path.isdir(d)]
    return max(gens, key=lambda d: int(d.rsplit("-g", 1)[1]) if d.rsplit("-g", 1)[1].isdigit() else -1) if gens else None


def command(store, pack, name):
    """The pinned member behind a pack command (round-1 review 8): never a
    host copy found on PATH. A distro-provided pack resolves on PATH."""
    if provider(pack) == "distro":
        return shutil.which(name)
    p = next(x for x in PACKS["packs"] if x["id"] == pack)
    cmd = next((c for c in p["platforms"][PLATFORM].get("commands", []) if c["name"] == name), None)
    gen = generation(store, pack)
    if cmd is None or gen is None:
        return None
    path = os.path.join(gen, cmd["member"])
    return path if os.path.isfile(path) and os.access(path, os.X_OK) else None


C3_CHECK = r"""
import json, sys
sys.path.insert(0, "scripts")
import isolation_records as iso, toolchain_pins as tp
rec_path, plat = sys.argv[1:3]
rec = json.load(open(rec_path))
src = json.load(open("packs/packs.json"))
doc = json.load(open(iso.REL))
p = next(x for x in src["packs"] if x["id"] == iso.PACK)
want = {"pack": iso.PACK, "version": p["version"], "platform": plat, "artifactSha256": p["platforms"][plat]["artifacts"][0]["sha256"],
        "pinDigest": tp.pin_digest(p, plat), "isolationConfigId": doc["configIds"][plat]}
why = iso.record_problem(rec, want, doc["cases"])
print("record satisfies C3" if why is None else "record refused by C3: " + why)
sys.exit(0 if why is None else 1)
"""


def stated_command(out):
    """The `sudo …` command a structured pack failure tells the user to run."""
    import re
    for line in out.splitlines():
        if "briglia_pack_failure" not in line:
            continue
        try:
            f = json.loads(line)["briglia_pack_failure"]
        except (ValueError, KeyError, TypeError):
            continue
        m = re.search(r"`(sudo [^`]+)`", f.get("user_action") or "")
        if f.get("user_must_act") and m:
            return m.group(1)
    return None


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
        # Every pack this platform's pin makes private (round-1 review 8):
        # Linux adds chromium and LibreOffice; ffmpeg is the distribution's there.
        packs = [x["id"] for x in PACKS["packs"] if provider(x["id"]) == "private"]
        report["packs"] = packs
        for pk in packs:
            before = ok
            rc, out = step(f"install {pk}", [exe, "toolchain", "install", pk], env, timeout=1800)
            cmd = stated_command(out)
            if rc != 0 and cmd:
                # Briglia names the one system step it needs (e.g. unzip on a
                # bare server): run it as stated, then install again.
                report["steps"][-1]["ok"] = True
                ok = before
                step(f"system step for {pk}, as Briglia states it ({cmd.split()[0]} …)", ["bash", "-c", cmd], env, timeout=900)
                step(f"install {pk} (again)", [exe, "toolchain", "install", pk], env, timeout=1800)
        store = os.path.join(home, "d", "briglia-packs")
        py = command(store, "python", "briglia-python")
        fonts = generation(store, "fonts")

        if LINUX:
            # The Layer-1 additions exactly as Briglia states them in its own
            # structured refusals (libraries for the PDF printer and LibreOffice,
            # the AppArmor profile on Ubuntu 23.10+), run with the runner's sudo.
            html = os.path.join(work, "sample.html")
            with open(html, "w") as f:
                f.write("<!doctype html><p>hello</p>")
            fodt = os.path.join(work, "sample.fodt")
            with open(fodt, "w") as f:
                f.write('<?xml version="1.0"?><office:document xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" '
                        'xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:version="1.3" '
                        'office:mimetype="application/vnd.oasis.opendocument.text"><office:body><office:text><text:p>x</text:p>'
                        '</office:text></office:body></office:document>')
            probes = [("html", lambda n: [exe, "__html-pdf", html, os.path.join(work, f"h{n}.pdf")]),
                      ("office", lambda n: [exe, "__office-convert", fodt, os.path.join(work, f"o{n}.pdf")])]
            for what, argv in probes:
                for attempt in range(3):
                    p = subprocess.run(argv(attempt), capture_output=True, text=True, env=env, timeout=900)
                    res_json = {}
                    for cand in (p.stdout.strip(), (p.stdout.strip().splitlines() or [""])[-1]):
                        try:
                            res_json = json.loads(cand)
                            break
                        except ValueError:
                            continue
                    ua = res_json.get("user_action") or res_json.get("userAction") or ""
                    cmd = None
                    if "missing" in f"{res_json.get('error', '')} {res_json.get('cause', '')}" and res_json.get("next"):
                        cmd = res_json["next"][0]
                    elif res_json.get("cause") == "sandbox_unavailable" and "once with: " in ua:
                        cmd = ua.split("once with: ", 1)[1]
                    report["steps"].append({"label": f"layer-1 probe {what} {attempt}", "rc": p.returncode, "ok": True, "tail": p.stdout[-1500:]})
                    if cmd is None:
                        break
                    step(f"layer-1 addition for {what}, as Briglia states it ({cmd.split()[0]} …)", ["bash", "-c", cmd], env, timeout=900)

        mx = a.matrix or os.path.join(work, "matrix.json")
        step("HTML→PDF network-off matrix (production configuration)", [exe, "__html-pdf-matrix", "--json", mx], env, timeout=1800)
        if a.matrix and os.path.exists(mx):
            report["matrix"] = os.path.basename(mx)
        # The record must satisfy the release gate's own C3 rule, not only the
        # matrix's exit code (a loopback-only run can pass and still not count).
        step("the matrix record satisfies C3 (scripts/isolation_records.py)",
             [sys.executable, "-c", C3_CHECK, mx, PLATFORM], env, timeout=120)
        if LINUX:
            step("LibreOffice fetches nothing (office canary, loopback and own address)",
                 [sys.executable, "scripts/office_canary_test.py", exe, "--store", os.path.join(home, "d")]
                 + (["--python", py] if py else []) + ["--json", os.path.join(os.path.dirname(os.path.abspath(a.out)), "office-canary.json")],
                 env, timeout=3600)
        if py:
            step("skill scripts with the pack's Python", [sys.executable, "scripts/skills_scripts_test.py", "--python", py], env, timeout=1800)
            groups = ["pdf", "html", "media", "pandoc"] + (["office"] if LINUX else [])
            kt = [sys.executable, "scripts/skills_known_truth.py", "--python", py, "--briglia", exe,
                  "--groups", ",".join(groups), "--require", ",".join(groups), "--work", os.path.join(work, "kt")]
            if fonts:
                kt += ["--fonts-dir", os.path.join(fonts, "fonts") if os.path.isdir(os.path.join(fonts, "fonts")) else fonts]
            ff, fp = command(store, "ffmpeg", "ffmpeg"), command(store, "ffmpeg", "ffprobe")
            if ff and fp:
                kt += ["--ffmpeg", ff, "--ffprobe", fp]
            report["engines"] = {"python": py, "fonts": fonts, "ffmpeg": ff, "ffprobe": fp}
            pd = command(store, "pandoc", "pandoc")
            report["engines"]["pandoc"] = pd
            launchers = [os.path.join(home, "d", "briglia", "bin")] + ([os.path.dirname(pd)] if pd else [])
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
