import Foundation

// MARK: - `/status` and `briglia doctor` lines for Office conversion (plan §32.5)

enum OfficeStatus {
    static let hookId = "office"

    /// Idempotent (the hook is replaced by id).
    static func register() {
        PackStatusHooks.register(.init(id: hookId, statusLines: { statusLines() }, doctorLines: { doctorLines().map { "· " + $0 } }))
    }

    static func lastUsed() -> String? {
        guard let d = FileManager.default.contents(atPath: OfficeRecords.last.path),
              let r = try? JSONDecoder().decode(OfficeConvert.Last.self, from: d) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDateInToday(r.at) ? "HH:mm" : "yyyy-MM-dd HH:mm"
        return "last used \(f.string(from: r.at))" + (r.ok ? "" : ", failed: \(r.error ?? "?")")
    }

    /// One line; nil when there is nothing worth saying in `/status`.
    static func line(forStatus: Bool, table: PackPinTable = PackPinTable.compiled) -> String? {
        let last = lastUsed()
        #if os(macOS)
        if let phase = MacAppStatus.installing(.libreoffice) { return "Office conversion: Briglia is installing LibreOffice (\(phase))" }
        let det = MacAppDetector.cached(.libreoffice)
        if let app = det.selected {
            let mine = (try? PackFS.readJSON(MacAppReceipt.self, MacAppInstallRef.receipt(.libreoffice))).map { $0.path == app.bundle } ?? false
            let place = app.source == "user-applications" ? "~/Applications" : app.source == "applications" ? "/Applications" : app.path
            if forStatus && last == nil { return nil }
            return "Office conversion: LibreOffice \(app.version) (\(place), \(mine ? "installed by Briglia" : "yours"))" + (last.map { "; \($0)" } ?? "")
        }
        if forStatus && last == nil { return nil }
        // 0.2.76 (follow-up 7): after a failed install, not the first-use promise
        // (the LibreOffice line says why it failed).
        if let b = MacAppOutcome.blocking(.libreoffice, source: MacAppSource.compiled(.libreoffice)) {
            return b.kind == .refused
                ? "Office conversion: LibreOffice not installed (its install was refused; `briglia toolchain retry libreoffice`)"
                : "Office conversion: LibreOffice not installed (its last install failed; Briglia tries again after \(b.retryAfter.map { MacAppOutcome.localTime($0) } ?? "later"))"
        }
        return "Office conversion: LibreOffice not installed (Briglia installs the official app the first time a document needs it)"
        #else
        guard let platform = table.platform, let pin = table.pin(OfficePack.id), pin.platform(platform)?.provider == .private else { return nil }
        let state: String
        switch PackStore.isReady(OfficePack.id, table: table) {
        case .ready: state = "Briglia's, ready"
        case .notInstalled:
            if forStatus && !OfficeLinuxLibraries.needAppeared() { return nil }
            state = "not installed yet (installs on first use, ≈ 210 MB download)"
        case .refused: state = "REFUSED (a download did not match its fingerprint twice; `briglia-toolchain retry \(OfficePack.id)`)"
        case .damaged: state = "damaged (`briglia-toolchain fix \(OfficePack.id)`)"
        default: state = "not available"
        }
        var out = "Office conversion: LibreOffice \(pin.version) (\(state))" + (last.map { "; \($0)" } ?? "")
        if OfficeLinuxLibraries.needAppeared() {
            let missing = OfficeLinuxLibraries.missingHere(platform: platform)
            if !missing.isEmpty {
                let cmd = OfficeLinuxLibraries.installLine(missing: missing, manager: LinuxPackageMap.detectManager())
                out += "; system libraries missing" + (cmd.map { ": `\($0)`" } ?? " (\(missing.joined(separator: ", ")))")
            }
        }
        return out
        #endif
    }

    static func statusLines() -> [String] { line(forStatus: true).map { ["📄 " + $0] } ?? [] }
    static func doctorLines() -> [String] { line(forStatus: false).map { [$0] } ?? [] }
}
