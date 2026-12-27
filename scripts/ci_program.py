#!/usr/bin/env python3
"""Hand macOS part 1's test program to the other macOS parts of the same run.

    ci_program.py pack --out briglia-ci-test-program-macos.tar.gz   (part 1)
    ci_program.py get                                      (Build of the others)

OFF unless the repository variable CI_SHARED_PROGRAM is 'true'. Off means that
part 1 skips `pack` and its upload, so no such artifact exists, and that `get`
receives an empty SHARED_PROGRAM_TOKEN and is exactly `swift build`.

On, `get` takes the program from this very run: the artifact must belong to
this run and commit, and the program must match the checksum packed with it.
The other parts run comparisons first, so it's usually there; otherwise they
wait for it, at most WAIT_SECONDS. Whatever is missing or wrong, `get` says so
and builds. Sharing saves time and never decides whether a test runs.

A taken program leaves .build/ci-program.json. smoke_test.py copies it into the
report, and smoke_coverage.py checks it against part 1's report.

These are debug builds for tests. release-signed.yml builds its own programs
and never reads one of these (scripts/ci_inventory_test.py checks that).
"""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile

from smoke_coverage import GitHubFetcher, Refused

ARTIFACT = "briglia-ci-test-program-macos"
MEMBER = ARTIFACT + ".tar.gz"
MARKER = os.path.join(".build", "ci-program.json")
WAIT_SECONDS = 8 * 60
POLL_SECONDS = 15
MAX_BYTES = 1 << 30


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def this_run(root):
    """What the program has to come from. The path counts: it's compiled in."""
    head = subprocess.run(["git", "-C", root, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    commit = os.environ["GITHUB_SHA"]
    if head != commit:
        raise Refused(f"the checkout is at {head or 'no commit'}, the run is for {commit}")
    return {"commit": commit, "run_id": int(os.environ["GITHUB_RUN_ID"]), "root": os.path.realpath(root)}


def pack(out, root="."):
    """The program, the resource bundles beside it and the .build/debug link."""
    run = this_run(root)
    link = os.readlink(os.path.join(root, ".build", "debug"))
    folder = os.path.join(root, ".build", link)
    names = ["briglia"] + sorted(n for n in os.listdir(folder) if n.endswith(".bundle"))
    if link.split("/")[1:] != ["debug"] or len(names) < 2:
        raise Refused(f"unexpected build folder {link!r} with {names}")
    manifest = dict(run, attempt=int(os.environ["GITHUB_RUN_ATTEMPT"]), program_sha256=sha256(os.path.join(folder, "briglia")))
    with tempfile.TemporaryDirectory() as tmp, tarfile.open(out, "w:gz", compresslevel=3) as tar:
        path = os.path.join(tmp, "manifest.json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(manifest, f)
        tar.add(path, "manifest.json")
        tar.add(os.path.join(root, ".build", "debug"), ".build/debug")
        for n in names:
            tar.add(os.path.join(folder, n), f".build/{link}/{n}")
    print(f"packed the test program: {os.path.getsize(out) / 1e6:.0f} MB, sha256 {manifest['program_sha256']}")


def unpack(archive, tmp, run, attempt):
    """Unpack into `tmp`, which must then hold this run's program; returns its manifest."""
    with tarfile.open(archive, "r:gz") as tar:
        members = tar.getmembers()
        links = [m for m in members if m.name == ".build/debug"]
        if len(links) != 1 or not links[0].issym():
            raise Refused("the archive has no .build/debug link")
        home = f".build/{links[0].linkname}/"
        for m in members:
            inside = m.name[len(home):] if m.name.startswith(home) else ""
            if m is links[0] or (m.name == "manifest.json" and m.isreg()) or (inside == "briglia" and m.isreg()) \
                    or (inside.split("/")[0].endswith(".bundle") and (m.isreg() or m.isdir())):
                continue
            raise Refused(f"unexpected {m.name!r} in the archive")
        tar.extractall(tmp, members, filter="data")  # also refuses every path that leads out of `tmp`
    with open(os.path.join(tmp, "manifest.json"), encoding="utf-8") as f:
        manifest = json.load(f)
    want = dict(run, attempt=attempt, program_sha256=sha256(os.path.join(tmp, ".build", "debug", "briglia")))
    if manifest != want:
        raise Refused(f"the archive is not this run's program: {manifest} instead of {want}")
    return manifest


def find(fetcher, repo, run, attempt):
    """(artifact id, attempt) of the newest program of this run, or None."""
    for n in range(attempt, 0, -1):  # a rerun of one part takes the program of the earlier attempt
        name = f"{ARTIFACT}-a{n}"
        listing = fetcher.json(f"repos/{repo}/actions/runs/{run['run_id']}/artifacts?name={name}&per_page=100")
        found = [a for a in listing["artifacts"] if a["name"] == name and a["expired"] is False]
        if len(found) > 1:
            raise ValueError(f"{len(found)} artifacts named {name}")
        if found:
            if found[0]["workflow_run"]["id"] != run["run_id"]:
                raise ValueError(f"{name} comes from another run")
            return found[0]["id"], n
    return None


def take(fetcher, root=".", clock=time.monotonic, sleep=time.sleep):
    build = os.path.join(root, ".build")
    if os.path.lexists(build):
        raise Refused(".build already exists")
    run, repo, attempt = this_run(root), os.environ["GITHUB_REPOSITORY"], int(os.environ["GITHUB_RUN_ATTEMPT"])
    began, trouble = clock(), "part 1 has not uploaded it"
    while True:
        # A failed request is tried again until the time is up; a wrong artifact is not.
        try:
            if hit := find(fetcher, repo, run, attempt):
                with tempfile.TemporaryDirectory(dir=root) as tmp:
                    archive = os.path.join(tmp, "artifact.zip")
                    fetcher.save(f"repos/{repo}/actions/artifacts/{hit[0]}/zip", archive, MAX_BYTES)
                    with zipfile.ZipFile(archive) as z:
                        if z.namelist() != [MEMBER] or z.getinfo(MEMBER).file_size > MAX_BYTES:
                            raise ValueError(f"the artifact holds {z.namelist()}")
                        z.extract(MEMBER, tmp)
                    os.mkdir(os.path.join(tmp, "new"))
                    try:
                        manifest = unpack(os.path.join(tmp, MEMBER), os.path.join(tmp, "new"), run, hit[1])
                    except Refused as e:
                        raise ValueError(str(e))
                    with open(os.path.join(tmp, "new", MARKER), "w", encoding="utf-8") as f:
                        json.dump({k: manifest[k] for k in ("commit", "run_id", "attempt", "program_sha256")}, f)
                    os.rename(os.path.join(tmp, "new", ".build"), build)
                print(f"took the program of attempt {hit[1]} after {clock() - began:.0f} s, sha256 {manifest['program_sha256']}")
                return
        except Refused as e:
            trouble = str(e)
        if clock() - began + POLL_SECONDS > WAIT_SECONDS:
            raise Refused(f"gave up after {clock() - began:.0f} s: {trouble}")
        sleep(POLL_SECONDS)


def main(argv):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="what", required=True)
    sub.add_parser("pack").add_argument("--out", required=True)
    sub.add_parser("get")
    a = p.parse_args(argv)
    # Never pass the token on: `swift build` runs code of other packages.
    token = os.environ.pop("SHARED_PROGRAM_TOKEN", "")
    if a.what == "pack":
        try:
            pack(a.out)
        except Exception as e:  # whatever it is, the other parts can build
            print(f"::warning::the test program was not packed, every part builds its own ({e})")
            if os.path.exists(a.out):
                os.remove(a.out)
        return 0
    if token:
        try:
            take(GitHubFetcher(token))
            return 0
        except Exception as e:  # whatever it is, building always works
            print(f"::warning::no shared test program, building here ({e})")
    sys.stdout.flush()
    os.execvp("swift", ["swift", "build"])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
