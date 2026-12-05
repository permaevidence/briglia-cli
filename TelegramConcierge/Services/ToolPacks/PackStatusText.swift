import Foundation

// MARK: - What `/status`, `briglia doctor`, `briglia-toolchain status` and
// setup-api `packs.status` say about the packs (plan §4.1, §6.4, §7.2)
//
// Read-only: nothing here creates the store, installs or deletes anything
// (status may drop `pinned/` records of processes that are positively gone).

/// Extra `/status` and doctor lines from other parts of the toolchain (the
/// macOS official-apps track adds "last PDF engine"; plan §27). A provider
/// returns no lines when it has nothing to say.
enum PackStatusHooks {
    struct Provider: Sendable {
        var id: String
        var statusLines: @Sendable () -> [String]
        var doctorLines: @Sendable () -> [String]
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var providers: [Provider] = []

    /// Registers (or replaces, by id) a provider.
    static func register(_ p: Provider) {
        lock.lock(); defer { lock.unlock() }
        providers.removeAll { $0.id == p.id }
        providers.append(p)
    }

    static func unregister(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        providers.removeAll { $0.id == id }
    }

    static var all: [Provider] {
        lock.lock(); defer { lock.unlock() }
        return providers
    }
}

enum PackStatusText {
    static func mb(_ b: Int64) -> String {
        b >= 1_000_000_000 ? String(format: "%.1f GB", Double(b) / 1e9) : "\((b + 500_000) / 1_000_000) MB"
    }

    static func name(_ pack: String, _ table: PackPinTable) -> String { table.pin(pack)?.names["en"] ?? pack }

    /// One pack's state in plain words, for `briglia-toolchain status` and
    /// doctor.
    static func stateLine(_ pin: PackPin, table: PackPinTable, owner: PackOwner.Answer? = nil) -> String {
        let head = "\(pin.id) \(pin.version) — \(pin.names["en"] ?? pin.id)"
        if let owner, owner.state == .installing {
            let phase = owner.phase == "waiting_for_network" ? "waiting for a network that is not metered" : (owner.phase ?? "starting")
            return "\(head): installing \(owner.percent ?? 0) % (\(phase))"
        }
        switch PackStore.isReady(pin.id, table: table) {
        case .ready(let sel, let path):
            let size = mb(PackFS.diskBytes(URL(fileURLWithPath: path)))
            return "\(head): ready (g\(sel.gen.generation), \(size)\(sel.viaPrevious ? ", previous version \(sel.gen.version) while the new one installs" : ""))"
        case .distroReady(let found):
            return "\(head): provided by the system (\(found.keys.sorted().joined(separator: ", ")))"
        case .distroMissing(let tools):
            return "\(head): missing system tools \(tools.joined(separator: ", ")) (install them with the package manager)"
        case .notInstalled:
            return "\(head): not installed (installs on first use, or `briglia-toolchain install \(pin.id)`)"
        case .refused:
            return "\(head): REFUSED — a download did not match its fingerprint twice; `briglia-toolchain retry \(pin.id)`"
        case .damaged(let sel, let why):
            return "\(head): damaged (g\(sel.gen.generation): \(why)); `briglia-toolchain fix \(pin.id)`"
        case .unsupported:
            return "\(head): not available on this platform"
        case .unknownPack:
            return "\(head): unknown"
        }
    }

