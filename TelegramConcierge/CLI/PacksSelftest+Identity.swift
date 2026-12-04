import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension PacksHarness {
    func runIdentity() {
        run("identity and layout") {
            // TC1: canonical JSON is Python's json.dumps(sort_keys, (",",":"), ensure_ascii=False)
            let v: PackJSONValue = .object([
                "pack": .string("ripgrep"), "version": .string("16.0.0"), "triple": .string("macos-arm64"), "recipe": .int(1),
                "artifacts": .array([.object(["sha256": .string(String(repeating: "ab", count: 32)), "kind": .string("tar.gz"),
                                              "extract": .array([.object(["from": .string("rg-16/rg"), "to": .string("bin/rg")])])])]),
            ])
            let w: PackJSONValue = .object([
                "z": .string("éé\n\t\"\\/\u{01}"), "a": .array([.int(1), .int(-2), .bool(true), .null]),
                "Ä": .object(["b": .string("x"), "B": .string("y")]),
            ])
            check("TC1", "canonical JSON matches the Python vectors",
                  PackCanonicalJSON.sha256Hex(v) == "4d087d5289c7c61e49d7574a83b1ed4723aa09d81f54f05eab0d4e355062ff23"
                    && PackCanonicalJSON.encode(w) == "{\"a\":[1,-2,true,null],\"z\":\"éé\\n\\t\\\"\\\\/\\u0001\",\"Ä\":{\"B\":\"y\",\"b\":\"x\"}}"
                    && PackCanonicalJSON.sha256Hex(w) == "b529f9cf3e46f98bf8f19c5739d50b6a97e646f1cc040906da96a741f78c0c44",
                  PackCanonicalJSON.encode(w))
            let art = [PackArtifact(name: "rg.tgz", urls: ["https://a.invalid", "https://b.invalid"], sha256: String(repeating: "ab", count: 32),
                                    size: 9, kind: "tar.gz", extract: [PackExtract(from: "rg-16/rg", to: "bin/rg")])]
            let d0 = PackPin.identityDigest(pack: "ripgrep", version: "16.0.0", triple: "macos-arm64", recipe: 1, artifacts: art, lockSha256: nil)
            var art2 = art; art2[0].urls = ["https://c.invalid"]; art2[0].name = "other"
            let dUrls = PackPin.identityDigest(pack: "ripgrep", version: "16.0.0", triple: "macos-arm64", recipe: 1, artifacts: art2, lockSha256: nil)
            let dRecipe = PackPin.identityDigest(pack: "ripgrep", version: "16.0.0", triple: "macos-arm64", recipe: 2, artifacts: art, lockSha256: nil)
            let dLock = PackPin.identityDigest(pack: "ripgrep", version: "16.0.0", triple: "macos-arm64", recipe: 1, artifacts: art, lockSha256: "00")
            check("TC2", "pin identity: the vector digest; addresses do not change it, recipe and lock do",
                  d0 == "4d087d5289c7c61e49d7574a83b1ed4723aa09d81f54f05eab0d4e355062ff23" && dUrls == d0 && dRecipe != d0 && dLock != d0)
            let good = PackStorePaths.parseGeneration("26.8.3-0123456789abcdef0123456789abcdef-g12")
            let bad = ["26.8-3-0123456789abcdef0123456789abcdef-g1x", "1-0123456789abcdef0123456789abcdeF-g1",
                       "1-0123456789abcdef0123456789abcdef-g0", "1-0123456789abcdef0123456789abcdef-g01",
                       "1-0123456789abcdef0123456789abcde-g1", "-0123456789abcdef0123456789abcdef-g1"]
            check("TC3", "generation folder names parse back exactly; malformed names are not generations",
                  good == .init(version: "26.8.3", pin32: "0123456789abcdef0123456789abcdef", generation: 12)
                    && bad.allSatisfy { PackStorePaths.parseGeneration($0) == nil }
                    && !PackPin.validVersion("1-2") && !PackPin.validVersion("../x"),
                  "\(String(describing: good))")
            check("TC4", "pack IDs: store entries and odd names are refused",
                  PackPin.validID("libreoffice") && PackPin.validID("python") && !PackPin.validID("pinned")
                    && !PackPin.validID("tmp") && !PackPin.validID("Py") && !PackPin.validID("../x") && !PackPin.validID(""))
            try PackFS.ensureRoot()
            var st = stat()
            _ = lstat(PackStorePaths.root.path, &st)
            check("TC5", "store root is owner-only and excluded from Spotlight",
                  st.st_mode & 0o777 == 0o700
                    && RuntimeFS.kind(PackStorePaths.root.appendingPathComponent(".metadata_never_index").path) == .regular)
            // A pack folder that is a link out of the store is refused.
            let outside = group.appendingPathComponent("elsewhere")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: PackStorePaths.packDir("evil"), withDestinationURL: outside)
            let evil = PacksFixture.pin("evil", "1.0")
            var refused = false
            if case .failed = PackInstallLock.acquire(PacksFixture.ref(evil)) { refused = true }
            // A store file replaced by a link out of the store: never followed.
            let gamma = PacksFixture.pin("gamma", "1.0")
            let gref = PacksFixture.ref(gamma)
            let victim = outside.appendingPathComponent("victim.txt")
            try Data("untouched".utf8).write(to: victim)
            var linkRefused = false
            if case .acquired(let gl) = PackInstallLock.acquire(gref) {
                try FileManager.default.createSymbolicLink(at: PackStorePaths.pinFile(gref, "generation"), withDestinationURL: victim)
                do { _ = try PackStore.allocateGeneration(gl, attemptId: "x") } catch { linkRefused = true }
                gl.release()
            }
            // A write whose final path is a link (no read before it): only containment stops it.
            try FileManager.default.createDirectory(at: PackStorePaths.pinnedDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: PackStore.ownPinnedURL(), withDestinationURL: victim)
            var recordRefused = false
            do { try PackStore.writePinnedRecord(table: table, selections: [:]) } catch { recordRefused = true }
            try FileManager.default.removeItem(at: PackStore.ownPinnedURL())
            linkRefused = linkRefused && recordRefused
            check("TC6", "a pack folder or a store file that is a symlink is refused (no redirect out of the store)",
                  refused && linkRefused && (try? String(contentsOf: victim, encoding: .utf8)) == "untouched"
                    && PackFS.names(in: outside) == ["victim.txt"])
            // Seams (§11.2)
            setenv("BRIGLIA_PACK_TEST_FREE_BYTES", "5", 1)
            let env = ProcessInfo.processInfo.environment
            check("TC7", "test seams are honoured only by -dev versions and only for BRIGLIA_PACK_TEST_*",
                  PackSeams.env("BRIGLIA_PACK_TEST_FREE_BYTES", environment: env, version: "0.1.0-dev") == "5"
                    && PackSeams.env("BRIGLIA_PACK_TEST_FREE_BYTES", environment: env, version: "0.2.75") == nil
                    && PackSeams.env("HOME", environment: env, version: "0.1.0-dev") == nil
                    && !PackSeams.honoured(version: "0.2.75"))
            unsetenv("BRIGLIA_PACK_TEST_FREE_BYTES")
        }
    }

    func runAllocation() {
        run("generation allocation") {
            let a = PacksFixture.pin("alpha", "1.0")
            table.pins = [a]
            let r = PacksFixture.ref(a)
            guard case .acquired(let lock) = PackInstallLock.acquire(r) else { setupFailed("alloc-lock", "busy"); return }
            let (n, dir) = try PackStore.allocateGeneration(lock, attemptId: "first")
            let att = try PackStore.attempt(r)
            check("TC8", "first allocation: g1, high-water written, attempt record names it, folder created",
                  n == 1 && (try? PackStore.highWater(r)) == 1 && att?.generation == 1 && att?.attemptId == "first"
                    && RuntimeFS.kind(dir.path) == .directory)
            var blocked = false
            do { _ = try PackStore.allocateGeneration(lock, attemptId: "second") } catch { blocked = true }
            check("TC9", "allocation refuses while the previous attempt's generation is unrecovered",
                  blocked && PackStore.generations(of: r).count == 1)
            try PackStore.discardAttemptGeneration(lock)
            try PackStore.clearAttempt(lock)
            lock.release()
            let g2 = try PacksFixture.install(a)
            _ = PackStore.remove("alpha", oldOnly: false, table: table)
            let g3 = try PacksFixture.install(a)
            check("TC10", "a generation number is never reused (discarded g1, removed g2, next is g3)",
                  g2.generation == 2 && g3.generation == 3
                    && RuntimeFS.kind(PackStorePaths.pinFile(r, "generation").path) == .regular)
            // Crash right after the high-water mark: the number is burnt.
            let crashed = try runChild(["--op", "allocate", "--pack", "alpha"], env: ["BRIGLIA_PACK_TEST_CRASH": "after-high-water"])
            let after = try runChild(["--op", "allocate", "--pack", "alpha"])
            check("TC11", "a crash after the high-water write burns the number (next allocation skips it)",
                  crashed.killed && after.out.contains("RESULT g5"), "\(crashed.status) \(after.out)")
            try PackFS.write(Data("{not json".utf8), to: PackStorePaths.pinFile(r, "generation"))
            guard case .acquired(let lock2) = PackInstallLock.acquire(r) else { setupFailed("alloc-lock2", "busy"); return }
            try PackStore.discardAttemptGeneration(lock2)
            var failClosed = false
            do { _ = try PackStore.allocateGeneration(lock2, attemptId: "x") } catch { failClosed = true }
            check("TC12", "a malformed high-water mark fails closed (no guess, no reuse)", failClosed)
            lock2.release()
        }
    }
}
