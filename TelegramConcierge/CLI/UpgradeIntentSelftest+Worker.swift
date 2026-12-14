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
        _ = try store.admit(now: now, generation: epoch.generation, id: id, authority: .terminal, token: nil)
        let lockURL = store.root.appendingPathComponent("upgrade/intents.lock")
        guard case .acquired(let held) = ProfileFileLock.take(lockURL) else { throw ExitCode(1) }
        let busy: Bool
        if case .busy = store.read(now: now) { busy = true } else { busy = false }
        let stop = await owner.handleTerminalCommand("/stop") ?? []
        let warning = await owner.stopFromApp()
        held.release()
        let words = "Briglia couldn't confirm the update was cancelled; check /upgrade status."
        log.check("contention is retryable and both stop routes warn while still running the ordinary stop",
                  busy && stop.joined().contains(words) && warning == words && store.read(now: now).value?.active?.id == id)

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
        owner.upgradeValidityForTesting = { _ in .unknown }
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
        owner.cancelPendingCheck()
        lease.release()
        owner.resumeUpgradeIntent()
        log.check("released owner cannot re-enter", owner.pendingUpgradeCheck == nil)
        failedCache.release()
        HostDir.failReplaceFlushForTesting = nil

        let next = try InstanceLease.acquire(label: "intent-recovery").get()
        defer { observer.cancelPendingCheck(); next.release() }
        observer.activateUpgradeWorker(next)
        await observer.pendingUpgradeCheck?.value
        let recovered = store.read(now: now).value?.active
        log.check("new owner consumes the saved success, never the second release",
                  fetches == 1 && recovered?.selection.cli?.version == "9.9.21" && recovered?.steps.first?.state == .waiting)
        guard case .done = store.wipe(isDefault: true, phone: { .done(note: nil) }) else { throw ExitCode(1) }
    }
}
