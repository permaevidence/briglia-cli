#!/usr/bin/env python3
"""Deliberate breaks for the inbound adapter (phone channel stage S1, commit 2).

Same method as siwc_break_test.py: copy the tree to a scratch directory,
build once (positive control: `__inbound-adapter-selftest` passes), then
apply one mutation at a time, rebuild incrementally and require the NAMED
check (a label prefix) to be reported failed (✖), not just a non-zero exit.
Each entry names the selftest that must catch it: the new battery, or an
existing one (`__telegram-audio-selftest`, `__siwc-selftest`) where the
behaviour was already pinned before S1. The repository is never modified;
every selftest runs offline with temporary XDG roots.

Usage: python3 scripts/inbound_adapter_break_test.py [--keep-build DIR] [--only B1,B2] [--check-anchors]

B39-B47 cover the correction after Codex S1 round 1: a write that fails after
it replaced the file, the read-back that decides the outcome, and the
stored-copy check for items under the carrier rule.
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
CORE = S + "ConversationManager+Inbound.swift"
TG = S + "ConversationManager+TelegramInbound.swift"
SIWC = S + "ConversationManager+SIWC.swift"
ITEM = S + "InboundAdapter.swift"
NEW = "__inbound-adapter-selftest"

IDLE_ON = """            if item.requireSavedCarrier {
                messages.removeAll { $0.id == userMessage.id }
                if userMessage.submission != nil { return failedSubmission(userMessage) }
                saveConversation()
                transport.notDurablyAccepted()
"""
IDLE_OFF = """            transport.notDurablyAccepted()
        }

        statusMessage = "Generating response..."
