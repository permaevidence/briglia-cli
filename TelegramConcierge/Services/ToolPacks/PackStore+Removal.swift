import Foundation

// MARK: - Explicit removal (§4.1, §7.2): the ONLY way a pack version is deleted
//
// Per generation:
// 1. the pin's install lock (non-blocking), then LOCK_EX | LOCK_NB on
//    `<gen>.use`; either busy → refused with busy_in_use;
// 2. `<gen>.removing` written durably; from here selection and admission
//    skip the generation, while `.complete` stays (never mistaken for an
//    unfinished install);
// 3. `u+w` restored and the payload deleted;
// 4. `.complete`, then `.retired`, then `.removing`, then `.use` deleted.
// A crash leaves `.removing`: the generation stays skipped, status lists it
// as "removal interrupted", and the next explicit `remove` finishes it.

struct PackRemovalResult: Equatable {
    enum Outcome: Equatable {
        case removed(freedBytes: Int64)
        case refused(PackFailureReport)
        case leftInPlace(String)
    }
    struct Item: Equatable { var pack: String; var generation: String; var outcome: Outcome }
    var items: [Item] = []
    /// Venvs based on a removed generation: they stop working.
    var dependentVenvs: [String] = []
    /// Generations of other packs that were built with a removed one: they
    /// will need `fix` (reinstall) to run again.
    var dependentGenerations: [String] = []

    var freedBytes: Int64 {
        items.reduce(0) { if case .removed(let b) = $1.outcome { return $0 + b }; return $0 }
    }
    var refusedCount: Int { items.filter { if case .refused = $0.outcome { return true }; return false }.count }
}

extension PackStore {
    /// `remove <pack>` deletes every version; `remove <pack> --old` deletes
    /// only what the complete classification calls old (plus removals that
    /// were interrupted). Markerless folders are never deleted here: an
    /// unfinished install belongs to installer recovery (M1b).
    static func remove(_ pack: String, oldOnly: Bool, table: PackPinTable) -> PackRemovalResult {
        var result = PackRemovalResult()
        let classes = classify(table: table).filter { $0.pack == pack }
        let venvs = derivedRecords()
        var allMarkers: [PackCompleteMarker] = []
        for p in packIDs() where p != pack { allMarkers += generations(p).compactMap(\.marker) }

        for g in classes {
            switch g.cls {
            case .installing, .unknown:
                result.items.append(.init(pack: pack, generation: g.info.name,
                                          outcome: .leftInPlace(g.cls == .installing ? "an install is building this version"
                                                                : "unfinished install: installer recovery decides")))
                continue
            case .kept where oldOnly, .damaged where oldOnly:
                continue
            default:
                break
            }
            if oldOnly && g.cls != .old && g.cls != .removalInterrupted { continue }
            // Identity from the folder's validated name only: a marker never
            // redirects the deletion or the locks (round-1 review, item 1).
            let ref = PackPinRef(pack: pack, version: g.info.version, digest: g.info.pin32)
            let outcome = removeGeneration(ref, generation: g.info.generation, pack: pack)
            if case .removed = outcome, let gref = g.info.genRef {
                result.dependentVenvs += venvs.filter { $0.base == gref }.map(\.path)
                result.dependentGenerations += allMarkers.filter { $0.dependsOn.contains(gref) }.map { "\($0.pack) g\($0.generation)" }
            }
            result.items.append(.init(pack: pack, generation: g.info.name, outcome: outcome))
        }
        return result
    }

    static func removeGeneration(_ ref: PackPinRef, generation n: Int, pack: String) -> PackRemovalResult.Outcome {
        func refuse(_ cause: PackFailureReport.Cause, _ why: String) -> PackRemovalResult.Outcome {
            .refused(.make(pack, ref: ref, step: .removal, cause: cause, details: ["generation": "g\(n)", "reason": why],
                           next: ["briglia-toolchain status \(pack)"]))
        }
        // 1. install lock, then .use (fixed order)
        let install: PackInstallLock
        switch PackInstallLock.acquire(ref, timeout: 0) {
        case .acquired(let l): install = l
        case .busy: return refuse(.busy_in_use, "an install or repair of this version is running")
        case .failed(let why): return refuse(.store_error, why)
        }
        defer { install.release() }
        var useLock: PackFlock?
        switch PackFlock.take(PackStorePaths.genSidecar(ref, n, "use"), mode: .exclusive, create: false) {
        case .locked(let f): useLock = f
        case .busy: return refuse(.busy_in_use, "a running program is using this version")
        case .absent: useLock = nil       // nothing can be admitted without it
        case .failed(let why): return refuse(.store_error, why)
        }
        defer { useLock?.release() }
        // macOS registration records (LibreOffice/Chromium packs, §25.3): their
        // cleanup arrives with those packs; until then removal keeps them.
        let lsDirty = PackStorePaths.genSidecar(ref, n, "lsreg-dirty")
        let lsRuns = PackStorePaths.genSidecar(ref, n, "lsreg.d")
        if RuntimeFS.kind(lsDirty.path) != .absent || !PackFS.names(in: lsRuns).isEmpty {
            return refuse(.lsreg_cleanup_failed, "app registration records are present; they must be cleaned up first")
        }
        let dir = PackStorePaths.genDir(ref, n)
        let bytes = RuntimeFS.kind(dir.path) == .directory ? PackFS.diskBytes(dir) : 0
        do {
            // 2. durable .removing before anything is deleted
            let removing = PackStorePaths.genSidecar(ref, n, "removing")
            if RuntimeFS.kind(removing.path) == .absent {
                let me = PackProcessRef.current
                try PackFS.writeJSON(PackRemovingMarker(pid: me.pid, processStart: me.start, startedAt: Date()), removing)
            }
            PackSeams.crash("after-removing-marker")
            // 3. the payload
            try PackFS.removeTree(dir)
            PackSeams.crash("after-payload-deleted")
            // 4. markers, .removing last but one, .use last
            try PackFS.unlinkFile(PackStorePaths.genSidecar(ref, n, "complete"))
            PackSeams.crash("after-complete-deleted")
            try PackFS.unlinkFile(PackStorePaths.genSidecar(ref, n, "retired"))
            try PackFS.unlinkFile(removing)
            if RuntimeFS.kind(lsRuns.path) == .directory { _ = rmdir(lsRuns.path) }
            try PackFS.unlinkFile(PackStorePaths.genSidecar(ref, n, "lsreg"))
            try PackFS.unlinkFile(PackStorePaths.genSidecar(ref, n, "use"))
        } catch {
            return refuse(.store_error, "\(error)")
        }
        return .removed(freedBytes: bytes)
    }
}
