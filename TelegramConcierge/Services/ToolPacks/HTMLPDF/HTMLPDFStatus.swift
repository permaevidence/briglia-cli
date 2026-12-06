import Foundation

// MARK: - `/status` and doctor: the HTML→PDF engine (plan §31.8)
//
// macOS shows these through `MacAppStatus` (its hook already carries the
// official apps); Linux registers this hook. Read-only.

enum HTMLPDFStatus {
    static let hookId = "html-pdf"

    static func register() {
        PackStatusHooks.register(.init(id: hookId, statusLines: { statusLines() }, doctorLines: { doctorLines() }))
    }

    static func statusLines() -> [String] {
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return [] }
        var out: [String] = []
        if let e = lastEngine() { out.append("🖨️ Last HTML→PDF: \(e)") }
        #if os(Linux)
        if let b = LinuxBrowse.statusLine() { out.append(b) }
        #endif
        return out
    }

    static func doctorLines() -> [String] {
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return [] }
        var out: [String] = []
        if let e = lastEngine() { out.append("· last HTML→PDF: \(e)") }
        #if os(Linux)
        if let b = LinuxBrowse.statusLine() { out.append("· " + b) }
        #endif
        return out
    }

    /// The recorded last HTML→PDF result (`macapps/last-html-pdf.json`).
    static func lastEngine() -> String? {
        guard let r = try? PackFS.readJSON(HTMLPDFResult.self, MacAppRecords.lastRender) else { return nil }
        let engine: String?
        switch r.engine {
        case HeadlessShellPDF.pack: engine = "Briglia's Chrome headless shell" + (r.engineVersion.map { " \($0)" } ?? "")
        case "webkit": engine = "Apple WebKit" + (r.engineVersion.map { " \($0)" } ?? "")
        default: engine = nil
        }
        let why = r.reason.map { " (\($0))" } ?? ""
        if r.ok, let engine { return engine + (r.engine == "webkit" ? why : "") }
        if let engine { return "\(engine) failed: \(r.error ?? "render_failed")" + why }
        if r.error == "engine_installing" { return "waiting: engine_installing" + (r.packStatus.map { ", \($0)" } ?? "") }
        return "refused: \(r.error ?? "render_failed")" + why
    }
}
