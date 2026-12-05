import Foundation

// MARK: - M1b: disk images (§4.6 "dmg", §25.3 item 9). Real hdiutil, macOS only.

extension PacksHarness {
    func makeDMG(_ name: String) throws -> Data {
        let src = group.appendingPathComponent("\(name)-src/Payload/bin")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let tool = src.appendingPathComponent("tool")
        try Data("#!/bin/sh\necho dmg\n".utf8).write(to: tool)
        chmod(tool.path, 0o755)
        let out = group.appendingPathComponent("\(name).dmg")
        guard let hdiutil = PackTool.hdiutil.path,
              PacksRun.run(hdiutil, ["create", "-quiet", "-ov", "-format", "UDZO", "-volname", "BrigliaFixture",
                                     "-srcfolder", group.appendingPathComponent("\(name)-src").path, out.path]) == 0 else {
            throw PackStoreError("hdiutil create failed")
        }
        return try Data(contentsOf: out)
    }

    func dmgPin(_ id: String, server s: PacksHTTPServer) throws -> PackPin {
        servedPin(id, [PacksServed(path: "/\(id).dmg", data: try makeDMG(id), kind: "dmg", extract: [PackExtract(from: "Payload/", to: "")])],
                  server: s, selfTest: PackSelfTestSpec(timeoutSeconds: 20, steps: [.init(argv: ["bin/tool"], stdoutContains: ["dmg"])]))
    }

    func attachedUnder(_ prefix: String) -> [PackMountEntry] {
        (PackDiskImage.listing() ?? []).filter { e in
            PackDiskImage.canonical(e.imagePath).hasPrefix(PackDiskImage.canonical(prefix)) ||
                e.mountpoints.contains { PackDiskImage.canonical($0).hasPrefix(PackDiskImage.canonical(prefix)) }
        }
    }

    func detachAll(under prefix: String) {
        for e in attachedUnder(prefix) {
            if let d = e.wholeDisk, let h = PackTool.hdiutil.path { PacksRun.run(h, ["detach", "-force", d]) }
        }
    }

