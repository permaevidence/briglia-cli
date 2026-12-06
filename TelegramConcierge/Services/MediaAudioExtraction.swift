import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if os(macOS)
import AVFoundation
#endif

// MARK: - Audio extraction for `transcribe_media` (private toolchain plan §4.3, D6; M3)
//
// A file that is not plain audio gets its audio track extracted first:
// 16 kHz mono, AAC in .m4a for the cloud route, 16-bit PCM WAV for the local
// one. Where the program comes from:
// - macOS: Briglia's ffmpeg pack when it is ready (never Homebrew's, R5);
//   otherwise, for mp4/mov/m4v/caf, Apple's AVFoundation (always present);
//   otherwise a structured report (the pack is installing, or failed). A pack
//   that is not ready is asked for in the background.
// - Linux: the distribution's ffmpeg (Layer 1); missing → a report with the
//   exact install command.
// - Ubuntu Touch (no pack platform): ffmpeg wherever the system has it.

enum MediaAudioExtraction {
    enum Target: Equatable {
        /// AAC in .m4a (the OpenAI/OpenRouter upload).
        case m4a
        /// 16-bit PCM WAV (the local engine).
        case wav
        var ext: String { self == .m4a ? "m4a" : "wav" }
    }

    /// What extracts the audio, decided from local facts only.
    enum Route: Equatable {
        /// The ffmpeg pack's member (macOS).
        case pack
        /// A system ffmpeg at this path (Linux, Ubuntu Touch).
        case system(String)
        /// Apple's AVFoundation (macOS, D6).
        case avFoundation
        /// Nothing can: this JSON object is the tool's error.
        case report([String: String])
    }

    /// AVFoundation covers these containers (plan §4.3 D6); others need ffmpeg.
    static let avFoundationExtensions: Set<String> = ["mp4", "mov", "m4v", "caf"]

    /// Seconds an extraction may take (as the earlier ffmpeg path).
    static let timeoutSeconds: Double = 600

    /// The AAC bitrate. Apple's encoder refuses 64 kbit/s for 16 kHz mono
    /// (AVFoundation error -11861, measured 2026-12-05); 48 kbit/s is its
    /// highest accepted rate there, so both programs use it for the same
    /// output.
    static let aacBitrate = 48_000

    /// ffmpeg's arguments for `input` → `output`.
    static func ffmpegArgs(input: String, output: String, target: Target) -> [String] {
        var a = ["-y", "-nostdin", "-v", "error", "-i", input, "-vn", "-ac", "1", "-ar", "16000"]
        if target == .m4a { a += ["-c:a", "aac", "-b:a", "\(aacBitrate / 1000)k"] } else { a += ["-c:a", "pcm_s16le"] }
        return a + [output]
    }

    /// The route for a file with extension `ext`. `packReady` is the ffmpeg
    /// pack's whole-closure readiness (macOS); `packState` says what the
    /// background request answered when it is not ready.
    static func route(ext: String, platform: PackPlatform?, packReady: Bool, packState: PackOwner.Answer?,
                      systemFFmpeg: String?, linuxInstallLine: String?) -> Route {
        let e = ext.lowercased()
        switch platform {
        case .macosArm64?:
            if packReady { return .pack }
            if avFoundationExtensions.contains(e) { return .avFoundation }
            return .report(notReadyReport(ext: e, state: packState))
        case .linuxX64?, .linuxArm64?:
            if let systemFFmpeg { return .system(systemFFmpeg) }
            var r = ["error": "'.\(e)' is not a plain audio file and ffmpeg is not installed on this computer, so its audio track cannot be extracted."]
            if let linuxInstallLine {
                r["user_action"] = "Install ffmpeg with \(linuxInstallLine) (it needs this computer's password), or provide an audio file."
            } else {
                r["user_action"] = "Install ffmpeg with this computer's package manager, or provide an audio file."
            }
            return .report(r)
        case nil:
            if let systemFFmpeg { return .system(systemFFmpeg) }
            return .report(["error": "'.\(e)' is not a plain audio file and ffmpeg is not installed, so its audio track cannot be extracted. Provide an audio file."])
        }
    }

    /// The tool error when only the ffmpeg pack could help (macOS, a
    /// container AVFoundation does not read).
    static func notReadyReport(ext: String, state: PackOwner.Answer?) -> [String: String] {
        var r = ["error": "'.\(ext)' needs Briglia's ffmpeg to extract its audio, and it is not ready yet."]
        if let state, state.state == .installing {
            r["status"] = "installing\(state.percent.map { " \($0) %" } ?? "")"
            r["next"] = "briglia-toolchain wait ffmpeg, then call transcribe_media again (or convert the file to .mp4/.mov/.m4a)"
        } else if let rep = state?.report {
            r["status"] = "failed: \(rep.cause.rawValue)"
            if let a = rep.userAction { r["user_action"] = a }
            r["next"] = rep.nextActions.first ?? "briglia-toolchain status ffmpeg"
            r["briglia_pack_failure"] = rep.json
        } else {
            r["status"] = state?.state.rawValue ?? "not installed"
            r["next"] = "briglia-toolchain status ffmpeg"
        }
        return r
    }

