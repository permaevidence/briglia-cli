import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - Admission (§4.1 "Admission", r3-1, r4-7)
//
// Every consumer starts through `__pack-run` (M1c) or `withUse { }`:
// 1. resolve the selection of the pack and its full dependsOn closure
//    (exact baked generations where the marker names them);
// 2. LOCK_SH | LOCK_NB on each `<gen>.use`, in pack-ID order;
// 3. re-validate each locked generation (marker present, digest as
//    selected, no `.removing`; `.retired` tolerated only for
//    acceptsPrevious selections);
// 4. on EWOULDBLOCK or a failed re-validation: release ALL locks,
//    re-resolve once, then report busy_removing;
// 5. other errors are reported as themselves;
// 6. the caller runs (or execs) the member while the lease is held.

/// Shared admission locks on every generation of a closure. Released by
/// `release()` or deinit; an `inheritable` lease survives exec.
final class PackUseLease {
    let root: String
    let selections: [String: PackStore.Selection]
    let paths: [String: String]
    private var locks: [PackFlock]
    fileprivate init(root: String, selections: [String: PackStore.Selection], paths: [String: String], locks: [PackFlock]) {
        self.root = root; self.selections = selections; self.paths = paths; self.locks = locks
    }
    var isHeld: Bool { !locks.isEmpty && locks.allSatisfy { $0.fd >= 0 } }
    var descriptors: [Int32] { locks.map(\.fd) }
    func release() { for l in locks { l.release() }; locks.removeAll() }
    deinit { release() }
}

enum PackAdmission {
    case admitted(PackUseLease)
    case notReady(pack: String, PackReadiness)
    case failed(PackFailureReport)
}

extension PackStore {
    /// One resolved entry of a closure.
    struct Resolved: Equatable {
        var pack: String
        var sel: Selection
        var exact: Bool      // fixed by a dependent's marker, not by the selector
    }

    enum Resolution { case ok([Resolved]), notReady(String, PackReadiness), failed(PackFailureReport) }

    /// Every dependsOn edge is checked: an edge with a baked exact generation
    /// requires exactly that one; an edge without uses the canonical
    /// selector. Two edges requiring different generations of one pack fail
    /// with dependency_failed (round-1 review, item 2): a lease never holds
    /// one generation while another edge needs a different one.
    static func resolveClosure(_ id: String, table: PackPinTable) -> Resolution {
        guard let platform = table.platform else { return .notReady(id, .unsupported) }
        var out: [String: Resolved] = [:]
        var pending: [(pack: String, exact: PackGenRef?, from: String?)] = [(id, nil, nil)]
        var distroSeen = Set<String>()
        func depFailed(_ pack: String, _ ref: PackPinRef?, _ why: String, from: String?) -> Resolution {
            .failed(.make(id, ref: ref, step: .dependency, cause: .dependency_failed,
                          details: ["dependency": pack, "needed_by": from ?? id, "reason": why],
                          next: ["briglia-toolchain fix \(from ?? id)", "briglia-toolchain status \(pack)"]))
        }
        while let item = pending.popLast() {
            let pack = item.pack
            guard let pin = table.pin(pack) else { return .notReady(pack, .unknownPack) }
            let resolved: Resolved
            if let exact = item.exact {
                if let why = exactProblem(exact, pin: pin, platform: platform) {
                    return depFailed(pack, exact.pin, "g\(exact.generation), the exact version it was built with: \(why)", from: item.from)
                }
                let own = pin.digest(for: platform)
                resolved = Resolved(pack: pack, sel: Selection(gen: exact, viaPrevious: exact.digest != own), exact: true)
            } else {
                let r = isReady(pack, table: table)
                switch r {
                case .ready(let sel, _): resolved = Resolved(pack: pack, sel: sel, exact: false)
                case .distroReady:
                    // Nothing of Briglia's to lock, but its own dependencies
                    // are still part of the closure (round-2 review, R3).
                    if distroSeen.insert(pack).inserted {
                        for dep in pin.dependsOn { pending.append((dep, nil, pack)) }
                    }
                    continue
                default:
                    return .notReady(pack, r)
                }
            }
            if let prior = out[pack] {
                guard prior.sel.gen == resolved.sel.gen else {
                    return depFailed(pack, resolved.sel.gen.pin,
                                     "two packs need different versions of it (\(prior.sel.gen.version)-\(prior.sel.gen.digest.prefix(16)) g\(prior.sel.gen.generation) and \(resolved.sel.gen.version)-\(resolved.sel.gen.digest.prefix(16)) g\(resolved.sel.gen.generation))",
                                     from: item.from)
                }
                continue
            }
            out[pack] = resolved
            let baked = headerMarker(resolved.sel.gen)?.dependsOn ?? []
            for dep in pin.dependsOn {
                pending.append((dep, baked.first { $0.pack == dep }, pack))
            }
        }
        return .ok(out.values.sorted { $0.pack < $1.pack })
    }

