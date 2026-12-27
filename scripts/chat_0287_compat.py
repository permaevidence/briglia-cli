#!/usr/bin/env python3
"""Round-trip both chat files through the tagged Message encoder and decoder in an isolated build."""
from pathlib import Path
import shutil
import subprocess
import tempfile

import phone_channel_break_test as runner


def main():
    source = subprocess.check_output(
        ["git", "show", "v0.2.87:TelegramConcierge/Models/Message.swift"],
        cwd=runner.ROOT, text=True)
    # Share the unchanged nested models. Only the UI token calculations
    # refer to the current Message by type, so omit those computed properties.
    old = source[source.index("struct Message:"):source.index("// MARK: - Token display")]
    old += source[source.index("// MARK: - Initializers"):source.index("// Manual Equatable")]
    old = old.replace("struct Message: Identifiable, Codable, Equatable {", "private struct OldMessage: Codable {")
    old += "}\n"
    driver = r'''
extension SubmitTest {
    func roundTripOldChat() throws {
        let writer = JSONEncoder()
        writer.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let reader = JSONDecoder()
        for archived in [false, true] {
            let path = home.appendingPathComponent(archived ? "raw-part.json" : "conversation.json")
            let question = OldMessage(role: .user, content: "Where?", imageFileNames: ["sky.png"],
                                      imageFileSizes: [125], mediaPruned: archived,
                                      originChannel: archived ? nil : ConversationManager.appChannelAddress)
            let answer = OldMessage(role: .assistant, content: "Here", measuredTokens: archived ? nil : 12)
            let old = try writer.encode([question, answer])
            try old.write(to: path)
            var rows = try reader.decode([Message].self, from: Data(contentsOf: path))
            if archived { rows = rows.map(ConversationArchiveService.sanitizedForArchive) }
            try writer.encode(rows).write(to: path)
            try check(try Data(contentsOf: path) == old, "changed 0.2.87 bytes")
            rows[0].submission = .voice
            rows[1].sentFiles = [.init(name: "report", storedName: "report-2", size: 23,
                                       mimeType: "text/plain", caption: "attached")]
            var phone = Message(role: .user, content: "recording")
            phone.voice = true
            rows.append(phone)
            if archived { rows = rows.map(ConversationArchiveService.sanitizedForArchive) }
            let new = try writer.encode(rows)
            let saved = try reader.decode([Message].self, from: new)
            try check(saved[0].submission == .voice && saved[1].sentFiles?.first?.caption == "attached" &&
                      saved[2].voice == true, "missing new fields")
            try new.write(to: path)
            let decoded = try reader.decode([OldMessage].self, from: Data(contentsOf: path))
            try check(decoded.count == 3 && decoded.last?.id == phone.id, "old reader lost a row")
            try check(try writer.encode(Array(decoded.prefix(2))) == old, "old reader changed a known field")
        }
    }
}
'''
    with tempfile.TemporaryDirectory(prefix="chat-codec-") as workdir:
        work = Path(workdir)
        tree = work / "tree"
        tree.mkdir()
        for name in ("Package.swift", "Package.resolved"):
            shutil.copy2(runner.ROOT / name, tree / name)
        for name in ("TelegramConcierge", "BrigliaLink"):
            shutil.copytree(runner.ROOT / name, tree / name)
        cli = tree / "TelegramConcierge/CLI"
        (cli / "OldChatCodec.swift").write_text("import Foundation\n" + old + driver)
        test = cli / "PhoneChannelSelftest+ChatFiles.swift"
        hook = "    func fileWire(_ h: MidturnHarness) async throws {"
        text = test.read_text()
        if text.count(hook) != 1:
            raise RuntimeError("Missing chat codec test entry point")
        test.write_text(text.replace(hook, hook + "\n        try roundTripOldChat()"))
        try:
            binary = runner.private_binary(runner.build(tree, work / "build"), work)
            result = runner.selftest(binary, work, "manager-submit", "CH2")
            print(result.stdout + result.stderr)
            if result.returncode or "✔ CH2 wire-files" not in result.stdout:
                raise RuntimeError("Chat compatibility failed")
        finally:
            runner.forget_private_domain()


if __name__ == "__main__":
    main()
