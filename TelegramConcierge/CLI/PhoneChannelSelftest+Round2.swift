import BrigliaLink
import Foundation

// Stage S8, Codex round 2 groups of `__phone-channel-selftest`.
//
// `manager-authority2` (C1, C3, the registration note): a phone route change
//   whose authority ended while the writer waited for its route barrier
//   stages nothing (ordinary and Sign in with ChatGPT); a stop's follow-up
//   notices are not made for a phone whose authority ended during the stop's
//   grace; an unhandled request type leaves no registration behind.
// `manager-routes3` (C4, the pending-text note): a Sign in with ChatGPT
//   activation chosen against a basis the store left after the basis was
//   checked is not applied, at once or from the waiting slot; two requests
//   at once each get their own reply text.
// `manager-upgrade-revoked` (C2): a phone's `/upgrade` whose phone is
//   removed while the update is checked, downloaded, staged or waits for the
//   other assistants installs nothing and reaches no exec; once the swap has
//   begun it finishes. A local manifest and disposable pair run through
//   the coordinator, the journal and the real pre-exec settlement hook.
//
// Busy is reported by the route barrier's test seam (no turn runs, so no
// model is asked anything). `S8R2_ONLY` (labels, comma separated)
// runs only the named sections (the old-code evidence runs each alone).

extension PhoneManagerLab {
    private func r2Want(_ label: String) -> Bool {
        guard let only = ProcessInfo.processInfo.environment["S8R2_ONLY"], !only.isEmpty else { return true }
        return only.split(separator: ",").map(String.init).contains(label)
    }

    /// The route barrier as the selftest drives it: busy while `busy`, the
    /// first attempt held on `hold` when one is set.
    @MainActor
    final class BarrierControl {
        var busy = false
        var hold: LifeGate?
        var held = false
        var attempts = 0
        func install() {
            ConversationManager.routeBarrierAttemptForTesting = { [self] began in
                attempts += 1
                if let gate = hold, !held { held = true; await gate.wait() }
                return busy ? false : began
            }
        }
        static func remove() { ConversationManager.routeBarrierAttemptForTesting = nil }
    }

    /// The menu wiring of `manager-routes2`: fake probes and host listings.
    private func r2Environment() {
        PhoneRoutes.environmentForTesting = { env in
            env.probe = { _ in ["ok": true] }
            env.openRouterHosts = { _, _ in
                .success([OpenRouterProviderPin.Endpoint(providerName: "Together", tag: "together", promptUSDPerM: 0.1, completionUSDPerM: 0.2,
                                                         cacheReadUSDPerM: nil, contextLength: 131072, uptimeLast30m: 99.9, status: 0)])
            }
        }
    }

    private func r2Cleanup() {
        PhoneRoutes.environmentForTesting = nil
        PhoneRoutes.beforeStepForTesting = nil
        BarrierControl.remove()
        SIWCFlow.afterBasisForTesting = nil
        MenuWorkflow.afterPerformForTesting = nil
        SettingsClient.inProcessOwner = nil
        SettingsClient.inProcessWriter = nil
    }

