import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Disk images (plan §4.6 "dmg", §25.3 item 9)
//
// `hdiutil attach` hands the image to `diskimages-helper`, which runs in its
// own session and can outlive the recorded worker group, so "group gone and
// no mount listed" does not prove an interrupted attach cannot still
// complete. Hence a durable attach state, written BEFORE attach starts:
//   tmp/<attempt>/attach.json = {state: attaching, image, mountpoint}
//   → attached (with the device) → detached (after a confirmed detach),
//   or attach_failed (hdiutil itself exited with an error and nothing is
//   listed).
// Recovery (under the pin's install lock) never signals a helper, finds the
// attempt's mount only by its known mountpoint or by the attempt's own image
// path, detaches only such a device, and confirms with a fresh listing.
// An `attaching`/`attached` state is resolved only by a changed boot id or
// by Briglia detaching the (now visible) mount itself; group extinction, an
// empty listing and an empty `lsof` are supporting evidence only.

struct PackAttachState: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case attaching, attached, detached, attachFailed = "attach_failed" }
    var state: State
    var image: String
    var mountpoint: String
    var device: String?
    var bootId: String?
    var at: Date
}

struct PackMountEntry: Equatable {
    var imagePath: String
    var devices: [String]
    var mountpoints: [String]
    /// The whole-disk node (`/dev/diskN`), what `hdiutil detach` is given.
    var wholeDisk: String? {
        devices.filter { $0.hasPrefix("/dev/disk") }.min { $0.count < $1.count }
    }
}

enum PackDiskImage {
    static func stateURL(_ tmp: URL) -> URL { tmp.appendingPathComponent("attach.json") }
    static func mountURL(_ tmp: URL) -> URL { tmp.appendingPathComponent("mount", isDirectory: true) }

    static func readState(_ tmp: URL) throws -> PackAttachState? {
        try PackFS.readJSON(PackAttachState.self, stateURL(tmp))
    }

    static func writeState(_ s: PackAttachState, _ tmp: URL) throws {
        try PackFS.writeJSON(s, stateURL(tmp))
    }

    // MARK: Listing (`hdiutil info -plist`)

    /// Selftest seam (development builds): a substitute listing.
    nonisolated(unsafe) static var listingOverride: (() -> [PackMountEntry]?)?

    /// Every attached image; nil when hdiutil cannot be asked.
    static func listing() -> [PackMountEntry]? {
        if PackSeams.isDev, let o = listingOverride { return o() }
        #if os(macOS)
        guard let hdiutil = PackTool.hdiutil.path else { return nil }
        guard let out = PackQuery.run(hdiutil, ["info", "-plist"], timeout: 30), out.status == 0 else { return nil }
        return parseInfo(out.stdout)
        #else
        return []
        #endif
    }

    static func parseInfo(_ data: Data) -> [PackMountEntry]? {
        #if os(macOS)
        guard let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { return nil }
        let images = root["images"] as? [[String: Any]] ?? []
        return images.map { img in
            let ents = img["system-entities"] as? [[String: Any]] ?? []
            return PackMountEntry(imagePath: img["image-path"] as? String ?? "",
                                  devices: ents.compactMap { $0["dev-entry"] as? String },
                                  mountpoints: ents.compactMap { $0["mount-point"] as? String })
        }
        #else
        return []
        #endif
    }

    /// The attempt's own mounts: listed at exactly its mountpoint, or of
    /// exactly its image file. Every other mount is foreign.
    static func ownMounts(_ listing: [PackMountEntry], state: PackAttachState) -> [PackMountEntry] {
        let mp = canonical(state.mountpoint)
        let img = canonical(state.image)
        return listing.filter { e in
            e.mountpoints.contains { canonical($0) == mp } || (!e.imagePath.isEmpty && canonical(e.imagePath) == img)
        }
    }

