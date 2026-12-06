import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if os(macOS)
import AVFoundation
#endif

// MARK: - M3 (Layer 1): Briglia-written payload files, the ffmpeg and fonts
// pins, transcription's audio extraction, git checkpoints without the Apple
// developer tools, Linux Layer 1, and selftest children that never outlive
// their parent (TM1–TM40).

extension PacksHarness {
    func runM3() {
        run("m3 generated files") { try runM3Generated() }
        run("m3 compiled pins") { try runM3Pins() }
        runShort("m3 pack-run fonts") { try runM3LauncherEnv() }
        run("m3 transcription route") { runM3Route() }
        #if os(macOS)
        run("m3 transcription avfoundation") { try runM3AVFoundation() }
        #endif
        runShort("m3 transcription pack") { try runM3ExtractPack() }
        run("m3 git checkpoints") { try runM3Git() }
        run("m3 linux layer 1") { try runM3LinuxLayerOne() }
        run("m3 setup layer") { try runM3Setup() }
        run("m3 selftest child") { try runM3SelftestChild() }
    }

    // MARK: files Briglia writes into a payload

    private func runM3Generated() throws {
        let conf = PackGeneratedFile(path: "fonts.conf", text: "<fontconfig><dir prefix=\"relative\">.</dir></fontconfig>\n")
        let art = [PackArtifact(name: "f.zip", urls: ["https://example.invalid/f.zip"], sha256: String(repeating: "a", count: 64),
                                size: 1, kind: "zip", extract: [PackExtract(from: "x", to: "x")])]
        let none = PackPin.identityDigest(pack: "fonts", version: "1", triple: "macos-arm64", recipe: 1, artifacts: art, lockSha256: nil)
        let with = PackPin.identityDigest(pack: "fonts", version: "1", triple: "macos-arm64", recipe: 1, artifacts: art, lockSha256: nil, generated: [conf])
        var edited = conf
        edited.text += " "
        let other = PackPin.identityDigest(pack: "fonts", version: "1", triple: "macos-arm64", recipe: 1, artifacts: art, lockSha256: nil, generated: [edited])
        check("TM1", "generated files: their text is part of the pin identity, and a pin without them keeps its earlier digest",
              none != with && with != other
              && none == PackPin.identityDigest(pack: "fonts", version: "1", triple: "macos-arm64", recipe: 1, artifacts: art, lockSha256: nil, generated: []))
        check("TM2", "generated files: only one plain top-level name each",
              PackGeneratedFile.validPath("fonts.conf") && !PackGeneratedFile.validPath("a/b") && !PackGeneratedFile.validPath(".hidden")
              && !PackGeneratedFile.validPath("..") && !PackGeneratedFile.validPath(""))

        try withServer { s in
            let zip = PacksZip.build([.file("fonts/A.ttf", "font-a"), .file("fonts/LICENSE", "ofl")])
            let confData = Data(conf.text.utf8)
            let members = [PackMember(path: "A.ttf", type: .file, size: 6, sha256: RuntimeFS.sha256(Data("font-a".utf8))),
                           PackMember(path: "LICENSE", type: .file, size: 3, sha256: RuntimeFS.sha256(Data("ofl".utf8))),
                           PackMember(path: "fonts.conf", type: .file, size: Int64(confData.count), sha256: RuntimeFS.sha256(confData))]
            var pin = servedPin("fonts", [PacksServed(path: "/f.zip", data: zip, kind: "zip",
                                                      extract: [PackExtract(from: "fonts/A.ttf", to: "A.ttf"), PackExtract(from: "fonts/LICENSE", to: "LICENSE")])],
                                server: s, members: members)
            pin.platforms[PacksFixture.platform.rawValue]?.generated = [conf]
            use([pin])
            let r = try install("fonts")
            var path = ""
            if case .ready(_, let p) = PackStore.isReady("fonts", table: table) { path = p }
            let written = FileManager.default.contents(atPath: path + "/fonts.conf")
            check("TM3", "generated files: the installer writes them into the payload, read-only, as recorded members; the pack is ready",
                  r.outcome == .installed && written == confData && access(path + "/fonts.conf", W_OK) != 0, outcome(r))
            if case .ready(let sel, _) = PackStore.isReady("fonts", table: table) {
                let f = path + "/fonts.conf"
                chmod(path, 0o755); chmod(f, 0o644)
                try Data("<fontconfig/>\n".utf8).write(to: URL(fileURLWithPath: f))
                let damage = PackRepair.damage(sel.gen.pin, generation: sel.gen.generation, pinned: members)
                check("TM4", "generated files: a fonts.conf changed after installation is damage `fix` repairs",
                      damage?.contains("fonts.conf") == true, "\(String(describing: damage))")
            } else {
                check("TM4", "generated files: a fonts.conf changed after installation is damage `fix` repairs", false, "no selection")
            }
        }
        try withServer { s in
            // An archive that places the name Briglia writes itself: refused, nothing published.
            let zip = PacksZip.build([.file("fonts.conf", "from the archive")])
            let conf2 = PackGeneratedFile(path: "fonts.conf", text: "mine\n")
            var pin = servedPin("fx", [PacksServed(path: "/x.zip", data: zip, kind: "zip", extract: [PackExtract(from: "fonts.conf", to: "fonts.conf")])],
                                server: s, members: [PackMember(path: "fonts.conf", type: .file, size: 5, sha256: RuntimeFS.sha256(Data("mine\n".utf8)))])
            pin.platforms[PacksFixture.platform.rawValue]?.generated = [conf2]
            use([pin])
            let r = try install("fx")
            check("TM5", "generated files: an archive that already placed the file is refused (archive_unsafe), nothing published",
                  r.outcome == .failed && r.report?.cause == .archive_unsafe && !PackStore.isReady("fx", table: table).isReady
                  && attemptLeftovers("fx").isEmpty, outcome(r))
        }
    }

