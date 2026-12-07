import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M5b (plan §32): the members digest, the Linux library preflight,
// setup surfaces, `__office-convert`'s run hygiene, the raw launchers and
// the engine decisions (TO1–TO57). Fake engines only: no LibreOffice runs.

extension PacksHarness {
    func runM5b() {
        run("m5b members digest") { try runM5bDigest() }
        run("m5b linux libraries") { runM5bLibraries() }
        run("m5b setup surfaces") { runM5bSetup() }
        run("m5b engine decisions") { runM5bDecisions() }
        run("m5b request checks") { try runM5bRequest() }
        run("m5b output checks") { runM5bOutput() }
        run("m5b conversion runs") { try runM5bConvert() }
        run("m5b run folders") { try runM5bFolders() }
        run("m5b cancel and raw") { try runM5bChildren() }
        run("m5b compiled pins") { runM5bPins() }
        run("m5b test shims") { runM5bShims() }
    }

    // MARK: test shims (2026-12-05 Homebrew incident)

    /// Every lookup a selftest makes finds the refusing shims, never the real
    /// package managers; a shipped build ignores the seam.
    private func runM5bShims() {
        let env = ProcessInfo.processInfo.environment
        let dir = env["BRIGLIA_PACK_TEST_SHIMS"] ?? ""
        var notes: [String] = []
        if dir.isEmpty || !TestToolShims.complete(dir) { notes.append("no complete shim folder: \(dir)") }
        if env["PATH"]?.split(separator: ":").first.map(String.init) != dir { notes.append("the shims are not first on PATH") }
        if ToolchainService.brewPath() != dir + "/brew" { notes.append("brewPath \(ToolchainService.brewPath() ?? "nil")") }
        for n in TestToolShims.names where PlatformBinary.find(n) != dir + "/" + n { notes.append("find(\(n)) = \(PlatformBinary.find(n) ?? "nil")") }
        // A guard folder without the shim: nothing is found, not a host copy.
        let empty = group.appendingPathComponent("shims-empty", isDirectory: true)
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        setenv("BRIGLIA_PACK_TEST_SHIMS", empty.path, 1)
        let missing = (ToolchainService.brewPath(), PlatformBinary.find("apt-get"), PlatformBinary.find("sudo"))
        setenv("BRIGLIA_PACK_TEST_SHIMS", dir, 1)
        if missing.0 != nil || missing.1 != nil || missing.2 != nil { notes.append("a missing shim fell back to \(missing)") }
        if PackSeams.env("BRIGLIA_PACK_TEST_SHIMS", environment: ["BRIGLIA_PACK_TEST_SHIMS": dir], version: "0.2.75") != nil {
            notes.append("the seam is honoured by a shipped version")
        }
        // The script itself, on a fixture of its own (never the guard's log).
        let fx = group.appendingPathComponent("shim-fixture", isDirectory: true)
        let log = group.appendingPathComponent("shim-fixture.log").path
        try? FileManager.default.createDirectory(at: fx, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log, contents: nil)
        for n in TestToolShims.names {
            try? Data(TestToolShims.script(log: log).utf8).write(to: fx.appendingPathComponent(n))
            chmod(fx.appendingPathComponent(n).path, 0o755)
        }
        func call(_ n: String, _ args: [String]) -> (Int32, String) {
            let p = Process()
            p.executableURL = fx.appendingPathComponent(n)
            p.arguments = args
            p.environment = ["PATH": "/usr/bin:/bin"]
            let err = Pipe(); p.standardError = err; p.standardOutput = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return (-1, "") }
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, text)
        }
        let cases: [(String, [String], String)] = [
            ("brew", ["install", "ffmpeg"], "MUTATING"), ("brew", ["--prefix"], "read-only"),
            ("brew", ["install", "-s", "ffmpeg"], "MUTATING"), ("brew", ["install", "--dry-run", "ffmpeg"], "read-only"),
            ("apt-get", ["-s", "-o", "Debug::NoLocking=true", "dist-upgrade"], "read-only"),
            ("apt-get", ["install", "-y", "x"], "MUTATING"), ("dnf", ["upgrade"], "MUTATING"),
            ("pacman", ["-Ss", "x"], "read-only"), ("pacman", ["-Syu"], "MUTATING"), ("pacman", ["-S", "x"], "MUTATING"),
            ("sudo", ["-n", "true"], "read-only"), ("sudo", ["/x/apt-get", "install", "-y", "x"], "MUTATING"),
            ("sudo", ["/fixture/pacman", "-S", "--noconfirm", "--needed", "ffmpeg"], "MUTATING"),
            ("sudo", ["-n", "/x/apt-get", "-s", "dist-upgrade"], "read-only"), ("sudo", ["-n", "/x/apt-get", "install", "x"], "MUTATING"),
        ]
        for (n, args, kind) in cases {
            let (rc, text) = call(n, args)
            if rc != TestToolShims.refusedStatus || !text.contains("\(TestToolShims.marker) \(kind) refused: \(n)") {
                notes.append("\(n) \(args.joined(separator: " ")): rc=\(rc) \(text)")
            }
        }
        // Only a complete folder (every shim, a writable calls.log beside it) is reused.
        let inc = group.appendingPathComponent("shims-inc/bin", isDirectory: true)
        try? FileManager.default.createDirectory(at: inc, withIntermediateDirectories: true)
        let incLog = inc.deletingLastPathComponent().appendingPathComponent("calls.log").path
        FileManager.default.createFile(atPath: incLog, contents: nil)
        for n in TestToolShims.names {
            try? Data(TestToolShims.script(log: incLog).utf8).write(to: inc.appendingPathComponent(n))
            chmod(inc.appendingPathComponent(n).path, 0o755)
        }
        let wasComplete = TestToolShims.complete(inc.path)
        try? FileManager.default.removeItem(at: inc.appendingPathComponent("apt-get"))
        if !wasComplete || TestToolShims.complete(inc.path) { notes.append("completeness: full=\(wasComplete) without apt-get=\(TestToolShims.complete(inc.path))") }
        let logged = TestToolShims.mutatingCalls(log: log)?.count
        if logged != cases.filter({ $0.2 == "MUTATING" }).count { notes.append("fixture log holds \(String(describing: logged)) mutating calls") }
        check("TO46", "test shims: first on PATH; brew, apt-get, apt, dnf, pacman and sudo resolve only to them (a missing one finds nothing); installs refused and logged, simulations read-only; a shipped build ignores the seam",
              notes.isEmpty, notes.joined(separator: "; "))
    }

    // MARK: fixtures

    static let m5bPDF = "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>\nendobj\nxref\n0 4\n0000000000 65535 f \n0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \ntrailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n186\n%%EOF\n"

    /// A fake `soffice`: parses `--convert-to F --outdir D INPUT`, then runs `body`.
    static func fakeScript(_ body: String) -> String {
        """
        #!/bin/sh
        first="$1"
        fmt=""; outdir=""; input=""
        for a in "$@"; do echo "$a" >> "${FAKE_ARGS_FILE:-/dev/null}"; done
        while [ $# -gt 0 ]; do
          case "$1" in
            --convert-to) fmt="$2"; shift 2;;
            --outdir) outdir="$2"; shift 2;;
            -*) shift;;
            *) input="$1"; shift;;
          esac
        done
        stem=$(basename "$input"); stem=${stem%.*}
        out="$outdir/$stem.$fmt"
        \(body)
        """
    }

    static let goodBody = "cat > \"$out\" <<'PDFEOF'\n\(m5bPDF)PDFEOF\nexit 0"

    func fakeEngine(_ body: String, identity: String? = nil, source: String = "pack") throws -> OfficeEngine {
        let dir = group.appendingPathComponent("fake-\(RuntimeFS.randomHex(4))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent("soffice")
        try Data(Self.fakeScript(body).utf8).write(to: exe)
        chmod(exe.path, 0o755)
        return OfficeEngine(executable: exe.path, version: "9.9", source: source, identity: identity ?? "fake-\(RuntimeFS.randomHex(4))",
                            env: [:], fontsDir: nil, fontsKey: "system", verify: nil, needsLaunchCheck: false, leases: [])
    }

    func officeBase() -> URL {
        let b = group.appendingPathComponent("office-runs", isDirectory: true)
        OfficeRunFolder.baseOverride = b
        return b
    }

    func runFolders(_ b: URL) -> [String] { PackFS.namesAnywhere(b).filter { !$0.hasPrefix(".") } }

    func input(_ name: String = "doc.docx", _ text: String = "fixture") throws -> URL {
        let u = group.appendingPathComponent(name)
        try Data(text.utf8).write(to: u)
        return u
    }

    // MARK: members digest (§32.3)

    private func runM5bDigest() throws {
        let vec = [PackMember(path: "z", type: .file, size: 0, sha256: String(repeating: "b", count: 64)),
                   PackMember(path: "a", type: .dir),
                   PackMember(path: "a/\u{e9}.txt", type: .file, size: 3, sha256: String(repeating: "a", count: 64)),
                   PackMember(path: "q\"b\\c\u{01}", type: .symlink, linkTarget: "x"),
                   PackMember(path: "a/Z", type: .dir)]
        let d = PackPayload.membersDigest(vec)
        check("TO1", "members digest: the cross-language vector (non-ASCII, quote, backslash, control character; absent fields omitted) equals Python's",
              d == "8b886808488fcd829b472e84f144a175293fa53ab1a95e47fd2b0344990bfad3" && PackPayload.membersDigest(vec.reversed()) == d, d)
        var changed = vec; changed[2].size = 4
        var extra = vec; extra.append(PackMember(path: "a/new", type: .file, size: 0, sha256: String(repeating: "c", count: 64)))
        var relinked = vec; relinked[3].linkTarget = "y"
        check("TO2", "members digest: a changed size, an extra member, a missing member or a changed link target each changes it; the count is compared too",
              Set([d, PackPayload.membersDigest(changed), PackPayload.membersDigest(extra), PackPayload.membersDigest(Array(vec.dropLast())),
                   PackPayload.membersDigest(relinked)]).count == 5
              && PackPayload.compareDigest(vec, digest: d, count: 5) == nil
              && PackPayload.compareDigest(vec, digest: d, count: 6)?.contains("pinned 6") == true
              && PackPayload.compareDigest(extra, digest: d, count: nil) != nil)

        try withServer { s in
            let tgz = try PacksTar.tgz([.dir("p-1.0"), .dir("p-1.0/bin"), .file("p-1.0/bin/p", "#!/bin/sh\necho ok\n", mode: 0o755), .file("p-1.0/x", "data")])
            let want = [PackMember(path: "bin", type: .dir),
                        PackMember(path: "bin/p", type: .file, size: 18, sha256: RuntimeFS.sha256(Data("#!/bin/sh\necho ok\n".utf8))),
                        PackMember(path: "x", type: .file, size: 4, sha256: RuntimeFS.sha256(Data("data".utf8)))]
            var pin = servedPin("dg", [PacksServed(path: "/dg.tar.gz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "p-1.0/", to: "")])], server: s)
            pin.platforms[PacksFixture.platform.rawValue]?.membersDigest = PackPayload.membersDigest(want)
            pin.platforms[PacksFixture.platform.rawValue]?.memberCount = want.count
            pin.platforms[PacksFixture.platform.rawValue]?.commands = [PackCommand(name: "p", member: "bin/p")]
            use([pin])
            let r = try install("dg")
            var marker: [PackMember] = []
            if case .ready(let sel, _) = PackStore.isReady("dg", table: table) { marker = PackStore.marker(sel.gen)?.members ?? [] }
            check("TO3", "members digest: an exact payload installs, and its marker records the full list",
                  r.outcome == .installed && marker == want, outcome(r))
            if case .ready(let sel, _) = PackStore.isReady("dg", table: table) {
                check("TO4", "fix: the marker's list is checked against the compiled digest before it is trusted",
                      PackRepair.damage(sel.gen.pin, generation: sel.gen.generation, pinned: [], membersDigest: PackPayload.membersDigest(want)) == nil
                      && PackRepair.damage(sel.gen.pin, generation: sel.gen.generation, pinned: [], membersDigest: String(repeating: "0", count: 64))?
                        .contains("members digest") == true)
            } else { check("TO4", "fix: the marker's list is checked against the compiled digest", false, "not ready") }
        }
        try withServer { s in
            let tgz = try PacksTar.tgz([.dir("p-1.0"), .file("p-1.0/x", "data"), .file("p-1.0/y", "more")])
            var pin = servedPin("dh", [PacksServed(path: "/dh.tar.gz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "p-1.0/", to: "")])], server: s)
            pin.platforms[PacksFixture.platform.rawValue]?.membersDigest = PackPayload.membersDigest([PackMember(path: "x", type: .file, size: 4,
                                                                                                                 sha256: RuntimeFS.sha256(Data("data".utf8)))])
            use([pin])
            let r = try install("dh")
            check("TO5", "members digest: a payload with one extra file fails as archive_unsafe and nothing is published",
                  r.outcome == .failed && r.report?.cause == .archive_unsafe && !PackStore.isReady("dh", table: table).isReady, outcome(r))
        }
    }

    // MARK: Linux libraries (§32.4)

    private func runM5bLibraries() {
        let cache = """
        1234 libs found in cache `/etc/ld.so.cache'
        \tlibXinerama.so.1 (libc6,x86-64) => /lib/x86_64-linux-gnu/libXinerama.so.1
        \tlibcups.so.2 (libc6) => /lib/i386-linux-gnu/libcups.so.2
        \tlibcairo.so.2 (libc6,AArch64) => /lib/aarch64-linux-gnu/libcairo.so.2
        \tlibX11.so.6 (libc6,x86-64, OS ABI: Linux 3.2.0) => /lib/x86_64-linux-gnu/libX11.so.6
        """
        let x86 = OfficeLinuxLibraries.present(inCache: cache, abi: "x86-64")
        check("TO6", "ldconfig -p: only entries of this ABI count (a 32-bit or other-ABI library is missing)",
              x86 == ["libXinerama.so.1", "libX11.so.6"] && OfficeLinuxLibraries.present(inCache: cache, abi: "AArch64") == ["libcairo.so.2"], "\(x86)")
        let miss = OfficeLinuxLibraries.missing(present: x86)
        check("TO7", "missing sonames → packages per manager, without duplicates, in table order",
              OfficeLinuxLibraries.packages(for: ["libX11.so.6", "libX11-xcb.so.1", "libnss3.so", "libnssutil3.so"], manager: "pacman") == ["libx11", "nss"]
              && OfficeLinuxLibraries.packages(for: ["libnssutil3.so"], manager: "dnf") == ["nss-util"]
              && OfficeLinuxLibraries.packages(for: ["libcups.so.2", "libglib-2.0.so.0", "libgio-2.0.so.0"], manager: "apt-get") == ["libcups2", "libglib2.0-0"]
              && OfficeLinuxLibraries.packages(for: ["libcups.so.2"], manager: "zypper") == nil
              && !miss.contains("libXinerama.so.1") && miss.contains("libcups.so.2"))
        check("TO8", "the exact install line names only the missing packages",
              OfficeLinuxLibraries.installLine(missing: ["libXinerama.so.1", "libcups.so.2"], manager: "apt-get") == "sudo apt-get install -y libxinerama1 libcups2"
              && OfficeLinuxLibraries.installLine(missing: ["libXinerama.so.1"], manager: "pacman") == "sudo pacman -S --noconfirm --needed libxinerama"
              && OfficeLinuxLibraries.installLine(missing: [], manager: "dnf") == nil
              && OfficeLinuxLibraries.installLine(missing: ["libXinerama.so.1"], manager: nil) == nil)
        check("TO9", "the setup step adds libraries only once a LibreOffice need appeared and only those missing",
              OfficeLinuxLibraries.setupPackages(manager: "apt-get", missing: ["libcups.so.2"], needAppeared: false).isEmpty
              && OfficeLinuxLibraries.setupPackages(manager: "apt-get", missing: [], needAppeared: true).isEmpty
              && OfficeLinuxLibraries.setupPackages(manager: "dnf", missing: ["libcups.so.2"], needAppeared: true) == ["cups-libs"])
        let before = OfficeLinuxLibraries.needAppeared()
        try? FileManager.default.createDirectory(at: PackStorePaths.packDir(OfficePack.id), withIntermediateDirectories: true)
        try? Data().write(to: PackStorePaths.packDir(OfficePack.id).appendingPathComponent("x.lock"))
        check("TO10", "a LibreOffice need has appeared once the pack's store folder holds anything", !before && OfficeLinuxLibraries.needAppeared())
        OfficeLinuxLibraries.cacheTextOverride = { cache }
        let here = OfficeLinuxLibraries.missingHere(platform: .linuxX64)
        let f = OfficeEngine.librariesMissing(here, manager: "apt-get")
        OfficeLinuxLibraries.cacheTextOverride = nil
        check("TO11", "missing libraries: a structured refusal with user_must_act and the exact command",
              f.error == "missing_system_libraries" && f.userAction?.contains("sudo apt-get install -y libx11-xcb1") == true
              && f.next.first?.hasPrefix("sudo apt-get install -y") == true && f.launcherExit == 69
              && OfficeRaw.report(f).cause == .missing_system_lib && OfficeRaw.report(f).userMustAct)
        func decoded(_ r: OfficeConvertResult) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(r.json.utf8))) as? [String: Any] ?? [:]
        }
        let refusal = decoded(.failed(f))
        let plain = decoded(.failed(OfficeFailure(error: "conversion_failed", cause: "engine_exit", detail: "x")))
        let good = decoded(OfficeConvertResult(ok: true, output: "/o.pdf"))
        check("TO52", "the conversion result itself carries user_must_act: true for missing libraries, false for other failures, absent on success",
              refusal["user_must_act"] as? Bool == true && refusal["error"] as? String == "missing_system_libraries"
              && plain["user_must_act"] as? Bool == false && decoded(.bad("input", "x"))["user_must_act"] as? Bool == false
              && good["user_must_act"] == nil, "\(refusal) \(plain)")
    }

    // MARK: setup surfaces (§32.7)

    private func runM5bSetup() {
        func pin(_ id: String, _ prov: PackProvider, on p: PackPlatform) -> PackPin {
            var x = PackPin(id: id, version: "1")
            x.platforms[p.rawValue] = PackPlatformPin(provider: prov)
            return x
        }
        let linux = PackPinTable(pins: [pin("pandoc", .private, on: .linuxX64), pin(OfficePack.id, .private, on: .linuxX64)], platform: .linuxX64)
        let mac = PackPinTable(pins: [pin("pandoc", .private, on: .macosArm64)], platform: .macosArm64)
        let none = PackPinTable(pins: [], platform: .linuxArm64)
        // (Merged with M4: which rows are first use comes from the skills'
        // `requires:` scopes, checked by __skills-requires-selftest SR72–SR75.)
        check("TO12", "Briglia provides LibreOffice on a Mac and where its pack exists; pandoc maps to its pack",
              ToolchainService.officeFromBriglia(mac) && ToolchainService.officeFromBriglia(linux) && !ToolchainService.officeFromBriglia(none)
              && ToolchainService.privatePack(for: "pandoc", table: linux) == "pandoc" && ToolchainService.privatePack(for: "pandoc", table: none) == nil)
        let saved = QuickSetupEnvironment.packApplies
        QuickSetupEnvironment.packApplies = { $0 == "pandoc" || $0 == OfficePack.id }
        defer { QuickSetupEnvironment.packApplies = saved }
        let st = ToolchainService.DesktopStatus(doctorRan: true, missing: ["pandoc", "pdftoppm"], libreOffice: false, mandatoryMissing: ["pandoc", "pdftoppm"])
        let jobs = QuickSetupEnvironment.linuxSystemJobs(st, manager: "apt-get", managerPath: "/usr/bin/apt-get", sudo: "/usr/bin/sudo", venv: nil,
                                                         officeLibraries: ["libxinerama1", "libcups2"])
        let install = jobs.last?.command ?? []
        check("TO13", "Linux setup: no distribution pandoc or LibreOffice; the missing LibreOffice libraries join the one existing install step",
              jobs.count == 2 && install.contains("poppler-utils") && !install.contains("pandoc") && !install.contains("libreoffice")
              && install.suffix(2) == ["libxinerama1", "libcups2"], "\(jobs.map(\.command))")
        QuickSetupEnvironment.packApplies = { _ in false }
        let old = QuickSetupEnvironment.linuxSystemJobs(st, manager: "apt-get", managerPath: "/usr/bin/apt-get", sudo: "/usr/bin/sudo", venv: nil)
        check("TO14", "Linux setup without the packs (another platform table) keeps the distribution packages as before",
              old.last?.command.contains("pandoc") == true && old.last?.command.contains("libreoffice") == true)
    }

    // MARK: engine decisions (§32.5, §32.6, §32.12)

    private func runM5bDecisions() {
        var asked: [String] = []
        let a = OfficeEngine.requestInstall(reason: "convert", installing: "downloading, 40 %", post: { asked.append($0); return .started })
        // Plan §35.3: a refusal is the owner's stored answer, carried through.
        let refusal = PackFailureReport.make("libreoffice", step: .refused, cause: .hash_mismatch_repeated, details: [:],
                                             userAction: "Briglia refused this download twice.", next: ["briglia toolchain retry libreoffice"])
        let b = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .failed(refusal, retryAfter: nil, error: nil) })
        let c = OfficeEngine.requestInstall(reason: "soffice", installing: nil, post: { asked.append($0); return .started })
        let d = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .failed(nil, retryAfter: nil, error: "macOS only") })
        let e = OfficeEngine.requestInstall(reason: "convert", installing: nil, post: { _ in .noAssistant })
        check("TO15", "macOS install request: running install → installing (nothing asked); refusal → reported with retry; accepted → installing",
              a.error == "engine_installing" && a.progress == "downloading, 40 %" && b.cause == "hash_mismatch_repeated"
              && b.next == ["briglia toolchain retry libreoffice"] && b.userMustAct && c.error == "engine_installing" && asked == ["soffice"]
              && a.launcherExit == 75 && c.launcherExit == 75)
        check("TO16", "macOS install request: a failed or unanswered request is never reported as installing",
              d.error == "engine_unavailable" && d.detail?.contains("macOS only") == true && e.error == "assistant_not_running"
              && e.next == ["briglia toolchain install libreoffice"] && d.launcherExit == 69 && e.launcherExit == 69)
        OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.unavailable }
        let none = OfficeEngine.postInstall(reason: "convert")
        OwnerSocket.transportForTesting = { o in ["v": 2, "state": o["type"] as? String == "macapp_request" && o["v"] as? Int == 2 ? "started" : "?", "app": "libreoffice"] }
        let started = OfficeEngine.postInstall(reason: "convert")
        OwnerSocket.transportForTesting = { _ in ["v": 2, "state": "failed", "error": "unknown app"] }
        let failed = OfficeEngine.postInstall(reason: "convert")
        OwnerSocket.transportForTesting = { _ in ["state": "started", "app": "libreoffice"] }
        let legacyAnswer = OfficeEngine.postInstall(reason: "convert")
        OwnerSocket.transportForTesting = { _ in throw OwnerSocket.Failure.unavailable }
        let owner = OfficeEngine.askOwner(table: table, origin: "launcher")
        OwnerSocket.transportForTesting = { _ in ["state": "installing", "pack": "libreoffice", "percent": 41, "phase": "download"] }
        let inst = OfficeEngine.askOwner(table: table, origin: "launcher")
        // Codex r1/r2, P2: a lost answer is installing only when the
        // assistant answers the repeated request; nothing local counts.
        func lost(second: [String: Any]?, secondError: OwnerSocket.Failure = .lost) -> (OfficeEngine.OwnerAnswer, [String]) {
            let sent = PacksStatusBox2<[String]>(); sent.value = []
            OwnerSocket.transportForTesting = { o in
                sent.value?.append(o["type"] as? String ?? "?")
                if sent.value?.count == 1 { throw OwnerSocket.Failure.lost }
                guard let second else { throw secondError }
                return second
            }
            return (OfficeEngine.askOwner(table: table, origin: "launcher"), sent.value ?? [])
        }
        var lostNotes: [String] = []
        let twice = lost(second: nil)
        if case .failure(let f) = twice.0, f.error == "engine_unavailable", f.cause == "owner_reply_lost", f.launcherExit == 69,
           twice.1 == ["pack_request", "pack_request"] {} else { lostNotes.append("lost twice: \(twice)") }
        if case .failure(let f) = lost(second: nil, secondError: .unavailable).0, f.cause == "owner_reply_lost" {} else { lostNotes.append("lost, then no assistant") }
        if case .failure(let f) = lost(second: ["state": "not_installed", "pack": "libreoffice"]).0, f.error == "engine_unavailable" {} else { lostNotes.append("lost, then not installed") }
        if case .failure(let f) = lost(second: ["state": "installing", "pack": "libreoffice", "percent": 7, "phase": "download"]).0,
           f.error == "engine_installing", f.launcherExit == 75 {} else { lostNotes.append("lost, then installing") }
        if case .ready = lost(second: ["state": "ready", "pack": "libreoffice"]).0 {} else { lostNotes.append("lost, then ready") }
        // Ready from the assistant, yet still not admissible here: a failure, not installing.
        var lo = PacksFixture.pin(OfficePack.id, "26.8")
        lo.platforms[PacksFixture.platform.rawValue]?.commands = [PackCommand(name: "soffice", member: "libreoffice/program/soffice")]
        OwnerSocket.transportForTesting = { _ in ["state": "ready", "pack": "libreoffice"] }
        if case .unavailable(let f) = OfficeEngine.resolveLinux(table: PackPinTable(pins: [lo], platform: PacksFixture.platform), origin: "launcher"),
           f.cause == "not_ready_after_ready", f.launcherExit == 69 {} else { lostNotes.append("ready but not admissible") }
        OwnerSocket.transportForTesting = nil
        check("TO51", "a lost owner answer: asked once more, installing only on the assistant's own answer, else owner_reply_lost (69); ready but not admissible is a failure, not installing",
              lostNotes.isEmpty, lostNotes.joined(separator: "; "))
        var ownerOK = false, instOK = false
        if case .failure(let f) = owner { ownerOK = f.error == "assistant_not_running" && f.next == ["briglia toolchain install libreoffice"] }
        if case .failure(let f) = inst { instOK = f.error == "engine_installing" && f.progress == "installing 41 % (download)" }
        check("TO17", "the structured reply is kept: no socket, accepted, refused; the pack owner's answers map to installing / not running",
              none == .noAssistant && started == .started && failed == .failed(nil, retryAfter: nil, error: "unknown app")
              && legacyAnswer == .legacyStarted && ownerOK && instOK)
        check("TO18", "raw launcher: a fresh profile first unless the caller names one; the leader's end becomes the exit status",
              OfficeRaw.arguments(["--headless", "x.odt"], profile: URL(fileURLWithPath: "/r/profile")) == ["-env:UserInstallation=file:///r/profile", "--headless", "x.odt"]
              && OfficeRaw.arguments(["-env:UserInstallation=file:///mine", "x"], profile: URL(fileURLWithPath: "/r/p")) == ["-env:UserInstallation=file:///mine", "x"]
              && OfficeRaw.exitStatus(.exited(7)) == 7 && OfficeRaw.exitStatus(.signaled(15)) == 143 && OfficeRaw.exitStatus(nil) == 70)
    }

    // MARK: request checks (§32.5)

    private func runM5bRequest() throws {
        let inp = try input()
        let outDir = group.appendingPathComponent("outs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let existing = outDir.appendingPathComponent("have.pdf")
        try Data("x".utf8).write(to: existing)
        let link = group.appendingPathComponent("link.docx")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: inp)
        func cause(_ v: OfficeConvert.Validated) -> String? { if case .bad(let r) = v { return r.cause }; return nil }
        var linkOK = false
        if case .ok(let u, let f) = OfficeConvert.validate(input: link, output: outDir.appendingPathComponent("o.pdf"), format: nil) {
            linkOK = u.resolvingSymlinksInPath().path == inp.resolvingSymlinksInPath().path && f == "pdf"
        }
        check("TO19", "request checks before anything runs: input, format, existing output, output folder; a link to the input is followed",
              cause(OfficeConvert.validate(input: group.appendingPathComponent("missing.docx"), output: outDir.appendingPathComponent("a.pdf"), format: nil)) == "input"
              && cause(OfficeConvert.validate(input: group, output: outDir.appendingPathComponent("a.pdf"), format: nil)) == "input"
              && cause(OfficeConvert.validate(input: inp, output: outDir.appendingPathComponent("a.exe"), format: nil)) == "format"
              && cause(OfficeConvert.validate(input: inp, output: existing, format: nil)) == "output_exists"
              && cause(OfficeConvert.validate(input: inp, output: group.appendingPathComponent("no/a.pdf"), format: nil)) == "output_folder"
              && linkOK)
        let e = try fakeEngine("exit 0")
        let run = OfficeRunFolder(dir: URL(fileURLWithPath: "/r/run"))
        let args = OfficeConvert.arguments(profile: run.profile, format: "pdf", outDir: run.out, input: run.inDir.appendingPathComponent("x.docx"))
        let env = OfficeConvert.environment(run: run, engine: e, inherited: ["LANG": "it_IT.UTF-8", "BRIGLIA_X": "1", "HTTPS_PROXY": "p", "PATH": "/opt/x"])
        let joined = args.joined(separator: " ")
        #if os(Linux)
        let wantKeys: Set<String> = ["HOME", "PATH", "TMPDIR", "LANG", "SAL_USE_VCLPLUGIN", "PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX"]
        #else
        let wantKeys: Set<String> = ["HOME", "PATH", "TMPDIR", "LANG", "PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX"]
        #endif
        check("TO20", "conversion: the run's own profile, headless; environment exactly HOME, PATH, TMPDIR, LANG (+ the headless plug-in on Linux)",
              args.first == "-env:UserInstallation=file:///r/run/profile/" && args.contains("--headless") && args.contains("--norestore")
              && !joined.contains(".config/libreoffice") && !joined.contains("Application Support/LibreOffice")
              && Set(env.keys) == wantKeys && env["PATH"] == "/usr/bin:/bin" && env["TMPDIR"] == "/r/run/"
              && env["PYTHONDONTWRITEBYTECODE"] == "1" && env["PYTHONPYCACHEPREFIX"] == "/r/run/pycache", "\(args) \(env)")
        #if os(macOS)
        check("TO45", "installed-app seal: only __pycache__/*.pyc may be added or altered; a missing file or any other change still fails",
              MacCodeCheck.deviationProblem(added: ["Contents/Resources/__pycache__/uno.cpython-313.pyc"],
                                            altered: ["lib/python3.13/re/__pycache__/_parser.cpython-313.pyc"], missing: []) == nil
              && MacCodeCheck.deviationProblem(added: [], altered: ["lib/python3.13/re/_parser.py"], missing: []) != nil
              && MacCodeCheck.deviationProblem(added: ["Contents/Resources/evil.pyc"], altered: [], missing: []) != nil
              && MacCodeCheck.deviationProblem(added: ["Contents/__pycache__/x.so"], altered: [], missing: []) != nil
              && MacCodeCheck.deviationProblem(added: [], altered: [], missing: ["Contents/Resources/__pycache__/a.pyc"]) != nil
              && MacCodeCheck.deviationProblem(added: ["Contents/Resources/__pycache__/a.cpython-313.pyc"], altered: [], missing: ["Contents/Resources/a.py"]) != nil
              && MacCodeCheck.deviationProblem(added: [], altered: [], missing: []) != nil
              && !MacCodeCheck.isBytecode("__pycache__/.pyc") && !MacCodeCheck.isBytecode("a/../__pycache__/b.pyc")
              && MacCodeCheck.isBytecode("a/__pycache__/b.cpython-313.pyc"))
        let probe = m5bSealProbe()
        check("TO47", "installed-app seal on a real scratch bundle: bytecode added or altered is tolerated; a changed source file disguised as a link into __pycache__, or a bytecode name that is a link, still fails",
              probe.ok, probe.detail)
        check("TO48", "only LibreOffice may deviate by bytecode; Chrome keeps the strict seal",
              MacAppDetector.toleratesBytecode(.libreoffice) && !MacAppDetector.toleratesBytecode(.chrome))
        #endif
    }

    #if os(macOS)
    /// A scratch, ad-hoc-signed bundle checked by the real Security
    /// framework (Codex implementation review r1, P1). Nothing is installed
    /// or registered; the folder lives in this group's scratch.
    private func m5bSealProbe() -> (ok: Bool, detail: String) {
        let fm = FileManager.default
        let app = group.appendingPathComponent("seal-\(UUID().uuidString.prefix(8))/Probe.app")
        let c = app.appendingPathComponent("Contents")
        let res = c.appendingPathComponent("Resources")
        let cache = res.appendingPathComponent("__pycache__")
        let ident = "com.permaevidence.briglia.sealprobe"
        do {
            try fm.createDirectory(at: c.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            try fm.copyItem(atPath: "/usr/bin/true", toPath: c.appendingPathComponent("MacOS/Probe").path)
            let plist: [String: Any] = ["CFBundleIdentifier": ident, "CFBundleExecutable": "Probe",
                                        "CFBundleShortVersionString": "1.0", "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: c.appendingPathComponent("Info.plist"))
            try Data("print('sealed')\n".utf8).write(to: res.appendingPathComponent("uno.py"))
            try Data("shipped".utf8).write(to: cache.appendingPathComponent("shipped.cpython-313.pyc"))
        } catch { return (false, "fixture: \(error)") }
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--identifier", ident, app.path]
        sign.standardOutput = FileHandle.nullDevice; sign.standardError = FileHandle.nullDevice
        guard (try? sign.run()) != nil else { return (false, "codesign did not start") }
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { return (false, "codesign failed \(sign.terminationStatus)") }
        let req = "identifier \"\(ident)\""
        func seal() -> (Bool, Int, String) {
            let r = MacCodeCheck.validateToleratingBytecode(app.path, requirement: req)
            return (r.0.ok, r.tolerated, r.0.message)
        }
        var notes: [String] = []
        let clean = seal()
        if !(clean.0 && clean.1 == 0) { notes.append("clean bundle: \(clean)") }
        do {
            try Data("rewritten".utf8).write(to: cache.appendingPathComponent("shipped.cpython-313.pyc"))
            try Data("added".utf8).write(to: cache.appendingPathComponent("added.cpython-313.pyc"))
        } catch { return (false, "bytecode write: \(error)") }
        let bytecode = seal()
        if !(bytecode.0 && bytecode.1 == 2) { notes.append("bytecode only: \(bytecode)") }
        // A changed source file behind a link whose target is named like bytecode.
        do {
            try Data("print('changed')\n".utf8).write(to: cache.appendingPathComponent("payload.cpython-313.pyc"))
            try fm.removeItem(at: res.appendingPathComponent("uno.py"))
            try fm.createSymbolicLink(atPath: res.appendingPathComponent("uno.py").path, withDestinationPath: "__pycache__/payload.cpython-313.pyc")
        } catch { return (false, "link fixture: \(error)") }
        let disguised = seal()
        if disguised.0 || !disguised.2.contains("uno.py") { notes.append("disguised source: \(disguised)") }
        // The source restored; now a bytecode name that is itself a link.
        do {
            try fm.removeItem(at: res.appendingPathComponent("uno.py"))
            try Data("print('sealed')\n".utf8).write(to: res.appendingPathComponent("uno.py"))
            try fm.removeItem(at: cache.appendingPathComponent("payload.cpython-313.pyc"))
            try fm.createSymbolicLink(atPath: cache.appendingPathComponent("linked.cpython-313.pyc").path, withDestinationPath: "../uno.py")
        } catch { return (false, "second link fixture: \(error)") }
        let linked = seal()
        if linked.0 || !linked.2.contains("not a plain file") { notes.append("linked bytecode name: \(linked)") }
        try? fm.removeItem(at: app.deletingLastPathComponent())
        return (notes.isEmpty, notes.joined(separator: "; "))
    }
    #endif

    // MARK: output checks (§32.5)

    private func runM5bOutput() {
        let good = Data(Self.m5bPDF.utf8)
        var truncated = good; truncated.removeLast(30)
        let noXref = Data(Self.m5bPDF.replacingOccurrences(of: "xref", with: "xxxx").utf8)
        let pagesOnly = Data(Self.m5bPDF.replacingOccurrences(of: "/Type /Page /Parent", with: "/Type /Pages /Parent").utf8)
        check("TO21", "structural PDF check: pages counted; truncated, no cross-reference or /Pages-only files refused",
              OfficePDF.structuralPages(good) == 1 && OfficePDF.structuralPages(truncated) == nil && OfficePDF.structuralPages(noXref) == nil
              && OfficePDF.structuralPages(pagesOnly) == nil && OfficePDF.structuralPages(Data("hello".utf8)) == nil)
        // Codex r4: a name alone never counts; the descriptor must point to a non-empty font stream.
        func fontPDF(_ name: String, fontFile: String?, stream: String?) -> Data {
            var t = "%PDF-1.7\n5 0 obj\n<</Type/Font/Subtype/TrueType/BaseFont/\(name)/FontDescriptor 9 0 R>>\nendobj\n"
            t += "9 0 obj\n<</Type/FontDescriptor/FontName/\(name)\n/Flags 4\n" + (fontFile.map { "/\($0) 7 0 R\n" } ?? "") + ">>\nendobj\n"
            if let stream { t += "7 0 obj\n<</Length \(stream.utf8.count)>>\nstream\n\(stream)\nendstream\nendobj\n" }
            return Data((t + "trailer\n<<>>\n%%EOF\n").utf8)
        }
        let blob = String(repeating: "x", count: 40)
        check("TO22", "font check: only a descriptor naming Inter (subset or full) with a non-empty embedded font stream counts; a name alone, a missing or empty stream, or another family does not",
              OfficePDF.embedsFont(fontPDF("BAAAAA+Inter-Regular", fontFile: "FontFile2", stream: blob), family: "Inter")
              && OfficePDF.embedsFont(fontPDF("Inter-Bold", fontFile: "FontFile3", stream: blob), family: "Inter")
              && !OfficePDF.embedsFont(fontPDF("BAAAAA+Inter-Regular", fontFile: nil, stream: nil), family: "Inter")
              && !OfficePDF.embedsFont(fontPDF("BAAAAA+Inter-Regular", fontFile: "FontFile2", stream: nil), family: "Inter")
              && !OfficePDF.embedsFont(fontPDF("BAAAAA+Inter-Regular", fontFile: "FontFile2", stream: ""), family: "Inter")
              && !OfficePDF.embedsFont(fontPDF("BAAAAA+DejaVuSans", fontFile: "FontFile2", stream: blob), family: "Inter")
              && !OfficePDF.embedsFont(Data("/BaseFont /ABCDEF+Inter-Regular /FontName/Inter-Bold".utf8), family: "Inter"))
        check("TO23", "output magic: PDF and ZIP-based formats are checked, empty output refused",
              OfficePDF.formatProblem(good, format: "pdf") == nil && OfficePDF.formatProblem(Data("PK\u{3}\u{4}x".utf8), format: "docx") == nil
              && OfficePDF.formatProblem(Data("hello".utf8), format: "pdf") != nil && OfficePDF.formatProblem(Data("hello".utf8), format: "xlsx") != nil
              && OfficePDF.formatProblem(Data(), format: "txt") != nil && OfficePDF.formatProblem(Data("a,b".utf8), format: "csv") == nil)
        let packConf = "<fontconfig>\n  <dir prefix=\"relative\">.</dir>\n  <dir>/usr/share/fonts</dir>\n</fontconfig>\n"
        let abs = OfficeFonts.absolutized(packConf, fontsDir: "/s/fonts/1-a&b-g1")
        check("TO44", "fonts on Linux: the run's fonts.conf names the generation by absolute path (escaped); a file without the relative line is used as it is",
              abs == "<fontconfig>\n  <dir>/s/fonts/1-a&amp;b-g1</dir>\n  <dir>/usr/share/fonts</dir>\n</fontconfig>\n"
              && OfficeFonts.absolutized("<fontconfig/>", fontsDir: "/x") == nil, abs ?? "nil")
        let dir = group.appendingPathComponent("pub", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("o.pdf")
        let first = OfficeConvert.publish(good, to: target)
        let second = OfficeConvert.publish(Data("other".utf8), to: target)
        let names = PackFS.namesAnywhere(dir)
        check("TO24", "publication never replaces a file; no temporary file is left",
              first == .published && second == .exists && FileManager.default.contents(atPath: target.path) == good && names == ["o.pdf"], "\(names)")
        // Codex r1, P2: injected I/O failures on both publication paths.
        func pubCase(_ name: String, faults: [String: Int32], existing: Data? = nil) -> (OfficeConvert.Published, [String], Data?) {
            let d = group.appendingPathComponent("pub-\(name)", isDirectory: true)
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            let t = d.appendingPathComponent("o.pdf")
            if let existing { try? existing.write(to: t) }
            OfficeConvert.publishFaultForTesting = { faults[$0] }
            defer { OfficeConvert.publishFaultForTesting = nil }
            let r = OfficeConvert.publish(good, to: t)
            return (r, PackFS.namesAnywhere(d).sorted(), FileManager.default.contents(atPath: t.path))
        }
        var notes: [String] = []
        for step in ["write", "fsync", "fchmod", "close"] {
            let r = pubCase("stage-\(step)", faults: [step: EIO])
            if case .failed = r.0, r.1.isEmpty {} else { notes.append("\(step) failure: \(r)") }
        }
        let viaRename = pubCase("rename", faults: ["link": ENOTSUP])
        if !(viaRename.0 == .published && viaRename.1 == ["o.pdf"] && viaRename.2 == good) { notes.append("no hard links: \(viaRename)") }
        let noRename = pubCase("norename", faults: ["link": ENOTSUP, "rename": ENOTSUP])
        if case .failed = noRename.0, noRename.1.isEmpty {} else { notes.append("neither: \(noRename)") }
        let taken = pubCase("taken", faults: ["link": EPERM], existing: Data("theirs".utf8))
        if !(taken.0 == .exists && taken.1 == ["o.pdf"] && taken.2 == Data("theirs".utf8)) { notes.append("existing without hard links: \(taken)") }
        check("TO50", "publication with I/O failures: a failed staging leaves nothing; without hard links a non-replacing rename publishes whole or nothing, never over an existing file",
              notes.isEmpty, notes.joined(separator: "; "))
    }

    // MARK: conversions with fake engines (§32.5)

    private func runM5bConvert() throws {
        let b = officeBase()
        let cancel = OfficeCancel()
        let outDir = group.appendingPathComponent("conv", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let src = try input("report.docx")
        let argsFile = group.appendingPathComponent("args.txt")
        setenv("FAKE_ARGS_FILE", argsFile.path, 1)
        let out1 = outDir.appendingPathComponent("report.pdf")
        // The engine writes into the file it is given, as LibreOffice may: only the scratch copy may change.
        let toucher = try fakeEngine("echo touched-by-engine >> \"$input\"\n" + Self.goodBody)
        let r1 = OfficeConvert.runOne(toucher, source: src, output: out1, format: "pdf", cancel: cancel)
        unsetenv("FAKE_ARGS_FILE")
        check("TO25", "a conversion: a one-page PDF published, the input copied (never converted in place), the run folder removed",
              r1.ok && r1.pages == 1 && FileManager.default.contents(atPath: out1.path) == Data(Self.m5bPDF.utf8)
              && FileManager.default.contents(atPath: src.path) == Data("fixture".utf8) && runFolders(b).isEmpty
              && r1.limitations?.first?.contains("copy of the input") == true, "\(r1)")
        let inherited = (try? String(contentsOf: argsFile, encoding: .utf8)) ?? ""
        check("TO26", "the engine sees nothing of the caller's environment (a variable set in the converter is not passed)",
              inherited.isEmpty, inherited)
        let none = OfficeConvert.runOne(try fakeEngine("exit 0"), source: src, output: outDir.appendingPathComponent("a.pdf"), format: "pdf", cancel: cancel)
        let two = OfficeConvert.runOne(try fakeEngine("echo x > \"$outdir/a.pdf\"; echo y > \"$outdir/b.pdf\"; exit 0"), source: src,
                                       output: outDir.appendingPathComponent("b.pdf"), format: "pdf", cancel: cancel)
        let bad = OfficeConvert.runOne(try fakeEngine("echo hello > \"$out\"; exit 0"), source: src, output: outDir.appendingPathComponent("c.pdf"),
                                       format: "pdf", cancel: cancel)
        let rc = OfficeConvert.runOne(try fakeEngine("exit 3"), source: src, output: outDir.appendingPathComponent("d.pdf"), format: "pdf", cancel: cancel)
        check("TO27", "no output, two outputs, a non-PDF and a failed engine are conversion failures; nothing is published",
              none.cause == "no_output" && two.cause == "several_outputs" && bad.cause == "bad_output" && rc.cause == "no_output"
              && PackFS.namesAnywhere(outDir) == ["report.pdf"] && runFolders(b).isEmpty, "\(none.cause ?? "-") \(two.cause ?? "-") \(bad.cause ?? "-") \(rc.cause ?? "-")")
        let dotted = OfficeConvert.runOne(try fakeEngine("echo x > \"$outdir/.uuid\"; " + Self.goodBody), source: src,
                                          output: outDir.appendingPathComponent("dot.pdf"), format: "pdf", cancel: cancel)
        check("TO43", "a hidden by-product beside the output (fontconfig's .uuid) is not an output; only the real file is published",
              dotted.ok && FileManager.default.contents(atPath: outDir.appendingPathComponent("dot.pdf").path) == Data(Self.m5bPDF.utf8)
              && !PackFS.namesAnywhere(outDir).contains(".uuid"), "\(dotted)")
        // Plan v7.11 §34.7: the network-off, macro-off profile, written before LibreOffice starts.
        let xcuCopy = group.appendingPathComponent("seen.xcu")
        let profileProbe = "prof=\"${first#-env:UserInstallation=file://}\"; cp \"$prof/user/registrymodifications.xcu\" \"\(xcuCopy.path)\"; "
            + "stat -c %a \"$prof/user/registrymodifications.xcu\" > \"\(xcuCopy.path).mode\" 2>/dev/null || stat -f %Lp \"$prof/user/registrymodifications.xcu\" > \"\(xcuCopy.path).mode\"; "
        let withProfile = OfficeConvert.runOne(try fakeEngine(profileProbe + Self.goodBody), source: src,
                                               output: outDir.appendingPathComponent("prof.pdf"), format: "pdf", cancel: cancel)
        let xcuSeen = (try? String(contentsOf: xcuCopy, encoding: .utf8)) ?? ""
        let xcuMode = ((try? String(contentsOf: URL(fileURLWithPath: xcuCopy.path + ".mode"), encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        func xcuHas(_ path: String, _ name: String, _ value: String) -> Bool {
            xcuSeen.contains("<item oor:path=\"\(path)\"><prop oor:name=\"\(name)\" oor:op=\"fuse\">\(value.isEmpty ? "<value/>" : "<value>\(value)</value>")</prop></item>")
        }
        check("TO58", "every conversion profile carries the network-off, macro-off settings (0600) before LibreOffice starts; the result says links are not fetched",
              withProfile.ok && xcuMode == "600"
              && xcuHas("/org.openoffice.Inet/Settings", "ooInetProxyType", "2") && xcuHas("/org.openoffice.Inet/Settings", "ooInetHTTPProxyName", "127.0.0.1")
              && xcuHas("/org.openoffice.Inet/Settings", "ooInetHTTPProxyPort", "9") && xcuHas("/org.openoffice.Inet/Settings", "ooInetHTTPSProxyName", "127.0.0.1")
              && xcuHas("/org.openoffice.Inet/Settings", "ooInetHTTPSProxyPort", "9") && xcuHas("/org.openoffice.Inet/Settings", "ooInetNoProxy", "")
              && xcuHas("/org.openoffice.Office.Common/Security/Scripting", "BlockUntrustedRefererLinks", "true")
              && xcuHas("/org.openoffice.Office.Common/Security/Scripting", "DisableMacrosExecution", "true")
              && xcuHas("/org.openoffice.Office.Common/Security/Scripting", "DisableActiveContent", "true")
              && xcuHas("/org.openoffice.Office.Writer/Content/Update", "Link", "2") && xcuHas("/org.openoffice.Office.Calc/Content/Update", "Link", "1")
              && withProfile.limitations?.contains { $0.contains("not fetched") } == true, "mode \(xcuMode) \(xcuSeen.prefix(400)) \(withProfile)")
        #if os(Linux)
        OfficeStatus.register()
        let doc = PackStatusText.doctorLines(table: PackPinTable.compiled)
        check("TO60", "doctor: one LibreOffice line (the pack row points to “Office conversion”, which carries the state)",
              doc.contains { $0.hasPrefix("· libreoffice ") && $0.hasSuffix("see “Office conversion” below") }
              && doc.contains { $0.contains("Office conversion: LibreOffice") }, doc.joined(separator: "\n"))
        #endif
        let lo = ToolchainService.DoctorEntry(name: OfficePack.id, kind: "app", install: "", impact: "x", firstUse: true)
        let ff = ToolchainService.DoctorEntry(name: "ffmpeg", kind: "binary", install: "", impact: "y")
        let shown = ToolchainService.doctorPresentation((present: [ff], missing: [lo]), officeLineShown: true)
        let silent = ToolchainService.doctorPresentation((present: [ff], missing: [lo]), officeLineShown: false)
        check("TO61", "doctor: the Toolchain list leaves out the LibreOffice requirement when “Office conversion” reports it, and keeps it otherwise",
              shown.present == [ff] && shown.missing.isEmpty && silent.missing == [lo], "\(shown) \(silent)")
        let started = group.appendingPathComponent("started.marker")
        setenv("BRIGLIA_PACK_TEST_OFFICE_PROFILE_FAIL", "1", 1)
        let refused = OfficeConvert.runOne(try fakeEngine("touch \"\(started.path)\"; " + Self.goodBody), source: src,
                                           output: outDir.appendingPathComponent("noprof.pdf"), format: "pdf", cancel: cancel)
        unsetenv("BRIGLIA_PACK_TEST_OFFICE_PROFILE_FAIL")
        check("TO59", "a profile that cannot be written refuses the conversion; LibreOffice never starts without it",
              !refused.ok && refused.error == "engine_unavailable" && refused.cause == "profile_unwritable"
              && !FileManager.default.fileExists(atPath: started.path)
              && !FileManager.default.fileExists(atPath: outDir.appendingPathComponent("noprof.pdf").path) && runFolders(b).isEmpty, "\(refused)")
        let savedDeadline = OfficeConvert.deadline, savedGrace = OfficeProcess.termGrace, savedConfirm = OfficeProcess.confirmWindow
        // A survivor is observed, not waited for (production waits until gone).
        OfficeConvert.deadline = 2; OfficeProcess.termGrace = 1; OfficeProcess.confirmWindow = 3; OfficeProcess.waitForever = false
        defer {
            OfficeConvert.deadline = savedDeadline; OfficeProcess.termGrace = savedGrace
            OfficeProcess.confirmWindow = savedConfirm; OfficeProcess.waitForever = true
        }
        let pidFile = group.appendingPathComponent("hang.pid")
        let t0 = Date()
        let hang = OfficeConvert.runOne(try fakeEngine("trap '' TERM; sleep 600 & echo $! > \(pidFile.path); wait"), source: src,
                                        output: outDir.appendingPathComponent("e.pdf"), format: "pdf", cancel: cancel)
        let took = Date().timeIntervalSince(t0)
        let child = Int32((try? String(contentsOf: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        check("TO28", "the deadline stops the whole group (a TERM-ignoring engine and its child are killed), and the run folder is removed",
              hang.error == "timeout" && took < 15 && child > 0 && kill(child, 0) != 0 && runFolders(b).isEmpty, "\(hang.error ?? "-") \(took) \(child)")
        let gpid = group.appendingPathComponent("grand.pid")
        let gc = OfficeConvert.runOne(try fakeEngine("(sleep 600 & echo $! > \(gpid.path)); " + Self.goodBody), source: src,
                                      output: outDir.appendingPathComponent("f.pdf"), format: "pdf", cancel: cancel)
        let grand = Int32((try? String(contentsOf: gpid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        check("TO29", "a process the engine leaves in its group is stopped when the engine exits",
              gc.ok && grand > 0 && waitFor(5) { kill(grand, 0) != 0 }, "\(gc.error ?? "ok") \(grand)")
        // Four at once: separate run folders, separate profiles.
        let profiles = group.appendingPathComponent("profiles.txt")
        let conc = try fakeEngine("echo \"$first\" >> \(profiles.path); sleep 1; " + Self.goodBody)
        var results = [OfficeConvertResult](repeating: OfficeConvertResult(ok: false), count: 4)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            let r = OfficeConvert.runOne(conc, source: src, output: outDir.appendingPathComponent("par\(i).pdf"), format: "pdf", cancel: OfficeCancel())
            lock.lock(); results[i] = r; lock.unlock()
        }
        let seen = Set(((try? String(contentsOf: profiles, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
        check("TO30", "four concurrent conversions: each succeeds with its own profile; no run folder is left",
              results.allSatisfy(\.ok) && seen.count == 4 && seen.allSatisfy { $0.hasPrefix("-env:UserInstallation=file://") } && runFolders(b).isEmpty,
              "\(seen) \(results.map { $0.error ?? "ok" })")
        OfficeConvert.launchCheckDeadline = 2
        defer { OfficeConvert.launchCheckDeadline = 30 }
        let slow = OfficeConvert.launchCheck(try fakeEngine("sleep 600"), cancel: cancel)
        let ok = OfficeConvert.launchCheck(try fakeEngine("exit 0"), cancel: cancel)
        check("TO31", "the first-use launch check: a hang is user_app_needs_first_open (launcher exit 69); a start that ends cleanly passes",
              slow?.error == "user_app_needs_first_open" && slow?.launcherExit == 69 && ok == nil && runFolders(b).isEmpty, "\(String(describing: slow))")
        // An app without Briglia's fonts: no Inter check (TO33 covers it).
        let fe = try fakeEngine(Self.goodBody, identity: "st-\(RuntimeFS.randomHex(3))", source: "app")
        let st1 = OfficeConvert.prepare(fe, cancel: cancel)
        let passed = OfficeRecords.passed(fe)
        let bad1 = try fakeEngine("echo hello > \"$out\"; exit 0", source: "app")
        let st2 = OfficeConvert.prepare(bad1, cancel: cancel)
        check("TO32", "the first-use self-test: a pass is recorded under the engine and font configuration; a failure answers engine_selftest_failed and is not recorded",
              st1 == nil && passed && OfficeRecords.selfTestKey(fe).contains("fonts:system") && st2?.error == "engine_selftest_failed" && !OfficeRecords.passed(bad1),
              "\(String(describing: st1)) \(passed) \(String(describing: st2))")
        var withFonts = fe
        withFonts = OfficeEngine(executable: fe.executable, version: fe.version, source: "app", identity: fe.identity, env: [:], fontsDir: group.path,
                                 fontsKey: "abc-g1", verify: nil, needsLaunchCheck: false, leases: [])
        let st3 = OfficeConvert.prepare(withFonts, cancel: cancel)
        check("TO33", "a pass with system fonts does not cover Briglia's fonts: with them in use the Inter check runs (and the fake PDF fails it)",
              !OfficeRecords.passed(withFonts) && st3?.error == "engine_selftest_failed" && st3?.detail?.contains("Inter") == true, "\(String(describing: st3))")
        // Codex r5: a pass recorded by the earlier check (key v1) must not skip the
        // stricter one after an upgrade. The engine's PDF names Inter without embedding it.
        let nameOnlyPDF = Self.m5bPDF + "\n4 0 obj\n<</Type/FontDescriptor/FontName/BAAAAA+Inter-Regular/Flags 4>>\nendobj\n"
        let nameOnly = try fakeEngine("cat > \"$out\" <<'PDFEOF'\n\(nameOnlyPDF)PDFEOF\nexit 0", identity: "st-\(RuntimeFS.randomHex(3))", source: "app")
        let upgraded = OfficeEngine(executable: nameOnly.executable, version: nameOnly.version, source: "app", identity: nameOnly.identity, env: [:],
                                    fontsDir: group.path, fontsKey: "abc-g2", verify: nil, needsLaunchCheck: false, leases: [])
        OfficeRecords.add(OfficeRecords.selfTests, "\(upgraded.identity)|fonts:abc-g2|v1")
        let st4 = OfficeConvert.prepare(upgraded, cancel: cancel)
        check("TO56", "after an upgrade, a self-test pass recorded under v1 does not skip the embedded-font check: a name-only Inter PDF fails it",
              OfficeRecords.selfTestVersion != "v1" && st4?.error == "engine_selftest_failed" && st4?.detail == "the PDF does not embed Briglia's Inter font"
              && !OfficeRecords.passed(upgraded),
              "\(String(describing: st4))")
        let blob = String(repeating: "x", count: 40)
        let tight = "%PDF-1.7\n9 0 obj\n<</Type/FontDescriptor/FontName/BAAAAA+InterTight-Regular/FontFile2 7 0 R>>\nendobj\n7 0 obj\n<</Length 40>>\nstream\n\(blob)\nendstream\nendobj\n%%EOF\n"
        check("TO57", "font family match: InterTight is not Inter", !OfficePDF.embedsFont(Data(tight.utf8), family: "Inter")
              && OfficePDF.embedsFont(Data(tight.replacingOccurrences(of: "InterTight", with: "Inter").utf8), family: "Inter"))
    }

    // MARK: run folders (§32.5)

    /// The interleaving of TO49 on the real sweep: the folder starts with
    /// no engine record; the liveness check (injected) writes one naming
    /// this process's own live group, then reports the owner dead.
    private func m5bSweepRace() -> (kept: Bool, detail: String) {
        _ = officeBase()
        guard let base = try? OfficeRunFolder.ensureBase() else { return (false, "no base") }
        let dir = base.appendingPathComponent("999998-1-race", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let me = OfficeChildIdentity(pid: getpid(), pgid: getpgrp(), start: RuntimeProcessIdentity.startTime(pid: getpid()) ?? 0)
        let folder = OfficeRunFolder(dir: dir)
        _ = OfficeRunFolder.sweep(isOwnerAlive: { o in
            if o.pid == 999998 { _ = folder.recordEngine(me) }
            return false
        })
        let kept = RuntimeFS.kind(dir.path) == .directory
        return (kept, kept ? "" : "the sweep removed a live engine's folder")
    }

    /// TO53 (Codex r2): a dead owner, a recorded live engine, and a run
    /// folder whose search permission is gone, so `engine.json` cannot be
    /// looked up (EACCES). Only a record proven absent may let it go.
    private func m5bSweepLocked() -> (kept: Bool, detail: String) {
        _ = officeBase()
        guard let base = try? OfficeRunFolder.ensureBase() else { return (false, "no base") }
        let dir = base.appendingPathComponent("999997-1-locked", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let me = OfficeChildIdentity(pid: getpid(), pgid: getpgrp(), start: RuntimeProcessIdentity.startTime(pid: getpid()) ?? 0)
        _ = OfficeRunFolder(dir: dir).recordEngine(me)
        chmod(dir.path, 0o600)
        defer { chmod(dir.path, 0o700); try? FileManager.default.removeItem(at: dir) }
        let (_, unreadable) = OfficeRunFolder.readEngineRecord(dir.appendingPathComponent("engine.json"))
        _ = OfficeRunFolder.sweep(isOwnerAlive: { _ in false })
        let kept = RuntimeFS.kind(dir.path) == .directory
        // As root the permission does not bind; the live engine then keeps it.
        let lookupFailed = unreadable || getuid() == 0
        return (kept && lookupFailed, kept ? (lookupFailed ? "" : "the lookup failure read as no record") : "the sweep removed the folder")
    }

    private func runM5bFolders() throws {
        let alive: (OfficeRunFolder.Owner) -> Bool = { $0.pid == 1 }
        let gone: (Int32) -> Bool? = { _ in true }
        let live: (Int32) -> Bool? = { _ in false }
        let engine = OfficeChildIdentity(pid: 4242, pgid: 4242, start: 9)
        check("TO34", "stale folders: a live owner keeps it; a dead owner with no engine removes it; a live or unknown engine group keeps it; nothing unparsable is touched",
              OfficeRunFolder.verdict(name: "1-5-x", engine: nil, engineRecordUnreadable: false, ownerAlive: alive, groupGone: gone) == .keepOwnerAlive
              && OfficeRunFolder.verdict(name: "77-5-x", engine: nil, engineRecordUnreadable: false, ownerAlive: alive, groupGone: gone) == .remove
              && OfficeRunFolder.verdict(name: "77-5-x", engine: engine, engineRecordUnreadable: false, ownerAlive: alive, groupGone: live) == .keepEngineAlive
              && OfficeRunFolder.verdict(name: "77-5-x", engine: engine, engineRecordUnreadable: false, ownerAlive: alive, groupGone: { _ in nil }) == .keepUnknown
              && OfficeRunFolder.verdict(name: "77-5-x", engine: engine, engineRecordUnreadable: false, ownerAlive: alive, groupGone: gone) == .remove
              && OfficeRunFolder.verdict(name: "77-5-x", engine: nil, engineRecordUnreadable: true, ownerAlive: alive, groupGone: gone) == .keepUnknown
              && OfficeRunFolder.verdict(name: "junk", engine: nil, engineRecordUnreadable: false, ownerAlive: { _ in false }, groupGone: gone) == .keepUnknown)
        // Codex r1, P1: the owner records its engine and dies between a
        // sweep's look at the folder and its liveness check. The sweep must
        // read the record only after the owner is known gone.
        let racing = m5bSweepRace()
        check("TO49", "stale-folder sweep: an engine recorded just before its owner died keeps the folder while the engine's group lives",
              racing.kept, racing.detail)
        // Codex r3: a run of this live process named without a start time.
        let unnamedDir = (try? OfficeRunFolder.ensureBase())?.appendingPathComponent(OfficeRunFolder.ownerName(pid: getpid(), start: nil), isDirectory: true)
        if let d = unnamedDir { try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        _ = OfficeRunFolder.sweep()
        let unnamedKept = unnamedDir.map { RuntimeFS.kind($0.path) == .directory } ?? false
        if let d = unnamedDir { try? FileManager.default.removeItem(at: d) }
        check("TO54", "stale-folder sweep: a live process's run named without a start time is kept (the real liveness check)",
              unnamedKept && OfficeRunFolder.ownerAlive(.init(pid: getpid(), start: 0)) && !OfficeRunFolder.ownerAlive(.init(pid: 999_999, start: 0)))
        // Codex r4: only ESRCH or a confirmed start-time mismatch proves the owner gone.
        let o = OfficeRunFolder.Owner(pid: 4242, start: 77)
        check("TO55", "stale-folder owner: a denied probe (EPERM) with an unreadable start time is alive; ESRCH or another start time is gone; the same start time is alive",
              OfficeRunFolder.ownerAlive(o, probe: { _ in EPERM }, startTime: { _ in nil })
              && OfficeRunFolder.ownerAlive(o, probe: { _ in 0 }, startTime: { _ in nil })
              && !OfficeRunFolder.ownerAlive(o, probe: { _ in ESRCH }, startTime: { _ in 77 })
              && !OfficeRunFolder.ownerAlive(o, probe: { _ in EPERM }, startTime: { _ in 78 })
              && OfficeRunFolder.ownerAlive(o, probe: { _ in EPERM }, startTime: { _ in 77 }))
        let locked = m5bSweepLocked()
        check("TO53", "stale-folder sweep: an engine record that cannot be looked up (a folder without search permission) keeps the folder",
              locked.kept, locked.detail)
        let b = officeBase()
        _ = try OfficeRunFolder.ensureBase()
        var st = stat()
        let isPrivate = lstat(b.path, &st) == 0 && st.st_mode & 0o077 == 0 && st.st_uid == getuid()
        let dead = b.appendingPathComponent("999999-1-dead", isDirectory: true)
        try FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
        let mine = try OfficeRunFolder.create()
        check("TO35", "the run base is private (0700, this user); creating a run sweeps a dead owner's folder and keeps live ones",
              isPrivate && RuntimeFS.kind(dead.path) == .absent && RuntimeFS.kind(mine.dir.path) == .directory
              && OfficeRunFolder.parseOwner(mine.dir.lastPathComponent)?.pid == getpid())
        mine.remove()
    }

    // MARK: cancel, killed owners and raw launches (children)

    func m5bChild(_ op: String, _ arg: String, env: [String: String] = [:]) throws -> (Process, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: selfPath)
        p.arguments = ["__packs-selftest", "--op", op, "--pack", arg]
        var e = try childEnv(env)
        e["BRIGLIA_M5B_OFFICE_BASE"] = group.appendingPathComponent("office-runs").path
        p.environment = e
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        return (p, out)
    }

    func readUntil(_ out: Pipe, _ marker: String, _ seconds: TimeInterval) -> String {
        var seen = ""
        let end = Date().addingTimeInterval(seconds)
        let fd = out.fileHandleForReading.fileDescriptor
        var buf = [UInt8](repeating: 0, count: 4096)
        while Date() < end, !seen.contains(marker) {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let n = m5bRead(fd, &buf, buf.count)
            if n <= 0 { break }
            seen += String(decoding: buf[0..<n], as: UTF8.self)
        }
        return seen
    }

    private func runM5bChildren() throws {
        let b = officeBase()
        let src = try input("in.docx")
        let hangPid = group.appendingPathComponent("eng.pid")
        let hang = try fakeEngine("echo $$ > \(hangPid.path); trap '' TERM INT HUP; sleep 600 & wait; sleep 600")
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            unlink(hangPid.path)
            let (p, out) = try m5bChild("m5b-convert", "\(hang.executable)|\(src.path)|\(group.appendingPathComponent("x\(sig).pdf").path)")
            let ready = waitFor(15) { RuntimeFS.kind(hangPid.path) == .regular }
            let t0 = Date()
            kill(p.processIdentifier, sig)
            let text = readUntil(out, "RESULT", 30)
            p.waitUntilExit()
            let eng = Int32((try? String(contentsOf: hangPid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            check("TO36-\(sig)", "cancel by signal \(sig): the engine's group (TERM-ignoring) is stopped, the answer is cancelled, the run folder removed",
                  ready && text.contains("RESULT cancelled") && Date().timeIntervalSince(t0) < 20 && eng > 0 && kill(eng, 0) != 0 && runFolders(b).isEmpty,
                  "\(text) eng=\(eng) folders=\(runFolders(b))")
        }
        // A SIGKILLed owner whose engine group survives: the folder is kept
        // across sweeps and never signalled; removed once the group is gone.
        unlink(hangPid.path)
        let (p, _) = try m5bChild("m5b-convert", "\(hang.executable)|\(src.path)|\(group.appendingPathComponent("k.pdf").path)")
        let started = waitFor(15) { RuntimeFS.kind(hangPid.path) == .regular }
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        let eng = Int32((try? String(contentsOf: hangPid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        let s1 = OfficeRunFolder.sweep(), s2 = OfficeRunFolder.sweep()
        let kept = runFolders(b).count == 1 && eng > 0 && kill(eng, 0) == 0
        killpg(eng, SIGKILL)
        _ = waitFor(10) { PackProcessTable.groupGone(eng) == true }
        let s3 = OfficeRunFolder.sweep()
        check("TO37", "a killed owner with a surviving engine: two sweeps keep its folder without signalling it; after the group ends the folder goes",
              started && kept && s1.kept == 1 && s2.kept == 1 && s3.removed == 1 && runFolders(b).isEmpty, "\(s1) \(s2) \(s3) eng=\(eng)")
        // Raw launches.
        let argsFile = group.appendingPathComponent("raw-args.txt")
        let rawOK = try fakeEngine("for a in \"$@\"; do :; done; exit 7")
        let rawEcho = group.appendingPathComponent("rawecho.sh")
        try Data("#!/bin/sh\nfor a in \"$@\"; do echo \"$a\" >> \(argsFile.path); done\nexit 7\n".utf8).write(to: rawEcho)
        chmod(rawEcho.path, 0o755)
        _ = rawOK
        let (p2, out2) = try m5bChild("m5b-raw", "\(rawEcho.path)|--headless|--version")
        let t2 = readUntil(out2, "RESULT", 20)
        p2.waitUntilExit()
        let seenArgs = ((try? String(contentsOf: argsFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        check("TO38", "raw launch: a fresh profile is added first, the caller's arguments follow, the exit status passes through, no folder is left",
              t2.contains("RESULT ended 7") && seenArgs.count == 3 && seenArgs[0].hasPrefix("-env:UserInstallation=file://")
              && seenArgs[1...] == ["--headless", "--version"] && runFolders(b).isEmpty, "\(t2) \(seenArgs)")
        // Bounded cancellation with the admission held until the group is gone.
        let fakePin = PacksFixture.pin("rawpk", "1.0")
        use([fakePin])
        _ = try PacksFixture.install(fakePin)
        let rawPid = group.appendingPathComponent("raw.pid")
        let stubborn = group.appendingPathComponent("stubborn.sh")
        try Data("#!/bin/sh\necho $$ > \(rawPid.path)\ntrap '' TERM INT HUP\nsleep 600 & wait\nsleep 600\n".utf8).write(to: stubborn)
        chmod(stubborn.path, 0o755)
        let (p3, out3) = try m5bChild("m5b-raw", "\(stubborn.path)|LEASE:rawpk", env: ["BRIGLIA_M5B_GRACE": "3"])
        _ = waitFor(15) { RuntimeFS.kind(rawPid.path) == .regular }
        let use = PackStorePaths.genSidecar(ref("rawpk"), 1, "use")
        let t0 = Date()
        kill(p3.processIdentifier, SIGTERM)
        usleep(1_000_000)
        var heldDuringGrace = false
        if case .busy = PackFlock.take(use, mode: .exclusive, create: false) { heldDuringGrace = true }
        let t3 = readUntil(out3, "RESULT", 30)
        p3.waitUntilExit()
        let took = Date().timeIntervalSince(t0)
        var freeAfter = false
        if case .locked(let f) = PackFlock.take(use, mode: .exclusive, create: false) { freeAfter = true; f.release() }
        let rp = Int32((try? String(contentsOf: rawPid, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        check("TO39", "raw cancellation is bounded: TERM forwarded, KILL after the grace, the admission held until the group is gone, then released",
              heldDuringGrace && freeAfter && t3.contains("RESULT ended") && took >= 2.5 && took < 20 && rp > 0 && kill(rp, 0) != 0 && runFolders(b).isEmpty,
              "\(t3) took=\(took) held=\(heldDuringGrace) free=\(freeAfter)")
    }

    // MARK: the compiled pins (M5b)

    private func runM5bPins() {
        let t = PackPinTable.compiled
        let lo = t.pin(OfficePack.id), pd = t.pin("pandoc")
        let linux = [PackPlatform.linuxX64, .linuxArm64].compactMap { lo?.platforms[$0.rawValue] }
        check("TO40", "compiled pins: libreoffice on both Linux platforms only, pinned by a members digest (no compiled list), soffice and libreoffice commands, fonts dependency",
              lo?.platforms["macos-arm64"] == nil && linux.count == 2
              && linux.allSatisfy { $0.members.isEmpty && ($0.membersDigest?.count ?? 0) == 64 && ($0.memberCount ?? 0) > 10_000
                  && $0.commands.map(\.name) == ["soffice", "libreoffice"] && $0.artifacts.first?.urls.count == 2
                  && $0.artifacts.first?.urls.first?.hasPrefix("https://download.documentfoundation.org/libreoffice/stable/") == true
                  && $0.artifacts.first?.extract.contains { $0.from == "skip-deb:libreoffice26.8-debian-menus" } == true }
              && lo?.dependsOn == ["fonts"] && lo?.layer == "onDemand" && lo?.selfTest == nil)
        check("TO41", "compiled pins: pandoc on all three platforms, first use, one member, a self-test with the Markdown → DOCX → Markdown round trip",
              PackPlatform.allCases.allSatisfy { pd?.platform($0)?.provider == .private && pd?.platform($0)?.members.map(\.path) == ["pandoc"] }
              && pd?.layer == "onDemand" && pd?.selfTest?.steps.count == 3 && pd?.selfTest?.steps.last?.stdoutContains == ["title: briglia-selftest-7731"])
        let ctx = PackLaunchers.Context(table: PackPinTable(pins: t.pins, platform: .macosArm64), binary: "/b", profile: "default",
                                        binDir: group, fallbackDir: group, developerToolsMissing: false)
        let front = PackLaunchers.desiredFront(ctx)
        let lctx = PackLaunchers.Context(table: PackPinTable(pins: t.pins, platform: .linuxX64), binary: "/b", profile: "default",
                                         binDir: group, fallbackDir: group, developerToolsMissing: false)
        let lfront = PackLaunchers.desiredFront(lctx)
        check("TO42", "launchers: soffice, libreoffice and pandoc on macOS and Linux, all through __pack-run",
              ["soffice", "libreoffice", "pandoc"].allSatisfy { front[$0]?.contains("__pack-run") == true && lfront[$0]?.contains("__pack-run") == true }
              && front["soffice"]?.contains("'libreoffice' 'soffice'") == true)
    }
}

extension PacksSelftestOps {
    /// `--op m5b-convert --pack "<engine>|<input>|<output>"`: one conversion
    /// with a fake engine in a child (signals and SIGKILL tests).
    /// `--op m5b-raw --pack "<engine>|args…[|LEASE:<pack>]"`: one raw launch.
    static func m5bOp(_ op: String, _ arg: String) {
        if let b = ProcessInfo.processInfo.environment["BRIGLIA_M5B_OFFICE_BASE"] { OfficeRunFolder.baseOverride = URL(fileURLWithPath: b) }
        if let g = ProcessInfo.processInfo.environment["BRIGLIA_M5B_GRACE"].flatMap(Double.init) { OfficeProcess.termGrace = g }
        let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        var leases: [PackUseLease] = []
        var args = Array(parts.dropFirst())
        if let l = args.last, l.hasPrefix("LEASE:") {
            args.removeLast()
            if case .admitted(let lease) = PackStore.admit(String(l.dropFirst(6)), table: PackPinTable.compiled) { leases.append(lease) }
        }
        let engine = OfficeEngine(executable: parts[0], version: "9.9", source: "pack", identity: "child", env: [:], fontsDir: nil,
                                  fontsKey: "system", verify: nil, needsLaunchCheck: false, leases: leases)
        let cancel = OfficeCancel()
        cancel.installHandlers()
        switch op {
        case "m5b-convert":
            let r = OfficeConvert.runOne(engine, source: URL(fileURLWithPath: args[0]), output: URL(fileURLWithPath: args[1]), format: "pdf", cancel: cancel)
            print("RESULT \(r.error ?? "ok")")
        case "m5b-raw":
            switch OfficeRaw.run(engine, args: args, cancel: cancel) {
            case .ended(let s): print("RESULT ended \(s)")
            case .failed(let f): print("RESULT failed \(f.error)")
            }
        default:
            print("unknown op \(op)")
        }
        fflush(stdout)
    }
}

private func m5bRead(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ n: Int) -> Int {
    #if canImport(Glibc)
    return Glibc.read(fd, buf, n)
    #else
    return Darwin.read(fd, buf, n)
    #endif
}
