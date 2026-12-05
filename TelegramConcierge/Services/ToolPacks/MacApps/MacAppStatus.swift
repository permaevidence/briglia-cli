import Foundation
#if os(macOS)

// MARK: - `/status` and doctor lines of the official macOS apps (plan §26.3, §27, §30.9)
//
// Registered with `PackStatusHooks` (the assistant at start-up, `briglia
// doctor` before its pack section). Read-only: nothing here creates the
// store, and an install shows only while its supervisor holds the lock.

enum MacAppStatus {
    static let hookId = "macapps"

    /// Idempotent (the hook is replaced by id).
    static func register() {
        PackStatusHooks.register(.init(id: hookId, statusLines: { statusLines() }, doctorLines: { doctorLines() }))
    }

    /// `/status`: an install in progress (§26.3: the chat line first, then
    /// progress in `/status`) and the last HTML→PDF engine (§27).
    static func statusLines() -> [String] {
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return [] }
        var out: [String] = []
        for app in MacAppID.allCases {
            if let what = installing(app) { out.append("📦 Installing \(MacAppSpec.compiled(app).displayName): \(what)") }
        }
        if let e = lastEngine() { out.append("🖨️ Last HTML→PDF: \(e)") }
        return out
    }

    /// `briglia doctor`, after the pack lines: what Briglia installed (the
    /// receipts) and the last HTML→PDF engine.
    static func doctorLines() -> [String] {
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return [] }
        var out: [String] = []
        for app in MacAppID.allCases {
            guard let r = try? PackFS.readJSON(MacAppReceipt.self, MacAppInstallRef.receipt(app)) else { continue }
            out.append("· \(MacAppSpec.compiled(app).displayName) \(r.version): installed by Briglia at \(r.path) on \(day(r.installedAt))")
        }
        if let e = lastEngine() { out.append("· last HTML→PDF: \(e)") }
        return out
    }

    /// The live install's phase, or nil when no supervisor holds the lock
    /// (a progress file left by a dead attempt says nothing).
    static func installing(_ app: MacAppID) -> String? {
        guard PackCancel.liveAttempt(MacAppInstallRef.ref(app)) != nil else { return nil }
        guard let p = try? PackFS.readJSON(PackProgressRecord.self, MacAppInstallRef.progress(app)) else { return "starting" }
        switch p.phase {
        case "download":
            return p.total > 0 ? "downloading, \(min(99, Int(Double(p.bytes) / Double(p.total) * 100))) %" : "downloading"
        case "copy": return "copying"
        case "verify": return "checking"
        default: return p.phase
        }
    }

    /// The recorded last HTML→PDF result (`macapps/last-html-pdf.json`).
    static func lastEngine() -> String? {
        guard let r = try? PackFS.readJSON(HTMLPDFResult.self, MacAppRecords.lastRender) else { return nil }
        let engine: String?
        switch r.engine {
        case "chrome": engine = "Google Chrome" + (r.engineVersion.map { " \($0)" } ?? "")
        case "webkit": engine = "Apple WebKit" + (r.engineVersion.map { " \($0)" } ?? "")
        default: engine = nil
        }
        let why = r.reason.map { " (\($0))" } ?? ""
        if r.ok, let engine { return engine + why }
        if let engine { return "\(engine) failed: \(r.error ?? "render_failed")" + why }
        return "refused: \(r.error ?? "render_failed")" + why
    }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}
#endif
