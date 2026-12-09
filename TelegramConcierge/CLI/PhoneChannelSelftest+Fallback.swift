import BrigliaLink
import Foundation

// Stage S11 manager group of `__phone-channel-selftest`: `manager-fallback`.
// The real `ConversationManager`: which of its texts for the app chat are
// Briglia-initiated (supervised, may fall back) and which are replies (never
// fall back); the hand-over to Telegram's own send path (a recording
// channel: no real Telegram, no bot token); the relay and delivery surfaces
// of `briglia phone`, the menu and `doctor`.

extension PhoneManagerLab {
    func supervised(_ manager: ConversationManager) -> Int { manager.phoneLink?.delivery.counts.supervised ?? -1 }

    func s11Fallback() async {
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("TF1 a phone paired", false); return }
        let telegram = addTelegram(manager)
        manager.noteUserActivity(on: appChat)
        await phone.simulator.stop()
        try? await manager.sendText("TF1 a notice nobody asked for")
        let recorded = supervised(manager) == 1
        clock.advance(seconds: 601)
        manager.phoneLink?.tickForTesting()
        let handed = await transportEventually(10) { telegram.delivered.contains("TF1 a notice nobody asked for\n\n" + PhoneDelivery.fallbackMark) }
        clock.advance(seconds: 601)
        manager.phoneLink?.tickForTesting()
        await transportPause(0.4)
        log.check("TF1 a notice sent to the app chat (the latest channel) that no phone picked up is handed to Telegram once after 10 minutes, marked, through the ordinary send path",
                  recorded && handed && telegram.delivered.filter { $0.hasPrefix("TF1 ") }.count == 1 && manager.phoneFallbacksHanded == 1,
                  "\(telegram.delivered) supervised \(supervised(manager))")

        // A turn nobody asked for (a reminder) answers no phone: its reply
        // is Briglia-initiated.
        h.server.script([MidturnHarness.chatText("TF2 the reminder's message")])
        let before = supervised(manager)
        manager._testStartTurn(for: h.user("TF2 a reminder fired"))
        _ = await manager._testAwaitIdle()
        await transportPause(0.3)
        log.check("TF2 the reply of a turn nobody asked for, sent to the app chat, is supervised (Briglia-initiated)",
                  supervised(manager) == before + 1, "\(before)→\(supervised(manager))")
        await phone.simulator.start()
        _ = await transportEventually(15) { self.shown.contains("TF2 the reminder's message") }

        // A reply to the phone's own message is not.
        h.server.script([MidturnHarness.chatText("TF3 the answer")])
        let beforeReply = supervised(manager)
        _ = try? await phone.simulator.say("TF3 a question from the phone")
        let answered = await transportEventually(15) { self.shown.contains("TF3 the answer") }
        _ = await manager._testAwaitIdle()
        log.check("TF3 the reply to a phone's message is not supervised (it never falls back to Telegram)",
                  answered && supervised(manager) == beforeReply, "\(beforeReply)→\(supervised(manager)) \(shown)")
        let carrier = Message(role: .user, content: "q", originChannel: appChat)
        log.check("TF4 a turn answers a phone when a phone's message started it; a turn that a reminder started and no phone joined does not",
                  manager.turnAnswersPhone(run: UUID(), trigger: carrier) && !manager.turnAnswersPhone(run: UUID(), trigger: h.user("x")))

        // Telegram not paired: nothing is handed.
        await phone.simulator.stop()
        manager.pairedChatId = nil
        try? await manager.sendText("TF5 no Telegram")
        clock.advance(seconds: 601)
        manager.phoneLink?.tickForTesting()
        await transportPause(0.4)
        let waits = manager.phoneLink?.delivery.records?.contains { $0.text.hasPrefix("TF5 ") && !$0.handed } == true
        log.check("TF5 with Telegram not paired a fallback is not handed (the record waits for it, not marked handed)",
                  !telegram.delivered.contains { $0.hasPrefix("TF5 ") } && manager.phoneFallbacksHanded == 1 && waits,
                  "\(telegram.delivered) waits \(waits) \(String(describing: manager.phoneLink?.delivery.records))")
        await s11Surfaces(manager)
    }

    /// `briglia phone relays`, the status block and `doctor`.
    func s11Surfaces(_ manager: ConversationManager) async {
        let listed = manager.phoneRemote(["action": "relays", "verb": "list"])
        let relays = listed["relays"] as? [String: Any] ?? [:]
        log.check("TF6 `briglia phone relays list` (the owner socket's `phone` request) answers the list, whether it is the user's own, and each relay's health",
                  listed["ok"] as? Bool == true && (relays["list"] as? [String]) == addresses && relays["custom"] as? Bool == false && relays["health"] != nil,
                  "\(listed)")
        // 0.2.76 (follow-up 23): the command matches each listed relay with
        // its health in canonical form, as doctor does.
        let fixture = PhoneCommand.relayLines(list: ["wss://relay.example.org", "wss://Relay.Example.net:443", "wss://relay.example.com"],
                                              health: [["address": "wss://relay.example.org:443/", "up": true],
                                                       ["address": "wss://relay.example.net:443/", "up": false]])
        let list = relays["list"] as? [String] ?? [], health = relays["health"] as? [[String: Any]] ?? []
        let lines = PhoneCommand.relayLines(list: list, health: health)
        let liveAgrees = lines.count == list.count && zip(list, lines).allSatisfy { address, line in
            let known = health.contains { ($0["address"] as? String).map(RelayEndpoint.canonicalText) == RelayEndpoint.canonicalText(address) }
            return known == !line.hasSuffix("(not dialled now)")
        }
        log.check("TF6b `briglia phone relays list` shows each listed relay's health whatever its spelling (connected, not connected), and \"not dialled now\" only for a relay the set does not dial",
                  fixture == ["  wss://relay.example.org  (connected)", "  wss://Relay.Example.net:443  (not connected)", "  wss://relay.example.com  (not dialled now)"]
                    && liveAgrees,
                  "\(fixture) | \(lines) | \(health)")
        let refused = manager.phoneRemote(["action": "relays", "verb": "add", "address": "wss://relay.example.org"])
        log.check("TF7 an address this build does not dial is refused in plain words, nothing changed",
                  refused["ok"] as? Bool == false && refused["code"] as? String == "address" && manager.phoneLink?.relayList == addresses, "\(refused)")
        let status = manager.phoneStatus()
        let findings = PhoneDoctor.findings(enabled: true, status: status, files: PhoneDoctor.filesOnDisk())
        let texts = findings.map(\.text)
        log.check("TF8 `doctor` prints each relay with its reachability and last OK, the push endpoint (none in this build), and the fallback's numbers",
                  texts.contains { $0.hasPrefix("phone app relays") && $0.contains(addresses.first ?? "?") }
                      && texts.contains { $0.hasPrefix("phone app delivery:") && $0.contains("no push service configured") && $0.contains("1 handed to Telegram") },
                  texts.joined(separator: " | "))
    }
}
