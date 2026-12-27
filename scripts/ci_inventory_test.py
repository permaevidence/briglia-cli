#!/usr/bin/env python3
"""CI inventory test v3: nothing dropped, nothing weakened, every move reviewed.

The pre-split workflow (one Linux job, one macOS job) is frozen in
scripts/fixtures/ci-inventory.json, recorded from an exact commit and re-derived
from that commit on every run; its reviewed amendments give the RECORDED state:
exactly the steps the pre-v3 workflow ran, per platform.

v3 (CI_PUBLIC_ONLY_PLAN §9) maps that recorded state onto the release tier
(.github/workflows/ci.yml) and the nightly tier (.github/workflows/nightly.yml)
through scripts/fixtures/ci-tiers.json:

  * a tier map: one entry per recorded step (and per nested sub-command that
    moves on its own), with its tiers (R, N or X), jobs, fast-list membership,
    and its reason (n_reason a/b/c for N, x_reason A1..A7 for X);
  * a closed list of reviewed transformations T1..T16: each changed step is the
    exact `after` text of one transformation listed for that (entry, job) pair;
    every other step is the recorded text, byte for byte;
  * per job, the exact frozen header (name, runs-on, container, if,
    continue-on-error, needs, permissions, outputs) and the exact ordered step
    list; both workflows must equal that rendering key for key;
  * named rules on top: the T8 job conditions, nightly tolerance, no
    continue-on-error in the release tier, prerequisites (Build before its
    binary consumers, Playwright before the browser test, uploads after their
    producers), pinned smoke invocations per shard;
  * the `CI complete` aggregator and the smoke-coverage step as exact templates
    with frozen dependency ids, plus a bounded behavioural oracle of the
    aggregator under `bash -e` (all success, each dependency failed/cancelled/
    skipped, missing/extra key, malformed/empty input, 20 seeded multi-failures);
  * the smoke shard map against the sections parsed from scripts/smoke_test.py,
    no section reading another section's locals, and the selection controls
    (release excludes the live row even with node/npm on PATH; nightly-live
    fails without them and its report shows the section ran);
  * the fast list tools/prepromote.sh runs (every row a real release command);
  * the smoke coverage, nightly summary and discovery selection unit tests
    (scripts/smoke_coverage_test.py, scripts/ci_program_test.py,
    scripts/nightly_summary_test.py, scripts/discovery_smoke_test.py);
  * deliberate breaks: mutated copies of the workflows, the fixtures and the
    shard map must each fail for the reason they break.

The YAML is read by ONE small strict parser for exactly the subset the
workflows use. Anything outside the subset is an error, never skipped.

Modes:
  (no argument)            full check (CI mode)
  --record COMMIT          (re)write the 0.2.58 fixture from COMMIT:.github/workflows/ci.yml
  --psych REF [REF ...]    one-time oracle comparison against Ruby Psych
                           (REF is a file path or COMMIT:PATH); not a CI path
"""
import collections
import concurrent.futures
import copy
import hashlib
import itertools
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOW_PATH = ".github/workflows/ci.yml"
FIXTURE_PATH = os.path.join(ROOT, "scripts", "fixtures", "ci-inventory.json")


# ---------------------------------------------------------------------------
# Strict YAML-subset parser
# ---------------------------------------------------------------------------

class ParseError(Exception):
    pass


KEY_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_.-]*):(?:$| (.*)$)")
# YAML 1.1 words a full YAML loader would turn into booleans or null.
AMBIGUOUS_WORDS = {
    "y", "Y", "yes", "Yes", "YES", "n", "N", "no", "No", "NO",
    "on", "On", "ON", "off", "Off", "OFF",
    "True", "TRUE", "False", "FALSE",
    "null", "Null", "NULL", "~",
}
INT_RE = re.compile(r"^-?(0|[1-9][0-9]*)$")
PLAIN_FORBIDDEN_START = set("[]{}&*!|>'\"%@`#,?<")


def _indent(line):
    return len(line) - len(line.lstrip(" "))


def _is_blank(line):
    return line.strip(" ") == ""


def _is_comment(line):
    return line.lstrip(" ").startswith("#")


class _Parser:
    def __init__(self, text):
        if "\r" in text:
            raise ParseError("carriage return in file")
        if "\ufeff" in text:
            raise ParseError("byte-order mark in file")
        lines = text.split("\n")
        if lines and lines[-1] == "":
            lines.pop()
        for no, line in enumerate(lines, 1):
            if line == "---" or line.startswith("--- ") or line == "..." or line.startswith("... "):
                raise ParseError(f"line {no}: document marker (multiple documents are not supported)")
            if line.startswith("%"):
                raise ParseError(f"line {no}: directive")
        self.lines = lines
        self.n = len(lines)

    def err(self, i, msg):
        return ParseError(f"line {i + 1}: {msg}: {self.lines[i]!r}" if i < self.n else f"end of file: {msg}")

    def skip(self, i):
        while i < self.n and (_is_blank(self.lines[i]) or _is_comment(self.lines[i])):
            i += 1
        return i

    # -- top level: a mapping at column 0; `on:` kept as raw text -----------
    def parse_workflow(self):
        doc = {}
        i = self.skip(0)
        while i < self.n:
            line = self.lines[i]
            if "\t" in line:
                raise self.err(i, "tab character")
            if _indent(line) != 0:
                raise self.err(i, "unexpected indentation at top level")
            m = KEY_RE.match(line)
            if not m:
                raise self.err(i, "unrecognised line")
            key = m.group(1)
            if key in doc:
                raise self.err(i, f"duplicate key {key!r}")
            if key == "on":
                j = i + 1
                while j < self.n and not (self.lines[j] != "" and self.lines[j][0] not in " #"):
                    j += 1
                doc["on"] = "\n".join(self.lines[i:j]) + "\n"
                i = self.skip(j)
                continue
            if key in AMBIGUOUS_WORDS:
                raise self.err(i, f"ambiguous key {key!r}")
            value, i = self.parse_value(i, 0, m.group(2))
            doc[key] = value
        return doc

    def parse_block(self, i, ind):
        content = self.lines[i][ind:]
        if content == "-" or content.startswith("- "):
            return self.parse_seq(i, ind)
        return self.parse_map(i, ind)

    def parse_map(self, i, ind):
        result = {}
        while i < self.n:
            line = self.lines[i]
            li = _indent(line)
            if li < ind:
                break
            if "\t" in line:
                raise self.err(i, "tab character")
            if li > ind:
                raise self.err(i, "inconsistent indentation")
            content = line[ind:]
            if content == "-" or content.startswith("- "):
                raise self.err(i, "sequence entry where a mapping key was expected")
            m = KEY_RE.match(content)
            if not m:
                raise self.err(i, "unrecognised line")
            key = m.group(1)
            if key in AMBIGUOUS_WORDS:
                raise self.err(i, f"ambiguous key {key!r}")
            if key in result:
                raise self.err(i, f"duplicate key {key!r}")
            value, i = self.parse_value(i, ind, m.group(2))
            result[key] = value
        return result, i

    def parse_seq(self, i, ind):
        items = []
        while i < self.n:
            line = self.lines[i]
            li = _indent(line)
            if li < ind:
                break
            if "\t" in line:
                raise self.err(i, "tab character")
            if li > ind:
                raise self.err(i, "inconsistent indentation")
            content = line[ind:]
            if not (content == "-" or content.startswith("- ")):
                raise self.err(i, "mapping key where a sequence entry was expected")
            if content == "-":
                j = self.skip(i + 1)
                if j >= self.n or _indent(self.lines[j]) <= ind:
                    raise self.err(i, "empty sequence entry")
                value, i = self.parse_block(j, _indent(self.lines[j]))
                items.append(value)
                continue
            rest = content[2:]
            if rest.startswith(" "):
                raise self.err(i, "more than one space after '-'")
            if KEY_RE.match(rest):
                # `- key: value` opens a mapping whose keys sit at ind + 2.
                self.lines[i] = " " * (ind + 2) + rest
                value, i = self.parse_map(i, ind + 2)
                items.append(value)
                continue
            value = self.parse_scalar(i, rest)
            j = self.skip(i + 1)
            if j < self.n and _indent(self.lines[j]) > ind:
                raise self.err(j, "continuation lines of a plain scalar are not supported")
            items.append(value)
            i = j
        return items, i

    def parse_value(self, i, ind, rest):
        if rest is None or rest.strip(" ") == "" or rest.lstrip(" ").startswith("#"):
            j = self.skip(i + 1)
            if j >= self.n or _indent(self.lines[j]) <= ind:
                raise self.err(i, "empty value")
            return self.parse_block(j, _indent(self.lines[j]))
        if rest == "|":
            return self.parse_literal(i, ind)
        if rest[0] in "|>":
            raise self.err(i, "unsupported block scalar (only plain '|' is allowed)")
        value = self.parse_scalar(i, rest)
        j = self.skip(i + 1)
        if j < self.n and _indent(self.lines[j]) > ind:
            raise self.err(j, "continuation lines of a plain scalar are not supported")
        return value, j

    def parse_literal(self, i, ind):
        j = i + 1
        k = j
        while k < self.n and _is_blank(self.lines[k]):
            k += 1
        if k >= self.n or _indent(self.lines[k]) <= ind:
            raise self.err(i, "empty block scalar")
        bi = _indent(self.lines[k])
        out = []
        while j < self.n:
            line = self.lines[j]
            if _is_blank(line):
                if len(line) > bi:
                    raise self.err(j, "whitespace-only line deeper than the block indentation")
                out.append("")
                j += 1
                continue
            li = _indent(line)
            if li < bi:
                if li > ind and not _is_comment(line):
                    raise self.err(j, "inconsistent indentation in block scalar")
                break
            out.append(line[bi:])
            j += 1
        while out and out[-1] == "":
            out.pop()
        return "\n".join(out) + "\n", self.skip(j)

    def parse_scalar(self, i, s):
        if "\t" in s:
            raise self.err(i, "tab character")
        if s.startswith("'") or s.startswith('"'):
            q = s[0]
            end = s.find(q, 1)
            if end < 0:
                raise self.err(i, "unterminated quoted scalar")
            value = s[1:end]
            tail = s[end + 1:]
            if tail and not re.match(r"^ +(#.*)?$", tail):
                raise self.err(i, "text after a quoted scalar (escapes and '' are not supported)")
            if q == '"' and "\\" in value:
                raise self.err(i, "backslash escape in double-quoted scalar")
            return value
        k = s.find(" #")
        if k >= 0:
            s = s[:k]
        s = s.rstrip(" ")
        if s == "":
            raise self.err(i, "empty scalar")
        if s[0] in PLAIN_FORBIDDEN_START:
            raise self.err(i, f"unsupported indicator {s[0]!r} at the start of a plain scalar")
        if s == "-" or s.startswith("- "):
            raise self.err(i, "unsupported plain scalar")
        if ": " in s or s.endswith(":"):
            raise self.err(i, "plain scalar containing ': '")
        if s in ("true", "false"):
            return s == "true"
        if s in AMBIGUOUS_WORDS:
            raise self.err(i, f"ambiguous plain scalar {s!r}")
        if INT_RE.match(s):
            return int(s)
        if re.match(r"^[-+]?\.?[0-9]", s) or re.match(r"^[-+]?\.(inf|Inf|INF|nan|NaN|NAN)$", s):
            raise self.err(i, f"numeric-looking plain scalar {s!r} (quote it)")
        return s


def parse_workflow(text):
    return _Parser(text).parse_workflow()


def parse_document(text):
    """Parse a generic document (used by the parser tests): a column-0 mapping."""
    p = _Parser(text)
    i = p.skip(0)
    if i >= p.n:
        raise ParseError("empty document")
    value, i = p.parse_block(i, 0)
    if i < p.n:
        raise p.err(i, "trailing content")
    return value


def canon(obj):
    return json.dumps(obj, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


# ---------------------------------------------------------------------------
# Fixture: derive the frozen inventory from the pre-split workflow
# ---------------------------------------------------------------------------

def _is_checkout(step):
    return isinstance(step.get("uses"), str) and step["uses"].startswith("actions/checkout@") \
        and step.get("with") == {"fetch-depth": 0}


# The explicit setup list (plan §5.2). Anything else is a test step.
SETUP_SPEC = {
    "linux": [
        ("checkout", _is_checkout),
        ("safe-directory", lambda s: s.get("name") == "Trust the exact checkout in the Swift container"),
        ("deps", lambda s: s.get("name") == "Install runtime dependencies"),
        ("node", lambda s: isinstance(s.get("name"), str) and s["name"].startswith("Install Node.js LTS")),
    ],
    "macos": [
        ("checkout", _is_checkout),
    ],
}


def derive_inventory(text):
    doc = parse_workflow(text)
    if set(doc) != {"name", "on", "jobs"}:
        raise ParseError(f"pre-split workflow keys {sorted(doc)}")
    jobs = doc["jobs"]
    if set(jobs) != {"linux", "macos"}:
        raise ParseError(f"pre-split job ids {sorted(jobs)}")
    platforms = {}
    for plat in ("linux", "macos"):
        job = jobs[plat]
        allowed = {"name", "runs-on", "container", "steps"} if plat == "linux" else {"name", "runs-on", "steps"}
        if set(job) != allowed:
            raise ParseError(f"pre-split job {plat} keys {sorted(job)}")
        steps = job["steps"]
        spec = SETUP_SPEC[plat]
        setup = []
        for (sid, pred), step in zip(spec, steps):
            if not pred(step):
                raise ParseError(f"{plat}: setup step {sid!r} not found at position {len(setup)}")
            setup.append({"id": sid, "step": step})
        tests = steps[len(spec):]
        for t in tests:
            for sid, pred in spec:
                if pred(t):
                    raise ParseError(f"{plat}: setup-like step {sid!r} among test steps")
        keys = [canon(t) for t in tests]
        if len(set(keys)) != len(keys):
            raise ParseError(f"{plat}: duplicate test step in the pre-split job")
        platforms[plat] = {
            "source_job": plat,
            "runs_on": job["runs-on"],
            "container": job.get("container"),
            "setup": setup,
            "tests": tests,
        }
    return {
        "workflow": {"name": doc["name"], "on_raw": doc["on"]},
        "platforms": platforms,
    }


def git(*args, binary=False):
    p = subprocess.run(["git", *args], cwd=ROOT, capture_output=True)
    if p.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)} failed: {p.stderr.decode(errors='replace').strip()}")
    return p.stdout if binary else p.stdout.decode()


