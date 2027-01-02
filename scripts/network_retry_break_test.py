#!/usr/bin/env python3
"""Deliberate breaks for the retry of broken-off answers and the wait during
an outage (2026-12-30: the main conversation gave up at once on both).

Same method as siwc_break_test.py: copy the tree to a scratch directory,
build once (positive control: every selftest named below passes), then apply
one mutation at a time, rebuild incrementally and require the NAMED check to
be reported as failed (✖), not just a non-zero exit. The repository is never
modified. Every run uses scratch XDG roots and a program with a private name
(on macOS a program named `briglia` shares the installed one's preferences).
The selftest talks to loopback only, plus one lookup of a reserved `.invalid`
name (behind a proxy or a resolver that answers it, 14.1 can fail).

Usage: python3 scripts/network_retry_break_test.py [--keep-build DIR] [--only N1,N2] [--check-anchors]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LINUX_JOBS = ["-j", "2"] if sys.platform.startswith("linux") else []
S = "TelegramConcierge/Services/"
WAIT, AUTH = S + "NetworkWait.swift", S + "SubscriptionAuth.swift"
PROGRAM = "briglia-networkbreak"
CHAT = ["__chat-retry-selftest"]
SIWC = ["__siwc-selftest", "--only", "network"]
PATCH = ["__siwc-selftest", "--only", "gpt-patch"]

# (label, prefix of the check that must fail, file, old, new, selftest)
BREAKS = [
    ("N1 an answer that breaks off ends the turn at once", "10.1", WAIT,
     "        if case ResponsesFailure.disconnected = error { return true }\n        if isOffline", "        if isOffline", CHAT),
    ("N2 a name that does not resolve ends the turn at once", "11.1", WAIT,
     "[.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed].contains(code)", "[.notConnectedToInternet].contains(code)", CHAT),
    ("N3 an outage uses up the ordinary retries", "11.3", S + "ResponsesAdapter.swift",
     "model: context.model) == true { continue }", "model: context.model) == true { attempt += 1; if attempt > 3 { throw error }; continue }", CHAT),
    ("N4 paid work paused during the wait is sent anyway", "11.6", WAIT,
     "        if let pause = await admission() { throw PatientRetrySpendPause(message: pause) }\n", "", CHAT),
    ("N5 a request without retries waits all the same", "11.5", S + "ResponsesAdapter.swift",
     "                if context.adapterRetries == .standard,\n                   try await networkWait?", "                if try await networkWait?", CHAT),
    ("N6 a server at home is waited for", "9.5", WAIT,
     "              host.contains(\".\"), !host.hasSuffix(\".local\") else", "              !host.isEmpty else", CHAT),
    ("N7 the main turn does not wait on the Responses routes", "12.1 Responses", S + "OpenRouterService+Responses.swift",
     "        adapter.networkWait = NetworkWait(conversation.patientRetry, endpoint: context.endpoint)\n", "", CHAT),
    ("N8 the main turn does not wait on the chat route", "12.1 Chat Completions", S + "OpenRouterService+ChatTransport.swift",
     "        var networkWait = mainNetworkWait\n", "        var networkWait: NetworkWait? = nil; _ = mainNetworkWait\n", CHAT),
    ("N9 the user reads the technical text", "13.1", S + "ConversationManager+MidTurn.swift",
     "        if error is ProviderUnreachable {", "        if false, error is ProviderUnreachable {", CHAT),
    ("N10 every lost renewal counts as not sent", "14.2", AUTH,
     "        guard status == 0, requestStarted != true, let code = (error as? URLError)?.code else { return false }\n",
     "        guard let code = (error as? URLError)?.code else { return false }\n        if code != .cancelled { return true }\n", CHAT),
    ("N11 a renewal that was never sent marks the older login", "14.3", AUTH,
     "        if let failure = error as? SubscriptionError, failure.notSent { return .notSent }\n", "", CHAT),
    ("N12 a renewal that was never sent marks the ChatGPT sign-in", "network: the login is renewed and carries no trace",
     S + "SIWC/SIWCStore+Refresh.swift", "        if let failure = error as? SubscriptionError, failure.notSent { return .notSent }\n", "", SIWC),
    ("N13 an outage after the token reply counts as not sent", "network: an outage after the token reply",
     S + "SIWC/SIWCSignIn.swift", "                    failure.notSent = false\n", "                    failure.notSent = failure.notSent\n", SIWC),
    ("N14 the ChatGPT route does not wait", "network: the main request waits out an outage", S + "SIWC/ResponsesAdapter+SIWC.swift",
     "        var networkWait = networkWait\n", "        var networkWait: NetworkWait? = nil\n", SIWC),
    ("N15 offline counts as not sent although the request may have begun", "14.2d", AUTH,
     "(requestStarted == false && code == .notConnectedToInternet)", "code == .notConnectedToInternet", CHAT),
    ("N16 every error after the answer began becomes a broken-off answer", "10.6", S + "ResponsesStream.swift",
     "status == 200 && (error as? URLError)?.code == .unknown ?", "status == 200 && error is URLError ?", CHAT),
    ("N17 a renewal after a refused token is not retried (older login)", "14.6", S + "ResponsesAdapter.swift",
     "                    rejectedAccess = usedAccess\n", "                    _ = try await subscriptionLogin.store.credential(generation: generation, rejectedAccess: usedAccess, refresh: subscriptionLogin.refresh)\n", CHAT),
    ("N18 a renewal after a refused token is not retried (Sign in with ChatGPT)", "network: refused token, then an outage", S + "SIWC/ResponsesAdapter+SIWC.swift",
     "                    rejectedAccess = usedAccess\n", "                    _ = try await source.store.credential(clientId: source.clientId, generation: source.generation, rejectedAccess: usedAccess, refresh: Self.siwcRefresher(source, budget: nil))\n", SIWC),
    ("N19 a paused plan hides the real failure", "network: a paused plan still allows one send only", S + "SIWC/ResponsesAdapter+SIWC.swift",
     "                if sent, let planTicket { lastSend = (error, planTicket.episode) }\n", "", SIWC),
    ("N20 the JSON resend does not wait for the network", "gpt-patch: an outage right after the refusal", S + "OpenRouterService.swift",
     "            rebuilt.patientRetry = patientRetry\n", "", PATCH),
    ("N21 a paused plan forgets that the token was refused", "network: a paused plan and a refused token", S + "SIWC/ResponsesAdapter+SIWC.swift",
     "                if let refused = rejectedAccess {\n", "                if false, let refused = rejectedAccess {\n", SIWC),
    ("N22 a renewal with an unknown outcome is repeated (main)", "network: refused token, renewal answered with 503: one try, the recovery is kept (the main request)",
     S + "SIWC/ResponsesAdapter+SIWC.swift", "                guard sent || SIWCStore.disposition(error) == .notSent else { throw error }\n", "", SIWC),
    ("N23 a renewal with an unknown outcome is repeated (web)", "network: refused token, renewal answered with 503: one try, the recovery is kept (the Web researcher)",
     S + "SIWC/SubscriptionWebTransport+SIWC.swift", "                guard sent || SIWCStore.disposition(error) == .notSent else { throw error }\n", "", SIWC),
    ("N24 a renewed login is renewed again (Sign in with ChatGPT)", "network: renewed with an unchanged access token", S + "SIWC/ResponsesAdapter+SIWC.swift",
     "                    rejectedAccess = nil\n", "", SIWC),
    ("N25 a renewed login is renewed again (older login)", "14.8", S + "ResponsesAdapter.swift", "                    rejectedAccess = nil\n", "", CHAT),
    ("N26 an old broken answer hides a new pause", "network: a pause that began after the broken answer", S + "SIWC/ResponsesAdapter+SIWC.swift",
     "if let lastSend, SIWCPlanState.entry(source.store, clientId: source.clientId)?.episode == lastSend.episode {", "if let lastSend {", SIWC),
    ("N27 the model list hides a renewal with an unknown outcome", "network: a due renewal answered with 503: one try, the recovery is kept (the Web researcher)",
     S + "SIWC/ResponsesAdapter+SIWC.swift",
     "                guard SIWCStore.disposition(failure.error) == .notSent || (failure.error as? SIWCError)?.kind == .busy else { throw failure.error }\n", "", SIWC),
]


def run(command, cwd, timeout=900, env=None):
    return subprocess.run(command, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    program = Path(out) / PROGRAM   # beside the built one, where its resources are
    program.unlink(missing_ok=True)
    os.link(Path(out) / "briglia", program)
    return program


def selftest(binary, work, arguments):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    env["XDG_CONFIG_HOME"] = str(work / "outer-config")
    env["XDG_DATA_HOME"] = str(work / "outer-data")
    return run([str(binary)] + arguments, work, env=env)


def mutate(tree, rel, old, new):
    path = tree / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise RuntimeError(f"break anchor moved: {rel}: {old[:80]!r} (found {text.count(old)})")
    path.write_text(text.replace(old, new))
    return text


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--check-anchors", action="store_true")
    args = ap.parse_args()
    if args.check_anchors:
        bad = 0
        for label, _, rel, old, _, _ in BREAKS:
            n = (ROOT / rel).read_text().count(old)
            if n != 1:
                bad += 1
                print(f"✖ {label}: anchor found {n} time(s)")
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    work = Path(tempfile.mkdtemp(prefix="briglia-networkbreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    for name in ("TelegramConcierge", "BrigliaLink"):
        shutil.copytree(ROOT / name, tree / name)
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        binary = build(tree, scratch)
        for arguments in (CHAT, SIWC, PATCH):
            r = selftest(binary, work, arguments)
            print(("✔" if r.returncode == 0 else "✖") + f" positive control: {' '.join(arguments)} passes unmodified", flush=True)
            if r.returncode != 0:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, check, rel, old, new, arguments in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            original = mutate(tree, rel, old, new)
            executed += 1
            try:
                binary = build(tree, scratch)
                try:
                    r = selftest(binary, work, arguments)
                except subprocess.TimeoutExpired:
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    failures += 1
                    continue
                failed = [l.strip() for l in r.stdout.splitlines() if l.strip().startswith("✖")]
                caught = r.returncode != 0 and any(l.startswith(f"✖ {check}") for l in failed)
                print(("✔" if caught else "✖") + f" {label}: '{check}' fails ({len(failed)} failing check(s))", flush=True)
                failures += 0 if caught else 1
            finally:
                (tree / rel).write_text(original)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"\n{executed - failures}/{executed} deliberate breaks caught")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal ends the build too
    sys.exit(main())
