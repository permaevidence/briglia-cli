import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b: extraction end to end (§4.6), members, quarantine (§25.6)

extension PacksHarness {
    func runExtraction() {
        run("extraction") {
            try withServer { s in
                let members: [PackMember] = [PackMember(path: "bin", type: .dir), PackMember(path: "bin/rg", type: .file, size: Int64(Data("#!/bin/sh\necho ok \"$@\"\n".utf8).count),
                                                                                               sha256: RuntimeFS.sha256(Data("#!/bin/sh\necho ok \"$@\"\n".utf8))),
                                             PackMember(path: "bin/rg-link", type: .symlink, linkTarget: "rg"),
                                             PackMember(path: "share", type: .dir), PackMember(path: "share/doc", type: .file, size: 3, sha256: RuntimeFS.sha256(Data("doc".utf8)))]
                let tgz = try PacksTar.tgz([.dir("rg-1.0"), .dir("rg-1.0/bin"), .file("rg-1.0/bin/rg", "#!/bin/sh\necho ok \"$@\"\n", mode: 0o4755),
                                            .symlink("rg-1.0/bin/rg-link", "rg"), .file("rg-1.0/share/doc", "doc"), .file("other/ignored", "zzz")])
                var pin = servedPin("rg", [PacksServed(path: "/rg.tgz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "rg-1.0/", to: "")])],
                                    server: s, members: members)
                use([pin])
                let r = try install("rg")
                check("TB56", "extraction: tar.gz with pinned members installs", r.outcome == .installed, outcome(r))
                let dir = PackStorePaths.genDir(ref("rg"), 1)
                check("TB57", "extraction: unselected members are not placed", RuntimeFS.kind(dir.appendingPathComponent("other").path) == .absent)
                var st = stat()
                _ = lstat(dir.appendingPathComponent("bin/rg").path, &st)
                check("TB58", "extraction: set-id bits are cleared and the payload is read-only", st.st_mode & 0o6000 == 0 && !PacksFixture.hasWriteBit(dir),
                      String(st.st_mode, radix: 8))
                check("TB59", "extraction: .complete records the members, beside the payload", PackStore.marker(PackGenRef(pin: ref("rg"), generation: 1))?.members == members)
                // The same archive with a wrong pinned member hash.
                var bad = members
                bad[4].sha256 = String(repeating: "0", count: 64)
                var pp = pin.platform(PacksFixture.platform)!
                pp.members = bad
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.1"
                use([pin])
                let r2 = try install("rg")
                check("TB60", "extraction: a payload differing from its pinned members fails and is discarded",
                      r2.report?.cause == .archive_unsafe && r2.report?.details["reason"]?.contains("pinned members") == true && attemptLeftovers("rg").isEmpty
                      && PackStore.generations(of: ref("rg")).isEmpty, outcome(r2))
                pp.members = members + [PackMember(path: "share/missing", type: .file)]
                pin.platforms[PacksFixture.platform.rawValue] = pp
                pin.version = "1.2"
                use([pin])
                let r3 = try install("rg")
                check("TB61", "extraction: a pinned member missing from the archive fails", r3.report?.details["reason"]?.contains("missing") == true, outcome(r3))
            }
        }
        run("extraction quarantine") {
            #if os(macOS)
            try withServer { s in
                // The self-test fails (exit 9) if it runs while its own file is quarantined.
                var q = PacksTar.Member.file("p/bin/tool", "#!/bin/sh\nif /bin/ls -l@ \"$0\" | /usr/bin/grep -q com.apple.quarantine; then /bin/ls -l@ \"$0\" >&2; exit 9; fi\necho ok\n", mode: 0o755)
                q.pax = ["SCHILY.xattr.com.apple.quarantine": "0081;00000000;Safari;"]
                let tgz = try PacksTar.tgz([.dir("p"), .dir("p/bin"), q])
                let pin = servedPin("qt", [PacksServed(path: "/qt.tgz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "p/", to: "")])], server: s,
                                    selfTest: PackSelfTestSpec(timeoutSeconds: 20, steps: [.init(argv: ["bin/tool"], stdoutContains: ["ok"])]))
                use([pin])
                let r = try install("qt")
                let dir = PackStorePaths.genDir(ref("qt"), 1)
                check("TB62", "quarantine: a member that arrives quarantined is published without it (and its self-test ran)",
                      r.outcome == .installed && (try? PackQuarantine.remaining(dir)) == .some(nil), outcome(r))
            }
            let tree = group.appendingPathComponent("qtree")
            try FileManager.default.createDirectory(at: tree.appendingPathComponent("bin"), withIntermediateDirectories: true)
            let f = tree.appendingPathComponent("bin/tool")
            try Data("x".utf8).write(to: f)
            _ = setxattr(f.path, "com.apple.quarantine", "0081;00000000;Safari;", 21, 0, XATTR_NOFOLLOW)
            let had = ((try? PackQuarantine.remaining(tree)) ?? nil) != nil
            let stripped = (try? PackQuarantine.strip(tree)) != nil
            check("TB62b", "quarantine: the payload strip removes the attribute everywhere and verifies none is left",
                  had && stripped && (try? PackQuarantine.remaining(tree)) == .some(nil))
            #else
            check("TB62", "quarantine: macOS only (skipped)", true)
            #endif
        }
    }

    func runPostWalk() throws {
        let tree = group.appendingPathComponent("walk")
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data("xyz".utf8).write(to: tree.appendingPathComponent("bin/a"))
        symlink("../a-sibling", tree.appendingPathComponent("bin/ok").path)
        let fine = (try? PackPayload.validate(tree, bound: 1 << 20)) != nil
        symlink("../../outside", tree.appendingPathComponent("bin/evil").path)
        var why = ""
        do { try PackPayload.validate(tree, bound: 1 << 20) } catch { why = "\(error)" }
        check("TB117", "post-extraction walk: a link leaving the payload is refused even when no listing saw it",
              fine && why.contains("leaves the payload"), why)
        unlink(tree.appendingPathComponent("bin/evil").path)
        let big = (try? PackPayload.validate(tree, bound: 0)) != nil && (try? PackPayload.validate(tree, bound: 1)) == nil
        check("TB117b", "post-extraction walk: the payload total is bounded", big)
    }

    func runExtractionHostile() {
        run("extraction hostile") {
            try runPostWalk()
            try withServer { s in
                let cases: [(String, String, [PacksTar.Member], String)] = [
                    ("TB63", "an absolute member", [.file("/etc/evil", "x")], "absolute"),
                    ("TB64", "a `..` member", [.file("p/../../evil", "x")], "`..`"),
                    ("TB65", "a device node", [PacksTar.Member(name: "p/dev", type: "3")], "device"),
                    ("TB66", "a member written through a link", [.dir("p"), .symlink("p/l", "/tmp"), .file("p/l/evil", "x")], "below the link"),
                    ("TB67", "a selected link leaving the payload", [.dir("p"), .symlink("p/l", "../../../etc")], "leaves the payload"),
                    ("TB68", "a hard link to a path outside the archive", [.dir("p"), PacksTar.Member(name: "p/h", type: "1", link: "/etc/passwd")], "hard link"),
                ]
                for (i, c) in cases.enumerated() {
                    let id = "h\(i)"
                    let tgz = try PacksTar.tgz(c.2 + [.file("p/keep", "k")])
                    use([servedPin(id, [PacksServed(path: "/\(id).tgz", data: tgz, kind: "tar.gz", extract: [PackExtract(from: "p/", to: "")])], server: s)])
                    let r = try install(id)
                    check(c.0, "hostile tar: \(c.1) is refused before extraction, nothing left",
                          r.report?.cause == .archive_unsafe && r.report?.details["reason"]?.contains(c.3) == true && attemptLeftovers(id).isEmpty
                          && PackStore.generations(of: ref(id)).isEmpty, outcome(r))
                }
                let bomb = try PacksTar.tgz([.dir("p"), PacksTar.Member(name: "p/zero", data: Data(count: 3 << 20))])
                use([servedPin("bomb", [PacksServed(path: "/bomb.tgz", data: bomb, kind: "tar.gz", extract: [PackExtract(from: "p/", to: "")])],
                               server: s, installed: 1 << 20, peak: 2 << 20)])
                let rb = try install("bomb")
                check("TB69", "hostile tar: an expansion beyond the pinned peak is refused while listing", rb.report?.details["reason"]?.contains("pinned peak") == true, outcome(rb))
                let menus = try PacksTar.tgz([.dir("p"), .file("p/keep", "k"), .symlink("usr/bin/x", "/opt/p/keep")])
                use([servedPin("menus", [PacksServed(path: "/menus.tgz", data: menus, kind: "tar.gz", extract: [PackExtract(from: "p/", to: "")])], server: s)])
                let rm = try install("menus")
                check("TB70", "tar: an unselected escaping link is extracted to scratch only, never placed", rm.outcome == .installed
                      && RuntimeFS.kind(PackStorePaths.genDir(ref("menus"), 1).appendingPathComponent("usr").path) == .absent, outcome(rm))
            }
        }
    }

    func runZipDebInstall() {
        run("extraction zip and deb") {
            try withServer { s in
                let zip = PacksZip.build([.dir("z"), .file("z/tool", "#!/bin/sh\necho zip\n", mode: 0o100755), .symlink("z/alias", "tool"), .file("README", "x")])
                use([servedPin("zp", [PacksServed(path: "/zp.zip", data: zip, kind: "zip", extract: [PackExtract(from: "z/", to: "")])], server: s,
                               selfTest: PackSelfTestSpec(timeoutSeconds: 20, steps: [.init(argv: ["alias"], stdoutContains: ["zip"])]))])
                let rz = try install("zp")
                check("TB71", "zip: installs with its executable bit and link (self-test runs through the link)", rz.outcome == .installed, outcome(rz))
                let evil = PacksZip.build([.dir("z"), .symlink("z/l", "/etc"), .file("z/x", "y")])
                use([servedPin("ze", [PacksServed(path: "/ze.zip", data: evil, kind: "zip", extract: [PackExtract(from: "z/", to: "")])], server: s)])
                let re = try install("ze")
                check("TB72", "zip: an escaping link is refused", re.report?.cause == .archive_unsafe, outcome(re))

                let debA = try PacksDeb.deb([.dir("opt"), .dir("opt/lo"), .file("opt/lo/a", "A"), .file("opt/lo/shared", "same")])
                let debB = try PacksDeb.deb([.dir("opt/lo"), .file("opt/lo/b", "B"), .file("opt/lo/shared", "same")])
                let menus = try PacksDeb.deb([.symlink("usr/local/bin/lo", "/opt/lo/a"), .file("opt/lo/menu", "M")])
                let ball = try PacksTar.tgz([.dir("LO_deb"), .dir("LO_deb/DEBS"), PacksTar.Member(name: "LO_deb/DEBS/lo-a.deb", data: debA),
                                             PacksTar.Member(name: "LO_deb/DEBS/lo-b.deb", data: debB), PacksTar.Member(name: "LO_deb/DEBS/lo-debian-menus_1_all.deb", data: menus)])
                use([servedPin("lo", [PacksServed(path: "/lo.tgz", data: ball, kind: "deb-tarball",
                                                   extract: [PackExtract(from: "opt/lo/", to: ""), PackExtract(from: "skip-deb:lo-debian-menus", to: "")])], server: s)])
                let rd = try install("lo")
                let dir = PackStorePaths.genDir(ref("lo"), 1)
                check("TB73", "deb tarball: debs merged (identical shared file kept once), menus deb skipped, control never extracted",
                      rd.outcome == .installed && (try? PackPayload.members(dir))?.map(\.path) == ["a", "b", "shared"], "\(outcome(rd)) \((try? PackPayload.members(dir))?.map(\.path) ?? [])")
                let debC = try PacksDeb.deb([.dir("opt/lo"), .file("opt/lo/shared", "DIFFERENT")])
                let conflict = try PacksTar.tgz([.dir("D"), PacksTar.Member(name: "D/lo-a.deb", data: debA), PacksTar.Member(name: "D/lo-c.deb", data: debC)])
                use([servedPin("lc", [PacksServed(path: "/lc.tgz", data: conflict, kind: "deb-tarball", extract: [PackExtract(from: "opt/lo/", to: "")])], server: s)])
                let rc = try install("lc")
                check("TB74", "deb tarball: two debs shipping one path with different content are refused",
                      rc.report?.details["reason"]?.contains("different content") == true && attemptLeftovers("lc").isEmpty, outcome(rc))
            }
        }
    }
}
