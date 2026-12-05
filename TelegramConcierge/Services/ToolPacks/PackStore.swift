import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Records beside the payload (§4.1)

/// One exact generation of one pin.
struct PackGenRef: Codable, Equatable, Hashable, Sendable {
    var pack: String
    var version: String
    var digest: String
    var generation: Int
    var pin: PackPinRef { PackPinRef(pack: pack, version: version, digest: digest) }
    init(pin: PackPinRef, generation: Int) {
        pack = pin.pack; version = pin.version; digest = pin.digest; self.generation = generation
    }
}

/// `<gen>.complete`: written last, beside the read-only payload, with the
/// full pin digest, the generation, the members and the self-test result.
struct PackCompleteMarker: Codable, Equatable, Sendable {
    struct SelfTest: Codable, Equatable, Sendable {
        var result: String          // "passed"
        var seconds: Double?
    }
    var format: Int = 1
    var pack: String
    var version: String
    var pinDigest: String
    var generation: Int
    var platform: String
    var members: [PackMember]
    var selfTest: SelfTest
    /// Exact dependency generations baked into this generation (for example
    /// the fonts generation that ffmpeg's `fonts.conf` names). Admission
    /// locks exactly these; a dependency without an entry here is resolved
    /// through the canonical selector.
    var dependsOn: [PackGenRef] = []
    var publishedAt: Date
    /// Not stored: true when this copy was read without its members (the
    /// generation listing; the python pack's marker lists ~16 000 files, and
    /// decoding them on every launcher run cost ~25 ms each, toolchain M2).
    var headerOnly = false

    enum CodingKeys: String, CodingKey {
        case format, pack, version, pinDigest, generation, platform, members, selfTest, dependsOn, publishedAt
    }

    static let headerOnlyKey = CodingUserInfoKey(rawValue: "briglia.pack.markerHeaderOnly")!

    init(format: Int = 1, pack: String, version: String, pinDigest: String, generation: Int, platform: String,
         members: [PackMember], selfTest: SelfTest, dependsOn: [PackGenRef] = [], publishedAt: Date) {
        self.format = format; self.pack = pack; self.version = version; self.pinDigest = pinDigest; self.generation = generation
        self.platform = platform; self.members = members; self.selfTest = selfTest; self.dependsOn = dependsOn; self.publishedAt = publishedAt
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
        pack = try c.decode(String.self, forKey: .pack)
        version = try c.decode(String.self, forKey: .version)
        pinDigest = try c.decode(String.self, forKey: .pinDigest)
        generation = try c.decode(Int.self, forKey: .generation)
        platform = try c.decode(String.self, forKey: .platform)
        selfTest = try c.decode(SelfTest.self, forKey: .selfTest)
        dependsOn = try c.decodeIfPresent([PackGenRef].self, forKey: .dependsOn) ?? []
        publishedAt = try c.decode(Date.self, forKey: .publishedAt)
        headerOnly = (d.userInfo[Self.headerOnlyKey] as? Bool) == true
        guard c.contains(.members) else { throw DecodingError.keyNotFound(CodingKeys.members, .init(codingPath: c.codingPath, debugDescription: "no members")) }
        members = headerOnly ? [] : try c.decode([PackMember].self, forKey: .members)
    }
}

/// `<gen>.removing`, written durably by an explicit removal before it
/// deletes anything (§4.1, §7.2).
struct PackRemovingMarker: Codable, Equatable, Sendable {
    var pid: Int32
    var processStart: UInt64?
    var startedAt: Date
}

/// `<gen>.retired`, written when a repair publishes a newer generation of
/// the same pin (§7.2 `fix`).
struct PackRetiredMarker: Codable, Equatable, Sendable {
    var replacedBy: Int
    var at: Date
}

// MARK: - Inventory of a pack folder

struct PackGenerationInfo: Equatable {
    enum DirKind: Equatable { case directory, absent, other }
    var version: String
    var pin32: String
    var generation: Int
    var dir: DirKind
    var marker: PackCompleteMarker?
    var markerProblem: String?      // present but unreadable, or digest/generation/pack mismatch
    var hasComplete: Bool
    var retired: Bool
    var removing: Bool
    var stem: String { "\(version)-\(pin32)" }
    var name: String { "\(stem)-g\(generation)" }