def record(commit):
    full = git("rev-parse", "--verify", f"{commit}^{{commit}}").strip()
    blob = git("show", f"{full}:{WORKFLOW_PATH}", binary=True)
    inv = derive_inventory(blob.decode("utf-8"))
    fixture = {
        "comment": "Frozen inventory of the pre-split CI workflow. Re-derived from source.commit by "
                   "scripts/ci_inventory_test.py on every run. Later CI changes go in `amendments` "
                   "({op: add|remove|replace|job-setup, platform, step, reason}).",
        "schema": 1,
        "source": {"commit": full, "path": WORKFLOW_PATH, "sha256": hashlib.sha256(blob).hexdigest()},
        **inv,
        "amendments": [],
    }
    with open(FIXTURE_PATH, "w", encoding="utf-8") as f:
        json.dump(fixture, f, indent=2, sort_keys=True, ensure_ascii=False)
        f.write("\n")
    print(f"recorded {FIXTURE_PATH} from {full} (sha256 {fixture['source']['sha256']})")


def load_fixture():
    with open(FIXTURE_PATH, encoding="utf-8") as f:
        return json.load(f)


def verify_provenance(fixture):
    errors = []
    src = fixture.get("source", {})
    commit = src.get("commit", "")
    if not re.fullmatch(r"[0-9a-f]{40}", commit or ""):
        return [f"fixture source commit {commit!r} is not a full SHA"]
    try:
        git("cat-file", "-e", f"{commit}^{{commit}}")
        subprocess.run(["git", "merge-base", "--is-ancestor", commit, "HEAD"], cwd=ROOT, check=True,
                       capture_output=True)
    except (RuntimeError, subprocess.CalledProcessError):
        return [f"fixture source commit {commit} is not an ancestor of HEAD (full history checked out?)"]
    blob = git("show", f"{commit}:{src.get('path')}", binary=True)
    digest = hashlib.sha256(blob).hexdigest()
    if digest != src.get("sha256"):
        errors.append(f"source file sha256 {digest} != fixture {src.get('sha256')}")
    try:
        derived = derive_inventory(blob.decode("utf-8"))
    except ParseError as e:
        return errors + [f"cannot re-derive the fixture: {e}"]
    for key in ("workflow", "platforms"):
        if canon(derived[key]) != canon(fixture.get(key)):
            errors.append(f"fixture {key!r} differs from the inventory re-derived from {commit[:12]}")
    return errors


# ---------------------------------------------------------------------------
# Recorded steps: the 0.2.58 inventory plus its reviewed amendments
# ---------------------------------------------------------------------------

def expected_tests(fixture, plat):
    exp = [canon(t) for t in fixture["platforms"][plat]["tests"]]
    for a in fixture.get("amendments", []):
        if a.get("platform") != plat:
            continue
        if not a.get("reason"):
            raise ValueError("amendment without a reason")
        if a.get("op") == "job-setup":
            continue  # validated and placed by job_setup_steps(), not a test step
        if a.get("op") == "add":
            exp.append(canon(a["step"]))
        elif a.get("op") == "remove":
            exp.remove(canon(a["step"]))
        elif a.get("op") == "replace":
            # In-place edit of one frozen step (keeps its position for the order check).
            # Deliberately narrow: only the `run` value may change; every other key and
            # value (name, if, env, shell, continue-on-error, ...) must stay identical.
            old, new = a["step"], a["with"]
            if not isinstance(old, dict) or not isinstance(new, dict):
                raise ValueError("replace amendment needs mapping `step` and `with`")
            if {k: v for k, v in old.items() if k != "run"} != {k: v for k, v in new.items() if k != "run"} \
                    or set(old) != set(new) or "run" not in old:
                raise ValueError("replace amendment may change only the `run` value of a step")
            if not isinstance(new["run"], str) or not new["run"]:
                raise ValueError("replace amendment `run` must be a non-empty string")
            exp[exp.index(canon(old))] = canon(new)
        else:
            raise ValueError(f"unknown amendment op {a.get('op')!r}")
    return exp


JOB_SETUP_KEYS = {"name", "run"}
# Exact, reviewed job-setup commands. A literal "no swift build" test let
# `swift  build` or an indirectly building script through (Codex, swap review
# 2026-10-21 note 2); a new setup command now needs its own entry here.
APPROVED_JOB_SETUP_RUNS = frozenset({"python3 scripts/ci_host_swap.py"})


def job_setup_steps(fixture):
    """{platform: [canon(step), ...]} from the `job-setup` amendments, validated.

    Deliberately narrow: the step is exactly {name, run} (no if/env/shell/
    continue-on-error/...), its run is one of APPROVED_JOB_SETUP_RUNS (exact
    string), and it is not a frozen setup, test or inventory step.
    """
    frozen = {canon(s["step"]) for p in ("linux", "macos") for s in fixture["platforms"][p]["setup"]}
    frozen |= {canon(t) for p in ("linux", "macos") for t in fixture["platforms"][p]["tests"]}
    frozen.add(canon(INVENTORY_STEP))
    out = {"linux": [], "macos": []}
    for a in fixture.get("amendments", []):
        if a.get("op") != "job-setup":
            continue
        step = a.get("step")
        if set(a) != {"op", "platform", "step", "reason"} or a.get("platform") not in out \
                or not isinstance(a.get("reason"), str) or not a["reason"]:
            raise ValueError("job-setup amendment must be exactly {op, platform, step, reason} with a known platform")
        if not isinstance(step, dict) or set(step) != JOB_SETUP_KEYS \
                or not all(isinstance(step[k], str) and step[k] for k in JOB_SETUP_KEYS):
            raise ValueError("job-setup amendment step must be exactly {name, run} with non-empty strings")
        if step["run"] not in APPROVED_JOB_SETUP_RUNS:
            raise ValueError("job-setup amendment step run is not an approved setup command")
        c = canon(step)
        if c in frozen or any(c in v for v in out.values()):
            raise ValueError("job-setup amendment step duplicates a frozen or another job-setup step")
        out[a["platform"]].append(c)
    return out



# ---------------------------------------------------------------------------
# v3: tier map and closed transformation list (CI_PUBLIC_ONLY_PLAN §9)
# ---------------------------------------------------------------------------
# The recorded state is the 0.2.58 inventory above plus its reviewed
# amendments: exactly the steps today's (pre-v3) workflow ran, per platform.
# scripts/fixtures/ci-tiers.json maps EVERY recorded step (and the nested
# sub-commands that move separately) to its tiers (R = ci.yml release jobs,
# N = nightly.yml jobs, X = retired with a reason A1..A7), and freezes, per
# job, the exact ordered step list. A step is either the recorded text
# (identity) or the exact `after` text of a transformation T1..T16 listed for
# that (entry, job) pair. Nothing else is accepted: both workflows must equal
# the rendering of the fixture step for step, key for key.

TIERS_PATH = os.path.join(ROOT, "scripts", "fixtures", "ci-tiers.json")
SMOKE_PATH = os.path.join(ROOT, "scripts", "smoke_test.py")
SHARDS_PATH = os.path.join(ROOT, "scripts", "fixtures", "smoke-shards.json")
FLAKE_PATH = os.path.join(ROOT, "scripts", "fixtures", "flake-hunt.json")
WORKFLOWS = {"ci": ".github/workflows/ci.yml", "nightly": ".github/workflows/nightly.yml"}
AGG_ID = "ci-complete"
AGG_NAME = "CI complete"
COVERAGE_ID = "smoke-coverage"
SUMMARY_ID = "nightly-summary"
INVENTORY_STEP = {
    "name": "CI inventory (every pre-split step still runs, unchanged)",
    "run": "python3 scripts/ci_inventory_test.py",
}
# T8: the only job-level conditions (exact strings).
IF_RELEASE = "vars.CI_AUTORUN == 'true' || github.event_name == 'workflow_dispatch'"
IF_RELEASE_ALWAYS = "always() && (vars.CI_AUTORUN == 'true' || github.event_name == 'workflow_dispatch')"
IF_NIGHTLY = "vars.CI_AUTORUN == 'true'"
IF_NIGHTLY_ALWAYS = "always() && vars.CI_AUTORUN == 'true'"
TRANSFORM_IDS = {f"T{i}" for i in range(1, 17)} - {"T8"}
X_REASONS = {f"A{i}" for i in range(1, 8)}
N_REASONS = {"a", "b", "c"}
RESULTS = ("success", "failure", "cancelled", "skipped")
BUILD_RUNS = ("swift build", "swift build -j 2",
              "python3 scripts/ci_program.py get",  # check_shared_program says where
              # plan v7.11 §34.5: the nightly toolchain jobs build in the Swift container and run on the host
              'docker run --rm -v "$PWD:/src" -w /src swift:6.1-jammy bash -c "git config --global --add safe.directory /src && swift build --static-swift-stdlib -j 2 && chown -R $(id -u):$(id -g) .build"')
JOB_KEYS = {"name", "runs-on", "container", "if", "continue-on-error", "needs", "permissions", "outputs", "steps"}


def load_tiers():
    with open(TIERS_PATH, encoding="utf-8") as f:
        return json.load(f)


def platform_of(job_header):
    return "macos" if str(job_header.get("runs-on", "")).startswith("macos") else "linux"


def recorded_steps(fixture):
    """{entry key: step mapping} for every step the pre-v3 workflow ran."""
    out = {}
    for plat in ("linux", "macos"):
        for s in fixture["platforms"][plat]["setup"]:
            out[f"{plat}:setup:{s['id']}"] = s["step"]
        out[f"{plat}:inventory"] = INVENTORY_STEP
        for c in expected_tests(fixture, plat):
            st = json.loads(c)
            key = f"{plat}:{st.get('name')}"
            if key in out:
                raise ValueError(f"two recorded steps named {key!r}")
            out[key] = st
    for c in job_setup_steps(fixture)["linux"]:
        out["linux:job-setup:swap"] = json.loads(c)
    return out


def _render_template(tiers, name):
    """The template's steps with every @PARAM@ in every string replaced."""
    t = tiers["templates"][name]

    def sub(o):
        if isinstance(o, str):
            for k, v in t["params"].items():
                o = o.replace("@" + k + "@", v)
            return o
        if isinstance(o, dict):
            return {k: sub(v) for k, v in o.items()}
        if isinstance(o, list):
            return [sub(v) for v in o]
        return o
    return sub(t["steps"])


def render_job_steps(tiers, recorded, jid):
    """The exact expected step list of one job, from the fixture layout."""
    steps = []
    for key in tiers["jobs"][jid]["layout"]:
        entry = tiers["entries"][key]
        spec = entry["jobs"][jid]
        if "template" in spec:
            steps.extend(_render_template(tiers, spec["template"]))
        elif spec["transform"] == "identity":
            steps.append(recorded[key])
        else:
            steps.extend(spec["steps"])
    return steps


