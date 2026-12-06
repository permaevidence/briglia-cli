import Foundation
#if os(macOS)
import AppKit
#endif

// MARK: - Detection by bundle id and verified publisher (plan §26.2)

struct MacAppCandidate: Codable, Equatable, Sendable {
    /// Where it was found (`/Applications/Google Chrome.app`, …).
    var path: String
    /// The bundle actually validated (symlinks resolved).
    var bundle: String
    var version: String
    /// `<bundle>/Contents/MacOS/<CFBundleExecutable>`: what Briglia executes
    /// directly (never `open`, never LaunchServices, §26.4).
    var executable: String
    /// "applications" (`/Applications`), "user-applications"
    /// (`~/Applications`) or "launchservices".
    var source: String
    /// Code directory hash of the validated main executable: every launch
    /// must run exactly this code (checked on the suspended process).
    var cdhash: String
    /// The requirement it was validated against (the same is required of
    /// the running process).
    var requirement: String
    /// Files of the bundle's own `__pycache__` bytecode that deviate from
    /// its resource seal (§32.13); nil when the seal holds as shipped.
    var toleratedBytecode: Int? = nil
}

struct MacAppRejection: Codable, Equatable, Sendable {
    var path: String
    var reason: String
    var status: Int32?
}

struct MacAppDetection: Codable, Equatable, Sendable {
    var app: MacAppID
    var selected: MacAppCandidate?
    var valid: [MacAppCandidate]
    /// Copies that were found but are never used and never touched:
    /// wrong publisher, broken signature, a folder with the right name only.
    var rejected: [MacAppRejection]
    var checkedAt: Date
}

enum MacAppDetector {
    /// Only LibreOffice may deviate from its resource seal by bytecode its
    /// own Python wrote (§32.13); Briglia's LibreOffice launches carry the
    /// Python safeguards. Chrome and any other app keep the strict seal.
    static func toleratesBytecode(_ id: MacAppID) -> Bool { id == .libreoffice }

    static let cacheSeconds: TimeInterval = 60

    // MARK: Candidates

    struct Location: Equatable { var path: String; var source: String }

    /// `/Applications/<App>.app`, `~/Applications/<App>.app`, then every path
    /// LaunchServices returns for the bundle id, in that order, de-duplicated
    /// by resolved path.
    static func candidateLocations(_ spec: MacAppSpec) -> [Location] {
        var out: [Location] = []
        let seam = MacAppSeams.overrides
        if let roots = seam?.roots {
            for (i, r) in roots.enumerated() {
                out.append(Location(path: (r as NSString).appendingPathComponent(spec.bundleName),
                                    source: i == 0 ? "applications" : "user-applications"))
            }
        } else {
            out.append(Location(path: "/Applications/" + spec.bundleName, source: "applications"))
            out.append(Location(path: userApplicationsDir() + "/" + spec.bundleName, source: "user-applications"))
        }
        if seam?.launchServices ?? true {
            for p in launchServicesPaths(spec.bundleId) { out.append(Location(path: p, source: "launchservices")) }
        }
        var seen = Set<String>()
        return out.filter { loc in
            let key = realPath(loc.path) ?? loc.path
            return seen.insert(key).inserted
        }
    }

