import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum UpgradeRefusal: String, Error {
    case unreadable = "request_unreadable"
    case stale = "stale_generation"
    case token = "invalid_token"
    case superseded, revoked, unknown, busy
}

/// Generation-scoped, stateless issuance lets a read-only status poll issue
/// a fresh id without a write. The record (including aliases) is the spent
/// set until pruning advances the generation’s expiry watermark.
struct UpgradeGeneration: Codable {
    var generation = 0
    var seed = UUID().uuidString
    var expiredThrough: Int?

    var valid: Bool {
        generation >= 0 && generation < Int.max && UUID(uuidString: seed) != nil
            && (0...Int(UInt32.max)).contains(expiredThrough ?? 0)
    }

    static func hex(_ value: String, length: Int = 32) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func signed(_ prefix: String) -> String {
        let key = SymmetricKey(data: Data(seed.utf8))
        let bytes = Data("upgrade-v1|\(generation)|\(prefix)".utf8)
        return prefix + String(ReleaseSecurity.hex(HMAC<SHA256>.authenticationCode(for: bytes, using: key)).prefix(16))
    }

    func issue(now: Int) -> String {
        signed(String(format: "%08x%08x", UInt32(truncatingIfNeeded: now), UInt32.random(in: .min ... .max)))
    }

    func accepts(_ id: String, now: Int) -> Bool {
        guard Self.hex(id), let issued = Int(id.prefix(8), radix: 16),
              issued > (expiredThrough ?? -1), issued <= now, now - issued < 86_400 else { return false }
        return signed(String(id.prefix(16))) == id
    }
}

struct UpgradeSelection: Codable, Equatable {
    struct Target: Codable, Equatable {
        let version: String
        let sequence: Int
        let contentDigest: String
        let artifactDigest: String

        // The signed content digest is retained as evidence, but unrelated
        // changes elsewhere in the manifest do not change this target.
        struct Identity: Encodable, Equatable {
            let version: String
            let sequence: Int
            let artifactDigest: String
        }
        var identity: Identity { Identity(version: version, sequence: sequence, artifactDigest: artifactDigest) }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

        var valid: Bool {
            sequence > 0 && version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(-dev)?$"#, options: .regularExpression) != nil
                && UpgradeGeneration.hex(contentDigest, length: 64)
                && UpgradeGeneration.hex(artifactDigest, length: 64)
        }
    }
    var cli: Target?
    var offerID: String?
    var pending = false

    var steps: [UpgradeIntent.Kind] {
        var result: [UpgradeIntent.Kind] = []
        if pending || cli != nil { result.append(.cli) }
        if offerID != nil { result.append(.app) }
        return result
    }

    private struct Identity: Encodable, Equatable {
        let cli: Target.Identity?
        let offerID: String?
    }
    private var identity: Identity { Identity(cli: cli?.identity, offerID: offerID) }

    var token: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try! encoder.encode(identity)
        return String(ReleaseSecurity.digest(data).prefix(16))
    }

    /// The caller supplies a newly verified selection. Renewal can change
    /// signed metadata, never the selected platform's artifact.
    func revalidated(by current: Self) -> Bool {
        !pending && !current.pending && self == current
    }
}

struct UpgradeIntent: Codable {
    enum Kind: String, Codable { case cli, app }
    enum State: String, Codable {
        case pending = "pending_check"
        case waiting, cancelled, revoked, failed, superseded
        case checking, accepted, deciding, installing, done
        case restartPending = "restart_pending"
        var terminal: Bool {
            switch self {
            case .pending, .waiting, .checking, .accepted, .deciding, .installing, .restartPending: return false
            default: return true
            }
        }
    }
    struct Evidence: Codable, Equatable {
        let target: UpgradeSelection.Target
        let pair: UpgradeBarrier.Identity
        let executable: String
    }
    struct Delivery: Codable {
        enum State: String, Codable { case attempted, delivered, uncertain, undelivered }
        let destination: UpgradeAuthority
        let event: String
        var state: State
    }
    var deliveries: [Delivery]?
    var evidence: Evidence?
    var barrierID: String?
    var previousPair: UpgradeBarrier.Identity?
    var decided: Bool {
        barrierID != nil || [.deciding, .installing, .restartPending].contains(steps.first?.state ?? .waiting)
    }
    struct Step: Codable {
        let kind: Kind
        var state: State
        var outcome: String?
        var stepGen = 1
    }
    struct Grant: Codable {
        let authority: UpgradeAuthority
        var steps: [Kind]
    }

    let id: String
    let generation: Int
    let created: Int
    var updated: Int
    var aliases: [String] = []
    // Per request, independent of the union of an authority’s grants.
    var exclusions: [String: [Kind]]?
    // Successful first check retained while authority cannot be read.
    var initialCheck: UpgradeObservation?
    var selection: UpgradeSelection
    var steps: [Step]
    var grants: [Grant]
    var outcome: String?
    var attempts = 0
    var retryAt: Int?
    // A stale displayed offer requires a fresh check, but cannot grant a
    // different release. Bare commands instead authorize the check result.
    var displayed: UpgradeSelection?
    var active: Bool { steps.contains { !$0.state.terminal } }
    var pending: Bool { steps.contains { $0.state == .pending } }
    var recipients: Int { Set(grants.map(\.authority).filter { $0 != .terminal }).count }

