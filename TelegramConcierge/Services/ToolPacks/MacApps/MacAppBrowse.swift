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
    /// `verifiedStamp`: the bundle stamp taken when detection verified this
    /// version (review r4); a later replacement then differs at dispatch.
    static func environment(_ detection: MacAppDetection?, verifiedStamp: String? = nil, dataRoot: URL = StoragePaths.dataRoot) -> [String: String] {
        #if os(macOS)
        var env = [executableKey: detection?.selected?.executable ?? notInstalledPath, sandboxKey: "1"]
        for (k, v) in quietLaunch(major: detection?.selected.flatMap { major($0.version) }, dataRoot: dataRoot) { env[k] = v }
        if let b = detection?.selected?.bundle { env[bundleKey] = b; env[stampKey] = verifiedStamp ?? stamp(b) ?? "-" }
        return env
        #else
        return [:]
        #endif
    }

    // MARK: a quiet first launch (plan §35.6, fresh-Mac gate F6)

    /// Playwright-core's own `--disable-features` list (the pinned
    /// 1.63.0-alpha `chromiumSwitches`). Chrome honours only the LAST
    /// `--disable-features`, so Briglia's list must repeat it.
    static let playwrightDisabledFeatures = ["AvoidUnnecessaryBeforeUnloadCheckSync", "DestroyProfileOnBrowserClose", "DialMediaRouteProvider",
        "GlobalMediaControls", "HttpsUpgrades", "LensOverlay", "MediaRouter", "PaintHolding", "ThirdPartyStoragePartitioning",
        "BlockOriginHeaderModificationOnRedirect", "Translate", "AutoDeElevate", "OptimizationHints", "msForceBrowserSignIn",
        "msEdgeUpdateLaunchServicesPreferredVersion"]
    /// The fresh-Mac VM probes (§35.12): `MacAppCodeSignClone` caused the App
    /// Management notice, `NativeNotifications`/`SystemNotifications` the
    /// two "Google Chrome Notifications" notices.
    static let quietFeatures = ["MacAppCodeSignClone", "NativeNotifications", "SystemNotifications"]
    /// Chrome majors whose `--test-type` uses were reviewed (§35.15): no
    /// sandbox, isolation, Safe Browsing, certificate or network effect.
    static let testTypeReviewedMajors: Set<Int> = [155, 156, 157, 158]

    static func major(_ version: String) -> Int? { version.split(separator: ".").first.flatMap { Int($0) } }

    enum LaunchPolicy: String { case reviewed, fallback }
    static func policy(major: Int?) -> LaunchPolicy { major.map { testTypeReviewedMajors.contains($0) } == true ? .reviewed : .fallback }

    /// The launch arguments for the policy. Reviewed: `--test-type` hides the
    /// bad-flags bar while `AutomationControlled` stays disabled. Fallback:
    /// no `--test-type`, and no `--disable-blink-features` at all (an
    /// argument containing that text stops Playwright MCP from adding it).
    static func launchArguments(_ p: LaunchPolicy) -> [String] {
        let features = "--disable-features=" + (playwrightDisabledFeatures + quietFeatures).joined(separator: ",")
        switch p {
        case .reviewed: return ["--test-type", features]
        case .fallback: return [features, "--briglia-omit--disable-blink-features"]
        }
    }

    /// The config file (`PLAYWRIGHT_MCP_CONFIG`) and the crash-dump folder.
    /// Chrome keeps its Crashpad database under the DEFAULT profile folder
    /// even with `--user-data-dir` (chrome_paths.cc, DIR_CRASH_DUMPS); macOS
    /// counts that folder as Chrome's data and showed "Data Access Blocked"
    /// for Terminal. `BREAKPAD_DUMP_LOCATION` moves it into Briglia's folder.
    static func quietLaunch(major: Int?, dataRoot: URL) -> [String: String] {
        let p = policy(major: major)
        let dir = dataRoot.appendingPathComponent("browse", isDirectory: true)
        let crash = dataRoot.appendingPathComponent("browser-crashpad", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.createDirectory(at: crash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("playwright-mcp-\(p.rawValue).json")
        let config: [String: Any] = ["browser": ["launchOptions": ["args": launchArguments(p)]]]
        var env: [String: String] = ["BREAKPAD_DUMP_LOCATION": crash.path, policyKey: p.rawValue]
        if let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
           (try? PrivateStorage.writeAtomically(data, to: file, mode: 0o600)) != nil {
            env["PLAYWRIGHT_MCP_CONFIG"] = file.path
        } else {
            // Never launch with Playwright's defaults silently (review r1).
            env[policyKey] = failedPolicy
        }
        return env
    }
    /// Recorded in the spawn environment: the registry compares it with the
    /// policy for the Chrome it would launch now (§35.6 item 1).
    static let policyKey = "BRIGLIA_BROWSE_LAUNCH_POLICY"
    static let failedPolicy = "config-failed"
    /// The Chrome bundle the server was spawned for and its identity stamp
    /// (Info.plist inode, size, change time): an in-place update changes it.
    static let bundleKey = "BRIGLIA_BROWSE_BUNDLE"
    static let stampKey = "BRIGLIA_BROWSE_BUNDLE_STAMP"

    static func stamp(_ bundle: String) -> String? {
        #if os(macOS)
        var st = stat()
        guard lstat(bundle + "/Contents/Info.plist", &st) == 0 else { return nil }
        return "\(st.st_ino)-\(st.st_size)-\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)-\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)"
        #else
        return nil
        #endif
    }

    /// Detection runs off the cooperative pool: a cold deep signature check
    /// of Chrome takes seconds.
    static func spawnEnvironment() async -> (env: [String: String], detection: MacAppDetection?) {
        #if os(macOS)
        let v: (MacAppDetection, String?) = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: verifiedDetectionWithStamp()) }
        }
        return (environment(v.0, verifiedStamp: v.1), v.0)
        #else
        return ([:], nil)
        #endif
    }

    /// The Info.plist stamp of each bundle at the moment detection last
    /// verified it (review r2): a cached detection whose bundle changed since
    /// is refreshed before its version decides the launch policy.
    nonisolated(unsafe) private static var verifiedStamps: [String: String] = [:]
    private static let stampLock = NSLock()

    static func verifiedDetection() -> MacAppDetection { verifiedDetectionWithStamp().0 }

    /// Detection and the stamp its version belongs to: the stamp is read
    /// before detection and again after; a change in between (an in-place
    /// update) detects again, so the pair never mixes two copies.
    static func verifiedDetectionWithStamp() -> (MacAppDetection, String?) {
        var d = MacAppDetector.cached(.chrome)
        for _ in 0..<3 {
            guard let b = d.selected?.bundle else { return (d, nil) }
            let before = stamp(b) ?? "-"
            stampLock.lock(); let known = verifiedStamps[b]; stampLock.unlock()
            if known != before {
                MacAppDetector.invalidate(.chrome)
                d = MacAppDetector.detect(.chrome)
                guard d.selected?.bundle == b else { continue }
            }
            let after = stamp(b) ?? "-"
            if after == before {
                stampLock.lock(); verifiedStamps[b] = before; stampLock.unlock()
                return (d, before)
            }
            stampLock.lock(); verifiedStamps[b] = nil; stampLock.unlock()
        }
        // Still changing: no stamp, so dispatch refuses and the next call retries.
        return (d, "unsettled")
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

// MARK: - Linux Browse fallback (plan §12 M5a, §31.7)
//
// When no Google Chrome is installed (`google-chrome`/`google-chrome-stable`),
// managed Browse runs Briglia's pinned `chromium` pack, chosen at spawn time
// in the runtime environment only: the executable, `chromium` as the
// browser, the fonts pack's fontconfig, and in both cases
// `PLAYWRIGHT_MCP_SANDBOX=1` (0.0.80 defaults the chrome-for-testing channel
// to `--no-sandbox` on Linux; M0 §3.4). The registry holds the pack's `.use`
// lease while the server lives. Not installed: the assistant installs it in
// the background and the first tool call waits for it, then respawns.
enum LinuxBrowse {
    static let browserKey = "PLAYWRIGHT_MCP_BROWSER"

    struct Spawn {
        var env: [String: String]
        var lease: PackUseLease?
        var withoutBrowser: Bool
        var describe: String
    }

    static func userChrome(find: (String) -> String? = { PlatformBinary.find($0) }) -> String? {
        find("google-chrome") ?? find("google-chrome-stable")
    }

    /// Pure: the runtime variables for one spawn.
    static func environment(userChrome: String?, packExecutable: String?, fontsConf: String?) -> [String: String] {
        if userChrome != nil { return [ManagedBrowseRuntime.sandboxKey: "1"] }
        var env = [ManagedBrowseRuntime.executableKey: packExecutable ?? ManagedBrowseRuntime.notInstalledPath,
                   browserKey: "chromium", ManagedBrowseRuntime.sandboxKey: "1"]
        if let fontsConf { env["FONTCONFIG_FILE"] = fontsConf }
        return env
    }

    static func spawn(owner: PackOwner = .shared, find: (String) -> String? = { PlatformBinary.find($0) }) -> Spawn {
        if let c = userChrome(find: find) {
            return Spawn(env: environment(userChrome: c, packExecutable: nil, fontsConf: nil), lease: nil, withoutBrowser: false,
                         describe: "browser: Google Chrome at \(c)")
        }
        #if os(Linux)
        LinuxChromiumSystem.recordNeed("browse")
        #endif
        let table = owner.table
        if case .admitted(let lease) = PackStore.admit(LinuxBrowsePack.pack, table: table), let dir = lease.paths[LinuxBrowsePack.pack] {
            let exe = dir + "/" + LinuxBrowsePack.member
            // An absolute copy per fonts generation (fontconfig 2.13.1 reads
            // the pack's relative <dir> against the server's folder).
            let fonts = lease.paths["fonts"].map { dir in
                PackFontsConfig.write(packConf: dir + "/fonts.conf", into: MacAppRecords.dir.appendingPathComponent("fontconfig", isDirectory: true),
                                      name: URL(fileURLWithPath: dir).lastPathComponent + ".conf")
            }
            return Spawn(env: environment(userChrome: nil, packExecutable: exe, fontsConf: fonts), lease: lease, withoutBrowser: false,
                         describe: "browser: Briglia's Chromium \(table.pin(LinuxBrowsePack.pack)?.version ?? "?") at \(exe)")
        }
        _ = owner.request(LinuxBrowsePack.pack, pins: table.digest, origin: .background)
        return Spawn(env: environment(userChrome: nil, packExecutable: nil, fontsConf: nil), lease: nil, withoutBrowser: true,
                     describe: "browser: none yet (Briglia's Chromium is being installed)")
    }

    /// The first tool call of a server spawned without a browser: wait for
    /// the pack (bounded), nil when it is ready.
    static func ensurePack(owner: PackOwner = .shared, timeout: TimeInterval = 600) async -> String? {
        let pack = LinuxBrowsePack.pack
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let a = owner.request(pack, pins: owner.table.digest, origin: .launcher)
                if a.state == .ready { cont.resume(returning: nil); return }
                if a.state != .installing {
                    cont.resume(returning: "Browsing needs a browser: Google Chrome is not installed and Briglia's Chromium could not be installed (\(a.report?.cause.rawValue ?? a.state.rawValue))")
                    return
                }
                let r = owner.waitForJob(pack, timeout: timeout)
                if case .ok = PackStore.resolveClosure(pack, table: owner.table) { cont.resume(returning: nil); return }
                cont.resume(returning: "Browsing needs a browser: Briglia's Chromium is not ready (\(r.map { "\($0)" } ?? "still installing"))")
            }
        }
    }

    /// K10 (§13): while Browse runs on the pack, `/status` and doctor say so.
    static func statusLine(find: (String) -> String? = { PlatformBinary.find($0) }) -> String? {
        guard userChrome(find: find) == nil, case .ok = PackStore.resolveClosure(LinuxBrowsePack.pack, table: .compiled) else { return nil }
        return "🌐 Browse is using Briglia's built-in browser. Installing Google Chrome gives faster security updates."
    }
}
