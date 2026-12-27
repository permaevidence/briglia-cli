#!/usr/bin/env python3
"""smoke-coverage: prove the release smoke shards together ran every section.

CI_PUBLIC_ONLY_PLAN §6.4. The `smoke-coverage` job of ci.yml runs

    python3 scripts/smoke_coverage.py --repo R --run-id ID --run-attempt A --sha SHA \
        --producers linux-smoke-1,...,macos-smoke-5

with NEEDS_JSON (the job's `toJSON(needs)`) and GH_TOKEN in the environment.

Provenance is defined per producer job, so a failed-job rerun works: each smoke
job uploads its report as `smoke-<os>-<k>-a<attempt>` and exposes the job
outputs `report_artifact_id` and `report_attempt`. GitHub keeps the outputs of
successful jobs that were not rerun and replaces those of rerun jobs, so a
rerun shard can only supply its new report; its old artifact is never
selected. For each producer this script reads exactly that artifact id from
this run (the run's artifact listing must hold exactly one artifact of that
name, and it must be that id), downloads it, and checks that the report inside
names the same producer, platform, shard K/N, mode `release`, run id, SHA and
the attempt equal to `report_attempt`.

Then, per OS: all N reports present and unique; each complete (completion
marker; preamble first, epilogue last, every started part ended); the union of
sections equals the sections parsed from the SOURCE of scripts/smoke_test.py
minus the sections release mode excludes by name; the shards are disjoint;
every section ran in the shard scripts/fixtures/smoke-shards.json maps it to;
every section recorded at least one check or a permitted skip; every check
outcome is PASS; every skip is on the closed `permitted_skips` list for this
mode, platform, section and label.

A macOS part may have tested the program part 1 built (scripts/ci_program.py,
off by default). Then it must be this run's, for this commit, and the very
program part 1 tested.

Section-level coverage cannot see an assertion deleted inside a present
section; that stays source review's job.
"""
import argparse
import ast
import io
import json
import os
import re
import sys
import urllib.error
import urllib.request
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SMOKE_SOURCE = os.path.join(ROOT, "scripts", "smoke_test.py")
SHARD_MAP = os.path.join(ROOT, "scripts", "fixtures", "smoke-shards.json")
PRODUCER_RE = re.compile(r"(linux|macos)-smoke-([1-9][0-9]*)")
MAX_REPORT_BYTES = 32 * 1024 * 1024


class Refused(Exception):
    pass


def source_sections(path=SMOKE_SOURCE):
    """Section names in source order: module-level functions decorated with
    @section("name"). Parsed, never executed."""
    with open(path, encoding="utf-8") as f:
        tree = ast.parse(f.read())
    names = []
    for node in tree.body:
        if not isinstance(node, ast.FunctionDef):
            continue
        for d in node.decorator_list:
            if isinstance(d, ast.Call) and isinstance(d.func, ast.Name) and d.func.id == "section":
                if len(d.args) != 1 or not isinstance(d.args[0], ast.Constant) or not isinstance(d.args[0].value, str):
                    raise Refused(f"{node.name}: @section needs one string literal")
                names.append(d.args[0].value)
    if len(set(names)) != len(names):
        raise Refused("duplicate section names in smoke_test.py")
    return names


class GitHubFetcher:
    """Read-only GitHub REST access with this run's token."""

    def __init__(self, token, api="https://api.github.com"):
        self.token = token
        self.api = api

    def _open(self, path):
        req = urllib.request.Request(f"{self.api}/{path}")
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("X-GitHub-Api-Version", "2022-11-28")
        # Not forwarded on the redirect to the artifact blob host.
        req.add_unredirected_header("Authorization", f"Bearer {self.token}")
        try:
            return urllib.request.urlopen(req, timeout=120)
        except (urllib.error.URLError, OSError) as e:
            raise Refused(f"GET {path}: {e}")

    def json(self, path):
        with self._open(path) as r:
            try:
                return json.loads(r.read().decode("utf-8"))
            except ValueError:
                raise Refused(f"GET {path}: not JSON")

    def raw(self, path):
        with self._open(path) as r:
            data = r.read(MAX_REPORT_BYTES + 1)
        if len(data) > MAX_REPORT_BYTES:
            raise Refused(f"GET {path}: larger than {MAX_REPORT_BYTES} bytes")
        return data

    def save(self, path, target, limit):
        """Download to a file (scripts/ci_program.py)."""
        with self._open(path) as r, open(target, "wb") as f:
            try:
                while chunk := r.read(1 << 20):
                    f.write(chunk)
                    if f.tell() > limit:
                        raise Refused(f"GET {path}: larger than {limit} bytes")
            except OSError as e:
                raise Refused(f"GET {path}: {e}")


