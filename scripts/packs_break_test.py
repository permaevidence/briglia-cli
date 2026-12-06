#!/usr/bin/env python3
"""Planted bugs for the pack store (toolchain plan v7.1 §11.5, milestone M1a).

Each mutation edits ONE source location, rebuilds incrementally, runs
`briglia __packs-selftest --only <group>` and requires the witness check to
fail (judged by break_matcher: `✖ <ID> ` must appear; a `✖ SETUP-` line makes
the run inconclusive). The file is restored afterwards, also on error or
Ctrl-C. Local review tool (one debug rebuild per break): run it under
~/Desktop/briglia-app/tools/heavy.sh with a `tc-` label.

Usage: packs_break_test.py [--only P3,P7] [--list]
"""
import argparse
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import break_matcher  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
BIN = ROOT / ".build" / "debug" / "briglia"
T = "TelegramConcierge/Services/ToolPacks/"
PATHS, LOCKS, STORE, INST, ADM, REC, STAT, REM = (T + "PackStorePaths.swift", T + "PackLocks.swift", T + "PackStore.swift",
                                                 T + "PackStore+Install.swift", T + "PackStore+Admission.swift",
                                                 T + "PackStore+Records.swift", T + "PackStore+Status.swift",
                                                 T + "PackStore+Removal.swift")
RUN, OWN, LCH, CLT, TCL, STX, OST, SAPI, PIN = (T + "PackRun.swift", T + "PackOwner.swift", T + "PackLaunchers.swift", T + "PackCLT.swift",
                                              T + "PackToolchainCLI.swift", T + "PackStatusText.swift", T + "PackOwnerStartup.swift",
                                              T + "PackSetupAPI.swift", T + "PackPin.swift")
PLAT = "TelegramConcierge/Utilities/PlatformCompat.swift"
PYR, PYP, QSE = (T + "PackPython.swift", T + "PythonPack.swift", "TelegramConcierge/CLI/QuickSetup/QuickSetupEnvironment.swift")
PUE, BASH = T + "PythonUserEnv.swift", "TelegramConcierge/Services/BashTools.swift"
PRT, RCMD = ("TelegramConcierge/Services/PythonRuntime.swift", "TelegramConcierge/CLI/RuntimeCommands.swift")
INS = T + "PackInstaller.swift"
ARC, DL, EXT, WRK, SUP, RCV, CAN, DMG = (T + "PackArchive.swift", T + "PackDownload.swift", T + "PackExtract.swift", T + "PackWorkers.swift",
                                        T + "PackSupervisor.swift", T + "PackRecovery.swift", T + "PackCancel.swift", T + "PackDiskImage.swift")