    // MARK: the compiled ffmpeg and fonts pins

    private func runM3Pins() throws {
        let t = PackPinTable(pins: PackPinTable.generated.table.pins, platform: PacksFixture.platform)
        guard let ff = t.pin("ffmpeg"), let fonts = t.pin("fonts") else {
            check("TM6", "compiled pins: ffmpeg and fonts are compiled in", false); return
        }
        let mac = ff.platform(.macosArm64)
        let macOK = mac?.provider == .private && mac?.artifacts.count == 2
            && mac?.artifacts.allSatisfy({ $0.kind == "zip" && $0.urls.allSatisfy { $0.hasPrefix("https://ffmpeg.martin-riedl.de/download/macos/arm64/") } }) == true
            && Set(mac?.commands.map(\.name) ?? []) == ["ffmpeg", "ffprobe"]
            && mac?.commands.allSatisfy({ $0.env == ["FONTCONFIG_FILE": "{gen:fonts}/fonts.conf"] && $0.member == $0.name }) == true
            && Set(mac?.members.map(\.path) ?? []) == ["ffmpeg", "ffprobe"]
        let linuxOK = [PackPlatform.linuxX64, .linuxArm64].allSatisfy {
            ff.platform($0)?.provider == .distro && ff.platform($0)?.distroBinaries == ["ffmpeg", "ffprobe"]
        }
        check("TM6", "compiled pins: ffmpeg is Briglia's Riedl build on the Mac (both programs, fontconfig through the fonts pack) and the distribution's on Linux",
              macOK && linuxOK && ff.dependsOn == ["fonts"] && ff.layer == "infra" && ff.exposure == "untrusted-input", "\(ff)")
        let steps = ff.selfTest?.steps ?? []
        check("TM7", "compiled pins: ffmpeg's self-test checks both versions and a 16 kHz mono AAC round trip",
              steps.count == 4 && steps[0].stdoutContains == ["ffmpeg version 9.1"] && steps[1].stdoutContains == ["ffprobe version 9.1"]
              && steps[3].stdoutContains == ["aac,16000,1"], "\(steps)")
        var fontsOK = true
        var detail: [String] = []
        for p in PackPlatform.allCases {
            guard let pp = fonts.platform(p), pp.provider == .private, pp.generated.count == 1, let conf = pp.generated.first,
                  conf.path == "fonts.conf" else { fontsOK = false; detail.append("\(p): no fonts.conf"); continue }
            let ttf = pp.members.filter { $0.path.hasSuffix(".ttf") }.map(\.path)
            let licences = pp.members.filter { $0.path.contains("LICENSE") }.count
            let sys = p == .macosArm64 ? "<dir>/System/Library/Fonts</dir>" : "<dir>/usr/share/fonts</dir>"
            let confOK = conf.text.contains("<dir prefix=\"relative\">.</dir>") && conf.text.contains(sys)
                && conf.text.contains("<cachedir prefix=\"xdg\">briglia-fontconfig</cachedir>")
                && conf.text.contains("<alias><family>sans-serif</family><prefer><family>Inter</family>")
                && conf.text.contains("<alias><family>serif</family><prefer><family>Source Serif 4</family>")
                && conf.text.contains("<alias><family>monospace</family><prefer><family>DejaVu Sans Mono</family>")
            let member = pp.members.first { $0.path == "fonts.conf" }
            let urlsOK = pp.artifacts.allSatisfy { a in a.urls.allSatisfy {
                $0.hasPrefix("https://github.com/rsms/inter/") || $0.hasPrefix("https://github.com/adobe-fonts/source-serif/")
                    || $0.hasPrefix("https://github.com/dejavu-fonts/dejavu-fonts/") } }
            if ttf.count != 16 || licences != 3 || !confOK || member?.sha256 != RuntimeFS.sha256(Data(conf.text.utf8)) || !urlsOK
                || pp.artifacts.count != 3 || !pp.commands.isEmpty {
                fontsOK = false; detail.append("\(p): ttf \(ttf.count) licences \(licences) conf \(confOK) urls \(urlsOK)")
            }
        }
        check("TM8", "compiled pins: the fonts pack carries the 16 static fonts, three licences and this platform's fonts.conf (relative pack folder, cache, aliases)",
              fontsOK && fonts.layer == "setup" && fonts.exposure == "briglia-output", detail.joined(separator: "; "))
        let gen = PackPinsGenerated.pinDigestsJSON
        let swiftDigests = [ff, fonts].flatMap { pin in PackPlatform.allCases.compactMap { p in pin.digest(for: p) } }
        check("TM9", "compiled pins: Swift computes the generator's identity for the new pins (generated text included)",
              !swiftDigests.isEmpty && swiftDigests.allSatisfy { gen.contains($0) }, "\(swiftDigests.count)")
    }

    // MARK: `__pack-run` gives ffmpeg the fonts pack's fonts.conf

