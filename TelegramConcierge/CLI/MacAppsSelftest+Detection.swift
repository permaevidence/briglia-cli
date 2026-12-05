import Foundation
#if os(macOS)
import Darwin

extension MacAppsHarness {
    // MARK: Compiled identities (§26.2)

    func runSpecs() {
        run("specs") {
            let c = MacAppSpec.production(.chrome), l = MacAppSpec.production(.libreoffice)
            check("MA1", "Chrome's compiled requirement is the plan's (bundle id, Apple anchor, Google's TeamID)",
                  c.requirement == #"identifier "com.google.Chrome" and anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV""#
                  && c.bundleId == "com.google.Chrome" && c.teamId == "EQHXZ8M8AV" && c.bundleName == "Google Chrome.app", c.requirement)
            check("MA2", "LibreOffice's compiled requirement is the plan's (bundle id, Apple anchor, TDF's TeamID)",
                  l.requirement == #"identifier "org.libreoffice.script" and anchor apple generic and certificate leaf[subject.OU] = "7P5S3ZLCN7""#
                  && l.bundleId == "org.libreoffice.script" && l.teamId == "7P5S3ZLCN7" && l.bundleName == "LibreOffice.app", l.requirement)
            // An ad-hoc app with the right bundle id must fail the production
            // requirement: the anchor and the TeamID are enforced.
            let app = try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "158.0.1.1")
            let prod = MacCodeCheck.validate(app.path, requirement: c.requirement, depth: .deep)
            let fixture = MacCodeCheck.validate(app.path, requirement: MacAppsFixture.spec(.chrome).requirement, depth: .deep)
            check("MA3", "the production requirement refuses an ad-hoc copy that the fixture requirement accepts",
                  !prod.ok && fixture.ok, "prod \(prod) fixture \(fixture)")
            let strict = MacCodeCheck.validate(app.path, requirement: MacAppsFixture.spec(.chrome).requirement, depth: .strict)
            check("MA4", "strict validation of the same fixture passes (the deep/strict flags compile)", strict.ok, "\(strict)")
            let bad = MacCodeCheck.validate(app.path, requirement: "identifier (", depth: .deep)
            check("MA5", "a requirement that does not parse is a failure, never a pass", !bad.ok, "\(bad)")
        }
    }

    // MARK: Detection (§26.2, §26.9)

    func runDetection() {
        run("detect system") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "155.0.8059.41")
            let d = MacAppDetector.detect(.chrome)
            check("MA10", "a valid app in /Applications is selected, with its executable resolved inside the bundle",
                  d.selected?.source == "applications" && d.selected?.version == "155.0.8059.41"
                  && d.selected?.executable == (MacAppDetector.realPath(sysApps.path)! + "/Google Chrome.app/Contents/MacOS/Google Chrome"),
                  "\(d)")
            check("MA11", "LibreOffice is not found when only Chrome exists", MacAppDetector.detect(.libreoffice).selected == nil)
        }
        run("detect user") {
            try MacAppsFixture.makeApp(in: userApps, .libreoffice, version: "26.8.3.1")
            let d = MacAppDetector.detect(.libreoffice)
            check("MA12", "a valid app only in ~/Applications is selected from there",
                  d.selected?.source == "user-applications" && d.selected?.executable.hasSuffix("/LibreOffice.app/Contents/MacOS/soffice") == true, "\(d)")
        }
        run("detect both") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "155.0.8059.41")
            try MacAppsFixture.makeApp(in: userApps, .chrome, version: "158.0.8127.108")
            let d = MacAppDetector.detect(.chrome)
            check("MA13", "with copies in both folders the highest version wins (~/Applications 158 over /Applications 155)",
                  d.selected?.version == "158.0.8127.108" && d.valid.count == 2, "\(d)")
        }
        run("detect both reversed") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "158.0.8127.110")
            try MacAppsFixture.makeApp(in: userApps, .chrome, version: "158.0.8127.9")
            let d = MacAppDetector.detect(.chrome)
            check("MA14", "versions compare numerically (…110 beats …9), not as text", d.selected?.version == "158.0.8127.110"
                  && d.selected?.source == "applications", "\(d)")
        }
        run("detect symlink") {
            let elsewhere = group.appendingPathComponent("elsewhere")
            try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            let real = try MacAppsFixture.makeApp(in: elsewhere, .chrome, version: "158.0.1.1")
            try FileManager.default.createSymbolicLink(at: sysApps.appendingPathComponent("Google Chrome.app"), withDestinationURL: real)
            let d = MacAppDetector.detect(.chrome)
            check("MA15", "a linked app is validated and executed at its real location",
                  d.selected?.bundle == MacAppDetector.realPath(real.path) && d.selected?.executable.hasPrefix(MacAppDetector.realPath(real.path)!) == true, "\(d)")
        }
    }

    func runRejections() {
        run("reject impostor") {
            let bad = try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "999.0.0.0", signing: .otherIdentity)
            let before = MacAppsFixture.treeDigest(group)
            let d = MacAppDetector.detect(.chrome)
            check("MA20", "a copy with the right name and bundle id but another signer is rejected, never selected",
                  d.selected == nil && d.rejected.first?.path == bad.path && d.rejected.first?.reason.contains("signature") == true, "\(d)")
            check("MA21", "detection writes nothing and leaves the rejected copy untouched", MacAppsFixture.treeDigest(group) == before)
            try MacAppsFixture.makeApp(in: userApps, .chrome, version: "150.0.0.1")
            let d2 = MacAppDetector.detect(.chrome)
            check("MA22", "an invalid /Applications copy beside a valid ~/Applications copy: the valid one is used even though older",
                  d2.selected?.source == "user-applications" && d2.selected?.version == "150.0.0.1" && d2.rejected.count == 1, "\(d2)")
        }
        run("reject broken") {
            let app = try MacAppsFixture.makeApp(in: sysApps, .libreoffice, version: "26.8.3.1")
            let exe = app.appendingPathComponent("Contents/MacOS/soffice")
            // One byte inside the signed code (not after it: bytes appended
            // past the signature are outside what it covers).
            var bytes = try Data(contentsOf: exe)
            bytes[MacAppsFixture.firstSliceOffset(bytes) + 0x100] ^= 0xFF
            try bytes.write(to: exe)
            let d = MacAppDetector.detect(.libreoffice)
            check("MA23", "a broken signature (executable changed after signing) is rejected",
                  d.selected == nil && d.rejected.first?.reason.contains("signature") == true, "\(d)")
            let plist = app.appendingPathComponent("Contents/Info.plist")
            try MacAppsFixture.makeApp(in: userApps, .libreoffice, version: "26.8.3.1")
            var info = try PropertyListSerialization.propertyList(from: Data(contentsOf: userApps.appendingPathComponent("LibreOffice.app/Contents/Info.plist")), format: nil) as! [String: Any]
            info["CFBundleShortVersionString"] = "99.0.0.0"
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: userApps.appendingPathComponent("LibreOffice.app/Contents/Info.plist"))
            let d2 = MacAppDetector.detect(.libreoffice)
            check("MA24", "an Info.plist edited after signing (version raised) is rejected by the seal",
                  d2.selected == nil && d2.rejected.count == 2, "\(d2)")
            _ = plist
        }
        run("reject fakes") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "158.0.0.1", signing: .unsigned)
            let d = MacAppDetector.detect(.chrome)
            check("MA25", "an unsigned folder with the right name and bundle id is rejected", d.selected == nil && d.rejected.count == 1, "\(d)")
            try MacAppsFixture.makeApp(in: userApps, .chrome, version: "158.0.0.1", bundleId: "com.example.notchrome")
            let d2 = MacAppDetector.detect(.chrome)
            check("MA26", "a folder named like the app with another bundle id is rejected before any signature check",
                  d2.rejected.contains { $0.reason.contains("bundle id") }, "\(d2)")
        }
        run("reject shapes") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "158.0.0.1", executable: "../escape")
            try FileManager.default.createDirectory(at: userApps.appendingPathComponent("Google Chrome.app"), withIntermediateDirectories: true)
            let d = MacAppDetector.detect(.chrome)
            check("MA27", "an executable name with a slash, or a folder without Info.plist, is rejected",
                  d.selected == nil && d.rejected.count == 2
                  && d.rejected.contains { $0.reason.contains("CFBundleExecutable") } && d.rejected.contains { $0.reason.contains("Info.plist") }, "\(d)")
            let file = group.appendingPathComponent("x")
            PacksFixture.forceRemove(userApps)
            try FileManager.default.createDirectory(at: userApps, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
            try FileManager.default.createSymbolicLink(at: userApps.appendingPathComponent("Google Chrome.app"), withDestinationURL: file)
            let d2 = MacAppDetector.detect(.chrome)
            check("MA28", "a name that is a file (or a link to one) is rejected", d2.rejected.contains { $0.reason.contains("not an application folder") }, "\(d2)")
        }
        run("swap during detection") {
            let staging = group.appendingPathComponent("staging", isDirectory: true)
            let v2 = try MacAppsFixture.makeApp(in: staging, .chrome, version: "2.0.0.1")
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "1.0.0.1")
            let target = sysApps.appendingPathComponent("Google Chrome.app")
            let spec = MacAppSpec.compiled(.chrome)
            let r = MacAppDetector.examine(.init(path: target.path, source: "applications"), spec: spec) {
                let aside = self.group.appendingPathComponent("aside.app")
                _ = rename(target.path, aside.path)
                _ = rename(v2.path, target.path)
            }
            var stable = ""
            if case .valid(let c) = MacAppDetector.examine(.init(path: target.path, source: "applications"), spec: spec) { stable = "\(c.version) \(c.cdhash)" }
            if case .rejected(let rej) = r {
                check("MA32", "an app swapped between the file reads and the signature check is rejected (never old version + new hash)",
                      rej.reason.contains("changed during detection") && stable.hasPrefix("2.0.0.1 "), "\(rej) / now \(stable)")
            } else { check("MA32", "an app swapped during detection is rejected", false, "\(r)") }
        }
        run("versions") {
            let ok = MacAppVersion.parse("158.0.8127.108") == [158, 0, 8127, 108] && MacAppVersion.parse("26.8.3.1") == [26, 8, 3, 1]
            let bad = ["", "1..2", "1.2a", "-1", "1.2.3.4.5.6.7", "１.2"].allSatisfy { MacAppVersion.parse($0) == nil }
            check("MA29", "versions parse as dotted decimals only", ok && bad)
            check("MA30", "comparison: missing parts are 0, unparseable is lowest",
                  MacAppVersion.compare("158.0", "158.0.0.0") == .orderedSame
                  && MacAppVersion.compare("bogus", "1") == .orderedAscending
                  && MacAppVersion.compare("26.8.10", "26.8.9") == .orderedDescending)
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "beta-1")
            check("MA31", "an app whose version does not parse is rejected", MacAppDetector.detect(.chrome).rejected.first?.reason == "no readable version")
        }
    }

    // MARK: Cache and seams

    func runCacheAndSeams() {
        run("cache") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "155.0.1.1")
            let t0 = Date()
            let a = MacAppDetector.cached(.chrome, now: t0)
            PacksFixture.forceRemove(sysApps.appendingPathComponent("Google Chrome.app"))
            let b = MacAppDetector.cached(.chrome, now: a.checkedAt.addingTimeInterval(59))
            check("MA40", "within 60 s the cached answer is reused", b == a && b.selected != nil)
            let c = MacAppDetector.cached(.chrome, now: a.checkedAt.addingTimeInterval(61))
            check("MA41", "after 60 s detection runs again", c.selected == nil)
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "155.0.1.1")
            MacAppDetector.invalidate(.chrome)
            check("MA42", "invalidate drops the cached answer", MacAppDetector.cached(.chrome).selected != nil)
        }
        run("seams") {
            let broken = group.appendingPathComponent("broken.json")
            try Data("{not json".utf8).write(to: broken)
            setenv(MacAppSeams.key, broken.path, 1)
            let locs = MacAppDetector.candidateLocations(MacAppSpec.compiled(.chrome))
            check("MA43", "an unreadable seam file fails closed: no folders, no LaunchServices, production specs",
                  locs.isEmpty && MacAppSpec.compiled(.chrome) == MacAppSpec.chrome, "\(locs)")
            let env = [MacAppSeams.key: broken.path]
            check("MA44", "the seam is ignored for a release version",
                  PackSeams.env(MacAppSeams.key, environment: env, version: "0.2.75") == nil
                  && PackSeams.env(MacAppSeams.key, environment: env, version: "0.2.75-dev") != nil)
            try writeSeam(floors: ["chrome": "158.0.8127.108"])
            let c155 = MacAppCandidate(path: "/x", bundle: "/x", version: "155.0.8059.41", executable: "/x/e", source: "applications", cdhash: "00", requirement: "r")
            var c158 = c155; c158.version = "158.0.8127.108"
            check("MA45", "a user app below the safe minimum gets one notice (EN/IT); at the minimum, none",
                  MacAppFloors.notice(c155, app: .chrome) == "Your Google Chrome 155.0.8059.41 is older than the safe minimum 158.0.8127.108; please update it."
                  && MacAppFloors.notice(c155, app: .chrome, italian: true)?.hasPrefix("Il tuo Google Chrome 155.0.8059.41") == true
                  && MacAppFloors.notice(c158, app: .chrome) == nil && MacAppFloors.notice(c155, app: .libreoffice) == nil)
        }
    }

    // MARK: Browse spawn environment (§26.4, §12 M5a)

    func runBrowse() {
        run("browse") {
            try MacAppsFixture.makeApp(in: sysApps, .chrome, version: "155.0.1.1", signing: .otherIdentity)
            try MacAppsFixture.makeApp(in: userApps, .chrome, version: "150.0.1.1")
            let d = MacAppDetector.detect(.chrome)
            let env = ManagedBrowseRuntime.environment(d)
            check("MA50", "Browse gets the verified ~/Applications executable, never the invalid /Applications copy, and the sandbox on",
                  env[ManagedBrowseRuntime.executableKey] == d.selected?.executable
                  && env[ManagedBrowseRuntime.executableKey]?.contains("home-Applications") == true
                  && env[ManagedBrowseRuntime.sandboxKey] == "1", "\(env)")
            let none = ManagedBrowseRuntime.environment(MacAppDetection(app: .chrome, selected: nil, valid: [], rejected: [], checkedAt: Date()))
            check("MA51", "with no verified Chrome the executable is a path that cannot run (no fallback to Playwright's own search)",
                  none[ManagedBrowseRuntime.executableKey] == ManagedBrowseRuntime.notInstalledPath && none[ManagedBrowseRuntime.sandboxKey] == "1")
            let merged = MCPRegistry.managedBrowseEnvironment(
                base: ["PLAYWRIGHT_MCP_EXECUTABLE_PATH": "/evil/chrome", "PLAYWRIGHT_MCP_SANDBOX": "0", "PATH": "/usr/bin"], runtime: env)
            check("MA52", "the runtime choice overrides inherited or entry values; other variables are kept",
                  merged[ManagedBrowseRuntime.executableKey] == d.selected?.executable && merged["PLAYWRIGHT_MCP_SANDBOX"] == "1" && merged["PATH"] == "/usr/bin")
            check("MA53", "the description names the browser and the refused copy",
                  ManagedBrowseRuntime.describe(d).contains("150.0.1.1") && ManagedBrowseRuntime.describe(d).contains("not used:"))
            let user = MCPServerConfig(name: "playwright", command: "npx", arguments: ["@playwright/mcp@latest"], environment: [:],
                                       disabled: false, secretRefs: [], description: nil, managed: nil)
            let token = String(repeating: "a", count: 16)
            let layout = ManagedPlaywright.Layout()
            let managed = ManagedPlaywright.managedConfig(token: token, layout: layout, basedOn: nil)
            check("MA54", "only the managed entry gets the runtime browser choice; a user-authored entry is left alone",
                  MCPRegistry.isManagedBrowse(managed) && !MCPRegistry.isManagedBrowse(user),
                  "managed shape \(ManagedPlaywright.shape(of: managed, layout: layout))")
        }
    }
}
#endif
