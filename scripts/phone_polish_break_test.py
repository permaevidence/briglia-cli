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
MW_POLISH = "__midturn-wake-selftest --only polish"
AFFINITY = "TelegramConcierge/CLI/AffinitySelftest.swift"
STREAM = S + "ResponsesStream.swift"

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
    # (Codex Part A round 1, findings 1 and 3)
    ("PA9 structured quota codes are ignored (only the text fallback is left)", '6.15', PATIENT,
     'if let text = (error[key] as? String)?.lowercased(), quotaCodes.contains(text) { return true }',
     'if let text = (error[key] as? String)?.lowercased(), quotaCodes.contains(text), false { return true }', RETRY),
    ("PA17 Chat reads the spend gate before the patient wait", '6.13', TRANSPORT,
     '                        try await PatientRetry.sleep(wait)\n                        if let pause = await patient.admission() { throw PatientRetrySpendPause(message: pause) }\n',
     '                        if let pause = await patient.admission() { throw PatientRetrySpendPause(message: pause) }\n                        try await PatientRetry.sleep(wait)\n', RETRY),
    ("PA18 Responses never reads the spend gate before the patient send", '8.7', RESPONSES,
     '                        if let pause = await patient.admission() { throw PatientRetrySpendPause(message: pause) }\n', '', RETRY),
    ("PA19 Responses' patient wait ignores /stop", '8.8', RESPONSES,
     '                        try await PatientRetry.sleep(wait)\n', '                        _ = await Task { try? await PatientRetry.sleep(wait) }.value\n', RETRY),
    ("PA20 Chat drops the provider's raw Retry-After", '6.14', TRANSPORT,
     'rawRetryAfter: PatientRetry.rawRetryAfter(response.value(forHTTPHeaderField: "Retry-After")),', 'rawRetryAfter: nil,', RETRY),
    ("PA21 Responses drops the provider's raw Retry-After", '8.6', STREAM,
     'detail = (Data(data.prefix(4_096)), PatientRetry.rawRetryAfter(response.value(forHTTPHeaderField: "Retry-After")))',
     'detail = (Data(data.prefix(4_096)), nil)', RETRY),
    ("PA22 any return of the turn clears the model error (a spend pause too)", 'LE2', MIDTURN,
     '            if mainModelAnsweredRun == runId { lastModelError = nil }', '            lastModelError = nil', MW_POLISH),
    ("PA23 a real model result is never recorded (the error is never cleared)", 'LE3', MIDTURN,
     '        if let runId, activeRunId == runId { mainModelAnsweredRun = runId }', '        _ = runId', MW_POLISH),
    ("PA24 the /status error text keeps its line breaks", '7.6', MIDTURN,
     'String(text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").prefix(300))',
     'String(text.prefix(300))', RETRY),
    ("PA25 Responses does not type a 402", '8.5', RESPONSES,
     '                    if code == 402 { throw ProviderPaymentRequired(technical: error.localizedDescription) }',
     '                    if code == 402, false { throw ProviderPaymentRequired(technical: error.localizedDescription) }', RETRY),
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


# On macOS the default profile's preferences follow the EXECUTABLE NAME, not
# the XDG roots: a binary named `briglia` would read and write the live
# assistant's domain. Every selftest therefore runs through a hard link (copy as
# fallback) with this private name, refreshed after each build, and the domain
# is deleted at the end (Codex Part A round 1, finding 2).
PRIVATE_NAME = f"briglia-polish-breaks-{os.getpid()}"


def private_binary(binary):
    """Keep the private link beside SwiftPM's real resource bundle.

    ProfileHarness links it into child installs and the upgrade fixtures
    copy it into two independent, writable releases.
    """
    linked = binary.parent / PRIVATE_NAME
    if linked.exists() or linked.is_symlink():
        linked.unlink()
    try:
        os.link(binary, linked)
    except OSError:
        shutil.copy2(binary, linked)
    return linked


def forget_private_domain():
    if sys.platform == "darwin":
        subprocess.run(["defaults", "delete", PRIVATE_NAME], capture_output=True)
        plist = Path.home() / "Library" / "Preferences" / f"{PRIVATE_NAME}.plist"
        if plist.exists():
            plist.unlink()


def selftest(binary, workdir, command):
    name = Path(binary).name
    if name != PRIVATE_NAME or name == "briglia":
        raise RuntimeError(f"refusing to launch {name!r}: selftests run only under the private name {PRIVATE_NAME}")
    # Stage 3 creates Git repositories and commits in the parent process
    # as well as running children with ProfileHarness's private home.
    env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "GIT_"))}
    home = Path(workdir) / "outer-home"
    for sub in (".config", ".local/share", ".cache"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    env.update(HOME=str(home), CFFIXED_USER_HOME=str(home), GIT_CONFIG_NOSYSTEM="1",
               XDG_CONFIG_HOME=str(home / ".config"), XDG_DATA_HOME=str(home / ".local/share"),
               XDG_CACHE_HOME=str(home / ".cache"))
    return run([str(binary)] + command.split(), Path(workdir) / "tree", timeout=1800, env=env)


def isolation_selftest():
    """Offline: the runner never launches a binary named `briglia` (stubbed launcher)."""
    global run
    seen = []
    real = run
    run = lambda cmd, cwd, timeout=None, env=None: seen.append((cmd, cwd, env)) or subprocess.CompletedProcess(cmd, 0, "", "")
    work = Path(tempfile.mkdtemp(prefix="briglia-polish-iso-"))
    try:
        (work / "bin").mkdir()
        (work / "tree").mkdir()
        fake = work / "bin" / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest(fake, work, POLISH)
        except RuntimeError:
            refused = True
        linked = private_binary(fake)
        selftest(linked, work, MW_POLISH)
        selftest(linked, work, MULTI)
        ok = (refused and linked == fake.parent / PRIVATE_NAME
              and [cmd for cmd, _, _ in seen] == [[str(linked)] + command.split() for command in (MW_POLISH, MULTI)]
              and all(cwd == work / "tree" and env["HOME"] == env["CFFIXED_USER_HOME"] == str(work / "outer-home")
                      and "GIT_DIR" not in env and "GIT_WORK_TREE" not in env for _, cwd, env in seen))
        print(("✔" if ok else "✖") + " ISO1 the runner refuses a binary named briglia and launches only the private name"
              + ("" if ok else f" (refused {refused}, launched {[cmd for cmd, _, _ in seen]})"))
        return 0 if ok else 1
    finally:
        run = real
        shutil.rmtree(work, ignore_errors=True)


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
    ap.add_argument("--isolation-selftest", action="store_true")
    args = ap.parse_args()
    if args.isolation_selftest:
        return isolation_selftest()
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
    shutil.copytree(ROOT / "scripts", tree / "scripts")  # same layout as multi_assistant_break_test
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/ChatRetrySelftest*.swift", "TelegramConcierge/CLI/PolishSelftest.swift",
                                                         "TelegramConcierge/CLI/MultiAssistantSelftest*.swift",
                                                         "TelegramConcierge/CLI/MidturnWakeSelftest+Polish.swift"])
    binary = None
    try:
        binary = private_binary(build(tree, scratch))
        for command in sorted({b[5] for b in wanted}):
            r = selftest(binary, work, command)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {command}", flush=True)
            if not ok:
                for line in r.stdout.splitlines():
                    if line.lstrip().startswith("✖"):
                        print(line)
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, check, rel, old, new, command in wanted:
            original = mutate(tree, rel, old, new)
            try:
                binary = private_binary(build(tree, scratch))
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
        if binary is not None:
            binary.unlink(missing_ok=True)
        forget_private_domain()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
