import Foundation
#if os(macOS)
import Darwin
import Security
#endif

enum HostPeer {
    struct Parent: Equatable {
        let pid: Int32
        let seconds: UInt64
        let micros: UInt64
    }

    static func parent() -> Parent? {
        #if os(macOS)
        let pid = getppid()
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec > 0, getppid() == pid else { return nil }
        return Parent(pid: pid, seconds: info.pbi_start_tvsec, micros: info.pbi_start_tvusec)
        #else
        return nil
        #endif
    }

    static func matches(_ adopted: Parent?, current: Parent?, pid: Int32, valid: Bool) -> Bool {
        guard let adopted else { return false }
        return valid && adopted == current && adopted.pid == pid
    }

    static var signingRequirement: String {
        if adaCLIVersion.hasSuffix("-dev") {
            return #"(identifier "com.permaevidence.briglia.mac.lab.host" or identifier "com.permaevidence.briglia.mac.test.host" or identifier "com.permaevidence.briglia.mac.vm.host")"#
        }
        return #"anchor apple generic and identifier "com.permaevidence.briglia.mac.host" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "D3NH2BPWCU""#
    }

    static func authenticated(_ fd: Int32) -> Bool {
        #if os(macOS)
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard HostContext.unified, let adopted = HostContext.parent, parent() == adopted,
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout<audit_token_t>.size else { return false }
        let pid = Int32(bitPattern: token.val.5)
        guard pid == adopted.pid else { return false }
        // Bind the guest lookup to this connection's process incarnation.
        let audit = withUnsafeBytes(of: token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit as String: audit] as CFDictionary
        var guest: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
              SecRequirementCreateWithString(signingRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let valid = SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
        return matches(adopted, current: parent(), pid: pid, valid: valid)
        #else
        return false
        #endif
    }
}

struct HostReport: Decodable {
    enum Failure: Error { case staleImage, invalidReport }
    struct Launch: Decodable, Equatable {
        let instance_id: String
        let image: Int
        static var current: Self { .init(instance_id: HostContext.instanceID, image: HostContext.image) }
    }
    struct Offer: Codable, Equatable {
        let offer_id: String
        let version: String
        let sequence: Int
        let host_api: Int
        var valid: Bool {
            HostReport.identifier(offer_id) && HostReport.version(version) && sequence > 0 && host_api > 0
        }
    }
    struct App: Decodable {
        let version: String
        let sequence: Int
        let offer: Offer?
        let checked_at: Int?
        let check: String
    }
    struct Receipt: Decodable {
        static let preAuthorizationFailures: Set<String> = ["not_opened", "failed", "superseded"]
        let id: String
        let step_gen: Int
        let state: String
        let txn: String?
        let outcome: String?
        var claim: String? = nil

        static func failureCode(_ value: String) -> Bool {
            value.utf8.count <= 49
                && value.range(of: #"^[a-z0-9_]{1,24}(:[a-z0-9_]{1,24})?\z"#, options: .regularExpression) != nil
        }

        static let terminal: Set<String> = ["done", "failed", "rolled_back", "damaged", "superseded", "not_opened"]
        static let states = terminal.union(["wanted", "claimed", "authorizing", "exchanging", "released", "expired"])
        var closesTransaction: Bool { Self.terminal.contains(state) || state == "released" || state == "expired" }

        var valid: Bool {
            guard HostReport.identifier(id), step_gen > 0, Self.states.contains(state),
                  txn.map(HostReport.identifier) != false, claim.map(HostReport.identifier) != false else { return false }
            // Internal receipts may use the state as shorthand. The wire
            // decoder requires an explicit string for every outcome.
            guard let outcome else { return true }
            return state == "failed" ? Self.failureCode(outcome) : outcome == state
        }
    }
    let generation: Int
    let adoption_id: String
    let launch: Launch
    let updater: String
    let host_api_max: Int
    let app: App
    let steps: [Receipt]
    let notices_acked: [String]

    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
    static func version(_ value: String) -> Bool {
        value.utf8.count <= 32 && value.range(of: #"^[0-9][0-9A-Za-z.+-]*\z"#, options: .regularExpression) != nil
    }
    var valid: Bool {
        UpgradeGeneration.hex(adoption_id) && ["ok", "unavailable", "leaving"].contains(updater) && host_api_max > 0
            && Self.identifier(launch.instance_id) && launch.image > 0 && notices_acked.allSatisfy(Self.identifier)
            && Self.version(app.version) && app.sequence >= 0 && app.offer?.valid != false
            && (app.checked_at ?? 0) >= 0 && ["ok", "failed", "none", "off"].contains(app.check)
            && (app.checked_at == nil) == (app.check == "none") && steps.allSatisfy(\.valid)
    }
}

/// A report belongs only to the current process image. Never persist the
/// management bit or derive host capability from the nonce or the report.
final class HostUpdates: @unchecked Sendable {
    #if os(macOS)
    static let shared = HostUpdates(currentParent: { HostPeer.parent() })
    #else
    static let shared = HostUpdates(currentParent: nil)
    #endif

