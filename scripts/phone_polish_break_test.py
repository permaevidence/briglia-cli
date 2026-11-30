#!/usr/bin/env python3
"""Deliberate breaks for the phone polish Part A items outside the phone channel
selftest: the patient 429 attempt and the typed failures (`__chat-retry-selftest`),
the daemon log line and doctor's single-assistant line (`__polish-selftest`), and a real
daemon's quiet log (PL6, `__multi-assistant-selftest`).

Method (as scripts/phone_channel_break_test.py): copy the tree to a scratch
directory, build once and require every selftest used to pass unmodified (positive
control), then apply one mutation at a time, rebuild incrementally, run the selftest
and require the NAMED check to be reported failed (a line starting with the mark and
the check's code), not merely a non-zero exit. A mutation whose anchor is not found
exactly once, or that does not compile, counts as a failure. The repository is never
modified; both selftests run offline, on loopback, with temporary XDG roots.

Usage: python3 scripts/phone_polish_break_test.py [--keep-build DIR] [--only PA1,PA2] [--check-anchors] [--verbose]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
LINUX_JOBS = ["-j", "2"] if sys.platform.startswith("linux") else []
S = "TelegramConcierge/Services/"
TRANSPORT = S + "OpenRouterService+ChatTransport.swift"
CHAT = S + "OpenRouterService+ChatCompletions.swift"
RESPONSES = S + "ResponsesAdapter.swift"
PATIENT = S + "PatientRetry.swift"
MIDTURN = S + "ConversationManager+MidTurn.swift"
SESSION = "TelegramConcierge/CLI/TerminalSession.swift"
DOCTOR = "TelegramConcierge/CLI/DoctorCommand.swift"
RETRY = "__chat-retry-selftest"
POLISH = "__polish-selftest"
MULTI = "__multi-assistant-selftest"

# (label, check code, file, old, new, selftest)
BREAKS = [
    ("PA1 the patient attempt is never made (the ordinary schedule ends the request)", '6.1', TRANSPORT,
     'if failure.statusCode == 429, let patient, !patientUsed, !PatientRetry.isQuota(body: failure.body) {',
     'if failure.statusCode == 429, let patient, !patientUsed, !PatientRetry.isQuota(body: failure.body), false {', RETRY),
    ("PA2 a quota 429 also gets the patient attempt", '6.5', TRANSPORT,
     'if failure.statusCode == 429, let patient, !patientUsed, !PatientRetry.isQuota(body: failure.body) {',
     'if failure.statusCode == 429, let patient, !patientUsed {', RETRY),
    ("PA3 a 503 also gets the patient attempt", '6.6', TRANSPORT,
     'if failure.statusCode == 429, let patient, !patientUsed, !PatientRetry.isQuota(body: failure.body) {',
     'if failure.statusCode == 429 || failure.statusCode == 503, let patient, !patientUsed, !PatientRetry.isQuota(body: failure.body) {', RETRY),
    ("PA4 the spend gate is not read before the patient send", '6.9', TRANSPORT,
     '                        if let pause = await patient.admission() { throw PatientRetrySpendPause(message: pause) }\n',
     '', RETRY),
    ("PA5 the patient wait has no 20 s floor", '6.2', PATIENT,
     'min(capSeconds, max(floorSeconds, rawRetryAfter ?? 0))', 'min(capSeconds, rawRetryAfter ?? 0)', RETRY),
    ("PA6 the patient wait has no 60 s cap", '6.11', PATIENT,
     'min(capSeconds, max(floorSeconds, rawRetryAfter ?? 0))', 'max(floorSeconds, rawRetryAfter ?? 0)', RETRY),
    ("PA7 every chat request gets the patient attempt (not only the main conversational one)", '6.4', CHAT,
     'patient: context.subscriptionGeneration == nil && context.siwc == nil ? conversation.patientRetry : nil',
     'patient: conversation.patientRetry ?? PatientRetry(admission: { nil })', RETRY),
    ("PA8 a 402 is not typed", '6.7', TRANSPORT,
     '                    if patient != nil, failure.statusCode == 402 {',
     '                    if patient != nil, failure.statusCode == 402, false {', RETRY),
    ("PA10 Responses never makes the patient attempt", '8.1', RESPONSES,
     '                    if code == 429, !quota, !patientUsed {',
     '                    if code == 429, !quota, !patientUsed, false {', RETRY),
    ("PA11 Responses gives a quota 429 the patient attempt", '8.4', RESPONSES,
     '                    let quota = PatientRetry.isQuota(body: detail?.body)\n',
     '                    let quota = false\n', RETRY),
    ("PA12 a typed rate limit gets today's generic sentence", '7.1', MIDTURN,
     '        if let limited = error as? ProviderRateLimited {',
     '        if let limited = error as? ProviderRateLimited, false {', RETRY),
    ("PA13 the daemon logs every poll again", 'PL1', SESSION,
     '        guard status.hasSuffix(")"), let open = status.range(of: " (Last check: ", options: .backwards) else { return status }',
     '        guard status.hasSuffix(")"), let open = status.range(of: " (Last check: ", options: .backwards), false else { return status }', POLISH),
    ("PA14 doctor raises the coordination alarm for one assistant again", 'PL3', DOCTOR,
     '        case .unleased where registry == .absent: return "  · running (one assistant): \\(f.profile)"\n',
     '', POLISH),
    ("PA15 doctor treats an unreadable registry like an absent one", 'PL4', DOCTOR,
     'case .unleased where registry == .absent:', 'case .unleased where registry != .present:', POLISH),
    ("PA16 a real daemon logs every check again", 'PL6', SESSION,
     '                .map { everyStatus ? $0 : Self.daemonStatusLine($0) }', '                .map { $0 }', MULTI),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
        raise RuntimeError("build failed:\n" + ("\n".join(errors[:12]) or (r.stdout + r.stderr)[-3000:]))
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def selftest(binary, workdir, command):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    return run([str(binary), command], workdir, timeout=1800, env=env)


def mutate(tree, rel, old, new):
    path = tree / rel
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise RuntimeError(f"break anchor moved: {rel}: {old[:80]!r} (found {text.count(old)})")
    path.write_text(text.replace(old, new), encoding="utf-8")
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    args = ap.parse_args()
    labels = [b[0].split()[0] for b in BREAKS]
    assert len(labels) == len(set(labels)), "duplicate break labels"
    if args.check_anchors:
        bad = 0
        for label, _, rel, old, new, _ in BREAKS:
            n = (ROOT / rel).read_text(encoding="utf-8").count(old)
            if n != 1 or old == new:
                bad += 1
                print(f"✖ {label}: anchor found {n} time(s)" + (" (no-op)" if old == new else ""))
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    wanted = BREAKS
    if args.only:
        chosen = set(args.only.split(","))
        wanted = [b for b in BREAKS if b[0].split()[0] in chosen]
        unknown = chosen - {b[0].split()[0] for b in wanted}
        if unknown or not wanted:
            print(f"✖ --only names no known break: {sorted(unknown) or args.only}")
            return 2
    work = Path(tempfile.mkdtemp(prefix="briglia-polish-breaks-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ["Package.swift", "Package.resolved"]:
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/ChatRetrySelftest*.swift", "TelegramConcierge/CLI/PolishSelftest.swift",
                                                         "TelegramConcierge/CLI/MultiAssistantSelftest*.swift"])
    try:
        binary = build(tree, scratch)
        for command in sorted({b[5] for b in wanted}):
            r = selftest(binary, work, command)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {command}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, check, rel, old, new, command in wanted:
            original = mutate(tree, rel, old, new)
            try:
                binary = build(tree, scratch)
                try:
                    r = selftest(binary, work, command)
                except subprocess.TimeoutExpired:
                    executed += 1
                    failures += 1
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    continue
                out = r.stdout + r.stderr
                verdict = break_matcher.judge(out, r.returncode, check, preconditions)
                executed += 1
                kinds[verdict] = kinds.get(verdict, 0) + 1
                if verdict in ("assertion", "precondition"):
                    print(f"✔ caught: {label}  [{check}]" + ("  (on a precondition line)" if verdict == "precondition" else ""), flush=True)
                else:
                    failures += 1
                    print(f"✖ NOT caught: {label}  [{check}] (exit {r.returncode})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                executed += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                (tree / rel).write_text(original, encoding="utf-8")
        break_matcher.report(executed, failures, kinds)
        return 1 if failures else 0
    finally:
        if not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