    /// The full pin, known only from a valid marker.
    var genRef: PackGenRef? {
        guard let m = marker, markerProblem == nil else { return nil }
        return PackGenRef(pin: PackPinRef(pack: m.pack, version: m.version, digest: m.pinDigest), generation: generation)
    }
    /// Published, intact and not marked: what selection may pick.
    var selectable: Bool { dir == .directory && marker != nil && markerProblem == nil && !retired && !removing }
}

enum PackStore {
    static let sidecarSuffixes = ["complete", "retired", "removing", "use", "lsreg", "lsreg-dirty", "lsreg.d"]

    /// Every generation of `pack` visible on disk: payload folders plus
    /// orphaned sidecars (an interrupted removal can leave markers without
    /// a payload, or a payload without `.complete`).
    static func generations(_ pack: String) -> [PackGenerationInfo] {
        let dir = PackStorePaths.packDir(pack)
        let names = PackFS.names(in: dir)
        var keys = Set<String>()
        for n in names {
            if PackStorePaths.parseGeneration(n) != nil { keys.insert(n); continue }
            for s in sidecarSuffixes where n.hasSuffix("." + s) {
                let base = String(n.dropLast(s.count + 1))
                if PackStorePaths.parseGeneration(base) != nil { keys.insert(base) }
            }
        }
        return keys.compactMap { key -> PackGenerationInfo? in
            guard let p = PackStorePaths.parseGeneration(key) else { return nil }
            let base = dir.appendingPathComponent(key)
            let dk: PackGenerationInfo.DirKind
            switch RuntimeFS.kind(base.path) {
            case .directory: dk = .directory
            case .absent: dk = .absent
            default: dk = .other
            }
            var info = PackGenerationInfo(version: p.version, pin32: p.pin32, generation: p.generation, dir: dk,
                                          marker: nil, markerProblem: nil, hasComplete: false,
                                          retired: RuntimeFS.kind(base.path + ".retired") != .absent,
                                          removing: RuntimeFS.kind(base.path + ".removing") != .absent)
            let completeURL = URL(fileURLWithPath: base.path + ".complete")
            if RuntimeFS.kind(completeURL.path) != .absent {
                info.hasComplete = true
                do {
                    if let m = try readMarker(completeURL, headerOnly: true) {
                        info.marker = m
                        if m.pack != pack || m.version != p.version || m.generation != p.generation
                            || !PackPin.validDigest(m.pinDigest) || !m.pinDigest.hasPrefix(p.pin32) {
                            info.markerProblem = "the marker does not describe this folder (pin collision or damage)"
                        }
                    }
                } catch { info.markerProblem = "\(error)" }
            }
            return info
        }.sorted { ($0.stem, $0.generation) < ($1.stem, $1.generation) }
    }

    static func generations(of ref: PackPinRef) -> [PackGenerationInfo] {
        generations(ref.pack).filter { $0.version == ref.version && $0.pin32 == ref.pin32 }
    }

    /// The highest selectable generation of exactly this pin (full digest
    /// must match: a different digest with the same 32-character prefix is a
    /// collision and is never selected).
    static func highestSelectable(_ ref: PackPinRef) -> Int? {
        generations(of: ref).filter { $0.selectable && $0.marker?.pinDigest == ref.digest }.map(\.generation).max()
    }

    // MARK: Canonical selector (§4.1 "Selection", §6.2 item 1)

    struct Selection: Codable, Equatable, Hashable, Sendable {
        var gen: PackGenRef
        var viaPrevious: Bool
    }

    /// Highest valid generation of the binary's own full pin with `.complete`
    /// and neither `.retired` nor `.removing`; `acceptsPrevious` pins only
    /// when the own pin has none ready, in the order the release lists them.
    static func select(_ pin: PackPin, platform: PackPlatform) -> Selection? {
        guard let pp = pin.platform(platform), pp.provider == .private, let digest = pin.digest(for: platform) else { return nil }
        let own = PackPinRef(pack: pin.id, version: pin.version, digest: digest)
        if let g = highestSelectable(own) { return Selection(gen: PackGenRef(pin: own, generation: g), viaPrevious: false) }
        for prev in pp.acceptsPrevious where PackPin.validDigest(prev.digest) && PackPin.validVersion(prev.version) {
            let ref = PackPinRef(pack: pin.id, version: prev.version, digest: prev.digest)
            if let g = highestSelectable(ref) { return Selection(gen: PackGenRef(pin: ref, generation: g), viaPrevious: true) }
        }
        return nil
    }

