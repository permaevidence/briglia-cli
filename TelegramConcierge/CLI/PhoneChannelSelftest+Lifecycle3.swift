import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S7 (lifecycle, plan §11.5), manager groups, continued:
// `manager-life` and `manager-restart`.

/// Holds a turn at a selftest hook until it is released. (Not a sleep
/// loop: the task it holds is cancelled by the stop it is there for.)
final class LifeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    var hasEntered: Bool { lock.lock(); defer { lock.unlock() }; return entered }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            entered = true
            if released {
                lock.unlock()
                continuation.resume()
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        released = true
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume()
    }
}

extension PhoneManagerLab {
    // MARK: manager-life

    func s7Life() async {
        await exitHook()
        await exitIntakeAndPause()
        await restartChannel()
        await statusAndDoctor()
        lifeStatics()
        execSites()
        await releasedQuestions()
        await releasedQuestionsJoined()
        await stopKeepsTheLink()
    }

    /// The hook every exec path calls.
    private func exitHook() async {
        let bare = await fresh()
        await bare.settlePhoneLinkBeforeExec()
        log.check("XL1 with no phone link (nothing ever paired; the same with the switch off) the hook before an exec does nothing: nothing is counted, no phone file appears, no socket is touched",
                  bare.phoneLink == nil && bare.phoneExitsSettled == 0 && bare.phoneSocketsMarkedAtExit == 0 && phoneFilesPresent().isEmpty)
        guard let (manager, _, service) = await pairedWithHistory("XL2") else { return }
        try? await manager.sendText("XL2 said just before the restart", to: appChat)
        await manager.settlePhoneLinkBeforeExec()
        let snapshot = service.snapshot()
        let got = await transportEventually(5) { self.shown.last == "XL2 said just before the restart" }
        log.check("XL2 with a paired phone the hook settles the phone link before the exec: what was on its way reaches the phone, the link is stopped with no relay set left, and no internet socket of the process is left open across the exec (a second pass finds none to mark)",
                  manager.phoneExitsSettled == 1 && !snapshot.started && !snapshot.hasSet && snapshot.exitDrained == true && got
                    && manager.phoneSocketsMarkedAtExit >= 1 && PhoneLinkService.markInternetSocketsCloseOnExec() == 0,
                  "settled \(manager.phoneExitsSettled) started \(snapshot.started) set \(snapshot.hasSet) drained \(snapshot.exitDrained as Any) got \(got) marked \(manager.phoneSocketsMarkedAtExit)")
    }

    /// A phone's text while a restart is on its way, and while an update
    /// has everything paused.
    private func exitIntakeAndPause() async {
        guard let (manager, phone, service) = await pairedWithHistory("XL3") else { return }
        let before = requests
        manager.phoneExitPending = true
        _ = try? await phone.simulator.say("XL3 typed while the restart was on its way")
        let waits = await transportEventually { service.snapshot().waiting == 1 }
        await transportPause(0.6)
        let nothing = requests == before && !manager._testIsActive && !manager._testMessages.contains { $0.content == "XL3 typed while the restart was on its way" }
            && !service.isHandingOver
        manager.phoneExitPending = false
        h.server.script([MidturnHarness.chatText("XL3 answered when the restart did not happen")])
        let answered = await transportEventually { self.shown.last == "XL3 answered when the restart did not happen" }
        _ = await manager._testAwaitIdle()
        log.check("XL3 from the moment a standalone /restart or /upgrade has found the assistant idle until its exec, a phone's text starts no turn (the exec would end it): it waits in the phone link's host, not stored and not refused; when the exit does not happen it is taken, once",
                  waits && nothing && answered && requests == before + 1
                    && savedHistory().filter { $0.content == "XL3 typed while the restart was on its way" }.count == 1,
                  "waits \(waits) nothing \(nothing) answered \(answered) requests \(requests - before)")
        let idle = await manager.upgradeBusyReason(initiating: false)
        service.setHandingForTesting(true)
        let busy = await manager.upgradeBusyReason(initiating: false)
        let initiating = await manager.upgradeBusyReason(initiating: true)
        service.setHandingForTesting(false)
        let after = await manager.upgradeBusyReason(initiating: false)
        log.check("XL4 an update's pause counts a phone's text that is inside the assistant as ingress: the assistant is not ready to park (\"receiving a message\") for as long as it is, also for the assistant that started the update, and ready again afterwards",
                  busy == "receiving a message" && initiating == "receiving a message" && idle == after && idle != "receiving a message",
                  "idle \(idle ?? "ready") busy \(busy ?? "ready") initiating \(initiating ?? "ready") after \(after ?? "ready")")
    }