"""
BUSY_ON = """                if item.requireSavedCarrier {
                    pendingMidTurnMessages.removeAll { $0.id == userMessage.id }
                    if userMessage.submission != nil { return failedSubmission(userMessage) }
                    persistPendingMidTurnQueue()
                    transport.notDurablyAccepted()
"""
BUSY_OFF = """                transport.notDurablyAccepted()
            }
            DebugTelemetry.log(
"""
HOLD_FAILED = "                return item.requireSavedCarrier ? outcomeAfterFailedQueueWrite(of: userMessage) : .saveUncertain\n"
STORED_GUARD = """        if item.requireSavedCarrier,
           pendingMidTurnMessages.contains(where: { $0.id == userMessage.id })
            || (historyLoadFailure == nil && messages.contains(where: { $0.id == userMessage.id })) {
"""

# (label, failing check label prefix, file, old, new, selftest, group)
BREAKS = [
    # --- the carrier rule ON (new behaviour of the core)
    ("B1 rule on, idle: a failed save starts the turn anyway", "IC3b", CORE,
     IDLE_ON, IDLE_ON.replace("if item.requireSavedCarrier {", "if false {"), NEW, "core"),
    ("B2 rule on, idle: the unsaved item is left in history", "IC3c", CORE,
     IDLE_ON, IDLE_ON.replace("                messages.removeAll { $0.id == userMessage.id }\n", ""), NEW, "core"),
    ("B3 rule on, busy: a failed queue write still queues the item", "IC7a", CORE,
     BUSY_ON, BUSY_ON.replace("if item.requireSavedCarrier {", "if false {"), NEW, "core"),
    ("B4 rule on, busy: the unsaved item is left in the queue", "IC7b", CORE,
     BUSY_ON, BUSY_ON.replace("                    pendingMidTurnMessages.removeAll { $0.id == userMessage.id }\n", ""), NEW, "core"),
    ("B5 rule on, idle: the transport is not told", "IC3a", CORE,
     IDLE_ON, IDLE_ON.replace("                transport.notDurablyAccepted()\n", ""), NEW, "core"),
    # --- the carrier rule OFF is Telegram's contract and must not change
    ("B6 rule off, idle: a failed save no longer starts the turn (Telegram would change)", "IT3b", CORE,
     IDLE_ON, IDLE_ON.replace("if item.requireSavedCarrier {", "if true {"), NEW, "telegram"),
    ("B7 rule off, busy: a failed queue write drops the message (Telegram would change)", "IT4b", CORE,
     BUSY_ON, BUSY_ON.replace("if item.requireSavedCarrier {", "if true {"), NEW, "telegram"),
    ("B8 idle: a failed save no longer blocks the update confirmation", "IT3a", CORE,
     IDLE_OFF, IDLE_OFF.replace("            transport.notDurablyAccepted()\n", ""), NEW, "telegram"),
    ("B9 busy: a failed queue write no longer blocks the update confirmation", "IT4a", CORE,
     BUSY_OFF, BUSY_OFF.replace("                transport.notDurablyAccepted()\n", ""), NEW, "telegram"),
    ("B10 a failed hold no longer blocks the update confirmation", "IT6", CORE,
     "            guard holdInboundWhileHistoryUnreadable(userMessage) else {\n                transport.notDurablyAccepted()\n",
     "            guard holdInboundWhileHistoryUnreadable(userMessage) else {\n", NEW, "telegram"),
    ("B11 an unreadable held file no longer blocks the update confirmation", "IT7a", CORE,
     "        if heldQueueFileProblem != nil {\n            transport.notDurablyAccepted()\n",
     "        if heldQueueFileProblem != nil {\n", NEW, "telegram"),
    # --- the callback points
    ("B12 the queued callback is not called (no 👀)", "IT2a", CORE,
     "            transport.queuedForRunningTurn(userMessage)\n", "", NEW, "telegram"),
    ("B13 the held callback is not called (no hold notice)", "IT5a", CORE,
     "        case .heldUntilHistoryLoads: await transport.heldUntilHistoryLoads(item.message)\n", "", NEW, "telegram"),
    ("B14 the refusal callback is not called (no refusal notice)", "IT7a", CORE,
     "        case .refused(.heldQueueUnreadable): await transport.refusedHeldQueueUnreadable()\n", "", NEW, "telegram"),
    ("B15 the queued callback is also called for a held message", "IC8a", CORE,
     "        case .heldUntilHistoryLoads: await transport.heldUntilHistoryLoads(item.message)\n",
     "        case .heldUntilHistoryLoads:\n            await transport.heldUntilHistoryLoads(item.message)\n            transport.queuedForRunningTurn(item.message)\n", NEW, "core"),
    # --- the outcomes
    ("B16 idle: 'saved' is reported although the save failed", "IC2a", CORE,
     "        return .startedTurn(saved: saved)", "        return .startedTurn(saved: true)", NEW, "core"),
    ("B17 busy: 'saved' is reported although the queue write failed", "IC6a", CORE,
     "            return .queuedForRunningTurn(saved: persisted)", "            return .queuedForRunningTurn(saved: true)", NEW, "core"),
    ("B18 a held message is reported as queued", "IC8a", CORE,
     "            return .heldUntilHistoryLoads\n", "            return .queuedForRunningTurn(saved: true)\n", NEW, "core"),
    ("B19 a refusal is reported as not saved", "IC9b", CORE,
     "            return .refused(.heldQueueUnreadable)", "            return .notSaved", NEW, "core"),
    # --- Telegram's callbacks
    ("B20 Telegram: the durability flag is not set", "IT3a", TG,
     "            notDurablyAccepted: { [self] in\n                inboundDurabilityFailure = true\n            },",
     "            notDurablyAccepted: { [self] in\n                _ = inboundDurabilityFailure\n            },", NEW, "telegram"),
    ("B21 Telegram: the 👀 goes to messages that are not user text", "IT2c", TG,
     "            queuedForRunningTurn: { [self] userMessage in\n                if userMessage.kind == .userText, let telegramMessageId,",
     "            queuedForRunningTurn: { [self] userMessage in\n                if let telegramMessageId,", NEW, "telegram"),
    ("B22 Telegram: the hold notice is repeated for every message", "IT5b", TG,
     "                    historyHoldNoticeSent = true\n", "", NEW, "telegram"),
    ("B23 Telegram: the first held message gets a 👀 instead of the notice", "IT5a", TG,
     "                if !historyHoldNoticeSent {\n                    historyHoldNoticeSent = true\n                    try? await sendText(Self.historyHoldNotice)\n                } else if",
     "                if false {\n                    historyHoldNoticeSent = true\n                    try? await sendText(Self.historyHoldNotice)\n                } else if", NEW, "telegram"),
    ("B24 Telegram: the refusal notice is repeated for every message", "IT7b", TG,
     "                    heldQueueRefusalNoticeSent = true\n", "", NEW, "telegram"),
    ("B25 Telegram: the item has no origin", "IT1a", TG,
     "            origin: telegramAddress\n        )", "            origin: nil\n        )", NEW, "telegram"),
    ("B26 Telegram: the Telegram message id is not passed on (no 👀)", "IT2a", TG,
     "via: telegramInboundTransport(messageId: telegramMessage.messageId))", "via: telegramInboundTransport(messageId: nil))", NEW, "telegram"),
    # --- the normalized item
    ("B27 item: image and document names are swapped", "IA2", ITEM,
     "            imageFileNames: images.map { $0.fileName },\n            documentFileNames: documents.map { $0.fileName },",
     "            imageFileNames: documents.map { $0.fileName },\n            documentFileNames: images.map { $0.fileName },", NEW, "item"),
    ("B28 item: referenced document sizes are dropped", "IA3", ITEM,
     "            referencedDocumentFileSizes: referencedDocuments.map { $0.fileSize },\n", "", NEW, "item"),
    ("B29 item: the origin is not carried", "IA4", ITEM,
     "            originChannel: origin\n", "            originChannel: nil\n", NEW, "item"),
    ("B30 item: a built message loses the carrier rule", "IA6", ITEM,
     "        self.message = message\n        self.requireSavedCarrier = requireSavedCarrier",
     "        self.message = message\n        self.requireSavedCarrier = false", NEW, "item"),
    # --- voice
    ("B31 voice core: sends the notice itself (Telegram would send it twice)", "IV1b", CORE,
     "                statusMessage = \"No voice transcription key\"\n                return .failed(",
     "                statusMessage = \"No voice transcription key\"\n                try? await sendText(\"⚠️ sent by the core\")\n                return .failed(", NEW, "voice"),
    ("B32 voice, Telegram: the failure notice is not sent", "V2", TG,
     "                case .failed(let notice):\n                    try? await sendText(notice)\n",
     "                case .failed(let notice):\n                    _ = notice\n", "__telegram-audio-selftest", "voice"),
    ("B33 voice core: a provider failure is reported as an empty transcription", "IV3", CORE,
     "                transcription = nil\n                transcriptionFailureReason = error.localizedDescription",
     "                transcription = \"\"\n                transcriptionFailureReason = error.localizedDescription", NEW, "voice"),
    ("B34 voice, Telegram: the transcript is not used as the message", "V1", TG,
     "                case .transcribed(let transcription):\n                    triggerText = transcription\n",
     "                case .transcribed(let transcription):\n                    triggerText = \"\"\n", "__telegram-audio-selftest", "voice"),
    # --- sign-in paste
    ("B35 sign-in: a finished sign-in is not recognized (an extra reply is sent)", "telegram: the right paste signs in; one result message", SIWC,
     "        return SignInPasteOutcome(reply: result.reply, reportedBySignIn: result.reportedByFinish)",
     "        return SignInPasteOutcome(reply: result.reply, reportedBySignIn: false)", "__siwc-selftest", "d-telegram"),
    ("B36 sign-in, Telegram: the pasted message is not deleted", "IS2", SIWC,
     "        let taken = await takeSignInPaste(text)\n        Task { [telegramService] in try? await telegramService.deleteMessage(chatId: chatId, messageId: messageId) }\n",
     "        let taken = await takeSignInPaste(text)\n", NEW, "signin"),
    ("B37 sign-in, Telegram: the reply is not sent", "IS2", SIWC,
     "        try? await telegramService.sendMessageNoPreview(chatId: chatId, text: taken.reply)\n", "", NEW, "signin"),
    ("B38 sign-in core: every paste is reported as taken by a sign-in (no reply)", "IS1a", SIWC,
     "        return SignInPasteOutcome(reply: result.reply, reportedBySignIn: result.reportedByFinish)",
     "        return SignInPasteOutcome(reply: result.reply, reportedBySignIn: true)", NEW, "signin"),
    # --- a write that fails after it replaced the file (Codex S1 round 1)
    ("B39 rule on, idle: the rejected item is not taken back out of the file", "IU1a", CORE,
     IDLE_ON, IDLE_ON.replace("                saveConversation()\n", ""), NEW, "uncertain"),
    ("B40 rule on, busy: the rejected item is not taken back out of the queue file", "IU5a", CORE,
     BUSY_ON, BUSY_ON.replace("                    persistPendingMidTurnQueue()\n", ""), NEW, "uncertain"),
    ("B41 a store file that cannot be read back is read as absent", "IU4", CORE,
     "              let stored = try? JSONDecoder().decode([Stored].self, from: data) else { return nil }",
     "              let stored = try? JSONDecoder().decode([Stored].self, from: data) else { return [] }", NEW, "uncertain"),
    ("B42 the outcome ignores what the file holds: always notSaved", "IU2a", CORE,
     "        return storedIds.contains(message.id) ? .saveUncertain : .notSaved",
     "        return .notSaved", NEW, "uncertain"),
    ("B43 rule on, failed hold: notSaved without reading the queue file back", "IU8a", CORE,
     HOLD_FAILED, "                return .notSaved\n", NEW, "uncertain"),
    ("B44 rule on, failed hold: always uncertain, the queue file is never read back", "IC8c rule on", CORE,
     HOLD_FAILED, "                return .saveUncertain\n", NEW, "core"),
    ("B45 rule on: an item a store already holds is taken a second time", "IU7c", CORE,
     STORED_GUARD, STORED_GUARD.replace("if item.requireSavedCarrier,", "if false,"), NEW, "uncertain"),
    ("B46 rule on: only the queue is checked for a stored copy, not history", "IU3c", CORE,
     STORED_GUARD, STORED_GUARD.replace("(historyLoadFailure == nil && messages.contains(where: { $0.id == userMessage.id }))", "false"), NEW, "uncertain"),
    ("B47 the stored-copy check also applies with the rule off (Telegram would change)", "IT2e", CORE,
     STORED_GUARD, STORED_GUARD.replace("if item.requireSavedCarrier,", "if true,"), NEW, "telegram"),
    # --- the log
    ("B48 log: the words of a voice message", "PL2", TG,
     "print(\"[ConversationManager] Transcribed voice (\\(LogText.size(transcription)))\")",
     "print(\"[ConversationManager] Transcribed voice: \\(transcription)\")", "__telegram-audio-selftest", "private-log"),
    ("B49 log: the message that is answered", "PL2", TG,
     "print(\"[ConversationManager] User replied to a message (\\(LogText.size(replyContent)))\")",
     "print(\"[ConversationManager] User replied to a message: \\(replyContent)\")", "__telegram-audio-selftest", "private-log"),
    ("B50 log: the description of a file", "PL2", S + "FileDescriptionService.swift",
     "        persist()\n        print(\"[FileDescriptionService] Saved a description for a \\(LogText.kind(filename)) (\\(LogText.size(description)))\")",
     "        persist()\n        print(\"[FileDescriptionService] Saved a description for \\(filename): \\(description)\")", "__telegram-audio-selftest", "private-log"),
    # --- the name of a stored document
    ("B51 a document keeps every character of the sender's extension", "DN1", TG,
     "            .filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }.prefix(16)", "            .prefix(16)", "__telegram-audio-selftest", "documents"),
    ("B52 a document that is replied to takes the sender's extension as it is", "DN4", TG,
     "let fileName = \"ref_\\(UUID().uuidString.prefix(8)).\\(Self.documentExtension(originalName))\"",
     "let fileName = \"ref_\\(UUID().uuidString.prefix(8)).\\(URL(fileURLWithPath: originalName).pathExtension)\"", "__telegram-audio-selftest", "documents"),
]


def run(cmd, cwd, timeout=None, env=None):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def build(tree, scratch):
    r = run(["swift", "build", "--build-system", "native", *LINUX_JOBS, "--scratch-path", str(scratch)], tree, timeout=3600)
    if r.returncode != 0:
        raise RuntimeError("build failed:\n" + (r.stdout + r.stderr)[-3000:])
    out = run(["swift", "build", "--build-system", "native", "--scratch-path", str(scratch), "--show-bin-path"], tree).stdout.strip()
    return Path(out) / "briglia"


def selftest(binary, workdir, command, group=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith("BRIGLIA_")}
    env["XDG_CONFIG_HOME"] = str(Path(workdir) / "outer-config")
    env["XDG_DATA_HOME"] = str(Path(workdir) / "outer-data")
    return run([str(binary), command] + (["--only", group] if group else []), workdir, timeout=900, env=env)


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
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--check-anchors", action="store_true")
    args = ap.parse_args()
    if args.check_anchors:
        bad = 0
        for label, _, rel, old, new, _, _ in BREAKS:
            n = (ROOT / rel).read_text().count(old)
            if n != 1 or old == new:
                bad += 1
                print(f"✖ {label}: anchor found {n} time(s)" + (" (no-op)" if old == new else ""))
        print(f"{len(BREAKS) - bad}/{len(BREAKS)} anchors unique")
        return 1 if bad else 0
    work = Path(tempfile.mkdtemp(prefix="briglia-inboundbreak-"))
    tree = work / "tree"
    tree.mkdir()
    for name in ("Package.swift", "Package.resolved"):
        shutil.copy2(ROOT / name, tree / name)
    shutil.copytree(ROOT / "TelegramConcierge", tree / "TelegramConcierge")
    shutil.copytree(ROOT / "BrigliaLink", tree / "BrigliaLink")
    scratch = Path(args.keep_build) if args.keep_build else work / "build"
    failures = executed = 0
    try:
        binary = build(tree, scratch)
        for command in sorted({b[5] for b in BREAKS}):
            groups = sorted({b[6] for b in BREAKS if b[5] == command})
            for group in groups:
                r = selftest(binary, work, command, group)
                ok = r.returncode == 0
                print(("✔" if ok else "✖") + f" positive control: the unmodified copy passes {command} --only {group}", flush=True)
                if not ok:
                    print((r.stdout + r.stderr)[-3000:])
                    return 1
        for label, check, rel, old, new, command, group in BREAKS:
            if args.only and label.split()[0] not in args.only.split(","):
                continue
            original = mutate(tree, rel, old, new)
            try:
                binary = build(tree, scratch)
                try:
                    r = selftest(binary, work, command, group)
                except subprocess.TimeoutExpired:
                    print(f"✖ {label}: the selftest hung (timeout)", flush=True)
                    failures += 1
                    executed += 1
                    continue
                out = r.stdout + r.stderr
                named = any(line.startswith("✖ " + check) for line in out.splitlines())
                executed += 1
                if r.returncode != 0 and named:
                    print(f"✔ caught: {label}  [{check}]", flush=True)
                else:
                    failures += 1
                    print(f"✖ NOT caught: {label}  [{check}] (exit {r.returncode}, named check failed: {named})", flush=True)
                    if args.verbose:
                        print(out[-2500:])
            except RuntimeError as e:
                failures += 1
                executed += 1
                print(f"✖ {label}: {str(e)[:1500]}", flush=True)
            finally:
                (tree / rel).write_text(original)
        print(f"\n{executed - failures}/{executed} deliberate breaks caught", flush=True)
        return 1 if failures else 0
    finally:
        if not args.keep_build:
            shutil.rmtree(work, ignore_errors=True)
        else:
            shutil.rmtree(tree, ignore_errors=True)


if __name__ == "__main__":
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import break_signals
    break_signals.install()   # a signal restores planted files and ends the build (follow-up 8)
    sys.exit(main())
