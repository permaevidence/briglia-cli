#!/usr/bin/env python3
"""Tests of scripts/ci_program.py: no network, no build, no real program.

A small folder tree stands in for the build and a script named `swift` for the
compiler. It prints what it was called with and whether it can see the token.
Usage: python3 scripts/ci_program_test.py
"""
import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import ci_program as cp  # noqa: E402

RUN, REPO, TRIPLE = 4242, "owner/repo", "arm64-apple-macosx"
results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"  {'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f"\n        {detail}"))


class Fetcher:
    """Serves artifacts as GitHub would; `late` empty or failing answers come first."""

    def __init__(self, artifacts, late=0, failing=0):
        self.artifacts, self.late, self.failing, self.asked = artifacts, late, failing, 0

    def json(self, path):
        self.asked += 1
        if self.failing:
            self.failing -= 1
            raise cp.Refused("GET: 502")
        if self.late:
            self.late -= 1
            return {"artifacts": []}
        name = path.split("name=")[1].split("&")[0]
        return {"artifacts": [dict(a["meta"], id=i) for i, a in enumerate(self.artifacts) if a["meta"]["name"] == name]}

    def save(self, path, target, limit):
        with open(target, "wb") as f:
            f.write(self.artifacts[int(path.split("/")[-2])]["zip"])


class Clock:
    now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, s):
        self.now += s


def git(root, *words):
    return subprocess.run(["git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@example.com", *words],
                          check=True, capture_output=True, text=True).stdout.strip()


def checkout(root):
    os.makedirs(root)
    git(root, "init", "-q")
    git(root, "commit", "-q", "--allow-empty", "-m", "x")
    return git(root, "rev-parse", "HEAD")


def build(root):
    folder = os.path.join(root, ".build", TRIPLE, "debug")
    os.makedirs(os.path.join(folder, "briglia-cli_briglia.bundle", "Contents", "Resources"))
    os.makedirs(os.path.join(folder, "briglia.build"))
    os.symlink(f"{TRIPLE}/debug", os.path.join(root, ".build", "debug"))
    for name, text in (("briglia", "program\n" * 9000), ("briglia.build/a.o", "object"),
                       ("briglia-cli_briglia.bundle/Contents/Resources/skill.txt", "skill")):
        with open(os.path.join(folder, name), "w") as f:
            f.write(text)
    os.chmod(os.path.join(folder, "briglia"), 0o755)


def artifact(tar, attempt=1, **meta):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.write(tar, cp.MEMBER)
    return {"meta": {"name": f"{cp.ARTIFACT}-a{attempt}", "expired": False, "workflow_run": {"id": RUN}, **meta},
            "zip": buf.getvalue()}


def rewritten(tar, target, change):
    """A copy of the archive with `change(member, data)` applied to every member."""
    with tarfile.open(tar) as a, tarfile.open(target, "w:gz") as b:
        for m in a.getmembers():
            data = a.extractfile(m).read() if m.isreg() else None
            m, data = change(m, data)
            m.size = len(data or b"")
            b.addfile(m, io.BytesIO(data) if data is not None else None)
    return target


def main():
    tmp = os.path.realpath(tempfile.mkdtemp())
    try:
        # Same path for both sides, as on GitHub: move part 1's checkout away afterwards.
        root, tar = os.path.join(tmp, "work"), os.path.join(tmp, cp.MEMBER)
        sha = checkout(root)
        env = {"GITHUB_SHA": sha, "GITHUB_RUN_ID": str(RUN), "GITHUB_RUN_ATTEMPT": "1", "GITHUB_REPOSITORY": REPO}
        with mock.patch.dict(os.environ, env):
            run_cases(tmp, root, tar, sha)
    finally:
        shutil.rmtree(tmp)
    print(f"shared test program cases: {sum(results)}/{len(results)}")
    return 0 if all(results) else 1


