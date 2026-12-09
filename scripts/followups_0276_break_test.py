#!/usr/bin/env python3
"""Deliberate breaks for the 0.2.76 product follow-ups 3, 5, 6, 7, 13, 14,
18 and 23 (docs/FOLLOWUPS_0.2.76.md).

Same method as media_routing_break_test.py: copy the tree to a scratch
directory, build once (positive controls: every selftest a break is judged
by passes on the unmodified copy), then apply one mutation at a time,
rebuild incrementally and require the NAMED check (a label prefix) to be
reported as failed (✖). The repository is never modified.

Every binary this script runs is a hard link under a private process name
beside the built one (never `briglia`): on macOS the preferences domain
follows the executable name. The archive breaks keep a durability stall or
the archive refusal in front of every `/restart` and `/upgrade`, so no break
can restart the process or reach the network.

A break with a platform runs only there: F12 on Linux (its witness is a
Linux check), the Mac app breaks on macOS (their selftest runs those checks
only there).

Usage: python3 scripts/followups_0276_break_test.py [--keep-build DIR] [--only F1,F2] [--verbose] [--dry-anchors]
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
CLI = "TelegramConcierge/CLI/"
LINK_NAME = "briglia-fu0276-break"

ARCHIVE = ["__background-archive-selftest", "--only", "commands"]
MACAPPS_STALL = ["__macapps-selftest", "--only", "install stall"]
MACAPPS_ENV = ["__macapps-selftest", "--only", "browse environment"]
RUNTIME = ["__private-runtime-selftest", "--only", "own interruptions"]
PACKS = ["__packs-selftest", "--only", "toolchain status without arguments"]
PHONE = ["__phone-channel-selftest", "--only", "manager-fallback"]
PACKS2 = ["__packs-selftest", "--only", "toolchain status on a platform without packs"]

# (id label, failing check prefix, [(file, old, new), ...], selftest args, platform or None)
BREAKS = [
    ("F1 /upgrade refuses at once again while the startup recovery ends", "BK1a", [(S + "ConversationManager+ControlCommands.swift",
        "            return\n        }\n        guard await awaitStartupArchiveRecovery() else { return }\n        guard activeRunId == nil, activeProcessingTask == nil else {\n            try? await sendText(\"⏳ A turn is running — send /upgrade again",
        "            return\n        }\n        guard activeRunId == nil, activeProcessingTask == nil else {\n            try? await sendText(\"⏳ A turn is running — send /upgrade again")], ARCHIVE, None),
    ("F2 /restart refuses at once again while the startup recovery ends", "BK1a", [(S + "ConversationManager+ControlCommands.swift",
        "    private func handleRestartCommand() async {\n        guard await awaitStartupArchiveRecovery() else { return }\n",
        "    private func handleRestartCommand() async {\n")], ARCHIVE, None),
    ("F3 the wait returns before the recovery has ended", "BK1a", [(S + "ConversationManager+ControlCommands.swift",
        "            if left <= 0 { break }\n", "            if left <= 3_600 { break }\n")], ARCHIVE, None),
    ("F4 the Browse server is started with the default file mask again", "MO63", [(S + "MCPRegistry.swift",
        "        if server { env[\"BRIGLIA_CHILD_UMASK\"] = \"077\" }\n", "")], MACAPPS_ENV, "darwin"),
    ("F5 __office-convert's detail is the bare reason again", "MO60", [(S + "ToolPacks/Office/OfficeEngine.swift",
        "                                  detail: installFailedLine(rep, retryAfter: retryAfter),",
        "                                  detail: \"LibreOffice could not be installed: \\(rep.details[\"reason\"] ?? rep.cause.rawValue)\",")], MACAPPS_STALL, "darwin"),
    ("F6 the Office line promises a first-use install during a cooldown", "MO61", [(S + "ToolPacks/Office/OfficeStatus.swift",
        "        if let b = MacAppOutcome.blocking(.libreoffice, source: MacAppSource.compiled(.libreoffice)) {",
        "        if CommandLine.arguments.isEmpty, let b = MacAppOutcome.blocking(.libreoffice, source: MacAppSource.compiled(.libreoffice)) {")], MACAPPS_STALL, "darwin"),
    ("F7 the installer's check reads only the watcher's flag again", "MO62", [(S + "ToolPacks/MacApps/MacAppSupervisor.swift",
        "        if cancelled || cancelRequested() { throw PackRecipeFailure(step: .download, cause: .cancelled, details: [:]) }",
        "        if cancelled { throw PackRecipeFailure(step: .download, cause: .cancelled, details: [:]) }")], MACAPPS_STALL, "darwin"),
    ("F8 an earlier image's attempt stays in flight (throttled for an hour)", "own interruption: an attempt an earlier image", [(S + "PrivateRuntimeEngine.swift",
        "            } else if st.attempts[i].pid == getpid(), !here.contains(st.attempts[i].attemptId) {",
        "            } else if st.attempts[i].pid == getpid(), !here.contains(st.attempts[i].attemptId), here.isEmpty, !here.isEmpty {")], RUNTIME, None),
    ("F9 the automatic throttle counts Briglia's own stop", "own interruption: after Briglia's own stop", [(S + "PrivateRuntimeEngine.swift",
        "last.result != \"converged\", !stoppedByBriglia(last),", "last.result != \"converged\",")], RUNTIME, None),
    ("F10 a deliberate stop records nothing", "own interruption: a deliberate stop records", [(S + "PrivateRuntimeEngine.swift",
        "                st.attempts[i].result = stoppedExit\n", "")], RUNTIME, None),
    ("F11 attempts are not noted as this image's", "own interruption: a deliberate stop records", [(S + "PrivateRuntimeEngine.swift",
        "        noteStartedHere(id)\n", "")], RUNTIME, None),
    ("F12 the bare toolchain status lists the Ubuntu Touch toolchain again (Linux)", "TS1", [(CLI + "ToolchainCommand.swift",
        "            if pack == nil && !packs && !json {\n                try AssistantProfile.requireDefault(AssistantProfile.toolchainMessage)\n",
        "            if pack == nil && !packs && !json {\n                try AssistantProfile.requireDefault(AssistantProfile.toolchainMessage)\n                print(\"Media toolchain:\")\n")], PACKS, "linux"),
    ("F14 a phone's command goes on after its phone lost its authority during the wait", "BK1d", [(S + "ConversationManager+ControlCommands.swift",
        "        return Self.commandCapture?.validity?.isValid ?? true\n", "        return true\n")], ARCHIVE, None),
    ("F15 the stop saves the record although no attempt of ours is in flight any more", "own interruption: an attempt that finished while the stop waited", [(S + "PrivateRuntimeEngine.swift",
        "        if changed { try? RuntimeSelectionStore.save(sel) }", "        _ = changed; try? RuntimeSelectionStore.save(sel)")], RUNTIME, None),
    ("F16 the stop writes every component back", "own interruption: the stop writes only the component", [(S + "PrivateRuntimeEngine.swift",
        "            if touched { sel[c] = st; changed = true }", "            sel[c] = st; if touched { changed = true }")], RUNTIME, None),
    ("F17 a LibreOffice download that saw the cancel loses its own report", "MO64", [(S + "ToolPacks/MacApps/MacAppSupervisor.swift",
        "                if f.cause != .cancelled { try check() }", "                try check()")], MACAPPS_STALL, "darwin"),
    ("F18 JSON on a platform without packs gets the one sentence too", "TS2", [(CLI + "ToolchainCommand.swift",
        "            pack == nil && !json && platform == nil", "            pack == nil && platform == nil")], PACKS2, None),
    ("F19 the runtime lock sleeps a whole poll past its deadline again", "own interruption: a contended lock is waited for only as long as asked", [(S + "PrivateRuntime.swift",
        "            usleep(useconds_t(min(20_000, max(1, left * 1_000_000))))", "            usleep(20_000)")], RUNTIME, None),
    ("F13 the relay list compares addresses as written again", "TF6b", [(CLI + "PhoneCommand.swift",
        "            let entry = health.first { ($0[\"address\"] as? String).map(RelayEndpoint.canonicalText) == key }",
        "            let entry = health.first { ($0[\"address\"] as? String) == address && !key.isEmpty }")], PHONE, None),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def private_link(binary):
    """A hard link (copy as fallback) under a private process name beside the
    binary, so the resource bundle next to it still resolves."""
    target = binary.parent / LINK_NAME
    try:
        target.unlink()
    except FileNotFoundError:
        pass
    try:
        os.link(binary, target)
    except OSError:
        shutil.copy2(binary, target)
    return target


def purge_prefs():
    if sys.platform != "darwin":
        return
    subprocess.run(["defaults", "delete", LINK_NAME], capture_output=True)
    try:
        (Path.home() / "Library/Preferences" / (LINK_NAME + ".plist")).unlink()
    except FileNotFoundError:
        pass


def selftest(binary, workdir, args):
    env = {k: v for k, v in os.environ.items() if not (k.startswith("BRIGLIA_") or k.startswith("ADA_"))}
    home = Path(workdir) / "home"
    for sub in (".config", ".local/share", "tmp"):
        (home / sub).mkdir(parents=True, exist_ok=True)
    env["HOME"] = str(home)
    env["CFFIXED_USER_HOME"] = str(home)
    env["XDG_CONFIG_HOME"] = str(home / ".config")
    env["XDG_DATA_HOME"] = str(home / ".local/share")
    env["TMPDIR"] = str(home / "tmp") + "/"
    try:
        return run([str(private_link(binary)), *args], workdir, timeout=2400, env=env)
    finally:
        purge_prefs()


def runs_here(platform):
    return platform is None or sys.platform.startswith(platform)


def check_anchors():
    bad = 0
    for label, _, edits, _, _ in BREAKS:
        for rel, old, new in edits:
            n = (ROOT / rel).read_text().count(old)
            if n != 1 or old == new:
                bad += 1
                print(f"✖ anchor {label}: {rel}: found {n}: {old[:70]!r}")
    ids = [label.split()[0] for label, *_ in BREAKS]
    if len(set(ids)) != len(ids):
        bad += 1
        print("✖ duplicate break ids")
    print(f"{len(BREAKS)} breaks, {bad} bad anchor(s)")
    return 1 if bad else 0


def failed_lines(output):
    return [l.strip() for l in output.splitlines() if l.strip().startswith("✖")]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--dry-anchors", action="store_true")
    args = ap.parse_args()
    if args.dry_anchors:
        return check_anchors()
    selected = [b for b in BREAKS if not args.only or b[0].split()[0] in args.only.split(",")]
    skipped = [b for b in selected if not runs_here(b[4])]
    selected = [b for b in selected if runs_here(b[4])]
    for label, *_ in skipped:
        print(f"– {label}: not judged on this platform", flush=True)
    work = Path(tempfile.mkdtemp(prefix="briglia-fu0276break-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")   # Package.swift's second target
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        binary = build(tree, scratch)
        controls = []
        for b in selected:
            if b[3] not in controls:
                controls.append(b[3])
        for control in controls:
            r = selftest(binary, work, control)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {' '.join(control)}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, prefix, edits, suite, _ in selected:
            originals = {}
            try:
                for rel, old, new in edits:
                    path = tree / rel
                    current = path.read_text()
                    if current.count(old) != 1:
                        raise RuntimeError(f"break anchor moved: {label}: {rel}: {old[:80]!r} (found {current.count(old)})")
                    originals.setdefault(rel, current)
                    path.write_text(current.replace(old, new))
                binary = build(tree, scratch)
                r = selftest(binary, work, suite)
                failed = failed_lines(r.stdout)
                caught = r.returncode != 0 and any(l.startswith(f"✖ {prefix}") for l in failed)
                print(("✔" if caught else "✖") + f" {label}: '{prefix}' fails"
                      + (f" ({len(failed)} failing check(s))" if failed else ""), flush=True)
                failures += 0 if caught else 1
                executed += 1
                if not caught and args.verbose:
                    print((r.stdout + r.stderr)[-6000:])
            finally:
                for rel, text in originals.items():
                    (tree / rel).write_text(text)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(f"\n{executed - failures}/{executed} deliberate breaks caught" + (f"; {len(skipped)} not judged on this platform" if skipped else ""))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
