#!/usr/bin/env python3
"""Deliberate breaks for the host contract (the Mac app's starter and the
CLI): `quit` and `quit_cancel` with the latest-attempt rule, the intent file,
the exit record, `host_status`, the recorded tool folders, `setup-api
discover`, the keep-awake setting and its read-back, `setup-api
telegram-pair` and its receipt, and the independent start of the supervisor
for other assistants. Each break is witnessed by the named check of
`__host-contract-selftest --only <group>`.

Method (as scripts/phone_menu_break_test.py): copy the tree to a scratch
directory, build once and require every group used to pass unmodified
(positive control), then apply one mutation at a time, rebuild incrementally,
run the group and require the NAMED check to be reported failed (a line
starting with the mark and the check's code), not merely a non-zero exit. A
mutation whose anchor is not found exactly once, or that does not compile,
counts as a failure. The repository is never modified (an interrupted run
leaves nothing to restore); every selftest runs offline, on loopback, with
temporary roots, under a private process name. The full output of a break
that was NOT caught is kept under ~/.cache/briglia-break-logs/host_contract/.

Usage: python3 scripts/host_contract_break_test.py [--keep-build DIR] [--only HB1,HB2] [--check-anchors] [--verbose]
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
MAC = sys.platform == "darwin"
H = "TelegramConcierge/Services/Host/"
QUIT = H + "HostQuit.swift"
INTENT = H + "HostIntent.swift"
CONTEXT = H + "HostContext.swift"
STORED = H + "HostStoredState.swift"
DISCOVER = H + "HostDiscover.swift"
STATUS = H + "HostStatus.swift"
LASTPATH = H + "LastPath.swift"
KEEP = "TelegramConcierge/Utilities/KeepAwake.swift"
SESSION = "TelegramConcierge/CLI/TerminalSession.swift"
MENU = "TelegramConcierge/CLI/Menu/MenuCommand.swift"
MAIN = "TelegramConcierge/CLI/AdaMain.swift"
UPGRADE = "TelegramConcierge/CLI/UpgradeService.swift"
CONTROL = "TelegramConcierge/Services/ConversationManager+ControlCommands.swift"
ASSISTANTS = "TelegramConcierge/CLI/AssistantControl.swift"
SWEEP = "TelegramConcierge/Services/LeftoverChildSweep.swift"
PAIR = "TelegramConcierge/CLI/TelegramPairSession.swift"
LOGS = Path.home() / ".cache" / "briglia-break-logs" / "host_contract"


def group(name):
    return "__host-contract-selftest --only " + name


# (label, check code, file, old, new, selftest, macOS only)
BREAKS = [
    ("HB1 the intent is written before a conditional quit is decided", "QR6", QUIT,
     "        if request.instanceID != surface.instanceID { return .stale }\n",
     "        if surface.hosted, request.stop { _ = surface.writeStopIntent(request.attempt) }\n"
     "        if request.instanceID != surface.instanceID { return .stale }\n", group("quit"), False),
    ("HB2 a refusal writes the intent", "QR4", QUIT,
     '        if accepted { return .refused("closing") }\n',
     '        if accepted { _ = surface.writeStopIntent(request.attempt); return .refused("closing") }\n', group("quit"), False),
    ("HB3 the same attempt decides twice", "QR2", QUIT,
     "            if request.seq == kept.seq { return kept.decision }\n", "", group("quit"), False),
    ("HB4 a lost reply is treated as not accepted (the same attempt again is superseded)", "QS5", QUIT,
     "            if request.seq < kept.seq { return .superseded }\n",
     "            if request.seq <= kept.seq { return .superseded }\n", group("socket"), False),
    ("HB5 an older cancel replaces a newer decision", "QC3", QUIT,
     "            if seq < kept.seq { return .superseded }\n", "", group("quit"), False),
    ("HB6 a stop whose intent could not be written is accepted", "IF1", QUIT,
     "            case .failed(alreadyStopped: false, _):\n                surface.reopenAdmission()\n"
     '                return .refused("intent_write_failed")\n',
     "            case .failed(alreadyStopped: false, let c): counter = c\n", group("quit"), False),
    ("HB7 a Briglia without a host writes the intent", "QR7n", QUIT,
     "        if surface.hosted, stop {\n", "        if stop {\n", group("quit"), False),
    ("HB8 an accepted stop over an existing `stopped` writes nothing", "IN3", INTENT,
     "        if let current, current.requestID == requestID, current.desired == stopped { return nil }\n",
     "        if let current, current.desired == stopped { return nil }\n", group("units"), False),
    ("HB9 a command (and with it /restart) runs after an accepted quit", "QS9", CONTROL,
     '        if HostQuit.shared.accepted, isCommand, token != "/status" {\n',
     '        if false, HostQuit.shared.accepted, isCommand, token != "/status" {\n', group("socket"), False),
    ("HB10 the exit record for a held lease is missing", "DL2", SESSION,
     "                HostExitRecord.write(.leaseHeld)\n", "", group("daemon"), False),
    ("HB11 the exit record for a signal is missing", "DS1", QUIT,
     "            HostExitRecord.write(.signal)\n", "            _ = 0\n", group("daemon"), False),
    ("HB12 the restart record is not written before the exec", "DS2", UPGRADE,
     "        HostExitRecord.write(.reexec)\n", "", group("daemon"), False),
    ("HB13 the new image leaves the restart record", "DA5", MAIN,
     "        HostExitRecord.clearReexecAtStart()\n", "", group("daemon"), False),
    ("HB14 the instance id is lost across the in-place restart", "DA4", CONTEXT,
     "        setenv(instanceKey, s.instanceID, 1)\n", "", group("daemon"), False),
    ("HB15 an independent Briglia inherits the host and instance variables", "HU5", CONTEXT,
     "        for key in allKeys { out.removeValue(forKey: key) }\n", "", group("units"), False),
    ("HB16 the supervisor is started with the assistant's environment", "SV4", ASSISTANTS,
     "        var env = HostContext.independentEnvironment()\n        env.removeValue(forKey: AssistantProfile.environmentKey)\n        env[AssistantProfile.experimentalKey] = \"1\"\n        p.environment = env\n        let log = supervisorLogURL(registryPaths)",
     "        var env = ProcessInfo.processInfo.environment\n        env.removeValue(forKey: AssistantProfile.environmentKey)\n        env[AssistantProfile.experimentalKey] = \"1\"\n        p.environment = env\n        let log = supervisorLogURL(registryPaths)",
     group("supervisor"), False),
    ("HB17 the supervisor is started as a direct child", "SV3", ASSISTANTS,
     '        ["__detach-spawn", "--", executable, "daemon", "--all", "--extras-only"]\n',
     '        ["__setsid-exec", "--", executable, "daemon", "--all", "--extras-only"]\n', group("supervisor"), False),
    ("HB18 the restart clean-up does not spare the supervisor", "SV2", SWEEP,
     "            return tree.child != spared && !tree.descendants.contains(spared)\n", "            return true\n", group("supervisor"), False),
    ("HB19 the tool folders are recorded under a host", "LP7", LASTPATH,
     "        guard !HostContext.hostVariablePresent, environment[HostContext.hostKey] == nil,\n",
     "        guard environment[HostContext.hostKey] == nil,\n", group("socket"), False),
    ("HB20 a dropped entry is stored", "LP1", LASTPATH,
     "                out.dropped += 1\n", "                out.dropped += 1\n                out.entries.append(entry)\n", group("units"), False),
    ("HB21 discover migrates", "DI12", DISCOVER,
     "        let notKnown = HostStoredState.notKnown\n",
     "        let notKnown = HostStoredState.notKnown\n        ProviderProfiles.ensureMigrated()\n", group("discover"), False),
    ("HB22 discover creates the roots", "DI3", DISCOVER,
     "        let notKnown = HostStoredState.notKnown\n",
     "        let notKnown = HostStoredState.notKnown\n        StoragePaths.ensureRoots()\n", group("discover"), False),
    ("HB23 unreadable settings read as an empty store", "DN3", STORED,
     "        guard let store = try? KeychainHelper.strictSnapshot() else { return .notKnown }\n",
     "        guard let store = try? KeychainHelper.strictSnapshot() else { return .value([:]) }\n", group("discover"), False),
    ("HB24 the receipt is reported whenever Telegram is configured", "TP8", DISCOVER,
     "KeychainHelper.telegramPairOperationKey).map { $0 as Any } ?? NSNull()\n",
     "KeychainHelper.telegramPairOperationKey).map { $0 as Any } ?? (HostStoredState.telegramConfigured(store) ? \"configured\" as Any : NSNull())\n",
     group("telegram-pair"), False),
    ("HB25 the receipt is saved outside the batch", "TP12", PAIR,
     '        let result = await seams.apply(["telegram": ["token": token, "chat_id": candidate.chatId, "operation": operation]])\n',
     '        let result = await seams.apply(["telegram": ["token": token, "chat_id": candidate.chatId]])\n'
     "        try? KeychainHelper.save(key: KeychainHelper.telegramPairOperationKey, value: operation)\n", group("telegram-pair"), False),
    ("HB26 the keep-awake status is taken from the saved value", "KA6", KEEP,
     '        ["wanted": savedChoice(), "held": isHeld, "confirmed": confirmation().rawValue]\n',
     '        ["wanted": savedChoice(), "held": isHeld, "confirmed": savedChoice() ? "yes" : "no"]\n', group("keepawake"), True),
    ("HB27 a failed query reads as not held", "KA6", KEEP,
     "        guard let records = ownAssertions() else { return .unknown }\n",
     "        guard let records = ownAssertions() else { return .no }\n", group("keepawake"), True),
    ("HB28 the offline menu does not follow the switch", "KH2", MENU,
     "        KeepAwake.follow()\n        let runner = SetupJobRunner(secrets: [:])\n",
     "        KeepAwake.holdForProcessLifetime()\n        let runner = SetupJobRunner(secrets: [:])\n", group("keepawake"), True),
    ("HB29 the daemon does not follow the switch", "DK2", SESSION,
     '        KeepAwake.follow(reason: "Briglia is running")\n',
     '        KeepAwake.holdForProcessLifetime(reason: "Briglia is running")\n', group("daemon"), True),
    ("HB30 any open pairing state shows as an open code", "HS10", STATUS,
     "        if let link = manager.phoneLink, link.snapshot().pairingOpen {\n",
     "        if let link = manager.phoneLink {\n", group("socket"), False),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", "-j", "2", "--scratch-path", str(scratch)], tree, timeout=7200)
    if r.returncode != 0:
        errors = [line for line in (r.stdout + r.stderr).splitlines() if "error:" in line]
        raise RuntimeError("build failed:\n" + ("\n".join(errors[:12]) or (r.stdout + r.stderr)[-3000:]))
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


# On macOS the default profile's preferences follow the EXECUTABLE NAME, not
# the XDG roots: a binary named `briglia` would read and write the live
# assistant's domain. Every selftest therefore runs through a hard link (copy as
# fallback) with this private name, refreshed after each build, and the domain
# is deleted at the end.
PRIVATE_NAME = f"briglia-host-breaks-{os.getpid()}"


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
    return run([str(binary)] + command.split(), workdir, timeout=1800, env=env)


def isolation_selftest():
    """Offline: the runner never launches a binary named `briglia` (stubbed launcher)."""
    global run
    seen = []
    real = run
    run = lambda cmd, cwd, timeout=None, env=None: seen.append(cmd) or subprocess.CompletedProcess(cmd, 0, "", "")
    work = Path(tempfile.mkdtemp(prefix="briglia-host-iso-"))
    try:
        fake = work / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest(fake, work, group("units"))
        except RuntimeError:
            refused = True
        linked = private_binary(fake, work)
        selftest(linked, work, group("units"))
        ok = refused and len(seen) == 1 and Path(seen[0][0]).name == PRIVATE_NAME and seen[0][1:] == group("units").split()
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
    wanted = [b for b in BREAKS if MAC or not b[6]]
    if args.only:
        chosen = set(args.only.split(","))
        wanted = [b for b in BREAKS if b[0].split()[0] in chosen]
        unknown = chosen - {b[0].split()[0] for b in wanted}
        if unknown or not wanted:
            print(f"✖ --only names no known break: {sorted(unknown) or args.only}")
            return 2
    work = Path(tempfile.mkdtemp(prefix="briglia-host-breaks-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ["Package.swift", "Package.resolved"]:
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/HostContractSelftest*.swift"])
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
                    LOGS.mkdir(parents=True, exist_ok=True)
                    (LOGS / (label.split()[0] + ".log")).write_text(out, encoding="utf-8")
                    print(f"  output kept: {LOGS / (label.split()[0] + '.log')}", flush=True)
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
    sys.exit(main())