# (id, label, witness check, selftest group filter, file, [(old, new)])
MUTATIONS = [
    ("P1", ".complete written inside the payload", "TC13", "marker placement", INST,
     [("        try PackFS.makeReadOnly(dir)\n", "        try PackFS.writeJSON(marker, dir.appendingPathComponent(\".complete\"))\n        try PackFS.makeReadOnly(dir)\n"),
      ('        try PackFS.writeJSON(marker, URL(fileURLWithPath: base + ".complete"))\n', "")]),
    ("P2", "an automatic deletion path (status deletes old generations)", "TC47", "no automatic", STAT,
     [("        let gens = classify(table: table, pruneDeadRecords: true)\n",
       "        let gens = classify(table: table, pruneDeadRecords: true)\n"
       "        for g in gens where g.cls == .old { _ = removeGeneration(PackPinRef(pack: g.pack, version: g.info.version, digest: g.info.pin32), generation: g.info.generation, pack: g.pack) }\n")]),
    ("P3", "remove ignores the install lock", "TC31", "explicit removal", REM,
     [("        let install: PackInstallLock\n        switch PackInstallLock.acquire(ref, timeout: 0) {\n"
       "        case .acquired(let l): install = l\n"
       "        case .busy: return refuse(.busy_in_use, \"an install or repair of this version is running\")\n"
       "        case .failed(let why): return refuse(.store_error, why)\n        }\n        defer { install.release() }\n", "")]),
    ("P4", "remove ignores .use", "TC31", "explicit removal", REM,
     [('        case .busy: return refuse(.busy_in_use, "a running program is using this version")',
       '        case .busy: useLock = nil')]),
    ("P5", "remove deletes .complete before writing .removing", "TC35", "interrupted removal", REM,
     [("            // 2. durable .removing before anything is deleted\n",
       "            // 2. durable .removing before anything is deleted\n            try PackFS.unlinkFile(PackStorePaths.genSidecar(ref, n, \"complete\"))\n")]),
    ("P6", "recovery deletes a folder that has .complete or .removing", "TC36", "installer recovery", INST,
     [('        guard RuntimeFS.kind(base + ".complete") == .absent, RuntimeFS.kind(base + ".removing") == .absent else {\n'
       '            throw PackStoreError("g\\(a.generation) has a .complete or .removing marker: recovery never deletes it")\n        }\n', "")]),
    ("P7", "recovery deletes a folder its own attempt does not name", "TC36", "installer recovery", INST,
     [("        let base = PackStorePaths.genDir(ref, a.generation).path\n",
       "        let base = PackStorePaths.genDir(ref, generations(of: ref).filter { !$0.hasComplete && !$0.removing }.map(\\.generation).max() ?? a.generation).path\n")]),
    ("P8", "isReady accepts a .removing generation (not the canonical selector)", "TC21", "publication", STORE,
     [("        guard let sel = select(pin, platform: platform) else {",
       "        guard let sel = select(pin, platform: platform) ?? generations(of: own).filter({ $0.hasComplete && $0.markerProblem == nil }).map({ Selection(gen: PackGenRef(pin: own, generation: $0.generation), viaPrevious: false) }).last else {")]),
    ("P9", "a fallback-selected generation classified old", "TC39", "old classification", STAT,
     [("            for pin in table.pins { if let s = select(pin, platform: platform) { mine.insert(s.gen) } }",
       "            for pin in table.pins { if let s = select(pin, platform: platform), !s.viaPrevious { mine.insert(s.gen) } }")]),
    ("P10", "generation numbers reused (high-water ignored)", "TC10", "generation allocation", INST,
     [("        let n = try highWater(ref) + 1\n", "        let n = (generations(of: ref).map(\\.generation).max() ?? 0) + 1\n")]),
    ("P11", "the install-lock descriptor without O_CLOEXEC", "TC51", "refusal disk", LOCKS,
     [("        if !inheritable { flags |= O_CLOEXEC }\n", "")]),
    ("P12", "test seams honoured without -dev", "TC7", "identity", PATHS,
     [('    static func honoured(version: String) -> Bool { version.hasSuffix("-dev") }',
       '    static func honoured(version: String) -> Bool { true }')]),
    ("P13", "refusal checked only by the install function (not readiness)", "TC48", "refusal disk", STORE,
     [("        if isRefused(sel.gen.pin) { return .refused(sel.gen.pin) }\n", ""),
      ("            return isRefused(own) ? .refused(own) : .notInstalled", "            return .notInstalled")]),
    ("P14", "re-validation tolerates .removing", "TC29", "admission", ADM,
     [("              info.marker?.pinDigest == r.sel.gen.digest, !info.removing else { return false }",
       "              info.marker?.pinDigest == r.sel.gen.digest else { return false }")]),
    ("P15", "re-validation tolerates .retired for the own pin", "TC29", "admission", ADM,
     [("        if info.retired && !(r.sel.viaPrevious && !r.exact) { return false }\n", "")]),
    ("P16", "admission locks only the requested pack (not its dependsOn closure)", "TC25", "admission", ADM,
     [("            for dep in pin.dependsOn {\n                pending.append((dep, baked.first", "            for dep in [String]() {\n                pending.append((dep, baked.first")]),
    ("P17", "a baked dependency generation ignored (selector used instead)", "TC25", "admission", ADM,
     [("                pending.append((dep, baked.first { $0.pack == dep }, pack))", "                pending.append((dep, nil, pack))")]),
    ("P18", "the disk check ignores live reservations", "TC49", "refusal disk", REC,
     [("        let reserved = all.reduce(Int64(0)) { $0 + $1.record!.peakBytes }", "        let reserved: Int64 = 0")]),
    ("P19", "removal ignores app-registration records", "TC33", "explicit removal", REM,
     [("        if RuntimeFS.kind(lsDirty.path) != .absent || !PackFS.names(in: lsRuns).isEmpty {",
       "        if false {")]),
    ("P20", "classification ignores live process records", "TC40", "old classification", STAT,
     [("            for rec in live where rec.selections.values.contains(ref) {",
       "            for rec in [PackPinnedRecord]() where rec.selections.values.contains(ref) {")]),
    ("P21", "classification ignores recorded venv bases", "TC42", "old classification", STAT,
     [("            for v in venvs where v.bases.contains(ref) {", "            for v in venvs where v.bases.isEmpty && v.bases.contains(ref) {")]),
    ("P22", "classification ignores dependsOn targets of kept generations", "TC43", "old classification", STAT,
     [("        var changed = true\n", "        var changed = false\n")]),
    ("P23", "a pin collision is selected (full digest not compared)", "TC17", "publication", STORE,
     [("generations(of: ref).filter { $0.selectable && $0.marker?.pinDigest == ref.digest }",
       "generations(of: ref).filter { $0.selectable }")]),
    ("P24", "the payload is not made read-only", "TC13", "marker placement", INST,
     [("        try PackFS.makeReadOnly(dir)\n", "")]),
    ("P25", "allocation overwrites an unrecovered attempt", "TC9", "generation allocation", INST,
     [("        if let stale = try unrecoveredAttempt(ref) {\n            throw PackStoreError(\"install attempt",
       "        if false, let stale = try unrecoveredAttempt(ref) {\n            throw PackStoreError(\"install attempt")]),
    ("P26", "a malformed high-water mark read as absent", "TC12", "generation allocation", INST,
     [("        guard let hw = try PackFS.readJSON(PackHighWater.self, PackStorePaths.pinFile(ref, \"generation\")) else { return seen }",
       "        guard let hw = (try? PackFS.readJSON(PackHighWater.self, PackStorePaths.pinFile(ref, \"generation\"))) ?? nil else { return seen }")]),
    ("P27", "containment not checked", "TC6", "identity", PATHS,
     [("        var root = PackStorePaths.root.path\n        while root.count > 1 && root.hasSuffix(\"/\") { root.removeLast() }\n        let path = url.path\n        guard path.hasPrefix(root + \"/\")",
       "        if url.path.count >= 0 { return }\n        var root = PackStorePaths.root.path\n        while root.count > 1 && root.hasSuffix(\"/\") { root.removeLast() }\n        let path = url.path\n        guard path.hasPrefix(root + \"/\")")]),
    ("P28", "admission proceeds when .use is missing", "TC28", "admission", ADM,
     [("                case .busy, .absent:\n                    contention = true", "                case .busy:\n                    contention = true\n                case .absent:\n                    break")]),
    ("P29", "remove --old deletes kept generations", "TC44", "old classification", REM,
     [("            case .kept where oldOnly, .damaged where oldOnly:\n                continue\n", ""),
      ("            if oldOnly && g.cls != .old && g.cls != .removalInterrupted { continue }\n", "")]),
    ("P30", "recovery's guard ignores .removing", "TC36", "installer recovery", INST,
     [('        guard RuntimeFS.kind(base + ".complete") == .absent, RuntimeFS.kind(base + ".removing") == .absent else {\n            throw PackStoreError("g\\(a.generation) has a .complete',
       '        guard RuntimeFS.kind(base + ".complete") == .absent else {\n            throw PackStoreError("g\\(a.generation) has a .complete')]),
    ("P31", "removal deletes markerless folders", "TC34", "explicit removal", REM,
     [("            case .installing, .unknown:\n", "            case .installing:\n")]),
    ("P32", "an inheritable lease still closes on exec", "TC26", "admission", ADM,
     [("                switch PackFlock.take(use, mode: .shared, create: false, inheritable: inheritable) {",
       "                switch PackFlock.take(use, mode: .shared, create: false, inheritable: false) {")]),
    ("P33", "removal identity taken from the marker (a damaged marker redirects it)", "TC53", "round one removal", REM,
     [("            let ref = PackPinRef(pack: pack, version: g.info.version, digest: g.info.pin32)",
       "            let ref = PackPinRef(pack: pack, version: g.info.version, digest: g.info.marker?.pinDigest ?? g.info.pin32)")]),
    ("P34", "conflicting dependency edges: the first one wins silently", "TC54", "round one dependency", ADM,
     [("                guard prior.sel.gen == resolved.sel.gen else {", "                guard true else {")]),
    ("P35", "a baked dependency not checked against the accepted pins", "TC55", "round one exact", ADM,
     [("        guard accepted else { return \"this release does not accept that version\" }\n", "")]),
    ("P36", "a baked dependency's refusal ignored", "TC55", "round one exact", ADM,
     [("        if isRefused(exact.pin) { return \"that version's download was refused\" }\n", "")]),
    ("P37", "a baked dependency's members not checked", "TC55", "round one exact", ADM,
     [("        return selectedProblem(Selection(gen: exact, viaPrevious: exact.digest != own), pp, ownDigest: own)",
       "        return nil")]),
    ("P38", "an unreadable reservation counts zero", "TC50", "round one venv", REC,
     [("        let all = reservations()\n", "        let all = reservations().filter { $0.record != nil }\n")]),
    ("P39", "a symlinked store root lists nothing", "TC56", "round one linked", PATHS,
     [("        case .symlink:\n            // Only the store root itself may be a link", "        case .symlink where false:\n            // Only the store root itself may be a link")]),
    ("P40", "a venv record protects only a real directory (links and inspection failures drop it)", "TC57", "round one venv", REC,
     [("            if lstat(r.path, &st) != 0 && (errno == ENOENT || errno == ENOTDIR) { return nil }",
       "            if lstat(r.path, &st) != 0 || (st.st_mode & S_IFMT) != S_IFDIR { return nil }")]),
    ("P41", "an unreadable venv record keeps nothing", "TC57", "round one venv", STAT,
     [("            if ref.pack == \"python\", let bad = unreadableVenvRecords.first {", "            if false, let bad = unreadableVenvRecords.first {")]),
    # --- M1b (install) ---
    ("P42", "refusal not checked by the supervisor (a refused pin downloads again)", "TB49", "download hash refusal", SUP,
     [("            if refused {\n", "            if refused && request.retryRefusal {\n")]),
    ("P43", "a wrong declared size reported as tampering", "TB38", "download size first", DL,
     [('            d["bytes_expected"] = "\\(expected)"; d["bytes_received"] = "0"; d["declared_length"] = "\\(declared)"\n            fail(.init(cause: .network_blocked',
       '            d["bytes_expected"] = "\\(expected)"; d["bytes_received"] = "0"; d["declared_length"] = "\\(declared)"\n            fail(.init(cause: .hash_mismatch')]),
    ("P44", "a text/html answer accepted", "TB37", "download size first", DL,
     [('        if type.hasPrefix("text/html") {', '        if type.hasPrefix("text/never") {')]),
    ("P45", "bytes beyond the pinned size not aborted", "TB39", "download size first", DL,
     [("        if received > expected {", "        if received > expected + (1 << 24) {")]),
    ("P46", "the hash not compared before extraction", "TB48", "download hash refusal", DL,
     [("                if sha == artifact.sha256.lowercased() { return .verified(file, usedURL: url) }",
       "                if !sha.isEmpty { return .verified(file, usedURL: url) }")]),
    ("P47", "a hint address accepted for an unknown fingerprint", "TB52", "address hints", DL,
     [("        for h in hints where h.sha256.lowercased() == artifact.sha256.lowercased() {", "        for h in hints {")]),
    ("P48", "the refusal cleared without retry", "TB49", "download hash refusal", SUP,
     [("                guard request.retryRefusal else {", "                guard request.retryRefusal || true else {")]),
    ("P49", "an escaping link kept after extraction (post-walk)", "TB117", "extraction hostile", EXT,
     [("                      PackArchivePath.linkStaysInside(member: rel, target: t, links: links, foldCase: PackListingRules.foldCase) else {",
       "                      PackArchivePath.linkStaysInside(member: rel, target: t, links: links, foldCase: PackListingRules.foldCase) || true else {")]),
    ("P50", "a deb conflict ignored", "TB74", "extraction zip and deb", EXT,
     [("                guard same else {", "                guard same || true else {")]),
    ("P51", "a member below a link allowed", "TB66", "extraction hostile", ARC,
     [("                if links.contains(PackArchivePath.collisionKey(prefix, foldCase: foldCase)) {",
       "                if links.contains(PackArchivePath.collisionKey(prefix, foldCase: foldCase)) && false {")]),
    ("P52", "the payload not compared with its pinned members", "TB60", "extraction", SUP,
     [("        if !pp.members.isEmpty {\n            let actual", "        if pp.members.isEmpty {\n            let actual")]),
    ("P53", "quarantine not stripped from the payload before execution", "TB62b", "extraction quarantine", EXT,
     [("            if removexattr(p, name, XATTR_NOFOLLOW) != 0 && errno != ENOATTR && failed == nil {",
       "            if false && removexattr(p, name, XATTR_NOFOLLOW) != 0 && errno != ENOATTR && failed == nil {")]),
    ("P54", "a worker released before its group is recorded", "TB83", "workers", WRK,
     [("        do {\n            try PackSupervisorRecords.appendWorker(", "        var byte0 = StartGate.releaseByte\n        _ = write(release.w, &byte0, 1)\n        do {\n            try PackSupervisorRecords.appendWorker(")]),
    ("P55", "the worker left in the supervisor's process group", "TB79", "workers", WRK,
     [("        let flags = Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK) | Int16(POSIX_SPAWN_SETPGROUP)",
       "        let flags = Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK)")]),
    ("P56", "publication not serialised with cancel requests", "TB96", "cancel edges", SUP,
     [("        if !PackCancel.requests(ref, attemptId: attemptId!).isEmpty || PackSupervisor.flags.cancel {",
       "        if PackSupervisor.flags.term {")]),
    ("P57", "plain remove ignores an in-flight install", "TB100", "remove install", REM,
     [("            result.items += endInstalls(pack)\n", "")]),
    ("P58", "the reservation not released at commit", "TB103", "reservations", SUP,
     [("        try? PackStore.releaseReservation(lock, attemptId: attemptId!)\n        try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, \"progress\"))\n        try? PackStore.clearAttempt(lock)",
       "        try? PackFS.unlinkFile(PackStorePaths.pinFile(ref, \"progress\"))\n        try? PackStore.clearAttempt(lock)")]),
    ("P59", "dead owners' reservations never swept", "TB104", "reservations", RCV,
     [("            guard otherBoot || !owner.isAlive else { continue }", "            guard otherBoot && !owner.isAlive else { continue }")]),
    ("P60", "recovery kills a group whose recorded leader is gone (rule b)", "TB85", "worker recovery", RCV,
     [("        guard leaderAlive(), let leaderStart = g.leaderStart else { return .unresolved(first) }",
       "        if !leaderAlive() { killpg(g.pgid, SIGKILL); usleep(300_000); return .killed }\n        let leaderStart = g.leaderStart ?? 0")]),
    ("P61", "no leader re-check before SIGKILL", "TB88", "worker recovery", RCV,
     [("            guard leaderAlive() else {\n                // The leader left between signals",
       "            guard leaderAlive() || sig == SIGKILL else {\n                // The leader left between signals")]),
    ("P62", "a different boot id not treated as gone", "TB91", "worker recovery", RCV,
     [("        if let b = recordedBoot, let now = RuntimeProcessIdentity.bootId(), b != now { return .gone }\n", "")]),
    ("P63", "a recovery signal to a pid with a foreign start time", "TB90", "worker recovery", RCV,
     [("            return live == s && getpgid(g.leaderPid) == g.pgid", "            return getpgid(g.leaderPid) == g.pgid")]),
    ("P64", "dmg recovery detaches a foreign mount", "TB113", "disk image rules", DMG,
     [("        return listing.filter { e in\n            e.mountpoints.contains", "        return listing.filter { e in\n            true || e.mountpoints.contains")]),
    ("P65", "the scratch deleted while mounted", "TB116", "disk image rules", RCV,
     [('        if PackDiskImage.isMountPoint(PackDiskImage.mountURL(tmp)) {\n            throw PackStoreError("\\(tmp.lastPathComponent)/mount is still a mount point")\n        }\n', "")]),
    ("P66", "an `attaching` state resolved by an empty listing alone", "TB109", "disk image", DMG,
     [('            return .unresolved("an interrupted disk-image attach may still complete; restarting the Mac resolves it")',
       '            return .resolved')]),
    ("P67", "a failing self-test ignored (published anyway)", "TB76", "selftest harness", SUP,
     [("        if let f = st.failure { throw f }\n", "")]),
    ("P68", "a hard link to outside the archive accepted", "TB68", "extraction hostile", ARC,
     [("                guard regular.contains(PackArchivePath.collisionKey(t, foldCase: foldCase)) else {",
       "                guard regular.contains(PackArchivePath.collisionKey(t, foldCase: foldCase)) || true else {"),
      ("                guard let t = e.linkTarget, PackArchivePath.problem(t) == nil else {", "                guard let t = e.linkTarget else {")]),
    ("P69", "no expansion bound while listing", "TB69", "extraction hostile", ARC,
     [("                guard declared <= maxBytes else {", "                guard declared <= maxBytes || true else {"),
      ("            if total > totalBound {", "            if total > totalBound && false {")]),
    ("P70", "coordinator death does not cancel", "TB95", "cancel handshake", SUP,
     [("                if n <= 0 { flags.parentGone = true; return }", "                if n <= 0 { return }")]),
    ("P71", "a cancel request never acknowledged `stopped`", "TB92", "cancel handshake", SUP,
     [("        finalAcks(.stopped, clear: true)\n        return result", "        try? PackStore.clearAttempt(lock)\n        return result")]),
    # --- M1b round 1 ---
    ("P72", "a member older than the recorded leader does not block signalling", "TB128", "m1b r1 recovery", RCV,
     [("        if first.contains(where: { $0.pid != g.leaderPid && $0.start < leaderStart }) { return .unresolved(first) }\n", "")]),
    ("P73", "an unreadable process table counted as extinction", "TB119", "m1b r1 recovery", RCV,
     [("        case .unknown: return .unresolved(unreadable(g.pgid))\n        case .live(let l): first = l", "        case .unknown: return .gone\n        case .live(let l): first = l")]),
    ("P74", "the walk resolves links lexically only (not through other links)", "TB118", "m1b r1 links", EXT,
     [("                      PackArchivePath.linkStaysInside(member: rel, target: t, links: links, foldCase: PackListingRules.foldCase) else {",
       "                      PackArchivePath.resolveLink(member: rel, target: t) != nil else {")]),
    ("P75", "a final cancel acknowledgement can regress to accepted", "TB125", "m1b r1 acks", CAN,
     [("        if let old = try? PackFS.readJSON(PackCancelAck.self, url), old.state != .accepted { return }\n", "")]),
    ("P76", "an unreadable listing taken as nothing attached", "TB124", "m1b r1 acks", DMG,
     [("        guard let listing, ownMounts(listing, state: state).isEmpty else { return .attaching }",
       "        let listing = listing ?? []\n        guard ownMounts(listing, state: state).isEmpty else { return .attaching }")]),
    ("P77", "a zip64 extra field read past its record", "TB119z", "m1b r1 links", ARC,
     [('                guard x + 4 + len <= xEnd else { throw PackArchiveViolation(member: nil, reason: "corrupt zip extra field") }\n', "")]),
    ("P78", "a worker survivor forgotten when another error ends the attempt", "TB134", "m1b r2 detach survivor", SUP,
     [("        if failure.cause == .survivors_unconfirmed || !left.isEmpty {", "        if failure.cause == .survivors_unconfirmed {")]),
    ("P79", "an unkillable worker waited for forever (no hard deadline)", "TB120", "m1b r1 workers", WRK,
     [("        let reapBy = Date().addingTimeInterval(2)", "        let reapBy = Date().addingTimeInterval(86_400)")]),
    ("P80", "a leftover child signalled without the SIGTERM grace", "TB123", "m1b r1 workers", WRK,
     [("            killpg(pgid, SIGTERM)\n            let end = Date().addingTimeInterval(Self.termGrace)", "            let end = Date()")]),
    ("P81", "an unresolved attach blocks every new attempt (not parked)", "TB127", "m1b r1 parked", RCV,
     [("            return PackRecoveryOutcome(kind: .clean, discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons + [\"\\(a.attemptId): \\(why)\"])",
       "            return PackRecoveryOutcome(kind: .attachUnresolved(why), discardedGeneration: nil, killedGroups: killed, parkedUnresolved: parkedReasons)")]),
    ("P82", "scans alone taken as extinction on a non-atomic table", "TB129", "m1b r2 proof", WRK,
     [("        if snapshotIsAtomic || afterGroupKill { return .gone }", "        if true { return .gone }")]),
    ("P83", "a retained attempt's final answer hidden from late requests", "TB131", "m1b r2 final", SUP,
     [("        if !clear { PackCancel.writeFinal(ref, attemptId: aid, PackCancelAck(state: state, pids: pids, reason: reason, detail: detail, at: Date())) }\n", "")]),
    ("P84", "an unreadable parked record silently dropped", "TB132", "m1b r2 parked records", RCV,
     [("        if !listing.unreadableIds.isEmpty {", "        if !listing.unreadableIds.isEmpty && false {"),
      ("        var keepIds: Set<String> { Set(records.map(\\.attemptId) + unreadableIds) }", "        var keepIds: Set<String> { Set(records.map(\\.attemptId)) }")]),
    ("P85", "a parked install reported as removed", "TB134b", "m1b r2 detach survivor", REM,
     [("            } else if !rec.parkedUnresolved.isEmpty {", "            } else if !rec.parkedUnresolved.isEmpty && false {")]),
    # --- M1b round 3 ---
    ("P86", "parking writes a stale record (recovery's own detach group lost)", "TB135", "m1b r3 park record", RCV,
     [("                try PackFS.writeJSON(current, parkedDir(ref).appendingPathComponent(\"\\(a.attemptId).json\"))",
       "                try PackFS.writeJSON(a, parkedDir(ref).appendingPathComponent(\"\\(a.attemptId).json\")); _ = current")]),
    ("P87", "a retained stop reported as a plain stop", "TB136", "m1b r3 retained stop", CAN,
     [("                case .stoppedRetained: return done(.stoppedRetained(ack.reason, ack.detail))", "                case .stoppedRetained: return done(.stopped)")]),
    # --- M1c (use): pins, launchers, __pack-run, owner, briglia-toolchain, status ---
    ("P88", "the owner ignores the asker's pin-table digest", "TU42", "m1c pack-run owner", OWN,
     [("        guard pins == table.digest else {\n            return Answer(state: .releaseMismatch",
       "        guard pins == table.digest || true else {\n            return Answer(state: .releaseMismatch")]),
    ("P89", "a launcher's release digest not checked", "TU36", "m1c pack-run not ready", RUN,
     [("        let sameRelease = inv.pins == table.digest\n", "        let sameRelease = true || inv.pins == table.digest\n")]),
    ("P90", "a launcher downloads by itself", "TU35", "m1c pack-run not ready", RUN,
     [("                if askOwner(inv, table: table) { continue }     // ready meanwhile: admit again",
       "                _ = PackInstaller.ensure(inv.pack, table: table); continue")]),
    ("P91", "admission locks closed at exec (the running tool unprotected)", "TU32", "m1c pack-run ready", RUN,
     [("            switch PackStore.admit(inv.pack, table: table, inheritable: true) {",
       "            switch PackStore.admit(inv.pack, table: table, inheritable: false) {")]),
    ("P92", "a command's member not checked against the selected version", "TU33", "m1c pack-run ready", RUN,
     [("        guard PackStore.safeRelative(cmd.member), members.contains(where: { $0.path == cmd.member && $0.type == .file }),\n"
       "              PackStore.memberProblem(dir: dir, members: [PackMember(path: cmd.member, type: .file)]) == nil else {",
       "        guard PackStore.safeRelative(cmd.member) || members.isEmpty else {")]),
    ("P93", "the writer replaces a file without Briglia's header", "TU12", "m1c launchers", LCH,
     [('            guard header(of: url.path) != nil || (name == PythonPack.command && isLegacyPythonWrapper(url.path)) else {\n'
       '                return .refused("\\(url.path) is not Briglia\'s; left alone")\n            }\n', "")]),
    ("P94", "the writer replaces a link in a launcher's place", "TU12", "m1c launchers", LCH,
     [("        case .absent: break\n        case .regular:", "        case .absent, .symlink: break\n        case .regular:")]),
    ("P95", "sync removes files that are not Briglia's", "TU13", "m1c launchers", LCH,
     [("        guard RuntimeFS.kind(url.path) == .regular, let h = header(of: url.path), headers.contains(h) else { return false }",
       "        guard RuntimeFS.kind(url.path) == .regular else { return false }")]),
    ("P96", "placeholders installed while the developer tools are present", "TU15", "m1c launchers", LCH,
     [("        if c.developerToolsMissing {\n            for name in PackCLT.placeholderNames {",
       "        if c.developerToolsMissing || true {\n            for name in PackCLT.placeholderNames {")]),
    ("P97", "an invalid DEVELOPER_DIR does not decide alone", "TU6", "m1c developer tools", CLT,
     [("            return git(in: dev)          // decides alone, valid or not", "            if let g = git(in: dev) { return g }")]),
    ("P98", "python3's placeholder does not point to briglia-python", "TU14", "m1c launchers", LCH,
     [('        case "python3":\n            return "python3 here is Apple', '        case "python3-x":\n            return "python3 here is Apple')]),
    ("P99", "a hint script taken for the real tool", "TU17", "m1c launchers", PLAT,
     [("FileManager.default.isExecutableFile(atPath: $0) && !PackLaunchers.isLineScript($0) }", "FileManager.default.isExecutableFile(atPath: $0) }")]),
    ("P100", "two requests start two jobs (neither the request nor the start joins)", "TU50", "m1c owner jobs", OWN,
     [("        if let job = jobs[pack] {\n            if !origin.waitsForCheapNetwork", "        if let job = jobs[pack], false {\n            if !origin.waitsForCheapNetwork"),
      ("        lock.lock()\n        if let job = jobs[pack] { let a = installingAnswer(job); lock.unlock(); return a }\n        let job = Job(",
       "        lock.lock()\n        let job = Job(")]),
    ("P101", "publication does not drop the cached readiness", "TU51", "m1c owner jobs", OWN,
     [("    private func finish(_ job: Job, _ r: PackInstallResult) {\n        invalidate()\n", "    private func finish(_ job: Job, _ r: PackInstallResult) {\n")]),
    ("P102", "a request answers from a stale cache", "TU52", "m1c owner jobs", OWN,
     [("        // A report from `__pack-run` or a new need: never answer from a stale cache.\n        invalidate(pack)\n", "")]),
    ("P103", "background work does not wait for a cheap network", "TU53", "m1c owner network", OWN,
     [("            guard waits, networkIsConstrained() else { break }", "            guard waits, networkIsConstrained(), false else { break }")]),
    ("P104", "an explicit need does not lift the network wait", "TU54", "m1c owner network", OWN,
     [("            if !origin.waitsForCheapNetwork { job.origin = origin }      // an explicit need lifts the wait\n", "")]),
    ("P105", "the refusal notice never reaches the owner", "TU57", "m1c owner refusal", OWN,
     [("        if let notice = r.refusalNotice { refusalSink?(notice) }\n", "")]),
    ("P106", "a launcher right after a failure starts again", "TU58", "m1c owner failure hold", OWN,
     [("        if origin == .launcher, let f = recentFailure(pack) {", "        if origin == .launcher, let f = recentFailure(pack), false {")]),
    ("P107", "an undelivered notice is dropped", "TU59", "m1c owner notices", OST,
     [("                guard await sender(first.text) else {", "                lock.lock(); save(load().filter { $0.id != first.id }); lock.unlock()\n                guard await sender(first.text) else {")]),
    ("P108", "`fix` clears a refusal", "TU68", "m1c toolchain refusal", SUP,
     [("                guard request.retryRefusal else {", "                guard request.retryRefusal || request.repair else {")]),
    ("P109", "a repair does not retire the replaced generation", "TU65", "m1c toolchain verbs", SUP,
     [("                try? PackStore.retire(lock, generation: g.generation, replacedBy: gen.generation)", "                _ = g")]),
    ("P110", "`fix` does not check the hashes", "TU65", "m1c toolchain verbs", SUP,
     [("        return PackPayload.compare(actual, pinned: want)\n    }\n}", "        _ = PackPayload.compare(actual, pinned: want); return nil\n    }\n}")]),
    ("P111", "an ordinary cleanup failure gets the restart-the-Mac advice", "TU71", "m1c retained mapping", REM,
     [("                if why == .attachUnresolved {", "                if why != nil {")]),
    ("P112", "the supervisor keeps an attempt without saying why", "TU72", "m1c retained end to end", SUP,
     [('            finalAcks(.stoppedRetained, clear: false, reason: .cleanupFailed, detail: "\\(error)")',
       "            finalAcks(.stoppedRetained, clear: false)")]),
    ("P113", "/status gains a line with nothing to say", "TU80", "m1c status lines", STX,
     [("        var out: [String] = []\n        for pack in owner.activePacks {", "        var out: [String] = [\"📦 Tool packs: nothing to report\"]\n        for pack in owner.activePacks {")]),
    ("P114", "registered status providers left out", "TU82", "m1c status lines", STX,
     [("        for p in PackStatusHooks.all { out += p.statusLines() }\n", "")]),
    ("P115", "briglia-toolchain accepts something other than a pack ID", "TU60", "m1c toolchain verbs", TCL,
     [("        if let p = pack, !PackPin.validID(p) {", "        if let p = pack, !PackPin.validID(p), false {")]),
    ("P116", "the generated table used although its digest differs", "TU4", "m1c compiled pins", PIN,
     [("        guard table.digest == tableDigest else {", "        guard table.digest == tableDigest || true else {")]),
    ("P117", "setup-api packs.remove takes a path", "TU85", "m1c setup-api", SAPI,
     [("        guard let pack = o[\"pack\"] as? String, PackPin.validID(pack) else {", "        guard let pack = o[\"pack\"] as? String, !pack.isEmpty else {")]),
    ("P118", "a refused pack sends the launcher to the assistant", "TU38", "m1c pack-run not ready", RUN,
     [("        case .refused(let ref):\n            return .make(pack, ref: ref, step: .refused,", "        case .refused(let ref):\n            if ref.pack.isEmpty == false { return nil }\n            return .make(pack, ref: ref, step: .refused,")]),
    ("P119", "a damaged version not reported by the launcher", "TU39", "m1c pack-run not ready", RUN,
     [("        case .damaged(let sel, let why):\n            return .make(pack, ref: sel.gen.pin, step: .unpack, cause: .store_error,\n                         details: [\"reason\": \"the installed version of",
       "        case .damaged(let sel, let why):\n            if !why.isEmpty || true { return nil }\n            return .make(pack, ref: sel.gen.pin, step: .unpack, cause: .store_error,\n                         details: [\"reason\": \"the installed version of")]),
    ("P120", "launcher quoting not escaped", "TU10", "m1c launchers", LCH,
     [("""    static func shQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\\\''") + "'" }""",
       """    static func shQuote(_ s: String) -> String { "'" + s + "'" }""")]),
    ("P121", "the recipe's {gen:} names not substituted", "TU31", "m1c pack-run ready", RUN,
     [('            for (p, d) in lease.paths { value = value.replacingOccurrences(of: "{gen:\\(p)}", with: d) }\n', "")]),
    ("P122", "a refused dependency's notice lost", "TU57", "m1c owner refusal", OWN,
     [("        if let notice = r.refusalNotice { refusalSink?(notice) }\n        lock.lock()",
       "        if let notice = r.refusalNotice { refusalSink?(notice); refusalSink?(notice) }\n        lock.lock()")]),
    ("P123", "a ready pack with a missing dependency answered `ready`", "TU49", "m1c owner closure", OWN,
     [("        if r.isReady {\n            switch PackStore.resolveClosure(pack, table: table) {\n            case .ok: break\n            case .failed(let rep): return Answer(state: .failed, pack: pack, report: rep)\n            case .notReady(let dep, let dr):\n                switch dr",
       "        if r.isReady && false {\n            switch PackStore.resolveClosure(pack, table: table) {\n            case .ok: break\n            case .failed(let rep): return Answer(state: .failed, pack: pack, report: rep)\n            case .notReady(let dep, let dr):\n                switch dr")]),
    # --- M1c round 1 ---
    ("P124", "retry of a refusal beside a complete generation does nothing", "TU73", "m1c r1 repair refusal retry", SUP,
     [("            guard request.repair || retrying else { return PackInstallResult(outcome: .alreadyComplete, pack: pin.id, generation: g) }",
       "            guard request.repair else { return PackInstallResult(outcome: .alreadyComplete, pack: pin.id, generation: g) }")]),
    ("P125", "pack_cancel does not cancel the owner's job", "TU74", "m1c r1 cancel", OWN,
     [("            job.cancelled = true\n", "")]),
    # P126 (ensure ignores a cancelled job) is RETIRED, masked by design (precedent PB34): cancelling a job also
    # stops the supervisor it is running (the launch backstop: cancel()'s stop closures and the check in
    # `launched`), so a job cancelled while a dependency installs never reaches the target's stop check; reaching
    # it exactly would need another product seam. The inner check stays in the code as defence in depth; P146
    # (no backstop) and P147 (no backstop and no inner check) are the planted bugs that must be caught instead.
    ("P127", "ensure skips a ready dependency's own dependencies", "TU76", "m1c r1 closure", INS,
     [("        for dep in pin.dependsOn where !done.contains(dep) {", "        for dep in pin.dependsOn where !done.contains(dep) && !PackStore.isReady(dep, table: table).isReady {")]),
    ("P128", "owner status not closure-aware", "TU77", "m1c r1 closure", OWN,
     [("        if r.isReady {\n            switch PackStore.resolveClosure(pack, table: table) {\n            case .ok: break\n            case .failed(let rep): return Answer(state: .failed, pack: pack, report: rep)\n            case .notReady(let dep, let dr):\n                if let f",
       "        if r.isReady && false {\n            switch PackStore.resolveClosure(pack, table: table) {\n            case .ok: break\n            case .failed(let rep): return Answer(state: .failed, pack: pack, report: rep)\n            case .notReady(let dep, let dr):\n                if let f")]),
    ("P129", "`wait` not closure-aware", "TU77b", "m1c r1 closure wait", TCL,
     [("                if closureReady(pack, table: table) { emit(", "                if true { emit(")]),
    ("P130", "the live record not refreshed after a repair elsewhere", "TU78", "m1c r1 records", OST,
     [("            owner.recordSelections()\n            return out", "            return out")]),
    ("P131", "an empty selection leaves the old record", "TU78", "m1c r1 records", OWN,
     [("        if sels.isEmpty {\n            PackStore.removeOwnPinnedRecord()\n        } else {", "        if sels.isEmpty {\n            return\n        } else {")]),
    ("P132", "an unobserved network counts as unmetered", "TU79", "m1c r1 network", OWN,
     [("            if Date() >= end { return true }", "            if Date() >= end { return false }")]),
    ("P133", "status ignores release binding", "TU79c", "m1c r1 records", OST,
     [("            if let pins = o[\"pins\"] as? String, pins != owner.table.digest {", "            if let pins = o[\"pins\"] as? String, pins != owner.table.digest, false {")]),
    ("P134", "remove does not cancel the assistant's job", "TU74b", "m1c r1 remove cancels", TCL,
     [("        if !old {\n            let c = cancelOwnerJobs(pack)", "        if false {\n            let c = cancelOwnerJobs(pack)")]),
    ("P135", "a supervisor launched after a late cancellation keeps running", "TU86", "m1c r2 cancel at launch", OWN,
     [("            if cancelled { stop() }\n", "")]),
    ("P136", "pack_cancel answers before the job ended", "TU86", "m1c r2 cancel at launch", OWN,
     [("        let c = cancel(pack)\n        let end = Date().addingTimeInterval(timeout)", "        let c = cancel(pack)\n        let end = Date()")]),
    ("P137", "a system-provided pack hides its own dependencies", "TU87", "m1c r2 distro closure", ADM,
     [("                        for dep in pin.dependsOn { pending.append((dep, nil, pack)) }\n", "")]),
    ("P138", "a dependency's job not seen in the pack's status", "TU88", "m1c r2 dependency job", OWN,
     [("        if let (p, job) = cl.sorted().compactMap({ p in jobs[p].map { (p, $0) } }).first {", "        if let (p, job) = cl.sorted().compactMap({ p in jobs[p].map { (p, $0) } }).first, false {")]),
    ("P139", "a fresh read does not refresh the record", "TU89", "m1c r2 records", OWN,
     [("        defer { recordSelections() }\n", "")]),
    ("P140", "overlapping refreshes not serialised", "TU90", "m1c r2 records", OWN,
     [("        recordLock.lock(); defer { recordLock.unlock() }\n        var sels", "        var sels")]),
    # --- M1c round 3 ---
    ("P141", "the stop closure sends a signal a starting supervisor can lose", "TU86b", "m1c r3 cancel at supervisor start", INS,
     [("        launched? { stdinEnd.close() }", "        launched? { if p.isRunning { p.terminate() } }")]),
    ("P142", "an unfinished cancellation reported as a successful removal", "TU86c", "m1c r3 remove pending", TCL,
     [("            return pending ? PackRun.exitInstalling : 0\n        }", "            return 0\n        }")]),
    ("P143", "public status ignores a missing dependency", "TU91", "m1c r3 renderers", STX,
     [("        if let missing = missingDependency(pin.id, table: table) {", "        if let missing = missingDependency(pin.id, table: table), false {")]),
    ("P144", "/status classifies before refreshing the record", "TU92", "m1c r3 status record", STX,
     [("        owner.recordSelections()\n        var out: [String] = []", "        var out: [String] = []")]),
    # --- M1c round 4 ---
    ("P145", "a lost cancel answer counted as a finished cancellation", "TU86d", "m1c r4 lost cancel reply", TCL,
     [("            return ([\"(the running Briglia's answer was lost)\"], false)", "            return ([], true)")]),
    # --- M1c targeted gate: the cancel backstop (replaces the retired P126) ---
    ("P146", "cancel never stops an already launched supervisor (the launch backstop removed)", "TU86b", "m1c r3 cancel at supervisor start", OWN,
     [("        for s in stops { s() }\n", "")]),
    ("P147", "no launch backstop and no inner stop check: a cancelled job still installs its pack", "TU75", "m1c r1 cancel", OWN,
     [("        for s in stops { s() }\n", ""),
      ("            if cancelled { stop() }\n", "            _ = cancelled\n"),
      ("                                     shouldStop: { [weak self] in self?.isCancelled(job) ?? true }, hooks: hooks,",
       "                                     shouldStop: { false }, hooks: hooks,")]),
    # --- M2: the python pack ---
    ("P160", "the compiled lock's fingerprint not checked", "TP19", "m2 python lock checks", PYR,
     [('        guard RuntimeFS.sha256(Data(text.utf8)) == want else { return "the compiled Python lock does not match its fingerprint" }\n', "        _ = want\n")]),
    ("P161", "the scratch lock copy not re-hashed before pip", "TP22", "m2 python lock checks", PYR,
     [("        guard let back = FileManager.default.contents(atPath: url.path), RuntimeFS.sha256(back) == pp.lockSha256 else {",
       "        guard let back = FileManager.default.contents(atPath: url.path), !back.isEmpty || RuntimeFS.sha256(back) == pp.lockSha256 else {")]),
    ("P162", "a lock naming other wheels than the pin carries accepted", "TP20", "m2 python lock checks", PYR,
     [("        guard rows.map(key).sorted() == wheels.map(key).sorted() else {", "        guard rows.count >= 0 else {")]),
    ("P163", "the resource bundle's lock passed to pip", "TP18", "m2 python lock binding", PYR,
     [("        try PackFS.write(Data(pp.lockText!.utf8), to: url)\n",
       "        try PackFS.write(PythonRuntime.lockURL.flatMap { FileManager.default.contents(atPath: $0.path) } ?? Data(pp.lockText!.utf8), to: url)\n")]),
    ("P164", "pip may reach an index (--no-index dropped)", "TP11", "m2 python install", PYR,
     [('         "--no-index", "--find-links", wheels.path,', '         "--find-links", wheels.path,')]),
    ("P165", "pip without --require-hashes", "TP11", "m2 python install", PYR,
     [('"--require-hashes", "--no-deps", "--only-binary=:all:",', '"--no-deps", "--only-binary=:all:",')]),
    ("P166", "pip reads the user's configuration", "TP12", "m2 python install", PYR,
     [('        env["PIP_CONFIG_FILE"] = "/dev/null"\n', "")]),
    ("P167", "no EXTERNALLY-MANAGED marker in the pack", "TP14", "m2 python install", PYR,
     [('        try PackFS.write(Data(externallyManaged.utf8), to: gen.appendingPathComponent(stdlib).appendingPathComponent("EXTERNALLY-MANAGED"))\n', "")]),
    ("P168", "a failed byte-code step ignored", "TP31", "m2 python failures", PYR,
     [('        try check(cc, step: "compileall")\n', "        _ = cc\n")]),
    ("P169", "pip refusing this system's wheels gives no user action", "TP30", "m2 python failures", PYR,
     [('        guard stderr.contains("is not a supported wheel on this platform") || stderr.contains("No matching distribution found") else { return nil }',
       '        guard stderr.isEmpty else { return nil }')]),
    ("P170", "a wheel name with a path accepted", "TP21", "m2 python lock checks", PYR,
     [('        guard s.hasSuffix(".whl"), !s.hasPrefix("."), s.count <= 255, !s.contains("/") else { return false }',
       '        guard s.hasSuffix(".whl"), s.count <= 255 else { return false }'),
      ('            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._+-!".unicodeScalars.contains($0)',
       '            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._+-!/".unicodeScalars.contains($0)')]),
    ("P171", "MPLBACKEND not set by the wrapper", "TP40", "m2 python launcher", RUN,
     [("        for (k, v) in cmd.env { setenv(k, substituted(v), 1) }", '        for (k, v) in cmd.env where k != "MPLBACKEND" { setenv(k, substituted(v), 1) }')]),
    ("P172", "PYTHONNOUSERSITE not set by the wrapper", "TP40", "m2 python launcher", RUN,
     [("        for (k, v) in cmd.env { setenv(k, substituted(v), 1) }", '        for (k, v) in cmd.env where k != "PYTHONNOUSERSITE" { setenv(k, substituted(v), 1) }')]),
    ("P173", "the default overrides the caller's SSL_CERT_FILE", "TP41", "m2 python launcher", RUN,
     [("        for (k, v) in cmd.envDefault where getenv(k).map({ String(cString: $0).isEmpty }) ?? true { setenv(k, substituted(v), 1) }",
       "        for (k, v) in cmd.envDefault { setenv(k, substituted(v), 1) }")]),
    ("P174", "a venv made through briglia-python not recorded", "TP42", "m2 python launcher", RUN,
     [("        if inv.pack == PythonPack.id, let dirs = PythonPack.venvTargets(args) {", "        if inv.pack == PythonPack.id, let dirs = PythonPack.venvTargets(args), dirs.isEmpty {")]),
    ("P175", "a retired venv still serves briglia-python", "TP58b", "m2 python legacy not retired", PYP,
     [("    static func legacyBridgeAllowed() -> Bool { legacyRetiredAt() == nil && legacyReceipt()?.verifiedRecord != nil }",
       "    static func legacyBridgeAllowed() -> Bool { legacyReceipt()?.verifiedRecord != nil }")]),
    ("P176", "the venv retired before the pack is complete", "TP51", "m2 python legacy bridge", PYP,
     [("        guard readySelection(table) != nil else { return .packNotReady }\n", "")]),
    ("P177", "remove --old deletes a venv a running briglia-python leases", "TP55", "m2 python legacy bridge", PYP,
     [("        guard PythonRuntime.liveLeaseDirectories().isEmpty else { return .busyLease }\n", "")]),
    ("P178", "remove deletes a venv that still serves", "TP57", "m2 python legacy not retired", PYP,
     [("        guard legacyRetiredAt() != nil else { return .notRetired }\n", "")]),
    # M2b re-aim: python3 is now the pack's launcher with or without the developer tools.
    ("P179", "the python3 launcher only on a Mac without the developer tools", "TP45", "m2 python launcher", LCH,
     [("            for name in PythonUserEnv.aliases {", "            for name in PythonUserEnv.aliases where c.developerToolsMissing {")]),
    ("P180", "any file named briglia-python treated as Briglia's wrapper", "TP46", "m2 python launcher", LCH,
     [("        guard header(of: url.path) != nil || (name == PythonPack.command && isLegacyPythonWrapper(url.path)) else {",
       "        guard header(of: url.path) != nil || name == PythonPack.command || name == \"python3\" else {")]),
    ("P181", "development builds download the setup layer at start-up without the switch", "TP63", "m2 python setup", OST,
     [('        if PackSeams.isDev, environment["BRIGLIA_RUNTIME_STARTUP_PACKS"] != "1" { return [] }\n', "")]),
    ("P182", "background requests restart a pack that just failed", "TP65", "m2 python setup", OWN,
     [("        if origin == .background, let f = recentFailure(pack, hold: Self.backgroundFailureHoldSeconds) {",
       "        if origin == .background, let f = recentFailure(pack, hold: 0) {")]),
    ("P183", "setup-layer convergence for a profile that never set tools up", "TP63", "m2 python setup", OST,
     [("        guard PythonPack.setupLayerWanted() else { return [] }\n", "")]),
    ("P184", "setup without a working Python still needs Homebrew", "TP61", "m2 python setup", QSE,
     [("        if !status.doctorRan, packPythonApplies() { jobs.append(pythonEnvJob) }\n", "")]),
    ("P185", "wheels staged under another name than their own", "TP13", "m2 python install", PYR,
     [("        let dest = dir.appendingPathComponent(a.name)\n", "        let dest = dir.appendingPathComponent(\"w\" + a.sha256.prefix(8) + \".whl\")\n")]),
    ("P186", "a pin with a lock published without running pip", "TP11", "m2 python install", SUP,
     [("            try PackPythonRecipe.install(pp, gen: gen.dir, scratch: scratch, runner: runner)\n", "")]),
    ("P188", "readiness of the python pack checks none of its files", "TP48", "m2 python install", STORE,
     [("            return pp.commands.map { PackMember(path: $0.member, type: .file) }\n", "            return []\n")]),
    # --- M2 round 1 ---
    ("P189", "a failed `-m venv` overwrites the record and drops the old base", "TP42b", "m2 python launcher", REC,
     [("            previous = old.allBases.filter { $0 != base }\n", "            _ = old\n")]),
    ("P190", "classification ignores the venv's own pyvenv.cfg", "TP42c", "m2 python launcher", REC,
     [("        let cfg = venvHome(r.path).flatMap(generationContaining)\n", "        let cfg: PackGenRef? = nil\n")]),
    ("P191", "the retired receipt deleted before the rest of the venv", "TP55b", "m2 python legacy bridge", PYP,
     [("            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where !keep.contains(name) {",
       "            try FileManager.default.removeItem(at: RuntimePaths.receipt(.python))\n            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where !keep.contains(name) {"),
      ("            try FileManager.default.removeItem(at: RuntimePaths.receipt(.python))\n        } catch {", "        } catch {")]),
    ("P192", "retirement does not record the setup intent", "TP52b", "m2 python legacy bridge", PYP,
     [("            guard markSetupLayerWanted() else {", "            guard true else {")]),
    ("P193", "a retired venv still passes the leased decision", "TP52c", "m2 python legacy bridge", PRT,
     [("        if let r = (try? RuntimeFS.readJSON(RuntimeReceipt.self, RuntimePaths.receipt(c))) ?? nil, r.retired != nil {",
       "        if let r = (try? RuntimeFS.readJSON(RuntimeReceipt.self, RuntimePaths.receipt(c))) ?? nil, r.retired != nil, r.records.isEmpty {")]),
    ("P194", "the wrapper of earlier releases keeps running the old venv", "TP52d", "m2 python legacy bridge", RCMD,
     [("        if PythonPack.applies(), PythonPack.readySelection() != nil || PythonPack.legacyRetiredAt() != nil {",
       "        if PythonPack.applies(), false {")]),
    # --- M2 round 2 ---
    ("P195", "a venv's base taken from pyvenv.cfg alone (its interpreter link ignored)", "TP42d", "m2 python launcher", REC,
     [("        if let cfg, !linkUnknown, evidence == [cfg] { return [cfg] }", "        if let cfg { return [cfg] }")]),
    ("P196", "the venv retired although the setup-intent marker was not written", "TP52e", "m2 python retire needs the marker", PYP,
     [("            guard markSetupLayerWanted() else {", "            guard markSetupLayerWanted() || true else {")]),
    ("P197", "setup ready on any Briglia launcher header", "TP68", "m2 python setup launcher", PYP,
     [("        if let why = launcherProblem(ctx) {",
       "        if let why = launcherProblem(ctx), PackLaunchers.header(of: ctx.binDir.appendingPathComponent(command).path) == nil {")]),
    ("P198", "a launcher without its execute bit counted as unchanged", "TP67", "m2 python setup launcher", LCH,
     [("cur == Data(text.utf8), access(url.path, X_OK) == 0 { return .unchanged }", "cur == Data(text.utf8) { return .unchanged }")]),
    # --- M2 round 3 ---
    ("P199", "an unlistable interpreter folder counted as having no links", "TP42e", "m2 python launcher", REC,
     [("        } else {\n            linkUnknown = true\n        }\n        for name in names", "        } else {\n            names = []\n        }\n        for name in names")]),
    ("P187", "`-c` code read as an option value, so a later `-m venv` counts", "TP1", "m2 python units", PYP,
     [('                if c == "c" { return nil }                                         // -c code\n',
       '                if c == "c" { if chars.isEmpty { i += 1 }; chars = []; break }    // -c code\n')]),
    # --- M2b: the user's Python environment (P300+; P200-P299 are M3's) ---
    ("P300", "a sibling folder of BundledSkills counts as a skill", "TV1", "m2b python env units", PUE,
     [("        return real.hasPrefix(root + \"/\")", "        return real.hasPrefix(root)")]),
    ("P301", "`-c` code before a skill path counts as a skill run", "TV1", "m2b python env units", PUE,
     [("                if c == \"c\" || c == \"m\" { return false }", "                if c == \"m\" { return false }")]),
    ("P302", "Briglia's skill scripts run the user's environment", "TV17", "m2b python env launchers", RUN,
     [("            if pip || !PythonUserEnv.isBrigliaSkillRun(inv.args) {", "            if pip || true {")]),
    ("P303", "pip without the user's environment runs in the bare pack", "TV36", "m2b python env rebuild", RUN,
     [("                    if changes {\n                        printErr", "                    if false {\n                        printErr")]),
    ("P304", "the environment is not recorded before it is made", "TV12", "m2b python env launchers", PUE,
     [("            do { try PackStore.recordDerivedEnvironment(path: dir.path, base: base) }\n            catch { rmdir(dir.path); throw error }\n", "")]),
    ("P305", "the environment made without the pack's packages", "TV11b", "m2b python env launchers", PUE,
     [("\"-m\", \"venv\", \"--system-site-packages\", \"--without-pip\"", "\"-m\", \"venv\", \"--without-pip\"")]),
    ("P306", "an environment whose Python was removed still serves", "TV36", "m2b python env rebuild", PUE,
     [("                    return .unavailable(\"your Python environment is being rebuilt for the new Python version\")",
       "                    return .env(env, locks)")]),
    ("P307", "a rebuild switches although packages failed and the old Python is still there", "TV33", "m2b python env rebuild", PUE,
     [("            if !failed.isEmpty && oldUsable && !acceptMissing {", "            if false {")]),
    ("P308", "the failure hold is ignored (background retries every time)", "TV34", "m2b python env rebuild", PUE,
     [("        if !force, oldUsable, let s = loadState(),", "        if false, oldUsable, let s = loadState(),")]),
    ("P309", "old environments deleted automatically after a switch (a console script may still run there)", "TV31", "m2b python env rebuild", PUE,
     [("            saveState(nil)\n", "            saveState(nil)\n            for e in oldEnvs() { deleteEnv(e.id) }\n")]),
    ("P310", "an old environment deleted while a run uses it", "TV31", "m2b python env rebuild", PUE,
     [("        guard let u = UserEnvLock.take(useFile(id), exclusive: true) else { return false }",
       "        guard let u = UserEnvLock.take(useFile(id), exclusive: false) else { return false }")]),
    ("P311", "a half-made environment is never cleaned up", "TV38", "m2b python env rebuild", PUE,
     [("        for id in ids() where id != cur && RuntimeFS.kind(envDir(id).appendingPathComponent(completeName).path) == .absent { deleteEnv(id) }",
       "        for id in ids() where id != cur && false { deleteEnv(id) }")]),
    ("P312", "direct-URL and editable installs recorded as name==version", "TV2", "m2b python env units", PUE,
     [("        return .success(\"\\(name) @ \\(url)\")\n", "        return .success(\"\\(name)==\\(version)\")\n")]),
    ("P313", "the user's PIP_DEFAULT_TIMEOUT overridden", "TV15", "m2b python env launchers", RUN,
     [("                    if getenv(\"PIP_DEFAULT_TIMEOUT\").map({ String(cString: $0).isEmpty }) ?? true {",
       "                    if true {")]),
    ("P314", "the pip hints still written", "TV10", "m2b python env launchers", LCH,
     [("    static let hintNames = [\"pdftoppm\", \"pdftotext\", \"pdfinfo\", \"magick\", \"convert\", \"weasyprint\", \"brew\"]",
       "    static let hintNames = [\"pdftoppm\", \"pdftotext\", \"pdfinfo\", \"magick\", \"convert\", \"weasyprint\", \"brew\", \"pip\", \"pip3\"]")]),
    ("P315", "a venv made from the user's environment recorded with the selected Python, not its own", "TV30b", "m2b python env rebuild", RUN,
     [("                    venvBase = env.info.base\n", "")]),
    ("P316", "a repeated failure repeats the notice", "TV34b", "m2b python env rebuild", PUE,
     [("                if first?.base != sel.gen || first?.failed != failed {", "                if true {")]),
    ("P317", "the user's environment's bin not on the agent PATH", "TV19", "m2b python env launchers", BASH,
     [("        let userBin = PythonPack.applies() ? [PythonUserEnv.currentBin.path] : []", "        let userBin: [String] = []")]),
    ("P318", "the old environment served without admitting its Python", "TV36", "m2b python env rebuild", PUE,
     [("            if env.info.base != selected {", "            if false {")]),
    # --- M2b round 1 ---
    ("P319", "pip runs do not take the change lock", "TV44", "m2b python env changes", PUE,
     [("            if pip {\n                guard let c = UserEnvLock.take(changeLockFile,", "            if false {\n                guard let c = UserEnvLock.take(changeLockFile,")]),
    ("P320", "`python3 -m pip` not treated as a package change", "TV44", "m2b python env changes", PUE,
     [("        case .module(let m): return isPipModule(m)\n", "        case .module: return false\n")]),
    ("P323", "an old base admitted on its lock file alone", "TV47", "m2b python env changes", PUE,
     [("              info.dir == .directory, info.hasComplete, info.markerProblem == nil, info.marker?.pinDigest == g.digest, !info.removing,\n              RuntimeFS.kind(PackStorePaths.genDir(g.pin, g.generation).appendingPathComponent(PackPythonRecipe.interpreter).path) == .regular\n",
       "              info.dir == .directory || true\n")]),
    ("P324", "a recorded project installed at another version passes", "TV48", "m2b python env changes", PUE,
     [("            if h.line != e.line || h.ident != e.ident {", "            if false {")]),
    ("P325", "the failure hold blocks recovery when the old base is gone", "TV49", "m2b python env changes", PUE,
     [("        if !force, oldUsable, let s = loadState(),", "        if !force, let s = loadState(),")]),
    ("P326", "VCS installs lose their scheme, commit and subdirectory", "TV2", "m2b python env units", PUE,
     [("            return .success(\"\\(name) @ \\(kind)+\\(url)@\\(c)\")", "            return .success(\"\\(name) @ \\(url)\")")]),
    # --- M2b round 2 ---
    ("P327", "a rebuild leaves base-supplied user packages out of the environment", "TV50", "m2b python env late", PUE,
     [("\"--no-deps\", \"--force-reinstall\", \"--progress-bar\"", "\"--no-deps\", \"--progress-bar\"")]),
    ("P331", "removal while a rebuild runs reports nothing to remove", "TV52", "m2b python env late", PUE,
     [("        guard let lock = UserEnvLock.take(lockFile, exclusive: true, timeout: 10) else { return ([], [], true) }",
       "        guard let lock = UserEnvLock.take(lockFile, exclusive: true, timeout: 10) else { return ([], [], false) }")]),
    # --- M2b round 3 ---
    ("P332", "a successful reinstall is not validated", "TV53", "m2b python env sources", PUE,
     [("            for line in Set(now).subtracting(old).sorted() {", "            for line in [String]() {")]),
    ("P336", "an unreadable completion record counts as never finished (the current environment deleted)", "TV57b", "m2b python env sources", PUE,
     [("        for id in ids() where id != cur && RuntimeFS.kind(envDir(id).appendingPathComponent(completeName).path) == .absent { deleteEnv(id) }",
       "        for id in ids() where info(id) == nil { deleteEnv(id) }")]),
    ("P337", "an unreadable current environment is replaced by a new empty one", "TV57b", "m2b python env sources", PUE,
     [("        if let id = currentID(), RuntimeFS.kind(envDir(id).path) == .directory {", "        if let id = currentID(), false, RuntimeFS.kind(envDir(id).path) == .directory {")]),
    # --- M2b round 5 ---
    # --- M2b round 6 ---
    ("P344", "a development build reaches the computer's own python3/pip without the test switch", "TV62", "m2b python env fallback", RUN,
     [("        if PackSeams.isDev, PackSeams.env(\"BRIGLIA_PACK_TEST_SYSTEM_FALLBACK\") != \"1\" { return }\n", "")]),
    # --- M2b round 7 ---
    # --- M2b round 8: one change lock, snapshot, switch only from the same snapshot ---
    ("P321", "a rebuild snapshots while a package change runs", "TV45", "m2b python env changes", PUE,
     [("            guard let snap = UserEnvLock.take(changeLockFile, exclusive: true) else { return .busy }",
       "            guard let snap = UserEnvLock.take(stateFile.deletingLastPathComponent().appendingPathComponent(\".unrelated.lock\"), exclusive: true) else { return .busy }")]),
    ("P322", "the switch does not check that the snapshot still holds", "TV46", "m2b python env changes", PUE,
     [("            guard case .success(let again) = snapshot(cur, python: selPython), again == mark else {", "            guard true else {")]),
    ("P347", "a launcher package change does not move the generation", "TV66", "m2b python env changes", PUE,
     [("            if pip, !bumpGeneration(env.id) {", "            if pip, false, !bumpGeneration(env.id) {")]),
    ("P348", "the snapshot ignores the generation", "TV68", "m2b python env changes", PUE,
     [("        case .success(let l): return .success(Snapshot(generation: gen, listing: l))", "        case .success(let l): return .success(Snapshot(generation: 0, listing: l))")]),
    ("P349", "what only the previous environment has is not shown", "TV67", "m2b python env late", PUE,
     [("            if !only.isEmpty {\n                out.append(", "            if false, !only.isEmpty {\n                out.append(")]),
    # --- M2b round 9 (round-8 corrections) ---
    ("P350", "a value-taking interpreter option hides `-m pip` from the change lock", "TV44", "m2b python env changes", PUE,
     [("                if longWithValue.contains(a) { i += 2; continue }        // --check-hash-based-pycs MODE\n                if longFlags.contains(a)",
       "                if longWithValue.contains(a) { i += 1; continue }\n                if longFlags.contains(a)")]),
    # --- M2b round 10: checked snapshot reads (round-9 review) ---
    ("P366", "an unreadable change counter read as 0", "TV78", "m2b python env changes", PUE,
     [("    static func generationChecked(_ id: String) throws -> Int {\n        guard let data = try readChecked(generationFile(id).path, max: 64) else { return 0 }",
       "    static func generationChecked(_ id: String) throws -> Int {\n        guard let data = try? readChecked(generationFile(id).path, max: 64) else { return 0 }")]),
    ("P367", "ensurepip's explicit entry point not counted", "TV74", "m2b python env changes", PUE,
     [(" || m.hasPrefix(\"ensurepip.\")", "")]),
    # --- M2b round 12 (round-11 review) ---
    ("P370", "two metadata folders for one project: the snapshot picks one", "TV79", "m2b python env changes", PUE,
     [("            if let other = seen[key] {", "            if false, let other = seen[key] {")]),
    ("P371", "a recorded subdirectory that cannot be written is dropped", "TV80", "m2b python env changes", PUE,
     [("        if let sub = o[\"subdirectory\"], !(sub is NSNull) { return .failure(ListFailure(reason: \"installed from a subdirectory\")) }\n", "")]),
    ("P372", "a checked read returns a prefix without reaching the end", "TV81", "m2b python env changes", PUE,
     [("        if !eof && mustEnd { throw LayerReadError(path: path, errno: EFBIG) }\n", "")]),
    ("P373", "the counter increment unchecked for overflow", "TV81", "m2b python env changes", PUE,
     [("        guard !overflow else { return false }\n", "        _ = overflow\n")]),
    # P361, P363, P364, P365, P368 and P369 are RETIRED (round 12, coordinator): the hand-written
    # METADATA/dist-info readers they mutated are deleted; the package listing is Python's own
    # importlib.metadata (PythonUserEnv.listScript), which the selftest's fake interpreter stands in for.
    ("P374", "an editable install reinstalled as a plain requirement", "TV80", "m2b python env changes", PUE,
     [("        if let dir = o[\"dir_info\"] as? [String: Any], (dir[\"editable\"] as? Bool) == true {", "        if false, let dir = o[\"dir_info\"] as? [String: Any], (dir[\"editable\"] as? Bool) == true {")]),
    ("P375", "projects that cannot be reinstalled exactly are dropped silently", "TV80", "m2b python env changes", PUE,
     [("                let failed = mark.listing.unreproducible + built\n", "                let failed = built\n")]),
    ("P376", "a listing that fails is read as no packages in status", "TV76", "m2b python env changes", PUE,
     [("        guard r.ok else { return .failure(ListFailure(reason: r.tail.isEmpty ? \"the package listing failed\" : r.tail)) }",
       "        guard r.ok else { return .success(Listing(digest: \"\", entries: [], unreproducible: [])) }")]),
    # --- M2b round 13 (round-12 review) ---
    # P362 is RETIRED: its Swift reader is gone; the direct_url.json read now happens in listScript,
    # which the selftest's fake interpreter stands in for (TV71c still checks the refusal).
    ("P377", "an installed project's version/source identity is ignored by validation", "TV83", "m2b python env changes", PUE,
     [("            if h.line != e.line || h.ident != e.ident {", "            if h.line != e.line {")]),
    ("P378", "a project present as another version is not removed before an accepted omission", "TV87", "m2b python env changes", PUE,
     [("        for e in v.mismatched where !pipUninstall(dir, e.name, id: id) {", "        for e in [LayerEntry]() where !pipUninstall(dir, e.name, id: id) {")]),
    ("P379", "a new environment whose listing fails is validated as nothing installed", "TV85", "m2b python env changes", PUE,
     [("        case .failure(let f): return .failure(f)\n        case .success(let l):\n            have =", "        case .failure: return .success(Validation(missing: entries.map(\\.line), mismatched: []))\n        case .success(let l):\n            have =")]),
    ("P380", "an error checking the old Python counts as its removal", "TV86", "m2b python env changes", PUE,
     [("        if case .unknown(let why) = oldState {", "        if false, case .unknown(let why) = oldState {")]),
    ("P381", "the recorded archive digest is left out of the requirement", "TV84", "m2b python env changes", PUE,
     [("        if let h = archiveHash(o) { return .success(\"\\(name) @ \\(url)#\\(h.alg)=\\(h.hex)\") }\n", "")]),
    ("P382", "status counts only the reinstallable projects", "TV80", "m2b python env changes", PUE,
     [("        return l.entries.count + l.unreproducible.count", "        return l.entries.count")]),
    # --- M2b round 14 (round-13 review) ---
    ("P383", "validation skips the projects whose pip command failed", "TV88", "m2b python env changes", PUE,
     [("            guard let h = have[e.name] else {\n                missing.append(e.line)\n                // Round 16: installed, but not as something pip can reinstall\n                // exactly (an editable copy a pip setting brought in): it is a\n                // mismatch, removed and confirmed absent like any other.\n                if present.contains(e.name) { mismatched.append(LayerEntry(name: e.name, line: \"\", ident: \"not reproducible\")) }\n                continue\n            }", "            guard let h = have[e.name], !e.line.contains(\"fail\") else { missing.append(e.line); continue }")]),
    ("P384", "the final listing after removals is skipped", "TV89", "m2b python env changes", PUE,
     [("        case .failure(let f): return fail(\"the packages of the new environment cannot be read after the reinstall (\\(f.reason))\")\n        case .success(let x): fin = x", "        case .failure: fin = v\n        case .success(let x): fin = x")]),
    ("P385", "the old Python's state read from the folder listing", "TV90", "m2b python env changes", PUE,
     [("        switch look(dir.path) {\n        case .absent: return .gone", "        if !PackStore.generations(of: g.pin).contains(where: { $0.generation == g.generation }) { return .gone }\n        switch look(dir.path) {\n        case .absent: return .gone")]),
    ("P386", "a pip check that cannot run counts as clean", "TV91", "m2b python env changes", PUE,
     [("        return lines.isEmpty ? .failure(ListFailure(reason: \"pip check could not run (\\(r.tail))\")) : .success(lines)", "        return .success(lines)")]),
    # --- M2b round 15 (round-14 review, coordinator-scoped) ---
    ("P387", "a new environment's id taken from a listing that swallows errors", "TV94", "m2b python env changes", PUE,
     [("            id = try nextIDChecked()", "            id = nextID()")]),
    ("P388", "projects the reinstall added are not checked", "TV92", "m2b python env changes", PUE,
     [("        if !v.unexpected.isEmpty {", "        if false, !v.unexpected.isEmpty {"), ("        if !fin.unexpected.isEmpty {", "        if false, !fin.unexpected.isEmpty {")]),
    ("P389", "a pip check stopped by a signal is read as a result", "TV93", "m2b python env changes", PUE,
     [("        guard r.status == 1 else {", "        guard r.status == 1 || true else {")]),
    # --- M2b round 16 (round-15 review, final round) ---
    ("P390", "an expected project installed only as an editable copy is not removed", "TV95", "m2b python env changes", PUE,
     [("                if present.contains(e.name) { mismatched.append(", "                if false, present.contains(e.name) { mismatched.append(")]),
    # --- M2b round 16b (round-16 review, diff-only) ---
    # P391 is RETIRED, masked by design (gate 2026-12-06): with --isolated removed, ownPipEnv still drops PIP_REQUIREMENT.
    ("P391a", "the cleanup environment keeps the user's PIP_* settings and pip.conf (--isolated left in place)", "TV97", "m2b python env changes", PUE,
     [("        var env = userPipEnv(base).filter { !$0.key.hasPrefix(\"PIP_\") }", "        var env = userPipEnv(base)"),
      ("        env[\"PIP_CONFIG_FILE\"] = \"/dev/null\"\n", "")]),
    ("P391b", "the cleanup uninstall reads the user's pip settings (neither --isolated nor the PIP_* filter)", "TV95", "m2b python env changes", PUE,
     [("\"-m\", \"pip\", \"uninstall\", \"--isolated\", \"-y\",", "\"-m\", \"pip\", \"uninstall\", \"-y\","),
      ("        var env = userPipEnv(base).filter { !$0.key.hasPrefix(\"PIP_\") }", "        var env = userPipEnv(base)")]),
    ("P392", "the switch notice says an installed project with broken dependencies was left out", "TV96", "m2b python env sources", PUE,
     [("                    let omitted = failed.filter { !broken.contains($0) }\n                    var parts", "                    let omitted = failed\n                    var parts")]),
    # --- M2b final-review fix (round 16b): pip's configuration file ---
    ("P393", "the cleanup uninstall reads pip's configuration file", "TV97", "m2b python env changes", PUE,
     [("        env[\"PIP_CONFIG_FILE\"] = \"/dev/null\"\n", "")]),
    # --- M2b round 10 (coordinator): interpreter options read like CPython's ---
    ("P356", "`-m pip` anywhere in the arguments counts (a script's own arguments take the lock)", "TV74", "m2b python env changes", PUE,
     [("        case .code, .script, .stdin, .nothing: return false\n", "        case .code, .script, .stdin, .nothing: return args.contains(\"pip\")\n")]),
    ("P357", "an unknown interpreter option is not treated as pip", "TV74", "m2b python env changes", PUE,
     [("        case .unknownOption: return true\n", "        case .unknownOption: return false\n")]),
    ("P358", "stacked flags not read (`-Ibm pip` missed)", "TV74", "m2b python env changes", PUE,
     [("                if bareFlags.contains(c) { continue }\n", "                if bareFlags.contains(c) { chars = []; break }\n")]),
    ("P359", "a separate -X/-W value read as the script", "TV74", "m2b python env changes", PUE,
     [("                    if chars.isEmpty { i += 1 }                           // the value is the next argument\n", "")]),
    ("P360", "pip's internals and ensurepip not counted", "TV74", "m2b python env changes", PUE,
     [("        m == \"pip\" || m == \"pip3\" || m == \"ensurepip\" || m.hasPrefix(\"pip.\")", "        m == \"pip\"")]),
    ("P351", "a failure is recorded before the snapshot is checked again", "TV70", "m2b python env changes", PUE,
     [("            let outcome = build(base: sel.gen, baseDir: selDir, entries: entries, previous: oldUsable ? cur.dir : nil, log: log)\n",
       "            let outcome = build(base: sel.gen, baseDir: selDir, entries: entries, previous: oldUsable ? cur.dir : nil, log: log)\n            if case .built(let e, let f, _) = outcome, !f.isEmpty, oldUsable, !acceptMissing { deleteEnv(e.id); saveState(State(failedAt: Date(), base: sel.gen, failed: f, notified: true)); return .keptOld(failed: f) }\n")]),
    ("P352", "the snapshot compares only folder times, not the parsed user layer", "TV69", "m2b python env changes", PUE,
     [("snapshot(cur, python: selPython), again == mark else {", "snapshot(cur, python: selPython), again.generation == mark.generation else {")]),
    ("P353", "an unreadable package listing read as no packages", "TV71a", "m2b python env changes", PUE,
     [("        case .failure(let f): return .failure(f)\n        }\n    }", "        case .failure: return .success(Snapshot(generation: gen, listing: Listing(digest: \"\", entries: [], unreproducible: [])))\n        }\n    }")]),
    ("P354", "a failed folder sync after the rename deletes the published environment", "TV72", "m2b python env publish", PUE,
     [("                case .publishedNotDurable(let why):\n                    // `current` already names the new environment: it stays.\n",
       "                case .publishedNotDurable(let why):\n                    deleteEnv(env.id); return .failed(why)\n")]),
    ("P355", "a first pip holds the change lock while it waits for the environment lock", "TV73", "m2b python env rebuild", PUE,
     [("        for _ in 0..<3 {\n            guard let env = current() else {\n                switch create(",
       "        let early = pip ? UserEnvLock.take(changeLockFile, exclusive: false, timeout: 3) : nil\n        defer { early?.release() }\n        for _ in 0..<3 {\n            guard let env = current() else {\n                switch create(")]),
]


