import Foundation

/// The structured failure report (plan §7.1): one JSON object, prepended by
/// the skill loader, printed by launchers on stderr, or returned by
/// `briglia-toolchain` (M1c). M1a produces the store-level causes.
struct PackFailureReport: Codable, Equatable, Sendable {
    enum Step: String, Codable, Sendable {
        case download, hash, unpack, dependency, selftest, disk, permission, refused
        case removal, admission
        /// The official macOS apps (§26.3): signature and notarization
        /// checks of the copied app, and its move into ~/Applications.
        case verify, install
    }
    enum Cause: String, Codable, Sendable {
        case offline, http, timeout, network_blocked, hash_mismatch, hash_mismatch_repeated, archive_unsafe
        case disk_full, no_permission, missing_system_lib, dependency_failed, selftest_failed, upstream_gone
        case cancelled, cancel_pending, busy_orphan, busy_removing, busy_in_use, survivors_unconfirmed
        case release_mismatch, assistant_not_running
        case lsreg_cleanup_failed, store_error
        case missing_system_tool, attach_unresolved
        /// The python pack's offline pip or byte-code step failed (§4.2).
        case package_install_failed
        /// The official macOS apps (§26.3, §26.6).
        case signature_invalid, notarization_unconfirmed, user_app_conflict, briglia_update_required, below_floor
    }
    var pack: String
    var name: String?
    var version: String?
    var pin: String?
    var platform: String?
    var step: Step
    var cause: Cause
    var details: [String: String] = [:]
    var userMustAct: Bool = false
    var userAction: String?
    var nextActions: [String] = []

    enum CodingKeys: String, CodingKey {
        case pack, name, version, pin, platform, step, cause, details
        case userMustAct = "user_must_act", userAction = "user_action", nextActions = "next_actions"
    }

    /// `{"briglia_pack_failure": {...}}`, keys sorted.
    var json: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let body = try? enc.encode(["briglia_pack_failure": self]),
              let s = String(data: body, encoding: .utf8) else { return "{\"briglia_pack_failure\":{}}" }
        return s
    }

    /// A distro-provided pack whose programs are missing (§7.1): the exact
    /// install line when the package manager is known (Layer 1, M3).
    static func distroMissing(_ pack: String, tools: [String], statusOf: String? = nil,
                              manager: String? = LinuxPackageMap.detectManager()) -> PackFailureReport {
        let action: String
        if let line = LinuxPackageMap.installLine(tools: tools, manager: manager) {
            action = "Install \(tools.joined(separator: ", ")) with `\(line)` (it needs this computer's password)."
        } else {
            action = "Install \(tools.joined(separator: ", ")) with this computer's package manager (sudo)."
        }
        return .make(pack, step: .dependency, cause: .missing_system_tool, details: ["missing": tools.joined(separator: " ")],
                     userAction: action, next: ["briglia-toolchain status \(statusOf ?? pack)"])
    }

    static func make(_ pack: String, ref: PackPinRef? = nil, step: Step, cause: Cause,
                     details: [String: String] = [:], userAction: String? = nil, next: [String] = []) -> PackFailureReport {
        let pin = ref.flatMap { PackPinTable.compiled.pin($0.pack) }
        return PackFailureReport(pack: pack, name: pin?.names["en"], version: ref?.version,
                                 pin: ref.map { String($0.digest.prefix(16)) }, platform: PackPlatform.current?.rawValue,
                                 step: step, cause: cause, details: details,
                                 userMustAct: userAction != nil, userAction: userAction, nextActions: next)
    }
}
