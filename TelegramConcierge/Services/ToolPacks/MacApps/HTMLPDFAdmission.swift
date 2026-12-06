import Foundation

// MARK: - Network-off admission of the macOS WebKit fallback (plan §27.3, §31.1 item 5)
//
// WebKit may print only if the exact build actually loaded and its isolation
// configuration are proven: the (build, isolationConfigId) pair is in the
// proven list (compiled; empty, since v7.8 has no CI job for it), or a
// complete local matrix record exists for this build, configuration and
// network environment. Otherwise `render_isolation_unavailable`. (The
// official Chrome no longer prints PDFs, §31.1 item 3; the pinned
// headless shell is admitted by its per-pin matrix and the per-generation
// self-test, §31.5.)

struct HTMLPDFProven: Codable, Equatable, Sendable {
    enum Engine: String, Codable, Sendable { case webkit }
    var engine: Engine
    /// The loaded framework's `CFBundleVersion`.
    var version: String
    var isolationConfigId: String
}

enum HTMLPDFProvenList {
    /// Pairs for which a full canary matrix passed in CI. Empty: v7.8 drops
    /// that job (§31.1 item 5); WebKit is admitted by the local matrix.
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

// MARK: - Records in the shared store (`briglia-packs/macapps/`)

enum MacAppRecords {
    static var dir: URL { PackStorePaths.root.appendingPathComponent("macapps", isDirectory: true) }
    /// The last HTML→PDF result, for `/status` and doctor (§27.5, §31.8).
    static var lastRender: URL { dir.appendingPathComponent("last-html-pdf.json") }
}