    /// The channel a restart was asked on, across the exec.
    private func restartChannel() async {
        let bare = await fresh()
        let telegramOnly = addTelegram(bare)
        var none: ChannelAddress?
        await bare.inTelegramReplyScope { none = bare.restartCommandChannel }
        UpgradeService.writeRestartMarker(version: "9.9.9", kind: .restart, channel: none)
        let plain = (try? String(contentsOf: StoragePaths.dataRoot.appendingPathComponent("upgrade_restart.json"), encoding: .utf8)) ?? ""
        let consumed = UpgradeService.consumeRestartMarker()
        await bare.announceRestartCompletion(channel: telegramAddress)
        log.check("XL5 without a phone link no channel is carried across a restart: the restart record has no such field (its bytes are what they always were), and \"back online\" goes where it always went",
                  none == nil && !plain.isEmpty && !plain.contains("channel") && consumed != nil && consumed?.channel == nil
                    && telegramOnly.delivered == [RoutingLanded.restarted],
                  "carried \(String(describing: none)) record \(plain) delivered \(telegramOnly.delivered)")

        guard let (manager, _, _) = await pairedWithHistory("XL6") else { return }
        let telegram = addTelegram(manager)
        // The app chat is the latest channel; the command comes from Telegram.
        var asked: ChannelAddress?
        await manager.inTelegramReplyScope { asked = manager.restartCommandChannel }
        let latestIsApp = manager.ambientAddress == appChat
        UpgradeService.writeRestartMarker(version: "9.9.9", kind: .restart, channel: asked)
        let marker = UpgradeService.consumeRestartMarker()
        let phoneBefore = shown.count
        await manager.announceRestartCompletion(channel: marker?.channel)
        await manager.announceUpgradeCompletion(version: "XL6", channel: marker?.channel)
        // No channel carried (the terminal, an automatic restart): the latest channel.
        await manager.announceRestartCompletion(channel: nil)
        // A carried channel that no longer stands: another chat is paired.
        await manager.announceRestartCompletion(channel: ChannelAddress(kind: .telegram, chatId: "999"))
        _ = await transportEventually(5) { self.shown.count == phoneBefore + 2 }
        await transportPause(0.4)
        let onPhone = Array(shown.dropFirst(phoneBefore))
        log.check("XL6 with a phone link the channel a /restart or /upgrade was given on is written into the restart record and \"back online\" goes there after the start, also when another channel was the latest: asked on Telegram while the app is the latest channel, both confirmations go to Telegram. With no channel carried, or one that no longer stands (another chat), the notice goes to the latest channel",
                  asked == telegramAddress && latestIsApp && marker?.channel == telegramAddress
                    && telegram.delivered == [RoutingLanded.restarted, "✅ Update XL6 installed — Briglia restarted and is back online."]
                    && onPhone == [RoutingLanded.restarted, RoutingLanded.restarted],
                  "asked \(String(describing: asked)) latestIsApp \(latestIsApp) telegram \(telegram.delivered) phone \(onPhone)")
    }