    // The contract fixture supplies a parent for its own isolated receiver.
    // The live Linux receiver has no parent provider and cannot be managed.
    // Readers can probe the parent concurrently while the report is pinned.
    private let currentParent: (@Sendable () -> HostPeer.Parent?)?
    init(currentParent: (@Sendable () -> HostPeer.Parent?)?) {
        self.currentParent = currentParent
    }

    private let lock = HostContext.LaunchLock()
    private var latest: (HostReport, Int, ContinuousClock.Instant)?
    private var permission: (id: String, at: ContinuousClock.Instant)?
    /// The Mac app renews it about every second. Changed only by selftests, which can be slower than that.
    nonisolated(unsafe) static var permissionLasts = Duration.seconds(5)
    struct View {
        var kind = "none"
        var report: HostReport?
        var at: Int?
        var managed: Bool { kind == "managed" }
        var offer: HostReport.Offer? { managed ? report?.app.offer : nil }
        func selection(_ check: UpgradeObservation) -> UpgradeSelection {
            var choice = check.selection
            choice.offerID = offer?.offer_id
            return choice
        }
    }

    func record(_ report: HostReport, now: Int, instant: ContinuousClock.Instant = .now) {
        lock.write(); defer { lock.unlock() }
        latest = (report, now, instant)
    }

    /// The Mac app says that the update it started by itself may still begin: it is switched on, and nobody has come back
    /// to the Mac. Only it knows that. Without a fresh word the engine doesn't begin; what has begun goes on. The first one
    /// comes after the engine has taken the update.
    func permit(_ id: String, instant: ContinuousClock.Instant = .now) {
        lock.write(); defer { lock.unlock() }
        permission = (id, instant)
    }

    func permitted(_ id: String, instant: ContinuousClock.Instant = .now) -> Bool {
        lock.read(); defer { lock.unlock() }
        guard let permission, permission.id == id, instant >= permission.at else { return false }
        return instant - permission.at <= Self.permissionLasts
    }

    func view(generation: Int?, instant: ContinuousClock.Instant = .now) -> View {
        guard let currentParent, HostContext.isHosted else { return View() }
        guard HostContext.unified else { return View(kind: "legacy_host") }
        lock.read(); defer { lock.unlock() }
        guard latest?.0.generation == generation else { return View(kind: "host_unreported") }
        return checked(launch: .current, parent: HostContext.parent, currentParent: currentParent, instant: instant)
    }

    func managesDirectory(_ state: HostContext.State) -> Bool {
        guard let currentParent, state.features.contains("unified_updates"), lock.tryRead() else { return false }
        defer { lock.unlock() }
        return checked(launch: .init(instance_id: state.instanceID, image: state.image),
                       parent: state.parent, currentParent: currentParent, instant: .now).managed
    }

    private func checked(launch: HostReport.Launch, parent: HostPeer.Parent?,
                         currentParent: () -> HostPeer.Parent?, instant: ContinuousClock.Instant) -> View {
        guard let (report, at, received) = latest,
              report.launch == launch, let parent, parent == currentParent(),
              instant >= received, instant - received < .seconds(86_400) else {
            return View(kind: "host_unreported")
        }
        return View(kind: report.updater == "ok" ? "managed" : "host_unreported", report: report, at: at)
    }

    func invalidate() {
        lock.write(); defer { lock.unlock() }
        latest = nil
        permission = nil
    }

    var current: View {
        lock.read()
        let generation = latest?.0.generation
        lock.unlock()
        return view(generation: generation)
    }
}
