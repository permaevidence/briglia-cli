#!/usr/bin/env python3
"""Nightly reporting (CI_PUBLIC_ONLY_PLAN §4.2): real outcomes, never inferred.

Every nightly job is `continue-on-error: true`, so GitHub's own conclusion of
a failed job is tolerated and the run stays green. This script records and
reads the REAL step outcomes instead.

  --capture JOB --out FILE [--attach SMOKE_REPORT]
      Run by each nightly job's final `if: always()` step. Reads the outcome
      of every test step from the environment (OUTCOME_<STEP_ID>, set from
      `steps.<id>.outcome`) and writes {schema, job, outcomes, attached}.
      A smoke report given with --attach is summarized into it (did the
      playwright-live section start, end, and record checks?).

  --summarize --repo R --run-id ID --run-attempt A --jobs J1,J2,... --out FILE
      Run by the `nightly-summary` job. Lists this run's artifacts, downloads
      each job's `nightly-<job>-a<attempt>` report and writes one row per job
      to the step summary and FILE. A missing artifact, an unreadable or
      foreign report, a failed setup (no report), any outcome other than
      `success`, or an attached smoke report that does not show its section
      executed is RED. Nothing is inferred green. Exits 1 when any row is red
      (the job tolerates it; the row stays visible).
"""
import argparse
import io
import json
import os
import re
import sys
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


def capture(job, out, attach):
    outcomes = {}
    for key, value in sorted(os.environ.items()):
        if key.startswith("OUTCOME_"):
            outcomes[key[len("OUTCOME_"):].lower()] = value
    doc = {"schema": 1, "job": job, "run_id": os.environ.get("GITHUB_RUN_ID"),
           "run_attempt": os.environ.get("GITHUB_RUN_ATTEMPT"), "outcomes": outcomes, "attached": None}
    if attach:
        try:
            with open(attach, encoding="utf-8") as f:
                rep = json.load(f)
            live = [p for p in rep.get("parts", []) if p.get("name") == "playwright-live"]
            doc["attached"] = {
                "mode": rep.get("mode"), "complete": rep.get("complete"),
                "section_ran": bool(live) and live[0].get("started") is True and live[0].get("ended") is True,
                "checks": [c for p in live for c in p.get("checks", [])],
            }
        except (OSError, ValueError, AttributeError) as e:
            doc["attached"] = {"error": f"unreadable smoke report: {e}"}
    with open(out, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=1)
        f.write("\n")
    print(json.dumps(doc))
    return 0


def judge(job, doc, run_id):
    """Return (status, note) for one job's captured report."""
    if not isinstance(doc, dict) or doc.get("schema") != 1 or doc.get("job") != job:
        return "RED", "report malformed or for another job"
    if str(doc.get("run_id")) != str(run_id):
        return "RED", "report from another run"
    outcomes = doc.get("outcomes")
    if not isinstance(outcomes, dict) or not outcomes:
        return "RED", "no test step outcome recorded"
    bad = {k: v for k, v in outcomes.items() if v != "success"}
    if bad:
        return "RED", "step outcomes: " + ", ".join(f"{k}={v}" for k, v in sorted(bad.items()))
    att = doc.get("attached")
    if att is not None:
        if not isinstance(att, dict) or att.get("error"):
            return "RED", (att or {}).get("error", "attached smoke report malformed")
        if att.get("mode") != "nightly-live" or att.get("complete") is not True or not att.get("section_ran"):
            return "RED", "the live section did not run to completion"
        if not att.get("checks") or any(c.get("outcome") != "PASS" for c in att["checks"]):
            return "RED", "live checks did not all pass"
    return "GREEN", "all test steps succeeded"


def summarize(fetcher, repo, run_id, run_attempt, jobs):
    listing = fetcher.json(f"repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100")
    arts = listing.get("artifacts", []) if isinstance(listing, dict) else []
    rows = []
    for job in jobs:
        name = f"nightly-{job}-a{run_attempt}"
        matches = [a for a in arts if isinstance(a, dict) and a.get("name") == name and a.get("expired") is False]
        if len(matches) != 1:
            rows.append((job, "RED", f"{len(matches)} report artifacts named {name} (job died before its report, or upload failed)"))
            continue
        try:
            blob = fetcher.raw(f"repos/{repo}/actions/artifacts/{matches[0]['id']}/zip")
            zf = zipfile.ZipFile(io.BytesIO(blob))
            members = zf.namelist()
            if members != [f"nightly-{job}.json"]:
                raise ValueError(f"artifact holds {members}")
            doc = json.loads(zf.read(members[0]).decode("utf-8"))
        except Exception as e:  # noqa: BLE001 - any unreadable report is red
            rows.append((job, "RED", f"report unreadable: {e}"))
            continue
        status, note = judge(job, doc, run_id)
        rows.append((job, status, note))
    return rows


def main(argv):
    p = argparse.ArgumentParser()
    p.add_argument("--capture")
    p.add_argument("--attach")
    p.add_argument("--summarize", action="store_true")
    p.add_argument("--repo")
    p.add_argument("--run-id", type=int)
    p.add_argument("--run-attempt", type=int)
    p.add_argument("--jobs")
    p.add_argument("--out", required=True)
    a = p.parse_args(argv)
    if a.capture:
        if not re.fullmatch(r"[a-z0-9-]+", a.capture):
            p.error("bad job id")
        return capture(a.capture, a.out, a.attach)
    if not (a.summarize and a.repo and a.run_id and a.run_attempt and a.jobs):
        p.error("--summarize needs --repo --run-id --run-attempt --jobs")
    from smoke_coverage import GitHubFetcher, Refused
    token = os.environ.get("GH_TOKEN")
    jobs = a.jobs.split(",")
    try:
        if not token:
            raise Refused("GH_TOKEN is not set")
        rows = summarize(GitHubFetcher(token), a.repo, a.run_id, a.run_attempt, jobs)
    except Refused as e:
        rows = [(job, "RED", f"artifact listing unavailable: {e}") for job in jobs]
    red = [r for r in rows if r[1] != "GREEN"]
    table = ["| nightly job | result | note |", "|---|---|---|"] + [f"| {j} | {s} | {n} |" for j, s, n in rows]
    print("\n".join(table))
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write("## Nightly result\n\n" + "\n".join(table) + "\n")
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump({"schema": 1, "run_id": a.run_id, "run_attempt": a.run_attempt,
                   "rows": [{"job": j, "result": s, "note": n} for j, s, n in rows],
                   "red": len(red)}, f, indent=1)
        f.write("\n")
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