def _digits(v, what):
    if not isinstance(v, str) or not re.fullmatch(r"[1-9][0-9]*", v):
        raise Refused(f"{what} {v!r} is not a positive integer string")
    return int(v)


def fetch_report(fetcher, repo, run_id, run_head_sha, producer, plat, k, outputs):
    """Select and download exactly one report for one producer job."""
    artifact_id = _digits(outputs.get("report_artifact_id"), "report_artifact_id")
    attempt = _digits(outputs.get("report_attempt"), "report_attempt")
    name = f"smoke-{plat}-{k}-a{attempt}"
    meta = fetcher.json(f"repos/{repo}/actions/artifacts/{artifact_id}")
    if not isinstance(meta, dict) or meta.get("id") != artifact_id:
        raise Refused(f"artifact {artifact_id}: metadata names another artifact")
    if meta.get("name") != name:
        raise Refused(f"artifact {artifact_id} is named {meta.get('name')!r}, expected {name!r}")
    if meta.get("expired") is not False:
        raise Refused(f"artifact {artifact_id} is expired or its state is unknown")
    wr = meta.get("workflow_run")
    if not isinstance(wr, dict) or wr.get("id") != run_id:
        raise Refused(f"artifact {artifact_id} comes from another run")
    if wr.get("head_sha") != run_head_sha:
        raise Refused(f"artifact {artifact_id} was built for another commit")
    listing = fetcher.json(f"repos/{repo}/actions/runs/{run_id}/artifacts?name={name}&per_page=100")
    arts = listing.get("artifacts") if isinstance(listing, dict) else None
    if not isinstance(arts, list) or listing.get("total_count") != len(arts):
        raise Refused(f"run {run_id}: artifact listing for {name!r} is malformed or incomplete")
    ids = [a.get("id") for a in arts if isinstance(a, dict) and a.get("name") == name]
    if ids != [artifact_id] or len(arts) != 1:
        raise Refused(f"run {run_id}: {len(arts)} artifact(s) named {name!r} ({ids}), expected exactly {artifact_id}")
    blob = fetcher.raw(f"repos/{repo}/actions/artifacts/{artifact_id}/zip")
    try:
        zf = zipfile.ZipFile(io.BytesIO(blob))
        members = zf.namelist()
        want = f"smoke-shard-{plat}-{k}.json"
        if members != [want]:
            raise Refused(f"artifact {name}: holds {members}, expected exactly [{want!r}]")
        info = zf.getinfo(want)
        if info.file_size > MAX_REPORT_BYTES:
            raise Refused(f"artifact {name}: report too large")
        report = json.loads(zf.read(want).decode("utf-8"))
    except (zipfile.BadZipFile, ValueError, KeyError) as e:
        raise Refused(f"artifact {name}: unreadable ({e})")
    return attempt, report


