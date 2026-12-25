import BrigliaLink
import Foundation

// Stage S9b, correction round 1 (Codex S9b round 1, C1–C3): checks added to
// the groups `manager-signin` (SI11–SI13), `manager-remove` (RM12, RM13) and
// `manager-siwcnotice` (SN11–SN13).
//
// C1: a phone's `siwc finish` carries its request's authority to the save's
// last write-free decision and to the activation's decision. SI11 holds the
// settings token so the save waits for it (Codex's recipe); SI12 removes the
// phone at the very start of the activation's commit, so nothing but the
// decision-point check can refuse it; SI13 is the control (the same seams,
// nobody removed: saved and switched). (Stage S10 removed the 50 ms watcher
// that also cancelled the sign-in, Codex S9b round 2, Q8; these checks no
// longer set or wait for it.)
// C2: RM12, only the replacement's settings change before the capture.
// Q9: RM13, a waiting removal dropped by a later route write.
// C3: SN11, SN12, a notice and the invitation whose outbox save failed are
// not marked and are sent after a restart of the link; SN13, the plan pass
// and the host's queue do not both send a notice whose save failed.

/// Mutable state shared with a seam closure (selftests only).
final class SIRound1Box: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}

/// A phone's right to go on, for SI14 to SI20: the next looks meet a file
/// in use, and the one after them finds the phone, or that it was removed.
final class SIRight: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = 0
    private var gone = false
    private var met = 0

    func hold(_ looks: Int, removed: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        busy = looks
        gone = removed
    }
    /// How many looks met a file in use.
    var inUse: Int { lock.lock(); defer { lock.unlock() }; return met }

    func look() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard busy > 0 else { return !gone }
        busy -= 1
        met += 1
        throw PhonePrivateFile.Unknown(busy: true)
    }
}

extension PhoneManagerLab {
    /// Records of the official store (the logins saved).
    func siLoginRecords() -> Int { ((try? SIWCStore.resolved().readTokens()) ?? nil)?.records.count ?? 0 }

