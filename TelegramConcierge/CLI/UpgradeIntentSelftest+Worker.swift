import ArgumentParser
import Foundation

extension UpgradeIntentSelftest {
    @MainActor func workerChecks(_ log: HostCheckLog) async throws {
        let store = UpgradeIntentStore.live
        let now = Self.instant
        let epoch = try store.startup(now: now).epoch
        let owner = ConversationManager()
        owner.upgradeClock = { now }
        let lease = try InstanceLease.acquire(label: "intent-owner").get()
        var fetches = 0
        let fetch = LifeGate(), retry = LifeGate()
        defer {
            fetch.release()
            retry.release()
            owner.cancelPendingCheck()
            if lease.held { lease.release() }
            ConversationManager.upgradeFetchForTesting = nil
            HostDir.failReplaceFlushForTesting = nil
        }
        ConversationManager.upgradeFetchForTesting = {
            fetches += 1
            if fetches == 1 { await fetch.wait(); return Self.manifest() }
            return Self.manifest(version: "9.9.22")
        }
        let id = epoch.issue(now: now)
        let phone = UpgradeAuthority.phone(device: "test", pairing: "first", generation: 1, link: "test", wipe: 0)
        try store.transaction(now: now) { files, _ in
            try files.save(UpgradeIntent(id: id, generation: epoch.generation, now: now,
                                         selection: UpgradeSelection(pending: true), authority: phone))
        }
        owner.upgradeValidityForTesting = { _ in .valid }
        let lockURL = store.root.appendingPathComponent("upgrade/intents.lock")
        guard case .acquired(let held) = ProfileFileLock.take(lockURL) else { throw ExitCode(1) }
        let busy: Bool
        if case .busy = store.read(now: now) { busy = true } else { busy = false }
        let stop = await owner.handleTerminalCommand("/stop") ?? []
        let telegram = SVRecordingChannel(kind: .telegram)
        owner._svRegisterChannel(telegram)
        owner._svSetLastUserAddress(ChannelAddress(kind: .telegram, chatId: "456"))
        telegram.hold(call: 1)
        let turn = Task<Void, Never> { try? await Task.sleep(nanoseconds: 30_000_000_000) }
        owner.activeRunId = UUID()
        owner.activeProcessingTask = turn
        let stopping = Task { @MainActor in await owner.handleControlCommandIfNeeded("/stop") }
        let sending = await transportEventually(5) { telegram.hasStarted(call: 1) }
        log.check("the active turn is cut off before even a suspended Telegram send",
                  sending && turn.isCancelled && owner.activeRunId == nil && telegram.delivered.isEmpty)
        telegram.release(call: 1)
        _ = await stopping.value
        owner._svUnregisterChannel(.telegram)
        owner._svSetLastUserAddress(nil)
        held.release()
        let words = "Briglia couldn't confirm the update was cancelled; check /upgrade status."
        log.check("contention is retryable and both command routes warn after the ordinary stop",
                  busy && stop.joined().contains(words) && telegram.delivered.last == words
                    && store.read(now: now).value?.active?.id == id)

        // An interrupted no-phone wipe still needs reconciliation. Hold
        // intents.lock through several startup attempts, then let one pass.
        try store.withFiles { files in
            try files.write(PendingUpgradeWipe(root: store.root, old: epoch.generation), "pending-wipe")
        }
        guard case .acquired(let startupLock) = ProfileFileLock.take(lockURL) else { throw ExitCode(1) }
        var waits: [Int] = []
        owner.upgradeWaitForTesting = { delay in
            waits.append(delay)
            if waits.count == 5 { startupLock.release() }
            if waits.count > 5 { await retry.wait() }
        }
        owner.activateUpgradeWorker(lease)
        let entered = await transportEventually(5) { fetch.hasEntered }
        if waits.count < 5 { startupLock.release() }
        log.check("bounded owner retries reconcile and start exactly one suspended check",
                  entered && waits == [2, 10, 60, 300, 300] && store.read(now: now).value?.active?.id == id)

        let losing = TerminalSession(sweepLeftoversAtEntry: false)
        var lost = false
        do { try await losing.runChat() } catch { lost = true }
        let observer = ConversationManager()
        observer.upgradeClock = { now }
        observer.resumeUpgradeIntent()
        await Task.yield()
        log.check("losing session and unowned re-entry do no intent work during the live owner's check",
                  lost && observer.pendingUpgradeCheck == nil && fetches == 1 && store.read(now: now).value?.active?.attempts == 0)

        guard case .acquired(let afterFetch) = ProfileFileLock.take(lockURL) else { throw ExitCode(1) }
        owner.upgradeValidityForTesting = { $0 == phone ? .unknown : .valid }
        fetch.release()
        let stalled = await transportEventually(5) { retry.hasEntered }
        afterFetch.release()
        let failedCache = LifeGate()
        defer { failedCache.release() }
        owner.upgradeWaitForTesting = { _ in await failedCache.wait() }
        HostDir.failReplaceFlushForTesting = { $0 == "check.json" }
        retry.release()
        let saved = await transportEventually(5) { failedCache.hasEntered }
        let suspended = store.read(now: now).value
        log.check("post-fetch contention, unknown authority and cache failure preserve the first success in the intent",
                  stalled && saved && fetches == 1 && suspended?.active?.pending == true
                    && suspended?.active?.initialCheck?.latest?.version == "9.9.21"
                    && suspended?.observation?.latest?.version == "9.9.21")
        HostDir.failReplaceFlushForTesting = nil
        guard let original = suspended?.active?.initialCheck, var bound = suspended?.active else { throw ExitCode(1) }
        let different = UpgradeObservation.verified(Self.manifest(version: "9.9.22"), now: now, floor: nil)
        var unresolved = bound
        unresolved.initialCheck = nil
        let pending = UpgradeSelection(pending: true)
        let before = unresolved.join(id: epoch.issue(now: now), authority: .terminal, wanted: pending, now: now)
        let after = bound.join(id: epoch.issue(now: now), authority: .terminal, wanted: pending, now: now)
        log.check("only an unresolved check accepts a pending join", before.isEmpty && after == [.cli])
        bound.displayed = different.selection
        let mismatch = bound.join(id: epoch.issue(now: now), authority: .terminal, wanted: original.selection, now: now)
        log.check("a saved check conflicting with the displayed constraint grants nothing", mismatch == [.cli])
        try store.transaction(now: now) { files, _ in try files.write(different, "check.json") }
        let other = try store.admit(now: now, generation: epoch.generation, id: epoch.issue(now: now),
                                    authority: .terminal, token: nil, joinOnly: true)
        log.check("a different release cannot authorize the suspended selection",
                  other?.excluded == [.cli] && other?.intent.grants.last?.steps.isEmpty == true)
        try store.transaction(now: now) { files, _ in try files.write(original, "check.json") }
        let matching = try store.admit(now: now, generation: epoch.generation, id: epoch.issue(now: now),
                                       authority: .terminal, token: nil, joinOnly: true)
        log.check("a matching terminal join authorizes the saved selection while the phone is unknown",
                  matching?.excluded.isEmpty == true && matching?.intent.grants.last?.steps == [.cli])
        owner.cancelPendingCheck()
        lease.release()
        owner.resumeUpgradeIntent()
        log.check("released owner cannot re-enter", owner.pendingUpgradeCheck == nil)
        failedCache.release()

        let next = try InstanceLease.acquire(label: "intent-recovery").get()
        defer { observer.cancelPendingCheck(); next.release() }
        observer.upgradeValidityForTesting = { $0 == phone ? .revoked : .valid }
        observer.activateUpgradeWorker(next)
        await observer.pendingUpgradeCheck?.value
        let recovered = store.read(now: now).value?.active
        log.check("after phone revocation the new owner consumes the saved success, never the second release",
                  fetches == 1 && recovered?.selection.cli?.version == "9.9.21" && recovered?.steps.first?.state == .waiting)
        guard case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
        try await sleepingCancellation(log, observer, now: now)
        guard case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
    }