def check_tier_map(fixture, tiers):
    """Consistency of the fixture itself (independent of the workflows)."""
    errs = []
    try:
        recorded = recorded_steps(fixture)
    except (ValueError, KeyError) as e:
        return [f"recorded steps: {e}"], {}
    entries, jobs = tiers.get("entries", {}), tiers.get("jobs", {})
    wf_of = {j: h["workflow"] for j, h in jobs.items()}
    # every recorded step has exactly one entry; nothing else claims to be recorded
    for key in recorded:
        if key not in entries:
            errs.append(f"tier map: recorded step without a tier entry: {key}")
    for key, e in entries.items():
        base = key.split("#", 1)[0]
        if key.startswith("new:"):
            if e.get("new") is not True:
                errs.append(f"tier map: {key}: a new entry must say new: true")
        elif base not in recorded:
            errs.append(f"tier map: {key}: no recorded step of that name")
        elif "#" in key and e.get("parent") != base:
            errs.append(f"tier map: {key}: nested entry must name its parent {base!r}")
        allowed = {"tiers", "jobs", "fast", "fast_runs", "n_reason", "x_reason", "setup", "new", "parent",
                   "excluded_sections", "note"}
        if bool(e.get("fast")) != ("fast_runs" in e):
            errs.append(f"tier map: {key}: a fast entry must freeze its fast_runs (and only a fast entry)")
        if set(e) - allowed:
            errs.append(f"tier map: {key}: unknown keys {sorted(set(e) - allowed)}")
        tiers_decl = e.get("tiers")
        if not isinstance(tiers_decl, list) or not tiers_decl or not set(tiers_decl) <= {"R", "N", "X"} \
                or ("X" in tiers_decl and tiers_decl != ["X"]):
            errs.append(f"tier map: {key}: tiers must be a non-empty subset of R,N or exactly X")
            continue
        ej = e.get("jobs", {})
        derived = sorted({"R" if wf_of.get(j) == "ci" else "N" for j in ej})
        if any(j not in jobs for j in ej):
            errs.append(f"tier map: {key}: unknown job(s) {sorted(j for j in ej if j not in jobs)}")
        if tiers_decl == ["X"]:
            if ej:
                errs.append(f"tier map: {key}: a retired (X) step must not run in any job")
            if e.get("x_reason") not in X_REASONS:
                errs.append(f"tier map: {key}: X needs x_reason in A1..A7")
        elif sorted(tiers_decl) != derived:
            errs.append(f"tier map: {key}: declared tiers {sorted(tiers_decl)} but its jobs give {derived}")
        if "N" in tiers_decl and not e.get("setup") and e.get("n_reason") not in N_REASONS:
            errs.append(f"tier map: {key}: N needs n_reason a, b or c (§3)")
        if "N" not in tiers_decl and "n_reason" in e:
            errs.append(f"tier map: {key}: n_reason without N")
        if "X" not in tiers_decl and "x_reason" in e:
            errs.append(f"tier map: {key}: x_reason without X")
        for jid, spec in ej.items():
            t = spec.get("transform")
            if "template" in spec:
                if t not in ("T14", "T15") or spec["template"] not in tiers.get("templates", {}):
                    errs.append(f"tier map: {key} in {jid}: unknown template")
            elif t == "identity":
                if key.startswith("new:") or "#" in key or "steps" in spec:
                    errs.append(f"tier map: {key} in {jid}: identity needs a recorded step and no steps")
            elif t in TRANSFORM_IDS:
                pairs = tiers.get("transforms", {}).get(t, {}).get("pairs", [])
                if [key, jid] not in pairs:
                    errs.append(f"tier map: {key} in {jid}: transform {t} does not list this (entry, job) pair")
                if not isinstance(spec.get("steps"), list) or not spec["steps"]:
                    errs.append(f"tier map: {key} in {jid}: transform {t} needs exact after steps")
            else:
                errs.append(f"tier map: {key} in {jid}: transform {t!r} is not identity or T1..T16")
            if jid in jobs and key not in jobs[jid].get("layout", []):
                errs.append(f"tier map: {key} runs in {jid} but the job layout does not place it")
    # closed transformation list: every listed pair exists
    for t, spec in tiers.get("transforms", {}).items():
        if t not in TRANSFORM_IDS:
            errs.append(f"transforms: unknown id {t}")
        for key, jid in spec.get("pairs", []):
            if entries.get(key, {}).get("jobs", {}).get(jid, {}).get("transform") != t:
                errs.append(f"transforms: {t} lists ({key}, {jid}) but that entry does not use it there")
    # layouts reference entries that run there, each once
    for jid, h in jobs.items():
        lay = h.get("layout", [])
        for key in lay:
            if jid not in entries.get(key, {}).get("jobs", {}):
                errs.append(f"job {jid}: layout places {key!r}, which has no step for this job")
        for key in {k for k in lay if lay.count(k) > 1}:
            errs.append(f"job {jid}: layout places {key!r} twice")
    # the fast list (tools/prepromote.sh): every row is a real command of its entry in a release job
    fast_entries = {k for k, e in entries.items() if e.get("fast")}
    rows = tiers.get("fast_list", [])
    if not rows:
        errs.append("fast list: empty")
    seen = set()
    for r in rows:
        if set(r) != {"id", "entry", "run"} or r["id"] in seen:
            errs.append(f"fast list: malformed or duplicate row {r!r}")
            continue
        seen.add(r["id"])
        e = entries.get(r["entry"], {})
        if not e.get("fast"):
            errs.append(f"fast list: {r['id']} names {r['entry']!r}, which is not marked fast")
            continue
        lines = set()
        for jid in e.get("jobs", {}):
            if tiers["jobs"].get(jid, {}).get("workflow") != "ci":
                continue
            for st in render_job_steps({**tiers, "jobs": {jid: {"layout": [r["entry"]]}}}, recorded, jid):
                lines |= {ln.strip() for ln in str(st.get("run", "")).splitlines()}
        if r["run"] not in lines:
            errs.append(f"fast list: {r['id']}: {r['run']!r} is not a command of {r['entry']} in a release job")
    for k in sorted(fast_entries):
        want = entries[k].get("fast_runs") or []
        got = [r["run"] for r in rows if isinstance(r, dict) and r.get("entry") == k]
        if not want or sorted(got) != sorted(want) or len(set(want)) != len(want):
            missing = [w for w in want if w not in got]
            errs.append(f"fast list: entry {k}: rows {sorted(got)} != its frozen fast_runs"
                        + (f" (missing {missing})" if missing else ""))
    return errs, recorded


def _job_header(job):
    return {k: v for k, v in job.items() if k != "steps"}


def _first_diff(got, want):
    for i, (g, w) in enumerate(zip(got, want)):
        if canon(g) != canon(w):
            return f"step {i + 1} ({w.get('name') or w.get('uses')!r}) differs"
    if len(got) != len(want):
        return f"{len(got)} steps, expected {len(want)}"
    return "differs"


def check_workflows(texts, fixture, tiers, recorded, truth_cache=None):
    """Both workflows against the fixture rendering; returns error strings."""
    errs = []
    docs = {}
    for wf, text in texts.items():
        try:
            docs[wf] = parse_workflow(text)
        except ParseError as e:
            errs.append(f"{wf}: parse error: {e}")
    if errs:
        return errs
    for wf, doc in docs.items():
        spec = tiers["workflows"][wf]
        if sorted(doc) != sorted(spec["keys"]):
            errs.append(f"{wf}: workflow keys {sorted(doc)} != {sorted(spec['keys'])}")
        if doc.get("name") != spec["name"]:
            errs.append(f"{wf}: workflow name {doc.get('name')!r} != {spec['name']!r}")
        if doc.get("on") != spec["on_raw"]:
            errs.append(f"{wf}: raw `on:` text differs from the frozen text")
        if "concurrency" in spec and canon(doc.get("concurrency")) != canon(spec["concurrency"]):
            errs.append(f"{wf}: concurrency differs from the frozen value")
        jobs = doc.get("jobs") if isinstance(doc.get("jobs"), dict) else {}
        want_ids = [j for j, h in tiers["jobs"].items() if h["workflow"] == wf]
        if list(jobs) != want_ids:
            errs.append(f"{wf}: job ids {list(jobs)} != frozen {want_ids}")
        for jid in want_ids:
            job = jobs.get(jid)
            if not isinstance(job, dict):
                errs.append(f"{jid}: missing or not a mapping")
                continue
            if set(job) - JOB_KEYS:
                errs.append(f"{jid}: job keys {sorted(job)} include keys outside {sorted(JOB_KEYS)}")
            if canon(_job_header(job)) != canon(tiers["jobs"][jid]["header"]):
                diff = sorted(k for k in set(_job_header(job)) | set(tiers["jobs"][jid]["header"])
                              if canon(_job_header(job).get(k)) != canon(tiers["jobs"][jid]["header"].get(k)))
                errs.append(f"{jid}: job keys/values differ from the frozen header ({', '.join(diff)})")
            steps = job.get("steps")
            if not isinstance(steps, list) or not all(isinstance(s, dict) for s in steps):
                errs.append(f"{jid}: steps must be a list of mappings")
                continue
            want = render_job_steps(tiers, recorded, jid)
            if [canon(s) for s in steps] != [canon(s) for s in want]:
                errs.append(f"{jid}: steps differ from the frozen layout: {_first_diff(steps, want)}")
    # The named rules run even when the exact comparison already failed, so a
    # break is reported for the rule it breaks (and the exact comparison is
    # never the only line of defence).
    if all(isinstance(d.get("jobs"), dict) for d in docs.values()) and set(docs) == {"ci", "nightly"}:
        errs += check_conditions(docs, tiers)
        errs += check_prerequisites(docs)
        errs += check_shared_program(docs)
        if isinstance(docs["ci"]["jobs"].get(AGG_ID), dict):
            errs += check_aggregator(docs["ci"]["jobs"], tiers, truth_cache)
        else:
            errs.append(f"{AGG_ID}: missing")
        errs += check_shard_steps(docs, tiers)
    return errs


def check_conditions(docs, tiers):
    """T8 and the nightly tolerance, stated directly (the header freeze alone
    would also catch them; this names the rule that was broken)."""
    errs = []
    for jid, job in docs["ci"]["jobs"].items():
        want = IF_RELEASE_ALWAYS if jid in (AGG_ID, COVERAGE_ID) else IF_RELEASE
        if job.get("if") != want:
            errs.append(f"{jid}: release job condition must be exactly {want!r} (T8)")
        if "continue-on-error" in job:
            errs.append(f"{jid}: release jobs must not continue on error")
        for s in job.get("steps", []):
            if "continue-on-error" in s:
                errs.append(f"{jid}: release step {s.get('name')!r} must not continue on error")
    for jid, job in docs["nightly"]["jobs"].items():
        want = IF_NIGHTLY_ALWAYS if jid == SUMMARY_ID else IF_NIGHTLY
        if job.get("if") != want:
            errs.append(f"{jid}: nightly job condition must be exactly {want!r}")
        if job.get("continue-on-error") is not True:
            errs.append(f"{jid}: nightly job must be continue-on-error: true (never blocks)")
    for jid in (AGG_ID, COVERAGE_ID):
        for s in docs["ci"]["jobs"].get(jid, {}).get("steps", []):
            if "if" in s:
                errs.append(f"{jid}: checking steps must not carry their own if:")
    return errs


# Plan v7.11 §34.5: a public CI artifact is only ever one of these report or
# record files, never a pack payload, a pack store or any other folder. The one
# exception, off by default, has rules of its own: check_shared_program.
UPLOAD_ALLOWED = re.compile(r"^(smoke-shard-(linux|macos)-[1-9]\.json|chat-(wire|lifecycle)-reference\.json"
                            r"|nightly-[a-z0-9-]+\.json|nightly-result\.json"
                            r"|isolation-record-(macos-arm64|linux-x64|linux-arm64)\.json"
                            r"|toolchain-real-(macos-arm64|linux-x64|linux-arm64)\.json"
                            r"|briglia-ci-test-program-macos\.tar\.gz)$")


def check_prerequisites(docs):
    errs = []
    for wf, doc in docs.items():
        for jid, job in doc["jobs"].items():
            steps = job.get("steps", [])
            builds = [i for i, s in enumerate(steps) if s.get("name") == "Build" and s.get("run") in BUILD_RUNS]
            for i, s in enumerate(steps):
                if _mentions(s, ".build/debug/briglia") and not any(b < i for b in builds):
                    errs.append(f"{jid}: {s.get('name')!r} uses .build/debug/briglia but is not after Build")
                if re.search(r"_browser_test\.py", s.get("run") or "") and \
                        not any("playwright install" in (p.get("run") or "") for p in steps[:i]):
                    errs.append(f"{jid}: browser step {s.get('name')!r} is not after a Playwright install")
                uses = s.get("uses")
                if isinstance(uses, str) and uses.startswith("actions/upload-artifact@"):
                    path = (s.get("with") or {}).get("path")
                    if not isinstance(path, str) or not UPLOAD_ALLOWED.match(path):
                        errs.append(f"{jid}: upload {s.get('name')!r} path {path!r} is not an allowed report/record file")
                    if not any(path and (f"--save-reference {path}" in (p.get("run") or "")
                                         or f"--report {path}" in (p.get("run") or "")
                                         or f"--out {path}" in (p.get("run") or "")
                                         # plan v7.11 §34.5: toolchain_nightly.py writes the isolation record
                                         or f"--matrix {path}" in (p.get("run") or "")) for p in steps[:i]):
                        errs.append(f"{jid}: upload {s.get('name')!r} is not after the step producing {path!r}")
    return errs


# The hand-over of part 1's test program (scripts/ci_program.py).
SHARED_ON = "vars.CI_SHARED_PROGRAM == 'true'"
SHARED_TOKEN = "${{ " + SHARED_ON + " && github.token || '' }}"
RELEASE_SIGNED_PATH = os.path.join(ROOT, ".github", "workflows", "release-signed.yml")


def check_shared_program(docs):
    """Only part 1 may hand its program over, only when switched on, for one
    day; only the other macOS parts may take it; and no job uses a cache."""
    errs = []
    for wf, doc in docs.items():
        for jid, job in doc["jobs"].items():
            part = re.fullmatch(r"macos-smoke-([1-9])", jid) if wf == "ci" else None
            first, other = bool(part) and part.group(1) == "1", bool(part) and part.group(1) != "1"
            for s in job.get("steps", []):
                run, given = str(s.get("run") or ""), s.get("with") or {}
                uploads = str(s.get("uses") or "").startswith("actions/upload-artifact@") and _mentions(s, "briglia-ci-test-program")
                packs = "ci_program.py pack" in run
                if (uploads or packs) and not (first and s.get("if") == SHARED_ON):
                    errs.append(f"{jid}: {s.get('name')!r} may hand over the test program only in macos-smoke-1 and only if {SHARED_ON}")
                if uploads and given.get("retention-days") != 1:
                    errs.append(f"{jid}: the test program must not be kept for more than a day")
                if "ci_program.py get" in run and not other:
                    errs.append(f"{jid}: only the other macOS parts may take the shared test program")
                if _mentions(s, "SHARED_PROGRAM_TOKEN") or "ci_program.py get" in run:
                    if (s.get("env") or {}).get("SHARED_PROGRAM_TOKEN") != SHARED_TOKEN or run != "python3 scripts/ci_program.py get":
                        errs.append(f"{jid}: {s.get('name')!r} must get its token only if {SHARED_ON}")
            if "actions/cache" in canon(job):
                errs.append(f"{jid}: a cache could hand something to a later run")
    return errs


# What release-signed.yml would need to take anything from a CI run or a cache.
FOREIGN_TO_A_RELEASE = ("ci_program", "ci-test-program", "CI_SHARED_PROGRAM", "SHARED_PROGRAM_TOKEN", "actions/cache",
                        "run-id:", "/actions/artifacts", "gh run download")


def check_release_signed(text):
    return [f"release-signed.yml: {word!r}: a signed release builds its own programs and takes none from elsewhere"
            for word in FOREIGN_TO_A_RELEASE if word in text]


