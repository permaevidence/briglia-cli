import Foundation
import CoreFoundation

/// Registry actors as well as the main actor own work. Do not sample their
/// activity on a timer: even a job entirely between polls breaks the span.
final class UpgradeWork: @unchecked Sendable {
    static let shared = UpgradeWork()
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var last = ProcessInfo.processInfo.systemUptime
    private var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func changed() {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        last = clock()
    }

    func useClockForTesting(_ read: @escaping () -> TimeInterval) {
        guard adaCLIVersion.hasSuffix("-dev") else { return }
        lock.lock(); defer { lock.unlock() }
        clock = read
        generation &+= 1
        last = clock()
    }

    var free: UInt64? {
        lock.lock(); defer { lock.unlock() }
        return clock() - last >= 120 ? generation : nil
    }
}

extension UpgradeService {
    static func hostRefusal(_ manifest: ReleaseSigning.Manifest) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: manifest.payload) as? [String: Any] else { return "manifest_invalid" }
        guard let field = object["min_host_api"] else { return nil }
        guard let number = field as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let minimum = Int(number.stringValue), minimum > 0 else { return "manifest_invalid" }
        guard HostContext.isHosted else { return nil }
        let features = ProcessInfo.processInfo.environment["BRIGLIA_HOST_FEATURES"] ?? ""
        let values = features.split { $0 == "," || $0.isWhitespace }.filter { $0.hasPrefix("host_api_max=") }
        let raw = values.count == 1 ? String(values[0].dropFirst("host_api_max=".count)) : ""
        let maximum = raw.allSatisfy({ $0.isASCII && $0.isNumber }) ? max(1, Int(raw) ?? 1) : 1
        return minimum > maximum ? "needs_newer_host" : nil
    }
}

extension UpgradeIntent {
    mutating func authorize(now: Int, read: (UpgradeAuthority) -> UpgradeAuthority.Validity = { $0.validity() }) -> Bool {
        guard active, !decided else { return false }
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
        if reason == "busy_return" || rollback || reason == "offline" || reason == "older_feed" {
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
    let barrierID = UUID().uuidString.lowercased()
    let clock: () -> Int

    var mayContinue: Bool {
        guard UpgradeWork.shared.free == work, !HostExitPlan.closing,
              let record = UpgradeIntentStore.live.read(now: clock()).value?.active,
              record.id == id, record.generation == generation, !record.decided else { return false }
        return record.validity(for: .cli) { $0.validity() } == .valid
    }

    func decide(installed: Int?, solo: Bool) -> String? {
        guard solo != CoordinationMode.active, !HostExitPlan.closing else { return "busy_return" }
        let executable = URL(fileURLWithPath: evidence.executable)
        guard let installed, installed < evidence.target.sequence,
              let old = UpgradeBarrier.identity(binary: executable, bundle: executable.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)),
              let barrier = UpgradeBarrier.current(), barrier.id == barrierID, barrier.intentID == id, barrier.state == .open,
              case .absent = UpgradeBarrier.journal() else { return "trust_refused" }
        do {
            return try ReleaseTrustStore.cli.merging(evidence.target.sequence, domain: ReleasePolicy.effective.trustDomain) { floor -> String? in
                guard floor == evidence.target.sequence else { return "trust_refused" }
                let now = clock()
                return try UpgradeIntentStore.live.transaction(now: now) { files, view -> String? in
                    guard var record = view.active, record.id == id, record.generation == generation,
                          record.steps.first?.state == .accepted, !record.decided, record.evidence == evidence,
                          record.evidence?.target.contentDigest == evidence.target.contentDigest,
                          record.selection.cli == evidence.target else { return "busy_return" }
                    UpgradeAuthority.publication.lock()
                    defer { UpgradeAuthority.publication.unlock() }
                    _ = try files.confirm(record, id: id)
                    guard record.authorize(now: now) else { try files.save(record); return "busy_return" }
                    if let why = UpgradeService.hostRefusal(manifest) { return why }
                    guard manifest.expires.timeIntervalSince1970 > Double(now) else { return "manifest_invalid" }
                    guard UpgradeWork.shared.free == work, !HostExitPlan.closing, !Task.isCancelled,
                          InstanceLease.isHeldInThisProcess,
                          solo || MemberEntry.current?.held == true,
                          solo != CoordinationMode.active else { return "busy_return" }
                    record.barrierID = barrierID
                    record.previousPair = old
                    record.steps[0].state = .deciding
                    record.updated = now
                    try files.save(record)
                    UpgradeJournal.killPoint("decision")
                    return nil
                }
            }
        } catch UpgradeRefusal.busy { return "busy_return" }
        catch is UpgradeIntentStore.Uncertain { return "busy_return" }
        catch { return "trust_refused" }
    }

    private func advance(_ state: UpgradeIntent.State) throws {
        let now = clock()
        try UpgradeIntentStore.live.transaction(now: now) { files, view in
            guard var record = view.active, record.id == id, record.generation == generation,
                  record.barrierID == barrierID else { throw UpgradeRefusal.stale }
            record.steps[0].state = state
            record.updated = now
            try files.save(record)
        }
    }
    func installing() throws {
        try advance(.installing)
        UpgradeJournal.killPoint("installing")
    }
    func placed() throws {
        try advance(.restartPending)
        UpgradeJournal.killPoint("restart_pending")
    }
}
