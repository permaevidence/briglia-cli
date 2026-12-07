import Foundation

/// Selftests that re-run the binary from a hard link in a temporary folder
/// put Briglia's resource bundle beside that link (a symlink), so the child
/// finds it the way an installed binary does. The default build system's
/// `Bundle.module` looks only beside the executable; only
/// `--build-system native` also falls back to the absolute build folder,
/// which hid the missing bundle (M6a gate, built like ci.yml). Test-only.
enum SelftestBundle {
    static let names = ["briglia-cli_briglia.bundle", "briglia-cli_briglia.resources"]

    /// The bundle beside `source`, else the one SwiftPM's accessor resolved.
    static func resolved(beside source: URL) -> URL {
        let dir = source.deletingLastPathComponent()
        if let b = names.map({ dir.appendingPathComponent($0) }).first(where: { RuntimeFS.kind($0.path) == .directory }) { return b }
        return Bundle.module.bundleURL
    }

    /// Links the bundle beside `linked` (no-op when one is already there).
    static func linkBeside(_ linked: URL, source: URL) {
        let bundle = resolved(beside: source)
        let dest = linked.deletingLastPathComponent().appendingPathComponent(bundle.lastPathComponent)
        if RuntimeFS.kind(dest.path) == .absent { try? FileManager.default.createSymbolicLink(at: dest, withDestinationURL: bundle) }
    }
}