def release_signed_text():
    with open(RELEASE_SIGNED_PATH, encoding="utf-8") as f:
        return f.read()


def _mentions(step, needle):
    def strings(o):
        if isinstance(o, str):
            yield o
        elif isinstance(o, dict):
            for v in o.values():
                yield from strings(v)
        elif isinstance(o, list):
            for v in o:
                yield from strings(v)
    return any(needle in s for s in strings(step))


def check_shard_steps(docs, tiers):
    """Smoke invocations: release shards pinned to --mode release with their
    own K/N; the live run pinned to --mode nightly-live; nothing else runs
    smoke_test.py."""
    errs = []
    smap = load_shards()
    for wf, doc in docs.items():
        for jid, job in doc["jobs"].items():
            for s in job.get("steps", []):
                run = s.get("run") or ""
                if "scripts/smoke_test.py" not in run:
                    continue
                m = re.fullmatch(r"(linux|macos)-smoke-([1-9])", jid)
                if wf == "ci" and m:
                    plat, k = m.group(1), int(m.group(2))
                    n = len(smap.get(plat, []))
                    want = (f"python3 scripts/smoke_test.py .build/debug/briglia --mode release --platform {plat} "
                            f"--shard {k}/{n} --timings --report smoke-shard-{plat}-{k}.json")
                    if run != want:
                        errs.append(f"{jid}: smoke step must be exactly {want!r}")
                elif wf == "nightly" and jid.startswith("playwright-live-"):
                    plat = jid.rsplit("-", 1)[1]
                    want = (f"python3 scripts/smoke_test.py .build/debug/briglia --mode nightly-live --platform {plat} "
                            f"--report smoke-live-{plat}.json")
                    if run != want:
                        errs.append(f"{jid}: live smoke step must be exactly {want!r}")
                else:
                    errs.append(f"{jid}: unexpected smoke_test.py invocation")
    for plat in ("linux", "macos"):
        producers = [j for j in docs["ci"]["jobs"] if re.fullmatch(rf"{plat}-smoke-[1-9]", j)]
        if len(producers) != len(smap.get(plat, [])):
            errs.append(f"{plat}: {len(producers)} smoke jobs but the shard map has {len(smap.get(plat, []))} shards")
    cov_needs = docs["ci"]["jobs"].get(COVERAGE_ID, {}).get("needs")
    want_prod = [j for j in docs["ci"]["jobs"] if re.fullmatch(r"(linux|macos)-smoke-[1-9]", j)]
    if cov_needs != want_prod:
        errs.append(f"{COVERAGE_ID}: needs must be exactly the smoke jobs {want_prod}")
    return errs


# ---- smoke sections and the shard map (§6, §9.3) ---------------------------

def source_sections(text=None):
    import ast
    if text is None:
        with open(SMOKE_PATH, encoding="utf-8") as f:
            text = f.read()
    tree = ast.parse(text)
    names = []
    for node in tree.body:
        if isinstance(node, ast.FunctionDef):
            for d in node.decorator_list:
                if isinstance(d, ast.Call) and isinstance(d.func, ast.Name) and d.func.id == "section":
                    names.append(d.args[0].value)
    return names


def load_shards():
    with open(SHARDS_PATH, encoding="utf-8") as f:
        return json.load(f)


# The closed list of permitted smoke skips, frozen here: widening it is a
# reviewed edit of this test (Codex implementation review round 1, note 2).
REVIEWED_SKIPS = {
    "node-render-linux": {
        "mode": "release", "platform": "linux", "section": "menu",
        "labels": ["siwc menu render test", "phone menu render test", "siwc outcome render test",
                   "assistant character menu test", "assistant account menu test"],
        "why": "Release CI installs no Node on Linux; these host-independent DOM-shim renders run in the macOS release shards.",
    },
    # Private toolchain plan v7.11 §34.5: the official macOS apps have no Linux code path.
    "macos-only-macapps": {
        "mode": "release", "platform": "linux", "section": "macapps",
        "labels": ["macapps-selftest"],
        "why": "The official macOS apps (detection, unattended install, WebKit) exist only on macOS; the Linux binary has no such code path.",
    },
}


def check_shard_map(smap, names):
    errs = []
    if not isinstance(smap, dict) or smap.get("schema") != 1:
        return ["shard map: schema must be 1"]
    if smap.get("excluded_sections") != {"release": ["playwright-live"]}:
        errs.append("shard map: excluded_sections must be exactly {release: [playwright-live]}")
    if "integrated" not in names:
        errs.append("smoke source: the indivisible `integrated` section is missing")
    for reserved in ("preamble", "epilogue"):
        if reserved in names:
            errs.append(f"smoke source: {reserved!r} is not an assignable section")
    excluded = (smap.get("excluded_sections") or {}).get("release", [])
    if len(set(names)) != len(names):
        errs.append("smoke source: duplicate section names")
    want_counts = {"linux": 4, "macos": 5}
    for plat in ("linux", "macos"):
        shards = smap.get(plat)
        if not isinstance(shards, list) or len(shards) != want_counts[plat] \
                or not all(isinstance(s, list) and s for s in shards):
            errs.append(f"shard map: {plat} must have exactly {want_counts[plat]} non-empty shards")
            continue
        flat = [n for s in shards for n in s]
        for n in sorted(set(flat) - set(names)):
            errs.append(f"shard map: {plat}: unknown section {n!r}")
        for n in sorted({n for n in flat if flat.count(n) > 1}):
            errs.append(f"shard map: {plat}: section {n!r} is in more than one shard")
        for n in sorted(set(flat) & set(excluded)):
            errs.append(f"shard map: {plat}: excluded section {n!r} is mapped to a shard")
        for n in names:
            if n not in flat and n not in excluded:
                errs.append(f"shard map: {plat}: section {n!r} is in no shard")
    skips = smap.get("permitted_skips")
    if canon(skips) != canon(REVIEWED_SKIPS):
        errs.append("shard map: permitted_skips must be exactly the reviewed rule set (REVIEWED_SKIPS)")
    return errs


def check_section_isolation(text=None):
    """No section reads a local another section (or the preamble) assigns:
    a shard runs a subset of the sections, so a hidden dependency would be a
    NameError or a silently different check."""
    import ast
    import builtins
    if text is None:
        with open(SMOKE_PATH, encoding="utf-8") as f:
            text = f.read()
    tree = ast.parse(text)
    module = set(dir(builtins)) | {"__file__"}
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.ClassDef)):
            module.add(node.name)
        elif isinstance(node, (ast.Assign, ast.AnnAssign)):
            for t in (node.targets if isinstance(node, ast.Assign) else [node.target]):
                for x in ast.walk(t):
                    if isinstance(x, ast.Name):
                        module.add(x.id)
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            for a in node.names:
                module.add((a.asname or a.name).split(".")[0])
    errs = []
    for node in tree.body:
        if not (isinstance(node, ast.FunctionDef) and (node.name.startswith("_section_") or node.name == "_epilogue")):
            continue
        stores, loads = set(), set()
        for x in ast.walk(node):
            if isinstance(x, ast.Name):
                (loads if isinstance(x.ctx, ast.Load) else stores).add(x.id)
            elif isinstance(x, (ast.FunctionDef, ast.ClassDef)) and x is not node:
                stores.add(x.name)
            elif isinstance(x, ast.arg):
                stores.add(x.arg)
            elif isinstance(x, (ast.Import, ast.ImportFrom)):
                for a in x.names:
                    stores.add((a.asname or a.name).split(".")[0])
            elif isinstance(x, ast.ExceptHandler) and x.name:
                stores.add(x.name)
            elif isinstance(x, ast.Global):
                errs.append(f"smoke {node.name}: sections must not declare globals")
        ext = sorted(loads - stores - module)
        if ext:
            errs.append(f"smoke {node.name}: reads names no module-level code defines: {ext}")
    return errs


def _own_folder_tests(st, td):
    """The suite never uses the folders of a Briglia installed on this computer."""
    errs = []
    names = ("XDG_CONFIG_HOME", "XDG_DATA_HOME")
    saved = {n: os.environ.pop(n, None) for n in names}
    try:
        bare, used = os.path.join(td, "bare-home"), os.path.join(td, "used-home")
        os.makedirs(bare)
        os.makedirs(os.path.join(used, ".local", "share", "briglia"))
        st._own_folders([bare])
        if any(n in os.environ for n in names):
            errs.append("folders: changed on a computer without Briglia")
        os.environ["XDG_CONFIG_HOME"] = "/the/callers/own"
        st._own_folders([used])
        data = os.environ.get("XDG_DATA_HOME", "")
        if os.environ["XDG_CONFIG_HOME"] != "/the/callers/own":
            errs.append("folders: the caller's own folder was replaced")
        if not os.path.isdir(data) or data.startswith(used):
            errs.append("folders: with Briglia installed, a missing one must become a private folder")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(used, ".config")
        os.environ["XDG_DATA_HOME"] = os.path.join(used, ".local", "share")
        st._own_folders([used])
        if any(os.environ[n].startswith(used) or not os.path.isdir(os.environ[n]) for n in names):
            errs.append("folders: the installed Briglia's folders set by name must become private ones")
        elsewhere = os.path.join(td, "elsewhere")
        os.makedirs(os.path.join(elsewhere, "briglia"))
        for n in names:
            os.environ[n] = elsewhere
        st._own_folders([bare])
        if any(os.environ[n] == elsewhere for n in names):
            errs.append("folders: a folder that already holds a Briglia must be replaced, also without an install at home")
    finally:
        for n in names:
            os.environ.pop(n, None)
            if saved[n] is not None:
                os.environ[n] = saved[n]
    return errs


def selection_tests():
    """§9.5 selection controls, executed against scripts/smoke_test.py."""
    import importlib
    import shutil
    errs = []
    with tempfile.TemporaryDirectory(prefix="briglia-ci-selection-") as td:
        fakebin = os.path.join(td, "fakebin")
        os.makedirs(fakebin)
        for tool in ("node", "npm"):
            p = os.path.join(fakebin, tool)
            with open(p, "w") as f:
                f.write("#!/bin/sh\necho v99\n")
            os.chmod(p, 0o755)
        old_path = os.environ.get("PATH", "")
        old_ci = os.environ.pop("GITHUB_ACTIONS", None)
        os.environ["PATH"] = fakebin + os.pathsep + old_path
        try:
            sys.path.insert(0, os.path.join(ROOT, "scripts"))
            st = importlib.import_module("smoke_test")
            if not (shutil.which("node") or "").startswith(fakebin):
                errs.append("selection: could not put a fake node first on PATH")
            smap = load_shards()
            for plat in ("linux", "macos"):
                for k in range(1, len(smap.get(plat, [])) + 1):
                    a = st._parse_args(["x", "--mode", "release", "--platform", st.PLATFORM, "--shard", f"{k}/{len(smap[st.PLATFORM])}"]) \
                        if plat == st.PLATFORM else None
                    if a is not None and "playwright-live" in st._select_sections(a):
                        errs.append(f"selection: release shard {k} runs playwright-live with node/npm on PATH")
            a = st._parse_args(["x", "--mode", "release"])
            sel = st._select_sections(a)
            if "playwright-live" in sel or "playwright" not in sel:
                errs.append("selection: release mode must exclude playwright-live by name and keep the offline playwright section")
            errs += _own_folder_tests(st, td)
        finally:
            os.environ["PATH"] = old_path
            if old_ci is not None:
                os.environ["GITHUB_ACTIONS"] = old_ci
            sys.path.pop(0)
        # nightly-live with node/npm absent: a FAIL row, and the report shows the section ran
        fake = os.path.join(td, "bin", "briglia-under-test")
        os.makedirs(os.path.dirname(fake))
        with open(fake, "w") as f:
            f.write("#!/bin/sh\nexit 3\n")
        os.chmod(fake, 0o755)
        bare = "/usr/bin:/bin:/usr/sbin:/sbin"
        if shutil.which("node", path=bare) or shutil.which("npm", path=bare):
            errs.append("selection: the bare PATH still has node/npm; cannot run the absent-prerequisite control")
            return errs
        report = os.path.join(td, "live.json")
        env = dict(os.environ, PATH=bare, HOME=os.path.join(td, "home"), XDG_CONFIG_HOME=os.path.join(td, "cfg"),
                   XDG_DATA_HOME=os.path.join(td, "data"))
        env.pop("GITHUB_ACTIONS", None)
        env["BRIGLIA_SMOKE_EXE"] = "briglia-smoke-selection"
        p = subprocess.run([sys.executable, SMOKE_PATH, fake, "--mode", "nightly-live", "--report", report],
                           env=env, capture_output=True, text=True, timeout=300)
        try:
            with open(report, encoding="utf-8") as f:
                rep = json.load(f)
        except (OSError, ValueError) as e:
            return errs + [f"selection: nightly-live wrote no report ({e}); rc={p.returncode}"]
        live = [x for x in rep.get("parts", []) if x.get("name") == "playwright-live"]
        live_fail = live and any(c["outcome"] == "FAIL" and "--live" in c["label"] for c in live[0]["checks"])
        if p.returncode == 0 or not live or not live[0].get("ended") or not live_fail or rep.get("complete") is not True:
            errs.append(f"selection: nightly-live without node/npm must run the live section and FAIL it (rc={p.returncode})")
        names = [x["name"] for x in rep.get("parts", [])]
        if names != ["preamble", "playwright-live", "epilogue"]:
            errs.append(f"selection: nightly-live ran {names}, expected preamble, playwright-live, epilogue")
    return errs


# ---- the aggregator: exact template + bounded behavioural oracle (§9.4) ----