    private func runM3LauncherEnv() throws {
        let fontsScript = "#!/bin/sh\necho fonts\n"
        let tool = "#!/bin/sh\necho \"FC=$FONTCONFIG_FILE\"\n"
        let fonts = scriptPin("fonts", cmd: "fc-none", script: fontsScript)
        let ff = scriptPin("ffmpeg", cmd: "ffmpeg", script: tool, env: ["FONTCONFIG_FILE": "{gen:fonts}/fonts.conf"], deps: ["fonts"])
        use([fonts, ff])
        let gf = try installScript(fonts, cmd: "fc-none", script: fontsScript)
        try installScript(ff, cmd: "ffmpeg", script: tool)
        let r = try runTool(try launcher("ffmpeg", "ffmpeg"), ["-version"])
        let dir = PackStorePaths.genDir(gf.pin, gf.generation).path
        let want = [dir, PackStore.realPath(dir) ?? dir].map { "FC=\($0)/fonts.conf" }
        check("TM10", "pack-run: ffmpeg runs with FONTCONFIG_FILE naming the admitted fonts generation's fonts.conf",
              r.status == 0 && want.contains { r.out.contains($0) }, "\(r)")
    }

    // MARK: transcribe_media: which program extracts the audio

    private func runM3Route() {
        typealias M = MediaAudioExtraction
        var installing = PackOwner.Answer(state: .installing, pack: "ffmpeg")
        installing.percent = 41
        let failed = PackOwner.Answer(state: .failed, pack: "ffmpeg",
                                      report: .make("ffmpeg", step: .download, cause: .network_blocked, userAction: "This network is blocking downloads; try another Wi-Fi.",
                                                    next: ["briglia-toolchain retry ffmpeg"]))
        let mac = [M.route(ext: "MKV", platform: .macosArm64, packReady: true, packState: nil, systemFFmpeg: "/opt/homebrew/bin/ffmpeg", linuxInstallLine: nil),
                   M.route(ext: "mp4", platform: .macosArm64, packReady: false, packState: installing, systemFFmpeg: "/opt/homebrew/bin/ffmpeg", linuxInstallLine: nil),
                   M.route(ext: "MOV", platform: .macosArm64, packReady: false, packState: nil, systemFFmpeg: nil, linuxInstallLine: nil),
                   M.route(ext: "m4v", platform: .macosArm64, packReady: false, packState: nil, systemFFmpeg: nil, linuxInstallLine: nil),
                   M.route(ext: "caf", platform: .macosArm64, packReady: false, packState: nil, systemFFmpeg: nil, linuxInstallLine: nil)]
        check("TM11", "transcription (macOS): the ready ffmpeg pack first; without it AVFoundation for mp4/mov/m4v/caf; never Homebrew's ffmpeg",
              mac == [.pack, .avFoundation, .avFoundation, .avFoundation, .avFoundation], "\(mac)")
        let busy = M.route(ext: "webm", platform: .macosArm64, packReady: false, packState: installing, systemFFmpeg: "/opt/homebrew/bin/ffmpeg", linuxInstallLine: nil)
        let bad = M.route(ext: "mkv", platform: .macosArm64, packReady: false, packState: failed, systemFFmpeg: nil, linuxInstallLine: nil)
        var busyOK = false, badOK = false
        if case .report(let r) = busy { busyOK = r["status"] == "installing 41 %" && r["next"]?.contains("briglia-toolchain wait ffmpeg") == true }
        if case .report(let r) = bad {
            badOK = r["status"] == "failed: network_blocked" && r["user_action"]?.contains("try another Wi-Fi") == true
                && r["next"] == "briglia-toolchain retry ffmpeg" && r["briglia_pack_failure"]?.contains("network_blocked") == true
        }
        check("TM12", "transcription (macOS): another container while ffmpeg installs or failed is a structured report (progress and wait, or the failure and its action)",
              busyOK && badOK, "\(busy) \(bad)")
        let linuxFound = M.route(ext: "mkv", platform: .linuxArm64, packReady: false, packState: nil, systemFFmpeg: "/usr/bin/ffmpeg", linuxInstallLine: "sudo apt-get install -y ffmpeg")
        let linuxMissing = M.route(ext: "mp4", platform: .linuxX64, packReady: false, packState: nil, systemFFmpeg: nil, linuxInstallLine: "sudo apt-get install -y ffmpeg")
        var lmOK = false
        if case .report(let r) = linuxMissing { lmOK = r["user_action"]?.contains("sudo apt-get install -y ffmpeg") == true }
        check("TM13", "transcription (Linux): the distribution's ffmpeg, or a report with the exact install command",
              linuxFound == .system("/usr/bin/ffmpeg") && lmOK, "\(linuxFound) \(linuxMissing)")
        check("TM14", "transcription: ffmpeg extracts 16 kHz mono, AAC 48 kbit/s for the cloud and 16-bit PCM for the local engine",
              M.ffmpegArgs(input: "/i.mkv", output: "/o.m4a", target: .m4a) == ["-y", "-nostdin", "-v", "error", "-i", "/i.mkv", "-vn", "-ac", "1", "-ar", "16000", "-c:a", "aac", "-b:a", "48k", "/o.m4a"]
              && M.ffmpegArgs(input: "/i.mkv", output: "/o.wav", target: .wav).suffix(3) == ["-c:a", "pcm_s16le", "/o.wav"])
    }

    #if os(macOS)
    // MARK: AVFoundation (D6): real files