def check_report(report, producer, plat, k, n, attempt, run_id, sha, expected_sections, smap):
    """Validate one shard report; return the list of section names it ran."""
    errs = []
    if not isinstance(report, dict):
        raise Refused(f"{producer}: report is not an object")
    want = {"schema": 1, "producer": producer, "platform": plat, "shard": f"{k}/{n}", "mode": "release",
            "run_id": run_id, "run_attempt": attempt, "sha": sha}
    for key, value in want.items():
        got = report.get(key)
        if got != value or type(got) is not type(value):
            errs.append(f"{producer}: report {key} is {got!r}, expected {value!r}")
    # Only a macOS part other than 1 may have taken its program, from this run.
    taken = report.get("program_from")
    if taken is not None and (plat != "macos" or k == 1 or not isinstance(taken, dict)
                              or taken.get("run_id") != run_id or taken.get("commit") != sha
                              or type(taken.get("attempt")) is not int or not 1 <= taken["attempt"] <= attempt
                              or taken.get("program_sha256") != report.get("binary_sha256")):
        errs.append(f"{producer}: the program it tested, {taken!r}, is not the shared program of this run")
    if report.get("complete") is not True:
        errs.append(f"{producer}: report has no completion marker")
    parts = report.get("parts")
    if not isinstance(parts, list) or len(parts) < 2:
        raise Refused("; ".join(errs + [f"{producer}: report has no parts"]))
    for i, p in enumerate(parts):
        if not isinstance(p, dict) or not isinstance(p.get("name"), str):
            raise Refused("; ".join(errs + [f"{producer}: part {i} malformed"]))
        if p.get("started") is not True or p.get("ended") is not True:
            errs.append(f"{producer}: part {p['name']!r} started but did not end")
        if not isinstance(p.get("checks"), list) or not isinstance(p.get("skips"), list):
            raise Refused("; ".join(errs + [f"{producer}: part {p['name']!r} malformed"]))
    if parts[0].get("kind") != "preamble" or parts[-1].get("kind") != "epilogue":
        errs.append(f"{producer}: report must start with the preamble and end with the epilogue")
    if any(p.get("kind") not in ("preamble", "section", "epilogue") for p in parts) \
            or [p.get("kind") for p in parts].count("preamble") != 1 \
            or [p.get("kind") for p in parts].count("epilogue") != 1:
        errs.append(f"{producer}: unexpected part kinds {[p.get('kind') for p in parts]}")
    ran = [p["name"] for p in parts if p.get("kind") == "section"]
    mapped = smap[plat][k - 1]
    want_order = [s for s in expected_sections if s in mapped]
    if ran != want_order:
        missing = [s for s in want_order if s not in ran]
        extra = [s for s in ran if s not in want_order]
        errs.append(f"{producer}: sections differ from its mapped shard (missing {missing}, unexpected {extra}"
                    + ("" if missing or extra else ", order differs") + ")")
    permitted = smap.get("permitted_skips", {})
    for p in parts:
        for c in p["checks"]:
            if not isinstance(c, dict) or c.get("outcome") not in ("PASS", "FAIL") or not isinstance(c.get("label"), str):
                errs.append(f"{producer}: malformed check in {p['name']!r}")
            elif c["outcome"] != "PASS":
                errs.append(f"{producer}: FAIL in {p['name']!r}: {c['label']}")
        for s in p["skips"]:
            rule = permitted.get(s.get("reason")) if isinstance(s, dict) else None
            ok = (isinstance(rule, dict) and rule.get("mode") == "release" and rule.get("platform") == plat
                  and rule.get("section") == p["name"] and s.get("label") in rule.get("labels", []))
            if not ok:
                errs.append(f"{producer}: skip not permitted in {p['name']!r}: {s!r}")
        if p.get("kind") == "section" and not p["checks"] and not p["skips"]:
            errs.append(f"{producer}: section {p['name']!r} recorded no check")
    if errs:
        raise Refused("; ".join(errs))
    return ran