def check_aggregator(jobs, tiers, truth_cache=None):
    errs = []
    agg = jobs.get(AGG_ID)
    test_ids = [j for j in jobs if j not in (AGG_ID,)]
    want_needs = tiers["templates"]["aggregator"]["needs"]
    if agg.get("needs") != want_needs or set(want_needs) != set(test_ids):
        errs.append(f"{AGG_ID}: needs must be exactly the {len(test_ids)} other jobs")
    if COVERAGE_ID not in (agg.get("needs") or []):
        errs.append(f"{AGG_ID}: needs must include {COVERAGE_ID}")
    steps = agg.get("steps") or []
    if len(steps) != 1 or set(steps[0]) != {"name", "env", "run"}:
        return errs + [f"{AGG_ID}: must have exactly one step with keys name, env, run"]
    return errs + truth_table(steps[0]["run"], want_needs, truth_cache)


def _oracle_cases(ids):
    import random
    ok = {j: {"result": "success", "outputs": {}} for j in ids}
    yield "all success", json.dumps(ok), True
    for j in ids:
        for r in ("failure", "cancelled", "skipped"):
            yield f"{j} {r}", json.dumps(dict(ok, **{j: {"result": r, "outputs": {}}})), False
    yield "missing key", json.dumps({j: v for j, v in ok.items() if j != ids[-1]}), False
    yield "extra key", json.dumps(dict(ok, **{"extra-job": {"result": "success", "outputs": {}}})), False
    yield "malformed", "{not json", False
    yield "empty", "", False
    rnd = random.Random(20261204)
    for i in range(20):
        bad = rnd.sample(ids, rnd.randint(2, 5))
        yield f"multi {i}", json.dumps(dict(ok, **{j: {"result": rnd.choice(RESULTS[1:]), "outputs": {}} for j in bad})), False


def truth_table(script, ids, cache=None):
    """Run the aggregator exactly as GitHub runs a step with no `shell:`
    (`bash -e {0}`, no pipefail) over the bounded case set."""
    key = (script, tuple(ids))
    if cache is not None and key in cache:
        return cache[key]
    cases = list(_oracle_cases(ids))
    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "agg.sh")
        with open(path, "w", encoding="utf-8") as f:
            f.write(script)

        def run(case):
            label, needs, expect = case
            env = dict(os.environ, NEEDS_JSON=needs)
            p = subprocess.run(["bash", "-e", path], env=env, capture_output=True, timeout=60)
            return label, expect, p.returncode == 0

        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
            results = list(ex.map(run, cases))
    wrong = [(label, expect) for label, expect, got in results if got != expect]
    out = []
    want_n = 1 + 3 * len(ids) + 4 + 20
    if len(results) != want_n:
        out.append(f"{AGG_ID}: oracle ran {len(results)} cases, expected {want_n}")
    if wrong:
        out.append(f"{AGG_ID}: oracle: {len(wrong)} wrong verdicts of {len(results)}; "
                   f"first: {wrong[0][0]} expected {'accept' if wrong[0][1] else 'refuse'}")
    if cache is not None:
        cache[key] = out
    return out


def check_all(texts, fixture, tiers, smap, smoke_text, cache=None):
    errs, recorded = check_tier_map(fixture, tiers)
    if errs:
        return errs
    errs += check_workflows(texts, fixture, tiers, recorded, cache)
    errs += check_release_signed(release_signed_text())
    names = source_sections(smoke_text)
    errs += check_shard_map(smap, names)
    errs += check_section_isolation(smoke_text)
    try:
        with open(FLAKE_PATH, encoding="utf-8") as f:
            flake = json.load(f)
        unknown = [s for s in flake.get("sections", []) if s not in names]
        if unknown or not flake.get("sections") or flake.get("repeat") != 5:
            errs.append(f"flake hunt: fixture must name existing sections and repeat 5 (unknown {unknown})")
    except (OSError, ValueError) as e:
        errs.append(f"flake hunt: {e}")
    return errs


# ---------------------------------------------------------------------------
# Deliberate breaks (§9.5)
# ---------------------------------------------------------------------------

class BreakSetupError(Exception):
    pass


def _job_span(text, jid):
    m = re.search(rf"^  {re.escape(jid)}:\n", text, re.M)
    if not m:
        raise BreakSetupError(f"job {jid} not found")
    nxt = re.search(r"^  [A-Za-z0-9_-]+:\n", text[m.end():], re.M)
    end = m.end() + nxt.start() if nxt else len(text)
    return m.start(), end


def sub_once(text, old, new, job=None):
    lo, hi = _job_span(text, job) if job else (0, len(text))
    seg = text[lo:hi]
    if seg.count(old) != 1:
        raise BreakSetupError(f"anchor found {seg.count(old)}x (want 1) in {job or 'file'}: {old[:60]!r}")
    return text[:lo] + seg.replace(old, new) + text[hi:]


def step_text(text, job, name_line):
    lo, hi = _job_span(text, job)
    seg = text[lo:hi]
    start = seg.find(name_line)
    if start < 0 or seg.count(name_line) != 1:
        raise BreakSetupError(f"step {name_line!r} not unique in {job}")
    nxt = re.search(r"^      - ", seg[start + 1:], re.M)
    end = start + 1 + nxt.start() if nxt else len(seg)
    return seg[start:end]


def remove_step(text, job, name_line):
    st = step_text(text, job, name_line)
    return sub_once(text, st, "", job=job), st


def append_to_job(text, job, block):
    lo, hi = _job_span(text, job)
    seg = text[lo:hi].rstrip("\n") + "\n" + block.rstrip("\n") + "\n"
    tail = text[hi:]
    return text[:lo] + seg + ("\n" if tail else "") + tail


def _move(text, src, dst, name_line):
    text, st = remove_step(text, src, name_line)
    return append_to_job(text, dst, st)


def _insert_after(text, job, anchor, insertion):
    return sub_once(text, anchor, anchor + insertion, job=job)


SPLIT_STEP = ("      - name: ConversationManager split moved-lines check (C1 to C2, through 0.2.60)\n"
              "        run: python3 scripts/cm_split_check.py --verify-commit 8bd2718465e1b2150cfcaac03d8274a59e56039e"
              " --c1 47865661a67cbaefe969cf60e7652e3f310bbcdd\n")
SNAPSHOT = "      - name: Snapshot owner transactions and Mind transfer\n"
ACTIVE = "      - name: Active-turn compaction owners and negative controls\n"
RESPONSES = "      - name: Responses real-owner lifecycle\n"
WIRE_UPLOAD = "      - name: Preserve pinned-release reference\n"
BROWSER = "      - name: Menu page browser test\n"
PLAYWRIGHT = "      - name: Install Playwright (browser test of the quick-setup page)\n"
SEC0 = "      - name: Security Phase 0 (dependency inventory, security watch, resolved Swift pins, read-only Security line)\n"
INV_LINE = "      - name: CI inventory (every pre-split step still runs, unchanged)\n        run: python3 scripts/ci_inventory_test.py\n"
CHECKOUT = "      - uses: actions/checkout@08c6903cd8c0fde910a37f88322edcfb5dd907a8 # v5.0.0\n        with:\n          fetch-depth: 0\n"
HAND_OVER = "      - name: Hand over the test program (debug build, never a release)\n"
SWAP_STEP = "      - name: Add host swap (Linux compiler memory headroom)\n        run: python3 scripts/ci_host_swap.py\n"
REL_IF_LINE = f"    if: {IF_RELEASE}\n"


def _fx(fn):
    """A tier-fixture mutation (applied to a deep copy)."""
    def mutate(tiers):
        t = copy.deepcopy(tiers)
        fn(t)
        return t
    return mutate


def _smap(fn):
    def mutate(smap):
        m = copy.deepcopy(smap)
        fn(m)
        return m
    return mutate


def _reorder_gates(t):
    t, snap = remove_step(t, "linux-gates-lifecycle", SNAPSHOT)
    return sub_once(t, "      - name: Chat Completions lifecycle r3 and shipped-client differential gate\n",
                    snap + "      - name: Chat Completions lifecycle r3 and shipped-client differential gate\n",
                    job="linux-gates-lifecycle")


def _r_to_n_without_reason(t):
    e = t["entries"]["linux:Responses real-owner lifecycle"]
    spec = e["jobs"].pop("linux-gates-wire")
    e["jobs"]["wire-frozen-linux"] = spec
    e["tiers"] = ["N"]
    t["jobs"]["linux-gates-wire"]["layout"].remove("linux:Responses real-owner lifecycle")
    t["jobs"]["wire-frozen-linux"]["layout"].append("linux:Responses real-owner lifecycle")


def _drop_section(m):
    m["linux"][0].pop(0)


def _section_twice(m):
    m["macos"][1].append(m["macos"][0][0])


def _unexclude_live(m):
    m["excluded_sections"]["release"] = []
    m["linux"][0].append("playwright-live")
    m["macos"][0].append("playwright-live")


def _tamper_fixture(fx):
    fx = copy.deepcopy(fx)
    fx["platforms"]["linux"]["tests"][-1]["run"] = fx["platforms"]["linux"]["tests"][-1]["run"].replace(
        "menu_browser_test.py", "menu_browser_tests.py")
    return fx


def _amend_more_than_run(fx):
    fx = copy.deepcopy(fx)
    for a in fx.get("amendments", []):
        if a.get("op") == "replace":
            a["with"] = dict(a["with"], **{"continue-on-error": True})
            return fx
    raise BreakSetupError("no replace amendment in the fixture")


def _job_setup_run(run):
    def mutate(fx):
        fx = copy.deepcopy(fx)
        for a in fx.get("amendments", []):
            if a.get("op") == "job-setup":
                a["step"] = dict(a["step"], run=run)
                return fx
        raise BreakSetupError("no job-setup amendment in the fixture")
    return mutate


def _cov_step_if(t):
    return _insert_after(t, COVERAGE_ID, "      - name: Every release smoke section ran exactly once per platform\n",
                         "        if: ${{ success() }}\n")


