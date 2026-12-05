import Foundation

// MARK: - Network-off admission for HTML→PDF on macOS (plan §26.4, §27.3)
//
// A render engine may print only if the exact build actually executed and
// the exact isolation configuration are proven:
// - Chrome: the (version, isolationConfigId) pair is in the proven list
//   (compiled; extended later by the signed advisory, M6) AND a local
//   loopback self-test passed for this version, executable path and
//   configuration.
// - WebKit: the (build, isolationConfigId) pair is in the proven list, or a
//   complete local matrix record exists for this build, configuration and
//   network environment (§27.3; the local matrix is a later piece).
// Otherwise: Chrome → the WebKit fallback; WebKit → `render_isolation_unavailable`.

struct HTMLPDFProven: Codable, Equatable, Sendable {
    enum Engine: String, Codable, Sendable { case chrome, webkit }
    var engine: Engine
    /// Chrome: the full `CFBundleShortVersionString`; WebKit: the loaded
    /// framework's `CFBundleVersion`.
    var version: String
    var isolationConfigId: String
}

enum HTMLPDFProvenList {
    /// Pairs for which Briglia's CI passed the full canary matrix. Empty
    /// until that CI job exists: plan acceptance admits no build by itself.
    static let compiled: [HTMLPDFProven] = []

    static var effective: [HTMLPDFProven] {
        compiled + (MacAppSeams.overrides?.proven ?? [])
    }

    /// Exact match only: a same-major patch release that is not listed is
    /// not admitted.
    static func contains(_ engine: HTMLPDFProven.Engine, version: String, configId: String) -> Bool {
        effective.contains { $0.engine == engine && $0.version == version && $0.isolationConfigId == configId }
    }
}

/// Canonical id of a set of isolation settings (`sha256` of canonical JSON).
enum HTMLPDFConfigId {
    static func of(_ value: PackJSONValue) -> String { PackCanonicalJSON.sha256Hex(value) }
}

// MARK: - Local self-test records (cached in the shared store, §26.4 item 2)

/// `briglia-packs/macapps/chrome-selftest.json`: the last PASSING local
/// self-test. The key is the version, the executable path, the code
/// directory hash and the isolationConfigId; a change of any one
/// invalidates it. Failures are not
/// cached (the next render tries again).
struct ChromeSelfTestRecord: Codable, Equatable, Sendable {
    var version: String
    var executable: String
    /// The exact code that passed (a rebuilt or replaced app with the same
    /// version string is a different code and must pass again).
    var cdhash: String
    var isolationConfigId: String
    var passedAt: Date
    var productionTcp: Int
    var productionUdp: Int
    var controlTcp: Int
    var controlUdp: Int
}

/// `briglia-packs/macapps/launched.json`: (executable, version) pairs that
/// have started at least once. The first launch of a pair gets the 30 s start
/// deadline (§26.4: a Gatekeeper prompt would hang the child).
struct MacAppLaunchRecord: Codable, Equatable, Sendable {
    var entries: [String]
}

enum MacAppRecords {
    static var dir: URL { PackStorePaths.root.appendingPathComponent("macapps", isDirectory: true) }
    static var chromeSelfTest: URL { dir.appendingPathComponent("chrome-selftest.json") }
    static var launched: URL { dir.appendingPathComponent("launched.json") }
    static var lastRender: URL { dir.appendingPathComponent("last-html-pdf.json") }

    static func passingSelfTest(version: String, executable: String, cdhash: String, configId: String) -> ChromeSelfTestRecord? {
        guard let r = try? PackFS.readJSON(ChromeSelfTestRecord.self, chromeSelfTest) else { return nil }
        return (r.version == version && r.executable == executable && r.cdhash == cdhash && r.isolationConfigId == configId) ? r : nil
    }

    static func launchKey(_ executable: String, _ version: String) -> String { "\(version) \(executable)" }

    static func hasLaunched(_ executable: String, _ version: String) -> Bool {
        ((try? PackFS.readJSON(MacAppLaunchRecord.self, launched))?.entries ?? []).contains(launchKey(executable, version))
    }

    /// Best effort: a lost record only means the next launch gets the
    /// shorter first-launch deadline again.
    static func recordLaunch(_ executable: String, _ version: String) {
        var r = (try? PackFS.readJSON(MacAppLaunchRecord.self, launched)) ?? MacAppLaunchRecord(entries: [])
        let key = launchKey(executable, version)
        guard !r.entries.contains(key) else { return }
        r.entries = Array((r.entries + [key]).suffix(32))
        try? PackFS.writeJSON(r, launched)
    }
}
