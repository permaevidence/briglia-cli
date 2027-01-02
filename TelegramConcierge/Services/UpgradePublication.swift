import Foundation
import CoreFoundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Registry actors as well as the main actor own work. Do not sample their
/// activity on a timer: even a job entirely between polls breaks the span.
final class UpgradeWork: @unchecked Sendable {
    static let shared = UpgradeWork()
    private let lock: HostContext.LaunchLock
    init(lock: HostContext.LaunchLock = .init()) { self.lock = lock }

    private var generation: UInt64 = 0
    private var last = ProcessInfo.processInfo.systemUptime
    private var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // Only enrolled assistant monitors join this clock. Its two words
    // are ephemeral (every image resets the span), protected by work.lock
    // through the decision write. No poll sampling or wall clock involved.
    private var machine: URL? { didSet { coordinationRevision &+= 1 } }
    private var coordinationRevision: UInt64 = 0
    private var dirty = false

    // A failed machine-clock write also makes participating false. Only
    // the local clock can attest to an uninterrupted solo session. Regular
    // work (including the phone request itself) changes generation instead.
    var soloRevision: UInt64? {
        guard lock.tryRead() else { return nil }
        defer { lock.unlock() }
        guard machine == nil, !dirty else { return nil }
        return coordinationRevision
    }

    func joinMachine(_ paths: UpgradeBarrier.Paths = .live) {
        lock.write(); defer { lock.unlock() }
        machine = paths.root.appendingPathComponent("work.lock")
        increment()
    }

    var participating: Bool {
        lock.read(); defer { lock.unlock() }
        return machine != nil && !dirty
    }

    func undoFirstJoin() {
        lock.write(); defer { lock.unlock() }
        machine = nil
        dirty = false
        increment()
    }

    private func increment() {
        generation &+= 1
        last = clock()
        guard let machine else { return }
        dirty = true
        guard case .acquired(let held) = UpgradeFiles.take(machine, waitSeconds: 1) else { return }
        defer { held.release() }
        var words = [UInt64](repeating: 0, count: 2)
        let count = words.withUnsafeMutableBytes { pread(held.fd, $0.baseAddress!, $0.count, 0) }
        guard count >= 0 else { return }
        words[0] &+= 1
        words[1] = clock().bitPattern
        dirty = !words.withUnsafeBytes { pwrite(held.fd, $0.baseAddress!, $0.count, 0) == $0.count }
    }

    func changed() {
        lock.write(); defer { lock.unlock() }
        increment()
    }

    func useClockForTesting(_ read: @escaping () -> TimeInterval) {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        lock.write(); defer { lock.unlock() }
        clock = read
        if MemberEntry.current == nil { machine = nil; dirty = false }
        increment()
    }

    var revision: UInt64 {
        lock.read(); defer { lock.unlock() }
        return generation
    }

    var free: UInt64? { withFree { $0 } }

    func withFree<T>(_ body: (UInt64) throws -> T) rethrows -> T? {
        // Even free can repair the clock. Publication holds this writer
        // through the decision callback.
        lock.write(); defer { lock.unlock() }
        if dirty { increment(); return nil }
        guard clock() - last >= 120 else { return nil }
        guard let machine else { return try body(generation) }
        // Shared: the assistants look at this clock every two seconds, often in the same moment. One that is only looking
        // doesn't make the others read as busy. A change still waits for its turn until the decision is written.
        guard case .acquired(let held) = UpgradeFiles.take(machine, shared: true) else { return nil }
        defer { held.release() }
        var words = [UInt64](repeating: 0, count: 2)
        guard words.withUnsafeMutableBytes({ pread(held.fd, $0.baseAddress!, $0.count, 0) == $0.count }),
              clock() - Double(bitPattern: words[1]) >= 120 else { return nil }
        return try body(words[0])
    }
}