    init(id: String, generation: Int, now: Int, selection: UpgradeSelection, authority: UpgradeAuthority) {
        self.id = id
        self.generation = generation
        created = now
        updated = now
        self.selection = selection
        steps = selection.steps.map { Step(kind: $0, state: selection.pending ? .pending : .waiting) }
        grants = [Grant(authority: authority, steps: selection.steps)]
        if steps.isEmpty { outcome = "up_to_date" }
    }

    // A decodable but inconsistent record also closes admission. In
    // particular, a terminal outcome cannot hide a non-terminal step.
    var valid: Bool {
        if let exclusions, Set(exclusions.keys) != Set(aliases) { return false }
        if let initialCheck, !pending || initialCheck.check != "ok" { return false }
        guard generation >= 0, created >= 0, updated >= 0, (retryAt ?? 0) >= 0,
              !grants.isEmpty, (0...3).contains(attempts), steps.count <= 1,
              selection.offerID == nil, displayed?.offerID == nil,
              selection.cli?.valid != false, displayed?.cli?.valid != false,
              active == (outcome == nil), grants.allSatisfy({ !$0.steps.contains(.app) }) else { return false }
        guard let step = steps.first else { return outcome == "up_to_date" }
        guard step.kind == .cli, step.stepGen == 1 else { return false }
        switch step.state {
        case .pending: return step.outcome == nil && selection.pending && selection.cli == nil
        case .done: return outcome == "done" && step.outcome == "done"
        case .checking, .accepted, .deciding, .installing, .restartPending:
            return step.outcome == nil && !selection.pending
        case .waiting: return step.outcome == nil && !selection.pending && selection.cli != nil
        case .cancelled: return outcome == "cancelled" && (step.outcome == "cancelled_user" || step.outcome == "cancelled_stop")
        case .revoked: return outcome == "revoked" && step.outcome == "revoked"
        case .superseded: return outcome == "failed" && step.outcome == "superseded"
        case .failed:
            return outcome == "failed" && ["older_feed", "offline", "trust_refused", "manifest_invalid", "no_build",
                "unwritable", "needs_newer_host", "stuck_recovery", "unknown_outcome", "terminal_owner"].contains(step.outcome ?? "")
        }
    }

    func matches(_ name: String) -> Bool { id == name || aliases.contains(name) }

    // A check suspended on authority may already have fixed its target.
    // A conflicting displayed choice will settle as superseded, so there
    // is no CLI step another request can authorize in that case.
    var effectiveSelection: UpgradeSelection {
        guard let initialCheck else { return selection }
        let verified = initialCheck.selection
        if let displayed, !displayed.revalidated(by: verified) { return UpgradeSelection() }
        return displayed ?? verified
    }

    mutating func join(id: String, authority: UpgradeAuthority, wanted: UpgradeSelection, now: Int) -> [Kind] {
        let effective = effectiveSelection
        let included = wanted.steps.filter { kind in
            guard steps.contains(where: { $0.kind == kind && !$0.state.terminal }) else { return false }
            switch kind {
            case .cli:
                if wanted.pending || effective.pending { return wanted.pending && effective.pending }
                return wanted.cli == effective.cli
            case .app: return wanted.offerID == effective.offerID
            }
        }
        let excluded = wanted.steps.filter { !included.contains($0) }
        if exclusions == nil { exclusions = Dictionary(uniqueKeysWithValues: aliases.map { ($0, [Kind]()) }) }
        exclusions?[id] = excluded
        aliases.append(id)
        if let index = grants.firstIndex(where: { $0.authority == authority }) {
            for kind in included where !grants[index].steps.contains(kind) { grants[index].steps.append(kind) }
        } else {
            grants.append(Grant(authority: authority, steps: included))
        }
        updated = now
        return excluded
    }

    func validity(for kind: Kind, read: (UpgradeAuthority) -> UpgradeAuthority.Validity) -> UpgradeAuthority.Validity {
        let checks = grants.filter { $0.steps.contains(kind) }.map { read($0.authority) }
        if checks.contains(.valid) { return .valid }
        return checks.contains(.unknown) ? .unknown : .revoked
    }

    mutating func finish(_ state: State, code: String, now: Int) {
        guard active else { return }
        for index in steps.indices where !steps[index].state.terminal {
            steps[index].state = state
            steps[index].outcome = code
        }
        updated = now
        retryAt = nil
        initialCheck = nil
        outcome = state == .superseded ? "failed" : state.rawValue
    }

    mutating func revalidate(_ verified: UpgradeSelection, now: Int) {
        guard active, !pending, !decided else { return }
        if !selection.revalidated(by: verified) { finish(.superseded, code: "superseded", now: now) }
    }

    mutating func checked(_ observation: UpgradeObservation, now: Int) {
        guard pending else { return }
        initialCheck = nil
        updated = now
        if observation.check != "ok" {
            if let code = observation.failure, code != "offline", code != "older_feed" {
                finish(.failed, code: code, now: now)
                return
            }
            let delays = [900, 3600, 14400]
            guard attempts < delays.count else { finish(.failed, code: observation.failure ?? "offline", now: now); return }
            retryAt = now + delays[attempts]
            attempts += 1
            return
        }
        retryAt = nil
        if let displayed, !displayed.revalidated(by: observation.selection) {
            finish(.superseded, code: "superseded", now: now)
            return
        }
        selection = displayed ?? observation.selection
        steps = selection.steps.map { Step(kind: $0, state: .waiting) }
        if steps.isEmpty {
            outcome = observation.noBuild ? "failed" : "up_to_date"
            if observation.noBuild { steps = [Step(kind: .cli, state: .failed, outcome: "no_build")] }
        }
    }
}
