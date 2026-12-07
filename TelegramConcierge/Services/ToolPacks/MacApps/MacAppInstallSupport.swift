import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Staging and commit of an official app (plan §26.3)
//
// Staging is `~/Library/Caches/briglia-install/<app>-<attempt>/`: on the
// same volume as `~/Applications`, outside it, private (0700), excluded from
// Spotlight. Only the installer holding the app's lock creates or deletes
// entries of its own app there, and only after every recorded worker group
// of the attempt is proven gone. The commit is one exclusive rename.

enum MacAppStaging {
    static func dir(app: MacAppID, root: String, attemptId: String) -> URL {
        URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("\(app.rawValue)-\(attemptId)", isDirectory: true)
    }

    static func isOwnDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid()
    }

    /// The staging root: created 0700 if missing; it must be a real folder
    /// of this user (never a link), with the Spotlight exclusion marker so a
    /// staged app is never indexed (and so never registered).
    static func ensureRoot(_ root: String) throws {
        if RuntimeFS.kind(root) == .absent {
            do {
                try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                throw PackRecipeFailure(step: .install, cause: .no_permission, details: ["reason": "cannot create \(root): \(error.localizedDescription)"])
            }
        }
        guard isOwnDirectory(root) else {
            throw PackRecipeFailure(step: .install, cause: .no_permission, details: ["reason": "\(root) is not a folder of this user"])
        }
        let marker = root + "/.metadata_never_index"
        if RuntimeFS.kind(marker) == .absent { FileManager.default.createFile(atPath: marker, contents: Data(), attributes: [.posixPermissions: 0o600]) }
    }

    /// A fresh attempt folder (never an existing one).
    static func makeDir(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else {
            throw PackRecipeFailure(step: .install, cause: .no_permission,
                                    details: ["reason": "cannot create \(url.path): \(String(cString: strerror(errno)))"])
        }
    }

    /// Deletes one attempt folder of the staging root (links never followed).
    static func remove(_ url: URL, root: URL) throws {
        guard RuntimeFS.kind(url.path) != .absent else { return }
        let parent = url.deletingLastPathComponent().standardizedFileURL.path
        guard parent == root.standardizedFileURL.path, isOwnDirectory(root.path) else {
            throw PackStoreError("\(url.path) is not an attempt folder of the staging root")
        }
        try PackFS.removeTree(url, contained: false)
    }

    /// Under the app's lock with no live attempt: this app's staging
    /// folders that no kept (parked) attempt names.
    static func sweep(app: MacAppID, root: String, keep: Set<String>) {
        guard isOwnDirectory(root) else { return }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let prefix = app.rawValue + "-"
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted() where name.hasPrefix(prefix) {
            let id = String(name.dropFirst(prefix.count))
            guard !id.isEmpty, !keep.contains(id) else { continue }
            try? remove(rootURL.appendingPathComponent(name, isDirectory: true), root: rootURL)
        }
    }

    /// The device of `path`, or of its nearest existing ancestor.
    static func device(_ path: String) -> dev_t? {
        var p = path
        while true {
            var st = stat()
            if stat(p, &st) == 0 { return st.st_dev }
            let parent = (p as NSString).deletingLastPathComponent
            if parent == p || parent.isEmpty { return nil }
            p = parent
        }
    }

    /// Free bytes on the volume of `path` (or its nearest existing
    /// ancestor); the dev seam may stand in for it.
    static func freeBytes(_ path: String) -> Int64? {
        if let forced = MacAppSeams.overrides?.install?.freeBytes { return forced }
        var p = path
        while RuntimeFS.kind(p) == .absent {
            let parent = (p as NSString).deletingLastPathComponent
            if parent == p || parent.isEmpty { return nil }
            p = parent
        }
        var s = statvfs()
        guard statvfs(p, &s) == 0 else { return nil }
        return Int64(s.f_bavail) * Int64(s.f_frsize)
    }

    /// The exclusive rename only works within one volume.
    static func sameVolumeProblem(stagingRoot: String, applicationsDir: String) -> String? {
        guard let a = device(stagingRoot), let b = device(applicationsDir) else { return "cannot read the disks of \(stagingRoot) and \(applicationsDir)" }
        return a == b ? nil : "\(stagingRoot) and \(applicationsDir) are on different disks"
    }

    /// `~/Applications` is created (0755, this user) if missing; if it
    /// exists it must be a real folder (never followed through a link).
    static func ensureApplicationsDir(_ path: String) throws {
        var st = stat()
        if lstat(path, &st) != 0 {
            guard errno == ENOENT else {
                throw PackRecipeFailure(step: .install, cause: .no_permission, details: ["reason": "cannot inspect \(path): \(String(cString: strerror(errno)))"])
            }
            guard mkdir(path, 0o755) == 0 || errno == EEXIST else {
                throw PackRecipeFailure(step: .install, cause: .no_permission, details: ["reason": "cannot create \(path): \(String(cString: strerror(errno)))"])
            }
            guard lstat(path, &st) == 0 else {
                throw PackRecipeFailure(step: .install, cause: .no_permission, details: ["reason": "cannot inspect \(path)"])
            }
            if st.st_uid == getuid() { _ = chmod(path, 0o755) }   // the umask may have narrowed it
            try? PrivateStorage.fsyncDirectory((path as NSString).deletingLastPathComponent)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw PackRecipeFailure(step: .install, cause: .user_app_conflict, details: ["path": path, "reason": "\(path) is not a folder"],
                                    userAction: "\(path) is not a normal folder; Briglia does not install into it. Check it yourself.")
        }
    }

    /// The commit: fails rather than replacing anything (`RENAME_EXCL`).
    static func exclusiveRename(_ from: String, to: String) throws {
        #if os(macOS)
        guard renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 else {
            let e = errno
            if e == EEXIST {
                throw PackRecipeFailure(step: .install, cause: .user_app_conflict, details: ["path": to],
                                        userAction: "Something appeared at \(to) during the install; Briglia never replaces it. Check it yourself.")
            }
            throw PackRecipeFailure(step: .install, cause: .no_permission, details: ["path": to, "reason": String(cString: strerror(e))])
        }
        try? PrivateStorage.fsyncDirectory((to as NSString).deletingLastPathComponent)
        #else
        throw PackRecipeFailure(step: .install, cause: .store_error, details: ["reason": "macOS only"])
        #endif
    }
}

