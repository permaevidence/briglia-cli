import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Extraction (plan §4.6 "Extraction", §25.6 quarantine)
//
// Per artifact, in the attempt's scratch folder `tmp/<pin32>-<attempt>/`:
// 1. the verified file loses `com.apple.quarantine` (macOS, after the hash
//    check), so tar and ditto cannot propagate it;
// 2. it is LISTED and the listing checked (`PackListingRules`);
// 3. it is extracted whole into `x<i>/` by a worker (tar, unzip, the deb
//    `ar` reader plus tar, or hdiutil + ditto), with the expansion polled
//    every 2 s against the pinned peak;
// 4. the selected members are renamed into the generation folder.
// After every artifact the generation is walked again with lstat: only
// files, folders and links that stay inside it; set-id bits cleared; the
// selected total within 1.25 × installedBytes; no quarantine left (verified,
// or the attempt fails with `step: permission`). The members are then
// computed and, for packs with compiled members, compared exactly.

struct PackRecipeFailure: Error, CustomStringConvertible {
    var step: PackFailureReport.Step
    var cause: PackFailureReport.Cause
    var details: [String: String]
    var userAction: String? = nil
    var description: String { "\(step.rawValue)/\(cause.rawValue) \(details)" }

    static func unsafe(_ v: PackArchiveViolation) -> PackRecipeFailure {
        var d = ["reason": v.reason]
        if let m = v.member { d["archive_member"] = m }
        return PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: d)
    }

    static func missingTool(_ t: PackTool) -> PackRecipeFailure {
        // The user action names the pack, so the supervisor writes it
        // (`missingToolAction`); the tool is all this layer knows.
        PackRecipeFailure(step: .unpack, cause: .missing_system_tool, details: ["tool": t.rawValue])
    }

    /// Linux Layer 1 (M3, §7.1, §25.3 item 13): the exact install line for
    /// this computer's package manager, then the install of `pack` again.
    /// nil on macOS (the archive tools there are Apple's own).
    static func missingToolAction(_ tool: String, pack: String, manager: String? = LinuxPackageMap.detectManager()) -> String? {
        #if os(Linux)
        if let line = LinuxPackageMap.installLine(tools: [tool], manager: manager) {
            return "Install \(tool) with `\(line)` (it needs this computer's password), then run `briglia-toolchain install \(pack)`."
        }
        return "Install \(tool) with this computer's package manager (sudo), then run `briglia-toolchain install \(pack)`."
        #else
        return nil
        #endif
    }
}

enum PackRecipe {
    /// The environment every installer worker gets: nothing of the user's.
    static func workerEnv(_ scratch: String) -> [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "LANG": "C", "HOME": scratch, "TMPDIR": scratch + "/"]
    }

    static func tool(_ t: PackTool) throws -> String {
        guard let p = t.path else { throw PackRecipeFailure.missingTool(t) }
        return p
    }
}

final class PackExtractor {
    let runner: PackWorkerRunner
    let scratch: URL
    let gen: URL
    let pp: PackPlatformPin
    var selectedBytes: Int64 = 0
    var placed = Set<String>()

    init(runner: PackWorkerRunner, scratch: URL, gen: URL, pp: PackPlatformPin) {
        self.runner = runner; self.scratch = scratch; self.gen = gen; self.pp = pp
    }

    var totalBound: Int64 { max(pp.peakBytes, 1) }
    var selectedBound: Int64 { pp.installedBytes * 5 / 4 }
    var env: [String: String] { PackRecipe.workerEnv(scratch.path) }