    /// OpenRouter in use (a model with no host choice), and, when `siwc`,
    /// a saved Sign in with ChatGPT selection too. Nothing runs a turn.
    private func r2OpenRouterFixture(_ label: String, _ manager: ConversationManager, siwc: Bool, saved: [String: String]) async -> Bool {
        if siwc {
            guard await rsSIWCFixture(label, legacy: false, active: false, saved: saved) else { return false }
        }
        await sgSaveOpenRouter(model: "x-ai/grok-5-fast", activate: true)
        await manager.phoneRoutes.prepareForTesting()
        return ProviderProfiles.activeProfile() == .openrouter && ProviderProfiles.configuredEffort(.openrouter) == "high"
            && (!siwc || SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()))
    }

    /// Another writer changes only the OpenRouter host of the model in use
    /// (under the settings token, as `/orprovider` or the page would). True
    /// when the phone's `basis` moved.
    func r2HostEdit(_ manager: ConversationManager) async -> Bool {
        guard let token = await manager.settingsWriter.gate.acquire() else { return false }
        defer { manager.settingsWriter.gate.release(token) }
        var store = KeychainHelper.loadSnapshot()
        let before = PhoneRoute.current(store).basis
        let model = OpenRouterPinMap.effectiveORModel(store) ?? "x-ai/grok-5-fast"
        var map = OpenRouterPinMap.state(store).map ?? .fresh(iid: OpenRouterPinMap.newIID())
        map.models[model] = .init(hosts: ["parasail"], by: .user, at: OpenRouterPinMap.timestamp(Date()))
        guard (try? OpenRouterPinMap.store(map, into: &store)) != nil, let value = store[OpenRouterPinMap.storageKey],
              (try? KeychainHelper.save(key: OpenRouterPinMap.storageKey, value: value)) != nil else { return false }
        return PhoneRoute.current().basis != before && before != nil
    }

    // MARK: manager-authority2

    func s8Authority2() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer { r2Cleanup() }
        if r2Want("AU6") { await auStaging("AU6", siwc: false, revoke: true) }
        if r2Want("AU7") { await auStaging("AU7", siwc: true, revoke: true) }
        if r2Want("AU8") { await auStaging("AU8", siwc: false, revoke: false) }
        if r2Want("AU9") { await auStopGrace("AU9", revoke: true) }
        if r2Want("AU10") { await auStopGrace("AU10", revoke: false) }
        if r2Want("TR1") { await trUnhandled() }
        // (Codex round 3: the repeated stop.)
        if r2Want("AU11") { await auRepeatStop("AU11", revoke: true) }
        if r2Want("AU12") { await auRepeatStop("AU12", revoke: false) }
    }

    /// AU6–AU8 (C1): a route change waits for the route barrier; the
    /// assistant is busy, so the writer would save it as waiting. The phone
    /// link is stopped and recovered during that wait (the settings writer's
    /// gate stays open), or, for the control AU8, nothing happens.
    private func auStaging(_ label: String, siwc: Bool, revoke: Bool) async {
        let saved = KeychainHelper.loadSnapshot()
        r2Environment()
        defer { r2Cleanup() }
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("\(label) a phone paired", false); return }
        rsOwner(manager)
        guard await r2OpenRouterFixture(label, manager, siwc: siwc, saved: saved) else {
            log.check("\(label) OpenRouter in use\(siwc ? ", a Sign in with ChatGPT selection saved" : "")", false); await sgRestore(saved); return
        }
        let requests0 = requests
        let control = BarrierControl()
        let gate = LifeGate()
        control.busy = true
        control.hold = gate
        control.install()
        let pending0 = (try? Data(contentsOf: SettingsPendingStore.url))?.base64EncodedString() ?? "none"
        let revoked0 = service.requestsRevokedForTesting
        let id = label.lowercased()
        let change: [LinkJSON.Member] = siwc ? [.init("provider", .string("chatgpt"))] : [.init("effort", .string("low"))]
        await sgRoute(phone, id, change)
        let held = await transportEventually(15) { gate.hasEntered }
        var back = true
        if revoke {
            await manager.stopPhoneLink()
            manager.startPhoneLinkIfPaired()
            back = await transportEventually(20) { await phone.simulator.snapshot().reconciled && (manager.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
        }
        gate.release()
        _ = await transportEventually(15) { service.requestsInFlightForTesting <= 0 }
        await transportPause(0.5)
        let pendingAfter = (try? Data(contentsOf: SettingsPendingStore.url))?.base64EncodedString() ?? "none"
        let result = auResults(phone, id).first
        // The assistant is idle again: whatever is waiting is applied now.
        control.busy = false
        manager.kickSettingsApply()
        await transportPause(1.5)
        _ = await transportEventually(10) { !manager.settingsChangesStaged() }
        let effort = ProviderProfiles.configuredEffort(.openrouter)
        let active = ProviderProfiles.activeProfile()
        let what = siwc ? "ChatGPT chosen while its saved selection is Sign in with ChatGPT" : "an OpenRouter effort change"
        if revoke {
            log.check("\(label) \(what), sent while Briglia is busy and held while the writer asks for the route barrier, while the phone link is stopped and recovered: when the writer is told Briglia is busy it saves nothing as waiting (the waiting settings are the same bytes), nothing is applied when Briglia is idle again (\(siwc ? "OpenRouter still in use" : "the effort still `high`")), no `ok` result is shown, the request was revoked, and no model was asked anything",
                      held && pendingAfter == pending0 && !(result?.ok ?? false)
                        && (siwc ? active == .openrouter : effort == "high") && service.requestsRevokedForTesting > revoked0
                        && requests == requests0 && !manager._testIsActive,
                      "held \(held) back \(back) pending same \(pendingAfter == pending0) result \(String(describing: result)) effort \(effort ?? "none") active \(active?.rawValue ?? "none") revoked \(revoked0)→\(service.requestsRevokedForTesting) requests \(requests0)→\(requests)")
        } else {
            log.check("\(label) (control) \(what), sent while Briglia is busy and held at the route barrier with nothing else happening: it is saved as waiting (`pending`) and applied when Briglia is idle again; no model was asked anything",
                      held && pendingAfter != pending0 && result?.ok == true && result?.code == "pending" && effort == "low"
                        && requests == requests0 && !manager._testIsActive,
                      "held \(held) pending changed \(pendingAfter != pending0) result \(String(describing: result)) effort \(effort ?? "none") requests \(requests0)→\(requests)")
        }
        await sgRestore(saved)
    }

    /// AU9–AU10 (C3): a phone's `stop` of a turn (on the local test model)
    /// that outlasts the grace. During the grace its phone is removed and
    /// another one paired (AU9), or nothing happens (the control AU10).
    private func auStopGrace(_ label: String, revoke: Bool) async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("\(label) a phone paired", false); return }
        let turn = LifeGate()
        ConversationManager.beforeFinalDeliveryForTesting = { @MainActor in await turn.wait() }
        defer {
            ConversationManager.beforeFinalDeliveryForTesting = nil
            ConversationManager.stopGraceEndedForTesting = nil
        }
        let local = rsLocalModel()
        h.server.script([MidturnHarness.chatText("\(label) the answer of the stopped turn")])
        // (A turn the phone started, as SG14's: held before its final
        // delivery, it is still running for `/stop`.)
        _ = try? await phone.simulator.say("\(label) typed on the phone")
        let running = await transportEventually { turn.hasEntered }
        final class During: @unchecked Sendable { var removed = false; var other: TransportPhone?; var series = -1 }
        let during = During()
        ConversationManager.stopGraceEndedForTesting = { [self] in
            ConversationManager.stopGraceEndedForTesting = nil
            during.series = manager.noticeSeriesRegistry.count
            guard revoke else { return }
            during.removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
            during.other = await pair(manager)
        }
        let id = label.lowercased()
        await sgStop(phone, id)
        // The stop's grace ended (its hook ran), then its request ended.
        let graced = await transportEventually(30) { during.series >= 0 }
        let decided = await transportEventually(30) { graced && service.requestsInFlightForTesting <= 0 }
        let seriesAfterDecision = manager.noticeSeriesRegistry.count
        // The stopped turn ends now, under the stop's own rules.
        ConversationManager.beforeFinalDeliveryForTesting = nil
        turn.release()
        let idle = await manager._testAwaitIdle(timeout: 20)
        await transportPause(1.5)
        // (The hold is after the turn's final save: its answer is in the
        // history; it must never be shown.)
        let answer = "\(label) the answer of the stopped turn"
        let answered = (phone.reports.shown + (during.other?.reports.shown ?? [])).contains { $0.text == answer }
        if revoke {
            let shownB = during.other?.reports.shown.map(\.text) ?? []
            log.check("\(label) a phone's `stop` of a turn (on the local test model) that outlasts the grace, whose phone is removed and another paired during the grace: no follow-up series is made for it, the newly paired phone is shown neither the \"still finishing\" reply nor the completion, the old phone no result, and the stopped turn ends under the stop's rules (its answer is never shown)",
                      local && running && decided && during.removed && during.other != nil && seriesAfterDecision == during.series
                        && !shownB.contains { $0.hasPrefix("⛔") || $0.hasPrefix("✅") } && auResults(phone, id).isEmpty && idle && !answered,
                      "local \(local) running \(running) decided \(decided) removed \(during.removed) other \(during.other != nil) series \(during.series)→\(seriesAfterDecision) B shown \(shownB.map { $0.prefix(50) }) results \(auResults(phone, id)) idle \(idle) answered \(answered)")
        } else {
            let shown = phone.reports.shown.map(\.text)
            let result = auResults(phone, id).first
            let still = result?.lines.contains { $0.hasPrefix("⛔") && $0.contains("still finishing") } ?? false
            log.check("\(label) (control) a phone's `stop` of a turn (on the local test model) that outlasts the grace, with nothing changing during the grace: its follow-up series is made, the phone is shown the result (\"still finishing\") and then the completion; the stopped answer is never shown",
                      local && running && decided && seriesAfterDecision == during.series + 1 && result?.ok == true && still
                        && shown.contains { $0.hasPrefix("✅") } && idle && !answered,
                      "local \(local) running \(running) decided \(decided) series \(during.series)→\(seriesAfterDecision) result \(String(describing: result)) shown \(shown.map { $0.prefix(50) }) idle \(idle) answered \(answered)")
        }
    }

    /// TR1 (the registration note): a typed request this stage does not
    /// handle is settled as before and leaves no request registered.
    private func trUnhandled() async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("TR1 a phone paired", false); return }
        let live0 = service.liveRequestsForTesting
        if let request = PhoneChannelSelftest.laterRequest("tr1") { _ = try? await phone.simulator.request(request) }
        let refused = await transportEventually {
            phone.reports.reports.contains {
                if case .outcome(let id, let state, _, _, _) = $0 { return id == "tr1" && state == "result" }
                return false
            }
        }
        await transportPause(0.4)
        log.check("TR1 a typed request settled in the step it is admitted (since S11 `push_register`) leaves no request registered with the host",
                  refused && live0 == 0 && service.liveRequestsForTesting == 0,
                  "settled \(refused) live \(live0)→\(service.liveRequestsForTesting)")
    }

    // MARK: manager-routes3

    func s8Routes3() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer { r2Cleanup() }
        if r2Want("RS14") { await rsBasisAfterCheck("RS14", edit: true) }
        if r2Want("RS15") { await rsBasisAfterCheck("RS15", edit: false) }
        if r2Want("RS16") { await rsBasisStaged() }
        if r2Want("RS17") { await rsPendingText() }
    }

    /// RS14–RS15 (C4): ChatGPT chosen from the phone (OpenRouter in use, a
    /// Sign in with ChatGPT selection saved), held after its basis was
    /// checked; another writer then changes only OpenRouter's host for the
    /// model in use (RS14), or nothing happens (the control RS15).
    private func rsBasisAfterCheck(_ label: String, edit: Bool) async {
        let saved = KeychainHelper.loadSnapshot()
        r2Environment()
        defer { r2Cleanup() }
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("\(label) a phone paired", false); return }
        rsOwner(manager)
        guard await r2OpenRouterFixture(label, manager, siwc: true, saved: saved) else {
            log.check("\(label) OpenRouter in use, a Sign in with ChatGPT selection saved", false); await sgRestore(saved); return
        }
        let requests0 = requests
        let gate = LifeGate()
        final class Once: @unchecked Sendable { var held = false }
        let once = Once()
        SIWCFlow.afterBasisForTesting = { if !once.held { once.held = true; await gate.wait() } }
        let expectHadBasis = PhoneRoute.current().basis != nil
        let id = label.lowercased()
        await sgRoute(phone, id, [.init("provider", .string("chatgpt"))])
        let held = await transportEventually(15) { gate.hasEntered }
        let moved = edit ? await r2HostEdit(manager) : true
        gate.release()
        let result = await sgAwaitResult(phone, id)
        await transportPause(0.4)
        let active = ProviderProfiles.activeProfile()
        var siwcRoute = false
        if case .siwc = ChatGPTRoute.resolve(stored: KeychainHelper.loadSnapshot()) { siwcRoute = true }
        if edit {
            log.check("\(label) ChatGPT chosen from the phone while OpenRouter runs (its `expect` names OpenRouter's host basis), held after its basis was checked while another writer changes only OpenRouter's host for the model in use: it is refused `stale` and nothing is switched (OpenRouter still in use, the Sign in with ChatGPT selection still only saved); no model was asked anything",
                      expectHadBasis && held && moved && result?.ok == false && result?.code == "stale" && active == .openrouter
                        && SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()) && requests == requests0 && !manager._testIsActive,
                      "basis in expect \(expectHadBasis) held \(held) moved \(moved) result \(String(describing: result)) active \(active?.rawValue ?? "none") requests \(requests0)→\(requests)")
        } else {
            log.check("\(label) (control) the same request held after its basis was checked with nothing changing meanwhile: applied, ChatGPT on Sign in with ChatGPT in use; no model was asked anything",
                      expectHadBasis && held && result?.ok == true && result?.code == "applied" && active == .chatgpt && siwcRoute
                        && requests == requests0 && !manager._testIsActive,
                      "basis in expect \(expectHadBasis) held \(held) result \(String(describing: result)) active \(active?.rawValue ?? "none") siwc \(siwcRoute) requests \(requests0)→\(requests)")
        }
        await sgRestore(saved)
    }

    /// RS16 (C4 through the waiting slot): the same request while Briglia
    /// is busy is saved as waiting; another writer then changes only
    /// OpenRouter's host for the model in use; when Briglia is idle again
    /// the waiting activation is not applied.
    private func rsBasisStaged() async {
        let saved = KeychainHelper.loadSnapshot()
        r2Environment()
        defer { r2Cleanup() }
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS16 a phone paired", false); return }
        rsOwner(manager)
        guard await r2OpenRouterFixture("RS16", manager, siwc: true, saved: saved) else {
            log.check("RS16 OpenRouter in use, a Sign in with ChatGPT selection saved", false); await sgRestore(saved); return
        }
        let requests0 = requests
        let control = BarrierControl()
        control.busy = true
        control.install()
        await sgRoute(phone, "rs16", [.init("provider", .string("chatgpt"))])
        let result = await sgAwaitResult(phone, "rs16")
        let waiting = manager.settingsChangesStaged()
        let results0 = (try? SettingsPendingStore.read())?.lastResults.count ?? 0
        let moved = await r2HostEdit(manager)
        control.busy = false
        manager.kickSettingsApply()
        await transportPause(1.5)
        let drained = await transportEventually(10) { !manager.settingsChangesStaged() }
        let active = ProviderProfiles.activeProfile()
        // (Codex round 3 note) The waiting slot is gone, and its final
        // result is recorded: dropped as superseded, nothing applied.
        let newResults = ((try? SettingsPendingStore.read())?.lastResults ?? []).dropFirst(results0)
        // (Dropped either when the host edit superseded it in the slot, or
        // by the writer's conflict check when idle applied it: both say the
        // settings changed; never `applied`.)
        let dropped = newResults.contains { $0.state == "dropped" && ($0.message == SettingsWriter.supersededMessage || ($0.message ?? "").hasPrefix("Your settings changed elsewhere")) }
        let appliedAny = newResults.contains { $0.state == "applied" }
        log.check("RS16 ChatGPT chosen from the phone while Briglia is busy is saved as waiting (`pending`); when another writer then changes only OpenRouter's host for the model in use, the waiting slot is emptied, its recorded result is `dropped` (superseded or refused as changed) and none `applied`, and the activation is not applied when Briglia is idle again (OpenRouter still in use, the selection still only saved); no model was asked anything",
                  result?.ok == true && result?.code == "pending" && waiting && moved && drained && dropped && !appliedAny && active == .openrouter
                    && SIWCSelection.selectsSIWC(KeychainHelper.loadSnapshot()) && requests == requests0 && !manager._testIsActive,
                  "result \(String(describing: result)) waiting \(waiting) moved \(moved) drained \(drained) new results \(newResults.map { "\($0.state):\($0.message?.prefix(30) ?? "")" }) active \(active?.rawValue ?? "none") requests \(requests0)→\(requests)")
        await sgRestore(saved)
    }

    /// RS17 (the pending-text note): an effort change saved as waiting is
    /// held after its step returned; meanwhile Briglia is idle again, the
    /// waiting change is applied, and a model change is applied at once.
    /// Each reply says what happened to its own request.
    private func rsPendingText() async {
        let saved = KeychainHelper.loadSnapshot()
        r2Environment()
        defer { r2Cleanup() }
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("RS17 a phone paired", false); return }
        rsOwner(manager)
        guard await r2OpenRouterFixture("RS17", manager, siwc: false, saved: saved) else {
            log.check("RS17 OpenRouter in use", false); await sgRestore(saved); return
        }
        let requests0 = requests
        let control = BarrierControl()
        control.busy = true
        control.install()
        let gate = LifeGate()
        final class Once: @unchecked Sendable { var held = false }
        let once = Once()
        MenuWorkflow.afterPerformForTesting = { action in
            if action == "effort", !once.held { once.held = true; await gate.wait() }
        }
        await sgRoute(phone, "rs17a", [.init("effort", .string("low"))])
        let held = await transportEventually(15) { gate.hasEntered }
        control.busy = false
        manager.kickSettingsApply()
        let appliedFirst = await transportEventually(10) { ProviderProfiles.configuredEffort(.openrouter) == "low" }
        await sgRoute(phone, "rs17b", [.init("model", .string("x-ai/grok-5"))])
        let second = await sgAwaitResult(phone, "rs17b")
        gate.release()
        let first = await sgAwaitResult(phone, "rs17a")
        let note = "Saved. Briglia is busy with a task, so this change applies when it finishes"
        let firstText = first?.lines.joined(separator: " ") ?? ""
        let secondText = second?.lines.joined(separator: " ") ?? ""
        log.check("RS17 two route requests at once, one saved as waiting and one applied at once: the waiting one's reply says it was saved to apply when Briglia finishes, the applied one's does not; each code is its own (`pending`, `applied`); no model was asked anything",
                  held && appliedFirst && first?.code == "pending" && firstText.contains(note)
                    && second?.code == "applied" && !secondText.contains(note) && requests == requests0,
                  "held \(held) applied first \(appliedFirst) first \(String(describing: first)) second \(String(describing: second)) requests \(requests0)→\(requests)")
        await sgRestore(saved)
    }

    // MARK: manager-upgrade-revoked (C2)

    private enum XRHold { case check, download, stage, readiness, locked, swap }

    func s8UpgradeRevoked() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        // An exec reached here would end the process: it is recorded and
        // held for good (the selftest never releases it).
        let never = LifeGate()
        let exec = XRExecCount()
        ConversationManager.phoneBeforeExecDrainForTesting = { exec.reached += 1; await never.wait() }
        let log = self.log
        UpgradeService.restartInterceptForTesting = {
            log.check("XR the exec itself was not reached", false)
            fflush(stdout)
            exit(1)
        }
        defer {
            ConversationManager.phoneBeforeExecDrainForTesting = nil
            ConversationManager.upgradeFetchForTesting = nil
            UpgradeService.restartInterceptForTesting = nil
            UpgradeService.checkOverrideForTesting = nil
            UpgradeService.installOverrideForTesting = nil
            UpgradeService.stageOverrideForTesting = nil
            UpgradeService.swapStartedForTesting = nil
            UpgradeCoordinator.runOverrideForTesting = nil
        }
        if r2Want("XR1") { await xrRun("XR1", coordinated: false, hold: .check, exec: exec) }
        if r2Want("XR2") { await xrRun("XR2", coordinated: false, hold: .download, exec: exec) }
        if r2Want("XR3") { await xrRun("XR3", coordinated: true, hold: .check, exec: exec) }
        if r2Want("XR4") { await xrRun("XR4", coordinated: true, hold: .stage, exec: exec) }
        if r2Want("XR5") { await xrRun("XR5", coordinated: true, hold: .readiness, exec: exec) }
        if r2Want("XR8") { await xrRun("XR8", coordinated: false, hold: .locked, exec: exec) }
        if r2Want("XR9") { await xrRun("XR9", coordinated: true, hold: .locked, exec: exec) }
        // (Codex round 3 note: the real path's decision before the swap.)
        if r2Want("XR7") { xrRealSwapGuard() }
        // Last: it reaches the exec (held for good).
        if r2Want("XR6") { await xrRun("XR6", coordinated: false, hold: .swap, exec: exec) }
    }

    private func xrRun(_ label: String, coordinated: Bool, hold: XRHold, exec: XRExecCount) async {
        let execCount: () -> Int = { exec.reached }
        if coordinated { setenv(AssistantProfile.experimentalKey, "1", 1) }
        defer { if coordinated { unsetenv(AssistantProfile.experimentalKey) } }
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("\(label) a phone paired", false); return }
        let marker = StoragePaths.dataRoot.appendingPathComponent("upgrade_restart.json")
        try? FileManager.default.removeItem(at: marker)
        let gate = LifeGate()
        let clock = UpgradeIntentSelftest.Clock()
        guard let fixture = try? UpgradeIntentSelftest.Fixture(manager, clock: clock, coordinated: coordinated) else {
            log.check("\(label) private install", false)
            return
        }
        defer { fixture.finish() }
        final class Steps: @unchecked Sendable {
            var downloads = 0, stages = 0
            var probing = false
            private let lock = NSLock()
            private var entries = 0, installs = 0
            func observe(_ event: String) {
                lock.lock(); defer { lock.unlock() }
                if event == "coordinator" { entries += 1 }
                if event == "installing" { installs += 1 }
            }
            var ran: Bool { lock.lock(); defer { lock.unlock() }; return entries > 0 }
            var publications: Int { lock.lock(); defer { lock.unlock() }; return installs }
        }
        let steps = Steps()
        ConversationManager.upgradeFetchForTesting = {
            if hold == .check { await gate.wait() }
            return UpgradeIntentSelftest.manifest()
        }
        let staged = fixture.staged
        UpgradeService.stageOverrideForTesting = { _ in
            steps.downloads += 1
            if hold == .download { await gate.wait() }
            steps.stages += 1
            if hold == .stage { await gate.wait() }
            return staged
        }
        manager.upgradeEventForTesting = { event in
            if event == "probe" { steps.probing = true }
            if event == "ready" {
                if hold == .readiness { await gate.wait() }
            }
        }
        let installed = DispatchSemaphore(value: 0)
        UpgradeService.swapHookForTesting = { event, _ in
            steps.observe(event)
            if (event == "installing" && hold == .swap) || (event == "locked" && hold == .locked) {
                Task { await gate.wait(); installed.signal() }
                _ = installed.wait(timeout: .now() + 15)
            }
        }
        let exec0 = execCount()
        let id = label.lowercased()
        let isCoordinated = CoordinationMode.active
        await sgCommand(phone, id, "/upgrade")
        let answer = await sgAwaitResult(phone, id)
        let settled = receiptsOpen().map { $0.open == 0 && $0.behind == 0 } ?? false
        log.check("\(label)a the phone got its one settled admission result before any download",
                  settled && answer?.ok == true && answer?.lines.joined().contains("waiting") == true
                    && steps.downloads == 0 && steps.stages == 0 && !gate.hasEntered)
        fixture.start()
        let held = await transportEventually(15) { gate.hasEntered }
        let removed: Bool
        if manager.admissionPaused {
            // The management surface is closed. Drive persisted revocation
            // directly while the real placement lock is held.
            removed = service.pairedPhones()?.first.map { service.unpair($0.key) == .taken } ?? false
        } else {
            removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        }
        gate.release()
        let finished = await transportEventually(12) {
            guard let view = UpgradeIntentStore.live.read(now: clock.now).value else { return false }
            return view.active == nil || execCount() > exec0
        }
        let swaps = steps.publications
        let barrier = UpgradeBarrier.current()
        let committed = barrier?.state == .committed
        let expected = UpgradeBarrier.identity(binary: staged.binary, bundle: staged.bundle)
        let active = UpgradeIntentStore.live.read(now: clock.now).value?.active
        let exactCommit = expected != nil && fixture.installed == expected && active?.evidence?.pair == expected
            && active?.evidence?.executable == fixture.executable.path && active?.steps.first?.state == .restartPending
            && committed && barrier?.id == active?.barrierID && barrier?.intentID == active?.id
            && barrier?.committedBinarySHA256 == expected?.binarySHA256
            && UpgradeBarrier.validatedInstalled(executable: fixture.executable)?.sequence == staged.sequence
        let execs = execCount() - exec0
        let markerWritten = FileManager.default.fileExists(atPath: marker.path)
        let where_ = ["XR1": "while the update is checked", "XR2": "while it is downloaded", "XR3": "while the update is checked",
                      "XR4": "while it is staged", "XR5": "while the other assistants are waited for", "XR6": "after the swap began"][label] ?? label
        let path = coordinated ? "`/upgrade` coordinated" : "`/upgrade` on one assistant"
        if hold == .swap {
            log.check("\(label) (control) a phone's \(path) whose phone is removed \(where_) finishes as it began: the swap completes, the restart marker is written and the exec is reached",
                      isCoordinated == coordinated && held && removed && finished && swaps == 1 && exactCommit && markerWritten && execs == 1
                        && auResults(phone, id).count == 1,
                      "coordinated \(isCoordinated) held \(held) removed \(removed) swaps \(swaps) marker \(markerWritten) execs \(execs)")
        } else {
            // What follows the wait it was removed in does not start: no
            // download after the check (XR1), no swap after the download
            // (XR2), no staging after the check (XR3), no coordinator after
            // the staging (XR4), no commit after the wait for the others (XR5).
            let after: Bool
            let afterText: String
            switch label {
            case "XR1": after = steps.downloads == 0; afterText = "nothing is downloaded"
            case "XR2": after = steps.downloads == 1 && !steps.probing && swaps == 0; afterText = "the downloaded update is not swapped in"
            case "XR3": after = steps.stages == 0 && !steps.ran; afterText = "nothing is staged"
            case "XR4": after = steps.stages == 1 && !steps.probing && !steps.ran; afterText = "the coordinator is not started"
            default: after = steps.ran && !committed; afterText = "the coordinator commits nothing"
            }
            log.check("\(label) a phone's \(path) whose phone is removed \(where_) installs nothing and restarts nothing: \(afterText), no swap, no restart marker, no exec, and no second result is shown",
                      isCoordinated == coordinated && held && removed && finished && after && fixture.installed == fixture.old && swaps == 0 && !committed && !markerWritten && execs == 0
                        && auResults(phone, id).count == 1,
                      "coordinated \(isCoordinated) held \(held) removed \(removed) downloads \(steps.downloads) stages \(steps.stages) swaps \(swaps) coordinator ran \(steps.ran) committed \(committed) marker \(markerWritten) execs \(execs) results \(auResults(phone, id))")
        }
        _ = manager.cancelUpdates(stopped: true)
        try? FileManager.default.removeItem(at: marker)
    }
}

/// How many times a `manager-upgrade-revoked` section reached the exec.
final class XRExecCount: @unchecked Sendable { var reached = 0 }
