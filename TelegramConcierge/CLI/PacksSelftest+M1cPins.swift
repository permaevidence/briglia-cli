import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c: compiled pins, developer-tool detection, launcher writing (TU1–TU29)

extension PacksHarness {
    func runM1c() {
        runM1cPins()
        runM1cCLT()
        runM1cLaunchers()
        runM1cRun()
        runM1cOwner()
        runM1cToolchain()
        runM1cRetained()
        runM1cStatus()
        runM1cRoundOne()
        runM1cRoundTwo()
        runM1cRoundThree()
        runM1cRoundFour()
    }

    func runM1cPins() {
        run("m1c compiled pins") {
            let g = PackPinTable.generated
            check("TU1", "pins: the generated table decodes, matches its recorded SHA-256 and the generator's table digest",
                  g.problem == nil && !g.table.pins.isEmpty && g.table.digest == PackPinsGenerated.tableDigest, g.problem ?? "")
            let py = (try? JSONSerialization.jsonObject(with: Data(PackPinsGenerated.pinDigestsJSON.utf8))) as? [String: [String: String]] ?? [:]
            var mismatches: [String] = []
            for pin in g.table.pins {
                for p in PackPlatform.allCases where pin.platform(p)?.provider == .private {
                    if pin.digest(for: p) != py[pin.id]?[p.rawValue] { mismatches.append("\(pin.id)/\(p.rawValue)") }
                }
            }
            check("TU2", "pins: every pin identity Swift computes equals the one scripts/toolchain_pins.py computed",
                  mismatches.isEmpty && !py.isEmpty, "\(mismatches)")
            var bad: [String] = []
            for pin in g.table.pins {
                for p in PackPlatform.allCases {
                    guard let pp = pin.platform(p), pp.provider == .private else { continue }
                    if pp.installedBytes <= 0 || pp.peakBytes <= 0 || pp.artifacts.isEmpty { bad.append("\(pin.id)/\(p.rawValue) sizes") }
                    // The python pack's members are recorded at install (§4.2):
                    // its commands name a safe path its lock-bound payload has.
                    // A members-digest pin (M5b, §32.3) carries no list: its
                    // commands name a safe path; the pin script checked them.
                    for c in pp.commands where !PackCommand.validName(c.name)
                        || (pp.lockSha256 == nil && pp.membersDigest == nil ? !pp.members.contains(where: { $0.path == c.member && $0.type == .file })
                                                 : !(PackStore.safeRelative(c.member) && pp.members.isEmpty)) {
                        bad.append("\(pin.id)/\(p.rawValue) command \(c.name)")
                    }
                    for a in pp.artifacts where !a.urls.allSatisfy({ $0.hasPrefix("https://") }) || !PackPin.validDigest(a.sha256) { bad.append("\(pin.id) \(a.name)") }
                }
            }
            check("TU3", "pins: every compiled command names a pinned file member; https addresses, recorded hashes and sizes", bad.isEmpty, "\(bad)")
            let tampered = PackPinTable.decodeGenerated(json: PackPinsGenerated.pinsJSON.replacingOccurrences(of: "16.0.0", with: "16.0.1"),
                                                        sha256: PackPinsGenerated.pinsSha256, tableDigest: PackPinsGenerated.tableDigest)
            let wrongDigest = PackPinTable.decodeGenerated(json: PackPinsGenerated.pinsJSON, sha256: PackPinsGenerated.pinsSha256,
                                                           tableDigest: String(repeating: "0", count: 64))
            check("TU4", "pins: a table that differs from its recorded hash or digest is never used (no pins, a doctor problem)",
                  tampered.table.pins.isEmpty && tampered.problem != nil && wrongDigest.table.pins.isEmpty && wrongDigest.problem != nil)
            unsetenv("BRIGLIA_PACK_TEST_PINS")
            check("TU5", "pins: without the test seam the binary uses exactly the generated table",
                  PackPinTable.compiled.digest == PackPinsGenerated.tableDigest)
        }
    }