    /// An exact (baked) dependency generation must be a version this binary
    /// accepts for that pack (its own pin or an acceptsPrevious pin), not
    /// refused, published and intact, with every member present (round-1
    /// review, item 3). nil when acceptable.
    static func exactProblem(_ exact: PackGenRef, pin: PackPin, platform: PackPlatform) -> String? {
        guard let pp = pin.platform(platform), pp.provider == .private, let own = pin.digest(for: platform) else {
            return "this platform has no private pin for it"
        }
        let accepted = (exact.digest == own && exact.version == pin.version)
            || pp.acceptsPrevious.contains { $0.digest == exact.digest && $0.version == exact.version }
        guard accepted else { return "this release does not accept that version" }
        if isRefused(exact.pin) { return "that version's download was refused" }
        guard let info = generations(of: exact.pin).first(where: { $0.generation == exact.generation }),
              info.selectable, info.marker?.pinDigest == exact.digest else {
            return "it is missing, retired or being removed"
        }
        return selectedProblem(Selection(gen: exact, viaPrevious: exact.digest != own), pp, ownDigest: own)
    }

    /// Step 3: what a locked generation must still satisfy.
    static func revalidate(_ r: Resolved) -> Bool {
        guard let info = generations(of: r.sel.gen.pin).first(where: { $0.generation == r.sel.gen.generation }) else { return false }
        guard info.dir == .directory, info.hasComplete, info.markerProblem == nil,
              info.marker?.pinDigest == r.sel.gen.digest, !info.removing else { return false }
        if info.retired && !(r.sel.viaPrevious && !r.exact) { return false }
        return true
    }

    static func admit(_ id: String, table: PackPinTable, inheritable: Bool = false) -> PackAdmission {
        for round in 0..<2 {
            let closure: [Resolved]
            switch resolveClosure(id, table: table) {
            case .ok(let c): closure = c
            case .notReady(let p, let r): return .notReady(pack: p, r)
            case .failed(let rep): return .failed(rep)
            }
            var held: [PackFlock] = []
            var contention = false
            for r in closure {            // already sorted by pack ID
                let use = PackStorePaths.genSidecar(r.sel.gen.pin, r.sel.gen.generation, "use")
                switch PackFlock.take(use, mode: .shared, create: false, inheritable: inheritable) {
                case .locked(let f):
                    held.append(f)
                    if !revalidate(r) { contention = true }
                case .busy, .absent:
                    contention = true
                case .failed(let why):
                    for h in held { h.release() }
                    return .failed(.make(r.pack, ref: r.sel.gen.pin, step: .admission, cause: .no_permission,
                                         details: ["error": why]))
                }
                if contention { break }
            }
            if !contention {
                var sels: [String: Selection] = [:]
                var paths: [String: String] = [:]
                for r in closure {
                    sels[r.pack] = r.sel
                    paths[r.pack] = PackStorePaths.genDir(r.sel.gen.pin, r.sel.gen.generation).path
                }
                return .admitted(PackUseLease(root: id, selections: sels, paths: paths, locks: held))
            }
            for h in held { h.release() }
            PackSeams.crash("admission-contention-\(round)")
        }
        return .failed(.make(id, step: .admission, cause: .busy_removing,
                             details: ["reason": "the selected version is being removed or replaced"],
                             next: ["briglia-toolchain status \(id)"]))
    }

    /// In-process consumers: the lease is held for the whole body.
    static func withUse<T>(_ id: String, table: PackPinTable, _ body: (PackUseLease) throws -> T) throws -> T {
        switch admit(id, table: table) {
        case .admitted(let lease):
            defer { lease.release() }
            return try body(lease)
        case .notReady(let p, let r): throw PackStoreError("\(p) is not ready: \(r)")
        case .failed(let rep): throw PackStoreError(rep.json)
        }
    }
}