extension UpgradeService {
    static func minimumHostAPI(_ manifest: ReleaseSigning.Manifest) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: manifest.payload) as? [String: Any] else { return nil }
        guard let field = object["min_host_api"] else { return 1 }
        guard let minimum = wholeNumber(field), minimum > 0 else { return nil }
        return minimum
    }

    private static func wholeNumber(_ field: Any) -> Int? {
        guard let number = field as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return Int(number.stringValue)
    }

    /// Hours after its release before a version may be installed without anybody asking for it. In that time a bad
    /// one can be withdrawn. Never less than `shortestWait`.
    static let normalWait = 72
    static let shortestWait = 4
    static let waits = shortestWait...720

    /// Only the signed manifest can name another wait. Anything it can't mean counts as the normal one.
    static func automaticWait(_ manifest: ReleaseSigning.Manifest) -> Int {
        guard let object = try? JSONSerialization.jsonObject(with: manifest.payload) as? [String: Any],
              let field = object["autoWaitHours"], let hours = wholeNumber(field),
              waits.contains(hours) else { return normalWait }
        return hours
    }

    static func hostRefusal(_ manifest: ReleaseSigning.Manifest, maximum: Int = HostContext.hostMaximum) -> String? {
        hostFailure(manifest, maximum: maximum)?.rawValue
    }

    static func hostFailure(_ manifest: ReleaseSigning.Manifest, maximum: Int) -> UpgradeCoordinator.Reason? {
        guard let minimum = minimumHostAPI(manifest) else { return .invalid }
        return minimum > maximum ? .host : nil
    }
}

extension UpgradeIntent {
    mutating func authorize(now: Int, host: HostUpdates = .shared,
                            read: (UpgradeAuthority) -> UpgradeAuthority.Validity = { $0.validity() }) -> Bool {
        guard active, !decided else { return false }
        if automatic == true {
            guard !automaticOver(Self.automaticStart, now: now), supervised(host) else { notStarted(now); return false }
            return true
        }
        var valid = false, unknown = false
        for index in grants.indices where grants[index].steps.contains(.cli) {
            switch read(grants[index].authority) {
            case .valid: valid = true
            case .unknown: unknown = true
            case .revoked: grants[index].steps.removeAll { $0 == .cli }
            }
        }
        if !valid && !unknown { finish(.revoked, code: "revoked", now: now) }
        return valid
    }

    mutating func stopped(_ reason: String, now: Int, rollback: Bool = false) {
        guard active else { return }
        if rollback {
            barrierID = nil
            previousPair = nil
        }
        if automatic == true, rollback {
            finish(.failed, code: "stuck_recovery", detail: "rolled_back", now: now)
        } else if automatic == true, reason == "offline" || reason == "older_feed" {
            finish(.failed, code: reason, now: now)
        } else if reason == "busy_return" || rollback || reason == "offline" || reason == "older_feed" {
            if reason != "busy_return" {
                let delays = [900, 3600, 14400]
                guard attempts < delays.count else { finish(.failed, code: reason, now: now); return }
                retryAt = now + delays[attempts]
                attempts += 1
            }
            steps[0].state = .waiting
            updated = now
        } else if reason == "superseded" {
            finish(.superseded, code: reason, now: now)
        } else {
            finish(.failed, code: reason, now: now)
        }
    }
}

/// Immutable handoff to the coordinator. No actor hop between the last
/// placement/trust checks and the durable intent transition.
struct IntentPublication {
    let id: String
    let generation: Int
    let work: UInt64
    let evidence: UpgradeIntent.Evidence
    let manifest: ReleaseSigning.Manifest
    let cancellation: UpgradeCancelFlag
    let barrierID = UUID().uuidString.lowercased()
    let clock: () -> Int

    var mayContinue: Bool {
        guard !cancellation.value, UpgradeWork.shared.free == work, !HostExitPlan.closing,
              let record = UpgradeIntentStore.live.read(now: clock()).value?.active,
              record.id == id, record.generation == generation, !record.decided else { return false }
        return record.validity(for: .cli) { $0.validity() } == .valid
    }