    /// One verified artifact into the generation folder.
    func extract(_ a: PackArtifact, index: Int, file: URL) throws {
        let rules: [PackExtractRule]
        do { rules = try PackExtractRule.parse(a.extract, kind: a.kind) } catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
        try PackQuarantine.strip(file)
        let x = scratch.appendingPathComponent("x\(index)", isDirectory: true)
        try PackFS.ensureDir(x)
        switch a.kind {
        case "tar.gz":
            let sel = try listTar(file, compression: "gz", rules: rules)
            try extractTar(file, compression: "gz", into: x)
            try place(sel, from: x)
        case "zip":
            let sel: PackSelection
            do { sel = try PackListingRules.check(try PackZipReader.list(file), rules: rules, totalBound: totalBound, selectedBound: selectedBound) }
            catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
            try extractZip(file, into: x)
            try place(sel, from: x)
        case "deb-tarball":
            try extractDebTarball(file, rules: rules, x: x)
        case "dmg":
            try extractDiskImage(file, rules: rules, x: x)
        default:
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "unknown artifact kind \(a.kind)"])
        }
    }

    // MARK: tar

    func listTar(_ file: URL, compression: String, rules: [PackExtractRule]) throws -> PackSelection {
        let entries = try listTarEntries(file, compression: compression)
        do { return try PackListingRules.check(entries, rules: rules, totalBound: totalBound, selectedBound: selectedBound) }
        catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
    }

    func listTarEntries(_ file: URL, compression: String) throws -> [PackArchiveEntry] {
        let tool: PackTool = compression == "xz" ? .xz : .gzip
        let exe = try PackRecipe.tool(tool)
        let box = PackListBox()
        let bound = totalBound
        let r = runner.run(PackWorkerSpec(step: "list", argv: [exe, "-dc", file.path], cwd: scratch.path, env: env, deadline: 600,
                                          stdoutConsumer: { fd in
                                              var reader = PackTarReader(fd: fd)
                                              box.entries = try reader.list(maxBytes: bound)
                                          }, poll: nil))
        if !r.survivors.isEmpty { try check(r, step: "list", tool: tool.rawValue) }   // survivors first (R4)
        if let v = r.consumerError as? PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
        try check(r, step: "list", tool: tool.rawValue)
        guard let entries = box.entries else { throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "the archive could not be listed"]) }
        return entries
    }

    func extractTar(_ file: URL, compression: String, into x: URL) throws {
        let tar = try PackRecipe.tool(.tar)
        var args = [tar, "-x", "-f", file.path, "-C", x.path, "--no-same-owner"]
        #if os(Linux)
        // GNU tar runs the decompressor by name; xz must be present (Layer 1).
        if compression == "xz" { _ = try PackRecipe.tool(.xz) }
        args.insert(compression == "xz" ? "-J" : "-z", at: 1)
        #endif
        try runExpanding("extract", args, x: x)
    }

    // MARK: zip

    func extractZip(_ file: URL, into x: URL) throws {
        let unzip = try PackRecipe.tool(.unzip)
        try runExpanding("extract", [unzip, "-qq", "-n", file.path, "-d", x.path], x: x)
    }

    // MARK: deb tarball (Linux LibreOffice, §4.6 "Debs", §25.3 item 12)

    func extractDebTarball(_ file: URL, rules: [PackExtractRule], x: URL) throws {
        let outer: [PackArchiveEntry]
        do {
            outer = try listTarEntries(file, compression: "gz")
            try PackListingRules.structural(outer, totalBound: totalBound)
        } catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
        try extractTar(file, compression: "gz", into: x)
        let skips = rules.compactMap { r -> String? in if case .skipDeb(let p) = r.form { return p }; return nil }
        let debs = outer.filter { $0.kind == .file && $0.path.hasSuffix(".deb") }
            .filter { e in !skips.contains { (e.path as NSString).lastPathComponent.hasPrefix($0) } }
        guard !debs.isEmpty else { throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "the tarball holds no deb"]) }
        let merged = scratch.appendingPathComponent("merged", isDirectory: true)
        try PackFS.ensureDir(merged)
        var all: [String: PackArchiveEntry] = [:]
        for (i, deb) in debs.enumerated() {
            let debURL = x.appendingPathComponent(deb.path)
            let data: (member: PackArReader.Member, compression: String)
            do { data = try PackArReader.dataMember(try PackArReader.members(debURL)) } catch let v as PackArchiveViolation {
                throw PackRecipeFailure.unsafe(PackArchiveViolation(member: deb.path + (v.member.map { ":" + $0 } ?? ""), reason: v.reason))
            }
            let dataFile = scratch.appendingPathComponent("deb\(i).\(data.compression)")
            try PackArReader.copy(data.member, from: debURL, to: dataFile)
            let entries: [PackArchiveEntry]
            do {
                entries = try listTarEntries(dataFile, compression: data.compression)
                try PackListingRules.structural(entries, totalBound: totalBound)
            } catch let v as PackArchiveViolation {
                throw PackRecipeFailure.unsafe(PackArchiveViolation(member: deb.path + ":" + (v.member ?? ""), reason: v.reason))
            }
            let dx = scratch.appendingPathComponent("d\(i)", isDirectory: true)
            try PackFS.ensureDir(dx)
            try extractTar(dataFile, compression: data.compression, into: dx)
            try merge(entries, from: dx, into: merged, all: &all, deb: deb.path)
            try? PackFS.removeTree(dx)
            try? FileManager.default.removeItem(at: dataFile)
        }
        let combined = all.keys.sorted().map { all[$0]! }
        let sel: PackSelection
        do {
            try PackListingRules.structural(combined, totalBound: totalBound)
            sel = try PackListingRules.select(combined, rules: rules, selectedBound: selectedBound)
        } catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
        try place(sel, from: merged)
    }

    /// Debs are merged into one tree; the same path with different content
    /// (type, bytes or link target) is a conflict and rejects the install.
    func merge(_ entries: [PackArchiveEntry], from dx: URL, into merged: URL, all: inout [String: PackArchiveEntry], deb: String) throws {
        for e in entries {
            let src = dx.appendingPathComponent(e.path)
            let dst = merged.appendingPathComponent(e.path)
            if let prior = all[e.path] {
                let same: Bool
                switch (prior.kind, e.kind) {
                case (.dir, .dir): same = true
                case (.symlink, .symlink): same = RuntimeFS.readLink(src) == RuntimeFS.readLink(dst)
                case (.file, .file), (.hardlink, .hardlink), (.file, .hardlink), (.hardlink, .file):
                    same = RuntimeFS.sha256(file: src) != nil && RuntimeFS.sha256(file: src) == RuntimeFS.sha256(file: dst)
                default: same = false
                }
                guard same else {
                    throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                            details: ["reason": "two debs ship \(e.path) with different content", "archive_member": "\(deb):\(e.path)"])
                }
                continue
            }
            var entry = e
            if e.kind == .hardlink { entry.kind = .file; entry.linkTarget = nil }   // merged as its own file
            all[e.path] = entry
            if e.kind == .dir { try mkdirs(dst); continue }
            try mkdirs(dst.deletingLastPathComponent())
            guard rename(src.path, dst.path) == 0 else {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                        details: ["reason": "\(e.path) is missing after extraction: \(String(cString: strerror(errno)))", "archive_member": "\(deb):\(e.path)"])
            }
        }
    }

    // MARK: dmg (macOS)

    func extractDiskImage(_ file: URL, rules: [PackExtractRule], x: URL) throws {
        #if os(macOS)
        let hdiutil = try PackRecipe.tool(.hdiutil)
        let ditto = try PackRecipe.tool(.ditto)
        let mount = PackDiskImage.mountURL(scratch)
        try PackFS.ensureDir(mount)
        let mp = PackStore.realPath(mount.path) ?? mount.path
        let img = PackStore.realPath(file.path) ?? file.path
        var state = PackAttachState(state: .attaching, image: img, mountpoint: mp, device: nil,
                                    bootId: RuntimeProcessIdentity.bootId(), at: Date())
        try PackDiskImage.writeState(state, scratch)
        PackSeams.crash("dmg-attaching")
        let plist = PackDataBox()
        let r = runner.run(PackWorkerSpec(step: "dmg-attach",
                                          argv: [hdiutil, "attach", "-nobrowse", "-readonly", "-noautoopen", "-plist", "-mountpoint", mp, img],
                                          cwd: scratch.path, env: env, deadline: 300,
                                          stdoutConsumer: { fd in
                                              var d = Data()
                                              var buf = [UInt8](repeating: 0, count: 65_536)
                                              while true {
                                                  let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                                                  if n > 0 { d.append(contentsOf: buf[0..<n]); if d.count > 4 << 20 { break }; continue }
                                                  if n < 0 && errno == EINTR { continue }
                                                  break
                                              }
                                              plist.data = d
                                          }, poll: nil))
        if !r.survivors.isEmpty {
            // The attach worker's group is not proven gone: nothing more
            // happens to this attempt; recovery takes it (state `attaching`).
            throw PackRecipeFailure(step: .unpack, cause: .survivors_unconfirmed,
                                    details: ["step": "dmg-attach", "pids": r.survivors.map { "\($0.pid)" }.joined(separator: ",")])
        }
        // An unreadable listing is "unknown", never "nothing attached" (R6).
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
        PackSeams.crash("dmg-attached")
        var failure: Error?
        do {
            let entries: [PackArchiveEntry]
            do { entries = try listTree(mount) } catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
            let sel: PackSelection
            do { sel = try PackListingRules.check(entries, rules: rules, totalBound: totalBound, selectedBound: selectedBound) }
            catch let v as PackArchiveViolation { throw PackRecipeFailure.unsafe(v) }
            for rule in rules {
                let from: String
                switch rule.form {
                case .directory(let d): from = d
                case .file(let f): from = f
                case .skipDeb: continue
                }
                let src = from.isEmpty ? mount : mount.appendingPathComponent(from)
                let dst = from.isEmpty ? x : x.appendingPathComponent(from)
                try mkdirs(dst.deletingLastPathComponent())
                try runExpanding("dmg-copy", [ditto, "--norsrc", "--noextattr", "--noacl", src.path, dst.path], x: x)
            }
            try place(sel, from: x)
        } catch { failure = error }
        guard PackDiskImage.detachAndConfirm(state: state, runner: runner, cwd: scratch.path) else {
            throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["reason": "the disk image could not be detached", "device": dev])
        }
        state.state = .detached
        try PackDiskImage.writeState(state, scratch)
        if let failure { throw failure }
        #else
        throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "disk images exist only on macOS"])
        #endif
    }

    /// A listing of a mounted volume, by lstat (links never followed).
    func listTree(_ root: URL) throws -> [PackArchiveEntry] {
        var out: [PackArchiveEntry] = []
        let base = root.path
        var total: Int64 = 0
        try PackFS.walk(base) { p, st in
            guard p != base else { return }
            let rel = String(p.dropFirst(base.count + 1))
            let kind: PackArchiveEntry.Kind
            var target: String?
            switch st.st_mode & S_IFMT {
            case S_IFREG: kind = .file; total += Int64(st.st_size)
            case S_IFDIR: kind = .dir
            case S_IFLNK: kind = .symlink; target = RuntimeFS.readLink(URL(fileURLWithPath: p))
            case S_IFIFO: kind = .fifo
            case S_IFSOCK: kind = .socket
            default: kind = .device
            }
            guard total <= totalBound else { throw PackArchiveViolation(member: rel, reason: "the image holds more than its pinned peak") }
            out.append(PackArchiveEntry(path: rel, kind: kind, size: kind == .file ? Int64(st.st_size) : 0,
                                        mode: UInt32(st.st_mode) & 0o7777, linkTarget: target))
        }
        return out
    }

    // MARK: placing selected members

    func mkdirs(_ url: URL) throws {
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755]) }
        catch { throw PackRecipeFailure(step: .unpack, cause: .no_permission, details: ["reason": "\(error.localizedDescription)"]) }
    }

    func place(_ sel: PackSelection, from x: URL) throws {
        try PackExtractor.openDirectories(x)
        for item in sel.items {
            let key = PackArchivePath.collisionKey(item.dest, foldCase: PackListingRules.foldCase)
            guard placed.insert(key).inserted || item.entry.kind == .dir else {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                        details: ["reason": "two artifacts place \(item.dest)", "archive_member": item.entry.path])
            }
            let dst = gen.appendingPathComponent(item.dest)
            if item.entry.kind == .dir { try mkdirs(dst); continue }
            try mkdirs(dst.deletingLastPathComponent())
            let src = x.appendingPathComponent(item.entry.path)
            guard rename(src.path, dst.path) == 0 else {
                throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                        details: ["reason": "\(item.entry.path) is missing after extraction (\(String(cString: strerror(errno))))",
                                                  "archive_member": item.entry.path])
            }
            selectedBytes += item.entry.kind == .file ? item.entry.size : 0
        }
    }

    /// Owner rwx on every extracted folder, so members can be moved out.
    static func openDirectories(_ root: URL) throws {
        try PackFS.walk(root.path) { p, st in
            if (st.st_mode & S_IFMT) == S_IFDIR, st.st_mode & 0o700 != 0o700 { _ = chmod(p, (st.st_mode | 0o700) & 0o7777) }
        }
    }

    // MARK: workers with the expansion poll

    func runExpanding(_ step: String, _ argv: [String], x: URL) throws {
        let bound = totalBound
        let r = runner.run(PackWorkerSpec(step: step, argv: argv, cwd: scratch.path, env: env, deadline: 1800, stdoutConsumer: nil,
                                          poll: { PackFS.diskBytes(x) > bound + bound / 4 ? "the archive expanded beyond its pinned peak" : nil }))
        try check(r, step: step, tool: (argv.first as NSString?)?.lastPathComponent ?? step)
    }

    func check(_ r: PackWorkerResult, step: String, tool: String) throws {
        if !r.survivors.isEmpty {
            throw PackRecipeFailure(step: .unpack, cause: .survivors_unconfirmed,
                                    details: ["step": step, "pids": r.survivors.map { "\($0.pid)" }.joined(separator: ",")])
        }
        switch r.end {
        case .exited(0): return
        case .cancelled: throw PackRecipeFailure(step: .unpack, cause: .cancelled, details: ["step": step])
        case .timedOut: throw PackRecipeFailure(step: .unpack, cause: .timeout, details: ["step": step, "stderr_tail": r.stderrTail])
        case .aborted(let why): throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["step": step, "reason": why])
        case .notStarted(let why): throw PackRecipeFailure(step: .unpack, cause: .store_error, details: ["step": step, "reason": why])
        case .exited(let c): throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                                     details: ["step": step, "tool": tool, "exit_code": "\(c)", "stderr_tail": r.stderrTail])
        case .signaled(let s): throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe,
                                                       details: ["step": step, "tool": tool, "signal": "\(s)", "stderr_tail": r.stderrTail])
        }
    }
}

