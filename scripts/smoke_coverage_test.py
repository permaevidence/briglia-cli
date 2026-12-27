#!/usr/bin/env python3
"""Positive and negative tests of scripts/smoke_coverage.py (no network).

A fake fetcher serves artifact metadata, run artifact listings and zipped
reports for the nine smoke producers. The cases cover the per-producer
provenance rule (CI_PUBLIC_ONLY_PLAN §6.4, §9.5) and the coverage rules.
Usage: python3 scripts/smoke_coverage_test.py
"""
import copy
import io
import json
import os
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import smoke_coverage as sc  # noqa: E402

REPO = "permaevidence/briglia-cli"
RUN = 4242
SHA = "a" * 40
PRODUCERS = [f"linux-smoke-{k}" for k in range(1, 5)] + [f"macos-smoke-{k}" for k in range(1, 6)]


def synthetic_map(sections):
    rel = [s for s in sections if s != "playwright-live"]
    smap = {"schema": 1, "excluded_sections": {"release": ["playwright-live"]},
            "permitted_skips": {"node-render-linux": {"mode": "release", "platform": "linux", "section": "menu",
                                                      "labels": ["siwc menu render test", "phone menu render test"]}}}
    smap["linux"] = [rel[i::4] for i in range(4)]
    smap["macos"] = [rel[i::5] for i in range(5)]
    return smap


def make_report(producer, smap, sections, attempt, run=RUN, sha=SHA):
    plat, k = producer.split("-")[0], int(producer.split("-")[-1])
    n = len(smap[plat])
    parts = [{"kind": "preamble", "name": "preamble", "started": True, "ended": True, "seconds": 1.0,
              "checks": [{"label": "--version", "outcome": "PASS"}], "skips": []}]
    for s in sections:
        if s in smap[plat][k - 1]:
            rec = {"kind": "section", "name": s, "started": True, "ended": True, "seconds": 1.0,
                   "checks": [{"label": f"{s} check", "outcome": "PASS"}], "skips": []}
            if s == "menu" and plat == "linux":
                rec["skips"] = [{"reason": "node-render-linux", "label": "siwc menu render test"},
                                {"reason": "node-render-linux", "label": "phone menu render test"}]
            parts.append(rec)
    parts.append({"kind": "epilogue", "name": "epilogue", "started": True, "ended": True, "seconds": 0.0,
                  "checks": [], "skips": []})
    return {"schema": 1, "producer": producer, "run_id": run, "run_attempt": attempt, "sha": sha,
            "platform": plat, "shard": f"{k}/{n}", "mode": "release", "binary_sha256": "0" * 64,
            "parts": parts, "passed": len(parts), "failed": 0, "failed_checks": [], "complete": True}


class FakeFetcher:
    def __init__(self, attempt=1):
        self.meta, self.blobs, self.listings = {}, {}, {}
        self.run = {"id": RUN, "run_attempt": attempt, "head_sha": SHA}

    def add(self, aid, name, report, run=RUN, sha=SHA, member=None, extra_member=False, expired=False):
        self.meta[aid] = {"id": aid, "name": name, "expired": expired,
                          "workflow_run": {"id": run, "head_sha": sha}}
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            plat_k = name.split("-a")[0].replace("smoke-", "")
            z.writestr(member or f"smoke-shard-{plat_k}.json", json.dumps(report))
            if extra_member:
                z.writestr("other.json", "{}")
        self.blobs[aid] = buf.getvalue()
        self.listings.setdefault((run, name), []).append(aid)

    def json(self, path):
        if path == f"repos/{REPO}/actions/runs/{RUN}":
            return self.run
        parts = path.split("/")
        if parts[-2] == "artifacts" and parts[-1].isdigit():
            aid = int(parts[-1])
            if aid not in self.meta:
                raise sc.Refused(f"GET {path}: 404")
            return self.meta[aid]
        if "/runs/" in path and "artifacts?name=" in path:
            run = int(path.split("/runs/")[1].split("/")[0])
            name = path.split("name=")[1].split("&")[0]
            ids = self.listings.get((run, name), [])
            return {"total_count": len(ids), "artifacts": [{"id": i, "name": name} for i in ids]}
        raise sc.Refused(f"unexpected GET {path}")

    def raw(self, path):
        aid = int(path.split("/")[-2])
        return self.blobs[aid]