def run_cases(tmp, root, tar, sha):
    built = os.path.join(root, ".build")

    def fresh():
        shutil.rmtree(built, ignore_errors=True)

    def take(fetcher, attempt="1"):
        fresh()
        clock = Clock()
        with mock.patch.dict(os.environ, {"GITHUB_RUN_ATTEMPT": attempt}), contextlib.redirect_stdout(io.StringIO()):
            try:
                cp.take(fetcher, root, clock, clock.sleep)
                error = None
            except Exception as e:
                error = str(e)
        return error, clock.now

    def refused(name, fetcher, want, attempt="1"):
        error, _ = take(fetcher, attempt)
        left = [n for n in os.listdir(root) if n != ".git"]
        check(name, error is not None and want in error and not left, f"{error!r}, left behind {left}")

    build(root)
    with contextlib.redirect_stdout(io.StringIO()):
        cp.pack(tar, root)
    with tarfile.open(tar) as t:
        names = t.getnames()
    check("pack: the program, its bundles and the link, but no objects",
          ".build/debug" in names and f".build/{TRIPLE}/debug/briglia" in names
          and not any("briglia.build" in n for n in names), names)
    want = cp.sha256(os.path.join(built, "debug", "briglia"))

    error, waited = take(Fetcher([artifact(tar)]))
    program = os.path.join(built, "debug", "briglia")
    check("get: the same program, executable, at the same path", error is None and waited == 0 and os.access(program, os.X_OK)
          and cp.sha256(program) == want and os.readlink(os.path.join(built, "debug")) == f"{TRIPLE}/debug", error)
    check("get: the bundle is beside it", error is None and os.path.isfile(
        os.path.join(built, "debug", "briglia-cli_briglia.bundle", "Contents", "Resources", "skill.txt")))
    with open(os.path.join(root, cp.MARKER)) as f:
        marker = json.load(f)
    check("get: the marker for the report", marker == {"commit": sha, "run_id": RUN, "attempt": 1, "program_sha256": want}, marker)
    check("get: nothing else left in the checkout", sorted(os.listdir(root)) == [".build", ".git"], os.listdir(root))

    error, waited = take(Fetcher([artifact(tar)], late=6))
    check("part 1 is still building: waits for it", error is None and waited == 6 * cp.POLL_SECONDS, (error, waited))
    error, waited = take(Fetcher([artifact(tar)], failing=3))
    check("GitHub answers with errors for a while: tries again", error is None and waited == 3 * cp.POLL_SECONDS, (error, waited))
    f = Fetcher([])
    error, waited = take(f)
    check("it never comes: gives up in time", error is not None and "not uploaded" in error and waited <= cp.WAIT_SECONDS, (error, waited))
    error, _ = take(Fetcher([artifact(tar)]), attempt="2")
    check("only this part runs again: takes the program of attempt 1", error is None, error)

    with mock.patch.dict(os.environ, {"GITHUB_RUN_ATTEMPT": "2"}), contextlib.redirect_stdout(io.StringIO()):
        build(os.path.join(tmp, "other"))
        fresh()
        shutil.copytree(os.path.join(tmp, "other", ".build"), built, symlinks=True)
        tar2 = os.path.join(tmp, "second.tar.gz")
        cp.pack(tar2, root)
    error, _ = take(Fetcher([artifact(tar), artifact(tar2, 2)]), attempt="2")
    with open(os.path.join(root, cp.MARKER)) as f:
        check("two attempts: takes the newer program", error is None and json.load(f)["attempt"] == 2, error)
    refused("an archive of another attempt than its name says", Fetcher([artifact(tar2, 1)]), "not this run's program")
    refused("an artifact of another run", Fetcher([artifact(tar, workflow_run={"id": 1})]), "another run")
    refused("an expired artifact", Fetcher([artifact(tar, expired=True)]), "not uploaded")
    refused("two artifacts of one name", Fetcher([artifact(tar), artifact(tar)]), "2 artifacts")

    def edit(**new):
        def change(m, data):
            if m.name == "manifest.json":
                data = json.dumps(dict(json.loads(data), **new)).encode()
            return m, data
        return change

    def rename(old, new):
        def change(m, data):
            if m.name == old:
                m.name = new
            return m, data
        return change

    def linked(m, data):
        if m.name.endswith("skill.txt"):
            m.type, m.linkname, data = tarfile.SYMTYPE, "/etc/hosts", None
        return m, data

    exe = f".build/{TRIPLE}/debug/briglia"
    for name, change, words in (
            ("a program of another commit", edit(commit="b" * 40), "not this run's program"),
            ("a program of another run inside", edit(run_id=1), "not this run's program"),
            ("a program built at another path", edit(root="/elsewhere"), "not this run's program"),
            ("a changed program", lambda m, d: (m, d + b"x" if m.name == exe else d), "not this run's program"),
            ("a file that leads out of the folder", rename(exe, "../briglia"), "unexpected"),
            ("a file beside the program", rename("manifest.json", f".build/{TRIPLE}/debug/tool"), "unexpected"),
            ("a link inside a bundle", linked, "unexpected")):
        refused(name, Fetcher([artifact(rewritten(tar, os.path.join(tmp, "bad.tar.gz"), change))]), words)
    with open(tar, "rb") as f:
        whole = f.read()
    with open(os.path.join(tmp, "cut.tar.gz"), "wb") as f:
        f.write(whole[:len(whole) // 2])
    refused("a cut-off archive", Fetcher([artifact(os.path.join(tmp, "cut.tar.gz"))]), "")

    fresh()
    os.mkdir(built)
    try:
        cp.take(Fetcher([artifact(tar)]), root)
        error = None
    except cp.Refused as e:
        error = str(e)
    check("an existing build folder is left alone", error == ".build already exists" and os.listdir(built) == [], error)
    fresh()
    with mock.patch.dict(os.environ, {"GITHUB_SHA": "c" * 40}):
        refused("a checkout of another commit", Fetcher([artifact(tar)]), "the run is for")

    # The commands themselves, with a stand-in for the compiler.
    tools = os.path.join(tmp, "tools")
    os.mkdir(tools)
    with open(os.path.join(tools, "swift"), "w") as f:
        f.write('#!/bin/sh\necho "swift $* token=[${SHARED_PROGRAM_TOKEN-unset}]"\nexit 7\n')
    os.chmod(os.path.join(tools, "swift"), 0o755)

    def command(*words, **more):
        # Port 9 answers nothing; no request may leave this computer.
        env = dict(os.environ, PATH=tools + ":" + os.environ["PATH"], https_proxy="http://127.0.0.1:9", **more)
        return subprocess.run([sys.executable, os.path.join(HERE, "ci_program.py"), *words], cwd=root, env=env,
                              capture_output=True, text=True, timeout=60)

    r = command("get", SHARED_PROGRAM_TOKEN="")
    check("switched off: exactly `swift build`, with its exit code", (r.returncode, r.stdout) == (7, "swift build token=[unset]\n"), r)
    os.mkdir(built)
    r = command("get", SHARED_PROGRAM_TOKEN="synthetic")
    check("switched on but unusable: says so and builds, without the token",
          r.returncode == 7 and "::warning::no shared test program, building here (.build already exists)" in r.stdout
          and "swift build token=[unset]" in r.stdout and "synthetic" not in r.stdout + r.stderr, r)
    r = command("pack", "--out", "x.tar.gz")
    check("nothing to pack: a warning, no file, no failure",
          r.returncode == 0 and "::warning::" in r.stdout and not os.path.exists(os.path.join(root, "x.tar.gz")), r)


if __name__ == "__main__":
    sys.exit(main())
