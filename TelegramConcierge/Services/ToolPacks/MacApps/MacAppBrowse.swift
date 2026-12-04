import Foundation

// MARK: - Browse: the browser is chosen at spawn time (plan §26.4, §12 M5a)
//
// For every managed Playwright launch on macOS, `MCPRegistry` passes the exact
// executable chosen by detection (§26.2) in `PLAYWRIGHT_MCP_EXECUTABLE_PATH`,
// never Playwright's default `chrome` channel (which looks only at
// `/Applications/Google Chrome.app` and could pick an older or an invalid
// copy), and `PLAYWRIGHT_MCP_SANDBOX=1` (§25.3 item 5). These variables live
// only in the spawn environment; the saved MCP entry never changes.

enum ManagedBrowseRuntime {
    static let executableKey = "PLAYWRIGHT_MCP_EXECUTABLE_PATH"
    static let sandboxKey = "PLAYWRIGHT_MCP_SANDBOX"
    /// When no verified Chrome exists, Playwright gets a path that cannot
    /// run, so it fails with an error naming the cause instead of launching
    /// an unverified copy it found by itself.
    static let notInstalledPath = "/nonexistent/briglia-google-chrome-not-installed"

    /// The runtime-only variables for one managed spawn. Linux is unchanged
    /// here (its pack Chromium fallback is M5a's Linux half).
    static func environment(_ detection: MacAppDetection?) -> [String: String] {
        #if os(macOS)
        return [executableKey: detection?.selected?.executable ?? notInstalledPath, sandboxKey: "1"]
        #else
        return [:]
        #endif
    }

    /// Detection runs off the cooperative pool: a cold deep signature check
    /// of Chrome takes seconds.
    static func spawnEnvironment() async -> (env: [String: String], detection: MacAppDetection?) {
        #if os(macOS)
        let detection: MacAppDetection = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: MacAppDetector.cached(.chrome)) }
        }
        return (environment(detection), detection)
        #else
        return ([:], nil)
        #endif
    }

    /// One line for telemetry and the MCP log: which browser, and which
    /// copies were refused.
    static func describe(_ d: MacAppDetection?) -> String {
        guard let d else { return "browser: platform default" }
        var s = d.selected.map { "browser: Google Chrome \($0.version) at \($0.bundle)" }
            ?? "browser: no verified Google Chrome found"
        if !d.rejected.isEmpty {
            s += "; not used: " + d.rejected.map { "\($0.path) (\($0.reason))" }.joined(separator: "; ")
        }
        return s
    }
}
