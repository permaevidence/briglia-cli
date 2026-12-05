import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c round-2 corrections: TU86–TU90

final class PacksGate: @unchecked Sendable {
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var used = false
    /// Blocks the first caller only.
    func pass() {
        lock.lock(); let first = !used; used = true; lock.unlock()
        guard first else { return }
        reached.signal()
        _ = release.wait(timeout: .now() + 60)
    }
}

extension PacksHarness {
    func pinnedGeneration(_ pack: String) -> Int? {
        let me = PackProcessRef.current
        let url = PackStorePaths.pinnedDir.appendingPathComponent("\(me.pid)-\(me.start ?? 0).json")
        return (try? PackFS.readJSON(PackPinnedRecord.self, url))??.selections[pack]?.generation
    }

    func runM1cRoundTwo() {
        run("m1c r2 cancel at launch") {
            try withServer { server in
                use([try commandPin("rs", server: server)])
                let owner = try testOwner()
                let gate = PacksGate()
                owner.willLaunchHookForTesting = { _ in gate.pass() }
                _ = owner.request("rs", pins: table.digest, origin: .explicit)
                guard gate.reached.wait(timeout: .now() + 20) == .success else { throw PackStoreError("the job never reached its launch") }
                var answer: [String: Any] = [:]
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread { answer = PackOwnerSocket.handle("pack_cancel", ["pack": "rs"], owner: owner); done.signal() }
                usleep(500_000)
                gate.release.signal()          // the job now launches its supervisor
                _ = done.wait(timeout: .now() + 40)
                let r = owner.waitForJob("rs", timeout: 5)
                check("TU86", "cancel: a cancellation that lands after the stop check but before the launch still stops that supervisor; the answer comes once the job ended",
                      answer["ended"] as? Bool == true && (answer["cancelled"] as? [String]) == ["rs"] && r?.outcome != .installed
                      && !PackStore.isReady("rs", table: table).isReady && !PackStore.generations(of: ref("rs")).contains { $0.hasComplete },
                      "\(answer) \(String(describing: r))")
            }
        }
        run("m1c r2 distro closure") {
            try withServer { server in
                let leaf = try commandPin("dleaf", server: server)
                var mid = PackPin(id: "dmid", version: "1.0")
                mid.names = ["en": "Test dmid", "it": "Prova dmid"]
                mid.dependsOn = ["dleaf"]
                for p in PackPlatform.allCases { var pp = PackPlatformPin(provider: .distro); pp.distroBinaries = ["sh"]; mid.platforms[p.rawValue] = pp }
                var top = PacksFixture.pin("dtop", "1.0", deps: ["dmid"])
                for k in top.platforms.keys { top.platforms[k]?.commands = [PackCommand(name: "dtop", member: "bin/dtop")] }
                use([leaf, mid, top])
                try PacksFixture.install(top)
                var closureBefore = "ok"
                if case .notReady(let p, _) = PackStore.resolveClosure("dtop", table: table) { closureBefore = p }
                let owner = try testOwner()
                let a = owner.request("dtop", pins: table.digest, origin: .explicit)
                _ = owner.waitForJob("dtop", timeout: 30)
                check("TU87", "closure: a dependency below a system-provided pack is part of the closure; the job installs it",
                      closureBefore == "dleaf" && a.state == .installing && PackStore.isReady("dleaf", table: table).isReady
                      && server.hits("/dleaf.tar.gz") == 1, "\(closureBefore) \(a)")
            }
        }
        run("m1c r2 dependency job") {
            try withServer { server in
                let dep = try commandPin("jdep", server: server)
                var top = PacksFixture.pin("jtop", "1.0", deps: ["jdep"])
                for k in top.platforms.keys { top.platforms[k]?.commands = [PackCommand(name: "jtop", member: "bin/jtop")] }
                use([dep, top])
                try PacksFixture.install(top)
                let owner = try testOwner()
                owner.networkIsConstrained = { true }
                _ = owner.request("jdep", pins: table.digest, origin: .background)
                usleep(300_000)
                let st = owner.status("jtop")
                owner.cancel("jdep")
                _ = owner.waitForJob("jdep", timeout: 10)
                check("TU88", "closure: a running job of a dependency makes the pack `installing` (not `not_installed`)",
                      st.state == .installing && st.phase?.contains("jdep") == true, "\(st)")
            }
        }
        runShort("m1c r2 records") {
            try withServer { server in
                use([try commandPin("rv", server: server)])
                let owner = try testOwner()
                _ = owner.request("rv", pins: table.digest, origin: .explicit)
                _ = owner.waitForJob("rv", timeout: 30)
                let g1 = pinnedGeneration("rv")
                try damage("rv", generation: 1)
                let fix = toolchain(["fix", "rv"])           // another process; no invalidation reaches this owner
                _ = owner.status("rv")
                let seen = pinnedGeneration("rv")
                check("TU89", "records: a repair by another process (another profile's CLI) is followed by this owner's record at its next fresh read",
                      g1 == 1 && fix.code == 0 && seen == 2, "\(String(describing: g1)) \(String(describing: seen)) \(fix)")

                // Overlapping refreshes: the first samples g2 and pauses; g3
                // is published; a second refresh runs. The record must end
                // on g3, never the slower first sample.
                let gate = PacksGate()
                owner.recordHookForTesting = { gate.pass() }
                try damage("rv", generation: 2)
                let forced = owner
                // The first refresh forgets what it wrote, so it samples and
                // reaches the pause.
                let first = DispatchSemaphore(value: 0)
                Thread.detachNewThread { forced.recordSelectionsForcedForTesting(); first.signal() }
                guard gate.reached.wait(timeout: .now() + 10) == .success else { throw PackStoreError("first refresh did not pause") }
                let fix2 = toolchain(["fix", "rv"])           // publishes g3 while the first refresh is paused
                let second = DispatchSemaphore(value: 0)
                Thread.detachNewThread { forced.recordSelections(); second.signal() }
                usleep(300_000)
                gate.release.signal()
                _ = first.wait(timeout: .now() + 10); _ = second.wait(timeout: .now() + 10)
                owner.recordHookForTesting = nil
                check("TU90", "records: overlapping refreshes are serialised: the record ends on the newest selection",
                      fix2.code == 0 && pinnedGeneration("rv") == 3, "\(String(describing: pinnedGeneration("rv"))) \(fix2)")
            }
        }
    }
}