    @MainActor private func sleepingCancellation(_ log: HostCheckLog, _ manager: ConversationManager, now: Int) async throws {
        let store = UpgradeIntentStore.live
        let epoch = try store.startup(now: now).epoch
        let id = epoch.issue(now: now)
        let sleep = LifeGate()
        defer { sleep.release(); manager.upgradeWaitForTesting = nil; HostDir.failReplaceFlushForTesting = nil }
        try store.transaction(now: now) { files, _ in
            var record = UpgradeIntent(id: id, generation: epoch.generation, now: now,
                                       selection: UpgradeSelection(pending: true), authority: .terminal)
            record.attempts = 2
            record.checked(UpgradeObservation(checkedAt: now, check: "failed", failure: "offline"), now: now)
            try files.save(record)
        }
        manager.upgradeWaitForTesting = { if $0 == 14400 { await sleep.wait() } }
        manager.resumeUpgradeIntent()
        let asleep = await transportEventually(5) { sleep.hasEntered }
        let oldTask = manager.pendingUpgradeCheck
        HostDir.failReplaceFlushForTesting = { $0 == id + ".json" }
        let first = await manager.handleTerminalCommand("/upgrade cancel \(id)") ?? []
        let cancelled = oldTask?.isCancelled == true && manager.pendingUpgradeCheck == nil
        let repeated = await manager.handleTerminalCommand("/upgrade cancel \(id)") ?? []
        let lookup = await manager.handleTerminalCommand("/upgrade get \(id)") ?? []
        let warning = "saved, but not yet confirmed on disk; ask again shortly"
        log.check("unconfirmed cancel retires the four-hour retry and warns on cancel and get",
                  asleep && cancelled && first.joined().contains("uncertain")
                    && repeated.joined().contains(warning) && lookup.joined().contains(warning))
        let nextID = epoch.issue(now: now)
        _ = try store.admit(now: now, generation: epoch.generation, id: nextID, authority: .terminal, token: nil)
        manager.resumeUpgradeIntent()
        let started = await transportEventually(5) { store.read(now: now).value?.active?.steps.first?.state == .waiting }
        HostDir.failReplaceFlushForTesting = nil
        let settled = await manager.handleTerminalCommand("/upgrade get \(id)") ?? []
        log.check("new admission runs while the old sleeper is held and the former cancellation can be confirmed",
                  started && store.read(now: now).value?.active?.id == nextID
                    && settled.joined().contains("cancelled_user") && !settled.joined().contains(warning))
    }
}
