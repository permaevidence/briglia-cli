#!/usr/bin/env python3
"""Deliberate breaks for the phone app switch, ON by default (plan
PHONE_MENU_DEFAULT_ON_PLAN.md v2, PM1-PM21; PM22 to PM24: an assistant's own
page and service): the stored switch and its
per-process snapshot, the environment's force, the evidence and setup-text
rules, the menu card, the owner socket's `phone_switch`, setup-api, `/status`
and the service installer. Each break is witnessed by the named check of
`__phone-channel-selftest --only manager-phoneswitch|off`,
`__chat-socket-selftest` or `__service-selftest`.

Method (as scripts/phone_hosts_break_test.py): copy the tree to a scratch
directory, build once and require every selftest used to pass unmodified
(positive control), then apply one mutation at a time, rebuild incrementally,
run the selftest and require the NAMED check to be reported failed (a line
starting with the mark and the check's code), not merely a non-zero exit. A
mutation whose anchor is not found exactly once, or that does not compile,
counts as a failure. The repository is never modified; every selftest runs
offline, on loopback, with temporary XDG roots, under a private process name.

Usage: python3 scripts/phone_menu_break_test.py [--keep-build DIR] [--only PM1,PM2] [--check-anchors] [--verbose]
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
SWITCH_FILE = S + "PhoneLink/RelayEndpoint.swift"
PAIRING = S + "ConversationManager+PhonePairing.swift"
LIFE = S + "ConversationManager+PhoneLifecycle.swift"
SETUPMODE = S + "ConversationManager+SetupMode.swift"
MENUPHONE = "TelegramConcierge/CLI/Menu/MenuPhone.swift"
SOCKET_FILE = "TelegramConcierge/CLI/AppChatSocketServer.swift"
SERVICE_FILE = "TelegramConcierge/CLI/ServiceCommand.swift"
SETUP = "TelegramConcierge/CLI/SetupAPICommand.swift"
PHONECMD = "TelegramConcierge/CLI/PhoneCommand.swift"
SWITCH = "__phone-channel-selftest --only manager-phoneswitch"
OFF = "__phone-channel-selftest --only off"
SOCKET = "__chat-socket-selftest"
SERVICE = "__service-selftest"

# (label, check code, file, old, new, selftest, unused)
BREAKS = [
    ("PM1 the default is off", "PS1", SWITCH_FILE,
     "    static let defaultOn = true\n", "    static let defaultOn = false\n", SWITCH, None),
    ("PM2 the environment's =0 is ignored", "PS3", SWITCH_FILE,
     '        case "0": return false\n', '        case "0": return nil\n', SWITCH, None),
    ("PM3 no snapshot: the stored value is read at every use", "PS4", SWITCH_FILE,
     "        snapshot = .initialized(value)\n", "        snapshot = .uninitialized\n", SWITCH, None),
    ("PM4 a laboratory relay list is read because of the default", "PS1b", PAIRING,
     '        guard PhoneExperiment.forcedOn(environment), let raw = environment["BRIGLIA_PHONE_LAB_RELAYS"] else { return [] }',
     '        guard PhoneExperiment.isEnabled(environment), let raw = environment["BRIGLIA_PHONE_LAB_RELAYS"] else { return [] }', SWITCH, None),
    ("PM5 phone evidence is the switch again", "PS6a", LIFE,
     "        if PhoneExperiment.forcedOn() || phoneLink != nil { return true }\n",
     "        if PhoneExperiment.isEnabled() || phoneLink != nil { return true }\n", SWITCH, None),
    ("PM6 a key that cannot be read is no evidence", "PS6c", LIFE,
     "        if case .absent = PhoneLinkKeyStore.secretStore.load() {} else { return true }\n",
     "        if case .value = PhoneLinkKeyStore.secretStore.load() { return true }\n", SWITCH, None),
    ("PM7 the setup-mode texts follow the switch alone", "PS7a", SETUPMODE,
     "        return !phones.isEmpty\n", "        return PhoneExperiment.isEnabled() || !phones.isEmpty\n", SWITCH, None),
    ("PM8 a key or an open code counts as a paired phone", "PS7b", SETUPMODE,
     "        guard PhoneExperiment.isEnabled(), let phones = pairedPhoneEntries() else { return false }\n",
     "        guard PhoneExperiment.isEnabled(), let phones = pairedPhoneEntries() else { return false }\n        if phoneLink != nil { return true }\n", SWITCH, None),
    ("PM9 the menu card is hidden with the switch off", "CO7", MENUPHONE,
     "    var enabled: () -> Bool = { !MenuChild.active }\n", "    var enabled: () -> Bool = { PhoneExperiment.isEnabled() && !MenuChild.active }\n", OFF, None),
    ("PM10 a pending change is shown under the environment's force", "PS3", SWITCH_FILE,
     "        let applies = forced(environment) ?? saved.on\n", "        let applies = saved.on\n", SWITCH, None),
    ("PM11 phone_switch is gated like phone", "phone_switch with the switch forced off", SOCKET_FILE,
     '        case "phone_switch":\n', '        case "phone_switch" where PhoneExperiment.isEnabled():\n', SOCKET, None),
    ("PM12 the snapshot is read through a settings capture's overlay", "PS4d", SWITCH_FILE,
     "KeychainHelper.loadIgnoringCapture(key: KeychainHelper.phoneAppEnabledKey)",
     "KeychainHelper.load(key: KeychainHelper.phoneAppEnabledKey)", SWITCH, None),
    ("PM13 a changed, active unit is never restarted", "install steps: changed and active", SERVICE_FILE,
     "        if let oldText, oldText != newText, wasActive {\n", "        if false, let oldText, oldText != newText, wasActive {\n", SERVICE, None),
    ("PM14 an unchanged active unit is restarted", "install steps: unchanged and active", SERVICE_FILE,
     "        if let oldText, oldText != newText, wasActive {\n", "        if oldText != nil, wasActive {\n", SERVICE, None),
    ("PM15 the unit still carries the phone switch", "user unit: never carries the phone switch", SERVICE_FILE,
     '/sbin:/bin"\n        Restart=always', '/sbin:/bin"\n        Environment="BRIGLIA_EXPERIMENTAL_PHONE=1"\n        Restart=always', SERVICE, None),
    ("PM16 a failed step is not a failure", "installer: a failing restart is a failure;", SERVICE_FILE,
     "            guard result.status == 0 else {\n", "            guard result.status == 0 || step.count == 3 else {\n", SERVICE, None),
    ("PM17 setup-api saves the switch under other words", "PS9", SETUP,
     'try KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: flag ? "true" : "false")',
     'try KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: flag ? "1" : "0")', SWITCH, None),
    ("PM18 /status has a phone-switch line in the default state", "PS8a", PAIRING,
     "        guard !on else { return [] }\n", "        guard !on else { return [\"Phone app: on.\"] }\n", SWITCH, None),
    ("PM19 the command describes the owner with this process's own state", "saved off while the owner runs on:", PHONECMD,
     "        var lines = [runningWords(state), savedLine]\n", "        var lines = [runningWords(PhoneAppSwitch.state()), savedLine]\n", SOCKET, None),
    ("PM20 the live menu asks the gated phone surface for the switch", "PS4b", "TelegramConcierge/CLI/Menu/MenuHost.swift",
     "            manager?.phoneSwitchState() ?? PhoneAppSwitch.state()\n", "            PhoneAppSwitch.state([PhoneExperiment.key: \"0\"])\n", SWITCH, None),
    ("PM21 a lock that cannot be examined is taken as not running", "PS10", PHONECMD,
     "        case .unknown: return .unknown\n", "        case .unknown: return .notRunning\n", SWITCH, None),
    ("PM22 another assistant's own page offers Start and Stop", "own page: another assistant", "TelegramConcierge/CLI/AssistantControl.swift",
     "    static var ofAnother: Bool { active || AssistantProfile.isExtra }\n", "    static var ofAnother: Bool { active }\n", SERVICE, None),
    ("PM23 another assistant stops the first one's service", "own service: another assistant's", SERVICE_FILE,
     "        AssistantProfile.isDefault ? userUnitName : extraUnitName(AssistantProfile.selectedName)\n", "        userUnitName\n", SERVICE, None),
    ("PM24 another assistant that runs already gets a service too", "own service: an assistant that the first one runs", SERVICE_FILE,
     "        if let obstacle { return", "        if let obstacle, !obstacle.done { return", SERVICE, None),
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
PRIVATE_NAME = f"briglia-menu-breaks-{os.getpid()}"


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
    work = Path(tempfile.mkdtemp(prefix="briglia-menu-iso-"))
    try:
        fake = work / "briglia"
        fake.write_text("#!/bin/sh\nexit 0\n")
        refused = False
        try:
            selftest(fake, work, SWITCH)
        except RuntimeError:
            refused = True
        linked = private_binary(fake, work)
        selftest(linked, work, SWITCH)
        ok = refused and len(seen) == 1 and Path(seen[0][0]).name == PRIVATE_NAME and seen[0][1:] == SWITCH.split()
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
    work = Path(tempfile.mkdtemp(prefix="briglia-menu-breaks-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ["Package.swift", "Package.resolved"]:
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    kinds = {}
    preconditions = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/PhoneChannelSelftest+Switch.swift",
                                                         "TelegramConcierge/CLI/AppChatSocketSelftest.swift"])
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
