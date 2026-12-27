#!/usr/bin/env python3
"""Divide the release smoke sections evenly over the parts, by measured time.

    gh run view RUN --repo R --json jobs > run.json
    gh run download RUN --repo R --dir reports --pattern 'smoke-*'
    python3 scripts/smoke_shards.py --run run.json reports/*/*.json [--write]

A FILE is a smoke report (smoke_test.py --report) or {"macos": {SECTION: seconds}, ...}.
A section named in several files counts with its average. The rest of a part's
job (build, the other checks, start) comes from --run, or from --fixed
macos=52,16,... in minutes; without either, only the sections are divided.

It starts from the division in scripts/fixtures/smoke-shards.json and moves as
little as possible, because a section that gets new neighbours is a new test.
--parts macos=5 changes the number of parts; the jobs in ci.yml must follow.
Without --write it only prints. scripts/ci_inventory_test.py checks the result.
"""
import argparse
import json
import re
import sys

from smoke_coverage import SHARD_MAP, source_sections

PLATFORMS = ("linux", "macos")
WORTH = 20.0  # seconds; a smaller gain is noise and not worth a new neighbour


def read_times(paths):
    """{platform: {section: seconds}}, averaged over the files that name it."""
    found = {p: {} for p in PLATFORMS}
    for path in paths:
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        if "parts" in doc:
            doc = {doc["platform"]: {p["name"]: p["seconds"] for p in doc["parts"]
                                     if p["kind"] == "section" and p.get("ended")}}
        for plat in PLATFORMS:
            for name, seconds in doc.get(plat, {}).items():
                found[plat].setdefault(name, []).append(float(seconds))
    return {plat: {n: sum(v) / len(v) for n, v in names.items()} for plat, names in found.items()}


def fixed_from_run(run):
    """{platform: {part: seconds}}: each smoke job's length without its sections."""
    from datetime import datetime

    def length(o):
        a, b = (datetime.fromisoformat(o[k].replace("Z", "+00:00")) for k in ("startedAt", "completedAt"))
        return (b - a).total_seconds()
    out = {p: {} for p in PLATFORMS}
    for job in run["jobs"]:
        m = re.match(r"(Linux|macOS) smoke ([1-9])/[1-9]", job["name"])
        if m:
            smoke = sum(length(s) for s in job["steps"] if s["name"] == "Smoke test")
            out[m.group(1).lower()][int(m.group(2)) - 1] = length(job) - smoke
    return out


def divide(parts, seconds, fixed):
    """Shorten the longest part by one move or one swap at a time, while that is worth it."""
    parts = [list(p) for p in parts]
    load = [fixed[i] + sum(seconds[n] for n in p) for i, p in enumerate(parts)]
    while True:
        a = max(range(len(parts)), key=lambda i: load[i])
        best = (load[a] - WORTH, None)
        for b in range(len(parts)):
            if b == a:
                continue
            for n in parts[a]:
                for m in [None] + parts[b]:
                    if len(parts[a]) == 1 and m is None:
                        continue
                    d = seconds[n] - (seconds[m] if m else 0.0)
                    longer = max(load[a] - d, load[b] + d)
                    if longer < best[0]:
                        best = (longer, (b, n, m, d))
        if best[1] is None:
            return parts, load
        b, n, m, d = best[1]
        parts[a].remove(n)
        parts[b].append(n)
        if m:
            parts[b].remove(m)
            parts[a].append(m)
        load[a] -= d
        load[b] += d


def per_platform(values, convert):
    out = {}
    for v in values:
        plat, _, rest = v.partition("=")
        if plat not in PLATFORMS or not rest:
            sys.exit(f"expected linux=... or macos=..., got {v!r}")
        out[plat] = convert(rest)
    return out


def main(argv):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("files", nargs="+", metavar="FILE")
    p.add_argument("--run", help="output of `gh run view RUN --json jobs`")
    p.add_argument("--fixed", action="append", default=[], metavar="PLATFORM=MIN,MIN,...")
    p.add_argument("--parts", action="append", default=[], metavar="PLATFORM=N")
    p.add_argument("--write", action="store_true")
    a = p.parse_args(argv)
    times = read_times(a.files)
    fixed = {plat: {} for plat in PLATFORMS}
    if a.run:
        with open(a.run, encoding="utf-8") as f:
            fixed = fixed_from_run(json.load(f))
    for plat, minutes in per_platform(a.fixed, lambda s: [60 * float(x) for x in s.split(",")]).items():
        fixed[plat] = dict(enumerate(minutes))
    counts = per_platform(a.parts, int)
    with open(SHARD_MAP, encoding="utf-8") as f:
        smap = json.load(f)
    excluded = smap["excluded_sections"]["release"]
    names = [n for n in source_sections() if n not in excluded]
    for plat in PLATFORMS:
        if not times[plat]:
            print(f"{plat}: no times given, stays as it is")
            continue
        unknown = [n for n in names if n not in times[plat]]
        if unknown:
            sys.exit(f"{plat}: no time for {', '.join(unknown)}")
        seconds = times[plat]
        want = counts.get(plat, len(smap[plat]))
        # Sections that are new, or whose part is gone, start in the first part.
        parts = [[n for n in s if n in names] for s in smap[plat][:want]]
        parts += [[] for _ in range(want - len(parts))]
        placed = {n for s in parts for n in s}
        parts[0] += [n for n in names if n not in placed]
        rest = [fixed[plat].get(i, 0.0) for i in range(want)]
        before = [rest[i] + sum(seconds[n] for n in s) for i, s in enumerate(parts)]
        home = {n: i for i, s in enumerate(parts) for n in s}
        parts, load = divide(parts, seconds, rest)
        if not all(parts):
            sys.exit(f"{plat}: a part would stay empty; its other work is already longer than the rest")
        moved = sum(home[n] != i for i, s in enumerate(parts) for n in s)
        print(f"{plat}: {len(names)} sections, {moved} moved; minutes before "
              f"{', '.join(f'{x / 60:.1f}' for x in before)}; after {', '.join(f'{x / 60:.1f}' for x in load)}")
        smap[plat] = [[n for n in names if n in s] for s in parts]
    if a.write:
        with open(SHARD_MAP, "w", encoding="utf-8") as f:
            f.write(json.dumps(smap, indent=1) + "\n")
        print(f"wrote {SHARD_MAP}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