    static func canonical(_ p: String) -> String {
        var s = p
        if s.hasPrefix("/private/var/") || s.hasPrefix("/private/tmp/") { s = String(s.dropFirst("/private".count)) }
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: Recovery decision (pure; the M1b crash tests drive it)

    enum RecoveryDecision: Equatable {
        case resolved
        case detach(String)
        case unresolved(String)
    }

    static func decide(state: PackAttachState?, currentBoot: String?, listing: [PackMountEntry]?) -> RecoveryDecision {
        guard let state else { return .resolved }
        switch state.state {
        case .detached, .attachFailed:
            // Already concluded, unless the image is listed again (it was
            // re-attached since): detach it.
            if let listing, let own = ownMounts(listing, state: state).first, let dev = own.wholeDisk { return .detach(dev) }
            return .resolved
        case .attaching, .attached:
            if let b = state.bootId, let now = currentBoot, b != now { return .resolved }
            guard let listing else { return .unresolved("the list of attached disk images cannot be read") }
            if let own = ownMounts(listing, state: state).first {
                guard let dev = own.wholeDisk else { return .unresolved("the attempt's disk image is attached without a device node") }
                return .detach(dev)
            }
            return .unresolved("an interrupted disk-image attach may still complete; restarting the Mac resolves it")
        }
    }

    // MARK: Actions (the supervisor's and recovery's)

    /// After hdiutil attach failed with nothing of ours listed: concluded
    /// (`attach_failed`) only when hdiutil exited non-zero BY ITSELF and the
    /// listing was actually read; anything else stays `attaching`.
    static func afterFailedAttach(end: PackWorkerResult.End, listing: [PackMountEntry]?, state: PackAttachState) -> PackAttachState.State {
        guard let listing, ownMounts(listing, state: state).isEmpty else { return .attaching }
        if case .exited(let code) = end, code != 0 { return .attachFailed }
        return .attaching
    }

    /// Detaches the attempt's own image, re-establishing ownership before
    /// EVERY detach from a fresh listing (by mountpoint or image path, never
    /// a remembered device number), plain then `-force`; true only when a
    /// fresh listing shows nothing of ours. An unreadable listing or a
    /// detach worker whose group is not proven gone is false (R4, R6).
    static func detachAndConfirm(state: PackAttachState, runner: PackWorkerRunner?, cwd: String) -> Bool {
        guard let hdiutil = PackTool.hdiutil.path else { return false }
        for force in [false, true] {
            guard let l = listing() else { return false }
            guard let dev = ownMounts(l, state: state).first?.wholeDisk else {
                return ownMounts(l, state: state).isEmpty
            }
            let args = force ? ["detach", "-force", dev] : ["detach", dev]
            // The mutating detach is always a recorded worker: a detach that
            // outlives its deadline stays owned by the attempt (C4).
            guard let runner else { return false }
            let r = runner.run(PackWorkerSpec(step: "dmg-detach", argv: [hdiutil] + args, cwd: cwd, env: PackRecipe.workerEnv(cwd),
                                              deadline: 60, stdoutConsumer: nil, poll: nil))
            if !r.survivors.isEmpty { return false }
        }
        guard let l = listing() else { return false }
        return ownMounts(l, state: state).isEmpty
    }

    /// `lsof -t -- <image>`: evidence for status only, never authority.
    static func holders(_ image: String) -> String {
        guard let lsof = PackTool.lsof.path, let out = PackQuery.run(lsof, ["-t", "--", image], timeout: 15) else { return "lsof unavailable" }
        let s = String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "no holders" : "holders: " + s.split(separator: "\n").joined(separator: ",")
    }

    /// True when `dir` is a mount point (its device differs from its
    /// parent's): `tmp/<attempt>` is never deleted then.
    static func isMountPoint(_ dir: URL) -> Bool {
        var a = stat(), b = stat()
        guard lstat(dir.path, &a) == 0, lstat(dir.deletingLastPathComponent().path, &b) == 0 else { return false }
        return a.st_dev != b.st_dev
    }
}

/// Short read-only queries (hdiutil info, lsof): not install steps, bounded.
enum PackQuery {
    struct Output { var status: Int32; var stdout: Data }

    static func run(_ exe: String, _ args: [String], timeout: TimeInterval) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let box = PackDataBox()
        let reader = Thread { box.data = out.fileHandleForReading.readDataToEndOfFile() }
        reader.start()
        let end = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < end { usleep(20_000) }
        if p.isRunning {
            p.terminate()
            let hard = Date().addingTimeInterval(2)
            while p.isRunning && Date() < hard { usleep(20_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            // Bounded: a query that cannot be ended is "no answer", never a
            // wait without end (round-2 review, C4). Queries are read-only;
            // the mutating detach always runs as a recorded worker.
            let killEnd = Date().addingTimeInterval(5)
            while p.isRunning && Date() < killEnd { usleep(20_000) }
            return nil
        }
        let readEnd = Date().addingTimeInterval(2)
        while !box.finished && Date() < readEnd { usleep(10_000) }
        guard box.finished else { return nil }
        return Output(status: p.terminationStatus, stdout: box.data)
    }
}

final class PackDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = Data()
    private var done = false
    var data: Data {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; done = true; lock.unlock() }
    }
    var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }
}