# (name, ci.yml mutation, nightly.yml mutation, fixture mutation, tiers mutation, shard-map mutation, reason)
def breaks():
    I = lambda t: t  # noqa: E731
    B = [
        # §9.5 inventory breaks
        ("B01 drop a section from the shard map", I, I, None, None, _smap(_drop_section), "is in no shard"),
        ("B02 a section in two shards", I, I, None, None, _smap(_section_twice), "in more than one shard"),
        ("B03 playwright-live no longer excluded", I, I, None, None, _smap(_unexclude_live), "excluded_sections must be exactly"),
        ("B03b a label added to the permitted node-render skip", I, I, None, None,
         _smap(lambda m: m["permitted_skips"]["node-render-linux"]["labels"].append("menu-selftest")),
         "permitted_skips must be exactly the reviewed rule set"),
        ("B04 --mode release dropped from a release smoke step",
         lambda t: sub_once(t, "--mode release --platform linux --shard 2/4", "--platform linux --shard 2/4", job="linux-smoke-2"),
         I, None, None, None, "linux-smoke-2: steps differ"),
        ("B05 an R step moved to N without n_reason", I, I, None, _fx(_r_to_n_without_reason), None, "N needs n_reason"),
        ("B06 a step added to a job without a tier entry",
         lambda t: append_to_job(t, "linux-gates-active", "      - name: Extra\n        run: python3 scripts/extra.py\n"),
         I, None, None, None, "linux-gates-active: steps differ"),
        ("B07 a release job conditional on something else",
         lambda t: sub_once(t, REL_IF_LINE, "    if: github.event_name != 'pull_request'\n", job="macos-smoke-5"),
         I, None, None, None, "release job condition must be exactly"),
        ("B08 continue-on-error on a release step",
         lambda t: _insert_after(t, "linux-gates-lifecycle", SNAPSHOT, "        continue-on-error: true\n"),
         I, None, None, None, "linux-gates-lifecycle: steps differ"),
        ("B09 smoke-coverage removed from the aggregator",
         lambda t: sub_once(t, "      - smoke-coverage\n", "", job=AGG_ID), I, None, None, None, "needs must be exactly"),
        ("B10 a nightly job made blocking",
         I, lambda t: sub_once(t, "    continue-on-error: true\n", "", job="flake-hunt-linux"), None, None, None,
         "must be continue-on-error: true"),
        ("B11 the nightly summary made blocking",
         I, lambda t: sub_once(t, "    continue-on-error: true\n", "", job=SUMMARY_ID), None, None, None,
         "must be continue-on-error: true"),
        ("B12 the cm-split step re-added without an entry",
         lambda t: append_to_job(t, "linux-checks", SPLIT_STEP), I, None, None, None, "linux-checks: steps differ"),
        ("B13 a transformed step altered by one character (T6 unknown-image arm)",
         lambda t: sub_once(t, "              exit $? ;;\n", "              exit 0 ;;\n", job="macos-smoke-3"),
         I, None, None, None, "macos-smoke-3: steps differ"),
        ("B14 a transformed step altered by one character (T11 records then reds)",
         I, lambda t: sub_once(t, "              exit 1 ;;\n", "              exit 0 ;;\n", job="macos-lifecycle-frozen"),
         None, None, None, "macos-lifecycle-frozen: steps differ"),
        ("B15 a transformed step altered by one character (T13 retention)",
         lambda t: sub_once(t, "          retention-days: 7\n", "          retention-days: 70\n", job="linux-gates-wire"),
         I, None, None, None, "linux-gates-wire: steps differ"),
        # job shape and conditions
        ("B20 remove a test step", lambda t: remove_step(t, "linux-gates-lifecycle", SNAPSHOT)[0], I, None, None, None,
         "linux-gates-lifecycle: steps differ"),
        ("B21 change one character of a command",
         lambda t: sub_once(t, "run: python3 scripts/user_context_wire_test.py\n", "run: python3 scripts/user_context_wire_test.pz\n",
                            job="linux-gates-profile"), I, None, None, None, "linux-gates-profile: steps differ"),
        ("B22 a Linux step moved to a macOS job", lambda t: _move(t, "linux-gates-wire", "macos-smoke-5", RESPONSES), I,
         None, None, None, "steps differ"),
        ("B23 step if: false", lambda t: _insert_after(t, "linux-gates-active", ACTIVE, "        if: ${{ false }}\n"), I,
         None, None, None, "linux-gates-active: steps differ"),
        ("B24 lifecycle upload if changed", lambda t: sub_once(t, "if: ${{ !cancelled() }}", "if: ${{ always() }}", job="linux-gates-lifecycle"),
         I, None, None, None, "linux-gates-lifecycle: steps differ"),
        ("B25 job-level env", lambda t: _insert_after(t, "linux-gates-active", "    container: swift:6.1-jammy\n", "    env:\n      PYTHONOPTIMIZE: \"1\"\n"),
         I, None, None, None, "job keys"),
        ("B26 workflow-level env", lambda t: sub_once(t, "\njobs:\n", "\nenv:\n  PYTHONOPTIMIZE: \"1\"\n\njobs:\n"), I, None, None, None,
         "workflow keys"),
        ("B27 workflow defaults", I, lambda t: sub_once(t, "\njobs:\n", "\ndefaults:\n  run:\n    shell: bash {0}\n\njobs:\n"), None, None, None,
         "workflow keys"),
        ("B28 job strategy matrix", lambda t: _insert_after(t, "linux-gates-profile", "    container: swift:6.1-jammy\n",
                                                             "    strategy:\n      matrix:\n        shard:\n          - one\n"),
         I, None, None, None, "job keys"),
        ("B29 container changed", lambda t: sub_once(t, "    container: swift:6.1-jammy\n", "    container: swift:6.2-jammy\n", job="linux-gates-wire"),
         I, None, None, None, "frozen header"),
        ("B30 runs-on changed", lambda t: sub_once(t, "    runs-on: macos-15\n", "    runs-on: macos-14\n", job="macos-smoke-3"),
         I, None, None, None, "frozen header"),
        ("B31 unknown step in the setup position", lambda t: _insert_after(t, "linux-gates-wire", CHECKOUT, "      - run: pip install x\n"),
         I, None, None, None, "linux-gates-wire: steps differ"),
        ("B32 job-level continue-on-error on a release job",
         lambda t: _insert_after(t, "linux-checks", "    container: swift:6.1-jammy\n", "    continue-on-error: true\n"),
         I, None, None, None, "must not continue on error"),
        ("B33 on: changed", lambda t: sub_once(t, "    branches: [main]\n", "    branches: [main, 'wip/release-*']\n"),
         I, None, None, None, "raw `on:`"),
        ("B34 concurrency no longer cancels superseded pushes",
         lambda t: sub_once(t, "  cancel-in-progress: ${{ github.event_name == 'push' }}\n", "  cancel-in-progress: false\n"),
         I, None, None, None, "concurrency"),
        ("B35 two steps reordered inside a job", _reorder_gates, I, None, None, None, "linux-gates-lifecycle: steps differ"),
        ("B36 inventory step removed", lambda t: sub_once(t, INV_LINE, "", job="macos-smoke-1"), I, None, None, None,
         "macos-smoke-1: steps differ"),
        ("B37 host swap missing from a Linux job", lambda t: sub_once(t, SWAP_STEP, "", job="linux-gates-profile"), I, None, None, None,
         "linux-gates-profile: steps differ"),
        ("B38 Linux Build back to unbounded swift build",
         lambda t: sub_once(t, "        run: swift build -j 2\n", "        run: swift build\n", job="linux-smoke-3"), I, None, None, None,
         "linux-smoke-3: steps differ"),
        ("B39 a test job named CI complete", lambda t: sub_once(t, "    name: macOS smoke 2/5 (with wire, Responses)\n", "    name: CI complete\n", job="macos-smoke-2"),
         I, None, None, None, "frozen header"),
        ("B43 the shared test program without its switch",
         lambda t: sub_once(t, "        if: vars.CI_SHARED_PROGRAM == 'true'\n        uses:", "        uses:", job="macos-smoke-1"),
         I, None, None, None, "may hand over the test program only in macos-smoke-1"),
        ("B44 the shared test program kept for a week",
         lambda t: sub_once(t, "          retention-days: 1\n", "          retention-days: 7\n", job="macos-smoke-1"),
         I, None, None, None, "must not be kept for more than a day"),
        ("B45 another job hands over a test program",
         lambda t: append_to_job(t, "linux-smoke-1", step_text(t, "macos-smoke-1", HAND_OVER)),
         I, None, None, None, "linux-smoke-1: 'Hand over the test program (debug build, never a release)' may hand over"),
        ("B46 the shared test program under another file name",
         lambda t: sub_once(t, "          path: briglia-ci-test-program-macos.tar.gz\n", "          path: .build/debug\n", job="macos-smoke-1"),
         I, None, None, None, "path '.build/debug' is not an allowed report/record file"),
        ("B47 part 1 takes a program instead of building",
         lambda t: sub_once(t, "        run: swift build\n", "        run: python3 scripts/ci_program.py get\n", job="macos-smoke-1"),
         I, None, None, None, "macos-smoke-1: only the other macOS parts may take"),
        ("B48 the token given although the switch is off",
         lambda t: sub_once(t, SHARED_TOKEN, "${{ github.token }}", job="macos-smoke-3"),
         I, None, None, None, "must get its token only if"),
        ("B49 a build cache",
         lambda t: _insert_after(t, "macos-smoke-4", CHECKOUT, "      - uses: actions/cache@v4\n        with:\n          path: .build\n"),
         I, None, None, None, "a cache could hand something to a later run"),
        ("B42 a part's sections hidden behind a failed comparison",
         lambda t: sub_once(t, "      - name: Smoke test\n        if: ${{ !cancelled() }}\n", "      - name: Smoke test\n", job="macos-smoke-4"),
         I, None, None, None, "macos-smoke-4: steps differ"),
        ("B40 nightly job condition changed", I, lambda t: sub_once(t, f"    if: {IF_NIGHTLY}\n", "    if: always()\n", job="flake-hunt-macos"),
         None, None, None, "nightly job condition must be exactly"),
        ("B41 the nightly summary no longer runs after failures",
         I, lambda t: sub_once(t, f"    if: {IF_NIGHTLY_ALWAYS}\n", f"    if: {IF_NIGHTLY}\n", job=SUMMARY_ID), None, None, None,
         "nightly job condition must be exactly"),
        # aggregator and coverage templates
        ("B50 aggregator: a test job dropped from needs", lambda t: sub_once(t, "      - macos-smoke-5\n", "", job=AGG_ID), I, None, None, None,
         "needs must be exactly"),
        ("B51 aggregator: if always() removed", lambda t: sub_once(t, f"    if: {IF_RELEASE_ALWAYS}\n", f"    if: {IF_RELEASE}\n", job=AGG_ID),
         I, None, None, None, "release job condition must be exactly"),
        ("B52 aggregator checking step gated on success()",
         lambda t: _insert_after(t, AGG_ID, "      - name: Require every job to have succeeded\n", "        if: ${{ success() }}\n"),
         I, None, None, None, "ci-complete: steps differ"),
        ("B53 aggregator script weakened (ignores one job)",
         lambda t: sub_once(t, "if set(needs) != expected or bad:", "if bad:", job=AGG_ID), I, None, None, None, "ci-complete: steps differ"),
        ("B54 aggregator output piped through cat",
         lambda t: sub_once(t, "python3 - <<'PY'\n", "python3 - <<'PY' | cat\n", job=AGG_ID), I, None, None, None, "ci-complete: steps differ"),
        ("B55 aggregator shell changed",
         lambda t: _insert_after(t, AGG_ID, "      - name: Require every job to have succeeded\n", "        shell: bash {0}\n"),
         I, None, None, None, "ci-complete: steps differ"),
        ("B56 continue-on-error on the aggregator",
         lambda t: _insert_after(t, AGG_ID, "    runs-on: ubuntu-latest\n", "    continue-on-error: true\n"), I, None, None, None,
         "must not continue on error"),
        ("B57 smoke-coverage: a producer dropped from its check",
         lambda t: sub_once(t, ",macos-smoke-5\n", "\n", job=COVERAGE_ID), I, None, None, None, "smoke-coverage: steps differ"),
        ("B58 smoke-coverage: checking step given an if",
         _cov_step_if, I, None, None, None, "checking steps must not carry their own if"),
        ("B59 aggregator weakened in the fixture template AND the workflow (only the oracle can see it)",
         lambda t: sub_once(t, "if set(needs) != expected or bad:", "if bad:", job=AGG_ID),
         I, None, _fx(lambda t: t["templates"]["aggregator"]["steps"][0].update(
             run=t["templates"]["aggregator"]["steps"][0]["run"].replace("if set(needs) != expected or bad:", "if bad:"))),
         None, "oracle"),
        ("B66 P624 a pack store uploaded as a public artifact", I,
         lambda t: sub_once(t, "path: isolation-record-linux-x64.json", "path: ~/briglia-nightly/home/d/briglia-packs", job="toolchain-real-linux"),
         None, None, None, "is not an allowed report/record file"),
        # fixture integrity
        ("B60 recorded fixture tampered", I, I, _tamper_fixture, None, None, "re-derived"),
        ("B61 Build amendment widened beyond `run`", I, I, _amend_more_than_run, None, None, "replace amendment may change only"),
        ("B62 job-setup amendment builds with two spaces", I, I, _job_setup_run("swift  build -j 2"), None, None,
         "not an approved setup command"),
        ("B63 a transform pair not on the closed list", I, I, None,
         _fx(lambda t: t["transforms"]["T1"]["pairs"].clear()), None, "does not list this (entry, job) pair"),
        ("B64 a retired step with a reason outside A1..A7", I, I, None,
         _fx(lambda t: t["entries"]["linux:ConversationManager split moved-lines check (C1 to C2, through 0.2.60)"].update(x_reason="A9")),
         None, "x_reason in A1..A7"),
        ("B65b one command dropped from a multi-command fast entry", I, I, None,
         _fx(lambda t: t.__setitem__("fast_list", [r for r in t["fast_list"] if r["id"] != "chronology_wire_migration_test"])),
         None, "missing ['python3 scripts/chronology_wire_migration_test.py']"),
        ("B65 a fast row that runs nothing in the release tier", I, I, None,
         _fx(lambda t: t["fast_list"].append({"id": "bogus", "entry": "linux:Background prune selftest",
                                              "run": "python3 scripts/not_a_check.py"})),
         None, "is not a command of"),
        # parser
        ("P1 parser: duplicate key", lambda t: _insert_after(t, "macos-smoke-5", "    runs-on: macos-15\n", "    runs-on: macos-15\n"),
         I, None, None, None, "duplicate key"),
        ("P2 parser: anchor and alias", lambda t: sub_once(t, "    runs-on: macos-15\n", "    runs-on: &rn macos-15\n", job="macos-smoke-4"),
         I, None, None, None, "indicator '&'"),
        ("P3 parser: merge key", lambda t: _insert_after(t, "macos-smoke-5", "    runs-on: macos-15\n", "    <<: *base\n"), I, None, None, None,
         "unrecognised line"),
        ("P4 parser: flow mapping", lambda t: sub_once(t, "        with:\n          fetch-depth: 0\n", "        with: {fetch-depth: 0}\n", job="macos-smoke-5"),
         I, None, None, None, "indicator '{'"),
        ("P5 parser: tab indentation", I, lambda t: sub_once(t, "    runs-on: macos-15\n", "\truns-on: macos-15\n", job="flake-hunt-macos"),
         None, None, None, "tab character"),
        ("P6 parser: |- block scalar", lambda t: sub_once(t, "        run: |\n", "        run: |-\n", job=AGG_ID), I, None, None, None,
         "unsupported block scalar"),
        ("P7 parser: second document", I, lambda t: t + "---\nname: other\n", None, None, None, "document marker"),
    ]
    return B


def run_breaks(texts, fixture, tiers, smap, smoke_text, cache):
    missed = []
    count = 0
    for name, m_ci, m_nightly, m_fx, m_tiers, m_smap, want in breaks():
        count += 1
        try:
            t = {"ci": m_ci(texts["ci"]), "nightly": m_nightly(texts["nightly"])}
            fx = m_fx(fixture) if m_fx else fixture
            tr = m_tiers(tiers) if m_tiers else tiers
            sm = m_smap(smap) if m_smap else smap
        except BreakSetupError as e:
            missed.append(f"{name}: could not be applied ({e})")
            print(f"  BREAK {name}: NOT APPLIED ({e})")
            continue
        if t == texts and fx is fixture and tr is tiers and sm is smap:
            missed.append(f"{name}: mutation changed nothing")
            continue
        errs = []
        if m_fx:
            errs += provenance_against(fx, fixture)
        errs += check_all(t, fx, tr, sm, smoke_text, cache) if not m_smap else \
            (check_shard_map(sm, source_sections(smoke_text)))
        hit = [e for e in errs if want in e]
        if hit:
            print(f"  BREAK {name}: caught — {hit[0][:150]}")
        elif errs:
            missed.append(f"{name}: caught only for another reason ({errs[0]})")
            print(f"  BREAK {name}: WRONG REASON — {errs[0][:150]}")
        else:
            missed.append(name)
            print(f"  BREAK {name}: NOT CAUGHT")
    # One line at a time in release-signed.yml; the rest of that file has its own tests.
    for word in FOREIGN_TO_A_RELEASE:
        count += 1
        if check_release_signed(release_signed_text() + f"          {word}\n") == []:
            missed.append(f"release-signed.yml mentions {word}")
    return count, missed