// MARK: - The disk image: attach read-only, copy the app, detach (§25.3 item 9)

enum MacAppDiskImage {
    /// Attaches `dmg` at `<scratch>/mount` with M1b's durable attach state,
    /// copies `<bundleName>` with `ditto --norsrc --noextattr --noacl` into
    /// `staging`, then detaches and confirms; returns the staged bundle.
    static func copyApp(_ dmg: URL, bundleName: String, scratch: URL, staging: URL, bound: Int64,
                        runner: PackWorkerRunner) throws -> URL {
        #if os(macOS)
        let hdiutil = try PackRecipe.tool(.hdiutil)
        let ditto = try PackRecipe.tool(.ditto)
        let env = PackRecipe.workerEnv(scratch.path)
        let mount = PackDiskImage.mountURL(scratch)
        try PackFS.ensureDir(mount)
        let mp = PackStore.realPath(mount.path) ?? mount.path
        let img = PackStore.realPath(dmg.path) ?? dmg.path
        var state = PackAttachState(state: .attaching, image: img, mountpoint: mp, device: nil,
                                    bootId: RuntimeProcessIdentity.bootId(), at: Date())
        try PackDiskImage.writeState(state, scratch)
        PackSeams.crash("macapp-dmg-attaching")
        // stdin is /dev/null (a licence prompt is text and gets EOF).
        let r = runner.run(PackWorkerSpec(step: "dmg-attach",
                                          argv: [hdiutil, "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mp, img],
                                          cwd: scratch.path, env: env, deadline: 300, stdoutConsumer: nil, poll: nil))
        if !r.survivors.isEmpty {
            throw PackRecipeFailure(step: .unpack, cause: .survivors_unconfirmed,
                                    details: ["step": "dmg-attach", "pids": r.survivors.map { "\($0.pid)" }.joined(separator: ",")])
        }
        let listing = PackDiskImage.listing()
        let own = listing.map { PackDiskImage.ownMounts($0, state: state) }
        guard r.succeeded, let dev = own?.first?.wholeDisk else {
            if own?.first?.wholeDisk != nil {
                state.state = .attached; state.device = own?.first?.wholeDisk
                try? PackDiskImage.writeState(state, scratch)
                if PackDiskImage.detachAndConfirm(state: state, runner: runner, cwd: scratch.path) {
                    state.state = .detached; try? PackDiskImage.writeState(state, scratch)
                }
            } else {
                state.state = PackDiskImage.afterFailedAttach(end: r.end, listing: listing, state: state)
                try? PackDiskImage.writeState(state, scratch)
            }
            if r.end == .cancelled { throw PackRecipeFailure(step: .unpack, cause: .cancelled, details: [:]) }
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                    details: ["reason": "the disk image did not attach", "stderr_tail": r.stderrTail])
        }
        state.state = .attached; state.device = dev
        try PackDiskImage.writeState(state, scratch)
        PackSeams.crash("macapp-dmg-attached")
        var failure: Error?
        let dst = staging.appendingPathComponent(bundleName, isDirectory: true)
        do {
            let src = mount.appendingPathComponent(bundleName, isDirectory: true)
            // Only a confirmed missing or wrong-type entry is a property of the
            // image; any other lookup error is local and inconclusive (§35.2).
            var st = stat()
            if lstat(src.path, &st) != 0 {
                let e = errno
                var d = ["reason": "the disk image's \(bundleName) cannot be read (\(String(cString: strerror(e))))"]
                if e == ENOENT || e == ENOTDIR { d["reason"] = "the disk image holds no \(bundleName) folder"; d["image_property"] = "no_bundle" }
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: d)
            }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                        details: ["reason": "the disk image holds no \(bundleName) folder (\(RuntimeFS.kind(src.path)))",
                                                  "image_property": "no_bundle"])
            }
            let c = runner.run(PackWorkerSpec(step: "dmg-copy", argv: [ditto, "--norsrc", "--noextattr", "--noacl", src.path, dst.path],
                                              cwd: scratch.path, env: env, deadline: 1800, stdoutConsumer: nil,
                                              poll: { PackFS.diskBytes(staging) > bound ? "the app is larger than its allowed size" : nil }))
            try workerCheck(c, step: "dmg-copy")
            // The poll runs every 2 s: a fast copy is measured once more, whole.
            let size = PackFS.diskBytes(staging)
            if size > bound {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                        details: ["reason": "the app is larger than its allowed size", "bytes": "\(size)", "bound": "\(bound)",
                                                  "image_property": "oversize"])
            }
        } catch { failure = error }
        guard PackDiskImage.detachAndConfirm(state: state, runner: runner, cwd: scratch.path) else {
            if let f = failure as? PackRecipeFailure, f.cause == .survivors_unconfirmed { throw f }
            throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["reason": "the disk image could not be detached", "device": dev])
        }
        state.state = .detached
        try PackDiskImage.writeState(state, scratch)
        if let failure { throw failure }
        return dst
        #else
        throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "disk images exist only on macOS"])
        #endif
    }

    static func workerCheck(_ r: PackWorkerResult, step: String) throws {
        if !r.survivors.isEmpty {
            throw PackRecipeFailure(step: .unpack, cause: .survivors_unconfirmed,
                                    details: ["step": step, "pids": r.survivors.map { "\($0.pid)" }.joined(separator: ",")])
        }
        switch r.end {
        case .exited(0): return
        case .cancelled: throw PackRecipeFailure(step: .unpack, cause: .cancelled, details: ["step": step])
        case .timedOut: throw PackRecipeFailure(step: .unpack, cause: .timeout, details: ["step": step, "stderr_tail": r.stderrTail])
        case .aborted(let why):
            var d = ["step": step, "reason": why]
            // The copy's size poll: an established property of the image (§35.2).
            if why == "the app is larger than its allowed size" { d["image_property"] = "oversize" }
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: d)
        case .notStarted(let why): throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["step": step, "reason": why])
        case .exited(let c): throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                                     details: ["step": step, "exit_code": "\(c)", "stderr_tail": r.stderrTail])
        case .signaled(let s): throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                                       details: ["step": step, "signal": "\(s)", "stderr_tail": r.stderrTail])
        }
    }
}
