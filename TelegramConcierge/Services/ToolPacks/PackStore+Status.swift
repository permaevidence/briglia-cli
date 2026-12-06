import Foundation

// MARK: - Status and the "old" classification (§4.1 "Lifetime", r6-2)
//
// Nothing here deletes a generation. A published generation is "old" when
// NONE of these holds:
//   (1) a live process record in pinned/ names it as selected;
//   (2) the canonical selector, run with the invoking binary's own pins,
//       would select it;
//   (3) it is the base of a recorded venv;
//   (4) it is a dependsOn target of a generation kept by (1)-(3).
// One classification drives status, the removal offers and `remove --old`.

enum PackGenClass: String, Codable, Sendable {
    case kept                  // at least one keep reason
    case old
    case removalInterrupted = "removal-interrupted"
    case installing            // the live attempt's generation
    case unknown               // markerless, not this pin's live attempt (M1b recovery decides)
    case damaged               // .complete present but unreadable or not describing its folder
}

struct PackGenStatus: Equatable {
    var info: PackGenerationInfo
    var pack: String
    var cls: PackGenClass
    var reasons: [String]
    var bytes: Int64
}

/// A parked install attempt (§25.3 item 9): its disk-image attach is
/// unresolved, so its record, generation, scratch and reservation stay.
struct PackParkedStatus: Equatable {
    var pin: String
    var attemptId: String
    /// `attaching`, `attached`, … from its attach state; "unreadable" when
    /// the record or the state cannot be read.
    var attachState: String
}

struct PackStoreStatus {
    var generations: [PackGenStatus]
    var reservations: [(name: String, record: PackReservation?)]
    var refusedPins: [String]
    var parked: [PackParkedStatus] = []
    /// Old versions kept outside the store, per pack: the retired venv of
    /// earlier releases counts as an old python version (§4.2 "Migration").
    var extraOld: [String: Int64] = [:]

    var oldBytes: Int64 { generations.filter { $0.cls == .old }.reduce(0) { $0 + $1.bytes } + extraOld.values.reduce(0, +) }
    /// One `/status` note above about 2 GB of old versions (§4.1, §10).
    static let oldNoteThreshold: Int64 = 2_000_000_000
    var oldNoteNeeded: Bool { oldBytes > Self.oldNoteThreshold }

    /// "Remove the previous <friendly name> (frees N MB)": an offer, never an action.
    func removalOffers(table: PackPinTable) -> [(pack: String, bytes: Int64, text: String)] {
        var byPack: [String: Int64] = extraOld
        for g in generations where g.cls == .old { byPack[g.pack, default: 0] += g.bytes }
        return byPack.keys.sorted().compactMap { pack in
            let bytes = byPack[pack]!
            guard bytes > 0 else { return nil }
            let name = table.pin(pack)?.names["en"] ?? pack
            return (pack: pack, bytes: bytes, text: "Remove the previous \(name) (frees \((bytes + 500_000) / 1_000_000) MB)")
        }
    }
}

extension PackStore {
    /// Every pack folder under the root (names that are valid pack IDs).
    static func packIDs() -> [String] {
        PackFS.names(in: PackStorePaths.root).filter { PackPin.validID($0) && RuntimeFS.kind(PackStorePaths.packDir($0).path) == .directory }
    }