    /// The real home's Applications folder (getpwuid, not `$HOME`).
    static func userApplicationsDir() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir) + "/Applications"
        }
        return NSHomeDirectory() + "/Applications"
    }

    static func launchServicesPaths(_ bundleId: String) -> [String] {
        #if os(macOS)
        return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleId).map { $0.path }
        #else
        return []
        #endif
    }

    static func realPath(_ p: String) -> String? {
        guard let r = realpath(p, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    // MARK: One candidate

    enum Examined: Equatable { case valid(MacAppCandidate), rejected(MacAppRejection), absent }

    /// `afterFileReads` is a test hook (selftest only): it runs between the
    /// cheap file checks and the signature check.
    static func examine(_ loc: Location, spec: MacAppSpec, afterFileReads: (() -> Void)? = nil) -> Examined {
        guard RuntimeFS.kind(loc.path) != .absent else { return .absent }
        guard let real = realPath(loc.path), RuntimeFS.kind(real) == .directory else {
            return .rejected(MacAppRejection(path: loc.path, reason: "not an application folder"))
        }
        let plistURL = URL(fileURLWithPath: real + "/Contents/Info.plist")
        guard RuntimeFS.kind(plistURL.path) == .regular, let data = try? Data(contentsOf: plistURL),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return .rejected(MacAppRejection(path: loc.path, reason: "no readable Info.plist"))
        }
        guard (info["CFBundleIdentifier"] as? String) == spec.bundleId else {
            return .rejected(MacAppRejection(path: loc.path, reason: "bundle id is not \(spec.bundleId)"))
        }
        guard let exeName = info["CFBundleExecutable"] as? String, !exeName.isEmpty, !exeName.contains("/"),
              exeName != ".", exeName != ".." else {
            return .rejected(MacAppRejection(path: loc.path, reason: "no valid CFBundleExecutable"))
        }
        let exe = real + "/Contents/MacOS/" + exeName
        guard RuntimeFS.kind(exe) == .regular, access(exe, X_OK) == 0 else {
            return .rejected(MacAppRejection(path: loc.path, reason: "the app's executable is missing or not executable"))
        }
        guard let version = info["CFBundleShortVersionString"] as? String, MacAppVersion.parse(version) != nil else {
            return .rejected(MacAppRejection(path: loc.path, reason: "no readable version"))
        }
        afterFileReads?()
        #if os(macOS)
        var check = MacCodeCheck.validate(real, requirement: spec.requirement, depth: .deep)
        var tolerated = 0
        if !check.ok, check.status == errSecCSBadResource, Self.toleratesBytecode(spec.id) {
            // §32.13: a genuine LibreOffice whose own Python wrote bytecode
            // into it. Only LibreOffice: its launches carry the Python
            // safeguards; every other app keeps the strict seal (Codex r1, P2).
            let alt = MacCodeCheck.validateToleratingBytecode(real, requirement: spec.requirement)
            if alt.0.ok { check = alt.0; tolerated = alt.tolerated } else {
                return .rejected(MacAppRejection(path: loc.path, reason: "signature check failed: \(check.message); \(alt.0.message)", status: check.status))
            }
        }
        guard check.ok else {
            return .rejected(MacAppRejection(path: loc.path, reason: "signature check failed: \(check.message)", status: check.status))
        }
        // Version, bundle id, executable and hash all come from the one
        // validated code object; the earlier file reads only filter. Any
        // disagreement means the app changed during detection.
        guard let cdhash = check.cdhash, check.bundleId == spec.bundleId, check.version == version,
              let mainExe = check.mainExecutable, realPath(mainExe) == realPath(exe) else {
            return .rejected(MacAppRejection(path: loc.path, reason: "the app changed during detection (try again)"))
        }
        return .valid(MacAppCandidate(path: loc.path, bundle: real, version: version, executable: exe, source: loc.source,
                                      cdhash: cdhash, requirement: spec.requirement, toleratedBytecode: tolerated > 0 ? tolerated : nil))
        #else
        return .rejected(MacAppRejection(path: loc.path, reason: "official apps are used on macOS only"))
        #endif
    }

    // MARK: Detection

    static func detect(_ id: MacAppID) -> MacAppDetection {
        let spec = MacAppSpec.compiled(id)
        var valid: [MacAppCandidate] = []
        var rejected: [MacAppRejection] = []
        #if os(macOS)
        for loc in candidateLocations(spec) {
            switch examine(loc, spec: spec) {
            case .valid(let c): valid.append(c)
            case .rejected(let r): rejected.append(r)
            case .absent: break
            }
        }
        #endif
        return MacAppDetection(app: id, selected: highest(valid), valid: valid, rejected: rejected, checkedAt: Date())
    }

    /// The highest `CFBundleShortVersionString` wins; on a tie, the earlier
    /// location (system, then user, then LaunchServices).
    static func highest(_ valid: [MacAppCandidate]) -> MacAppCandidate? {
        var best: MacAppCandidate?
        for c in valid {
            guard let b = best else { best = c; continue }
            if MacAppVersion.compare(c.version, b.version) == .orderedDescending { best = c }
        }
        return best
    }

    // MARK: Cache (at most 60 s, like pack readiness §6.2)

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [MacAppID: MacAppDetection] = [:]

    static func cached(_ id: MacAppID, now: Date = Date()) -> MacAppDetection {
        cacheLock.lock()
        if let hit = cache[id], now.timeIntervalSince(hit.checkedAt) < cacheSeconds, now >= hit.checkedAt {
            cacheLock.unlock(); return hit
        }
        cacheLock.unlock()
        let fresh = detect(id)
        cacheLock.lock(); cache[id] = fresh; cacheLock.unlock()
        return fresh
    }

    static func invalidate(_ id: MacAppID? = nil) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let id { cache.removeValue(forKey: id) } else { cache.removeAll() }
    }
}

// MARK: - Versions and safe minimums (§26.6)

enum MacAppVersion {
    /// Dotted decimal only (`158.0.8127.108`, `26.8.3.1`).
    static func parse(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 6 else { return nil }
        var out: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 9, p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p) else { return nil }
            out.append(n)
        }
        return out
    }

    /// Missing components count as 0; an unparseable version is lowest.
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        guard let x = parse(a) else { return parse(b) == nil ? .orderedSame : .orderedAscending }
        guard let y = parse(b) else { return .orderedDescending }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

enum MacAppFloors {
    /// The minimum safe version comes from the signed advisory file (M6).
    /// Until that lands no floor is known in a release build.
    static func floor(_ id: MacAppID) -> String? {
        MacAppSeams.overrides?.floors?[id.rawValue]
    }

    /// One notice for `/status`, doctor and the skill output. Briglia still
    /// uses the user's app (owner: use theirs) and never updates it.
    static func notice(_ c: MacAppCandidate, app: MacAppID, italian: Bool = false) -> String? {
        guard let floor = floor(app), MacAppVersion.compare(c.version, floor) == .orderedAscending else { return nil }
        let name = MacAppSpec.compiled(app).displayName
        return italian
            ? "Il tuo \(name) \(c.version) è più vecchio della versione minima sicura \(floor); aggiornalo."
            : "Your \(name) \(c.version) is older than the safe minimum \(floor); please update it."
    }
}