def world(sections, smap, attempts=None, current=1):
    """A consistent run: every producer uploaded its report in its attempt."""
    attempts = attempts or {}
    f = FakeFetcher(current)
    needs = {}
    for i, p in enumerate(PRODUCERS):
        a = attempts.get(p, 1)
        aid = 1000 + i * 10 + a
        plat, k = p.split("-")[0], p.split("-")[-1]
        f.add(aid, f"smoke-{plat}-{k}-a{a}", make_report(p, smap, sections, a))
        needs[p] = {"result": "success", "outputs": {"report_artifact_id": str(aid), "report_attempt": str(a)}}
    return f, needs


def run_case(sections, smap, f, needs, current=1, producers=PRODUCERS):
    errs, _ = sc.check_coverage(needs, producers, REPO, RUN, current, SHA, f, sections, smap)
    return errs


def main():
    sections = sc.source_sections()
    smap = synthetic_map(sections)
    results = []

    def expect(name, errs, accept, want=None):
        ok = (not errs) if accept else (bool(errs) and (want is None or any(want in e for e in errs)))
        results.append((name, ok, errs))

    f, needs = world(sections, smap)
    expect("all nine shards green, attempt 1", run_case(sections, smap, f, needs), True)

    # provenance (round 2 item 1)
    f, needs = world(sections, smap, attempts={"linux-smoke-2": 2}, current=2)
    expect("recovered shard (attempt 2) plus eight retained attempt-1 reports", run_case(sections, smap, f, needs, 2), True)
    f, needs = world(sections, smap, current=2)
    expect("coverage-only rerun: all nine reports from attempt 1", run_case(sections, smap, f, needs, 2), True)
    f, needs = world(sections, smap, current=2)
    needs["linux-smoke-2"]["outputs"]["report_attempt"] = "2"  # rerun shard, output still at the a1 artifact
    expect("rerun shard whose needs output still points at its attempt-1 artifact",
           run_case(sections, smap, f, needs, 2), False, "expected 'smoke-linux-2-a2'")
    f, needs = world(sections, smap)
    f.meta[int(needs["macos-smoke-1"]["outputs"]["report_artifact_id"])]["workflow_run"]["id"] = RUN + 1
    expect("artifact from another run", run_case(sections, smap, f, needs), False, "another run")
    f, needs = world(sections, smap)
    f.meta[int(needs["macos-smoke-1"]["outputs"]["report_artifact_id"])]["workflow_run"]["head_sha"] = "b" * 40
    expect("artifact built for another SHA", run_case(sections, smap, f, needs), False, "another commit")
    f, needs = world(sections, smap)
    aid = int(needs["linux-smoke-3"]["outputs"]["report_artifact_id"])
    f.add(aid + 5, "smoke-linux-3-a1", make_report("linux-smoke-3", smap, sections, 1))
    expect("two artifacts matching one producer", run_case(sections, smap, f, needs), False, "artifact(s) named")
    f, needs = world(sections, smap)
    aid = int(needs["linux-smoke-1"]["outputs"]["report_artifact_id"])
    rep = make_report("linux-smoke-1", smap, sections, 1)
    rep["run_attempt"] = 2
    f.add(aid, "smoke-linux-1-a1", rep); f.listings[(RUN, "smoke-linux-1-a1")] = [aid]
    expect("report whose internal attempt differs from report_attempt", run_case(sections, smap, f, needs), False, "run_attempt")
    f, needs = world(sections, smap)
    aid = int(needs["linux-smoke-1"]["outputs"]["report_artifact_id"])
    rep = make_report("linux-smoke-1", smap, sections, 1, run=RUN + 7)
    f.add(aid, "smoke-linux-1-a1", rep); f.listings[(RUN, "smoke-linux-1-a1")] = [aid]
    expect("report naming another run id inside", run_case(sections, smap, f, needs), False, "run_id")
    f, needs = world(sections, smap)
    aid = int(needs["linux-smoke-1"]["outputs"]["report_artifact_id"])
    rep = make_report("linux-smoke-1", smap, sections, 1, sha="c" * 40)
    f.add(aid, "smoke-linux-1-a1", rep); f.listings[(RUN, "smoke-linux-1-a1")] = [aid]
    expect("report naming another SHA inside", run_case(sections, smap, f, needs), False, "report sha")
    f, needs = world(sections, smap)
    needs["macos-smoke-2"]["outputs"]["report_artifact_id"] = needs["macos-smoke-1"]["outputs"]["report_artifact_id"]
    expect("two producers claim one artifact", run_case(sections, smap, f, needs), False, "also claimed")

    # completeness and shape
    f, needs = world(sections, smap)
    needs["linux-smoke-4"]["outputs"] = {}
    expect("missing report (no artifact id output)", run_case(sections, smap, f, needs), False, "report_artifact_id")
    for label, mutate, want in [
        ("report with no completion marker", lambda r: r.update(complete=False), "completion marker"),
        ("a started section that never ended", lambda r: r["parts"][1].update(ended=False), "did not end"),
        ("wrong platform in the report", lambda r: r.update(platform="macos"), "report platform"),
        ("mode nightly-live in a release shard", lambda r: r.update(mode="nightly-live"), "report mode"),
        ("a FAIL outcome", lambda r: r["parts"][1]["checks"].append({"label": "x", "outcome": "FAIL"}), "FAIL in"),
        ("a section with no check", lambda r: r["parts"][1].update(checks=[]), "recorded no check"),
        ("a skip with an unknown reason", lambda r: r["parts"][1]["skips"].append({"reason": "flaky", "label": "x"}), "skip not permitted"),
        ("a section missing from its shard", lambda r: r["parts"].pop(1), "sections differ"),
        ("playwright-live inside a release shard",
         lambda r: r["parts"].insert(1, {"kind": "section", "name": "playwright-live", "started": True, "ended": True,
                                          "checks": [{"label": "live", "outcome": "PASS"}], "skips": []}), "unexpected ['playwright-live']"),
        ("epilogue missing", lambda r: r["parts"].pop(), "end with the epilogue"),
    ]:
        f, needs = world(sections, smap)
        aid = int(needs["linux-smoke-2"]["outputs"]["report_artifact_id"])
        rep = make_report("linux-smoke-2", smap, sections, 1)
        mutate(rep)
        f.add(aid, "smoke-linux-2-a1", rep); f.listings[(RUN, "smoke-linux-2-a1")] = [aid]
        expect(label, run_case(sections, smap, f, needs), False, want)

    # permitted skip outside its platform
    f, needs = world(sections, smap)
    owner = next(p for p in PRODUCERS if p.startswith("macos") and "menu" in smap["macos"][int(p[-1]) - 1])
    aid = int(needs[owner]["outputs"]["report_artifact_id"])
    rep = make_report(owner, smap, sections, 1)
    for part in rep["parts"]:
        if part["name"] == "menu":
            part["skips"].append({"reason": "node-render-linux", "label": "siwc menu render test"})
    f.add(aid, f"smoke-macos-{owner[-1]}-a1", rep); f.listings[(RUN, f"smoke-macos-{owner[-1]}-a1")] = [aid]
    expect("the Linux node-render skip on macOS", run_case(sections, smap, f, needs), False, "skip not permitted")

    # the program part 1 handed over (scripts/ci_program.py, off by default)
    def shared(attempts=None, current=1, producer="macos-smoke-3", binary="0" * 64, **change):
        """Every other macOS part took the program of attempt 1; one of them differs by `change`."""
        f, needs = world(sections, smap, attempts, current)
        for p in ([producer] if producer not in PRODUCERS[5:] else PRODUCERS[5:]):
            a = (attempts or {}).get(p, 1)
            rep = make_report(p, smap, sections, a)
            rep["program_from"] = {"commit": SHA, "run_id": RUN, "attempt": 1, "program_sha256": "0" * 64}
            if p == producer:
                rep["binary_sha256"] = binary
                rep["program_from"].update(change)
            aid, (plat, _, k) = int(needs[p]["outputs"]["report_artifact_id"]), p.split("-")
            f.add(aid, f"smoke-{plat}-{k}-a{a}", rep); f.listings[(RUN, f"smoke-{plat}-{k}-a{a}")] = [aid]
        return run_case(sections, smap, f, needs, current)

    not_this = "is not the shared program of this run"
    expect("four macOS parts took part 1's program", shared(), True)
    expect("a rerun part took the program of attempt 1", shared({"macos-smoke-3": 2}, 2), True)
    expect("part 1 ran again after the others took its program", shared({"macos-smoke-1": 2}, 2), True)
    expect("a taken program of another run", shared(run_id=RUN + 1), False, not_this)
    expect("a taken program of another commit", shared(commit="b" * 40), False, not_this)
    expect("a taken program of a later attempt", shared(attempt=2), False, not_this)
    expect("the tested program is not the taken one", shared(program_sha256="1" * 64), False, not_this)
    expect("a taken program part 1 never tested", shared(binary="1" * 64, program_sha256="1" * 64), False, "part 1 did not test")
    expect("part 1 says it took a program", shared(producer="macos-smoke-1"), False, not_this)
    expect("a Linux part says it took a program", shared(producer="linux-smoke-2"), False, not_this)

    # zip contents
    f, needs = world(sections, smap)
    aid = int(needs["macos-smoke-3"]["outputs"]["report_artifact_id"])
    f.add(aid, "smoke-macos-3-a1", make_report("macos-smoke-3", smap, sections, 1), extra_member=True)
    f.listings[(RUN, "smoke-macos-3-a1")] = [aid]
    expect("artifact holding a second file", run_case(sections, smap, f, needs), False, "expected exactly")

    # map-level: a section in two shards / in none (the reports follow the bad map)
    bad = copy.deepcopy(smap)
    bad["linux"][1].append(bad["linux"][0][0])
    f, needs = world(sections, bad)
    expect("a section run by two shards", run_case(sections, bad, f, needs), False, "ran in both")
    bad = copy.deepcopy(smap)
    dropped = bad["macos"][2].pop()
    f, needs = world(sections, bad)
    expect("a section run by no shard", run_case(sections, bad, f, needs), False, f"{dropped!r}")

    f, needs = world(sections, smap)
    f.run["run_attempt"] = 3
    expect("run metadata for another attempt", run_case(sections, smap, f, needs), False, "this run attempt")
    f, needs = world(sections, smap)
    needs["extra-job"] = {"result": "success", "outputs": {}}
    expect("needs with an extra key", run_case(sections, smap, f, needs), False, "needs keys")
    f, needs = world(sections, smap)
    expect("producer list without one macOS shard",
           run_case(sections, smap, f, {k: v for k, v in needs.items() if k != "macos-smoke-5"},
                    producers=PRODUCERS[:-1]), False, "the map has 5 shards")

    bad_count = 0
    for name, ok, errs in results:
        print(f"  {'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f" — {errs[:2]}"))
        bad_count += not ok
    print(f"smoke coverage checker cases: {len(results) - bad_count}/{len(results)}")
    return 1 if bad_count else 0


if __name__ == "__main__":
    sys.exit(main())