    /// `briglia-toolchain status [pack]`.
    static func toolchainLines(table: PackPinTable, pack: String?, owner: (String) -> PackOwner.Answer? = { _ in nil }) -> [String] {
        var out: [String] = []
        guard let platform = table.platform else { return ["Tool packs are not available on this platform."] }
        let pins = table.pins.filter { pack == nil || $0.id == pack }.filter { $0.platform(platform) != nil }
        if pins.isEmpty { out.append(pack == nil ? "This Briglia carries no tool packs." : "This Briglia has no pack called \(pack!).") }
        for pin in pins { out.append(stateLine(pin, table: table, owner: owner(pin.id))) }
        guard RuntimeFS.kind(PackStorePaths.root.path) != .absent else { return out }
        let st = PackStore.status(table: table)
        let gens = st.generations.filter { pack == nil || $0.pack == pack }
        for g in gens where g.cls == .old { out.append("  old: \(g.pack) \(g.info.name) (\(mb(g.bytes)))") }
        for g in gens where g.cls == .removalInterrupted { out.append("  removal interrupted: \(g.pack) \(g.info.name) — `briglia-toolchain remove \(g.pack)` finishes it") }
        for g in gens where g.cls == .unknown { out.append("  unknown folder: \(g.pack) \(g.info.name) (an unfinished install; the next install of this pack recovers it)") }
        for g in gens where g.cls == .damaged { out.append("  damaged: \(g.pack) \(g.info.name): \(g.reasons.joined(separator: "; "))") }
        for p in st.parked where pack == nil || p.pin.hasPrefix(pack! + "/") {
            out.append("  interrupted disk-image install: \(p.pin) attempt \(p.attemptId) (\(p.attachState)); restarting the Mac resolves it")
        }
        if st.oldBytes > 0 {
            out.append("Old versions: \(mb(st.oldBytes)) in total.")
            for o in st.removalOffers(table: table) where pack == nil || o.pack == pack {
                out.append("  \(o.text): `briglia-toolchain remove \(o.pack) --old`")
            }
        }
        return out
    }

    /// `/status`: empty when there is nothing to say (no store, nothing
    /// installing, refused, interrupted or above the old-version note).
    static func statusLines(table: PackPinTable, owner: PackOwner) -> [String] {
        owner.refreshLaunchersIfDue()
        var out: [String] = []
        for pack in owner.activePacks {
            let a = owner.status(pack)
            guard a.state == .installing else { continue }
            let what = a.phase == "waiting_for_network" ? "waiting for a network that is not metered" : "\(a.percent ?? 0) %"
            out.append("📦 Installing \(name(pack, table)): \(what)")
        }
        if RuntimeFS.kind(PackStorePaths.root.path) != .absent {
            let st = PackStore.status(table: table)
            for r in st.refusedPins {
                let pack = String(r.split(separator: "/").first ?? "")
                out.append("⚠️ Briglia refused a download of \(name(pack, table)) (it did not match its fingerprint twice): `briglia-toolchain retry \(pack)`")
            }
            for g in st.generations where g.cls == .removalInterrupted {
                out.append("⚠️ A removal of \(name(g.pack, table)) was interrupted: `briglia-toolchain remove \(g.pack)` finishes it")
            }
            if !st.parked.isEmpty {
                out.append("⚠️ An interrupted disk-image install is waiting (\(st.parked.count)); restarting the Mac resolves it")
            }
            if st.oldNoteNeeded {
                out.append("🧹 Old tool versions use \(mb(st.oldBytes)): `briglia-toolchain status` lists them")
            }
        }
        for p in PackStatusHooks.all { out += p.statusLines() }
        return out
    }

    /// `briglia doctor`, section "Tool packs".
    static func doctorLines(table: PackPinTable, context: PackLaunchers.Context? = nil) -> [String] {
        var out: [String] = []
        if let problem = PackPinTable.generated.problem { out.append("✖ \(problem) (this Briglia uses no packs)") }
        guard let platform = table.platform else { return out + ["· tool packs: not available on this platform"] }
        out.append("· compiled pins: \(table.pins.count) pack\(table.pins.count == 1 ? "" : "s") for \(platform.rawValue) (table \(table.digest.prefix(12)))")
        out.append("· pack store: \(PackStorePaths.root.path)\(RuntimeFS.kind(PackStorePaths.root.path) == .absent ? " (not created yet)" : "")")
        for pin in table.pins where pin.platform(platform) != nil { out.append("· \(stateLine(pin, table: table))") }
        if let c = context {
            let launcher = c.binDir.appendingPathComponent(PackLaunchers.toolchainCommand)
            let current = FileManager.default.contents(atPath: launcher.path).map { String(decoding: $0, as: UTF8.self) }
            let want = PackLaunchers.toolchainLauncher(binary: c.binary, profile: c.profile, pins: c.table.digest)
            out.append(current == want ? "· launchers: written by this program" : "· launchers: not current (Briglia rewrites them when it starts)")
            #if os(macOS)
            out.append(c.developerToolsMissing
                       ? "· Apple developer tools: not found — Briglia's placeholders answer for git, python3, make and the compilers (nothing opens Apple's dialog)"
                       : "· Apple developer tools: found")
            #endif
        }
        for p in PackStatusHooks.all { out += p.doctorLines() }
        return out
    }