    func attach(_ image: String, at mp: String) -> Bool {
        guard let h = PackTool.hdiutil.path else { return false }
        try? FileManager.default.createDirectory(atPath: mp, withIntermediateDirectories: true)
        return PacksRun.run(h, ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mp, image]) == 0
    }

    func runDiskImage() {
        run("disk image") {
            #if os(macOS)
            defer { detachAll(under: base.path) }
            try withServer { s in
                use([try dmgPin("dm", server: s)])
                let r = try install("dm")
                check("TB107", "dmg: attached read-only at its scratch mountpoint, copied, detached, published",
                      r.outcome == .installed && attachedUnder(PackStorePaths.root.path).isEmpty && attemptLeftovers("dm").isEmpty, outcome(r))
                // Crash with the image attached, beside a foreign mount.
                let foreignImage = group.appendingPathComponent("foreign.dmg")
                try makeDMG("foreign").write(to: foreignImage)
                let foreignMP = group.appendingPathComponent("foreign-mount").path
                let foreignOK = attach(foreignImage.path, at: foreignMP)
                var pin = try dmgPin("dc", server: s)
                use([pin])
                _ = try install("dc", env: ["BRIGLIA_PACK_TEST_CRASH": "dmg-attached"])
                let ownBefore = attachedUnder(PackStorePaths.root.path).count
                let rec = recoverNow("dc")
                check("TB108", "dmg recovery: detaches only the attempt's own image (found by its mountpoint), the foreign mount stays",
                      foreignOK && ownBefore == 1 && rec?.kind == .clean && attachedUnder(PackStorePaths.root.path).isEmpty
                      && !attachedUnder(foreignMP).isEmpty && attemptLeftovers("dc").isEmpty, "\(String(describing: rec)) own=\(ownBefore)")
                detachAll(under: foreignMP)
                // Interrupted before attach ran: unresolved, nothing deleted.
                pin.version = "2.0"
                use([pin])
                _ = try install("dc", env: ["BRIGLIA_PACK_TEST_CRASH": "dmg-attaching"])
                let a = attempt("dc")
                let rec2 = recoverNow("dc")
                let scratch = a.map { PackRecovery.scratchDir(ref("dc"), attemptId: $0.attemptId) }
                check("TB109", "dmg recovery: an `attaching` state with nothing listed is unresolved; the attempt is parked whole (record, scratch, reservation)",
                      a != nil && rec2?.kind == .clean && rec2?.parkedUnresolved.first?.contains("restarting the Mac") == true
                      && PackRecovery.parked(ref("dc")).map(\.attemptId) == [a!.attemptId] && attempt("dc") == nil
                      && scratch.map { RuntimeFS.kind($0.path) == .directory } == true
                      && PackStore.reservations().contains { $0.name.hasPrefix(ref("dc").pin32) }, "\(String(describing: rec2))")
                let state = scratch.flatMap { try? PackDiskImage.readState($0) }
                let lateOK = state.map { attach($0.image, at: $0.mountpoint) } ?? false
                let rec3 = recoverNow("dc")
                check("TB110", "dmg recovery: when the attach completes later, the next recovery detaches it and cleans the parked attempt",
                      lateOK && rec3?.kind == .clean && rec3?.parkedUnresolved.isEmpty == true && PackRecovery.parked(ref("dc")).isEmpty
                      && attachedUnder(PackStorePaths.root.path).isEmpty && attemptLeftovers("dc").isEmpty,
                      "\(String(describing: rec3))")
                pin.version = "3.0"
                use([pin])
                _ = try install("dc", env: ["BRIGLIA_PACK_TEST_CRASH": "dmg-attaching"])
                if let a = attempt("dc") {
                    let sc = PackRecovery.scratchDir(ref("dc"), attemptId: a.attemptId)
                    if var st = try PackDiskImage.readState(sc) { st.bootId = "another-boot"; try PackDiskImage.writeState(st, sc) }
                }
                let rec4 = recoverNow("dc")
                check("TB111", "dmg recovery: a changed boot id resolves an `attaching` state", rec4?.kind == .clean && attemptLeftovers("dc").isEmpty,
                      "\(String(describing: rec4))")
            }
            #else
            check("TB107", "dmg: macOS only (skipped)", true)
            #endif
        }
    }

    func runDiskImageRecovery() {
        run("disk image rules") {
            let st = PackAttachState(state: .attaching, image: "/x/a0", mountpoint: "/x/mount", device: nil, bootId: "b1", at: Date())
            let own = PackMountEntry(imagePath: "/x/a0", devices: ["/dev/disk9", "/dev/disk9s1"], mountpoints: ["/x/mount"])
            let foreign = PackMountEntry(imagePath: "/y/b", devices: ["/dev/disk8"], mountpoints: ["/y/m"])
            check("TB112", "dmg rules: an unreadable listing is unresolved", { if case .unresolved = PackDiskImage.decide(state: st, currentBoot: "b1", listing: nil) { return true }; return false }())
            check("TB113", "dmg rules: own mount (by mountpoint or image path) → detach its whole disk; foreign never",
                  PackDiskImage.decide(state: st, currentBoot: "b1", listing: [foreign, own]) == .detach("/dev/disk9")
                  && PackDiskImage.decide(state: st, currentBoot: "b1", listing: [PackMountEntry(imagePath: "/x/a0", devices: ["/dev/disk7"], mountpoints: [])]) == .detach("/dev/disk7")
                  && { if case .unresolved = PackDiskImage.decide(state: st, currentBoot: "b1", listing: [foreign]) { return true }; return false }())
            var failed = st; failed.state = .attachFailed
            var detached = st; detached.state = .detached
            check("TB114", "dmg rules: attach_failed/detached with nothing listed are resolved; listed again → detach",
                  PackDiskImage.decide(state: failed, currentBoot: "b1", listing: [foreign]) == .resolved
                  && PackDiskImage.decide(state: detached, currentBoot: "b1", listing: [own]) == .detach("/dev/disk9"))
            check("TB115", "dmg rules: another boot resolves `attaching`", PackDiskImage.decide(state: st, currentBoot: "b2", listing: [foreign]) == .resolved)
            #if os(macOS)
            let tmp = PackStorePaths.tmpDir.appendingPathComponent("mounted-test")
            try PackFS.ensureDir(PackDiskImage.mountURL(tmp))
            try PackFS.write(Data("k".utf8), to: tmp.appendingPathComponent("a-keep"))
            let img = group.appendingPathComponent("m.dmg")
            try makeDMG("m").write(to: img)
            let mounted = attach(img.path, at: PackDiskImage.mountURL(tmp).path)
            let refused = (try? PackRecovery.removeScratch(tmp)) == nil
            check("TB116", "dmg rules: a scratch folder is never deleted while its mount/ is a mount point",
                  mounted && refused && RuntimeFS.kind(tmp.path) == .directory
                  && RuntimeFS.kind(tmp.appendingPathComponent("a-keep").path) == .regular)
            detachAll(under: tmp.path)
            #endif
        }
    }
}
