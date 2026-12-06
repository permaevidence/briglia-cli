#!/usr/bin/env python3
"""Tests of the nightly reporting path (CI_PUBLIC_ONLY_PLAN §4.2): a job that
dies before its report and a report that failed to upload must both be RED;
nothing is inferred green. No network. Usage: python3 scripts/nightly_summary_test.py"""
import io
import json
import os
import subprocess
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import nightly_summary as ns  # noqa: E402

RUN, REPO = 77, "permaevidence/briglia-cli"
JOBS = ["wire-frozen-linux", "playwright-live-macos", "flake-hunt-linux"]


def zipped(job, doc):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr(f"nightly-{job}.json", json.dumps(doc))
    return buf.getvalue()


class Fake:
    def __init__(self, docs, attempt=1):
        self.arts, self.blobs = [], {}
        for i, (job, doc) in enumerate(docs.items()):
            aid = 500 + i
            self.arts.append({"id": aid, "name": f"nightly-{job}-a{attempt}", "expired": False})
            self.blobs[aid] = zipped(job, doc)

    def json(self, path):
        return {"total_count": len(self.arts), "artifacts": self.arts}

    def raw(self, path):
        return self.blobs[int(path.split("/")[-2])]


def good(job, attached=False):
    d = {"schema": 1, "job": job, "run_id": str(RUN), "run_attempt": "1", "outcomes": {"test": "success"}, "attached": None}
    if attached:
        d["attached"] = {"mode": "nightly-live", "complete": True, "section_ran": True,
                         "checks": [{"label": "live", "outcome": "PASS"}]}
    return d


def main():
    cases = []

    def case(name, docs, want_red, attempt=1):
        rows = ns.summarize(Fake(docs, attempt), REPO, RUN, 1, JOBS)
        red = {j for j, s, _ in rows if s != "GREEN"}
        cases.append((name, red == set(want_red), rows))

    all_good = {"wire-frozen-linux": good("wire-frozen-linux"),
                "playwright-live-macos": good("playwright-live-macos", attached=True),
                "flake-hunt-linux": good("flake-hunt-linux")}
    case("all jobs reported success", all_good, [])
    d = dict(all_good); d.pop("flake-hunt-linux")
    case("a job that died before its report (no artifact) is red", d, ["flake-hunt-linux"])
    case("a report from another attempt only (upload of this attempt failed) is red", all_good, JOBS, attempt=2)
    d = dict(all_good); d["wire-frozen-linux"] = dict(good("wire-frozen-linux"), outcomes={"test": "failure"})
    case("a failed test step is red even though the job was tolerated", d, ["wire-frozen-linux"])
    d = dict(all_good); d["wire-frozen-linux"] = dict(good("wire-frozen-linux"), outcomes={"test": "success", "reference": "failure"})
    case("a failed reference upload is red even when the comparison passed", d, ["wire-frozen-linux"])
    d = dict(all_good); d["wire-frozen-linux"] = dict(good("wire-frozen-linux"), outcomes={})
    case("a report with no step outcome is red", d, ["wire-frozen-linux"])
    d = dict(all_good); d["playwright-live-macos"] = dict(good("playwright-live-macos", True),
                                                         attached={"mode": "nightly-live", "complete": True, "section_ran": False, "checks": []})
    case("a live job whose smoke report shows the section did not run is red", d, ["playwright-live-macos"])
    d = dict(all_good); d["playwright-live-macos"] = dict(good("playwright-live-macos", True),
                                                         attached={"mode": "nightly-live", "complete": True, "section_ran": True,
                                                                   "checks": [{"label": "live", "outcome": "FAIL"}]})
    case("a live FAIL row (e.g. node/npm missing) is red", d, ["playwright-live-macos"])
    d = dict(all_good); d["flake-hunt-linux"] = dict(good("flake-hunt-linux"), run_id="1")
    case("a report naming another run is red", d, ["flake-hunt-linux"])

    # capture: outcomes come from the environment, the smoke report is summarized
    with tempfile.TemporaryDirectory() as td:
        rep = os.path.join(td, "r.json")
        json.dump({"mode": "nightly-live", "complete": True, "parts": [
            {"name": "preamble", "started": True, "ended": True, "checks": []},
            {"name": "playwright-live", "started": True, "ended": True, "checks": [{"label": "x", "outcome": "FAIL"}]}]},
            open(rep, "w"))
        out = os.path.join(td, "o.json")
        env = dict(os.environ, OUTCOME_LIVE="failure", GITHUB_RUN_ID=str(RUN))
        subprocess.run([sys.executable, os.path.join(HERE, "nightly_summary.py"), "--capture", "playwright-live-linux",
                        "--attach", rep, "--out", out], env=env, capture_output=True, check=True)
        doc = json.load(open(out))
        status, _ = ns.judge("playwright-live-linux", doc, RUN)
        cases.append(("capture records the real failure outcome and the live FAIL row",
                      doc["outcomes"] == {"live": "failure"} and doc["attached"]["section_ran"] and status == "RED", doc))

    bad = 0
    for name, ok, info in cases:
        print(f"  {'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f" — {info}"))
        bad += not ok
    print(f"nightly reporting cases: {len(cases) - bad}/{len(cases)}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