    /// Extracts `input`'s audio into a new temporary file; the caller deletes
    /// it. Returns the file, or the tool error object.
    static func extract(_ input: URL, target: Target, owner: PackOwner = .shared) async -> Result<URL, ExtractionError> {
        let platform = owner.table.platform
        var packReady = false
        var state: PackOwner.Answer?
        if platform == .macosArm64, owner.table.pin("ffmpeg") != nil {
            if case .ok = PackStore.resolveClosure("ffmpeg", table: owner.table) { packReady = true }
            if !packReady {
                // Lazy install (§5.3): asked for in the background while this
                // file goes through AVFoundation or is reported.
                state = owner.request("ffmpeg", pins: owner.table.digest, origin: .background)
            }
        }
        var system: String?
        var line: String?
        if platform != .macosArm64 {
            system = PlatformBinary.find("ffmpeg")
            if system == nil, platform != nil { line = LinuxPackageMap.installLine(tools: ["ffmpeg"]) }
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("transcribe-\(UUID().uuidString).\(target.ext)")
        switch route(ext: input.pathExtension, platform: platform, packReady: packReady, packState: state,
                     systemFFmpeg: system, linuxInstallLine: line) {
        case .report(let r):
            return .failure(ExtractionError(fields: r))
        case .system(let ffmpeg):
            return await runFFmpeg(ffmpeg, env: [:], input: input, output: output, target: target)
        case .pack:
            let lease: PackUseLease
            switch PackStore.admit("ffmpeg", table: owner.table) {
            case .admitted(let l): lease = l
            case .notReady, .failed:
                // Raced with a removal or a repair: AVFoundation where it can.
                #if os(macOS)
                if avFoundationExtensions.contains(input.pathExtension.lowercased()) {
                    return await AVAudioExtractor.extract(input, to: output, target: target, timeout: timeoutSeconds)
                }
                #endif
                return .failure(ExtractionError(fields: ["error": "Briglia's ffmpeg became unavailable while it was being started; call transcribe_media again."]))
            }
            defer { lease.release() }
            guard let dir = lease.paths["ffmpeg"], let platform,
                  let cmd = owner.table.pin("ffmpeg")?.platform(platform)?.commands.first(where: { $0.name == "ffmpeg" }) else {
                return .failure(ExtractionError(fields: ["error": "Briglia's ffmpeg pack has no ffmpeg command on this platform."]))
            }
            var env: [String: String] = [:]
            for (k, v) in cmd.env {
                var value = v
                for (p, d) in lease.paths { value = value.replacingOccurrences(of: "{gen:\(p)}", with: d) }
                env[k] = value
            }
            return await runFFmpeg(dir + "/" + cmd.member, env: env, input: input, output: output, target: target)
        case .avFoundation:
            #if os(macOS)
            return await AVAudioExtractor.extract(input, to: output, target: target, timeout: timeoutSeconds)
            #else
            return .failure(ExtractionError(fields: ["error": "AVFoundation is macOS only."]))
            #endif
        }
    }

    struct ExtractionError: Error, Equatable {
        var fields: [String: String]
    }

    static func runFFmpeg(_ exe: String, env extra: [String: String], input: URL, output: URL, target: Target) async -> Result<URL, ExtractionError> {
        var env = ProcessInfo.processInfo.environment
        for (k, v) in extra { env[k] = v }
        let args = ffmpegArgs(input: input.path, output: output.path, target: target)
        let r = await RuntimeProcess.run(exe, args, env: env, cwd: nil, timeout: Int(timeoutSeconds))
        guard r.status == 0, FileManager.default.fileExists(atPath: output.path) else {
            try? FileManager.default.removeItem(at: output)
            let detail = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(ExtractionError(fields: ["error": "ffmpeg could not extract an audio track from \(input.lastPathComponent)\(detail.isEmpty ? "" : ": \(detail.prefix(300))"). Does the file contain audio?"]))
        }
        return .success(output)
    }
}

#if os(macOS)
/// AVAssetReader → AVAssetWriter: the first audio track, decoded and resampled
/// to 16 kHz mono 16-bit PCM, then written as WAV or AAC .m4a (plan §4.3 D6).
///
/// The extraction runs in a helper process (`briglia __av-extract`), the
/// leader of its own process group, and the deadline is enforced from the
/// outside (round 2): AVFoundation forbids cancelling a reader or writer
/// while another thread is inside a read or an append, and its
/// `cancelWriting` blocks; stopping the helper's group needs neither. The
/// caller returns at most ≈ 5 s after the deadline (TERM, then KILL), and a
/// partial output is removed.
enum AVAudioExtractor {
    static func extract(_ input: URL, to output: URL, target: MediaAudioExtraction.Target, timeout: Double) async
        -> Result<URL, MediaAudioExtraction.ExtractionError> {
        func fail(_ why: String) -> Result<URL, MediaAudioExtraction.ExtractionError> {
            try? FileManager.default.removeItem(at: output)
            return .failure(.init(fields: ["error": "AVFoundation could not extract an audio track from \(input.lastPathComponent): \(why)",
                                           "extractor": "AVFoundation"]))
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("av-extract-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { return fail("no scratch folder: \(error.localizedDescription)") }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let r: GroupProcess.Result = await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                c.resume(returning: GroupProcess.run(PackInstaller.selfPath,
                                                     ["__av-extract", target == .m4a ? "m4a" : "wav", input.path, output.path],
                                                     env: ProcessInfo.processInfo.environment, cwd: scratch.path,
                                                     deadline: max(0, timeout), outputDir: scratch))
            }
        }
        switch r.end {
        case .exited(0) where FileManager.default.fileExists(atPath: output.path):
            return .success(output)
        case .timedOut:
            return fail("it did not finish within \(Int(timeout)) s")
        case .cancelled:
            return fail("it was cancelled")
        case .exited:
            let why = String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n").last.map(String.init)
            return fail(why ?? "the helper failed")
        case .signaled(let sig):
            return fail("the helper ended with signal \(sig)")
        case .notStarted(let why), .refused(let why):
            return fail("the helper did not start: \(why)")
        }
    }

    /// `briglia __av-extract <m4a|wav> <input> <output>`: the helper. Exit 0
    /// with the output written, else 1 with the reason on stderr.
    static func helperMain(_ args: [String]) async -> Never {
        signal(SIGPIPE, SIG_IGN)
        guard args.count == 3, ["m4a", "wav"].contains(args[0]) else {
            FileHandle.standardError.write(Data("usage: __av-extract <m4a|wav> <input> <output>\n".utf8)); exit(64)
        }
        if let why = await extractHere(URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[2]), target: args[0] == "m4a" ? .m4a : .wav) {
            try? FileManager.default.removeItem(atPath: args[2])
            FileHandle.standardError.write(Data((why + "\n").utf8)); exit(1)
        }
        exit(0)
    }

    /// Development builds only (§11.2): `BRIGLIA_PACK_TEST_AV_STALL=<stage>:<seconds>`
    /// makes the helper stall at `load`, `read`, `append` or `finish`.
    static func stall(_ stage: String) {
        guard let v = PackSeams.env("BRIGLIA_PACK_TEST_AV_STALL"), let colon = v.firstIndex(of: ":"),
              v[..<colon] == stage, let secs = Double(v[v.index(after: colon)...]) else { return }
        usleep(UInt32(min(secs, 120) * 1_000_000))
    }

    final class Flag: @unchecked Sendable { var done = false }

    /// The extraction itself, in the helper; it is never cancelled. nil = done.
    static func extractHere(_ input: URL, to output: URL, target: MediaAudioExtraction.Target) async -> String? {
        let asset = AVURLAsset(url: input)
        stall("load")
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .audio) } catch { return error.localizedDescription }
        guard let track = tracks.first else { return "the file has no audio track" }
        let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                                  AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                                  AVLinearPCMIsNonInterleaved: false]
        let settings: [String: Any] = target == .m4a
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
               AVEncoderBitRateKey: MediaAudioExtraction.aacBitrate]
            : pcm
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: output, fileType: target == .m4a ? .m4a : .wav)
        } catch { return error.localizedDescription }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: pcm)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return "its audio cannot be decoded" }
        reader.add(out)
        let sink = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        sink.expectsMediaDataInRealTime = false
        guard writer.canAdd(sink) else { return "the output format cannot be written" }
        writer.add(sink)
        guard reader.startReading() else { return reader.error?.localizedDescription ?? "reading did not start" }
        guard writer.startWriting() else { return writer.error?.localizedDescription ?? "writing did not start" }
        writer.startSession(atSourceTime: .zero)
        let queue = DispatchQueue(label: "briglia.av-audio-extract")
        let appended: Bool = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let flag = Flag()
            sink.requestMediaDataWhenReady(on: queue) {
                while sink.isReadyForMoreMediaData && !flag.done {
                    stall("read")
                    guard let b = out.copyNextSampleBuffer() else {
                        flag.done = true
                        sink.markAsFinished()
                        c.resume(returning: reader.status == .completed)
                        return
                    }
                    stall("append")
                    if !sink.append(b) { flag.done = true; c.resume(returning: false); return }
                }
            }
        }
        guard appended else {
            return reader.status == .failed ? (reader.error?.localizedDescription ?? "decoding failed")
                                            : (writer.error?.localizedDescription ?? "writing failed")
        }
        stall("finish")
        await writer.finishWriting()
        guard writer.status == .completed else { return writer.error?.localizedDescription ?? "the output was not completed" }
        return nil
    }
}
#endif