def check_coverage(needs, producers, repo, run_id, run_attempt, sha, fetcher, sections, smap):
    errors = []
    summary = []
    if not isinstance(needs, dict) or set(needs) != set(producers):
        return [f"needs keys {sorted(needs) if isinstance(needs, dict) else needs!r} != producers {sorted(producers)}"], summary
    excluded = smap.get("excluded_sections", {}).get("release", [])
    expected = [s for s in sections if s not in excluded]
    per_os = {}
    for producer in producers:
        m = PRODUCER_RE.fullmatch(producer)
        if not m:
            errors.append(f"producer id {producer!r} is not <os>-smoke-<k>")
            continue
        plat, k = m.group(1), int(m.group(2))
        per_os.setdefault(plat, []).append(k)
    for plat, ks in per_os.items():
        n = len(smap.get(plat, []))
        if sorted(ks) != list(range(1, n + 1)):
            errors.append(f"{plat}: producers for shards {sorted(ks)} but the map has {n} shards")
    if errors:
        return errors, summary
    # The artifact API reports the run's head SHA; for a pull_request run that
    # is the PR head, while the reports carry GITHUB_SHA (the merge commit).
    try:
        run = fetcher.json(f"repos/{repo}/actions/runs/{run_id}")
        if not isinstance(run, dict) or run.get("id") != run_id or not isinstance(run.get("head_sha"), str) \
                or run.get("run_attempt") != run_attempt:
            raise Refused(f"run {run_id}: metadata does not describe this run attempt")
    except Refused as e:
        return [str(e)], summary
    run_head_sha = run["head_sha"]
    seen_ids = {}
    covered = {plat: {} for plat in per_os}
    built, took = {}, []  # part 1's program per attempt; what the other parts took
    for producer in producers:
        plat, k = PRODUCER_RE.fullmatch(producer).group(1), int(PRODUCER_RE.fullmatch(producer).group(2))
        n = len(smap[plat])
        job = needs[producer]
        outputs = job.get("outputs") if isinstance(job, dict) else None
        if not isinstance(outputs, dict):
            errors.append(f"{producer}: no job outputs")
            continue
        aid = outputs.get("report_artifact_id")
        if aid in seen_ids:
            errors.append(f"{producer}: artifact {aid} is also claimed by {seen_ids[aid]}")
            continue
        seen_ids[aid] = producer
        try:
            attempt, report = fetch_report(fetcher, repo, run_id, run_head_sha, producer, plat, k, outputs)
            ran = check_report(report, producer, plat, k, n, attempt, run_id, sha, sections, smap)
        except Refused as e:
            errors.append(f"{producer}: {e}")
            continue
        if producer == "macos-smoke-1":
            built[attempt] = report.get("binary_sha256")
        elif report.get("program_from"):
            took.append((producer, report["program_from"]))
        for s in ran:
            if s in covered[plat]:
                errors.append(f"{plat}: section {s!r} ran in both {covered[plat][s]} and {producer}")
            covered[plat][s] = producer
        summary.append(f"{producer}: attempt {attempt}, {len(ran)} sections, "
                       f"{sum(len(p['checks']) for p in report['parts'])} checks, "
                       f"{sum(p.get('seconds') or 0 for p in report['parts']) / 60:.1f} min, "
                       + ("program taken from part 1" if report.get("program_from") else "own build"))
    for producer, t in took:
        # After a rerun of part 1 its report is of the newer attempt; then only the commit and run are known.
        if t["attempt"] in built and built[t["attempt"]] != t["program_sha256"]:
            errors.append(f"{producer}: took a program that part 1 did not test in attempt {t['attempt']}")
    for plat in per_os:
        missing = [s for s in expected if s not in covered[plat]]
        extra = [s for s in covered[plat] if s not in expected]
        if missing:
            errors.append(f"{plat}: sections not covered by any shard: {missing}")
        if extra:
            errors.append(f"{plat}: sections outside the release list: {extra}")
    return errors, summary


def main(argv):
    p = argparse.ArgumentParser()
    p.add_argument("--repo", required=True)
    p.add_argument("--run-id", required=True, type=int)
    p.add_argument("--run-attempt", required=True, type=int)
    p.add_argument("--sha", required=True)
    p.add_argument("--producers", required=True)
    a = p.parse_args(argv)
    producers = a.producers.split(",")
    try:
        needs = json.loads(os.environ["NEEDS_JSON"])
    except (KeyError, ValueError) as e:
        print(f"smoke-coverage: NEEDS_JSON unreadable: {e}", file=sys.stderr)
        return 1
    token = os.environ.get("GH_TOKEN")
    if not token:
        print("smoke-coverage: GH_TOKEN is not set", file=sys.stderr)
        return 1
    with open(SHARD_MAP, encoding="utf-8") as f:
        smap = json.load(f)
    try:
        sections = source_sections()
    except Refused as e:
        print(f"smoke-coverage: {e}", file=sys.stderr)
        return 1
    errors, summary = check_coverage(needs, producers, a.repo, a.run_id, a.run_attempt, a.sha,
                                     GitHubFetcher(token), sections, smap)
    for line in summary:
        print("  " + line)
    if errors:
        print("smoke-coverage: REFUSED")
        for e in errors:
            print("  " + e)
        return 1
    print(f"smoke-coverage: every release section ran once per platform ({len(sections)} sections in the source)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