def provenance_against(fx, real):
    """verify_provenance for a mutated in-memory fixture (no file write)."""
    errs = []
    if fx.get("source") != real.get("source"):
        errs.append("fixture source changed")
    blob = git("show", f"{real['source']['commit']}:{real['source']['path']}", binary=True)
    derived = derive_inventory(blob.decode("utf-8"))
    for key in ("workflow", "platforms"):
        if canon(derived[key]) != canon(fx.get(key)):
            errs.append(f"fixture {key!r} differs from the inventory re-derived from the source commit")
    try:
        recorded_steps(fx)
    except (ValueError, KeyError) as e:
        errs.append(f"fixture amendments invalid: {e}")
    return errs


# ---------------------------------------------------------------------------
# Parser fidelity tests
# ---------------------------------------------------------------------------

PARSER_POSITIVE = [
    ("block scalar: deeper lines, inner blank line, trailing blanks clipped, literal # { : ${{ }}",
     "a:\n  run: |\n    line one\n      deeper: x # not a comment\n\n    {\"k\": 1} ${{ e }}\n\n\n  b: c\n",
     {"a": {"run": "line one\n  deeper: x # not a comment\n\n{\"k\": 1} ${{ e }}\n", "b": "c"}}),
    ("quoted and plain expressions",
     "a: \"${{ toJSON(needs) }}\"\nb: ${{ always() }}\nc: '${{ x }}'\n",
     {"a": "${{ toJSON(needs) }}", "b": "${{ always() }}", "c": "${{ x }}"}),
    ("trailing comment after uses",
     "s:\n  - uses: a/b@0123abc # v1.2.3\n    with:\n      fetch-depth: 0\n",
     {"s": [{"uses": "a/b@0123abc", "with": {"fetch-depth": 0}}]}),
    ("scalar typing: int, bool, quoted string",
     "a: 0\nb: \"0\"\nc: true\nd: '1'\ne: swift:6.1-jammy\nf: .build/debug/x y\n",
     {"a": 0, "b": "0", "c": True, "d": "1", "e": "swift:6.1-jammy", "f": ".build/debug/x y"}),
    ("comments between keys and sequence entries",
     "a:\n  # c1\n  - p: 1\n    # c2\n    q: 2\n# c3\n  - z\n",
     {"a": [{"p": 1, "q": 2}, "z"]}),
    ("block sequence of scalars",
     "needs:\n  - one\n  - two-b\n",
     {"needs": ["one", "two-b"]}),
]

PARSER_NEGATIVE = [
    ("duplicate key", "a: 1\na: 2\n"),
    ("duplicate nested key", "a:\n  b: 1\n  b: 1\n"),
    ("anchor", "a: &x 1\n"),
    ("alias", "a: *x\n"),
    ("merge key", "a:\n  <<: *x\n"),
    ("flow sequence", "a: [1, 2]\n"),
    ("flow mapping", "a: {b: 1}\n"),
    ("tag", "a: !!str x\n"),
    ("folded scalar", "a: >\n  x\n"),
    ("strip chomping", "a: |-\n  x\n"),
    ("keep chomping", "a: |+\n  x\n"),
    ("explicit indentation", "a: |2\n  x\n"),
    ("tab indentation", "a:\n\tb: 1\n"),
    ("tab after colon", "a:\t1\n"),
    ("inconsistent indentation", "a:\n  b: 1\n   c: 2\n"),
    ("document start", "a: 1\n---\nb: 2\n"),
    ("document end", "a: 1\n...\n"),
    ("directive", "%YAML 1.2\na: 1\n"),
    ("backslash escape", "a: \"x\\ny\"\n"),
    ("single-quote escape", "a: 'it''s'\n"),
    ("plain scalar with colon-space", "a: b: c\n"),
    ("ambiguous boolean", "a: yes\n"),
    ("null", "a: ~\n"),
    ("float", "a: 6.1\n"),
    ("date", "a: 2026-10-21\n"),
    ("quoted key", "'a': 1\n"),
    ("ambiguous key", "a:\n  on: 1\n"),
    ("empty value", "a:\nb: 1\n"),
    ("multi-line plain scalar", "a: one\n  two\n"),
    ("carriage return", "a: 1\r\n"),
    ("sequence item with two spaces", "a:\n  -  x\n"),
    ("whitespace-only deep line in block", "a: |\n  x\n      \n  y\n"),
]


def parser_tests():
    failures = []
    for name, text, want in PARSER_POSITIVE:
        try:
            got = parse_document(text)
        except ParseError as e:
            failures.append(f"positive {name!r}: rejected ({e})")
            continue
        if canon(got) != canon(want) or type(got) is not type(want):
            failures.append(f"positive {name!r}: got {got!r}")
    for name, text in PARSER_NEGATIVE:
        try:
            parse_document(text)
            failures.append(f"negative {name!r}: accepted")
        except ParseError:
            pass
    # workflow-level: the raw `on:` block is kept verbatim and not interpreted.
    wf = "name: X\n\non:\n  push:\n    branches: [main, 'a-*']\n  workflow_dispatch:\n\njobs:\n  j:\n    steps:\n      - run: x\n"
    try:
        d = parse_workflow(wf)
        if d["on"] != "on:\n  push:\n    branches: [main, 'a-*']\n  workflow_dispatch:\n\n":
            failures.append(f"raw on: {d['on']!r}")
    except ParseError as e:
        failures.append(f"workflow parse failed: {e}")
    n = len(PARSER_POSITIVE) + len(PARSER_NEGATIVE) + 1
    return n, failures


# ---------------------------------------------------------------------------
# Psych oracle (one-time evidence, not a CI path)
# ---------------------------------------------------------------------------

def read_ref(ref):
    if ":" in ref and not os.path.exists(ref):
        commit, path = ref.split(":", 1)
        return git("show", f"{commit}:{path}", binary=True).decode("utf-8")
    with open(ref, encoding="utf-8") as f:
        return f.read()


def psych(refs):
    ok = True
    for ref in refs:
        text = read_ref(ref)
        mine = parse_workflow(text)
        p = subprocess.run(["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load(STDIN.read))"],
                           input=text.encode(), capture_output=True, check=True)
        theirs = json.loads(p.stdout)
        # Psych resolves the unquoted top-level `on` key to boolean true; JSON
        # renders it as "true". Only that key is treated specially: `name` and
        # `jobs` must be identical, and `on:` is checked as raw text elsewhere.
        top_ok = set(theirs) == {"name", "true", "jobs"}
        same = canon(theirs.get("name")) == canon(mine["name"]) and canon(theirs.get("jobs")) == canon(mine["jobs"])
        raw_on_ok = mine["on"].startswith("on:\n") and text.count(mine["on"]) == 1
        digest = hashlib.sha256(text.encode()).hexdigest()
        print(f"psych {ref} sha256={digest[:16]}: top-level keys {sorted(theirs)} ({'ok' if top_ok else 'UNEXPECTED'}); "
              f"name+jobs {'IDENTICAL' if same else 'DIFFERENT'}; raw on: block {len(mine['on'])} bytes")
        ok = ok and top_ok and same and raw_on_ok
    return ok


# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Host swap helper contract (scripts/ci_host_swap.py)
# ---------------------------------------------------------------------------
# The workflow step is frozen above; this pins what the script it runs may
# delete and how it behaves (Codex swap reviews 2026-10-21/22 notes). The host
# shell logic runs for real inside a scratch root with stub host commands
# (df/free/swapon/fallocate/mkswap/mountpoint/rm); nothing outside the scratch
# root is touched and no swap is created.

SWAP_SCRIPT = os.path.join(ROOT, "scripts", "ci_host_swap.py")
# The reviewed allow-list, pinned here: widening it is a reviewed test edit.
SWAP_APPROVED = (
    "/usr/local/lib/android", "/usr/share/dotnet", "/opt/ghc", "/usr/local/.ghcup",
    "/usr/local/share/boost", "/usr/local/share/powershell", "/usr/share/swift",
)
# Well-formed but not approved: refused by the allow-list.
SWAP_UNAPPROVED_PATHS = ("/usr/sbin", "/root", "/usr/lib64", "/usr/bin", "/var/lib/docker", "/opt/hostedtoolcache")
# Malformed: refused by the path grammar even if an allow-list contained them.
SWAP_BAD_GRAMMAR_PATHS = ("//usr/bin", "/usr/share/swift\t", "/usr/share/../share/swift", "/usr/share/swift/",
                          "/opt/./ghc", "/USR/share/swift", "/", "", "usr/share/swift", "/usr/share/swift dotnet")

STUBS = {
    "df": r"""#!/bin/sh
if [ "$1" = "-Pk" ]; then
  echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
  case "$2" in */mnt) a="${STUB_DF_MNT:-0}" ;; *) a="${STUB_DF_ROOT:-0}" ;; esac
  echo "stub 100 0 $a 0% $2"; exit 0
fi
echo "df $*"
""",
    "free": "#!/bin/sh\necho free\n",
    "swapon": r"""#!/bin/sh
case "$1" in
  --show*) [ -n "${STUB_ACTIVE:-}" ] && printf '%s\n' "$STUB_ACTIVE"; exit 0 ;;
  *) echo "swapon $1" >> "$STUB_LOG" ;;
esac
""",
    "fallocate": "#!/bin/sh\necho \"fallocate $*\" >> \"$STUB_LOG\"\n: > \"$3\"\n",
    "mkswap": "#!/bin/sh\necho \"mkswap $1\" >> \"$STUB_LOG\"\n",
    "mountpoint": r"""#!/bin/sh
[ "$1" = "-q" ] || exit 2
for m in ${STUB_MOUNTS:-}; do [ "$m" = "$2" ] && exit 0; done
exit 1
""",
    "rm": r"""#!/bin/sh
if [ "$1" = "-rf" ] && [ "$2" = "--one-file-system" ] && [ "$3" = "--" ] && [ $# -eq 4 ]; then
  for f in ${STUB_RM_FAIL:-}; do [ "$f" = "$4" ] && exit 1; done
  echo "rm $4" >> "$STUB_LOG"; exec /bin/rm -rf -- "$4"
fi
if [ "$1" = "-f" ] && [ $# -eq 2 ]; then exec /bin/rm -f "$2"; fi
echo "unexpected rm $*" >&2; exit 2
""",
}


def load_swap_module(source=None):
    import types
    if source is None:
        with open(SWAP_SCRIPT, encoding="utf-8") as f:
            source = f.read()
    mod = types.ModuleType("ci_host_swap_under_test")
    mod.__file__ = SWAP_SCRIPT
    exec(compile(source, SWAP_SCRIPT, "exec"), mod.__dict__)
    return mod


def _host_scenarios(mod, base):
    """Run the rendered host script in scratch roots; return error strings."""
    errs = []
    stubdir = os.path.join(base, "stubs")
    os.makedirs(stubdir)
    for name, body in STUBS.items():
        path = os.path.join(stubdir, name)
        with open(path, "w") as f:
            f.write(body)
        os.chmod(path, 0o755)
    # Hermetic PATH: the stubs plus the few real tools the script needs, so a
    # host's real mountpoint/swapon/df can never be reached.
    import shutil
    for tool in ("awk", "grep", "chmod"):
        real = shutil.which(tool)
        if not real:
            return [f"swap: {tool} not found for the host-script scenarios"]
        os.symlink(real, os.path.join(stubdir, tool))
    big, small = str(40 * 1024 * 1024), str(1024 * 1024)

    def run(tag, setup, env_extra, no_mountpoint=False):
        root = os.path.join(base, tag)
        assert root.startswith(base + os.sep) and os.path.isdir(base)
        for p in SWAP_APPROVED:
            os.makedirs(root + p)
            with open(os.path.join(root + p, "payload"), "w") as f:
                f.write("x")
        os.makedirs(os.path.join(root, "mnt"))
        log = os.path.join(base, tag + ".log")
        open(log, "w").close()
        setup(root)
        sd = stubdir
        if no_mountpoint:
            sd = os.path.join(base, tag + "-stubs")
            os.makedirs(sd)
            for n in os.listdir(stubdir):
                if n != "mountpoint":
                    os.symlink(os.path.join(stubdir, n), os.path.join(sd, n))
        env = {"PATH": sd, "STUB_LOG": log, "LC_ALL": "C"}
        env.update({k: v.replace("@ROOT@", root) for k, v in env_extra.items()})
        script = mod.render_host_script(root, mod.CLEANUP_PATHS)
        r = subprocess.run(["/bin/sh", "-c", script], env=env, capture_output=True, text=True, timeout=60)
        with open(log) as f:
            calls = f.read().splitlines()
        present = [p for p in SWAP_APPROVED if os.path.lexists(root + p)]
        return r, calls, present, root

    # a) clean run: every path removed, one swap file allocated under /mnt.
    r, calls, present, root = run("a", lambda root: None, {"STUB_DF_MNT": big, "STUB_DF_ROOT": big})
    swap = root + "/mnt/briglia-ci.swap"
    if r.returncode != 0 or present or f"swapon {swap}" not in calls or not any(c.startswith("fallocate") for c in calls):
        errs.append(f"swap: clean run did not remove every path and allocate the swap file under /mnt (exit {r.returncode}, {len(present)} path(s) left; {r.stderr.strip()[:120]})")

    def refused(tag, setup, extra, what, **kw):
        r, calls, present, _ = run(tag, setup, dict({"STUB_DF_MNT": big, "STUB_DF_ROOT": big}, **extra), **kw)
        removed = [c for c in calls if c.startswith("rm ")]
        if r.returncode == 0 or removed:
            errs.append(f"swap: {what} was not refused before any deletion (exit {r.returncode}, {len(removed)} path(s) removed)")

    def ancestor_link(root):
        os.rename(root + "/usr/local", root + "/usr/local-real")
        os.symlink(root + "/usr/local-real", root + "/usr/local")
    refused("b", ancestor_link, {}, "a symlinked ancestor")

    def final_link(root):  # last path in the list: earlier paths must survive
        import shutil
        shutil.rmtree(root + "/usr/share/swift")
        os.symlink(root + "/opt", root + "/usr/share/swift")
    refused("c", final_link, {}, "a symlinked final path (late in the list)")
    refused("d", lambda root: None, {"STUB_MOUNTS": "@ROOT@/usr/share/dotnet"}, "a path that is a mount point")
    refused("e", lambda root: None, {}, "cleanup without mountpoint(1)", no_mountpoint=True)

    # f/g) idempotent: an active file is reused even with no free space left.
    for tag, active in (("f", "@ROOT@/mnt/briglia-ci.swap"), ("g", "@ROOT@/briglia-ci.swap")):
        r, calls, _, _ = run(tag, lambda root: None, {"STUB_DF_MNT": small, "STUB_DF_ROOT": small, "STUB_ACTIVE": active})
        if r.returncode != 0 or any(c.startswith(("fallocate", "swapon")) for c in calls):
            errs.append(f"swap: already-active {active.replace('@ROOT@', '')} was not reused (exit {r.returncode}, allocated {any(c.startswith('fallocate') for c in calls)})")
    # h) no room anywhere and nothing active: fail loudly.
    r, calls, _, _ = run("h", lambda root: None, {"STUB_DF_MNT": small, "STUB_DF_ROOT": small})
    if r.returncode == 0 or any(c.startswith("fallocate") for c in calls):
        errs.append(f"swap: no room for the swap file did not fail the step (exit {r.returncode})")
    # i) one removal fails: the step fails.
    r, calls, _, _ = run("i", lambda root: None, {"STUB_DF_MNT": big, "STUB_DF_ROOT": big, "STUB_RM_FAIL": "@ROOT@/usr/share/dotnet"})
    if r.returncode == 0:
        errs.append("swap: a failed removal did not fail the step")
    return errs


