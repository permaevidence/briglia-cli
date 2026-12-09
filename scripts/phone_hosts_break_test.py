#!/usr/bin/env python3
"""Deliberate breaks for the OpenRouter host picker (plan PHONE_OR_HOST_PICKER_PLAN.md
v4, PH1-PH21): the phone's priced host listing (`state_get` listing form), a named
host from the phone (`route_set host:<slug>`) and the browser page's company list,
each break witnessed by the named check of `__phone-channel-selftest --only
manager-hosts|manager-hosts2` (sections narrowed with HOSTS_ONLY) or of
`__menu-selftest`.

Method (as scripts/phone_polish_break_test.py): copy the tree to a scratch
directory, build once and require every selftest used to pass unmodified (positive
control), then apply one mutation at a time, rebuild incrementally, run the selftest
and require the NAMED check to be reported failed (a line starting with the mark and
the check's code), not merely a non-zero exit. A mutation whose anchor is not found
exactly once, or that does not compile, counts as a failure. The repository is never
modified; every selftest runs offline, on loopback, with temporary XDG roots, under a
private process name.

Usage: python3 scripts/phone_hosts_break_test.py [--keep-build DIR] [--only PH1,PH2] [--check-anchors] [--verbose]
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
SNAPSHOT = S + "PhoneStateSnapshot.swift"
ROWS = S + "OpenRouterHostRows.swift"
PIN = S + "OpenRouterProviderPin.swift"
ROUTES = "TelegramConcierge/CLI/Menu/PhoneRoutes.swift"
WORKFLOW = "TelegramConcierge/CLI/Menu/MenuWorkflow.swift"
SETUP = "TelegramConcierge/CLI/SetupAPICommand.swift"
HOSTS = "__phone-channel-selftest --only manager-hosts"
HOSTS2 = "__phone-channel-selftest --only manager-hosts2"
MENU = "__menu-selftest"

PH11_OLD = ("        guard let current = OpenRouterPinMap.effectiveORModel(snapshot.orStore), current == model else {\n"
            "            return (false, staleMessage)\n"
            "        }\n"
            "        if choice == \"pin\" {")
PH11_NEW = "        if choice == \"pin\" {"
PH17_OLD = ("        if let failure = scope.failure {\n"
            "            return failure == \"revoked\"")
PH17_NEW = ("        if let code = scope.refusalCode, scope.failure != \"revoked\" { return Self.refused(code, \"Nothing was saved.\") }\n"
            "        if let failure = scope.failure {\n"
            "            return failure == \"revoked\"")
PH8_OLD = "            scope?.refuse(\"listing_failed\")\n"
PH8_NEW = ("            endpoints = [OpenRouterProviderPin.Endpoint(providerName: host, tag: host, promptUSDPerM: nil, completionUSDPerM: nil,"
           " cacheReadUSDPerM: nil, contextLength: nil, uptimeLast30m: nil, status: nil)]\n            if true { break }\n")
PH10_OLD = "            if value == \"default\" || value == \"automatic\" {"
PH10_NEW = ("            if value == \"default\", let host = OpenRouterPresets.preset(forModel: model)?.autoHost {"
            " return [\"action\": \"provider_host\", \"model\": model, \"choice\": \"pin\", \"host\": host] }\n" + PH10_OLD)

# (label, check code, file, old, new, selftest, HOSTS_ONLY sections or None)
BREAKS = [
    ("PH1 the listing form leaks into the ordinary section (every request with hosts is a listing)", "CH1", SNAPSHOT,
     "        let listing = isListingForm(request)\n", "        let listing = names.contains(\"hosts\")\n", HOSTS, "CH1"),
    ("PH2 prices are encoded in USD, not micro-USD per million tokens", "CH2", ROWS,
     "inMicro: checked(endpoint.promptUSDPerM, 0...1_000_000, scale: 1_000_000),", "inMicro: checked(endpoint.promptUSDPerM, 0...1_000_000),", HOSTS, "CH2"),
    ("PH3 the cap drops the pinned row (no priority for the effective pin)", "CH2c", ROWS,
     "for (index, endpoint) in offered.enumerated() where pinned.contains(", "for (index, endpoint) in offered.enumerated() where false && pinned.contains(", HOSTS, "CH2c"),
    ("PH4 no model-changed recheck after the lookup", "CH4", SNAPSHOT,
     "        case _ where current != model:\n", "        case _ where false:\n", HOSTS, "CH4"),
    ("PH5 no validity recheck after the lookup", "CH4d", SNAPSHOT,
     "        guard !Task.isCancelled, context.validity.isValid else { return nil }\n", "        guard !Task.isCancelled else { return nil }\n", HOSTS, "CH4"),
    ("PH6 expect.basis is not required for a host change", "CH8", ROUTES,
     "        if change == \"host\" { required.append(\"basis\") }\n", "", HOSTS2, "CH8"),
    ("PH7 an uncertain company is accepted", "CH9", WORKFLOW,
     "        case .served(let hits): served = hits[0]\n", "        case .served(let hits), .uncertain(let hits): served = hits[0]\n", HOSTS2, "CH9"),
    ("PH8 a failed check saves anyway", "CH9", WORKFLOW, PH8_OLD, PH8_NEW, HOSTS2, "CH9"),
    ("PH9 a reserved word is read as a company slug", "CH10", ROWS,
     " && !reserved.contains(slug)\n", "\n", HOSTS2, "CH10"),
    ("PH10 Recommended (default) is sent as a named pin of the preset company", "CH11", ROUTES, PH10_OLD, PH10_NEW, HOSTS2, "CH11"),
    ("PH11 a pick is written for the model it names, not the model in use", "host-picker MH3:", WORKFLOW, PH11_OLD, PH11_NEW, MENU, None),
    ("PH12 the listing's deadline is not enforced", "CH3", SNAPSHOT,
     "do { try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000)) } catch { return nil }",
     "do { try await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000_000)) } catch { return nil }", HOSTS, "CH3"),
    ("PH13 the lookup's error text is forwarded as the reason", "CH14", SNAPSHOT,
     "                    return .failed(reason(error))\n", "                    return .failed(String(describing: error))\n", HOSTS, "CH14"),
    ("PH14 the checked conversion's guard is removed", "CH2b", ROWS,
     "        guard let value, value.isFinite, domain.contains(value) else { return nil }\n", "        guard let value else { return nil }\n", HOSTS, "CH2b"),
    ("PH15 the listing form's predicate is broadened to any request containing hosts", "CH1", SNAPSHOT,
     "guard let asked = request.value(\"sections\")?.arrayValue, asked.count == 1, asked.first?.stringValue == \"hosts\" else { return false }",
     "guard let asked = request.value(\"sections\")?.arrayValue, asked.contains(where: { $0.stringValue == \"hosts\" }) else { return false }", HOSTS, "CH1"),
    ("PH16 the store is not read again after the lookup", "CH4", SNAPSHOT,
     "        let store = KeychainHelper.loadSnapshot()\n        let final = PhoneRoute.current(store)\n",
     "        let store = asked\n        let final = PhoneRoute.current(store)\n", HOSTS, "CH4"),
    ("PH17 the page's own refusal code wins over stale", "CH8e", ROUTES, PH17_OLD, PH17_NEW, HOSTS2, "CH8e"),
    ("PH18 the phone's listing may be answered from a cache", "CH16", SNAPSHOT,
     "apiKey: apiKey, cachePolicy: .reloadIgnoringLocalCacheData))", "apiKey: apiKey))", HOSTS, "CH16"),
    ("PH19 setup-api drops the hosts_full detail", "CH18", SETUP,
     "detail: e == .capacity ? \"hosts_full\" : nil)", "detail: nil)", HOSTS2, "CH18"),
    ("PH20 setup-api drops the recovered flag", "CH12", SETUP,
     "        if pinRecovered { payload[\"openrouter_pin_recovered\"] = true }\n", "", HOSTS2, "CH12"),
    ("PH22 the pin and state come from the store read before the lookup", "CH4", SNAPSHOT,
     "        let orStore = MenuSnapshot.orStore(from: store)\n", "        let orStore = MenuSnapshot.orStore(from: asked)\n", HOSTS, "CH4"),
    ("PH21 the speed and latency medians are not read", "CH2", PIN,
     "                latencyP50: median(item[\"latency_last_30m\"]),\n                throughputP50: median(item[\"throughput_last_30m\"])))",
     "                latencyP50: nil,\n                throughputP50: nil))", HOSTS, "CH2"),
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
PRIVATE_NAME = f"briglia-hosts-breaks-{os.getpid()}"


def private_binary(binary, workdir):
    """The freshly built binary under the private name, inside the scratch directory."""
    linked = Path(workdir) / PRIVATE_NAME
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


def selftest(binary, workdir, command, only=None):
    name = Path(binary).name
    if name != PRIVATE_NAME or name == "briglia":
        raise RuntimeError(f"refusing to launch {name!r}: selftests run only under the private name {PRIVATE_NAME}")
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_") and k != "HOSTS_ONLY"}
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    if only:
        env["HOSTS_ONLY"] = only
    return run([str(binary)] + command.split(), workdir, timeout=1800, env=env)


def isolation_selftest():
    """Offline: the runner never launches a binary named `briglia` (stubbed launcher)."""
    global run
    seen = []
    real = run
    run = lambda cmd, cwd, timeout=None, env=None: seen.append(cmd) or subprocess.CompletedProcess(cmd, 0, "", "")
    work = Path(tempfile.mkdtemp(prefix="briglia-hosts-iso-"))
    try:
        fake = work / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest(fake, work, HOSTS)
        except RuntimeError:
            refused = True
        linked = private_binary(fake, work)
        selftest(linked, work, HOSTS)
        ok = refused and len(seen) == 1 and Path(seen[0][0]).name == PRIVATE_NAME and seen[0][1:] == HOSTS.split()
        print(("✔" if ok else "✖") + " ISO1 the runner refuses a binary named briglia and launches only the private name"
              + ("" if ok else f" (refused {refused}, launched {seen})"))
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
        for label, _, rel, old, new, _, _ in BREAKS:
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
    work = Path(tempfile.mkdtemp(prefix="briglia-hosts-breaks-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ["Package.swift", "Package.resolved"]:
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/PhoneChannelSelftest+Hosts*.swift",
                                                         "TelegramConcierge/CLI/Menu/MenuSelftest+Hosts.swift"])
    try:
        binary = private_binary(build(tree, scratch), work)
        for command in sorted({b[5] for b in wanted}):
            r = selftest(binary, work, command)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {command}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, check, rel, old, new, command, only in wanted:
            original = mutate(tree, rel, old, new)
            try:
                binary = private_binary(build(tree, scratch), work)
                try:
                    r = selftest(binary, work, command, only)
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
        forget_private_domain()
        if not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
