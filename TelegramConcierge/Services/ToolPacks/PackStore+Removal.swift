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
        // Plain `remove` first ends every install of this pack: a live one
        // through the cancel handshake (§6.4), a dead one through recovery
        // under its lock (§4.1). `--old` never touches installs.
        if !oldOnly {
            result.items += endInstalls(pack)
            PackRecovery.sweepStaleReservations(except: nil)
        }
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
                result.dependentVenvs += venvs.filter { venvBases($0).contains(gref) }.map(\.path)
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

    /// Every pin of `pack` with an attempt record: live → cancelled and
    /// waited for (≤ 15 s); dead → recovered under its install lock.
    static func endInstalls(_ pack: String) -> [PackRemovalResult.Item] {
        var items: [PackRemovalResult.Item] = []
        var stems: [String] = []
        for name in PackFS.names(in: PackStorePaths.packDir(pack)) {
            for suffix in [".attempt.json", ".parked.d"] where name.hasSuffix(suffix) {
                let stem = String(name.dropLast(suffix.count))
                if !stems.contains(stem) { stems.append(stem) }
            }
        }
        for stem in stems {
            guard let dash = stem.range(of: "-", options: .backwards) else { continue }
            let version = String(stem[..<dash.lowerBound]), pin32 = String(stem[dash.upperBound...])
            guard PackPin.validVersion(version), pin32.count == 32 else { continue }
            let ref = PackPinRef(pack: pack, version: version, digest: pin32)
            let label = "\(stem) (install)"
            func refused(_ cause: PackFailureReport.Cause, _ d: [String: String], _ action: String? = nil) -> PackRemovalResult.Item {
                .init(pack: pack, generation: label, outcome: .refused(.make(pack, ref: ref, step: .removal, cause: cause, details: d,
                                                                                  userAction: action, next: ["briglia-toolchain status \(pack)"])))
            }
            let gen = (try? PackStore.attempt(ref))??.generation
            let outcome: PackCancel.WaitOutcome?
            do { outcome = try PackCancel.cancelAndWait(ref) } catch {
                items.append(refused(.store_error, ["reason": "\(error)"])); continue
            }
            switch outcome {
            case .stopped?, .alreadyComplete?:
                if outcome == .stopped { items.append(.init(pack: pack, generation: label, outcome: .removed(freedBytes: 0))) }
                continue
            case .stoppedRetained(let why, let detail)?:
                // The supervisor says why it kept the attempt (M1b Codex
                // note 3): only an unresolved disk-image attach gets the
                // restart advice; an ordinary cleanup failure does not.
                if why == .attachUnresolved {
                    var d = ["reason": "the install stopped but kept its attempt: a disk-image attach is unresolved"]
                    if let detail { d["attach"] = detail }
                    items.append(refused(.attach_unresolved, d,
                                         "An interrupted disk-image install may still be completing. Restarting the Mac resolves it."))
                } else {
                    items.append(refused(.store_error, ["reason": "the install stopped, but cleaning up after it failed: \(detail ?? "no reason given")",
                                                        "next": "its files stay in place; the next install or `briglia-toolchain remove \(pack)` retries the cleanup"]))
                }
                continue
            case .survivorsUnconfirmed(let pids)?:
                items.append(refused(.survivors_unconfirmed, ["pids": pids.map(String.init).joined(separator: " ")])); continue
            case .pending(let last)?:
                items.append(refused(.cancel_pending, ["last_ack": last])); continue
            case nil:
                break
            }
            // Not running: recover the dead attempt under its lock.
            guard case .acquired(let lock) = PackInstallLock.acquire(ref, timeout: 0) else {
                items.append(refused(.busy_in_use, ["reason": "an install of this version just started"])); continue
            }
            let rec = PackRecovery.recover(lock)
            lock.release()
            if var rep = rec.report {
                rep.pack = pack
                items.append(.init(pack: pack, generation: label, outcome: .refused(rep)))
            } else if !rec.parkedUnresolved.isEmpty {
                // Parked (or still parked): kept whole, never reported removed.
                items.append(refused(.attach_unresolved, ["parked": rec.parkedUnresolved.joined(separator: "; ")],
                                     "An interrupted disk-image install may still be completing. Restarting the Mac resolves it."))
            } else if rec.discardedGeneration != nil || gen != nil {
                items.append(.init(pack: pack, generation: label, outcome: .removed(freedBytes: 0)))
            }
        }
        return items
    }
}
