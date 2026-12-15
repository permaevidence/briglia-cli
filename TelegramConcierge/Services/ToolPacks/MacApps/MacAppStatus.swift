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
        PackStatusHooks.register(.init(id: hookId, statusLines: { statusLines() }, doctorLines: { doctorLines() },
                                       statusWithoutUpdates: { statusLines(includeUpdates: false) }))
    }

    /// `/status`: an install in progress (§26.3: the chat line first, then
    /// progress in `/status`) and the last HTML→PDF engine (§27).
    static func statusLines(includeUpdates: Bool = true) -> [String] {
        func line(_ app: MacAppID, _ block: MacAppOutcome.Blocking) -> String {
            if !includeUpdates, block.report.cause == .briglia_update_required {
                return "⚠️ \(MacAppSpec.compiled(app).displayName) could not be installed: the bundled version is below the safe minimum."
            }
            return MacAppOutcome.statusLine(app, block)
        }
        // Owner-only failures first: they may exist before any store does.
        let memory = MacAppID.allCases.compactMap { app in
            MacAppInstallOwner.memoryFailure(app).map { line(app, .init(report: $0.0, kind: .cooldown, retryAfter: $0.1)) }
        }
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return memory }
        var out: [String] = []
        for app in MacAppID.allCases {
            if let what = installing(app) { out.append("📦 Installing \(MacAppSpec.compiled(app).displayName): \(what)") }
            else if let b = MacAppOutcome.blocking(app, source: MacAppSource.compiled(app)), !verifiedPresent(app) { out.append(line(app, b)) }
            else if let m = MacAppInstallOwner.memoryFailure(app) {
                out.append(line(app, .init(report: m.0, kind: .cooldown, retryAfter: m.1)))
            }
            _ = memory
        }
        if let e = lastEngine() { out.append("🖨️ Last HTML→PDF: \(e)") }
        return out
    }

    /// `briglia doctor`, after the pack lines: what Briglia installed (the
    /// receipts) and the last HTML→PDF engine.
    static func doctorLines() -> [String] {
        let memory = MacAppID.allCases.compactMap { app in
            MacAppInstallOwner.memoryFailure(app).map { "· " + MacAppOutcome.statusLine(app, .init(report: $0.0, kind: .cooldown, retryAfter: $0.1)) }
        }
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return memory }
        var out: [String] = memory
        let officeHook = PackStatusHooks.all.contains { $0.id == OfficeStatus.hookId }
        for app in MacAppID.allCases {
            // LibreOffice: the Office conversion line already says "installed by Briglia" (§34.7 item 2).
            if app == .libreoffice && officeHook { continue }
            guard let r = try? PackFS.readJSON(MacAppReceipt.self, MacAppInstallRef.receipt(app)) else { continue }
            out.append("· \(MacAppSpec.compiled(app).displayName) \(r.version): installed by Briglia at \(r.path) on \(day(r.installedAt))")
        }
        for app in MacAppID.allCases {
            guard let b = MacAppOutcome.blocking(app, source: MacAppSource.compiled(app)), !verifiedPresent(app) else { continue }
            let d = b.report.details.filter { $0.key != "reason" }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
            out.append("· " + MacAppOutcome.statusLine(app, b) + (d.isEmpty ? "" : " [\(d)]"))
        }
        if let e = lastEngine() { out.append("· last HTML→PDF: \(e)") }
        return out
    }

    /// A verified copy is in use: an earlier failure record that could not
    /// be cleared (store not writable) is stale, not reported (review r4).
    static func verifiedPresent(_ app: MacAppID) -> Bool { MacAppDetector.cached(app).selected != nil }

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

    /// `briglia toolchain status` on macOS (plan §35.8): the official apps.
    static func toolchainLines() -> [String] {
        MacAppID.allCases.map { app in
            let name = MacAppSpec.compiled(app).displayName
            if let what = installing(app) { return "\(name): installing (\(what))" }
            let kept = MacAppOutcome.keptBytes(app)
            let keptText = kept > 0 ? "; kept download \((kept + 999_999) / 1_000_000) MB (`briglia toolchain remove \(app.rawValue)`)" : ""
            if let sel = MacAppDetector.detect(app).selected { return "\(name) \(sel.version): ready (\(sel.bundle))\(keptText)" }
            if let b = MacAppOutcome.blocking(app, source: MacAppSource.compiled(app)) { return MacAppOutcome.statusLine(app, b) + keptText }
            return "\(name): not installed (installs on first use, or `briglia toolchain install \(app.rawValue)`)\(keptText)"
        }
    }

    /// The recorded last HTML→PDF result (§31.8).
    static func lastEngine() -> String? { HTMLPDFStatus.lastEngine() }

    private static func day(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}
#endif
