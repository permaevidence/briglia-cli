import BrigliaLink
import Foundation

/// "Show more" under a cut answer: the cut itself is the one of
/// `/continue`, a button only asks for the part its own answer has left.
extension PhoneManagerLab {
    func sgShowMore(_ manager: ConversationManager, _ phone: TransportPhone, _ telegram: SVRecordingChannel) async {
        let whole = (0..<1_000).map { String(format: "%08d ", $0) }.joined()   // 9,000 characters, each place different
        let cut = manager.capAssistantMessageForHistoryAndTelegram(whole)
        let read = ConversationManager.cutAnswer(cut)
        log.check("SM1 a long answer is cut where it always was: 3,850 characters, then the notice with what is left",
                  cut == String(whole.prefix(3_850)) + "\n\n[MESSAGE TRUNCATED — 5150 more characters. Send /continue to receive the next part.]"
                    && read?.visible == String(whole.prefix(3_850)) && read?.left == 5_150 && read?.after == "",
                  "length \(cut.utf16.count) left \(read?.left ?? -1)")

        let shown = TelegramCommandMenu.continuation(for: cut)
        let button = shown?.keyboard.inlineKeyboard.first?.first
        let fallback = TelegramCommandMenu.continuation(for: PhoneDelivery.fallbackText(cut))
        log.check("SM2 Telegram shows the same text to the same last character and one button in place of the command, also for an answer no phone picked up",
                  shown?.text.hasPrefix(String(whole.prefix(3_850)) + "…\n\nAbout 5200 more characters.") == true
                    && shown?.text.contains("/continue") == false && (shown?.text.utf16.count ?? 9_999) <= 4_096
                    && button?.callbackData == "bm1:c:5150" && shown?.keyboard.inlineKeyboard.flatMap { $0 }.count == 1
                    && fallback?.keyboard.inlineKeyboard.first?.first?.callbackData == "bm1:c:5150"
                    && fallback?.text.hasSuffix(PhoneDelivery.fallbackMark) == true && (fallback?.text.utf16.count ?? 9_999) <= 4_096,
                  "\(shown?.text.suffix(160) ?? "none")")
        let plain = ["A short answer.", cut + " And a word after it.", "The notice says [MESSAGE TRUNCATED — 12 more characters].",
                     "x\n\n[MESSAGE TRUNCATED — 0 more characters. Send /continue to receive the next part.]"]
        log.check("SM3 every other text goes out without a button, unchanged",
                  plain.allSatisfy { TelegramCommandMenu.continuation(for: $0) == nil })
        let bad = ["bm1:c:", "bm1:c:0", "bm1:c:01", "bm1:c:-5", "bm1:c:5 1", "bm1:c:1234567890", "bm1:c:5150:1", "bm0:c:5150"]
        log.check("SM4 a button's payload is read back as `/continue` with its own number, and nothing else is",
                  TelegramCommandMenu.decode("bm1:c:5150") == .more(left: 5_150)
                    && TelegramCommandMenu.commandText(for: .more(left: 5_150)) == "/continue 5150"
                    && bad.allSatisfy { TelegramCommandMenu.decode($0) == nil })

        func parts() -> [String] { phone.reports.shown.map(\.text).filter { $0.hasPrefix("[…continued]\n") } }
        func saved() -> [String] { savedHistory().map(\.content).filter { $0.hasPrefix("[…continued]\n") } }
        let telegramBefore = telegram.delivered.count, partsBefore = parts().count, savedBefore = saved().count, asked = requests

        manager._testSetActiveRunPlaceholder(true)
        await sgCommand(phone, "sm5", "/continue 5150")
        let busy = await sgAwaitResult(phone, "sm5")
        manager._testSetActiveRunPlaceholder(false)
        log.check("SM5 while the assistant works the request is refused as busy and the rest is kept",
                  busy?.ok == false && busy?.code == "busy" && manager.pendingContinuationText?.utf16.count == 5_150
                    && parts().count == partsBefore, "\(String(describing: busy))")

        await sgCommand(phone, "sm6", "/continue 5150")
        let first = await sgAwaitResult(phone, "sm6")
        let arrived = await transportEventually(10) { parts().count == partsBefore + 1 }
        let left = manager.pendingContinuationText?.utf16.count ?? -1
        log.check("SM6 a phone's request brings the next part as an ordinary answer, once, and saves it; the request's own result has no lines, nothing goes to Telegram, the model is asked nothing",
                  first?.ok == true && first?.code == "done" && first?.lines.isEmpty == true && arrived
                    && saved().count == savedBefore + 1 && saved().last == parts().last
                    && ConversationManager.cutAnswer(parts().last ?? "")?.left == left
                    && telegram.delivered.count == telegramBefore && requests == asked,
                  "\(String(describing: first)) parts \(parts().count - partsBefore) saved \(saved().count - savedBefore) left \(left)")

        await sgCommand(phone, "sm7", "/continue 5150")
        let again = await sgAwaitResult(phone, "sm7")
        await transportPause(0.4)
        log.check("SM7 the same button a second time brings nothing: the rest it stood for is gone",
                  again?.ok == false && again?.code == "superseded" && manager.pendingContinuationText?.utf16.count == left
                    && parts().count == partsBefore + 1 && saved().count == savedBefore + 1, "\(String(describing: again))")

        await sgCommand(phone, "sm8", "/continue \(left)")
        let last = await sgAwaitResult(phone, "sm8")
        _ = await transportEventually(10) { parts().count == partsBefore + 2 }
        let read2 = parts().suffix(2).map { String((ConversationManager.cutAnswer($0)?.visible ?? $0).dropFirst("[…continued]\n".count)) }
        log.check("SM8 the parts put together are the whole answer, and after the last one nothing is kept",
                  last?.ok == true && String(whole.prefix(3_850)) + read2.joined() == whole && manager.pendingContinuationText == nil,
                  "parts \(read2.map(\.count)) kept \(manager.pendingContinuationText?.count ?? 0)")

        _ = manager.capAssistantMessageForHistoryAndTelegram(whole)
        _ = manager.capAssistantMessageForHistoryAndTelegram("A short next answer.")
        await sgCommand(phone, "sm9", "/continue 5150")
        let over = await sgAwaitResult(phone, "sm9")
        let typed = await manager.handleTerminalCommand("/continue") ?? []
        log.check("SM9 the next answer drops the rest: the old button is refused and nothing of it was saved",
                  over?.code == "superseded" && typed.joined().contains("Nothing to continue") && saved().count == savedBefore + 2,
                  "\(String(describing: over)) \(typed)")

        _ = manager.capAssistantMessageForHistoryAndTelegram(whole)
        let terminal = (await manager.handleTerminalCommand("/continue 5150") ?? []).joined()
        let bare = (await manager.handleTerminalCommand("/continue") ?? []).joined()
        log.check("SM10 the Mac app and the terminal get the part as the command's answer, with the number and without",
                  terminal.hasPrefix("[…continued]\n") && bare.hasPrefix("[…continued]\n") && manager.pendingContinuationText == nil
                    && parts().count == partsBefore + 2, "\(terminal.count) \(bare.count)")
    }
}