def build():
    r = subprocess.run(["swift", "build", "--build-system", "native"], cwd=ROOT, capture_output=True, text=True)
    return r.returncode == 0, r.stdout[-2000:] + r.stderr[-2000:]


def selftest(group):
    with tempfile.TemporaryDirectory() as tmp:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("BRIGLIA_", "ADA_", "SM_"))}
        env.update(HOME=tmp, XDG_CONFIG_HOME=f"{tmp}/c", XDG_DATA_HOME=f"{tmp}/d")
        r = subprocess.run([str(BIN), "__packs-selftest", "--only", group], capture_output=True, text=True, env=env, timeout=900)
        return r.returncode, r.stdout + r.stderr


def apply(path, pairs):
    text = path.read_text()
    for old, new in pairs:
        if text.count(old) != 1:
            return None, f"anchor found {text.count(old)}×: {old[:60]!r}"
        text = text.replace(old, new, 1)
    return text, None


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--only")
    p.add_argument("--list", action="store_true")
    a = p.parse_args()
    chosen = set(a.only.split(",")) if a.only else None
    if a.list:
        for m in MUTATIONS:
            print(f"{m[0]:4} {m[2]:5} {m[1]}")
        return 0
    pre = break_matcher.precondition_lines(ROOT, ["TelegramConcierge/CLI/PacksSelftest*.swift"])
    caught = total = 0
    missed = []
    for mid, label, witness, group, rel, pairs in MUTATIONS:
        if chosen and mid not in chosen:
            continue
        total += 1
        path = ROOT / rel
        original = path.read_text()
        mutated, err = apply(path, pairs)
        if err:
            print(f"✖ {mid} {label}: {err}")
            missed.append(mid)
            continue
        try:
            path.write_text(mutated)
            ok, out = build()
            if not ok:
                print(f"✖ {mid} {label}: mutated tree does not compile (break not meaningful)\n{out[-800:]}")
                missed.append(mid)
                continue
            verdict = "inconclusive"
            for _ in range(2):
                rc, out = selftest(group)
                verdict = break_matcher.judge(out, rc, witness, pre)
                if verdict != "inconclusive":
                    break
            if verdict in ("assertion", "precondition"):
                caught += 1
                line = next((l for l in out.splitlines() if l.startswith(f"✖ {witness} ")), "")
                print(f"✔ {mid} caught by {witness} ({verdict}): {label} — {line[:120]}", flush=True)
            else:
                missed.append(mid)
                print(f"✖ {mid} {verdict.upper()}: {label} (witness {witness})", flush=True)
        finally:
            path.write_text(original)
    ok, _ = build()
    print(f"\n{caught}/{total} planted bugs caught; restored tree {'builds' if ok else 'DOES NOT BUILD'}"
          + (f"; missed: {','.join(missed)}" if missed else ""))
    return 0 if caught == total and ok else 1


if __name__ == "__main__":
    sys.exit(main())