final class PackListBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PackArchiveEntry]?
    var entries: [PackArchiveEntry]? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

// MARK: - The post-extraction walk and members

enum PackPayload {
    /// The authoritative check of the finished tree (the listing is never
    /// the final word): only files, folders and links; links relative and
    /// inside; set-id bits cleared; the total within `bound`.
    static func validate(_ gen: URL, bound: Int64) throws {
        let base = gen.path
        var total: Int64 = 0
        var problem: PackRecipeFailure?
        // Every link of the tree first: a link is checked through all of
        // them (round-1 review, R1).
        var links: [String: String] = [:]
        try PackFS.walk(base) { p, st in
            guard p != base, (st.st_mode & S_IFMT) == S_IFLNK else { return }
            links[PackArchivePath.collisionKey(String(p.dropFirst(base.count + 1)), foldCase: PackListingRules.foldCase)] =
                RuntimeFS.readLink(URL(fileURLWithPath: p)) ?? ""
        }
        try PackFS.walk(base) { p, st in
            guard problem == nil, p != base else { return }
            let rel = String(p.dropFirst(base.count + 1))
            func bad(_ why: String) { problem = PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": why, "archive_member": rel]) }
            switch st.st_mode & S_IFMT {
            case S_IFREG:
                total += Int64(st.st_size)
                if st.st_mode & 0o6000 != 0 { _ = chmod(p, st.st_mode & 0o1777) }
            case S_IFDIR: break
            case S_IFLNK:
                guard let t = RuntimeFS.readLink(URL(fileURLWithPath: p)),
                      PackArchivePath.linkStaysInside(member: rel, target: t, links: links, foldCase: PackListingRules.foldCase) else {
                    return bad("link leaves the payload")
                }
            default: return bad("not a file, folder or link")
            }
        }
        if let problem { throw problem }
        guard bound <= 0 || total <= bound else {
            throw PackRecipeFailure(step: .unpack, cause: .archive_unsafe, details: ["reason": "the payload totals \(total) bytes, above the bound \(bound)"])
        }
    }

    /// `members[{path, type, size, sha256, linkTarget}]` of a tree, sorted.
    static func members(_ gen: URL) throws -> [PackMember] {
        let base = gen.path
        var out: [PackMember] = []
        try PackFS.walk(base) { p, st in
            guard p != base else { return }
            let rel = String(p.dropFirst(base.count + 1))
            switch st.st_mode & S_IFMT {
            case S_IFREG: out.append(PackMember(path: rel, type: .file, size: Int64(st.st_size), sha256: RuntimeFS.sha256(file: URL(fileURLWithPath: p))))
            case S_IFDIR: out.append(PackMember(path: rel, type: .dir))
            case S_IFLNK: out.append(PackMember(path: rel, type: .symlink, linkTarget: RuntimeFS.readLink(URL(fileURLWithPath: p))))
            default: break
            }
        }
        return out.sorted { $0.path < $1.path }
    }

    /// Exact comparison with the compiled members: every pinned member with
    /// its hash, and nothing else.
    static func compare(_ actual: [PackMember], pinned: [PackMember]) -> String? {
        let want = Dictionary(pinned.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let have = Dictionary(actual.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        for (path, w) in want.sorted(by: { $0.key < $1.key }) {
            guard let h = have[path] else { return "\(path) is missing" }
            guard h.type == w.type else { return "\(path) is a \(h.type.rawValue), pinned as a \(w.type.rawValue)" }
            if let s = w.size, h.size != s { return "\(path) has size \(h.size ?? -1), pinned \(s)" }
            if let sha = w.sha256, h.sha256 != sha.lowercased() { return "\(path) does not match its pinned SHA-256" }
            if let t = w.linkTarget, h.linkTarget != t { return "\(path) points to \(h.linkTarget ?? "?"), pinned \(t)" }
        }
        if let extra = have.keys.sorted().first(where: { want[$0] == nil }) { return "\(extra) is not a pinned member" }
        return nil
    }
}

// MARK: - Quarantine (§25.6)

enum PackQuarantine {
    static let name = "com.apple.quarantine"

    /// Removes the attribute from `url` and everything below it (links not
    /// followed), then verifies that none is left.
    static func strip(_ url: URL) throws {
        #if os(macOS)
        var failed: String?
        try PackFS.walk(url.path) { p, _ in
            if removexattr(p, name, XATTR_NOFOLLOW) != 0 && errno != ENOATTR && failed == nil {
                failed = "\(p): \(String(cString: strerror(errno)))"
            }
        }
        if let failed { throw PackRecipeFailure(step: .permission, cause: .no_permission, details: ["reason": "could not remove the download quarantine", "path": failed]) }
        if let left = try remaining(url) {
            throw PackRecipeFailure(step: .permission, cause: .no_permission, details: ["reason": "the download quarantine is still present", "path": left])
        }
        #endif
    }

    /// The first path below `url` that still carries the attribute.
    static func remaining(_ url: URL) throws -> String? {
        #if os(macOS)
        var found: String?
        try PackFS.walk(url.path) { p, _ in
            if found == nil, getxattr(p, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0 { found = p }
        }
        return found
        #else
        return nil
        #endif
    }
}