    static func select(_ id: String, table: PackPinTable) -> Selection? {
        guard let pin = table.pin(id), let platform = table.platform else { return nil }
        return select(pin, platform: platform)
    }

    /// The full marker (members included) of a listed, consistent generation.
    static func marker(_ g: PackGenRef) -> PackCompleteMarker? {
        guard headerMarker(g) != nil else { return nil }
        let url = URL(fileURLWithPath: PackStorePaths.genDir(g.pin, g.generation).path + ".complete")
        guard let m = (try? readMarker(url, headerOnly: false)) ?? nil, m.pinDigest == g.digest, m.generation == g.generation else { return nil }
        return m
    }

    /// The marker without its members, from the generation listing.
    static func headerMarker(_ g: PackGenRef) -> PackCompleteMarker? {
        generations(of: g.pin).first { $0.generation == g.generation && $0.markerProblem == nil }?.marker
    }

    static func readMarker(_ url: URL, headerOnly: Bool) throws -> PackCompleteMarker? {
        switch RuntimeFS.kind(url.path) {
        case .absent: return nil
        case .regular: break
        default: throw RuntimeError("\(url.lastPathComponent) is not a regular file")
        }
        try PackFS.contain(url)
        // Header reads are memoised by the file's identity (device, inode,
        // size, modification time): a published marker is written once by
        // rename and never changed, and any rewrite is a new identity. A
        // launcher run reads the same marker several times (selection,
        // readiness, admission re-validation).
        var st = stat()
        let identity: String? = lstat(url.path, &st) == 0 ? "\(st.st_dev):\(st.st_ino):\(st.st_size):\(PackMarkerCache.mtime(st))" : nil
        if headerOnly, let identity, let hit = PackMarkerCache.get(url.path, identity) { return hit }
        let data = try Data(contentsOf: url)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        dec.userInfo[PackCompleteMarker.headerOnlyKey] = headerOnly
        let m: PackCompleteMarker
        do { m = try dec.decode(PackCompleteMarker.self, from: data) } catch {
            throw RuntimeError("\(url.lastPathComponent) is unreadable: \(error)")
        }
        if headerOnly, let identity { PackMarkerCache.put(url.path, identity, m) }
        return m
    }

    static func isRefused(_ ref: PackPinRef) -> Bool {
        RuntimeFS.kind(PackStorePaths.pinFile(ref, "refused").path) != .absent
    }
}

// MARK: - Readiness (§6.2; local files only, zero model requests)

enum PackReadiness: Equatable {
    case ready(PackStore.Selection, path: String)
    case distroReady([String: String])
    case notInstalled
    case refused(PackPinRef)
    case damaged(PackStore.Selection, String)
    case distroMissing([String])
    case unsupported
    case unknownPack

    var isReady: Bool {
        switch self { case .ready, .distroReady: return true; default: return false }
    }
}

extension PackStore {
    /// Fresh (uncached) readiness. The M1c assistant caches this for at
    /// most 60 s (§6.5); nothing relies on the cache for safety.
    static func isReady(_ id: String, table: PackPinTable) -> PackReadiness {
        guard let pin = table.pin(id) else { return .unknownPack }
        guard let platform = table.platform, let pp = pin.platform(platform) else { return .unsupported }
        switch pp.provider {
        case .unsupported: return .unsupported
        case .distro:
            var found: [String: String] = [:]
            var missing: [String] = []
            for tool in pp.distroBinaries {
                if let p = PlatformBinary.find(tool) { found[tool] = p } else { missing.append(tool) }
            }
            return missing.isEmpty ? .distroReady(found) : .distroMissing(missing)
        case .private:
            break
        }
        guard let digest = pin.digest(for: platform) else { return .unsupported }
        let own = PackPinRef(pack: pin.id, version: pin.version, digest: digest)
        // 1. the canonical selector
        guard let sel = select(pin, platform: platform) else {
            return isRefused(own) ? .refused(own) : .notInstalled
        }
        // 4. no refusal for the selected pin
        if isRefused(sel.gen.pin) { return .refused(sel.gen.pin) }
        if let problem = selectedProblem(sel, pp, ownDigest: digest) { return .damaged(sel, problem) }
        return .ready(sel, path: PackStorePaths.genDir(sel.gen.pin, sel.gen.generation).path)
    }

