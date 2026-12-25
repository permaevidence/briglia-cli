"""Nothing a person said or received may be printed.

A log can outlive the assistant and a wipe: the system's journal and the Mac
app's own log aren't Briglia's to clear. So a line says how long a text was,
what kind of file it was, or a short reason (LogText), never the text itself.
Runs with private_storage_scan.py; alone: python3 scripts/private_log_scan.py
"""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
FOLDERS = ("TelegramConcierge/Services", "TelegramConcierge/Models", "TelegramConcierge/Utilities", "BrigliaLink/Sources")
CALL = re.compile(r"(?<![\w.])(?:print|debugPrint|dump|NSLog|webLog|bgPruneLog)\(|standard(?:Error|Output)\.write\(")
# Values with these names hold what somebody wrote, said, sent or received, a
# model's answer, a page, or the name of a file.
PRIVATE = re.compile(
    r"\b(?:transcription|\w*[cC]ontent|forwardSource|descriptions?|caption|query|q|title|subject|sender|snippet|prompt|question"
    r"|answer|rawResponse|\w*(?<!con)[tT]ext|message|detail|filename|originalName|displayName|lastPathComponent|filePath"
    r"|shortcutName|patternSource|target|normalizedURL|url)\b(?!\()")
# Reviewed: these hold none of it.
S = "TelegramConcierge/Services/"
ALLOWED = {
    (S + "CodexPatch/GPTEditing.swift", "text"): "two fixed notices about apply_patch",
    (S + "ConversationManager+BackgroundPrune.swift", 'detail.isEmpty ? "" : " — " + detail'): "every caller is looked at (bgPruneLog)",
    (S + "ConversationManager+Channels.swift", "message"): "which other assistant uses the bot or the inbox",
    (S + "ConversationManager+ControlCommands.swift", "commandText"): "the command behind a button of a menu",
    (S + "ConversationManager+ControlCommands.swift", "message.messageId"): "a number",
    (S + "ConversationManager+Inbound.swift", "errText"): "why Telegram could not be reached",
    (S + "ConversationManager+SettingsWriter.swift", 'r.message.map { " — \\($0)" } ?? ""'): "what became of a setting",
    (S + "ConversationManager+SetupMode.swift", "SetupModeText.startupLine"): "a fixed text",
    (S + "ConversationManager+UpgradeExecution.swift", 'Data(("" + message + "").utf8)'): "a fixed text",
    (S + "FireOutbox.swift", "fileURL.lastPathComponent"): "a file of Briglia's own",
    (S + "FireOutbox.swift", "dest.lastPathComponent"): "a file of Briglia's own",
    (S + "ResponsesUsage.swift", "parked.lastPathComponent"): "a file of Briglia's own",
    (S + "SubagentSessionRegistry.swift", "url.lastPathComponent"): "a file of Briglia's own",
    (S + "ReminderService.swift", 'recurrence != nil ? " (recurring: \\(recurrence!.description))" : ""'): "daily, weekly or monthly",
    (S + "SIWC/SIWCPlanState.swift", '(error as? SIWCError)?.message ?? "\\(error)"'): "why a file could not be saved",
    (S + "SessionAffinity.swift", "text"): "fixed warnings",
    (S + "UserAgentLoader.swift", "url.path"): "a settings file with the instructions for a helper",
    (S + "UserAgentLoader.swift", "url.lastPathComponent"): "a settings file with the instructions for a helper",
    (S + "WebOrchestrator+Helpers.swift", "message"): "webLog itself; its callers are looked at",
    ("TelegramConcierge/Models/ToolModels+GPT.swift", None): "example code inside a text for the model",
}


def end(source, i):
    """The position of the parenthesis that closes the one before `i`."""
    depth = 1
    while i < len(source):
        c = source[i]
        if c == '"':
            quote = '"""' if source.startswith('"""', i) else '"'
            i += len(quote)
            while not source.startswith(quote, i):
                if source.startswith("\\(", i):
                    i = end(source, i + 2)
                elif source[i] == "\\":
                    i += 1
                i += 1
            i += len(quote)
            continue
        depth += (c == "(") - (c == ")")
        if depth == 0:
            return i
        i += 1
    return i


def values(argument):
    """What a printed line contains besides its fixed text."""
    found, i = [], 0
    if not argument.lstrip().startswith('"'):
        found.append(re.sub(r'"(?:[^"\\]|\\.)*"', '""', argument))
    while (i := argument.find("\\(", i)) >= 0:
        stop = end(argument, i + 2)
        found.append(argument[i + 2:stop])
        i = stop
    return found


def problems(source):
    for call in CALL.finditer(source):
        start = source.rfind("\n", 0, call.start()) + 1
        before = source[start:call.start()]
        if before.lstrip().startswith("//") or before.endswith("func "):
            continue
        for value in values(source[call.end():end(source, call.end())]):
            bare = value
            while (at := bare.find("LogText.")) >= 0:
                bare = bare[:at] + bare[end(bare, bare.index("(", at) + 1) + 1:]
            bare = re.sub(r"[\w.!?\[\]]+\.(?:count|isEmpty)\b", "", bare)
            if PRIVATE.search(bare):
                yield source.count("\n", 0, call.start()) + 1, " ".join(value.split())


def check(source, name=""):
    return [(line, value) for line, value in problems(source)
            if (name, value) not in ALLOWED and (name, None) not in ALLOWED]


# Lines that were in a released version. The check has to find each of them.
OLD = (
    r'print("[ConversationManager] Transcribed voice: \(transcription)")',
    r'print("[ConversationManager] User replied to: \(replyContent.prefix(100))")',
    r'print("[FileDescriptionService] Saved description for \(filename): \(description.prefix(50))...")',
    r'print("[CalendarService] Added event \'\(title)\' for \(datetime)")',
    r'print("[OpenRouterService] HTTP \(failure.statusCode) error. Raw response: \(failure.message)")',
    r'webLog("[WebPipeline] parallel ok results=\(hits.count) query=\"\(q)\"")',
    "print(replyContent)",
)


def report():
    count = 0
    for folder in FOLDERS:
        for path in sorted((ROOT / folder).rglob("*.swift")):
            if "Selftest" in path.name:
                continue
            name = path.relative_to(ROOT).as_posix()
            for line, value in check(path.read_text(encoding="utf-8"), name):
                print(f"PRIVATE-LOG  {name}:{line}  {value[:120]}")
                count += 1
    for line in OLD:
        if not check(line):
            print(f"PRIVATE-LOG  missed: {line}")
            count += 1
    return count


if __name__ == "__main__":
    found = report()
    print(f"private log scan: {found} problem(s)")
    sys.exit(1 if found else 0)
