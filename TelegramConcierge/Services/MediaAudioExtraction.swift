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
/// One deadline bounds everything from the track loading to the writer's
/// finalisation; a stage still running when it passes is abandoned (cancelled
/// where AVFoundation can cancel) and the partial output removed.
enum AVAudioExtractor {
    /// Development builds only: a stage stalls ("load", "finish": async;
    /// "read": on the reading queue) so the deadline can be tested (§11.2).
    nonisolated(unsafe) static var testStall: (@Sendable (String) async -> Void)?
    nonisolated(unsafe) static var testStallSync: (@Sendable (String) -> Void)?
    static func stall(_ stage: String) async { if PackSeams.isDev, let f = testStall { await f(stage) } }
    static func stallSync(_ stage: String) { if PackSeams.isDev, let f = testStallSync { f(stage) } }

    static func extract(_ input: URL, to output: URL, target: MediaAudioExtraction.Target, timeout: Double) async
        -> Result<URL, MediaAudioExtraction.ExtractionError> {
        let deadline = Date().addingTimeInterval(timeout)
        func fail(_ why: String) -> Result<URL, MediaAudioExtraction.ExtractionError> {
            try? FileManager.default.removeItem(at: output)
            return .failure(.init(fields: ["error": "AVFoundation could not extract an audio track from \(input.lastPathComponent): \(why)",
                                           "extractor": "AVFoundation"]))
        }
        let late = "it did not finish within \(Int(timeout)) s"
        let asset = AVURLAsset(url: input)
        let box = SendableBox(asset)
        guard let loaded = await race(until: deadline, { () -> Result<[AVAssetTrack], Error> in
            await stall("load")
            do { return .success(try await box.value.loadTracks(withMediaType: .audio)) } catch { return .failure(error) }
        }) else {
            asset.cancelLoading()
            return fail(late)
        }
        let tracks: [AVAssetTrack]
        switch loaded {
        case .success(let t): tracks = t
        case .failure(let e): return fail(e.localizedDescription)
        }
        guard let track = tracks.first else { return fail("the file has no audio track") }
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
        } catch { return fail(error.localizedDescription) }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: pcm)
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return fail("its audio cannot be decoded") }
        reader.add(out)
        let sink = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        sink.expectsMediaDataInRealTime = false
        guard writer.canAdd(sink) else { return fail("the output format cannot be written") }
        writer.add(sink)
        guard reader.startReading() else { return fail(reader.error?.localizedDescription ?? "reading did not start") }
        guard writer.startWriting() else { reader.cancelReading(); return fail(writer.error?.localizedDescription ?? "writing did not start") }
        writer.startSession(atSourceTime: .zero)
        let pump = Pump(reader: reader, output: out, sink: sink, deadline: deadline)
        guard await pump.run() else {
            writer.cancelWriting()
            return fail(reader.status == .failed ? (reader.error?.localizedDescription ?? "decoding failed") : late)
        }
        let w = SendableBox(writer)
        guard await race(until: deadline, { () -> Bool in
            await stall("finish")
            await w.value.finishWriting()
            return true
        }) != nil else {
            writer.cancelWriting()
            return fail(late)
        }
        guard writer.status == .completed, reader.status == .completed else {
            return fail(writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "the output was not completed")
        }
        return .success(output)
    }

    final class SendableBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

    /// `op`'s result, or nil once `deadline` passes first. `op` is not
    /// awaited after that (a stalled AVFoundation call cannot hold the
    /// extraction past its deadline).
    static func race<T>(until deadline: Date, _ op: @escaping @Sendable () async -> T) async -> T? {
        let once = Once<T?>()
        return await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
            once.set(c)
            Task { let v = await op(); once.resume(v) }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow)) { once.resume(nil) }
        }
    }

    final class Once<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var c: CheckedContinuation<T, Never>?
        private var done = false
        func set(_ c: CheckedContinuation<T, Never>) { lock.lock(); self.c = c; lock.unlock() }
        func resume(_ v: T) {
            lock.lock()
            guard !done, let c else { lock.unlock(); return }
            done = true
            lock.unlock()
            c.resume(returning: v)
        }
    }

    /// Moves sample buffers on a reading queue until the reader is done,
    /// fails, or the deadline passes; the deadline runs on another queue, so
    /// a read that blocks the reading queue cannot hold it back. true = every
    /// buffer appended.
    final class Pump: @unchecked Sendable {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let sink: AVAssetWriterInput
        let deadline: Date
        let queue = DispatchQueue(label: "briglia.av-audio-extract")
        private let lock = NSLock()
        private var resumed = false
        private var cont: CheckedContinuation<Bool, Never>?

        init(reader: AVAssetReader, output: AVAssetReaderTrackOutput, sink: AVAssetWriterInput, deadline: Date) {
            self.reader = reader; self.output = output; self.sink = sink; self.deadline = deadline
        }

        var isDone: Bool { lock.lock(); defer { lock.unlock() }; return resumed }

        func run() async -> Bool {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.lock(); cont = c; lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow)) { [self] in
                    finish(false, cancel: true)
                }
                sink.requestMediaDataWhenReady(on: queue) { [self] in
                    while sink.isReadyForMoreMediaData && !isDone {
                        AVAudioExtractor.stallSync("read")
                        if isDone { return }
                        if let b = output.copyNextSampleBuffer() {
                            if isDone { return }
                            if !sink.append(b) { finish(false, cancel: true); return }
                        } else {
                            finish(reader.status == .completed, cancel: reader.status != .completed)
                            return
                        }
                    }
                }
            }
        }

        private func finish(_ ok: Bool, cancel: Bool) {
            lock.lock()
            guard !resumed, let c = cont else { lock.unlock(); return }
            resumed = true
            lock.unlock()
            if cancel { reader.cancelReading() } else { sink.markAsFinished() }
            c.resume(returning: ok)
        }
    }
}
#endif
