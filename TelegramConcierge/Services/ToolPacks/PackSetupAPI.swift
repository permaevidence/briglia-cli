import Foundation

// MARK: - setup-api `packs.ensure` and `packs.remove` (plan §4.4)
//
// `packs.ensure {"pack": id}` asks the running assistant (its owner keeps
// the download going when this process ends) and follows it; with no
// assistant reachable it installs in this process with its own pins.
// Progress lines go to stderr, one JSON object each:
//   {"schema":1,"progress":{"pack":…,"state":"installing","percent":41,…}}
// `packs.remove {"pack": id, "old": bool}` removes through the store's own
// procedure. Pack IDs only.

enum PackSetupAPI {
    static func perform(_ verb: String, _ o: [String: Any], table: PackPinTable = PackPinTable.compiled) -> [String: Any] {
        guard let pack = o["pack"] as? String, PackPin.validID(pack) else {
            return SetupAPICore.errorResponse(code: "bad_pack", message: "`pack` must be a pack ID (for example \"ripgrep\")")
        }
        if verb == "packs.remove" {
            let old = (o["old"] as? Bool) == true
            let c: (cancelled: [String], ended: Bool) = old ? ([], true) : PackToolchainCLI.cancelOwnerJobs(pack)
            let res = PackStore.remove(pack, oldOnly: old, table: table)
            PackRun.notifyOwner(["type": "pack_invalidate", "pack": pack])
            var items: [[String: Any]] = []
            for it in res.items {
                var e: [String: Any] = ["generation": it.generation]
                switch it.outcome {
                case .removed(let b): e["result"] = "removed"; e["freed_bytes"] = b
                case .refused(let rep): e["result"] = "refused"; e["report"] = reportObject(rep)
                case .leftInPlace(let why): e["result"] = "left"; e["reason"] = why
                }
                items.append(e)
            }
            return ["schema": 1, "ok": res.refusedCount == 0 && c.ended, "pack": pack, "items": items, "freed_bytes": res.freedBytes,
                    "cancelled": c.cancelled, "cancel_pending": !c.ended,
                    "dependent_venvs": res.dependentVenvs, "dependent_generations": res.dependentGenerations]
        }
        var last = ""
        let code = PackToolchainCLI.install(pack, retry: (o["retry_refusal"] as? Bool) == true, table: table, emit: { line in
            guard line != last else { return }
            last = line
            let p: [String: Any] = ["schema": 1, "progress": ["pack": pack, "line": line]]
            if let d = try? JSONSerialization.data(withJSONObject: p, options: [.sortedKeys]) {
                FileHandle.standardError.write(d + Data([10]))
            }
        })
        let st = PackStatusText.json(table: table, owner: nil)
        let entry = (st["packs"] as? [[String: Any]])?.first { ($0["id"] as? String) == pack } ?? [:]
        var out: [String: Any] = ["schema": 1, "ok": code == 0, "pack": pack, "state": entry["state"] ?? "unknown"]
        if code != 0, last.hasPrefix("{\"briglia_pack_failure\"") {
            out["report"] = (try? JSONSerialization.jsonObject(with: Data(last.utf8))) ?? last
        } else if code != 0 { out["message"] = last }
        return out
    }

    // MARK: setup-api `packs.setup` (Mac app plan H8)

    /// The packs `packs.setup` asks for: every pack of the `setup` and
    /// `infra` layers that is Briglia's own on this platform.
    static func setupLayerPacks(_ table: PackPinTable) -> [String] {
        guard let platform = table.platform else { return [] }
        return table.pins.filter { ($0.layer == "setup" || $0.layer == "infra") && $0.platform(platform)?.provider == .private }.map(\.id)
    }