    func runM1cCLT() {
        run("m1c developer tools") {
            #if os(macOS)
            let root = group.appendingPathComponent("clt", isDirectory: true)
            func mk(_ rel: String) throws {
                let f = root.appendingPathComponent(rel)
                try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\n".utf8).write(to: f)
                chmod(f.path, 0o755)
            }
            var touched: [String] = []
            func probe(dev: String?, link: String?) -> PackCLT.Probe {
                PackCLT.Probe(developerDir: dev.map { root.path + $0 },
                              readLink: { p in touched.append(p); return p == PackCLT.selectLink ? link.map { root.path + $0 } : nil },
                              isRegularExecutable: { p in
                                  touched.append(p)
                                  // Fake roots: the absolute CLT folder maps into the test root.
                                  let mapped = p.hasPrefix(root.path) ? p : root.path + p
                                  var st = stat()
                                  return stat(mapped, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && access(mapped, X_OK) == 0
                              })
            }
            try mk("Xcode.app/Contents/Developer/usr/bin/git")
            try mk("Library/Developer/CommandLineTools/usr/bin/git")
            let xcode = PackCLT.developerGit(probe(dev: nil, link: "/Xcode.app/Contents/Developer"))
            let appForm = PackCLT.developerGit(probe(dev: "/Xcode.app", link: nil))
            let badDev = PackCLT.developerGit(probe(dev: "/nowhere", link: "/Xcode.app/Contents/Developer"))
            let stale = PackCLT.developerGit(probe(dev: nil, link: "/Gone.app/Contents/Developer"))
            check("TU6", "developer tools: the xcode-select link, DEVELOPER_DIR as an .app, and an invalid DEVELOPER_DIR deciding alone",
                  xcode == root.path + "/Xcode.app/Contents/Developer/usr/bin/git" && appForm == xcode && badDev == nil,
                  "\(String(describing: xcode)) \(String(describing: appForm)) \(String(describing: badDev))")
            check("TU7", "developer tools: a stale selection falls back to the Command Line Tools folder",
                  stale == "/Library/Developer/CommandLineTools/usr/bin/git", "\(String(describing: stale))")
            try FileManager.default.removeItem(at: root.appendingPathComponent("Library"))
            let none = PackCLT.developerGit(probe(dev: nil, link: "/Gone.app/Contents/Developer"))
            check("TU8", "developer tools: with no developer directory at all the tools are missing (detection reads paths only)",
                  none == nil && !touched.contains { $0.hasPrefix("/usr/bin/") }, "\(String(describing: none))")
            #else
            check("TU6", "developer tools: macOS only (Linux never reports them missing)", !PackCLT.toolsMissing())
            #endif
            check("TU9", "developer tools: 94 shim names plus xcrun, each a plain command name",
                  PackCLT.placeholderNames.count == 95 && Set(PackCLT.placeholderNames).count == 95
                  && PackCLT.placeholderNames.allSatisfy(PackCommand.validName) && PackCLT.placeholderNames.contains("git")
                  && PackCLT.placeholderNames.contains("python3"))
        }
    }

    func launcherContext(missingTools: Bool = false) -> PackLaunchers.Context {
        PackLaunchers.Context(table: table, binary: selfPath, profile: "default",
                              binDir: group.appendingPathComponent("bin", isDirectory: true),
                              fallbackDir: group.appendingPathComponent("fallback-bin", isDirectory: true),
                              developerToolsMissing: missingTools)
    }

    func runM1cLaunchers() {
        run("m1c launchers") {
            // A binary path with a quote and a space: the launcher passes
            // every argument through unchanged.
            let weird = group.appendingPathComponent("it's a dir", isDirectory: true)
            try FileManager.default.createDirectory(at: weird, withIntermediateDirectories: true)
            let fake = weird.appendingPathComponent("brig'lia")
            try Data("#!/bin/sh\nfor a in \"$@\"; do printf '[%s]' \"$a\"; done\n".utf8).write(to: fake)
            chmod(fake.path, 0o755)
            let dir = group.appendingPathComponent("lb", isDirectory: true)
            let text = PackLaunchers.packLauncher(binary: fake.path, pack: "rg-pack", command: "rg", profile: "default", pins: "abc")
            _ = PackLaunchers.write(text, name: "rg", in: dir)
            let r = try runTool(dir.appendingPathComponent("rg").path, ["a b", "c'd", "-x"])
            check("TU10", "launchers: two lines plus the shebang, no generation path, every argument passed through unchanged",
                  r.out == "[__pack-run][rg-pack][rg][--profile][default][--pins][abc][--][a b][c'd][-x]"
                  && text.split(separator: "\n").count == 3 && !text.contains("-g1"), r.out)

            use([scriptPin("tpk", cmd: "tpk", script: "#!/bin/sh\necho hi\n")])
            let c = launcherContext()
            let first = PackLaunchers.sync(c)
            let second = PackLaunchers.sync(c)
            let mode = (try? FileManager.default.attributesOfItem(atPath: c.binDir.appendingPathComponent("tpk").path)[.posixPermissions] as? Int) ?? 0
            check("TU11", "launchers: sync writes each pack command and briglia-toolchain (0700) and the hints; a second sync writes nothing",
                  Set(first.written).isSuperset(of: ["tpk", "briglia-toolchain", "pdftoppm", "brew"]) && second.written.isEmpty
                  && second.removed.isEmpty && mode == 0o700, "\(first) \(second) \(String(mode, radix: 8))")

            // Startup syncs the launchers off the main actor; an agent shell
            // started meanwhile (a tool call at prompt+0) waits for them.
            try? FileManager.default.removeItem(at: c.binDir)
            PackOwnerStartup.launcherSyncDelayForTesting = 0.5
            PackOwnerStartup.startLauncherSync(sync: { PackLaunchers.sync(c) }, rest: { _ in })
            let shellEnv = try? BackgroundProcessRegistry.shellEnvironmentForSelftest()
            let seen = ["tpk", "briglia-toolchain"].allSatisfy { FileManager.default.fileExists(atPath: c.binDir.appendingPathComponent($0).path) }
            PackOwnerStartup.launcherSyncDelayForTesting = 0
            let finished = PackOwnerStartup.waitForStartupLaunchers(seconds: 40)
            check("TU11b", "startup's launcher sync runs off the main thread, and an agent shell started meanwhile finds every launcher",
                  shellEnv != nil && seen && finished && PackOwnerStartup.launchersSyncedOnMainForTesting == false,
                  "env=\(shellEnv != nil) seen=\(seen) finished=\(finished) onMain=\(String(describing: PackOwnerStartup.launchersSyncedOnMainForTesting))")

            // A file of the user's and a link in the launcher's place.
            let user = c.binDir.appendingPathComponent("tpk")
            try FileManager.default.removeItem(at: user)
            try Data("#!/bin/sh\necho mine\n".utf8).write(to: user)
            let elsewhere = group.appendingPathComponent("target.txt")
            try Data("keep".utf8).write(to: elsewhere)
            try FileManager.default.removeItem(at: c.binDir.appendingPathComponent("briglia-toolchain"))
            try FileManager.default.createSymbolicLink(atPath: c.binDir.appendingPathComponent("briglia-toolchain").path, withDestinationPath: elsewhere.path)
            let third = PackLaunchers.sync(c)
            check("TU12", "launchers: a user's file and a link in a launcher's place are left alone (the link's target untouched)",
                  third.refused.count == 2 && String(decoding: (try? Data(contentsOf: user)) ?? Data(), as: UTF8.self) == "#!/bin/sh\necho mine\n"
                  && String(decoding: (try? Data(contentsOf: elsewhere)) ?? Data(), as: UTF8.self) == "keep", "\(third)")
            try FileManager.default.removeItem(at: user)
            try FileManager.default.removeItem(at: c.binDir.appendingPathComponent("briglia-toolchain"))

            // A pin dropped by a later release: its launcher goes; the old
            // python wrapper (no header) and a foreign file stay.
            try Data("#!/bin/sh\n# legacy wrapper\n".utf8).write(to: c.binDir.appendingPathComponent("briglia-python"))
            try Data("x".utf8).write(to: c.binDir.appendingPathComponent("notes.txt"))
            _ = PackLaunchers.sync(c)
            use([])
            let dropped = PackLaunchers.sync(launcherContext())
            check("TU13", "launchers: a launcher whose pin is gone is removed; files without Briglia's header stay",
                  dropped.removed == ["tpk"] && RuntimeFS.kind(c.binDir.appendingPathComponent("briglia-python").path) == .regular
                  && RuntimeFS.kind(c.binDir.appendingPathComponent("notes.txt").path) == .regular
                  && RuntimeFS.kind(c.binDir.appendingPathComponent("briglia-toolchain").path) == .regular, "\(dropped)")

            // Apple's placeholders (§6.7): front launchers only without the tools.
            let bare = PackLaunchers.sync(launcherContext(missingTools: true))
            let git = try runTool(c.binDir.appendingPathComponent("git").path, ["status"])
            let py = try runTool(c.binDir.appendingPathComponent("python3").path, ["-c", "print(1)"])
            check("TU14", "placeholders: without developer tools every shim name gets a front line script: git exits 127 with one line, python3 points to briglia-python",
                  bare.written.count >= 95 && git.status == 127 && git.err.contains("Command Line Tools") && git.err.contains("Nothing was opened")
                  && git.out.isEmpty && py.status == 127 && py.err.contains("briglia-python"), "\(bare.written.count) \(git) \(py)")
            try FileManager.default.removeItem(at: c.binDir.appendingPathComponent("make"))
            try Data("#!/bin/sh\necho my make\n".utf8).write(to: c.binDir.appendingPathComponent("make"))
            let tools = PackLaunchers.sync(launcherContext(missingTools: false))
            check("TU15", "placeholders: once the tools exist Briglia removes only its own front scripts (a user's `make` stays)",
                  tools.removed.count == 94 && RuntimeFS.kind(c.binDir.appendingPathComponent("git").path) == .absent
                  && RuntimeFS.kind(c.binDir.appendingPathComponent("make").path) == .regular, "\(tools.removed.count)")

            use([scriptPin("pyk", cmd: "python3", script: "#!/bin/sh\necho py\n")])
            let both = PackLaunchers.desiredFront(launcherContext(missingTools: true))
            check("TU16", "placeholders: a pack command of the same name wins over the placeholder (the python pack's python3)",
                  both["python3"]?.contains("__pack-run") == true && both["git"]?.contains(PackLaunchers.placeholderHeader) == true)

            let hint = try runTool(c.fallbackDir.appendingPathComponent("pdftoppm").path, ["x.pdf"])
            let savedPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            setenv("PATH", c.fallbackDir.path, 1)
            let found = PlatformBinary.find("weasyprint")
            setenv("PATH", savedPath, 1)
            check("TU17", "hints: a hint command prints Briglia's equivalent and exits 127; PlatformBinary.find never takes a hint for the tool",
                  hint.status == 127 && hint.err.contains("read_file") && found?.hasPrefix(c.fallbackDir.path) != true, "\(hint) \(String(describing: found))")
            let leftovers = PackFS.namesAnywhere(c.binDir).filter { $0.hasPrefix(".") }
            check("TU18", "launchers: atomic writes leave no temporary files", leftovers.isEmpty, "\(leftovers)")
        }
    }
}
