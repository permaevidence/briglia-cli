import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S8, Codex round 1 groups of `__phone-channel-selftest`.
//
// `manager-exec-restart`, `manager-exec-upgrade`, `manager-exec-coordinated`
//   (R1): a phone's `/restart`, `/upgrade` on one assistant and `/upgrade`
//   coordinated, each up to the intercepted exec. Updates use a local
//   feed and private disposable installation. Each ends its own process, so each
//   runs in its own child.
// `manager-authority` (R2, and the state answer's generation guards): a
//   phone request whose authority ended (its phone removed or paired again,
//   the link stopped and recovered, a wipe) writes nothing afterwards and
//   starts no follow-up series; a delayed `state` is not answered.
// `manager-routes2` (R3, R4): Sign in with ChatGPT chosen again from the
//   phone, the request's basis carried into the page's step, two route
//   requests at once; the providers section's SIWC effort.

extension PhoneManagerLab {
    // MARK: Helpers

    /// The link's receipts file, read: every receipt and request record
    /// that is not settled ("admitted", "started"), and whether each
    /// device's accepted prefix reached what it admitted. nil when the
    /// file cannot be read. (A settled request whose number the accepted
    /// prefix passed is no longer listed: plan §25 row 19.)
    func receiptsOpen() -> (open: Int, behind: Int)? {
        guard let data = try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent(LinkFile.receipts.rawValue)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var open = 0, behind = 0
        func walk(_ value: Any) {
            if let dictionary = value as? [String: Any] {
                if let state = dictionary["state"] as? String, state != "settled" { open += 1 }
                if let accepted = dictionary["accepted"] as? Int, let admitted = dictionary["admitted"] as? Int, accepted < admitted { behind += 1 }
                dictionary.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(object)
        return (open, behind)
    }

    func auResults(_ phone: TransportPhone, _ id: String) -> [SGResult] { sgResults(phone).filter { $0.id == id } }

    /// The secret store and the waiting settings, as bytes (a write shows).
    func auStore() -> String {
        let secrets = KeychainHelper.loadSnapshot().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "|")
        let pending = (try? Data(contentsOf: SettingsPendingStore.url))?.base64EncodedString() ?? "none"
        return PhoneRoute.digest(secrets) + ":" + PhoneRoute.digest(pending)
    }

    /// The opposite of the stored free-search choice: a command that writes.
    func auFreeSearchToggle() -> String {
        KeychainHelper.load(key: KeychainHelper.keylessSearchKey) == "false" ? "/freesearch on" : "/freesearch off"
    }

    // MARK: manager-exec-* (R1)

    /// Hold a standalone Telegram upgrade while the phone becomes the latest channel.
    private func ordinaryRouting() async {
        guard let (manager, phone, _) = await pairedWithHistory("XE4") else { return }
        let telegram = addTelegram(manager)
        let failure = LifeGate()
        manager._svSetLastUserAddress(telegramAddress)
        UpgradeService.checkOverrideForTesting = {
            await failure.wait()
            return .failed("XE4 check error")
        }
        await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded("/upgrade") }
        let checking = await transportEventually(5) { failure.hasEntered }
        await sgCommand(phone, "during-error", "/upgrade status")
        let query = await sgAwaitResult(phone, "during-error")
        let latest = manager.ambientAddress
        failure.release()
        let finished = await transportEventually(15) { !manager.ordinaryUpgradeRunning }
        log.check("XE4a a detached Telegram upgrade reports a check error to Telegram after a phone command",
                  checking && query?.ok == true && latest == appChat && finished
                    && telegram.delivered.contains { $0.contains("XE4 check error") },
                  "checking \(checking) query \(query as Any) latest \(latest as Any) finished \(finished) Telegram \(telegram.delivered)")

        manager._svSetLastUserAddress(telegramAddress)
        let gate = LifeGate()
        UpgradeService.checkOverrideForTesting = {
            await gate.wait()
            return .available(.init(version: "9.9.21", sequence: 999, url: "https://invalid.example/test", sha256: "00", size: 1))
        }
        UpgradeService.installOverrideForTesting = { _ in }
        await manager.inTelegramReplyScope { _ = await manager.handleControlCommandIfNeeded("/upgrade") }
        let waiting = await transportEventually(5) { gate.hasEntered }
        // SG5 requires the phone to refuse bare /status. Exercise both that
        // request and a successful query about the still-running upgrade.
        await sgCommand(phone, "intervening", "/status")
        let refused = await sgAwaitResult(phone, "intervening")
        let changed = manager.ambientAddress == appChat
        await sgCommand(phone, "upgrade-status", "/upgrade status")
        let answer = await sgAwaitResult(phone, "upgrade-status")
        let ambient = manager.ambientAddress
        let detail = "waiting \(waiting) changed \(changed) /status \(refused as Any) /upgrade status \(answer as Any) ambient \(ambient as Any)"
        UpgradeService.restartInterceptForTesting = { [self] in
            let marker = UpgradeService.consumeRestartMarker()
            let results = UpgradeIntentStore.live.read(now: manager.upgradeClock()).value
            log.check("ordinary Telegram success recorded before exec",
                      results?.active == nil && results?.records.contains {
                          $0.ordinaryOrigin == .telegram && $0.cli?.state == .done && $0.grants.isEmpty
                      } == true)
            let leaked = shown.filter {
                $0.contains("XE4 check error") || $0.contains("Updating") || $0.contains("installed — restarting")
            }
            log.check("XE4 a detached Telegram upgrade retains its address through a phone command and restart",
                      waiting && changed && answer?.ok == true && marker?.channel == telegramAddress
                        && refused?.ok == false && refused?.code == "unknown_command" && refused?.lines.isEmpty == true
                        && ambient == appChat && answer?.lines.joined().contains("already in progress") == true && leaked.isEmpty
                        && telegram.delivered.contains { $0.contains("Updating") }
                        && telegram.delivered.contains { $0.contains("installed — restarting") },
                      "\(detail) marker \(marker as Any) expected \(telegramAddress) Telegram \(telegram.delivered) leaked \(leaked)")
            exit(PhoneChannelSelftest.summary(log))
        }
        gate.release()
        _ = await transportEventually(15) { !manager.ordinaryUpgradeRunning }
        log.check("XE4 the ordinary upgrade reached restart", false, "\(detail) Telegram \(telegram.delivered)")
    }