    /// Durably marks the setup layer wanted (the marker Briglia's start-up
    /// converges on, so an interrupted first install is finished by the next
    /// start), then asks for each of `setupLayerPacks`, one at a time, through
    /// the pack engine's own owner (the running assistant's when one answers,
    /// else this process's), exactly as `packs.ensure` does. Nothing is
    /// cancelled or removed. Progress goes to stderr, one JSON line per
    /// change: `{"schema":1,"progress":{"pack","state","phase"?,"percent"?,
    /// "eta_seconds"?}}`. The reply lists the requested packs as
    /// `packs.status` reports them, each with its `outcome`: `ready`,
    /// `installing`, `failed` (with `code`) or `user_must_act` (with `text`).
    /// Idempotent: when everything is ready it answers at once.
    static func setupLayer(table: PackPinTable = PackPinTable.compiled,
                           install: ((String, PackPinTable, @escaping (PackOwner.Answer) -> Void) -> Int32)? = nil) -> [String: Any] {
        guard table.platform != nil else {
            return SetupAPICore.errorResponse(code: "unsupported_platform", message: "Briglia has no packs for this computer.")
        }
        // The intent first: an interrupted run is finished by the next start.
        // On a fresh computer the app may ask before Briglia has ever started,
        // so the data folder is made here (owner-only) when it is missing.
        guard (try? PrivateStorage.ensureDirectory(RuntimePaths.dataRoot)) != nil, PythonPack.writeSetupLayerMarker() else {
            return SetupAPICore.errorResponse(code: "setup_marker_failed",
                message: "Briglia could not record that its tools are wanted (\(PythonPack.setupLayerMarker.path)); nothing was asked for.")
        }
        let run = install ?? { pack, t, answers in
            PackToolchainCLI.install(pack, retry: false, table: t, emit: { _ in }, answers: answers)
        }
        var finals: [String: PackOwner.Answer] = [:]
        var lost: Set<String> = []
        for pack in setupLayerPacks(table) {
            var last = ""
            let code = run(pack, table) { a in
                finals[pack] = a
                var p: [String: Any] = ["pack": pack, "state": a.state.rawValue]
                if let phase = a.phase { p["phase"] = phase }
                if let percent = a.percent { p["percent"] = percent }
                if let eta = a.etaSeconds { p["eta_seconds"] = eta }
                guard let d = try? JSONSerialization.data(withJSONObject: ["schema": 1, "progress": p], options: [.sortedKeys]),
                      let line = String(data: d, encoding: .utf8), line != last else { return }
                last = line
                FileHandle.standardError.write(Data((line + "\n").utf8))
            }
            // The running assistant took the request but its answer was lost:
            // not known yet, so not reported as failed (`packs.status` tells).
            if code == PackRun.exitInstalling, finals[pack] == nil { lost.insert(pack) }
        }
        let status = (PackStatusText.json(table: table, owner: nil)["packs"] as? [[String: Any]]) ?? []
        var entries: [[String: Any]] = []
        var allReady = true
        for pack in setupLayerPacks(table) {
            var e = status.first { ($0["id"] as? String) == pack } ?? ["id": pack]
            let outcome = setupOutcome(e, final: finals[pack], answerLost: lost.contains(pack))
            for (k, v) in outcome { e[k] = v }
            if outcome["outcome"] as? String != "ready" { allReady = false }
            entries.append(e)
        }
        return ["schema": 1, "ok": allReady, "marked": true, "packs": entries]
    }

    /// One pack's outcome after its request: the store's state now, the
    /// engine's last answer for why it failed. `code` is the engine's cause
    /// for `failed` and for `user_must_act` alike (a refused download is
    /// retried with `packs.ensure` and `retry_refusal`).
    static func setupOutcome(_ entry: [String: Any], final: PackOwner.Answer?, answerLost: Bool = false) -> [String: Any] {
        let state = entry["state"] as? String ?? "unknown"
        if state == "ready" { return ["outcome": "ready"] }
        if state == "installing" || final?.state == .installing || answerLost { return ["outcome": "installing"] }
        if let report = final?.report {
            if report.userMustAct, let text = report.userAction {
                return ["outcome": "user_must_act", "text": text, "code": report.cause.rawValue]
            }
            return ["outcome": "failed", "code": report.cause.rawValue]
        }
        if state == "missing_system_tools" {
            let missing = (entry["missing"] as? [String]) ?? []
            return ["outcome": "user_must_act", "code": "missing_system_tools",
                    "text": "Install \(missing.joined(separator: ", ")) with this computer's package manager."]
        }
        if let final, final.state != .ready { return ["outcome": "failed", "code": final.state.rawValue] }
        return ["outcome": "failed", "code": state]
    }

    static func reportObject(_ r: PackFailureReport) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(r.json.utf8))) ?? r.json
    }
}