    static func classify(table: PackPinTable, pruneDeadRecords: Bool = false) -> [PackGenStatus] {
        let live = pinnedRecords(pruneDead: pruneDeadRecords)
        let venvs = derivedRecords().map { (record: $0, bases: venvBases($0)) }
        let unreadableVenvRecords = unreadableDerivedRecords()
        var mine = Set<PackGenRef>()
        if let platform = table.platform {
            for pin in table.pins { if let s = select(pin, platform: platform) { mine.insert(s.gen) } }
        }
        var all: [(String, PackGenerationInfo)] = []
        for pack in packIDs() { for g in generations(pack) { all.append((pack, g)) } }

        var reasons: [PackGenRef: [String]] = [:]
        for (_, g) in all {
            guard let ref = g.genRef, g.hasComplete, !g.removing else { continue }
            var r: [String] = []
            for rec in live where rec.selections.values.contains(ref) { r.append("selected by running Briglia pid \(rec.pid)") }
            if mine.contains(ref) { r.append("selected by this Briglia") }
            for v in venvs where v.bases.contains(ref) { r.append("base of venv \(v.record.path)") }
            if ref.pack == "python", let bad = unreadableVenvRecords.first { r.append("an unreadable venv record (derived/\(bad)) may name it") }
            if !r.isEmpty { reasons[ref] = r }
        }
        // (4) dependsOn targets of kept generations, to a fixpoint.
        var changed = true
        while changed {
            changed = false
            for (_, g) in all {
                guard let ref = g.genRef, reasons[ref] != nil, let m = g.marker else { continue }
                for dep in m.dependsOn where reasons[dep] == nil {
                    reasons[dep] = ["needed by \(ref.pack) g\(ref.generation)"]
                    changed = true
                }
            }
        }
        return all.map { pack, g in
            let cls: PackGenClass
            var why: [String] = []
            if g.removing || (g.dir == .absent && !g.hasComplete) {
                cls = .removalInterrupted
            } else if !g.hasComplete {
                cls = liveAttemptGeneration(pack: pack, info: g) ? .installing : .unknown
            } else if g.markerProblem != nil || g.dir != .directory {
                cls = .damaged
                why = [g.markerProblem ?? "the payload folder is missing"]
            } else if let ref = g.genRef, let r = reasons[ref] {
                cls = .kept; why = r
            } else {
                cls = .old
            }
            let bytes = g.dir == .directory
                ? PackFS.diskBytes(PackStorePaths.packDir(pack).appendingPathComponent(g.name, isDirectory: true)) : 0
            return PackGenStatus(info: g, pack: pack, cls: cls, reasons: why, bytes: bytes)
        }
    }

    /// The generation the pin's attempt record names, while its coordinator
    /// is alive (or the install lock is busy).
    static func liveAttemptGeneration(pack: String, info: PackGenerationInfo) -> Bool {
        let probe = PackPinRef(pack: pack, version: info.version, digest: info.pin32)
        guard let a = try? attempt(probe), a.generation == info.generation else { return false }
        if a.coordinator.isAlive { return true }
        if case .busy = PackFlock.take(PackStorePaths.pinFile(probe, "lock"), mode: .exclusive, create: false) { return true }
        return false
    }

    /// Read-only, except that records of processes that are positively gone
    /// are dropped from pinned/ (they describe nothing).
    static func status(table: PackPinTable) -> PackStoreStatus {
        let gens = classify(table: table, pruneDeadRecords: true)
        var refused: [String] = []
        for pack in packIDs() {
            for name in PackFS.names(in: PackStorePaths.packDir(pack)) where name.hasSuffix(".refused") {
                refused.append("\(pack)/\(name.dropLast(".refused".count))")
            }
        }
        var parked: [PackParkedStatus] = []
        for pack in packIDs() {
            for name in PackFS.names(in: PackStorePaths.packDir(pack)) where name.hasSuffix(".parked.d") {
                let stem = String(name.dropLast(".parked.d".count))
                guard let dash = stem.range(of: "-", options: .backwards) else { continue }
                let ref = PackPinRef(pack: pack, version: String(stem[..<dash.lowerBound]), digest: String(stem[dash.upperBound...]))
                let listing = PackRecovery.parkedListing(ref)
                for r in listing.records {
                    let state = (try? PackDiskImage.readState(PackRecovery.scratchDir(ref, attemptId: r.attemptId)))??.state.rawValue ?? "unreadable"
                    parked.append(PackParkedStatus(pin: "\(pack)/\(stem)", attemptId: r.attemptId, attachState: state))
                }
                for id in listing.unreadableIds { parked.append(PackParkedStatus(pin: "\(pack)/\(stem)", attemptId: id, attachState: "unreadable")) }
                if listing.listingFailed != nil { parked.append(PackParkedStatus(pin: "\(pack)/\(stem)", attemptId: "?", attachState: "unreadable")) }
            }
        }
        var st = PackStoreStatus(generations: gens, reservations: reservations(), refusedPins: refused, parked: parked)
        let legacy = PythonPack.retiredLegacyBytes(table)
        if legacy > 0 { st.extraOld[PythonPack.id] = legacy }
        // M2b: previous user Python environments left by a rebuild.
        if PythonPack.applies(table) {
            let envs = PythonUserEnv.oldBytes()
            if envs > 0 { st.extraOld[PythonPack.id, default: 0] += envs }
        }
        return st
    }
}
