import Foundation

/// A task that gives way to process exit parks forever at the last exec
/// hook. Its storage and phone work is then finished. Join that milestone
/// or normal return, whichever happens first, under the session's deadline.
@MainActor
final class UpgradeShutdown {
    @TaskLocal static var parked: (@MainActor @Sendable () -> Void)?
    var exiting = false
    var readers: [UUID: Task<Void, Never>] = [:]
    var checks: [UUID: Task<UpgradeObservation, Error>] = [:]
    private var active = Set<UUID>()
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func begin() -> UUID {
        let id = UUID()
        active.insert(id)
        return id
    }

    func finish(_ id: UUID) {
        guard active.remove(id) != nil, active.isEmpty else { return }
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    func task(joinedByReader: Bool = false, _ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = begin()
        // The terminal reader is itself blocked on the ordinary command's
        // task.value. Only that child can also settle its reader by parking.
        let reader = joinedByReader ? Self.parked : nil
        let parked: @MainActor @Sendable () -> Void = { self.finish(id); reader?() }
        return Task { @MainActor in
            defer { self.finish(id) }
            await Self.$parked.withValue(parked) { await body() }
        }
    }

    func join() async {
        if !active.isEmpty { await withCheckedContinuation { waiters.append($0) } }
    }
}

extension ConversationManager {
    /// Called synchronously by the signal handler, the accepting host
    /// surface and the terminal reader. A process exit can overtake EOF.
    func sealUpgradeWork(exiting: Bool) {
        if exiting { upgradeShutdown.exiting = true }
        guard !upgradeWorkerClosing else { return }
        upgradeWorkerClosing = true
        if publicationCancellation?.set() != false { upgradeExecution?.cancel() }
        if ordinaryUpgradeRunning, upgradeCancelFlag.set() { upgradeCoordinatorTask?.cancel() }
        for task in upgradeShutdown.readers.values { task.cancel() }
        for task in upgradeShutdown.checks.values { task.cancel() }
        for task in upgradeReportTasks.values { task.cancel() }
        upgradeHostWait?.cancel()
        cancelPendingCheck()
        upgradeDelivery?.cancel()
        upgradeRepairTask?.cancel()
        upgradeMonitorTask?.cancel()
    }

    func joinUpgradeWork() async {
        let reports = Array(upgradeReportTasks.values)
        let wait = upgradeHostWait
        let delivery = upgradeDelivery
        for task in reports { await task.value }
        await wait?.value
        await delivery?.value
        await upgradeShutdown.join()
    }
}
