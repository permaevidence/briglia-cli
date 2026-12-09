#!/usr/bin/env python3
"""Deliberate breaks for voice, images and OCR through OpenRouter on every
lane (0.2.76, follow-up 19).

Same method as gpt62_models_break_test.py: copy the tree to a scratch
directory, build once (positive controls: every selftest a break is judged
by passes on the unmodified copy), then apply one mutation at a time,
rebuild incrementally and require the NAMED check (a label prefix) to be
reported as failed (✖). The repository is never modified.

Every binary this script runs is a hard link under a private process name
beside the built one (never `briglia`): on macOS the preferences domain
follows the executable name.

The menu page's breaks (M20 on) need no build: each is judged by
scripts/menu_browser_test.py on the scratch copy, run with a Python that
has Playwright (--browser-python, or BRIGLIA_PLAYWRIGHT_PYTHON). It drives
a scripted fake server; no Briglia binary runs.

Usage: python3 scripts/media_routing_break_test.py [--keep-build DIR] [--only M1,M2] [--browser-python PY] [--verbose] [--dry-anchors]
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
MENUDIR = "TelegramConcierge/CLI/Menu/"
MENUJS = "TelegramConcierge/Resources/QuickSetup/menu.js"
PAGE_TEST = "scripts/menu_browser_test.py"
LINK_NAME = "briglia-media-break"

MEDIA = ["__media-routing-selftest"]
MENU = ["__menu-selftest"]
CONTROLS = [MEDIA, MENU]
BROWSER = ["menu-page"]     # judged by the browser test, not a selftest
CANCEL_OLD = "onclick: function () { cancelEdit(st); } }, [T('Cancel', 'Annulla')]));"
CANCEL_NEW = "onclick: function () { st.editing = false; render(); } }, [T('Cancel', 'Annulla')]));"

# (id label, failing check prefix, [(file, old, new), ...], selftest args)
BREAKS = [
    ("M1 voice follows only the OpenRouter main provider again", "matrix: on every lane", [(S + "MediaRouting.swift",
        "        if servesMedia(stored: stored) { return .openRouter(key: openRouterKey(stored: stored)) }",
        "        if followsOpenRouter(stored: stored) { return .openRouter(key: openRouterKey(stored: stored)) }")], MEDIA),
    ("M2 images follow only the OpenRouter main provider again", "schema: an OpenRouter key on any lane gives the OpenRouter lane's schemas", [(S + "MediaRouting.swift",
        "        if servesMedia(stored: stored) { return .openRouter }",
        "        if followsOpenRouter(stored: stored) { return .openRouter }")], MEDIA),
    ("M3 the OCR follow reads the main provider again", "ocr: on another lane a keyless 'openai' choice follows the saved OpenRouter key", [(S + "MediaRouting.swift",
        "        openAIKey.isEmpty && servesMedia(stored: stored)",
        "        openAIKey.isEmpty && followsOpenRouter(stored: stored)")], MEDIA),
    ("M4 the status word drops OpenRouter off its lane", "rule: status wording", [(S + "MediaRouting.swift",
        '        case .openRouter: return "openrouter"',
        '        case .openRouter: return followsOpenRouter(stored: stored) ? "openrouter" : nil')], MEDIA),
    ("M5 setup-api's openai_key_optional follows the main provider again", "setup-api: on ChatGPT an OpenRouter key makes the OpenAI key optional", [(CLI + "SetupAPICommand.swift",
        '"openai_key_optional": MediaRouting.servesMedia(stored: mediaSnapshot)]',
        '"openai_key_optional": MediaRouting.followsOpenRouter(stored: mediaSnapshot)]')], MEDIA),
    ("M6 doctor needs the OpenAI key off the OpenRouter lane again", "doctor: the OpenAI key is optional on ChatGPT", [(CLI + "DoctorCommand.swift",
        "        return .optional\n    }",
        "        return MediaRouting.followsOpenRouter(stored: stored) ? .optional : .needed\n    }")], MEDIA),
    ("M7 doctor's page-key check reads only the voice slot", "doctor: needed where pages are read with OpenAI", [(CLI + "DoctorCommand.swift",
        "        if pageReading == .openai { return MediaRouting.openAIKey(stored: stored).isEmpty ? .needed : .present }",
        "        if pageReading == .openai { return .needed }")], MEDIA),
    ("M8 the menu's media route follows only the OpenRouter lane again", "or-media (0.2.76): voice & images then show as done via OpenRouter on ChatGPT", [(MENUDIR + "MenuWorkflow.swift",
        '        snapshot.openAIMasked == nil && snapshot.orStore[KeychainHelper.openRouterApiKeyKey] == "set"',
        '        snapshot.openAIMasked == nil && activeLane == .openrouter')], MENU),
    ("M9 an OpenRouter key completes a required OpenAI row", "or-media (0.2.76): on OpenCode Go an OpenRouter key does not complete the required OpenAI row", [(MENUDIR + "MenuWorkflow.swift",
        "    var openAIRowDone: Bool { openAIKeySaved || (!openAIRequired && mediaViaOpenRouter) }",
        "    var openAIRowDone: Bool { openAIKeySaved || mediaViaOpenRouter }")], MENU),
    ("M10 the wizard's step 2 stays mandatory on ChatGPT", "wizard: step 2 is optional on ChatGPT", [(CLI + "SetupWizard.swift",
        "        if WebSearchBackend.followsSubscription(stored: stored) {",
        "        if false, WebSearchBackend.followsSubscription(stored: stored) {")], MEDIA),
    ("M11 the wizard skips step 2 wherever pages are not read with OpenAI", "wizard: step 2 stays mandatory on a server or OpenCode Go", [(CLI + "SetupWizard.swift",
        "        if WebSearchBackend.followsSubscription(stored: stored) {",
        "        if WebSearchBackend.selection(stored: stored).backend != .openai {")], MEDIA),
    ("M12 an OpenRouter key wins over an OpenAI voice key", "schema: with an OpenAI key, on every lane, an OpenRouter key changes no byte", [(S + "MediaRouting.swift",
        "        let openAI = trimmed(stored[KeychainHelper.openAITranscriptionApiKeyKey])\n        if !openAI.isEmpty { return .openAI(key: openAI) }\n        if servesMedia(stored: stored) { return .openRouter(key: openRouterKey(stored: stored)) }",
        "        let openAI = trimmed(stored[KeychainHelper.openAITranscriptionApiKeyKey])\n        if servesMedia(stored: stored) { return .openRouter(key: openRouterKey(stored: stored)) }\n        if !openAI.isEmpty { return .openAI(key: openAI) }")], MEDIA),
    ("M13 the Gemini error loses its Google-key advice", "image tool: an OpenAI image key with Gemini selected and no Google key keeps the Gemini error", [(S + "ToolExecutor.swift",
        "                    return ToolResultMessage(toolCallId: call.id, content: openAIImageKeySaved\n",
        "                    return ToolResultMessage(toolCallId: call.id, content: false\n")], MEDIA),
    ("M14 the route snapshot reads OCR's key from two slots again", "slots: the route snapshot reads the image-only key for OCR", [(S + "Settings/RouteSnapshot.swift",
        "+ String(MediaRouting.ocrFollowsOpenRouter(stored: stored, openAIKey: MediaRouting.openAIKey(stored: stored)))",
        "+ String(MediaRouting.ocrFollowsOpenRouter(stored: stored, openAIKey: (stored[KeychainHelper.webSearchOpenAIApiKeyKey] ?? stored[KeychainHelper.openAITranscriptionApiKeyKey] ?? \"\").trimmingCharacters(in: .whitespacesAndNewlines)))")], MEDIA),
    ("M15 the removal reply claims images go through OpenRouter when Gemini keeps them", "or-media (0.2.76): with images on Gemini the removal reply names voice only", [(MENUDIR + "MenuWorkflow.swift",
        "            if mediaViaOpenRouter, snapshot.imageVia != .openRouter {",
        "            if false, mediaViaOpenRouter, snapshot.imageVia != .openRouter {")], MENU),
    ("M16 a lane opened from Voice & images is activated when nothing runs yet", "or-media (0.2.76): saving it with nothing in use does not switch", [(MENUDIR + "MenuWorkflow.swift",
        "        isActive || (nothingActive && activationBlocked(lane) == nil && !(plannedForMedia && plannedLane == lane))",
        "        isActive || (nothingActive && activationBlocked(lane) == nil)")], MENU),
    ("M17 doctor groups OpenAI voice and Gemini images under \"via OpenAI\"", "doctor: OpenAI voice with images on Gemini is a split line", [(CLI + "DoctorCommand.swift",
        '        if voice == "openai", image == .openAI, imageServed {',
        '        if voice == "openai", image != .openRouter, imageServed {')], MEDIA),
    ("M18 a whitespace-only voice slot reads as an OpenAI key in doctor", "doctor and wizard: a whitespace-only voice slot is no OpenAI key", [(CLI + "DoctorCommand.swift",
        '        if !(stored[KeychainHelper.openAITranscriptionApiKeyKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .present }',
        '        if !(stored[KeychainHelper.openAITranscriptionApiKeyKey] ?? "").isEmpty { return .present }')], MEDIA),
    ("M19 the wizard claims OpenRouter images when Gemini keeps them", "wizard: the ChatGPT texts name each route", [(CLI + "SetupWizard.swift",
        '        case .gemini?: image = "image generation: Gemini, with your Google key"',
        '        case .gemini?: image = "image generation: GPT Image 2.5 via OpenRouter"')], MEDIA),
    # The menu page (Codex rounds 1 and 2).
    ("M20 a fresh setup's Voice & images step shows the new OpenRouter text again", "fresh (fallback OpenRouter): the Voice & images step is v0.2.75's", [(MENUJS,
        "steps: null, placeholder: 'sk-…' } : (viaOR() || (S.ai && S.ai.active === 'openrouter')) ? { title:",
        "steps: null, placeholder: 'sk-…' } : (viaOR() || orMain()) ? { title:")], BROWSER),
    ("M21 a fresh OpenRouter lane loses v0.2.75's OpenRouter text", "fresh (fallback OpenRouter): the Voice & images step is v0.2.75's", [(MENUJS,
        " : orLane() ? { title: T('Voice messages & images', 'Messaggi vocali e immagini'),\n      lead: T('Covered by your OpenRouter key: Briglia reads",
        " : false ? { title: T('Voice messages & images', 'Messaggi vocali e immagini'),\n      lead: T('Covered by your OpenRouter key: Briglia reads")], BROWSER),
    ("M22 the OpenRouter editor's Cancel only closes the form", "cancel: a provider key typed and cancelled before its check is never sent", [(MENUJS,
        CANCEL_OLD + "\n    out.push(switchRow());", CANCEL_NEW + "\n    out.push(switchRow());")], BROWSER),
    ("M23 the OpenCode Go editor's Cancel only closes the form", "cancel: an OpenCode Go key typed and cancelled is never sent", [(MENUJS,
        CANCEL_OLD + "\n    out.push(openAIInline('opencode'));", CANCEL_NEW + "\n    out.push(openAIInline('opencode'));")], BROWSER),
    ("M24 the Telegram token's Cancel only closes the form", "cancel: a bot token typed and cancelled is never sent", [(MENUJS,
        CANCEL_OLD + "\n    out.push(navButtons('telegram'));", CANCEL_NEW + "\n    out.push(navButtons('telegram'));")], BROWSER),
    ("M25 the lead names voice from the lane instead of the route", "routes: with an OpenAI key saved, the OpenRouter lead names only reading web pages", [(MENUJS,
        "    if (viaOR()) { en.push('understands voice messages');",
        "    if (viaOR() || orMain()) { en.push('understands voice messages');")], BROWSER),
    ("M26 Add an OpenRouter key keeps another lane's editor open", "media: the OpenRouter key added from Voice & images goes to OpenRouter", [(MENUJS,
        "          edit = { lane: 'openrouter', id: null };\n", "")], BROWSER),
    ("M27 the media action no longer says it opens the lane for media", "media: the lane is opened as a media entry", [(MENUJS,
        "act('lane', { lane: 'openrouter', purpose: 'media' })", "act('lane', { lane: 'openrouter' })")], BROWSER),
    ("M28 the OpenAI form's Cancel only closes the form", "Cancel drops a typed key and its pending check: nothing is saved", [(MENUJS,
        CANCEL_OLD + "\n    out.push(navButtons(id));", CANCEL_NEW + "\n    out.push(navButtons(id));")], BROWSER),
    ("M29 a paste's delayed check ignores Cancel", "Cancel right after a paste sends nothing", [(MENUJS,
        "      setTimeout(function () { if ((st.gen || 0) !== gen) return; st.value = input.value; submit(); }, 60);",
        "      setTimeout(function () { st.value = input.value; submit(); }, 60);")], BROWSER),
    ("M30 Cancel shows while a key is being checked", "race: no Cancel while a key is being checked", [(MENUJS,
        "    if (st.editing && !st.checking && (masked || k.keyless ||", "    if (st.editing && (masked || k.keyless ||")], BROWSER),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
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
        return run([str(private_link(binary)), *args], workdir, timeout=1800, env=env)
    finally:
        purge_prefs()


def page_test(tree, python):
    """The menu page's browser test on the scratch copy (a fake server; no Briglia binary)."""
    return run([python, str(tree / PAGE_TEST)], tree, timeout=1800)


