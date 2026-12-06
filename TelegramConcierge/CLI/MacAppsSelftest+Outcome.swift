import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

#if os(macOS)
// MARK: - M6c (plan §35.2, §35.3, §35.5): what a failed app install leaves
//
// The fresh-Mac gate found ~300 MB downloaded again on every Office request
// after a refusal (F2) and the converter answering "installing" without the
// real cause (F3). These checks drive the real supervisor against loopback
// fixtures (as B3's checks do) with a cool-down the test chooses.

extension MacAppsHarness {
    func outcomeEnv(cooldownMs: Int) -> [String: String] { ["BRIGLIA_PACK_TEST_MACAPP_COOLDOWN_MS": "\(cooldownMs)"] }

    func record(_ id: MacAppID) -> MacAppOutcomeRecord? {
        let src = MacAppSource.compiled(id)
        return (try? PackFS.readJSON(MacAppOutcomeRecord.self, MacAppOutcome.recordURL(id, digest: src.digest))) ?? nil
    }

    func kept(_ id: MacAppID) -> Bool {
        RuntimeFS.kind(MacAppOutcome.keptURL(id, digest: MacAppSource.compiled(id).digest).path) == .regular
    }

    func runInstallOutcome() {
        run("install outcome cooldown") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                // A notarization that cannot be confirmed: cool-down, never a refusal.
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                let first = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                let rec = record(.libreoffice)
                check("MO1", "outcome: an unconfirmed notarization is a cool-down record with a deadline, never a refusal",
                      first.report?.cause == .notarization_unconfirmed && rec?.kind == .cooldown && rec?.retryAfter != nil
                        && first.retryAfter != nil && first.recorded == true, "\(describe(first)) \(String(describing: rec))")
                check("MO2", "outcome: the verified image is kept for the next attempt", kept(.libreoffice))
                let ann = MacAppsCounter()
                let again = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000), announced: ann)
                check("MO3", "outcome: during the cool-down a request downloads nothing, announces nothing and returns the stored cause",
                      again.blocked == true && again.report?.cause == .notarization_unconfirmed && again.retryAfter != nil
                        && s.hits("/lo-current.dmg") == 1 && ann.value == 0, "\(describe(again)) hits=\(s.hits("/lo-current.dmg")) ann=\(ann.value)")
                // The deadline passes and notarization is now confirmed: the kept image installs without a download.
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                var r = try PackFS.readJSON(MacAppOutcomeRecord.self, MacAppOutcome.recordURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest))!
                r.retryAfter = Date().addingTimeInterval(-1)
                try PackFS.writeJSON(r, MacAppOutcome.recordURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest))
                let after = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                check("MO4", "outcome: after the deadline the kept image is re-verified and installed with no new download",
                      after.outcome == .installed && s.hits("/lo-current.dmg") == 1, "\(describe(after)) hits=\(s.hits("/lo-current.dmg"))")
                check("MO5", "outcome: success clears the record and the kept image", record(.libreoffice) == nil && !kept(.libreoffice))
                check("MO6", "outcome: nothing of the attempts is left", installLeftovers(.libreoffice).isEmpty, "\(installLeftovers(.libreoffice))")
            }
        }
        run("install outcome kept image") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                let keptURL = MacAppOutcome.keptURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest)
                // A damaged kept image is never used: it is re-verified and replaced by a download.
                if let h = FileHandle(forWritingAtPath: keptURL.path) { h.seek(toFileOffset: 100); h.write(Data([0xFF, 0x00, 0xFF])); try? h.close() }
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO7", "kept: a kept image that fails re-verification is dropped and downloaded again",
                      r.outcome == .installed && s.hits("/lo-current.dmg") == 2, "\(describe(r)) hits=\(s.hits("/lo-current.dmg"))")
            }
        }
        run("install outcome refusal") {
            try withAppServer { s in
                let empty = try makeAppImage(.libreoffice, version: "26.8.3.1", withApp: false)
                s.set("/lo-current.dmg", .init(body: empty))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: empty)])
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                let rec = record(.libreoffice)
                check("MO8", "refusal: a pinned image without the app is an established property — refused, image dropped, one notice",
                      r.report?.cause == .archive_unsafe && rec?.kind == .refused && !kept(.libreoffice) && r.refusalNotice != nil,
                      "\(describe(r)) \(String(describing: rec))")
                let again = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO9", "refusal: no automatic retry and no second notice", again.blocked == true && again.refusalNotice == nil
                      && s.hits("/lo-current.dmg") == 1, "\(describe(again))")
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let retried = installApp(.libreoffice, retry: true, env: outcomeEnv(cooldownMs: 0))
                check("MO10", "refusal: an explicit retry makes one attempt and clears the refusal",
                      retried.outcome == .installed && record(.libreoffice) == nil, describe(retried))
            }
        }
        run("install outcome per digest") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                var a = fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")
                a.version = "26.8.3.1"
                var b = a; b.version = "26.8.3.2"
                try writeInstallSeam([a])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                try writeInstallSeam([b])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                try writeInstallSeam([a])
                let againA = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                check("MO11", "digest: another pin's attempt never resets this pin's cool-down (A, B, A: A stays blocked)",
                      againA.blocked == true && s.hits("/lo-current.dmg") == 2, "\(describe(againA)) hits=\(s.hits("/lo-current.dmg"))")
                // A legacy `refused` file of pin A seen first by pin B becomes A's record.
                try writeInstallSeam([b])
                let bSrc = MacAppSource.compiled(.libreoffice)
                MacAppOutcome.clear(.libreoffice, source: bSrc)
                try writeInstallSeam([a])
                let aSrc = MacAppSource.compiled(.libreoffice)
                MacAppOutcome.clear(.libreoffice, source: aSrc)
                try PackFS.writeJSON(PackRefusal(pinDigest: aSrc.digest, actualSha256: ["x"], urls: [], at: Date()),
                                     PackStorePaths.pinFile(MacAppInstallRef.ref(.libreoffice), "refused"))
                try writeInstallSeam([b])
                _ = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                try writeInstallSeam([a])
                let legacy = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0))
                check("MO12", "digest: a legacy refusal converted by another pin still refuses its own pin",
                      legacy.blocked == true && legacy.report?.cause == .hash_mismatch_repeated, describe(legacy))
            }
        }
        run("install outcome unreadable") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let url = MacAppOutcome.recordURL(.libreoffice, digest: MacAppSource.compiled(.libreoffice).digest)
                try PackFS.ensureDir(url.deletingLastPathComponent())
                try Data("{not json".utf8).write(to: url)
                let r = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 600_000))
                check("MO13", "unreadable: an unreadable record never passes silently (a short cool-down, store_error)",
                      r.blocked == true && r.report?.cause == .store_error && s.hits("/lo-current.dmg") == 0, describe(r))
            }
        }
        run("install outcome answers") {
            let rep = PackFailureReport.make("libreoffice", step: .verify, cause: .notarization_unconfirmed,
                                             details: ["reason": "Apple's notarization service could not be reached"],
                                             userAction: "Check the internet connection.")
            let iso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
            let cool = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .failed(rep, retryAfter: iso, error: nil) })
            let json = OfficeConvertResult.failed(cool).json
            check("MO14", "answers: a cool-down answers engine_unavailable with its cause, action and retry_after (never installing)",
                  cool.error == "engine_unavailable" && cool.cause == "notarization_unconfirmed" && json.contains("\"retry_after\"")
                    && json.contains("\"user_must_act\":true") && cool.launcherExit == 69, json)
            let legacy = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .legacyStarted })
            check("MO15", "answers: a pre-§35 assistant's bare `started` is not reported as installing",
                  legacy.error == "engine_unavailable" && legacy.cause == "release_mismatch", "\(legacy)")
            let live = OfficeEngine.requestInstall(reason: "convert", installing: "downloading, 40 %", post: { _ in .noAssistant })
            let accepted = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .started })
            check("MO16", "answers: installing only for a live or just-accepted install",
                  live.error == "engine_installing" && accepted.error == "engine_installing" && accepted.launcherExit == 75)
            var v2ok = false
            let offline = PackFailureReport.make("libreoffice", step: .verify, cause: .offline)
            let encoded = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(offline))) ?? [:]
            if case .failed(let r?, let t?, nil) = OfficeEngine.decodePost(["v": 2, "state": "failed", "retry_after": iso, "report": encoded]) {
                v2ok = r.cause == .offline && t == iso
            }
            check("MO17", "answers: a v1 reply is legacy, a v2 failure carries its report",
                  OfficeEngine.decodePost(["state": "started"]) == .legacyStarted && v2ok)
            let blocked = MacAppInstallRequests.encode(.failed(MacAppInstallResult(outcome: .failed, app: "libreoffice", report: rep,
                                                                                    retryAfter: Date().addingTimeInterval(60))), app: .libreoffice)
            check("MO18", "answers: the owner's socket answer is versioned and carries the report",
                  blocked["v"] as? Int == 2 && blocked["state"] as? String == "failed" && blocked["report"] != nil && blocked["retry_after"] != nil,
                  "\(blocked)")
        }
        run("install outcome notarization") {
            try withAppServer { s in
                let good = try makeAppImage(.libreoffice, version: "26.8.3.1")
                s.set("/lo-current.dmg", .init(body: good))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good, notarization: "identifier \"org.briglia.not-notarized\"")])
                let offline = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "accept-developer-id"]) { $1 })
                check("MO21", "notarization: when the requirement fails a Gatekeeper assessment runs; a plain Developer ID answer (offline) is a cool-down that says to check the internet",
                      offline.report?.cause == .notarization_unconfirmed && offline.report?.details["assessment_source"] == "Developer ID"
                        && offline.report?.userAction?.contains("internet") == true && record(.libreoffice)?.kind == .cooldown, describe(offline))
                let labelOnly = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "accept"]) { $1 })
                check("MO22", "notarization: a 'Notarized' assessment label alone never admits the app; the requirement decides",
                      labelOnly.report?.cause == .notarization_unconfirmed && labelOnly.report?.details["assessment_source"] == "Notarized Developer ID"
                        && RuntimeFS.kind(target(.libreoffice).path) == .absent, describe(labelOnly))
                let hung = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "hang:600"]) { $1 })
                check("MO23", "notarization: an assessment that does not answer in time ends as a cool-down (timedOut), nothing installed",
                      hung.report?.cause == .notarization_unconfirmed && hung.report?.details["assessment"] == "timedOut"
                        && installLeftovers(.libreoffice).isEmpty, describe(hung))
                try writeInstallSeam([fixtureSource(.libreoffice, server: s, dmg: good)])
                let ok = installApp(.libreoffice, env: outcomeEnv(cooldownMs: 0).merging(["BRIGLIA_PACK_TEST_ASSESS": "reject"]) { $1 })
                check("MO24", "notarization: a requirement that passes needs no assessment (the reject seam is never consulted)",
                      ok.outcome == .installed, describe(ok))
            }
        }
        run("browse no gui") {
            let token = "0123456789abcdef"
            let inv = ManagedPlaywright.managedInvocation(token: token, layout: ManagedPlaywright.Layout())
            let managed = MCPServerConfig(name: "playwright", command: inv.command, arguments: inv.arguments, environment: [:], disabled: false,
                                          secretRefs: [], description: nil, managed: ManagedPlaywright.managedMarker(token: token))
            let user = MCPServerConfig(name: "playwright", command: "npx", arguments: ["@playwright/mcp@0.0.1"], environment: [:], disabled: false,
                                       secretRefs: [], description: nil, managed: nil)
            setenv("BRIGLIA_PACK_TEST_NO_GUI", "1", 1)
            let refused = MCPRegistry.browseDispatchRefusal(managed)
            let userRefused = MCPRegistry.browseDispatchRefusal(user)
            unsetenv("BRIGLIA_PACK_TEST_NO_GUI")
            let withGUI = MCPRegistry.browseDispatchRefusal(managed)
            let obj = refused.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            check("MO25", "browse: without a GUI session the managed Browse call is a structured refusal (no_gui_session, user_must_act); a user's own server and a GUI session pass",
                  obj?["cause"] as? String == "no_gui_session" && obj?["error"] as? String == "browse_unavailable" && obj?["user_must_act"] as? Bool == true
                    && userRefused == nil && (withGUI == nil || !WebKitPDFHelper.hasGUISession()), "\(String(describing: refused))")
        }
        run("browse environment") {
            let root = group.appendingPathComponent("env-root")
            let env = MCPRegistry.managedPlaywrightEnvironment(base: ["PATH": "/usr/bin"], server: true, dataRoot: root)
            let npm = MCPRegistry.managedPlaywrightEnvironment(base: ["TMPDIR": "/given/"], server: false, dataRoot: root)
            check("MO26", "env: Briglia's Playwright runs keep Node's compile cache in Briglia's folder and a private TMPDIR; the default assistant's Browse profile is Briglia's own",
                  env["NODE_COMPILE_CACHE"] == root.appendingPathComponent("cache/node-compile-cache").path
                    && (env["TMPDIR"] ?? "").hasPrefix("/var/folders/") && !(env["TMPDIR"] ?? "/tmp").hasPrefix("/tmp")
                    && env["PLAYWRIGHT_MCP_USER_DATA_DIR"] == root.appendingPathComponent("browser-profile").path
                    && npm["PLAYWRIGHT_MCP_USER_DATA_DIR"] == nil && npm["TMPDIR"] == "/given/"
                    && RuntimeFS.kind(root.appendingPathComponent("browser-profile").path) == .directory, "\(env) \(npm)")
        }
        run("browse quiet launch") {
            let root = group.appendingPathComponent("quiet-root")
            let reviewed = ManagedBrowseRuntime.quietLaunch(major: 158, dataRoot: root)
            let fallback = ManagedBrowseRuntime.quietLaunch(major: 161, dataRoot: root)
            func args(_ env: [String: String]) -> [String] {
                guard let f = env["PLAYWRIGHT_MCP_CONFIG"], let d = FileManager.default.contents(atPath: f),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let b = o["browser"] as? [String: Any],
                      let l = b["launchOptions"] as? [String: Any] else { return [] }
                return (l["args"] as? [String]) ?? []
            }
            let ra = args(reviewed), fa = args(fallback)
            let features = ra.first { $0.hasPrefix("--disable-features=") } ?? ""
            check("MO29", "quiet launch: a reviewed Chrome major gets --test-type and one --disable-features repeating Playwright's list plus the three quiet features",
                  ra.contains("--test-type") && ManagedBrowseRuntime.playwrightDisabledFeatures.allSatisfy { features.contains($0) }
                    && ["MacAppCodeSignClone", "NativeNotifications", "SystemNotifications"].allSatisfy { features.contains($0) }
                    && ra.filter { $0.hasPrefix("--disable-features=") }.count == 1, "\(ra)")
            check("MO30", "quiet launch: an unreviewed major gets no --test-type and no --disable-blink-features switch, yet stops Playwright from adding one",
                  !fa.contains("--test-type") && !fa.contains { $0.hasPrefix("--disable-blink-features") } && fa.contains { $0.contains("--disable-blink-features") }
                    && reviewed[ManagedBrowseRuntime.policyKey] == "reviewed" && fallback[ManagedBrowseRuntime.policyKey] == "fallback"
                    && ManagedBrowseRuntime.policy(major: nil) == .fallback, "\(fa)")
            check("MO31", "quiet launch: Chrome's crash database goes to Briglia's folder, never the default Chrome folder",
                  reviewed["BREAKPAD_DUMP_LOCATION"] == root.appendingPathComponent("browser-crashpad").path
                    && RuntimeFS.kind(root.appendingPathComponent("browser-crashpad").path) == .directory)
        }
        run("toolchain status mac") {
            check("MO27", "status: lines for the user say `briglia toolchain`, lines for the agent keep `briglia-toolchain`",
                  ToolchainCommand.userSpelling("FAILED; `briglia-toolchain retry ffmpeg`") == "FAILED; `briglia toolchain retry ffmpeg`")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: selfBinary)
            p.arguments = ["toolchain", "status"]
            p.environment = installEnvironment()
            let out = Pipe(); p.standardOutput = out; p.standardError = out
            try p.run(); p.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            check("MO28", "status: `briglia toolchain status` on a Mac shows packs and the official apps, not the legacy poppler/imagemagick toolchain",
                  !text.contains("poppler") && !text.contains("imagemagick") && !text.contains("rootfs") && text.contains("Official apps:")
                    && !text.contains("briglia-toolchain "), text)
        }
        run("menu responses") {
            let empty = String(decoding: QuickSetupHTTPServer.serialize(.status(404)), as: UTF8.self)
            check("MO19", "menu: an empty error response is typed text, never left for the browser to sniff",
                  empty.contains("Content-Type: text/plain; charset=utf-8") && empty.contains("404 Not Found\n"), empty)
            let page = String(decoding: QuickSetupHTTPServer.serialize(QuickSetupRouter.usedLinkPage), as: UTF8.self)
            check("MO20", "menu: a used menu link answers a small HTML page with status 404",
                  page.hasPrefix("HTTP/1.1 404") && page.contains("Content-Type: text/html; charset=utf-8") && page.contains("already used"), page)
        }
    }
}
#endif
