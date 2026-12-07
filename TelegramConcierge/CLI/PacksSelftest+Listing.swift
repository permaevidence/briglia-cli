import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b: archive listings and their rules (plan §4.6), no installs

extension PacksHarness {
    func runM1b() {
        runListingTar()
        runListingRules()
        runListingZipDeb()
        runDownloads()
        runDownloadRefusal()
        runHints()
        runDownloadStall()
        runExtraction()
        runExtractionHostile()
        runZipDebInstall()
        runSelfTestHarness()
        runWorkers()
        runWorkerRecovery()
        runCancel()
        runCancelEdges()
        runRemoveInstall()
        runReservations()
        runDiskImage()
        runDiskImageRecovery()
        runM1bRoundOne()
        runM1bRoundTwo()
    }

    /// Lists a tar built in memory through the real reader (a pipe).
    func listTar(_ members: [PacksTar.Member], maxBytes: Int64 = 1 << 30) throws -> [PackArchiveEntry] {
        let data = PacksTar.build(members)
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw PackStoreError("pipe") }
        let w = fds[1]
        Thread.detachNewThread {
            data.withUnsafeBytes { p in
                var off = 0
                while off < p.count { let n = write(w, p.baseAddress! + off, min(65_536, p.count - off)); if n <= 0 { break }; off += n }
            }
            close(w)
        }
        defer { close(fds[0]) }
        var reader = PackTarReader(fd: fds[0])
        return try reader.list(maxBytes: maxBytes)
    }

    func violation(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch let v as PackArchiveViolation { return v.reason } catch { return "other: \(error)" }
    }

    func runListingTar() {
        run("listing tar reader") {
            let long = String(repeating: "d/", count: 60) + "file"
            let e = try listTar([.dir("./p"), .file("./p/a", "abc", mode: 0o755), .symlink("p/l", "a"), PacksTar.Member(name: long, data: Data("x".utf8)),
                                 PacksTar.Member(name: "p/h", type: "1", link: "p/a")])
            check("TB1", "tar reader: ./ stripped, kinds, sizes, modes, link targets", e.map(\.path) == ["p", "p/a", "p/l", long, "p/h"]
                  && e[1].kind == .file && e[1].size == 3 && e[1].mode == 0o755 && e[2].kind == .symlink && e[2].linkTarget == "a"
                  && e[4].kind == .hardlink && e[4].linkTarget == "p/a", "\(e)")
            check("TB2", "tar reader: a pax path longer than 100 bytes", e[3].path == long && e[3].size == 1)
            var bad = PacksTar.build([.file("a", "x")])
            bad[148] = 0x37
            check("TB3", "tar reader: a header with a wrong checksum is refused", violation {
                var fds: [Int32] = [0, 0]; _ = pipe(&fds)
                bad.withUnsafeBytes { _ = write(fds[1], $0.baseAddress, $0.count) }; close(fds[1])
                defer { close(fds[0]) }
                var r = PackTarReader(fd: fds[0]); _ = try r.list(maxBytes: 1 << 20)
            }?.contains("checksum") == true)
            let bomb = violation { _ = try self.listTar([PacksTar.Member(name: "big", data: Data(count: 4096))], maxBytes: 1000) }
            check("TB4", "tar reader: declared sizes beyond the pinned peak stop the listing", bomb?.contains("pinned peak") == true, bomb ?? "accepted")
            let truncated = violation {
                let d = PacksTar.build([.file("a", "x")]).prefix(512)
                var fds: [Int32] = [0, 0]; _ = pipe(&fds)
                d.withUnsafeBytes { _ = write(fds[1], $0.baseAddress, $0.count) }; close(fds[1])
                defer { close(fds[0]) }
                var r = PackTarReader(fd: fds[0]); _ = try r.list(maxBytes: 1 << 20)
            }
            check("TB5", "tar reader: a stream cut short is refused", truncated != nil, "accepted")
            let dirData = violation { _ = try self.listTar([PacksTar.Member(name: "l", type: "2", data: Data("zz".utf8), link: "a")]) }
            check("TB5b", "tar reader: data on a link entry is refused", dirData?.contains("carries data") == true, dirData ?? "accepted")
        }
    }

    func rules(_ e: [PackExtract], kind: String = "tar.gz") -> [PackExtractRule] { (try? PackExtractRule.parse(e, kind: kind)) ?? [] }

    func ruleViolation(_ entries: [PackArchiveEntry], _ r: [PackExtractRule], total: Int64 = 1 << 30, selected: Int64 = 1 << 30) -> String? {
        violation { _ = try PackListingRules.check(entries, rules: r, totalBound: total, selectedBound: selected) }
    }

    static func f(_ p: String, _ size: Int64 = 1) -> PackArchiveEntry { PackArchiveEntry(path: p, kind: .file, size: size, mode: 0o644, linkTarget: nil) }
    static func l(_ p: String, _ t: String?) -> PackArchiveEntry { PackArchiveEntry(path: p, kind: .symlink, size: 0, mode: 0o777, linkTarget: t) }

    func runListingRules() {
        run("listing rules") {
            let r = rules([PackExtract(from: "p/", to: "")])
            let cases: [(String, String, [PackArchiveEntry], String)] = [
                ("TB6", "absolute path", [Self.f("/etc/x")], "absolute"),
                ("TB7", "`..` component", [Self.f("p/../../x")], "`..`"),
                ("TB8", "empty component", [Self.f("p//x")], "empty path component"),
                ("TB9", "device node", [PackArchiveEntry(path: "p/d", kind: .device, size: 0, mode: 0, linkTarget: nil)], "device"),
                ("TB10", "FIFO", [PackArchiveEntry(path: "p/f", kind: .fifo, size: 0, mode: 0, linkTarget: nil)], "FIFO"),
                ("TB11", "duplicate member", [Self.f("p/a"), Self.f("p/a")], "duplicate"),
                ("TB12", "member below a link", [Self.l("p/l", "a"), Self.f("p/l/x")], "below the link"),
                ("TB13", "selected link leaving the payload", [Self.l("p/l", "../../etc")], "leaves the payload"),
                ("TB14", "absolute link target", [Self.l("p/l", "/etc/passwd")], "leaves the payload"),
                ("TB15", "hard link to a non-member", [Self.f("p/a"), PackArchiveEntry(path: "p/h", kind: .hardlink, size: 0, mode: 0, linkTarget: "q/zz")], "hard link"),
                ("TB16", "control character", [Self.f("p/a\u{1}b")], "control"),
                ("TB17", "an extract entry matching nothing", [Self.f("q/a")], "matches no member"),
            ]
            for (id, what, entries, want) in cases {
                let v = ruleViolation(entries, r)
                check(id, "listing rule: \(what) is refused", v?.contains(want) == true, v ?? "accepted")
            }
            let outside = ruleViolation([Self.f("p/a"), Self.l("usr/bin/x", "/opt/p/a")], r)
            check("TB18", "listing rule: an UNSELECTED escaping link is skipped, not placed (deb menus, §25.3 item 12)", outside == nil, outside ?? "")
            let sel = try PackListingRules.check([Self.f("p/a", 10), Self.f("q/b", 1000)], rules: r, totalBound: 2000, selectedBound: 20)
            check("TB19", "listing rule: only selected members are placed, at their mapped paths", sel.items.map(\.dest) == ["a"] && sel.selectedBytes == 10)
            let big = ruleViolation([Self.f("p/a", 30)], r, selected: 20)
            check("TB20", "listing rule: the selected total above 1.25 × installedBytes is refused", big?.contains("bound") == true, big ?? "accepted")
            let total = ruleViolation([Self.f("p/a", 10), Self.f("q/b", 5000)], r, total: 1000)
            check("TB21", "listing rule: the whole archive above its pinned peak is refused", total?.contains("pinned peak") == true, total ?? "accepted")
            let fileRule = rules([PackExtract(from: "fonts/Inter.ttf", to: "Inter.ttf"), PackExtract(from: "x/", to: "x")])
            let fsel = try PackListingRules.check([Self.f("fonts/Inter.ttf"), Self.f("fonts/Other.ttf"), Self.f("x/y")], rules: fileRule,
                                                  totalBound: 1 << 20, selectedBound: 1 << 20)
            check("TB22", "listing rule: file and folder mappings", fsel.items.map(\.dest) == ["Inter.ttf", "x/y"])
            let twice = ruleViolation([Self.f("p/a")], rules([PackExtract(from: "p/", to: ""), PackExtract(from: "p/a", to: "a2")]))
            check("TB23", "listing rule: a member selected by two entries is refused", twice?.contains("two extract entries") == true, twice ?? "accepted")
            let clash = ruleViolation([Self.f("p/a"), Self.f("q/a")], rules([PackExtract(from: "p/", to: ""), PackExtract(from: "q/", to: "")]))
            check("TB24", "listing rule: two members mapped to one path are refused", clash?.contains("map to") == true, clash ?? "accepted")
            #if os(macOS)
            let fold = ruleViolation([Self.f("p/Read"), Self.f("p/read")], r)
            check("TB25", "listing rule (macOS): names differing only in case collide", fold?.contains("duplicate") == true, fold ?? "accepted")
            #endif
            let badMap = violation { _ = try PackExtractRule.parse([PackExtract(from: "../x/", to: "")], kind: "tar.gz") }
            check("TB26", "extract map: an unsafe source is refused", badMap != nil)
            let skip = violation { _ = try PackExtractRule.parse([PackExtract(from: "skip-deb:x", to: "")], kind: "zip") }
            check("TB27", "extract map: skip-deb only for deb tarballs, never alone", skip != nil)
        }
    }

    func runListingZipDeb() {
        run("listing zip and ar") {
            let zipURL = group.appendingPathComponent("t.zip")
            try PacksZip.build([.dir("z"), .file("z/a", "hello", mode: 0o100755), .symlink("z/l", "a")]).write(to: zipURL)
            let e = try PackZipReader.list(zipURL)
            check("TB28", "zip reader: kinds, sizes, modes, stored link target", e.map(\.path) == ["z", "z/a", "z/l"] && e[1].size == 5
                  && e[1].mode == 0o755 && e[2].kind == .symlink && e[2].linkTarget == "a", "\(e)")
            try PacksZip.build([.file("../evil", "x")]).write(to: zipURL)
            let up = violation { _ = try PackListingRules.check(try PackZipReader.list(zipURL), rules: self.rules([PackExtract(from: "/", to: "")]),
                                                                totalBound: 1 << 20, selectedBound: 1 << 20) }
            check("TB29", "zip: a `..` member is refused", up?.contains("`..`") == true, up ?? "accepted")
            try Data("not a zip at all".utf8).write(to: zipURL)
            check("TB30", "zip reader: a file without a central directory is refused", violation { _ = try PackZipReader.list(zipURL) } != nil)
            let debURL = group.appendingPathComponent("t.deb")
            try PacksDeb.deb([.file("opt/a", "x")]).write(to: debURL)
            let m = try PackArReader.members(debURL)
            let data = try PackArReader.dataMember(m)
            check("TB31", "ar reader: deb members, exactly one data archive (control never chosen)",
                  m.map(\.name) == ["debian-binary", "control.tar.gz", "data.tar.gz"] && data.member.name == "data.tar.gz", "\(m)")
            try PacksDeb.ar([("debian-binary", Data("2.0\n".utf8)), ("control.tar.gz", Data())]).write(to: debURL)
            check("TB32", "ar reader: a deb without a data archive is refused", violation { _ = try PackArReader.dataMember(try PackArReader.members(debURL)) } != nil)
        }
    }
}