    /// A paired phone and a sign-in it started, waiting for its address.
    private func siStarted(_ manager: ConversationManager, _ tag: String) async -> (phone: TransportPhone, attempt: String, address: String)? {
        guard let phone = await pair(manager) else { log.check("\(tag) a phone paired", false); return nil }
        await kpSend(phone, siSignIn("\(tag.lowercased())a", "start"))
        let started = await kpAwait(phone, "\(tag.lowercased())a")
        guard let attempt = siState(started, "attempt"), let url = siState(started, "url") else { log.check("\(tag) a sign-in started", false); return nil }
        return (phone, attempt, SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: "\(tag)-CODE"))
    }

    private func siSettled(_ manager: ConversationManager) async -> Bool {
        await transportEventually(15) { (manager.phoneLink?.requestsInFlightForTesting ?? 0) == 0 && !SIWCFlow.shared.isWaiting
            && !["finishing", "cancelling"].contains(SIWCFlow.shared.status.state) }
    }

    func s9bSignInRound1(_ saved: [String: String]) async {
        await siClean(saved); await siSaveWindow(saved)
        await siClean(saved); await siActivationWindow(saved, remove: true)
        await siClean(saved); await siActivationWindow(saved, remove: false)
        SIWCFlow.shared.commitActivation = { await SettingsClient.commit($0, stillValid: $1) }
        await siInUse(saved)
        await siClean(saved)
    }

    /// How a `finish` ended.
    private struct SIEnd {
        var code = "none"
        var logins = 0
        var codes = 0
        var switches = 0
        var inUse = 0
        var revoked = 0
        var route = "none"
        var text: String {
            "result \(code) logins +\(logins) codes \(codes) switches \(switches) in use \(inUse) revoked \(revoked) route \(route)"
        }
    }

    /// A phone's sign-in from `start` to the end of its `finish`, with
    /// `right` as the phone's permission. The steps run once the login was
    /// fetched, before and after it is saved, and when Briglia is about to
    /// switch to it for the first time.
    private func siFinish(_ id: String, _ right: SIRight,
                          fetched: @escaping @Sendable () -> Void = {},
                          saving: @escaping @MainActor @Sendable (_ attempt: String, _ other: PhoneSignIn) async -> Void = { _, _ in },
                          saved: @escaping @Sendable () -> Void = {},
                          switching: @escaping @Sendable () -> Void = {}) async -> SIEnd {
        var end = SIEnd()
        let manager = await fresh()
        let codes = SICodes()
        let switches = SICodes()
        let fake = siFlow(manager, codes)
        let flow = SIWCFlow.shared
        var entropy = SystemEntropy()
        let permission = PhonePermission(handoff: { commit in
            guard (try? right.look()) == true else { return false }
            commit()
            return true
        }, look: { try right.look() })
        let context = PhoneRequestContext(device: LinkSecretKey.generate(entropy: &entropy).publicKey, requestID: id,
                                          pairingGeneration: 1, wipeGeneration: 1,
                                          validity: PhoneRequestValidity(permission: permission))
        let signIn = PhoneSignIn(manager: manager, context: context)
        guard let start = siSignIn("\(id)a", "start") else { return end }
        let started = await signIn.run(start)
        guard started.code == "waiting", let attempt = flow.status.pending, let url = flow.status.url,
              let finish = siSignIn(id, "finish", address: SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: "\(id)-CODE"),
                                    attempt: attempt) else {
            end.code = "not started: \(started.code)"
            return end
        }
        let before = siLoginRecords()
        let exchange = flow.exchange
        flow.exchange = { (one: SIWCSignIn, two: SIWCAttempt, code: String, client: String) async throws -> SIWCSignInResult in
            let result = try await exchange(one, two, code, client)
            fetched()
            return result
        }
        flow.writer = SIWCWriterAccess(run: { body in
            await saving(attempt, signIn)
            let refusal = await SIWCWriterAccess.live.run(body)
            saved()
            return refusal
        })
        flow.commitActivation = { change, check in
            switches.add("switch")
            if switches.all.count == 1 { switching() }
            return await SettingsClient.commit(change, stillValid: check)
        }
        end.code = await signIn.run(finish).code
        flow.writer = .live
        flow.commitActivation = { await SettingsClient.commit($0, stillValid: $1) }
        end.logins = siLoginRecords() - before
        end.codes = codes.all.count
        end.switches = switches.all.count
        end.inUse = right.inUse
        end.revoked = fake.revoked.count
        end.route = KeychainHelper.load(key: ChatGPTRoute.routeKey) ?? "none"
        return end
    }

    /// SI14 to SI20: the list of assistants, which says whether the phone is
    /// still allowed, is in use at the moment it is looked at.
    private func siInUse(_ saved: [String: String]) async {
        func applied(_ label: String, _ end: SIEnd, inUse: Int, switches: Int = 1) {
            log.check(label, end.code == "applied" && end.logins == 1 && end.codes == 1 && end.revoked == 0
                        && end.route == "siwc" && end.inUse == inUse && end.switches == switches, end.text)
        }
        await siClean(saved)
        let one = SIRight()
        applied("SI14 the list is in use right after ChatGPT gave the login: the sign-in goes on, the login is saved once and Briglia switches to it",
                await siFinish("si14", one, fetched: { one.hold(2) }), inUse: 2)

        await siClean(saved)
        let two = SIRight()
        applied("SI15 the same right before the login is saved",
                await siFinish("si15", two, saving: { _, _ in two.hold(2) }), inUse: 2)

        await siClean(saved)
        let three = SIRight()
        applied("SI16 the same right after the login was saved",
                await siFinish("si16", three, saved: { three.hold(2) }), inUse: 2)

        await siClean(saved)
        let four = SIRight()
        applied("SI17 the same when Briglia is about to switch to the login: only the switch is made again",
                await siFinish("si17", four, switching: { four.hold(1) }), inUse: 1, switches: 2)

        // The list stays in use until the sign-in was cancelled.
        await siClean(saved)
        let five = SIRight()
        let refused = SIRound1Box()
        let cancelled = await siFinish("si18", five, saving: { (attempt: String, other: PhoneSignIn) in
            five.hold(Int.max)
            Task { @MainActor in
                if let start = try? ControlMessage(.signIn, [.init("id", .string("si18b")), .init("action", .string("start"))]) {
                    // This request's own first look must not wait.
                    let free = PhoneSignIn(manager: other.manager, context: PhoneRequestContext(
                        device: other.context.device, requestID: "si18b", pairingGeneration: 1, wipeGeneration: 1,
                        validity: PhoneRequestValidity()))
                    refused.value = await free.run(start).code == "already_waiting"
                }
                let ending = Task { @MainActor in _ = await SIWCFlow.shared.cancelAttempt(attempt) }
                await transportPause(0.3)
                five.hold(0)
                await ending.value
            }
        })
        log.check("SI18 the sign-in is cancelled while its save waits for the list: a second sign-in is refused until then, no login is saved, the one ChatGPT gave is withdrawn and Briglia is not switched",
                  refused.value && cancelled.code == "cancelled" && cancelled.logins == 0 && cancelled.codes == 1
                    && cancelled.revoked == 1 && cancelled.switches == 0 && cancelled.route != "siwc" && cancelled.inUse > 1,
                  "second refused \(refused.value) \(cancelled.text)")

        await siClean(saved)
        let six = SIRight()
        let removed = await siFinish("si19", six, saving: { _, _ in six.hold(3, removed: true) })
        log.check("SI19 the phone was removed meanwhile: once the list can be read, no login is saved and Briglia is not switched",
                  removed.code == "revoked" && removed.logins == 0 && removed.codes == 1 && removed.revoked == 1
                    && removed.switches == 0 && removed.route != "siwc" && removed.inUse == 3, removed.text)

        // Another program starts a sign-in in the same place.
        await siClean(saved)
        let seven = SIRight()
        let later = SICodes()
        let overtaken = await siFinish("si20", seven, saving: { _, _ in
            let next = SIWCFlow.shared.makeSignIn()
            guard let attempt = try? await next.start(port: 0, expectedClientId: nil) else { return }
            later.add(attempt.pending)
            seven.hold(2)
        })
        let waiting = ((try? SIWCStore.resolved().readTokens()) ?? nil)?.pendingLogin
        log.check("SI20 a later sign-in took this one's place while the list was in use: nothing is saved and the later one still waits",
                  overtaken.code == "refused" && overtaken.logins == 0 && overtaken.codes == 1 && overtaken.switches == 0
                    && overtaken.route != "siwc" && overtaken.inUse == 2 && later.all.count == 1 && waiting == later.all.first,
                  "\(overtaken.text) later \(later.all.count) still waits \(waiting != nil && waiting == later.all.first)")
        await SIWCActivity.shared.cancelOwned(store: SIWCStore.resolved().directory, pending: later.all.first)
    }

    /// SI11 (C1, the save): the save of a phone's `finish` waits for the
    /// settings token; meanwhile the phone is removed. Nothing may be saved
    /// after that.
    private func siSaveWindow(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        guard let (phone, attempt, address) = await siStarted(manager, "SI11") else { return }
        let before = siLoginRecords()
        guard let token = await manager.settingsWriter.gate.acquire() else { log.check("SI11 the settings token", false); return }
        await kpSend(phone, siSignIn("si11", "finish", address: address, attempt: attempt))
        let queued = await transportEventually(10) { manager.settingsWriter.gate.queued >= 1 && SIWCFlow.shared.status.state == "finishing" }
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        manager.settingsWriter.gate.release(token)
        let ended = await siSettled(manager)
        await transportPause(0.4)
        log.check("SI11 the phone that sent `finish` is removed while the save of its login waits for the settings token: the save's own decision refuses it, so no login is saved or published, Briglia is not switched and nobody is shown a result",
                  queued && removed && ended && siLoginRecords() == before && KeychainHelper.load(key: ChatGPTRoute.routeKey) != "siwc"
                    && rsLocalModel() && kpResults(phone, "si11").isEmpty,
                  "queued \(queued) removed \(removed) ended \(ended) logins \(before)→\(siLoginRecords()) route \(KeychainHelper.load(key: ChatGPTRoute.routeKey) ?? "none") outcome \(SIWCFlow.shared.status.outcome ?? "nil") results \(kpResults(phone, "si11"))")
    }

    /// SI12 (C1, the activation) and SI13 (the control): the activation's
    /// commit is entered and, at its start, the phone is removed (SI12) or
    /// not (SI13). Only the decision point can refuse SI12.
    private func siActivationWindow(_ saved: [String: String], remove: Bool) async {
        let label = remove ? "SI12" : "SI13"
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        guard let (phone, attempt, address) = await siStarted(manager, label) else { return }
        let removed = SIRound1Box()
        let entered = SIRound1Box()
        SIWCFlow.shared.commitActivation = { change, check in
            entered.value = true
            if remove {
                let ok = await MainActor.run { manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false }
                removed.value = ok
            }
            return await SettingsClient.commit(change, stillValid: check)
        }
        let before = siLoginRecords()
        await kpSend(phone, siSignIn(label.lowercased(), "finish", address: address, attempt: attempt))
        let ended = await siSettled(manager)
        await transportPause(0.4)
        let route = KeychainHelper.load(key: ChatGPTRoute.routeKey) ?? "none"
        if remove {
            log.check("SI12 the phone that sent `finish` is removed at the start of the activation's commit, after its login was saved: the activation's decision point refuses it (the login stays saved, Briglia is not switched to it) and nobody is shown a result",
                      entered.value && removed.value && ended && siLoginRecords() == before + 1 && route != "siwc" && rsLocalModel()
                        && kpResults(phone, "si12").isEmpty,
                      "entered \(entered.value) removed \(removed.value) ended \(ended) logins \(before)→\(siLoginRecords()) route \(route) outcome \(SIWCFlow.shared.status.outcome ?? "nil") results \(kpResults(phone, "si12"))")
        } else {
            let result = kpResults(phone, "si13").last
            log.check("SI13 control for SI11 and SI12: the same seams (the activation's commit wrapped), nobody removed: the login is saved and Briglia switches to it; the phone is told `applied`",
                      entered.value && ended && siLoginRecords() == before + 1 && route == "siwc" && result?.code == "applied",
                      "entered \(entered.value) ended \(ended) logins \(before)→\(siLoginRecords()) route \(route) result \(String(describing: result))")
            await sgRestore(saved)
        }
        SIWCFlow.shared.commitActivation = { await SettingsClient.commit($0, stillValid: $1) }
    }

    // MARK: manager-remove (round 1)

    func s9bRemoveRound1(_ saved: [String: String]) async {
        await siClean(saved); await rmReplacementChanged(saved)
        await siClean(saved); await rmWaitingDropped(saved)
    }

    /// RM12 (C2): OpenRouter in use, OpenCode Go configured with effort
    /// `high`; a removal of OpenRouter is held before its capture; another
    /// client saves OpenCode Go's effort `low` (not activated). The removal
    /// must not switch with the older `high`.
    private func rmReplacementChanged(_ saved: [String: String]) async {
        let manager = await fresh()
        guard await rmFixture(saved) != nil, let phone = await pair(manager) else { log.check("RM12 the fixture and a phone", false); return }
        await sgSaveOpenRouter(model: ProviderProfiles.openRouterSetupDefaultModel, activate: true)
        guard ProviderProfiles.activeProfile() == .openrouter,
              KeychainHelper.load(key: ProviderProfiles.opencodeReasoningEffortKey) == "high" else { log.check("RM12 OpenRouter in use, OpenCode Go at high", false); return }
        let hold = siHold("rm12")
        await kpSend(phone, siRemove("rm12", provider: "openrouter", revision: rmRevision(.openrouter)))
        let held = await transportEventually(10) { hold.entered }
        _ = await SetupAPICore.apply(["provider": ["profile": "opencode", "model": OpenCodeGo.defaultModel, "effort": "low", "activate": false] as [String: Any]],
                                     ownsLease: true)
        let low = KeychainHelper.load(key: ProviderProfiles.opencodeReasoningEffortKey) == "low"
        hold.released = true
        let result = await kpAwait(phone, "rm12")
        let effort = KeychainHelper.load(key: ProviderProfiles.opencodeReasoningEffortKey) ?? "none"
        let active = ProviderProfiles.activeProfile()?.rawValue ?? "none"
        // Either the switch uses the newer settings or the removal is
        // refused `stale`; never the older `high` written over `low`.
        let ok = (result?.code == "applied" && active == "opencode" && effort == "low" && kpOpenRouter() == nil)
            || (result?.code == "stale" && active == "openrouter" && effort == "low" && kpOpenRouter() != nil)
        log.check("RM12 only the replacement's settings change after the removal's basis was read (OpenCode Go's effort `high` → `low`, not activated): the removal of OpenRouter does not write the older `high` back; it switches with the newer settings or is refused `stale`",
                  held && low && ok, "held \(held) low \(low) result \(String(describing: result)) active \(active) effort \(effort)")
    }

    /// RM13 (Q9): the server in use is removed while a turn runs
    /// (`pending`); before idle another client writes a route setting that
    /// neither the removal nor its replacement uses: the waiting change is
    /// dropped (its preconditions no longer hold), nothing is removed.
    private func rmWaitingDropped(_ saved: [String: String]) async {
        let manager = await fresh()
        guard let loop = await rmFixture(saved, openCode: false), let phone = await pair(manager) else { log.check("RM13 the fixture and a phone", false); return }
        let unrelated = ProviderProfiles.openaiEffortKey
        guard SettingsKeyRoles.role(unrelated) == .route, KeychainHelper.load(key: ProviderProfiles.openaiApiKeyKey) == nil else {
            log.check("RM13 an unrelated route setting (the OpenAI API profile's effort, that profile not configured)", false); return
        }
        guard await kpBusyTurn(manager, "RM13") else { return }
        await kpSend(phone, siRemove("rm13", server: loop.id, revision: PhoneProviderEntry.revision(loop)))
        let pending = await kpAwait(phone, "rm13")
        let staged = ((try? SettingsPendingStore.read())?.slots.values.compactMap { $0.staged?.change } ?? []).count
        try? KeychainHelper.save(key: unrelated, value: KeychainHelper.load(key: unrelated) == "medium" ? "low" : "medium")
        _ = await manager._testAwaitIdle(timeout: 30)
        await transportPause(1.5)
        let left = ((try? SettingsPendingStore.read())?.slots.values.compactMap { $0.staged?.change } ?? []).count
        let kept = (ProviderServers.list() ?? []).contains(where: { $0.id == loop.id }) && rsLocalModel()
        log.check("RM13 a removal waiting for idle (`pending`) is dropped when another client writes a route setting meanwhile, one the removal and its replacement do not use: at idle nothing is removed or switched and no waiting change is left",
                  pending?.code == "pending" && staged == 1 && left == 0 && kept,
                  "\(String(describing: pending)) staged \(staged) left \(left) kept \(kept) active \(ProviderProfiles.activeProfile()?.rawValue ?? "none")")
        try? KeychainHelper.delete(key: unrelated)
        await sgRestore(saved)
    }

    // MARK: manager-siwcnotice (round 1)

    func s9bNoticesRound1(_ saved: [String: String]) async {
        await siClean(saved); await snNoticeSaveFailed(saved)
        await siClean(saved); await snInvitationSaveFailed(saved)
        await siClean(saved); await snNoticeOnce(saved)
    }

    /// Stops the phone link (what the host kept in memory is gone, as at a
    /// crash) and starts it again from its files.
    private func snRestartLink(_ manager: ConversationManager, _ phone: TransportPhone) async -> Bool {
        await manager.stopPhoneLink()
        manager.startPhoneLinkIfPaired()
        return await transportEventually(20) { await phone.simulator.snapshot().reconciled && (manager.phoneLink?.snapshot().relaysUp ?? 0) > 0 }
    }

    /// SN11 (C3): a plan notice for the app chat whose outbox save fails
    /// (and the file is then unreadable, so nothing flushes it): it is not
    /// marked delivered; after the link is restarted the next pass sends it,
    /// once.
    private func snNoticeSaveFailed(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        _ = await snTelegram(manager)
        guard await rsSIWCFixture("SN11", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()),
              let phone = await pair(manager), let service = manager.phoneLink, let phoneID = service.noticeIdentity else {
            log.check("SN11 the fixture and a phone", false); return
        }
        manager.noteUserActivity(on: appChat)
        _ = snQueue(.limitReached, destination: phoneID)
        let text = PhoneSignInText.limitReached(PhoneSignInText.language())
        let disk = service.diskForTesting
        disk.failNextSaveForTesting(of: Self.outboxFile, .before, thenUnreadable: true)
        await manager.deliverSIWCNotices()
        let markedAfterFault = snEntry()?.entryNotice ?? "nil"
        disk.setUnreadableForTesting(Self.outboxFile, false)
        let back = await snRestartLink(manager, phone)
        await manager.deliverSIWCNotices()
        let shown = await transportEventually(10) { self.siTexts(phone).contains(text) }
        await transportPause(0.5)
        let copies = siTexts(phone).filter { $0 == text }.count
        log.check("SN11 a plan notice for the app chat whose outbox save fails is not marked delivered (nothing durable holds it); after a restart of the link (what the host kept in memory is gone) the next pass sends it, once, and only then marks it",
                  markedAfterFault == "queued" && back && shown && copies == 1 && snEntry()?.entryNotice == "delivered",
                  "after the fault \(markedAfterFault) back \(back) copies \(copies) entry \(snEntry()?.entryNotice ?? "nil")")
    }

    /// SN12 (C3): the same for the invitation and its invited flag.
    private func snInvitationSaveFailed(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        _ = await snTelegram(manager)
        guard await rsSIWCFixture("SN12", legacy: true, active: false, saved: KeychainHelper.loadSnapshot()) else {
            log.check("SN12 a computer login", false); return
        }
        var delta: [String: String?] = [ProviderProfiles.activeProfileKey: "chatgpt", SIWCSurface.optInKey: "1", SIWCSurface.invitedKey: String?.none]
        for key in SIWCSelection.selectionKeys { delta[key] = String?.none }
        try? KeychainHelper.saveBatch(delta)
        guard SIWCSurface.invitation() != nil, let phone = await pair(manager), let service = manager.phoneLink else {
            log.check("SN12 an invitation due and a phone", false); return
        }
        manager.noteUserActivity(on: appChat)
        let text = PhoneSignInText.invitation(PhoneSignInText.language())
        let disk = service.diskForTesting
        disk.failNextSaveForTesting(of: Self.outboxFile, .before, thenUnreadable: true)
        await manager.sendSIWCInvitationIfDue()
        let markedAfterFault = KeychainHelper.load(key: SIWCSurface.invitedKey) == "1"
        disk.setUnreadableForTesting(Self.outboxFile, false)
        let back = await snRestartLink(manager, phone)
        await manager.sendSIWCInvitationIfDue()
        let shown = await transportEventually(10) { self.siTexts(phone).contains(text) }
        await transportPause(0.5)
        let copies = siTexts(phone).filter { $0 == text }.count
        log.check("SN12 the invitation for the app chat whose outbox save fails: the invited flag is not set; after a restart of the link the next pass sends it, once, and sets the flag",
                  !markedAfterFault && back && shown && copies == 1 && KeychainHelper.load(key: SIWCSurface.invitedKey) == "1",
                  "marked after the fault \(markedAfterFault) back \(back) copies \(copies)")
        await sgRestore(saved)
    }

    /// SN13 (C3): a plan notice whose outbox save fails with the file still
    /// readable (the host could keep a copy and flush it later); then the
    /// next pass. The phone gets it exactly once: the plan pass and the
    /// host's queue do not both send it.
    private func snNoticeOnce(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        _ = await snTelegram(manager)
        guard await rsSIWCFixture("SN13", legacy: false, active: false, saved: KeychainHelper.loadSnapshot()),
              let phone = await pair(manager), let service = manager.phoneLink, let phoneID = service.noticeIdentity else {
            log.check("SN13 the fixture and a phone", false); return
        }
        manager.noteUserActivity(on: appChat)
        _ = snQueue(.limitReached, destination: phoneID)
        let text = PhoneSignInText.limitReached(PhoneSignInText.language())
        service.diskForTesting.failNextSaveForTesting(of: Self.outboxFile, .before)
        await manager.deliverSIWCNotices()
        // Whatever the host kept is flushed (its own retry), then the next
        // pass runs, then the phone has had time to read both.
        await transportPause(2.5)
        await manager.deliverSIWCNotices()
        let shown = await transportEventually(10) { self.siTexts(phone).contains(text) }
        await transportPause(2.0)
        let copies = siTexts(phone).filter { $0 == text }.count
        log.check("SN13 a plan notice whose outbox save fails with the file readable, then the next pass: the phone gets it exactly once (the plan pass and the host's queue never both send it) and it ends marked delivered",
                  shown && copies == 1 && snEntry()?.entryNotice == "delivered",
                  "copies \(copies) entry \(snEntry()?.entryNotice ?? "nil")")
    }
}
