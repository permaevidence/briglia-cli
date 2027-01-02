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
    /// Only for one that nobody asked for: this version was put back here before.
    case putBack = "rolled_back"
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
        case wanted, claimed, authorized
        case waiting, cancelled, revoked, failed, superseded
        case checking, accepted, deciding, installing, done
        case restartPending = "restart_pending"
        var terminal: Bool {
            switch self {
            case .pending, .wanted, .claimed, .authorized, .waiting, .checking, .accepted, .deciding, .installing, .restartPending: return false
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
    /// Started by the Mac app without anybody asking, at a quiet moment. It must not begin later, when the person is
    /// back: it ends instead of waiting long, and is never tried again from here. A person who asks before it began
    /// gets an update of their own in its place; afterwards this one becomes theirs, and this is nil.
    var automatic: Bool?
    /// The process that took an automatic one. No part of it begins in another, only the app's part after the engine
    /// was replaced for it.
    var startedIn: HostImage?
    /// The setup of the Mac app that started it (`HostReport.adoption_id`). No part of it begins for another one.
    /// Nil once that setup was left: an exchange that was allowed before may still end, and none comes after it.
    var startedFor: String?
    var elsewhere: Bool { startedIn != .current && !decided && cli?.state != .done }
    /// How long the engine may take to begin, how long the Mac app after it, and how often its window may take the step.
    static let automaticStart = 900, automaticApp = 3600, automaticClaims = 3
    func automaticOver(_ limit: Int, now: Int) -> Bool {
        automatic == true && !(-60 ... limit).contains(now - created)
    }
    /// Something was replaced for it, or may have been.
    var began: Bool {
        barrierID != nil || transactionID != nil
            || steps.contains { $0.state == .done || $0.detail == "rolled_back" || ["rolled_back", "damaged"].contains($0.outcome ?? "") }
    }
    enum OrdinaryOrigin: String, Codable { case terminal, telegram }
    var ordinaryOrigin: OrdinaryOrigin?
    // Ambient restart recipients of a bare terminal command, never grants.
    var terminalRestartPhones: [UpgradeAuthority]?
    var deliveries: [Delivery]?
    var evidence: Evidence?
    var barrierID: String?
    var previousPair: UpgradeBarrier.Identity?
    var decided: Bool {
        guard let cli, !cli.state.terminal else { return false }
        return barrierID != nil || [.deciding, .installing, .restartPending].contains(steps.first?.state ?? .waiting)
    }
    struct Step: Codable, Equatable {
        let kind: Kind
        var state: State
        var outcome: String?
        var stepGen = 1
        /// How an automatic one really ended. A version before this one refuses the whole store over an outcome it
        /// doesn't know, but reads past this.
        var detail: String?
        static let details: Set<String> = ["taken_back", "not_started", "rolled_back"]

        var publicOutcome: String? {
            if let detail { return detail }
            if kind == .app, state == .failed, let outcome, !UpgradeIntent.appCodes.contains(outcome) {
                return "failed"
            }
            return outcome
        }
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
    /// The requests that joined and have no part in this one: it does nothing they asked for.
    var joinedNothing: [String]?
    // Successful first check retained while authority cannot be read.
    var initialCheck: UpgradeObservation?
    // Keep CLI evidence at index zero for C1 recovery. Public and execution
    // order both use orderedSteps.
    var offer: HostReport.Offer?
    var appFirst: Bool?
    // Private to this app step generation. Older records bind on first report.
    var adoptionID: String?
    var claim: String?
    var transactionID: String?
    // A late receipt can correct the outcome, never reopen authorization.
    var abandoned: Bool?
    var lastHostAt: Int?
    var missingSince: Int?
    var authorizationImage: HostImage?
    struct HostImage: Codable, Equatable {
        let instance: String
        let image: Int
        static var current: Self { .init(instance: HostContext.instanceID, image: HostContext.image) }
    }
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
    var recipients: Int { Set(grants.map(\.authority).filter { $0.receivesText }).count }

    init(id: String, generation: Int, now: Int, selection: UpgradeSelection, authority: UpgradeAuthority) {
        self.id = id
        self.generation = generation
        created = now
        updated = now
        self.selection = selection
        steps = selection.steps.map { Step(kind: $0, state: $0 == .app ? .wanted : (selection.pending ? .pending : .waiting)) }
        grants = [Grant(authority: authority, steps: selection.steps)]
        if steps.isEmpty { outcome = "up_to_date" }
    }

    /// Nobody gave it permission, and the record says so: a version before this one would otherwise go on with it as
    /// if a person had asked. That one ends it as revoked.
    mutating func startByItself(for adoption: String?) {
        automatic = true
        startedIn = .current
        startedFor = adoption
        grants = [Grant(authority: .app, steps: [])]
    }

    // A decodable but inconsistent record also closes admission. In
    // particular, a terminal outcome cannot hide a non-terminal step.
    var valid: Bool {
        if let adoptionID {
            guard UpgradeGeneration.hex(adoptionID), let app, app.state != .wanted else { return false }
        }
        if ordinaryOrigin != nil {
            guard generation >= 0, created >= 0, updated >= 0, grants.isEmpty, aliases.isEmpty,
                  exclusions == nil, deliveries == nil, terminalRestartPhones == nil, selection == UpgradeSelection(), displayed == nil,
                  initialCheck == nil, offer == nil, appFirst == nil, transactionID == nil, claim == nil,
                  authorizationImage == nil, evidence == nil, barrierID == nil, previousPair == nil,
                  retryAt == nil, automatic == nil, steps.count == 1, let cli, cli.stepGen == 1, outcome == aggregate else { return false }
            if cli.state == .done { return cli.outcome == "done" }
            return cli.state == .failed && ["unknown_outcome", "rolled_back", "stuck_recovery", "cancelled_user",
                "offline", "older_feed", "trust_refused", "no_build", "unwritable", "needs_newer_host",
                "manifest_invalid", "busy_return"].contains(cli.outcome ?? "")
        }
        if let terminalRestartPhones, grants.first?.authority != .terminal ||
            !terminalRestartPhones.allSatisfy({ $0.origin == "phone" }) { return false }
        if let exclusions, Set(exclusions.keys) != Set(aliases) { return false }
        guard steps.allSatisfy({ $0.detail == nil || ($0.state.terminal && Step.details.contains($0.detail!)) }) else { return false }
        if let initialCheck, !pending || initialCheck.check != "ok" { return false }
        guard generation >= 0, created >= 0, updated >= 0, (retryAt ?? 0) >= 0,
              !grants.isEmpty, (0...3).contains(attempts), steps.count <= 2,
              selection.cli?.valid != false, displayed?.cli?.valid != false,
              active == (outcome == nil), outcome == aggregate,
              selection.offerID == offer?.offer_id, offer?.valid != false,
              (app != nil) == (offer != nil), app == nil || steps.last?.kind == .app,
              displayed == nil || displayed?.offerID == selection.offerID,
              app != nil || (claim == nil && transactionID == nil && authorizationImage == nil),
              (transactionID == nil) == (authorizationImage == nil),
              steps.count == orderedSteps.count, appFirst != true || (app != nil && cli != nil),
              claim.map(HostReport.identifier) != false, transactionID.map(HostReport.identifier) != false,
              transactionID == nil || (claim != nil && app != nil),
              (app?.state == .authorized) == (transactionID != nil && app?.state.terminal == false)
        else { return false }
        if steps.isEmpty { return outcome == "up_to_date" && selection.steps.isEmpty }
        if let app {
            guard app.stepGen > 0, app.stepGen < Int.max, lastHostAt != nil,
                  app.state.terminal == (app.outcome != nil) else { return false }
            switch app.state {
            case .wanted: guard claim == nil else { return false }
            case .claimed, .authorized: guard appReady else { return false }
            case .done: guard transactionID != nil, app.outcome == "done" else { return false }
            case .failed:
                guard let code = app.outcome, HostReport.Receipt.failureCode(code) else { return false }
            case .cancelled, .revoked, .superseded:
                guard Self.appCodes.contains(app.outcome ?? "") else { return false }
            default: return false
            }
        } else if grants.contains(where: { $0.steps.contains(.app) }) { return false }
        guard let step = cli else { return selection.cli == nil && !selection.pending }
        guard steps.first?.kind == .cli, step.stepGen == 1 else { return false }
        switch step.state {
        case .pending: return step.outcome == nil && selection.pending && selection.cli == nil
        case .done: return step.outcome == "done" && (appFirst != true || app?.state == .done)
        case .checking, .accepted, .deciding, .installing, .restartPending:
            return step.outcome == nil && !selection.pending && (appFirst != true || app?.state == .done)
        case .waiting: return step.outcome == nil && !selection.pending && selection.cli != nil
        case .cancelled: return step.outcome == "cancelled_user" || step.outcome == "cancelled_stop"
        case .revoked: return step.outcome == "revoked"
        case .superseded: return step.outcome == "superseded"
        case .failed:
            return ["older_feed", "offline", "trust_refused", "manifest_invalid", "no_build", "prerequisite_failed",
                "unwritable", "needs_newer_host", "stuck_recovery", "unknown_outcome", "terminal_owner"].contains(step.outcome ?? "")
        default: return false
        }
    }

    func matches(_ name: String) -> Bool { id == name || aliases.contains(name) }

    // A check suspended on authority may already have fixed its target.
    // A conflicting displayed choice will settle as superseded, so there
    // is no CLI step another request can authorize in that case.
    var effectiveSelection: UpgradeSelection {
        guard let initialCheck else { return selection }
        var verified = initialCheck.selection
        verified.offerID = selection.offerID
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
        if included.isEmpty && !excluded.isEmpty { joinedNothing = (joinedNothing ?? []) + [id] }
        aliases.append(id)
        if let index = grants.firstIndex(where: { $0.authority == authority }) {
            for kind in included where !grants[index].steps.contains(kind) { grants[index].steps.append(kind) }
        } else {
            grants.append(Grant(authority: authority, steps: included))
        }
        updated = now
        // What began goes on either way. The rest is this person's only when they asked for all of it.
        let open = steps.filter { !$0.state.terminal && !($0.kind == .cli ? decided : transactionID != nil) }.map(\.kind)
        if !included.isEmpty, open.allSatisfy(included.contains) { automatic = nil }
        return excluded
    }

    /// An automatic one: its part in the engine holds while the process that took it runs under the Mac app that
    /// started it. The app's part is given out only to that app (`authorizeApp`), within its hour, and by that process
    /// or the one that replaced it for this update.
    func validity(for kind: Kind, host: HostUpdates = .shared, read: (UpgradeAuthority) -> UpgradeAuthority.Validity) -> UpgradeAuthority.Validity {
        let checks = grants.filter { $0.steps.contains(kind) }.map { read($0.authority) }
        if checks.contains(.valid) { return .valid }
        if automatic == true, kind == .app ? startedFor != nil && !elsewhere : supervised(host) { return .valid }
        return checks.contains(.unknown) ? .unknown : .revoked
    }

    func supervised(_ host: HostUpdates) -> Bool {
        let view = host.view(generation: generation)
        return startedIn == .current && view.managed && startedFor != nil && view.report?.adoption_id == startedFor
    }

    /// The app that started an automatic one is being left, another setup of it reports, or this is another process than
    /// the one that took it: what hasn't begun of it is over for good, whatever is reported next.
    mutating func endForeign(_ report: HostReport, now: Int) -> Bool {
        guard automatic == true, active, report.generation == generation,
              report.updater == "leaving" || report.adoption_id != startedFor || elsewhere else { return false }
        let before = (steps, startedFor)
        startedFor = nil
        if !decided { notStarted(now) }
        if transactionID == nil { endApp(.failed, "not_started", now: now) }
        return steps != before.0 || startedFor != before.1
    }

    mutating func notStarted(_ now: Int) { finish(.cancelled, code: "cancelled_user", detail: "not_started", now: now) }

    mutating func finish(_ state: State, code: String, detail: String? = nil, now: Int) {
        guard let cli, !cli.state.terminal else { return }
        steps[0].state = state
        steps[0].outcome = code
        steps[0].detail = detail
        retryAt = nil
        initialCheck = nil
        if state != .done && appFirst != true && app?.state.terminal == false {
            endApp(.failed, "not_started", now: now)
        }
        settle(now)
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
        var verified = observation.selection
        verified.offerID = selection.offerID
        if let displayed, !displayed.revalidated(by: verified) {
            finish(.superseded, code: "superseded", now: now)
            return
        }
        selection = displayed ?? verified
        steps[0].state = .waiting
        if selection.cli == nil && (!observation.noBuild || app != nil) {
            steps.removeFirst()
            for i in grants.indices { grants[i].steps.removeAll { $0 == .cli } }
        }
        plan(observation, now: now)
    }
}