def swap_contract_errors(source=None):
    errs = []
    try:
        mod = load_swap_module(source)
    except Exception as e:  # noqa: BLE001 - any load failure is a contract failure
        return [f"swap: script does not load: {e}"]
    approved = getattr(mod, "APPROVED_CLEANUP_PATHS", None)
    if approved != frozenset(SWAP_APPROVED):
        errs.append(f"swap: allow-list differs from the reviewed pin: {sorted(set(approved or ()) ^ set(SWAP_APPROVED))}")
    try:
        mod.check_cleanup_paths(mod.CLEANUP_PATHS, mod.APPROVED_CLEANUP_PATHS)
    except Exception as e:  # noqa: BLE001
        errs.append(f"swap: the shipped cleanup list is refused: {e}")
    if not set(getattr(mod, "CLEANUP_PATHS", ())) <= set(SWAP_APPROVED):
        errs.append("swap: cleanup list goes beyond the reviewed allow-list")
    probes = [(bad, mod.APPROVED_CLEANUP_PATHS, "pinned allow-list") for bad in SWAP_UNAPPROVED_PATHS + SWAP_BAD_GRAMMAR_PATHS]
    probes += [(bad, frozenset({bad}), "allow-list containing it") for bad in SWAP_BAD_GRAMMAR_PATHS]
    probes += [(("/opt/ghc", "/opt/ghc"), mod.APPROVED_CLEANUP_PATHS, "duplicate")]
    for bad, appr, how in probes:
        try:
            mod.check_cleanup_paths(bad if isinstance(bad, tuple) else (bad,), appr)
            errs.append(f"swap: path guard accepted {bad!r} ({how})")
        except ValueError:
            pass
    # Validation precedes every Docker call.
    calls = []
    mod.api = lambda *a, **k: calls.append(a) or {"Config": {"Image": "x"}, "Id": "x", "StatusCode": 0}
    mod.os = type("O", (), {"path": type("P", (), {"exists": staticmethod(lambda p: True)})})
    mod.swap_total_kib = lambda: 0
    mod.CLEANUP_PATHS = ("/root",)
    try:
        with _quiet():
            mod.main()
        errs.append("swap: main() accepted a cleanup list outside the allow-list")
    except ValueError:
        pass
    if calls:
        errs.append(f"swap: main() called Docker before validating the cleanup list ({calls[0][:2]})")
    # A lost create response: the helper is found by its label and removed.
    mod = load_swap_module(source)
    seen = []
    lost = TimeoutError("response lost")

    def api(method, path, body=None, **k):
        seen.append((method, path, body))
        if method == "POST" and path == "/containers/create":
            raise lost
        if method == "GET" and path.startswith("/containers/json"):
            return [{"Id": "orphan"}]
        return {"Config": {"Image": "x"}}
    mod.api = api
    mod.os = type("O", (), {"path": type("P", (), {"exists": staticmethod(lambda p: True)})})
    mod.swap_total_kib = lambda: 0
    try:
        with _quiet():
            rc = mod.main()
    except TimeoutError as e:
        if e is not lost:
            errs.append("swap: lost create response raised a different TimeoutError instead of the original error")
    except Exception as e:  # noqa: BLE001
        errs.append(f"swap: lost create response raised {type(e).__name__} instead of the original error")
    else:
        errs.append(f"swap: lost create response was swallowed (main() returned {rc!r} instead of raising the original error)")
    created = [b for m, p, b in seen if p == "/containers/create"]
    label = (created[0] or {}).get("Labels", {}).get(getattr(mod, "HELPER_LABEL", ""), "") if created else ""
    listed = [p for m, p, _ in seen if m == "GET" and p.startswith("/containers/json")]
    if not label or not any(urllib_quote_label(label) in p for p in listed) or ("DELETE", "/containers/orphan?force=1", None) not in seen:
        errs.append("swap: a helper created behind a lost response is not found by its label and removed")
    import tempfile as _tf
    with _tf.TemporaryDirectory(prefix="briglia-swap-contract-") as base:
        errs += _host_scenarios(mod, os.path.realpath(base))
    return errs


def _quiet():
    import contextlib
    import io
    stack = contextlib.ExitStack()
    stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
    stack.enter_context(contextlib.redirect_stderr(io.StringIO()))
    return stack


def urllib_quote_label(token):
    import urllib.parse
    return urllib.parse.quote(token)


def _swap_sub(old, new):
    def mutate(src):
        if old not in src:
            raise BreakSetupError(f"swap source anchor not found: {old[:60]!r}")
        return src.replace(old, new, 1)
    return mutate


SWAP_BREAKS = [
    ("S1 allow-list widened with /root (list and set together)",
     lambda src: _swap_sub('    "/usr/share/swift",\n})', '    "/usr/share/swift",\n    "/root",\n})')(
         _swap_sub('    "/usr/share/swift",           # host Swift; the jobs use the container\'s\n)',
                   '    "/usr/share/swift",           # host Swift; the jobs use the container\'s\n    "/root",\n)')(src)),
     "allow-list differs from the reviewed pin"),
    ("S2 allow-list check disabled", _swap_sub("        if p not in approved:\n", "        if False:\n"), "path guard accepted '/usr/sbin'"),
    ("S3 path grammar check removed", _swap_sub("not _PLAIN_PATH.match(p) or ", ""), "path guard accepted '//usr/bin'"),
    ("S4 validation moved after the Docker inspect",
     lambda src: _swap_sub('    image = me["Config"]["Image"]\n', '    image = me["Config"]["Image"]\n    check_cleanup_paths(CLEANUP_PATHS)\n')(
         _swap_sub('    check_cleanup_paths(CLEANUP_PATHS)\n    script = render_host_script("", CLEANUP_PATHS)\n', '    script = None\n')(src).replace(
             '"Cmd": ["--target", "1", "--mount", "--", "/bin/sh", "-c", script]', '"Cmd": ["--target", "1", "--mount", "--", "/bin/sh", "-c", render_host_script("", CLEANUP_PATHS)]')),
     "called Docker before validating"),
    ("S5 symlink check removed", _swap_sub('    if [ -L "$a" ]; then echo "refusing: $a is a symlink" >&2; exit 1; fi\n', ''), "a symlinked ancestor"),
    ("S6 mount-point check removed", _swap_sub('    if mountpoint -q "$t"; then echo "refusing: $t is a mount point" >&2; exit 1; fi\n', ''), "a path that is a mount point"),
    ("S7 missing mountpoint(1) no longer refused", _swap_sub('command -v mountpoint >/dev/null 2>&1 || { echo "mountpoint(1) missing; refusing to delete anything" >&2; exit 1; }\n', ''), "cleanup without mountpoint(1)"),
    ("S8 deletion interleaved with the checks", _swap_sub('    present="$present $t"\n', '    rm -rf --one-file-system -- "$t"\n    present="$present $t"\n'), "a symlinked final path (late in the list)"),
    ("S9 idempotence check dropped", _swap_sub('  if swapon --show=NAME --noheadings | grep -qx "$c"; then SWAP="$c"; echo "$SWAP already active"; break; fi\n', ''), "was not reused"),
    ("S10 rm without --one-file-system", _swap_sub('rm -rf --one-file-system -- "$t" &', 'rm -rf -- "$t" &'), "clean run did not remove every path"),
    ("S11 lost create response no longer cleaned up", _swap_sub("            remove_labelled_helpers(token)\n", "            pass\n"), "not found by its label"),
    ("S12 lost create error swallowed", _swap_sub('            print(f"warning: helper lookup by label failed: {e}", file=sys.stderr)\n        raise\n',
                                                 '            print(f"warning: helper lookup by label failed: {e}", file=sys.stderr)\n        return 0\n'), "was swallowed"),
]


def run_swap_breaks():
    with open(SWAP_SCRIPT, encoding="utf-8") as f:
        src = f.read()
    missed = []
    for name, mutate, want in SWAP_BREAKS:
        try:
            mutated = mutate(src)
        except BreakSetupError as e:
            missed.append(f"{name}: could not be applied ({e})")
            print(f"  BREAK {name}: NOT APPLIED ({e})")
            continue
        if mutated == src:
            missed.append(f"{name}: mutation changed nothing")
            continue
        errs = swap_contract_errors(mutated)
        hit = [e for e in errs if want in e]
        if hit:
            print(f"  BREAK {name}: caught — {hit[0]}")
        elif errs:
            missed.append(f"{name}: caught only for another reason ({errs[0]})")
            print(f"  BREAK {name}: WRONG REASON — {errs[0]}")
        else:
            missed.append(name)
            print(f"  BREAK {name}: NOT CAUGHT")
    return len(SWAP_BREAKS), missed



def main(argv):
    if argv[:1] == ["--record"] and len(argv) == 2:
        record(argv[1])
        return 0
    if argv[:1] == ["--psych"] and len(argv) >= 2:
        return 0 if psych(argv[1:]) else 1
    if argv:
        print(__doc__)
        return 2

    n, pfail = parser_tests()
    print(f"parser tests: {n - len(pfail)}/{n}")
    for f in pfail:
        print(f"  FAIL {f}")
    fixture = load_fixture()
    prov = verify_provenance(fixture)
    print(f"fixture provenance ({fixture['source']['commit'][:12]}): {'ok' if not prov else 'FAILED'}")
    for e in prov:
        print(f"  {e}")
    texts = {}
    for wf, path in WORKFLOWS.items():
        with open(os.path.join(ROOT, path), encoding="utf-8") as f:
            texts[wf] = f.read()
    tiers = load_tiers()
    smap = load_shards()
    with open(SMOKE_PATH, encoding="utf-8") as f:
        smoke_text = f.read()
    cache = {}
    errs = check_all(texts, fixture, tiers, smap, smoke_text, cache)
    n_entries = len(tiers["entries"])
    n_jobs = len(tiers["jobs"])
    print(f"tier map, both workflows, shard map, section isolation: {'ok' if not errs else 'FAILED'} "
          f"({n_entries} tier entries, {n_jobs} jobs, {len(source_sections(smoke_text))} smoke sections, "
          f"aggregator oracle {1 + 3 * (len(tiers['templates']['aggregator']['needs'])) + 24} cases)")
    for e in errs:
        print(f"  {e}")
    sel = selection_tests()
    print(f"smoke selection controls (release excludes the live row; nightly-live fails without node/npm): "
          f"{'ok' if not sel else 'FAILED'}")
    for e in sel:
        print(f"  {e}")
    unit = []
    for script in ("smoke_coverage_test.py", "ci_program_test.py", "nightly_summary_test.py", "discovery_smoke_test.py"):
        p = subprocess.run([sys.executable, os.path.join(ROOT, "scripts", script)], capture_output=True, text=True, timeout=600)
        last = (p.stdout.strip().splitlines() or ["(no output)"])[-1]
        print(f"checker unit tests {script}: {last}")
        if p.returncode != 0:
            unit.append(script)
            print(p.stdout[-3000:] + p.stderr[-2000:])
            for _line in [l.strip() for l in str(p.stdout).splitlines() if l.lstrip().startswith("✖")][:10]:
                print("    failing: " + _line[:300])
    print("deliberate breaks:")
    nb, missed = run_breaks(texts, fixture, tiers, smap, smoke_text, cache)
    print(f"deliberate breaks caught: {nb - len(missed)}/{nb}")
    for m in missed:
        print(f"  NOT CAUGHT: {m}")
    swap_errs = swap_contract_errors()
    print(f"host swap helper contract (scripts/ci_host_swap.py): {'ok' if not swap_errs else 'FAILED'}")
    for e in swap_errs:
        print(f"  {e}")
    print("host swap helper deliberate breaks:")
    ns, smissed = run_swap_breaks()
    print(f"host swap helper breaks caught: {ns - len(smissed)}/{ns}")
    for m in smissed:
        print(f"  NOT CAUGHT: {m}")
    return 0 if not (pfail or prov or errs or sel or unit or missed or swap_errs or smissed) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