    private func statusAndDoctor() async {
        let bare = await fresh()
        let none = bare.phoneStatusLines()
        guard let (manager, phone, service) = await pairedWithHistory("XL7") else { return }
        let name = manager.pairedPhoneEntries()?.first?.name ?? "?"
        let alone = manager.phoneStatusLines()
        let telegram = addTelegram(manager)
        let both = manager.phoneStatusLines()
        manager._svSetLastUserAddress(telegramAddress)
        let onTelegram = manager.phoneStatusLines()
        manager._svSetLastUserAddress(appChat)
        let whole = (await manager.handleTerminalCommand("/status") ?? []).joined(separator: "\n")
        _ = telegram
        await phone.simulator.stop()
        clock.advance(seconds: AssistantLink.presenceSeconds + 5)
        let away = manager.phoneStatusLines()
        let disk = service.diskForTesting
        disk.failNextSaveForTesting(of: Self.outboxFile, .before, thenUnreadable: true)
        _ = service.post("XL7 a save that fails and cannot be read back")
        let unknown = manager.phoneStatusLines()
        let report = manager.phoneStatus()["doctor"] as? [String: Any]
        let sick = PhoneDoctor.findings(enabled: true, status: manager.phoneStatus(), files: PhoneDoctor.filesOnDisk())
        disk.setUnreadableForTesting(Self.outboxFile, false)
        _ = await transportEventually { service.snapshot().pause == nil }
        log.check("XL7 /status has one line for the phone app when a phone is paired: its name, \"connected\" while it was heard in the last two minutes, the relays, and which channel is the latest when Telegram is paired too; a line when the link's files cannot be read; nothing when no phone is paired",
                  none.isEmpty && alone == ["Phone app: \(name), connected · 1/1 relays"] && both == ["Phone app: \(name), connected · 1/1 relays · latest channel: the app"]
                    && onTelegram == ["Phone app: \(name), connected · 1/1 relays · latest channel: Telegram"] && (both.first.map { whole.contains($0) } ?? false)
                    && away.count == 1 && !away[0].contains("connected") && unknown.count == 1 && unknown[0].contains("cannot be read"),
                  "none \(none) alone \(alone) both \(both) telegram \(onTelegram) away \(away) unknown \(unknown)")
        let healthy = PhoneDoctor.findings(enabled: true, status: manager.phoneStatus(), files: PhoneDoctor.filesOnDisk())
        let stopped = PhoneDoctor.findings(enabled: true, status: nil, files: [("phone-link.json", 10)])
        let off = PhoneDoctor.findings(enabled: false, status: manager.phoneStatus(), files: PhoneDoctor.filesOnDisk())
        let unpaired = PhoneDoctor.findings(enabled: true, status: bare.phoneStatus(), files: [])
        log.check("XL8 doctor's lines for the phone app (only with the switch on): with Briglia running, whether the link's files can be read (a failed check with the way out when they cannot) and one line of numbers; with Briglia stopped, a note and the files that are there; nothing of a message or a key is in the report",
                  off.isEmpty && healthy.first?.kind == .passed && healthy.count >= 2 && healthy[1].text.contains("1 phone paired")
                    && sick.first?.kind == .failed && sick.first?.hint?.contains("briglia phone reset") == true
                    && stopped.count == 1 && stopped[0].kind == .note && stopped[0].text.contains("not running") && stopped[0].text.contains("phone-link.json 10 B")
                    && unpaired.count == 1 && unpaired[0].kind == .note && report?["link"] as? String != "ready" && report?["link"] != nil
                    && !"\(manager.phoneStatus())".contains(KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) ?? "no key"),
                  "off \(off.count) healthy \(healthy.map(\.text)) sick \(sick.map(\.text)) stopped \(stopped.map(\.text)) unpaired \(unpaired.map(\.text)) report \(String(describing: report))")
    }

    /// The units, the allow-list of copied keys, and the four exec paths
    /// in the source.
    private func lifeStatics() {
        let home = "/home/phablet"
        let binary = "/home/phablet/.local/bin/briglia"
        // (PHONE_MENU_DEFAULT_ON_PLAN §3.7) The switch is a setting now: a
        // unit never carries it, whatever the installing shell has.
        let unit = AgentServiceSupport.userUnitText(adaPath: binary, home: home)
        let extra = AgentServiceSupport.templateUnitText(adaPath: binary, home: home)
        log.check("XL9 a Linux service unit never carries the phone switch (it is a setting of the assistant now), for the first assistant and for every other one",
                  !unit.contains(PhoneExperiment.key) && !extra.contains(PhoneExperiment.key)
                    && !unit.contains(AgentServiceSupport.legacyPhoneUnitLine),
                  "unit has key \(unit.contains(PhoneExperiment.key)) template has key \(extra.contains(PhoneExperiment.key))")
        log.check("XL10 a new assistant made with its keys copied from another does not get that assistant's phone key (the allow-list of copied keys does not name it): its phone link is its own",
                  !ProfileProvisioning.copyableSecretKeys.contains(KeychainHelper.phoneLinkKeyKey) && !ProfileProvisioning.copyableSecretKeys.isEmpty)
        let services = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Services")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: services.path), !names.isEmpty else {
            print("· XL11 not run: the source tree is not at \(services.path)")
            return
        }
        var sites: [String] = []
        var bare: [String] = []
        for name in names.sorted() where name.hasSuffix(".swift") {
            guard let text = try? String(contentsOf: services.appendingPathComponent(name), encoding: .utf8) else { continue }
            let lines = text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("UpgradeService.restartNow()") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                sites.append("\(name):\(index + 1)")
                let previous = index > 0 ? lines[index - 1] : ""
                if !previous.contains("settlePhoneLinkBeforeExec()") || !previous.contains("await") { bare.append("\(name):\(index + 1)") }
            }
        }
        log.check("XL11 (read from the source) every path of the assistant that ends in the exec calls the phone link's hook on the line before it: /restart, the standalone /upgrade, the coordinated upgrade's coordinator and its followers, and the waiting intent. Five places, none without",
                  sites.count == 5 && bare.isEmpty, "sites \(sites) without the hook \(bare)")
    }

    /// Plan §29 row 30: a reply whose question a reset released.
    private func releasedQuestions() async {
        guard let (manager, first, _) = await pairedWithHistory("RQ0") else { return }
        guard let old = manager._testMessages.first(where: { $0.content == "RQ0 typed on the phone" }) else { log.check("RQ0 the carrier", false); return }
        let live = manager.phoneReplyIsReleased(question: old)
        let reset = manager.resetPhoneLink()
        await first.simulator.stop()
        guard let second = await pair(manager) else { log.check("RQ0 a second phone paired", false); return }
        func question(_ text: String) -> Message {
            Message(role: .user, content: text, timestamp: old.timestamp, originChannel: PhoneLinkService.address)
        }
        // (1) The final reply.
        h.server.script([MidturnHarness.chatText("RQ1 the answer to a question of before the reset")])
        manager._testStartTurn(for: question("RQ1 queued before the reset"))
        _ = await manager._testAwaitIdle()
        await transportPause(0.5)
        let final = manager.phoneRepliesNotSent
        // (2) A mid-turn answer, then the final reply.
        h.server.script([
            MidturnHarness.chatTools([(id: "rq2", name: "mid_turn_message_user", args: ["text": "RQ2 an answer in the middle"])]),
            MidturnHarness.chatText("RQ2 the final answer"),
        ])
        manager._testStartTurn(for: question("RQ2 queued before the reset"))
        _ = await manager._testAwaitIdle()
        await transportPause(0.5)
        let middle = manager.phoneRepliesNotSent
        // (3) The error reply.
        h.server.script(["{\"error\":{\"message\":\"RQ3 refused by the model\"}}"], statuses: [400])
        manager._testStartTurn(for: question("RQ3 queued before the reset"))
        _ = await manager._testAwaitIdle(timeout: 90)
        await transportPause(0.5)
        let failed = manager.phoneRepliesNotSent
        let silent = second.reports.shown.isEmpty
        let inHistory = savedHistory().contains { $0.content == "RQ1 the answer to a question of before the reset" }
            && savedHistory().contains { $0.content == "RQ2 an answer in the middle" } && savedHistory().contains { $0.content == "RQ2 the final answer" }
        log.check("RQ1 a reply to a message of a phone that a reset of the phone link released (it waited in the queue across the reset) is not sent to the phone that is paired now: the final reply, a mid-turn answer and the error reply all stay in history only; before the reset the same message's reply was a reply to send",
                  !live && reset.ok && final == 1 && middle == 3 && failed == 4 && silent && inHistory,
                  "live \(live) reset \(reset.code) final \(final) middle \(middle) failed \(failed) shown \(second.reports.shown.map(\.text)) inHistory \(inHistory)")
        // The control: a message the new phone sends is answered to it,
        // and a turn nobody asked for still reaches it.
        h.server.script([MidturnHarness.chatText("RQ2 answered to the new phone")])
        _ = try? await second.simulator.say("RQ2 typed on the new phone")
        let answered = await transportEventually { second.reports.shown.map(\.text) == ["RQ2 answered to the new phone"] }
        _ = await manager._testAwaitIdle()
        h.server.script([MidturnHarness.chatText("RQ2 a reminder's answer")])
        manager._testStartTurn(for: h.user("RQ2 a reminder fired"))
        _ = await manager._testAwaitIdle()
        let ambient = await transportEventually(5) { second.reports.shown.map(\.text).last == "RQ2 a reminder's answer" }
        log.check("RQ3 the control: after the reset a message of the newly paired phone is answered to it, and what Briglia sends unasked reaches it; no reply is held back",
                  answered && ambient && manager.phoneRepliesNotSent == failed, "answered \(answered) ambient \(ambient) not sent \(manager.phoneRepliesNotSent - failed)")
    }

    /// `/stop` and the phone channel (plan §11.5, first row).
    private func stopKeepsTheLink() async {
        guard let (manager, phone, service) = await pairedWithHistory("SP0") else { return }
        let telegram = addTelegram(manager)
        let gate = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await gate.wait() }
        defer { ConversationManager.beforeFinalDeliveryForTesting = nil }
        h.server.script([MidturnHarness.chatText("SP1 the answer of the stopped turn")])
        _ = try? await phone.simulator.say("SP1 typed on the phone")
        let held = await transportEventually { gate.hasEntered }
        // The stop comes from the app chat (the path stage S8's typed
        // `stop` takes): its notices go there, in the order they were made.
        let before = shown.count
        await manager.stopActiveExecution(notify: appChat)
        let stillFinishing = await transportEventually(12) { self.shown.count > before }
        gate.release()
        ConversationManager.beforeFinalDeliveryForTesting = nil
        _ = await manager._testAwaitIdle()
        let finished = await transportEventually(12) { self.shown.count >= before + 2 }
        await transportPause(0.5)
        let notices = Array(shown.dropFirst(before))
        let snapshot = service.snapshot()
        h.server.script([MidturnHarness.chatText("SP2 answered after the stop")])
        _ = try? await phone.simulator.say("SP2 typed after the stop")
        let answered = await transportEventually { self.shown.last == "SP2 answered after the stop" }
        _ = await manager._testAwaitIdle()
        log.check("SP1 /stop does not stop the phone channel: a turn a phone started is stopped (its answer is not sent), the phone link keeps running with its relay set and its pairing, and the phone's next text is taken and answered. The stop's notices for the app chat go through that request's ordered series: \"still finishing\" first, then its completion, and nothing of them goes to Telegram",
                  held && stillFinishing && finished && notices.count == 2 && notices[0].hasPrefix("⛔") && notices[1].hasPrefix("✅")
                    && !notices.contains("SP1 the answer of the stopped turn") && snapshot.started && snapshot.hasSet && snapshot.devices.count == 1
                    && answered && telegram.stopTexts.isEmpty,
                  "held \(held) stillFinishing \(stillFinishing) finished \(finished) notices \(notices) started \(snapshot.started) answered \(answered) telegram \(telegram.delivered)")
    }

    // MARK: manager-restart

    /// A real `/restart`, given on Telegram with a paired phone, up to the
    /// exec (which the selftest intercepts: the process ends there, as
    /// the real one is replaced there). Runs last.
    func s7Restart() async {
        guard let (manager, _, service) = await pairedWithHistory("XR0") else { return }
        let telegram = addTelegram(manager)
        manager._svSetLastUserAddress(appChat)
        try? await manager.sendText("XR1 on its way when /restart was given", to: appChat)
        let log = self.log
        UpgradeService.restartInterceptForTesting = { [self] in
            let record = (try? String(contentsOf: StoragePaths.dataRoot.appendingPathComponent("upgrade_restart.json"), encoding: .utf8)) ?? ""
            let snapshot = service.snapshot()
            // The drain only proves a relay accepted the text; the phone shows
            // it a moment later (relay to simulator, off this actor). Wait for
            // that, bounded, instead of sampling the instant of the exec: on a
            // loaded runner the sample came too early (release gate, x86).
            let onItsWay = "XR1 on its way when /restart was given"
            let arrival = Date()
            while self.shown.last != onItsWay && Date().timeIntervalSince(arrival) < 10 { Thread.sleep(forTimeInterval: 0.05) }
            let waited = Date().timeIntervalSince(arrival)
            log.check("XR1 a real /restart given on Telegram with a paired phone, at the exec: the phone link was settled first (what was on its way is with the phone, the link is stopped, no relay set is left, no internet socket of the process stays open across the exec), a phone's text could start no turn from the idle check on, the reply went to Telegram, and the restart record names Telegram as the channel that gave the command although the app was the latest channel",
                      manager.phoneExitsSettled == 1 && !snapshot.started && !snapshot.hasSet && snapshot.exitDrained == true
                        && self.shown.last == onItsWay && manager.phoneExitPending && !manager.phoneIntakeIsOpen
                        && PhoneLinkService.markInternetSocketsCloseOnExec() == 0 && manager.phoneSocketsMarkedAtExit >= 1
                        && telegram.delivered.contains { $0.contains("Restarting now") } && record.contains("\"channel\"") && record.contains("telegram")
                        && record.contains(self.telegramAddress.chatId),
                      "waited \(String(format: "%.2f", waited)) s settled \(manager.phoneExitsSettled) started \(snapshot.started) set \(snapshot.hasSet) drained \(snapshot.exitDrained as Any) shown \(self.shown.suffix(1)) pending \(manager.phoneExitPending) telegram \(telegram.delivered) record \(record)")
            fflush(stdout)
            exit(PhoneChannelSelftest.summary(log))
        }
        await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded("/restart") }
        // Only reached when the restart did not happen.
        UpgradeService.restartInterceptForTesting = nil
        log.check("XR1 the /restart reached the exec", false, "telegram \(telegram.delivered)")
    }
}
