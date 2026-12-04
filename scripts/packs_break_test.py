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
     [("            for dep in pin.dependsOn {", "            for dep in [String]() {")]),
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
     [("            for v in venvs where v.base == ref {", "            for v in [PackDerivedRecord]() where v.base == ref {")]),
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