    /// §6.2 items 1–3 for one chosen generation: a real directory whose
    /// realpath is inside the store, a marker carrying the full digest, and
    /// every member present with its pinned size (the compiled members for
    /// the own pin; the marker's for python and previous pins).
    static func selectedProblem(_ sel: Selection, _ pp: PackPlatformPin, ownDigest: String) -> String? {
        let dir = PackStorePaths.genDir(sel.gen.pin, sel.gen.generation)
        guard RuntimeFS.kind(dir.path) == .directory else { return "the version folder is not a directory" }
        guard let real = realPath(dir.path), let rootReal = realPath(PackStorePaths.root.path),
              real.hasPrefix(rootReal + "/") else { return "the version folder resolves outside the pack store" }
        guard let h = headerMarker(sel.gen), h.pinDigest == sel.gen.digest else {
            return "the .complete marker does not carry this pin's digest"
        }
        return memberProblem(dir: dir.path, members: readinessMembers(sel, pp, ownDigest: ownDigest))
    }

    /// The members §6.2 item 3 checks: the compiled members of the own pin;
    /// for the own pin of a pack whose members are recorded at install (the
    /// python pack, §4.2), the files its launcher commands run (the full
    /// recorded list is checked with hashes at install and by `fix`);
    /// a previous pin's recorded members.
    static func readinessMembers(_ sel: Selection, _ pp: PackPlatformPin, ownDigest: String) -> [PackMember] {
        if sel.gen.digest == ownDigest {
            if !pp.members.isEmpty { return pp.members }
            return pp.commands.map { PackMember(path: $0.member, type: .file) }
        }
        return marker(sel.gen)?.members ?? [PackMember(path: ".complete members unreadable", type: .file)]
    }

    static func realPath(_ p: String) -> String? {
        guard let r = realpath(p, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    static func safeRelative(_ p: String) -> Bool {
        !p.isEmpty && !p.hasPrefix("/") && !p.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }

    /// Existence, type, size and link target of every member (no hashing:
    /// full SHA-256 re-validation runs only at install and on `fix`, §6.2).
    static func memberProblem(dir: String, members: [PackMember]) -> String? {
        for m in members {
            guard safeRelative(m.path) else { return "member path \(m.path) is not a safe relative path" }
            var st = stat()
            let p = dir + "/" + m.path
            guard lstat(p, &st) == 0 else { return "member \(m.path) is missing" }
            let t = st.st_mode & S_IFMT
            switch m.type {
            case .file:
                guard t == S_IFREG else { return "member \(m.path) is not a regular file" }
                if let size = m.size, Int64(st.st_size) != size { return "member \(m.path) has size \(st.st_size), expected \(size)" }
            case .dir:
                guard t == S_IFDIR else { return "member \(m.path) is not a directory" }
            case .symlink:
                guard t == S_IFLNK else { return "member \(m.path) is not a link" }
                if let want = m.linkTarget, RuntimeFS.readLink(URL(fileURLWithPath: p)) != want { return "member \(m.path) points elsewhere" }
            }
        }
        return nil
    }
}

/// Process-wide memo of marker headers, keyed by path and file identity.
enum PackMarkerCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String: (identity: String, marker: PackCompleteMarker)] = [:]

    static func get(_ path: String, _ identity: String) -> PackCompleteMarker? {
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[path], e.identity == identity else { return nil }
        return e.marker
    }

    static func put(_ path: String, _ identity: String, _ m: PackCompleteMarker) {
        lock.lock(); defer { lock.unlock() }
        if entries.count > 512 { entries.removeAll() }
        entries[path] = (identity, m)
    }

    static func mtime(_ st: stat) -> String {
        #if os(Linux)
        return "\(st.st_mtim.tv_sec).\(st.st_mtim.tv_nsec)"
        #else
        return "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
        #endif
    }
}