    private func runM3AVFoundation() throws {
        let dir = group.appendingPathComponent("av", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 1.0 s of a 440 Hz tone, 44.1 kHz stereo: as CAF (PCM) and as AAC in an .mp4.
        func tone(_ url: URL, _ settings: [String: Any]) throws {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
            let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44_100)!
            buf.frameLength = 44_100
            for ch in 0..<2 {
                for i in 0..<44_100 { buf.floatChannelData![ch][i] = Float(0.5 * sin(2 * Double.pi * 440 * Double(i) / 44_100)) }
            }
            try f.write(from: buf)
        }
        let caf = dir.appendingPathComponent("tone.caf"), mp4 = dir.appendingPathComponent("tone.mp4")
        try tone(caf, [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
        try tone(mp4, [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2])
        func run(_ input: URL, _ target: MediaAudioExtraction.Target, timeout: Double = 60) -> Result<URL, MediaAudioExtraction.ExtractionError> {
            let sem = DispatchSemaphore(value: 0)
            let box = PacksStatusBox2<Result<URL, MediaAudioExtraction.ExtractionError>>()
            let out = dir.appendingPathComponent("out-\(UUID().uuidString).\(target.ext)")
            Task { box.value = await AVAudioExtractor.extract(input, to: out, target: target, timeout: timeout); sem.signal() }
            sem.wait()
            return box.value!
        }
        /// (format id, rate, channels, seconds, zero-crossing frequency)
        func probe(_ url: URL) -> (UInt32, Double, UInt32, Double, Double)? {
            guard let f = try? AVAudioFile(forReading: url) else { return nil }
            let d = f.fileFormat.streamDescription.pointee
            let n = AVAudioFrameCount(f.length)
            guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: n), (try? f.read(into: buf)) != nil,
                  let ch = buf.floatChannelData?[0] else { return nil }
            var crossings = 0
            for i in 1..<Int(buf.frameLength) where (ch[i - 1] < 0) != (ch[i] < 0) { crossings += 1 }
            let secs = Double(f.length) / f.fileFormat.sampleRate
            return (d.mFormatID, d.mSampleRate, d.mChannelsPerFrame, secs, Double(crossings) / 2 / secs)
        }
        var rows: [String] = []
        var ok = true
        for (input, target) in [(caf, MediaAudioExtraction.Target.wav), (mp4, .wav), (caf, .m4a), (mp4, .m4a)] {
            guard case .success(let out) = run(input, target), let p = probe(out) else { ok = false; rows.append("\(input.lastPathComponent)→\(target.ext): failed"); continue }
            let want: UInt32 = target == .wav ? kAudioFormatLinearPCM : kAudioFormatMPEG4AAC
            let good = p.0 == want && p.1 == 16_000 && p.2 == 1 && abs(p.3 - 1.0) <= 0.03 && abs(p.4 - 440) <= 5
            if !good { ok = false }
            rows.append("\(input.lastPathComponent)→\(target.ext): \(p)")
        }
        check("TM15", "AVFoundation: CAF and MP4 (AAC) audio become 16 kHz mono WAV or AAC .m4a, 1.00 s ± 30 ms, still a 440 Hz tone",
              ok, rows.joined(separator: "; "))
        let notMedia = dir.appendingPathComponent("broken.mov")
        try Data("not a movie".utf8).write(to: notMedia)
        var errOK = false
        if case .failure(let e) = run(notMedia, .wav) { errOK = e.fields["error"]?.contains("AVFoundation could not extract") == true && e.fields["extractor"] == "AVFoundation" }
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("out-") }.count
        check("TM16", "AVFoundation: a file it cannot read is an error naming the extractor, with no partial output left", errOK && leftovers == 4, "\(leftovers)")
        var timedOut = false
        if case .failure(let e) = run(caf, .wav, timeout: 0) { timedOut = e.fields["error"]?.contains("did not finish") == true }
        check("TM17", "AVFoundation: an extraction past its deadline stops and reports it", timedOut)
        // The deadline is enforced on the helper process (round 2): a stall at any stage, inside AVFoundation or not, ends there.
        defer { unsetenv("BRIGLIA_PACK_TEST_AV_STALL") }
        var stallRows: [String] = []
        var allOK = true
        for stage in ["load", "read", "append", "finish"] {
            setenv("BRIGLIA_PACK_TEST_AV_STALL", "\(stage):8", 1)
            let t0 = Date()
            let r = run(caf, .m4a, timeout: 1)
            let secs = Date().timeIntervalSince(t0)
            var late = false
            if case .failure(let e) = r { late = e.fields["error"]?.contains("did not finish within 1 s") == true }
            if !late || secs > 3 { allOK = false }
            stallRows.append("\(stage): late \(late) \(String(format: "%.1f", secs)) s")
        }
        unsetenv("BRIGLIA_PACK_TEST_AV_STALL")
        let after = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("out-") }.count
        check("TM39", "AVFoundation: a stall at loading, reading, appending or finalising ends at the deadline (the helper's group is stopped), no output left",
              allOK && after == 4, stallRows.joined(separator: "; ") + " outputs \(after)")
    }
    #endif

    // MARK: transcription through a ready ffmpeg pack (the owner's own table)

    private func runM3ExtractPack() throws {
        #if os(macOS)
        let log = group.appendingPathComponent("ffmpeg.log").path
        let tool = "#!/bin/sh\n{ echo \"FC=$FONTCONFIG_FILE\"; for a in \"$@\"; do echo \"ARG=$a\"; done; } > '\(log)'\nfor a in \"$@\"; do out=\"$a\"; done\necho audio > \"$out\"\n"
        let fonts = scriptPin("fonts", cmd: "fc-none", script: "#!/bin/sh\n")
        let ff = scriptPin("ffmpeg", cmd: "ffmpeg", script: tool, env: ["FONTCONFIG_FILE": "{gen:fonts}/fonts.conf"], deps: ["fonts"])
        use([fonts, ff])
        let gf = try installScript(fonts, cmd: "fc-none", script: "#!/bin/sh\n")
        try installScript(ff, cmd: "ffmpeg", script: tool)
        let owner = try testOwner()
        let input = group.appendingPathComponent("clip.mkv")
        try Data("x".utf8).write(to: input)
        let sem = DispatchSemaphore(value: 0)
        let box = PacksStatusBox2<Result<URL, MediaAudioExtraction.ExtractionError>>()
        Task { box.value = await MediaAudioExtraction.extract(input, target: .m4a, owner: owner); sem.signal() }
        sem.wait()
        let lines = (try? String(contentsOfFile: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        var outPath = ""
        if case .success(let u) = box.value! { outPath = u.path }
        let fontsDir = PackStorePaths.genDir(gf.pin, gf.generation).path
        let fcOK = lines.first == "FC=\(fontsDir)/fonts.conf" || lines.first == "FC=\(PackStore.realPath(fontsDir) ?? "?")/fonts.conf"
        let args = lines.dropFirst().map { String($0.dropFirst(4)) }
        check("TM18", "transcription (macOS): a ready ffmpeg pack extracts the audio under its admission, with the fonts pack's fonts.conf and the pinned arguments",
              !outPath.isEmpty && fcOK && args == MediaAudioExtraction.ffmpegArgs(input: input.path, output: outPath, target: .m4a)
              && owner.jobsStarted == 0, "\(lines) \(outPath)")
        if !outPath.isEmpty { try? FileManager.default.removeItem(atPath: outPath) }
        #else
        let r = MediaAudioExtraction.route(ext: "mkv", platform: PacksFixture.platform, packReady: false, packState: nil,
                                           systemFFmpeg: PlatformBinary.find("ffmpeg"), linuxInstallLine: LinuxPackageMap.installLine(tools: ["ffmpeg"]))
        let ok: Bool
        if let f = PlatformBinary.find("ffmpeg") { ok = r == .system(f) } else { if case .report = r { ok = true } else { ok = false } }
        check("TM18", "transcription (Linux): this host's ffmpeg is used when present, otherwise a report", ok, "\(r)")
        #endif
    }

    // MARK: git checkpoints never run Apple's placeholder

    private func runM3Git() throws {
        let saved = GitCheckpointTracker.cltProbe
        defer { GitCheckpointTracker.cltProbe = saved; GitCheckpointTracker.resetSkippedNote() }
        GitCheckpointTracker.resetSkippedNote()
        let repo = group.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #if os(macOS)
        var touched: [String] = []
        GitCheckpointTracker.cltProbe = PackCLT.Probe(developerDir: nil, readLink: { touched.append($0); return nil },
                                                      isRegularExecutable: { touched.append($0); return false })
        let snap = GitCheckpointTracker.createSnapshot(repoRoot: repo.path)
        let first = GitCheckpointTracker.checkpointsSkippedAt
        let block = GitCheckpointTracker().checkpointIfNeeded(toolName: "write_file",
                                                               argumentsJSON: "{\"path\":\"\(repo.path)/a.txt\",\"content\":\"x\"}")
        usleep(10_000)
        _ = GitCheckpointTracker.runGit(["rev-parse", "HEAD"], in: repo.path)
        check("TM19", "git checkpoints (no developer tools): skipped without running anything (never /usr/bin/git), noted once",
              snap == nil && block == nil && first != nil && GitCheckpointTracker.checkpointsSkippedAt == first
              && !touched.contains { $0.hasPrefix("/usr/bin/") }, "\(touched)")
        let lines = GitCheckpointTracker.statusLines()
        check("TM20", "git checkpoints (no developer tools): /status carries one line saying so and that nothing was opened",
              lines.count == 1 && lines[0].contains("Command Line Tools are not installed") && lines[0].contains("nothing was opened"), "\(lines)")
        // A developer directory: its own git runs directly.
        let dev = group.appendingPathComponent("Dev", isDirectory: true)
        let git = dev.appendingPathComponent("usr/bin/git")
        try FileManager.default.createDirectory(at: git.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho fake-git \"$1\"\n".utf8).write(to: git)
        chmod(git.path, 0o755)
        GitCheckpointTracker.cltProbe = PackCLT.Probe(developerDir: dev.path, readLink: { _ in nil },
                                                      isRegularExecutable: { FileManager.default.isExecutableFile(atPath: $0) })
        let out = GitCheckpointTracker.runGit(["rev-parse"], in: repo.path)
        check("TM21", "git checkpoints (developer tools present): the validated git of the active developer directory runs, and /status says nothing",
              GitCheckpointTracker.gitExecutable() == git.path && out == "fake-git rev-parse" && GitCheckpointTracker.statusLines().isEmpty,
              "\(String(describing: GitCheckpointTracker.gitExecutable())) \(String(describing: out))")
        #else
        check("TM19", "git checkpoints (Linux): /usr/bin/git, never a skip note",
              GitCheckpointTracker.gitExecutable() == "/usr/bin/git" && GitCheckpointTracker.statusLines().isEmpty)
        #endif
    }

    // MARK: Linux Layer 1 (pure; every platform)

    private func runM3LinuxLayerOne() throws {
        let M = LinuxPackageMap.self
        check("TM22", "Layer 1: poppler, ImageMagick, ffmpeg, zip, unzip and xz; xz is xz-utils on apt",
              M.layerOne == ["poppler", "imagemagick", "ffmpeg", "zip", "unzip", "xz"]
              && M.package("xz", manager: "apt-get") == "xz-utils" && M.package("xz", manager: "dnf") == "xz" && M.package("xz", manager: "pacman") == "xz"
              && M.package("zip", manager: "apt-get") == "zip" && M.package("unzip", manager: "pacman") == "unzip")
        func finder(_ have: Set<String>) -> (String) -> String? { { have.contains($0) ? "/usr/bin/\($0)" : nil } }
        let all: Set<String> = ["pdftoppm", "pdftotext", "pdfinfo", "magick", "ffmpeg", "ffprobe", "zip", "unzip", "xz"]
        let a = M.missingLayerOne(find: finder(all))
        let b = M.missingLayerOne(find: finder(all.subtracting(["magick"]).union(["convert"])))
        let c = M.missingLayerOne(find: finder(all.subtracting(["magick", "ffprobe", "xz", "pdfinfo"])))
        check("TM23", "Layer 1: found by the programs (ImageMagick as magick or convert; ffmpeg needs ffprobe too; poppler all three)",
              a.isEmpty && b.isEmpty && c == ["poppler", "imagemagick", "ffmpeg", "xz"], "\(a) \(b) \(c)")
        let apt = M.installLine(tools: ["ffmpeg", "ffprobe"], manager: "apt-get")
        let dnf = M.installLine(tools: ["ffmpeg", "xz"], manager: "dnf")
        let pac = M.installLine(tools: ["pdftoppm", "convert"], manager: "pacman")
        check("TM24", "Layer 1: the exact install line per manager (one package for ffmpeg and ffprobe)",
              apt == "sudo apt-get install -y ffmpeg" && dnf == "sudo dnf install -y ffmpeg-free xz"
              && pac == "sudo pacman -S --noconfirm --needed poppler imagemagick" && M.installLine(tools: ["ffmpeg"], manager: nil) == nil,
              "\(String(describing: apt)) \(String(describing: dnf)) \(String(describing: pac))")
        let rep = PackFailureReport.distroMissing("ffmpeg", tools: ["ffmpeg", "ffprobe"], manager: "apt-get")
        let none = PackFailureReport.distroMissing("ffmpeg", tools: ["ffmpeg"], manager: nil)
        check("TM25", "Layer 1: a missing distribution tool's report carries the exact command for the user",
              rep.cause == .missing_system_tool && rep.userMustAct && rep.userAction?.contains("`sudo apt-get install -y ffmpeg`") == true
              && none.userAction?.contains("package manager") == true, "\(String(describing: rep.userAction))")
        // The one sudo step from the status (pure, every platform; the menu's end-to-end case is in the menu suite).
        var st = ToolchainService.DesktopStatus(doctorRan: true, missing: ["pdftoppm"], libreOffice: true, mandatoryMissing: ["pdftoppm"])
        st.layerOneMissing = ["imagemagick", "zip", "xz"]
        let jobs = QuickSetupEnvironment.linuxSystemJobs(st, manager: "apt-get", managerPath: "/usr/bin/apt-get", sudo: "/usr/bin/sudo", venv: nil)
        check("TM26", "Layer 1 (Linux setup): ImageMagick, zip and xz the doctor never reported join poppler in the one sudo step",
              jobs.last?.command == ["/usr/bin/sudo", "/usr/bin/apt-get", "install", "-y", "imagemagick", "zip", "xz-utils", "poppler-utils"]
              && jobs.last?.mode == .terminalHandoff, "\(jobs.map(\.command))")
        var full = ToolchainService.DesktopStatus(doctorRan: true, missing: [], libreOffice: true, mandatoryMissing: [])
        let completeBefore = full.complete
        full.layerOneMissing = ["zip"]
        let layerOpen = full.complete
        full.layerOneMissing = []; full.packsMissing = ["ffmpeg"]
        check("TM34", "setup status: Layer 1 or a Briglia pack still missing keeps the tools step open and is listed",
              completeBefore && !layerOpen && !full.complete && full.allMissing == ["ffmpeg"])
        // An archive tool missing while a pack installs (round 1, R5): this manager's line, and installing that pack again.
        try withServer { s in
            use([try toolPin("needs-tar", server: s)])
            let r = try install("needs-tar", env: ["BRIGLIA_PACK_TEST_MISSING_TOOL": "tar,unzip,ditto,gzip"])
            let rep = r.report
            #if os(Linux)
            let manager = LinuxPackageMap.detectManager()
            let lineOK = manager == nil ? rep?.userAction?.contains("package manager") == true
                : rep?.userAction?.contains("`sudo \(manager!) ") == true && rep?.userAction?.contains("tar") == true
            let actionOK = lineOK && rep?.userAction?.contains("briglia-toolchain install needs-tar") == true
                && rep?.nextActions == ["briglia-toolchain install needs-tar"] && rep?.userMustAct == true
                && PackRecipeFailure.missingToolAction("xz", pack: "fonts", manager: "dnf")?.contains("`sudo dnf install -y xz`") == true
                && PackRecipeFailure.missingToolAction("xz", pack: "fonts", manager: "apt-get")?.contains("`sudo apt-get install -y xz-utils`") == true
            #else
            let actionOK = rep?.userAction == nil && rep?.nextActions == ["briglia-toolchain status needs-tar"]
                && PackRecipeFailure.missingToolAction("xz", pack: "fonts", manager: "dnf") == nil
            #endif
            check("TM36", "a missing archive tool: Linux reports this computer's install line and `briglia-toolchain install <pack>` (never an apt line on dnf/pacman)",
                  r.outcome == .failed && rep?.cause == .missing_system_tool && actionOK, outcome(r) + " \(String(describing: rep?.userAction)) \(rep?.nextActions ?? [])")
        }
    }

    // MARK: setup and start-up: Layer 1 and the setup layer from packs

    private func runM3Setup() throws {
        #if os(macOS)
        let jobs = QuickSetupEnvironment.setupPackJobs(["ffmpeg", "ripgrep"])
        check("TM27", "setup (macOS): each missing setup-layer pack is one detached `briglia toolchain install <pack>` (no Homebrew, no password)",
              jobs.map { Array($0.command.suffix(3)) } == [["toolchain", "install", "ffmpeg"], ["toolchain", "install", "ripgrep"]]
              && jobs.allSatisfy { $0.mode == .detached }, "\(jobs.map(\.command))")
        let real = ToolchainService.setupPacksMissing()
        check("TM28", "setup (macOS): on an empty store ffmpeg and ripgrep are missing; fonts comes with ffmpeg and python has its own job",
              Set(real) == ["ffmpeg", "ripgrep"], "\(real)")
        let savedApplies = QuickSetupEnvironment.packApplies, savedPy = QuickSetupEnvironment.packPythonApplies
        QuickSetupEnvironment.packPythonApplies = { false }
        defer { QuickSetupEnvironment.packApplies = savedApplies; QuickSetupEnvironment.packPythonApplies = savedPy }
        var status = ToolchainService.DesktopStatus(doctorRan: true, missing: ["ffmpeg"], libreOffice: true, mandatoryMissing: ["ffmpeg"])
        status.packsMissing = ["ffmpeg"]
        let withPack = QuickSetupEnvironment.defaultToolchainJobs(status).map(\.label)
        QuickSetupEnvironment.packApplies = { _ in false }
        status.packsMissing = []
        let withoutPack = QuickSetupEnvironment.defaultToolchainJobs(status).map(\.label)
        let brew = ToolchainService.brewPath() != nil
        check("TM29", "setup (macOS): Briglia's ffmpeg pack is installed instead of `brew install ffmpeg` where the pack exists",
              withPack.first == "briglia toolchain install ffmpeg" && !withPack.contains("brew install ffmpeg")
              && (!brew || withoutPack.contains("brew install ffmpeg")), "\(withPack) \(withoutPack)")
        // The full wizard and the menu's per-entry install (round 1, R2): ffmpeg/ffprobe go to the pack, never Homebrew.
        let savedInstaller = ToolchainService.packInstaller
        let asked = PacksStatusBox2<[String]>(); asked.value = []
        ToolchainService.packInstaller = { pack in asked.value?.append(pack); return 0 }
        defer { ToolchainService.packInstaller = savedInstaller }
        let sem = DispatchSemaphore(value: 0)
        let res = PacksStatusBox2<[String?]>()
        Task {
            var r: [String?] = []
            for name in ["ffprobe", "ffmpeg"] {
                r.append(await ToolchainService.install(.init(name: name, kind: "binary", install: "brew install ffmpeg", impact: ""), pipBreakSystemPackages: false))
            }
            res.value = r; sem.signal()
        }
        sem.wait()
        check("TM35", "setup (macOS): a doctor entry for ffmpeg or ffprobe installs Briglia's ffmpeg pack (never Homebrew's)",
              asked.value == ["ffmpeg", "ffmpeg"] && res.value?.allSatisfy { $0 == nil } == true
              // pandoc has its own pack on macOS since toolchain M5b (§32.7).
              && ToolchainService.privatePack(for: "pandoc") == "pandoc", "\(String(describing: asked.value)) \(String(describing: res.value))")
        #else
        check("TM27", "setup (macOS): macOS only", true)
        #endif
        // Start-up convergence covers Layer 1 (`infra`) as well as the setup layer.
        try withServer { s in
            var infra = try toolPin("lone", server: s)
            infra.layer = "infra"
            var setup = try toolPin("side", server: s)
            setup.layer = "setup"
            var later = try toolPin("later", server: s)
            later.layer = "onDemand"
            use([infra, setup, later])
            let owner = try testOwner()
            let marked = PythonPack.markSetupLayerWanted()
            let started = PackOwnerStartup.convergeSetupLayer(owner: owner, environment: ["BRIGLIA_RUNTIME_STARTUP_PACKS": "1"])
            _ = owner.waitForJob("lone", timeout: 60); _ = owner.waitForJob("side", timeout: 60)
            check("TM30", "start-up: Layer 1 (infra) packs converge with the setup layer; on-demand packs do not",
                  (marked || !PythonPack.applies()) && (!marked || Set(started) == ["lone", "side"]), "\(marked) \(started)")
        }
    }

    // MARK: selftest children never outlive their parent

    private func runM3SelftestChild() throws {
        check("TM31", "selftest child: its exit status, or 128 + the signal that ended it",
              SelftestChild.run("/bin/sh", ["-c", "exit 7"], env: [:]) == 7 && SelftestChild.run("/bin/sh", ["-c", "kill -9 $$"], env: [:]) == 137)
        let pidFile = group.appendingPathComponent("child.pid").path
        func scenario(_ sig: Int32, mode: String = "plain") throws -> (parentStatus: Int32, childGone: Bool, groupLeader: Bool, childPid: pid_t, descGroup: pid_t) {
            unlink(pidFile)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: selfPath)
            p.arguments = ["__packs-selftest", "--op", "m3-parent", "--pack", "\(mode):\(pidFile)"]
            var env = try childEnv()
            env.removeValue(forKey: SelftestChild.parentKey)
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            var pid: pid_t = 0
            _ = waitFor(15) {
                pid = Int32((try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
                return pid > 0
            }
            let leader = pid > 0 && getpgid(pid) == pid
            var descGroup: pid_t = -1
            if mode == "trap" || mode == "exit" {
                _ = waitFor(5) { FileManager.default.fileExists(atPath: pidFile + ".desc") }
                if let d = Int32((try? String(contentsOfFile: pidFile + ".desc", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") {
                    descGroup = getpgid(d)
                }
            }
            kill(p.processIdentifier, sig)
            if mode == "exit" {
                // Only once the parent is really gone (a zombie counts): the guarantee is for a child that ends
                // after its parent died. (Linux: never waitUntilExit first; the descendant holds an inherited
                // descriptor Foundation watches, so that wait would only end once the group is stopped.)
                _ = waitFor(5) { Self.goneOrZombie(p.processIdentifier) }
                FileManager.default.createFile(atPath: pidFile + ".go", contents: Data())
            }
            p.waitUntilExit()
            let gone = pid > 0 && waitFor(8) { Self.goneOrZombie(pid) }
            if !gone && pid > 0 { kill(pid, SIGKILL) }
            return (p.terminationStatus, gone, leader, pid, descGroup)
        }
        let killed = try scenario(SIGKILL)
        check("TM32", "selftest child: it leads its own process group and stops itself once its parent is SIGKILLed",
              killed.childGone && killed.groupLeader, "\(killed)")
        // The child does not watch its parent here, so only the parent's forwarding can stop it (gate: P226).
        let termed = try scenario(SIGTERM, mode: "nowatch")
        check("TM33", "selftest child: a SIGTERM to the parent stops the child's group itself; the parent then exits 143",
              termed.childGone && termed.parentStatus == 143, "\(termed)")
        let late = try scenario(SIGKILL, mode: "late")
        check("TM37", "selftest child: a parent that dies before the child starts watching still stops the child",
              late.childGone, "\(late)")
        unlink(pidFile + ".desc")
        let trap = try scenario(SIGKILL, mode: "trap")
        let desc = Int32((try? String(contentsOfFile: pidFile + ".desc", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        let sameGroup = desc > 0 && trap.descGroup == trap.childPid
        let descGone = desc > 0 && waitFor(8) { Self.goneOrZombie(desc) }
        if !descGone && desc > 0 { kill(desc, SIGKILL) }
        check("TM38", "selftest child: a same-group descendant that ignores TERM is stopped too (the group gets one KILL)",
              trap.childGone && descGone && sameGroup, "\(trap) desc \(desc) same group \(sameGroup) gone \(descGone)")
        unlink(pidFile + ".desc"); unlink(pidFile + ".go")
        let ended = try scenario(SIGKILL, mode: "exit")
        let desc2 = Int32((try? String(contentsOfFile: pidFile + ".desc", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        let desc2Gone = desc2 > 0 && waitFor(8) { Self.goneOrZombie(desc2) }
        if !desc2Gone && desc2 > 0 { kill(desc2, SIGKILL) }
        check("TM40", "selftest child: a child that ends normally right after its parent died still stops its group's descendants",
              ended.childGone && desc2Gone && ended.descGroup == ended.childPid, "\(ended) desc \(desc2) gone \(desc2Gone)")
    }
}

extension PacksHarness {
    /// Gone, or a zombie nobody reaped yet (a container's PID 1 may not reap).
    static func goneOrZombie(_ pid: pid_t) -> Bool {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        #if os(Linux)
        if let st = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
           let close = st.lastIndex(of: ")"), st.index(close, offsetBy: 2) < st.endIndex {
            return st[st.index(close, offsetBy: 2)] == "Z"
        }
        #endif
        return false
    }
}

/// A result box crossing a Task boundary in these tests.
final class PacksStatusBox2<T>: @unchecked Sendable { var value: T? }

extension PacksSelftestOps {
    /// `--op m3-parent --pack <mode>:<pidfile>`: runs `m3-child` (mode
    /// `plain`, `late` or `trap`) through SelftestChild.
    static func m3Parent(_ arg: String) -> Never {
        let me = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).path
        exit(SelftestChild.run(me, ["__packs-selftest", "--op", "m3-child", "--pack", arg], env: ProcessInfo.processInfo.environment))
    }

    /// `--op m3-child --pack <mode>:<pidfile>`: records its pid, watches its
    /// parent (mode `late`: only 2 s later, after the parent may be gone;
    /// mode `trap`: also starts a same-group descendant that ignores TERM,
    /// whose pid goes to `<pidfile>.desc`), then waits.
    static func m3Child(_ arg: String) -> Never {
        let mode = arg.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "plain"
        let pidFile = String(arg.dropFirst(mode.count + 1))
        if mode == "late" {
            try? Data("\(getpid())\n".utf8).write(to: URL(fileURLWithPath: pidFile))
            usleep(2_000_000)
            SelftestChild.watchParent()
        } else {
            if mode == "nowatch" { unsetenv(SelftestChild.parentKey) } else { SelftestChild.watchParent() }
            if mode == "trap" || mode == "exit" {
                // posix_spawn without a process-group attribute: the descendant
                // stays in this child's group (Foundation's Process would move it).
                var pid: pid_t = 0
                let words: [String] = ["/bin/sh", "-c", "trap '' TERM; echo $$ > '\(pidFile).desc'; while :; do sleep 1; done"]
                let envWords: [String] = ["PATH=/usr/bin:/bin"]
                let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
                let envp: [UnsafeMutablePointer<CChar>?] = envWords.map { strdup($0) } + [nil]
                _ = posix_spawn(&pid, "/bin/sh", nil, nil, argv, envp)
                for _ in 0..<50 where !FileManager.default.fileExists(atPath: pidFile + ".desc") { usleep(100_000) }
            }
            try? Data("\(getpid())\n".utf8).write(to: URL(fileURLWithPath: pidFile))
            if mode == "exit" {
                // Ends normally as soon as told (round 2: an ordinary exit right after the parent died).
                for _ in 0..<600 where !FileManager.default.fileExists(atPath: pidFile + ".go") { usleep(10_000) }
                exit(0)
            }
        }
        for _ in 0..<600 { usleep(100_000) }
        exit(0)
    }
}