    /// A live install of this pack seen from the store alone (its supervisor
    /// is alive and holds the lock): the progress file it writes.
    static func localProgress(_ pack: String, table: PackPinTable) -> (phase: String, percent: Int)? {
        guard let platform = table.platform, let pin = table.pin(pack), let d = pin.digest(for: platform) else { return nil }
        let ref = PackPinRef(pack: pack, version: pin.version, digest: d)
        guard PackCancel.liveAttempt(ref) != nil else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = FileManager.default.contents(atPath: PackStorePaths.pinFile(ref, "progress").path),
              let p = try? dec.decode(PackProgressRecord.self, from: data) else { return ("starting", 0) }
        let pct = p.total > 0 ? Int(Double(p.bytes) / Double(p.total) * 100) : 0
        return (p.phase, p.phase == "download" ? min(pct, 99) : 99)
    }

    /// setup-api `packs.status` (the Mac app's contract, §4.4).
    static func json(table: PackPinTable, owner: PackOwner?) -> [String: Any] {
        var packs: [[String: Any]] = []
        let platform = table.platform
        for pin in table.pins {
            guard let platform, let pp = pin.platform(platform) else { continue }
            var o: [String: Any] = ["id": pin.id, "version": pin.version, "names": pin.names, "layer": pin.layer, "scope": pin.scope,
                                    "provider": pp.provider.rawValue, "download_bytes": pp.artifacts.reduce(Int64(0)) { $0 + $1.size },
                                    "installed_bytes": pp.installedBytes]
            if let a = owner?.status(pin.id), a.state == .installing {
                o["state"] = "installing"; o["percent"] = a.percent ?? 0; o["phase"] = a.phase ?? "starting"
            } else if let p = localProgress(pin.id, table: table) {
                o["state"] = "installing"; o["percent"] = p.percent; o["phase"] = p.phase
            } else {
                switch PackStore.isReady(pin.id, table: table) {
                case .ready(let sel, _): o["state"] = "ready"; o["generation"] = sel.gen.generation; o["via_previous"] = sel.viaPrevious
                case .distroReady: o["state"] = "ready"
                case .distroMissing(let t): o["state"] = "missing_system_tools"; o["missing"] = t
                case .notInstalled: o["state"] = "not_installed"
                case .refused: o["state"] = "refused"
                case .damaged(_, let why): o["state"] = "damaged"; o["reason"] = why
                case .unsupported, .unknownPack: o["state"] = "unsupported"
                }
            }
            packs.append(o)
        }
        var out: [String: Any] = ["schema": 1, "ok": true, "platform": platform?.rawValue ?? "unsupported",
                                  "table": table.digest, "packs": packs]
        if RuntimeFS.kind(PackStorePaths.root.path) != .absent {
            let st = PackStore.status(table: table)
            out["old_bytes"] = st.oldBytes
            out["old_note"] = st.oldNoteNeeded
            out["removal_offers"] = st.removalOffers(table: table).map { ["pack": $0.pack, "bytes": $0.bytes, "text": $0.text] }
            out["refused"] = st.refusedPins
        }
        return out
    }
}