    /// A phone's command that ends in the exec. `path`: "restart",
    /// "upgrade" (one assistant) or "coordinated".
    func s8Exec(_ path: String) async {
        if path == "ordinary" { await ordinaryRouting(); return }
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let label = ["restart": "XE1", "upgrade": "XE2", "coordinated": "XE3"][path] ?? "XE?"
        let what = ["restart": "/restart", "upgrade": "/upgrade on one assistant", "coordinated": "/upgrade coordinated"][path] ?? path
        guard let (manager, phone, service) = await pairedWithHistory("\(label)0") else {
            exit(PhoneChannelSelftest.summary(log))
        }
        let log = self.log
        let id = "xe-\(path)"
        let expected = path == "restart" ? "Restarting now" : "waiting"
        let clock = UpgradeIntentSelftest.Clock()
        var fixture: UpgradeIntentSelftest.Fixture?
        if path != "restart" {
            if path == "coordinated" { setenv(AssistantProfile.experimentalKey, "1", 1) }
            fixture = try? UpgradeIntentSelftest.Fixture(manager, clock: clock, coordinated: path == "coordinated")
            guard fixture != nil else { log.check("\(label) private install", false); return }
        }
        defer { fixture?.finish() }
        let coordinated = CoordinationMode.active
        final class Seen { var outbox = false; var settled = false; var reached = false }
        let seen = Seen()
        // A fast phone can acknowledge (and trim) its result before
        // the synthetic clock advances. Inspect the log at hand-over.
        ConversationManager.upgradeDeliveredForTesting = { [self] in
            seen.outbox = fileText(Self.outboxFile).contains(id) && fileText(Self.outboxFile).contains(#"\"result\""#)
        }
        ConversationManager.phoneBeforeExecDrainForTesting = { [self] in
            seen.reached = true
            if path == "restart" {
                seen.outbox = fileText(Self.outboxFile).contains(id) && fileText(Self.outboxFile).contains(#"\"result\""#)
            }
            seen.settled = receiptsOpen().map { $0.open == 0 && $0.behind == 0 } ?? false
        }
        UpgradeService.restartInterceptForTesting = {
            log.check("\(label) the exec is reached only after the selftest's checks", false)
            fflush(stdout)
            exit(1)
        }
        ConversationManager.phoneExecObservedForTesting = { [self] in
            ConversationManager.phoneExecObservedForTesting = nil
            let shownOnce = await transportEventually(10) { self.auResults(phone, id).count == 1 }
            let result = auResults(phone, id).first
            let settled = receiptsOpen().map { $0.open == 0 && $0.behind == 0 } ?? false
            let drained = !service.snapshot().started
            // The process that starts afterwards, over the same files; the
            // relay serves everything it holds again.
            let next = await h.restart()
            self.manager = next
            let up = await transportEventually(20) { await phone.simulator.snapshot().reconciled && (next.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
            await relay?.replayEverything()
            await transportPause(1.5)
            let rerun = next.phoneRequestsRunForTesting
            let count = auResults(phone, id).count
            log.check("\(label) a phone's \(what), up to the exec: its captured result (the reply through \"\(expected)\") is in the outgoing log with its request settled before the phone link's drain, the phone is shown it exactly once, and the process that starts afterwards, with the relay serving every event again, runs nothing of it again",
                      seen.reached && seen.outbox && seen.settled && shownOnce && result?.ok == true && result?.code == "done"
                        && (result?.lines.joined(separator: " ").contains(expected) ?? false) && settled && drained && up && rerun == 0 && count == 1
                        && coordinated == (path == "coordinated") && (path == "restart" || (UpgradeIntentStore.live.read(now: clock.now).value?.active?.steps.first?.state == .restartPending
                            && fixture?.installed == UpgradeIntentStore.live.read(now: clock.now).value?.active?.evidence?.pair)),
                      "before drain: reached \(seen.reached) outbox \(seen.outbox) settled \(seen.settled); shown once \(shownOnce) result \(String(describing: result)) settled \(settled) drained \(drained) up \(up) rerun \(rerun) count \(count) coordinated \(coordinated)")
            if let fixture {
                // Still inside the intercepted afterCommit, with the
                // coordinator lease held. Supply the new image's identity.
                var settings = UpgradeCoordinator.Settings()
                settings.executable = fixture.executable
                try? UpgradeCoordinator.reconcileDecision(settings, now: clock.now, running: .init(version: "9.9.21", sequence: 999))
                next.upgradeClock = { clock.now }
                next.activateUpgradeWorker(fixture.owner)
                await next.upgradeDelivery?.value
                next.resumeUpgradeIntent()
                await next.upgradeDelivery?.value
                let result = UpgradeIntentStore.live.read(now: clock.now).value?.records.first { $0.outcome == "done" }
                let notices = result?.deliveries ?? []
                log.check("\(label)b one restart and one final notice to the requesting phone, no repeated command result",
                          notices.map(\.event) == ["restart", "final"]
                            && notices.allSatisfy { $0.destination == result?.grants.first?.authority && $0.state == .delivered }
                            && auResults(phone, id).count == 1)
            }
            fflush(stdout)
            exit(PhoneChannelSelftest.summary(log))
        }
        await sgCommand(phone, id, path == "restart" ? "/restart" : "/upgrade")
        if path != "restart" {
            let admitted = await transportEventually(12) {
                manager.activeUpgradeLine?.contains("waiting") == true && service.requestsInFlightForTesting == 0
            }
            log.check("\(label)a durable engine-only admission does not execute the command", admitted && !seen.reached)
            fixture?.start()
        }
        _ = await transportEventually(60) { false }
        // Only reached when the command did not get to the exec.
        ConversationManager.phoneExecObservedForTesting = nil
        log.check("\(label) the phone's \(what) reached the exec", false,
                  "results \(sgResults(phone)) settled \(manager.phoneExitsSettled) before drain \(seen.reached)")
    }

    // MARK: manager-authority (R2)

    func s8Authority() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        await auUnpair()
        await auRepair()
        await auStopRecovery()
        await auDelayedStop()
        await auDelayedRoute()
        await stDelayed("ST1")
        await stDelayed("ST2")
        await stDelayed("ST3")
        await upErase()
    }

    /// AU1: a settings command waits for the settings token; its phone is
    /// removed meanwhile.
    private func auUnpair() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AU1 a phone paired", false); return }
        let store = auStore()
        let revoked = service.requestsRevokedForTesting
        let series = manager.noticeSeriesRegistry.count
        guard let token = await manager.settingsWriter.gate.acquire() else { log.check("AU1 the settings token", false); return }
        await sgCommand(phone, "au1", auFreeSearchToggle())
        let waiting = await transportEventually(10) { service.requestsInFlightForTesting >= 1 }
        await transportPause(0.3)
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        manager.settingsWriter.gate.release(token)
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        await transportPause(0.6)
        log.check("AU1 a phone's settings command that waits for the settings token while its phone is removed: when the token is free it writes nothing (the secret store and the waiting settings are as before), no result is shown, no follow-up series is made, and the host counts the request as revoked",
                  waiting && removed && ended && auStore() == store && auResults(phone, "au1").isEmpty
                    && manager.noticeSeriesRegistry.count == series && service.requestsRevokedForTesting > revoked,
                  "waiting \(waiting) removed \(removed) ended \(ended) store same \(auStore() == store) results \(auResults(phone, "au1")) series \(series)→\(manager.noticeSeriesRegistry.count) revoked \(revoked)→\(service.requestsRevokedForTesting)")
    }

    /// AU2: the same, while the phone link is reset and a phone paired
    /// again. (The app makes a new key for each pairing. The link refuses a
    /// retired key only while it is on its retired list, which keeps the
    /// latest 256; an older key can be paired again. What revokes the
    /// request is not that list but the pairing generation: a request
    /// admitted under one generation loses its authority when the device's
    /// generation differs, whatever its key; AU2 pairs another simulated
    /// phone after a reset and does not itself reuse a key.)
    private func auRepair() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AU2 a phone paired", false); return }
        let store = auStore()
        let revoked = service.requestsRevokedForTesting
        let series = manager.noticeSeriesRegistry.count
        guard let token = await manager.settingsWriter.gate.acquire() else { log.check("AU2 the settings token", false); return }
        await sgCommand(phone, "au2", auFreeSearchToggle())
        let waiting = await transportEventually(10) { service.requestsInFlightForTesting >= 1 }
        await transportPause(0.3)
        let reset = manager.resetPhoneLink().ok
        let again = await pair(manager)
        let storeWithNewPairing = auStore()
        manager.settingsWriter.gate.release(token)
        let ended = await transportEventually(10) { service.requestsInFlightForTesting <= 0 }
        await transportPause(0.6)
        log.check("AU2 a phone's settings command waiting for the settings token while the phone link is reset and a phone paired again: afterwards it writes nothing, neither phone is shown a result, no follow-up series is made, and the request was revoked",
                  waiting && reset && again != nil && ended && auStore() == storeWithNewPairing && auResults(phone, "au2").isEmpty
                    && (again.map { auResults($0, "au2").isEmpty } ?? false) && manager.noticeSeriesRegistry.count == series
                    && service.requestsRevokedForTesting > revoked,
                  "waiting \(waiting) reset \(reset) again \(again != nil) ended \(ended) store \(store == storeWithNewPairing ? "same" : "pairing changed it") now same \(auStore() == storeWithNewPairing) series \(series)→\(manager.noticeSeriesRegistry.count) revoked \(revoked)→\(service.requestsRevokedForTesting)")
    }

    /// AU3: the same, while the phone link is stopped and started again
    /// (recovered from its files).
    private func auStopRecovery() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AU3 a phone paired", false); return }
        let store = auStore()
        let revoked = service.requestsRevokedForTesting
        let series = manager.noticeSeriesRegistry.count
        guard let token = await manager.settingsWriter.gate.acquire() else { log.check("AU3 the settings token", false); return }
        await sgCommand(phone, "au3", auFreeSearchToggle())
        let waiting = await transportEventually(10) { service.requestsInFlightForTesting >= 1 }
        await transportPause(0.3)
        await manager.stopPhoneLink()
        manager.startPhoneLinkIfPaired()
        let back = await transportEventually(20) { await phone.simulator.snapshot().reconciled && (manager.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
        manager.settingsWriter.gate.release(token)
        let ended = await transportEventually(10) { service.requestsInFlightForTesting <= 0 }
        await transportPause(0.8)
        log.check("AU3 a phone's settings command waiting for the settings token while the phone link is stopped and recovered from its files: afterwards it writes nothing, no `ok` result is shown, no follow-up series is made, and the request was revoked",
                  waiting && back && ended && auStore() == store && !auResults(phone, "au3").contains { $0.ok }
                    && manager.noticeSeriesRegistry.count == series && service.requestsRevokedForTesting > revoked,
                  "waiting \(waiting) back \(back) ended \(ended) store same \(auStore() == store) results \(auResults(phone, "au3")) series \(series)→\(manager.noticeSeriesRegistry.count) revoked \(revoked)→\(service.requestsRevokedForTesting)")
    }

    /// AU4: a `stop` whose handler starts late, after its phone was
    /// removed: the running turn is not stopped and no series is made.
    private func auDelayedStop() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AU4 a phone paired", false); return }
        let gate = LifeGate()
        final class First: @unchecked Sendable { var taken = false }
        let first = First()
        ConversationManager.phoneRequestStartForTesting = { message in
            if message.type == .stop, !first.taken { first.taken = true; await gate.wait() }
        }
        defer { ConversationManager.phoneRequestStartForTesting = nil }
        h.server.script([
            MidturnHarness.chatTools([(id: "au4", name: "bash", args: ["command": "sleep 4", "wait_seconds": 60])]),
            MidturnHarness.chatText("AU4 the terminal task's answer"),
        ])
        let local = rsLocalModel()
        manager._testStartTurn(for: terminal("AU4 a task in the terminal"))
        guard await h.waitForRunningJob() != nil else { log.check("AU4 the job started", false); return }
        let series = manager.noticeSeriesRegistry.count
        await sgStop(phone, "au4")
        let held = await transportEventually(10) { gate.hasEntered }
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        gate.release()
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        let stillRunning = manager._testIsActive
        let seriesAfter = manager.noticeSeriesRegistry.count
        _ = await manager._testAwaitIdle(timeout: 30)
        let answered = savedHistory().contains { $0.content == "AU4 the terminal task's answer" }
        log.check("AU4 a phone's `stop` whose handler starts after its phone was removed does nothing: the turn (on the local test model) is not stopped and finishes with its answer, no follow-up series is made, and no result is shown",
                  local && held && removed && ended && stillRunning && seriesAfter == series && answered && auResults(phone, "au4").isEmpty,
                  "local \(local) held \(held) removed \(removed) ended \(ended) running \(stillRunning) series \(series)→\(seriesAfter) answered \(answered) results \(auResults(phone, "au4"))")
    }

    /// AU5: a route change whose preparation is delayed (after its basis
    /// was checked, before the page's step) while its phone is removed.
    private func auDelayedRoute() async {
        let saved = KeychainHelper.loadSnapshot()
        PhoneRoutes.environmentForTesting = { env in env.probe = { _ in ["ok": true] } }
        defer { PhoneRoutes.environmentForTesting = nil; PhoneRoutes.beforeStepForTesting = nil }
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("AU5 a phone paired", false); return }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: true)
        let requests0 = requests
        let store = auStore()
        let gate = LifeGate()
        PhoneRoutes.beforeStepForTesting = { await gate.wait() }
        await sgRoute(phone, "au5", [.init("effort", .string("low"))])
        let held = await transportEventually(10) { gate.hasEntered }
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        gate.release()
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        await transportPause(0.5)
        log.check("AU5 a phone's route change whose preparation is delayed while its phone is removed writes nothing (the effort and the whole store are as before) and shows no result; no model was asked anything",
                  held && removed && ended && auStore() == store && ProviderProfiles.configuredEffort(.openrouter) == "high"
                    && auResults(phone, "au5").isEmpty && requests == requests0 && !manager._testIsActive,
                  "held \(held) removed \(removed) ended \(ended) store same \(auStore() == store) effort \(ProviderProfiles.configuredEffort(.openrouter) ?? "none") results \(auResults(phone, "au5")) requests \(requests0)→\(requests)")
        await sgRestore(saved)
    }

    /// ST1–ST3: a `state` read while the link is recovered (ST1), a wipe
    /// happens (ST2), or its phone is removed and another paired (ST3) is
    /// not answered to anyone.
    private func stDelayed(_ label: String) async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("\(label) a phone paired", false); return }
        let gate = LifeGate()
        // (Only the first copy is held: the phone asks again after a
        // recovery, and that copy must not take the gate's one waiter.)
        final class First: @unchecked Sendable { var taken = false }
        let first = First()
        ConversationManager.phoneRequestStartForTesting = { message in
            if message.type == .stateGet, !first.taken { first.taken = true; await gate.wait() }
        }
        defer { ConversationManager.phoneRequestStartForTesting = nil }
        let dropped = service.stateCountsForTesting.dropped
        let id = label.lowercased()
        await sgStateGet(phone, id, ["status"])
        let held = await transportEventually(10) { gate.hasEntered }
        var other: TransportPhone?
        var done = false
        var answeredBefore = 0
        func phoneStates() -> Int { sgNotices(phone).filter { $0.type == .state && $0.text("id") == id }.count }
        // (ST1, S9a round 1, Codex note: the held copy observed directly.
        // Before the gate opens, the phone's resend is answered and its
        // answer has arrived or is lost; what the phone holds and what the
        // link has answered are noted. After the gate opens, a `state` the
        // phone gains with no new answer by the link can only be the held
        // copy.)
        var phoneAtRelease = 0, answeredAtRelease = 0
        switch label {
        case "ST1":
            // The same link object stopped and started again (recovered
            // from its files): only its epoch tells the held answer is of
            // before (a new object would refuse for not being started).
            answeredBefore = service.stateCountsForTesting.answered
            await service.stop()
            service.start()
            done = await transportEventually(20) { await phone.simulator.snapshot().reconciled && (manager.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
            _ = await transportEventually(10) { service.stateCountsForTesting.answered > answeredBefore }
            let madeBefore = service.stateCountsForTesting.answered - answeredBefore
            _ = await transportEventually(10) { phoneStates() >= madeBefore }
            await transportPause(0.5)
            phoneAtRelease = phoneStates()
            answeredAtRelease = service.stateCountsForTesting.answered
        case "ST2":
            done = service.wipe() == .taken
        default:
            done = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
            other = await pair(manager)
            done = done && other != nil
        }
        // (After a stop and a start the phone asks again: an inquiry,
        // answered by the link as it is now. Only those answers may reach it.)
        // (Every answer the link made since it started again is to the
        // phone's resend; the held copy, if it leaked, would be one more
        // state and no drop.)
        gate.release()
        let counted = await transportEventually(10) { service.stateCountsForTesting.dropped > dropped }
        await transportPause(0.8)
        let fresh = label == "ST1" ? service.stateCountsForTesting.answered - answeredBefore : 0
        // (S9a stress: the host counts an answer when it makes it; the phone
        // may not have it yet on a loaded Mac, so wait for it. A `state` is
        // unnumbered and sent once (no retransmission; the phone asks again),
        // so an answer the restarted link made may never arrive: the phone
        // can hold FEWER than `fresh`, never more. The held copy's fate is
        // the drop counter (`counted`): a leaked copy is answered instead of
        // dropped, and would be inside `fresh` too.)
        if fresh > 0 {
            _ = await transportEventually(10) { self.sgNotices(phone).filter { $0.type == .state && $0.text("id") == id }.count >= fresh }
            await transportPause(0.3)
        }
        let states = sgNotices(phone).filter { $0.type == .state && $0.text("id") == id }.count - fresh
            + (other.map { o in sgNotices(o).filter { $0.type == .state && $0.text("id") == id }.count } ?? 0)
        // ST1's direct observation: answers the link made after the gate
        // opened (normally none) and what the phone gained since. With no new
        // answer, any gain is the held copy; with some, the gain may not
        // exceed them.
        let freshAfter = service.stateCountsForTesting.answered - answeredAtRelease
        let gained = phoneStates() - phoneAtRelease
        let heldCopyAbsent = freshAfter == 0 ? gained == 0 : gained <= freshAfter
        let what = ["ST1": "the phone link is stopped and recovered", "ST2": "a wipe raises the generation",
                    "ST3": "its phone is removed and another one paired"][label] ?? label
        log.check("\(label) a `state_get` whose answer is read while \(what) is not answered: no `state` reaches any phone and the host counts it as dropped",
                  held && done && counted && (label == "ST1" ? states <= 0 && heldCopyAbsent : states == 0),
                  "held \(held) done \(done) counted \(counted) states not from a new link \(states) new link's answers \(fresh)"
                    + (label == "ST1" ? " after the gate: link answers \(freshAfter) phone gained \(gained)" : ""))
    }

    /// UP1–UP3: `/unpair` from the phone takes the erase only as the
    /// explicit option (`--erase`); a name ending in "erase" stays a name.
    private func upErase() async {
        let manager = await fresh()
        guard let asking = await pair(manager), await pair(manager, deviceName: "Kitchen erase") != nil, await pair(manager) != nil,
              let entries = manager.pairedPhoneEntries(), entries.count == 3,
              let kitchen = entries.first(where: { $0.name == "Kitchen erase" }),
              let askingKey = await asking.simulator.snapshot().device,
              let other = entries.first(where: { $0.name != "Kitchen erase" && !LinkText.same($0.key.hex, askingKey) }) else {
            log.check("UP0 three phones paired, one named \"Kitchen erase\"", false, "\(manager.pairedPhoneEntries()?.map(\.name) ?? [])"); return
        }
        func owed() -> Int { manager.phoneLink?.snapshot().erasuresOwed ?? -1 }
        await sgCommand(asking, "up1", "/unpair \(other.id) erase")
        let first = await sgAwaitResult(asking, "up1")
        let afterFirst = manager.pairedPhoneEntries()?.map(\.id) ?? []
        let owedFirst = owed()
        log.check("UP1 from the phone, `/unpair <id> erase` is not read as an erase: no phone is named \"<id> erase\", so nothing is removed and no erase is owed",
                  first?.ok == true && afterFirst.count == 3 && owedFirst == 0, "\(String(describing: first)) phones \(afterFirst.count) owed \(owedFirst)")
        await sgCommand(asking, "up2", "/unpair Kitchen erase")
        let second = await sgAwaitResult(asking, "up2")
        let afterSecond = manager.pairedPhoneEntries()?.map(\.id) ?? []
        let owedSecond = owed()
        log.check("UP2 a real name ending in the word keeps working from the phone: `/unpair Kitchen erase` removes the phone named so, without an erase",
                  second?.ok == true && afterSecond.count == 2 && !afterSecond.contains(kitchen.id) && owedSecond == 0,
                  "\(String(describing: second)) phones \(afterSecond) owed \(owedSecond)")
        await sgCommand(asking, "up3", "/unpair \(ConversationManager.phoneUnpairEraseOption) \(other.id)")
        let third = await sgAwaitResult(asking, "up3")
        let afterThird = manager.pairedPhoneEntries()?.map(\.id) ?? []
        let owedThird = owed()
        log.check("UP3 from the phone, `/unpair --erase <id>` removes that other phone and owes it an erase (\"Remove and erase\", the lost-phone case)",
                  third?.ok == true && afterThird.count == 1 && !afterThird.contains(other.id) && owedThird == 1,
                  "\(String(describing: third)) phones \(afterThird) owed \(owedThird)")
    }
}