def check_anchors():
    bad = 0
    for label, _, edits, _ in BREAKS:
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep-build")
    ap.add_argument("--only")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--dry-anchors", action="store_true")
    ap.add_argument("--browser-python", default=os.environ.get("BRIGLIA_PLAYWRIGHT_PYTHON"),
                    help="a Python with Playwright, for the menu page's breaks (M20 on)")
    args = ap.parse_args()
    if args.dry_anchors:
        return check_anchors()
    selected = [b for b in BREAKS if not args.only or b[0].split()[0] in args.only.split(",")]
    swift = [b for b in selected if b[3] != BROWSER]
    page = [b for b in selected if b[3] == BROWSER]
    if page and not args.browser_python:
        print("✖ the menu page's breaks (M20 on) need --browser-python or BRIGLIA_PLAYWRIGHT_PYTHON: a Python with Playwright")
        return 2
    work = Path(tempfile.mkdtemp(prefix="briglia-mediabreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")   # Package.swift's second target
    (tree / "scripts").mkdir()
    shutil.copy2(ROOT / PAGE_TEST, tree / PAGE_TEST)
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        if swift:
            binary = build(tree, scratch)
            for control in CONTROLS:
                r = selftest(binary, work, control)
                ok = r.returncode == 0
                print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {' '.join(control[:1] + control[3:])}", flush=True)
                if not ok:
                    print((r.stdout + r.stderr)[-3000:])
                    return 1
        if page:
            r = page_test(tree, args.browser_python)
            ok = r.returncode == 0
            print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {PAGE_TEST}", flush=True)
            if not ok:
                print((r.stdout + r.stderr)[-3000:])
                return 1
        for label, prefix, edits, suite in selected:
            originals = {}
            try:
                for rel, old, new in edits:
                    path = tree / rel
                    current = path.read_text()
                    if current.count(old) != 1:
                        raise RuntimeError(f"break anchor moved: {label}: {rel}: {old[:80]!r} (found {current.count(old)})")
                    originals.setdefault(rel, current)
                    path.write_text(current.replace(old, new))
                if suite == BROWSER:
                    r = page_test(tree, args.browser_python)
                else:
                    binary = build(tree, scratch)
                    r = selftest(binary, work, suite)
                failed = [l for l in r.stdout.splitlines() if l.startswith("✖")]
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
    print(f"\n{executed - failures}/{executed} deliberate breaks caught")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
