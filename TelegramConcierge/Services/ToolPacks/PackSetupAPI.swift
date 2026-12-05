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

    static func reportObject(_ r: PackFailureReport) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(r.json.utf8))) ?? r.json
    }
}