    func decide(installed: Int?, solo: Bool) -> UpgradeCoordinator.Reason? {
        guard solo != CoordinationMode.active, !HostExitPlan.closing else { return .busy }
        let executable = URL(fileURLWithPath: evidence.executable)
        guard let installed, installed < evidence.target.sequence,
              let old = UpgradeBarrier.identity(binary: executable, bundle: executable.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)),
              let barrier = UpgradeBarrier.current(), barrier.id == barrierID, barrier.intentID == id, barrier.state == .open,
              case .absent = UpgradeBarrier.journal() else { return .trust }
        do {
            return try ReleaseTrustStore.cli.merging(evidence.target.sequence, domain: ReleasePolicy.effective.trustDomain) { floor -> UpgradeCoordinator.Reason? in
                guard floor == evidence.target.sequence else { return .trust }
                let now = clock()
                return try UpgradeIntentStore.live.transaction(now: now) { files, view -> UpgradeCoordinator.Reason? in
                    guard var record = view.active, record.id == id, record.generation == generation,
                          record.steps.first?.state == .accepted, !record.decided, record.evidence == evidence,
                          record.evidence?.target.contentDigest == evidence.target.contentDigest,
                          record.selection.cli == evidence.target else { return .busy }
                    return try UpgradeAuthority.serialized(record.grants, for: .cli) {
                        _ = try files.confirm(record, id: id)
                        guard record.authorize(now: now) else { try files.save(record); return .busy }
                        // Then it waits for the next word, within its time.
                        guard record.automatic != true || HostUpdates.shared.permitted(id) else { return .busy }
                        if let why = UpgradeService.hostRefusal(manifest) { return UpgradeCoordinator.Reason(rawValue: why) ?? .invalid }
                        guard manifest.expires.timeIntervalSince1970 > Double(now) else { return .invalid }
                        guard !HostExitPlan.closing, !Task.isCancelled,
                              InstanceLease.isHeldInThisProcess,
                              solo || MemberEntry.current?.held == true,
                              solo != CoordinationMode.active else { return .busy }
                        let saved = try UpgradeWork.shared.withFree { current -> Bool in
                            guard current == work else { return false }
                            // The Mac may have slept since: the word and the time once more, now that nothing waits any longer.
                            if record.automatic == true {
                                guard HostUpdates.shared.permitted(id), !record.automaticOver(UpgradeIntent.automaticStart, now: clock()) else { return false }
                            }
                            guard cancellation.closeCancellation() else { return false }
                            record.barrierID = barrierID
                            record.previousPair = old
                            record.steps[0].state = .deciding
                            record.updated = now
                            try files.save(record)
                            UpgradeJournal.killPoint("decision")
                            return true
                        }
                        guard saved == true else { return .busy }
                        return nil
                    }
                }
            }
        } catch UpgradeRefusal.busy { return .busy }
        catch UpgradeRefusal.unreadable { return .unwritable }
        catch is UpgradeIntentStore.Uncertain { return .recovery }
        catch { return .trust }
    }

    private func advance(_ state: UpgradeIntent.State, in store: UpgradeIntentStore = .live) throws {
        let now = clock()
        try store.transaction(now: now) { files, view in
            guard var record = view.active, record.id == id, record.generation == generation,
                  record.barrierID == barrierID else { throw UpgradeRefusal.stale }
            if state == .restartPending {
                guard view.epoch.generation == generation, record.cli?.state == .installing,
                      record.evidence == evidence, record.evidence?.target.contentDigest == evidence.target.contentDigest,
                      record.selection.cli == evidence.target else { throw UpgradeRefusal.stale }
            }
            record.steps[0].state = state
            record.updated = now
            try files.save(record)
        }
    }
    func installing() throws {
        try advance(.installing)
        UpgradeJournal.killPoint("installing")
    }
    func placed(in store: UpgradeIntentStore = .live,
                wait: (useconds_t) throws -> Void = { _ = usleep($0) }) throws {
        // Only lock acquisition can report busy here. Each transaction has
        // released both locks before we wait. Leave uncertain writes to recovery.
        let retries = 5
        for attempt in 0...retries {
            do {
                try advance(.restartPending, in: store)
                break
            } catch UpgradeRefusal.busy where attempt < retries {
                try wait(10_000)
            }
        }
        UpgradeJournal.killPoint("restart_pending")
    }
}
