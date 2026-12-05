import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1c: the pack owner and its notices (TU50–TU59)

extension PacksHarness {
    func commandPin(_ id: String, server: PacksHTTPServer) throws -> PackPin {
        var pin = try toolPin(id, server: server)
        for k in pin.platforms.keys { pin.platforms[k]?.commands = [PackCommand(name: id, member: "bin/\(id)")] }
        return pin
    }

    func runM1cOwner() {
        run("m1c owner jobs") {
            try withServer { server in
                use([try commandPin("oa", server: server)])
                let owner = try testOwner()
                check("TU55", "owner: with no store nothing is recorded (pinned/ is never what creates the store)",
                      { owner.recordSelections(); return RuntimeFS.kind(PackStorePaths.root.path) == .absent }())
                let gate = PacksGate()
                owner.willLaunchHookForTesting = { _ in gate.pass() }
                let a1 = owner.request("oa", pins: table.digest, origin: .explicit)
                let a2 = owner.request("oa", pins: table.digest, origin: .launcher)
                // While the job is held before its launch, a fresh read caches
                // `not installed`; only publication may drop it.
                _ = gate.reached.wait(timeout: .now() + 20)
                owner.invalidate("oa")
                let cached = owner.readiness("oa")
                gate.release.signal()
                let r = owner.waitForJob("oa", timeout: 30)
                check("TU50", "owner: two requests for one pack join one job (one download), both answered `installing`",
                      a1.state == .installing && a2.state == .installing && r?.outcome == .installed && server.hits("/oa.tar.gz") == 1
                      && owner.jobsStarted == 1,
                      "\(a1) \(a2) \(String(describing: r))")
                let afterJob = owner.readiness("oa")
                check("TU51", "owner: publication drops the cached readiness (`not installed` cached while the job is held, `ready` read after it)",
                      cached == .notInstalled && afterJob.isReady, "\(cached) \(afterJob)")
                let me = PackProcessRef.current
                let rec = try? PackFS.readJSON(PackPinnedRecord.self, PackStorePaths.pinnedDir.appendingPathComponent("\(me.pid)-\(me.start ?? 0).json"))
                check("TU56", "owner: after an install it records what this process selects in pinned/ (for status and the old classification)",
                      rec?.selections["oa"]?.generation == r?.generation, "\(String(describing: rec))")
                // Another process installs while this owner holds a cached
                // `not installed`: the cache may be stale for ≤ 60 s, a
                // request never is.
                use([try commandPin("ob", server: server)])
                let owner2 = try testOwner()
                _ = owner2.readiness("ob")
                _ = try install("ob")
                let stale = owner2.readiness("ob")
                let fresh = owner2.request("ob", pins: table.digest, origin: .launcher)
                check("TU52", "owner: a cached answer can be stale, but a request re-reads the store (another process's install is seen)",
                      stale == .notInstalled && fresh.state == .ready, "\(stale) \(fresh)")
            }
        }
        run("m1c owner closure") {
            try withServer { server in
                let dep = try commandPin("odep", server: server)
                var top = PacksFixture.pin("otop", "1.0", deps: ["odep"])
                for k in top.platforms.keys { top.platforms[k]?.commands = [PackCommand(name: "otop", member: "bin/otop")] }
                use([dep, top])
                try PacksFixture.install(top)
                let owner = try testOwner()
                let a = owner.request("otop", pins: table.digest, origin: .launcher)
                _ = owner.waitForJob("otop", timeout: 30)
                check("TU49", "owner: a ready pack whose dependency is missing is not answered `ready`; the job installs the dependency",
                      a.state == .installing && PackStore.isReady("odep", table: table).isReady && server.hits("/odep.tar.gz") == 1,
                      "\(a) \(PackStore.isReady("odep", table: table))")
            }
        }
        run("m1c owner network") {
            try withServer { server in
                use([try commandPin("oc", server: server)])
                let owner = try testOwner()
                owner.networkIsConstrained = { true }
                let a = owner.request("oc", pins: table.digest, origin: .background)
                usleep(1_500_000)
                let waiting = owner.status("oc")
                check("TU53", "owner: background work waits while the network is constrained (nothing downloaded)",
                      a.state == .installing && waiting.phase == "waiting_for_network" && server.hits("/oc.tar.gz") == 0, "\(waiting)")
                _ = owner.request("oc", pins: table.digest, origin: .launcher)
                let r = owner.waitForJob("oc", timeout: 40)
                check("TU54", "owner: an explicit need lifts the wait and the install proceeds",
                      r?.outcome == .installed && server.hits("/oc.tar.gz") == 1, "\(String(describing: r))")
            }
        }
        run("m1c owner refusal") {
            try withServer { server in
                var pin = try commandPin("od", server: server)
                for k in pin.platforms.keys { pin.platforms[k]?.artifacts[0].sha256 = String(repeating: "c", count: 64) }
                use([pin])
                let owner = try testOwner()
                var notices: [String] = []
                let nlock = NSLock()
                owner.refusalSink = { nlock.lock(); notices.append($0); nlock.unlock() }
                _ = owner.request("od", pins: table.digest, origin: .launcher)
                let r = owner.waitForJob("od", timeout: 30)
                let hits = server.hits("/od.tar.gz")
                let again = owner.request("od", pins: table.digest, origin: .explicit)
                nlock.lock(); let n = notices; nlock.unlock()
                check("TU57", "owner: a second fingerprint mismatch sends exactly one owner notice; the next request answers `refused` without downloading",
                      r?.report?.step == .refused && n.count == 1 && n[0].contains("did not match its fingerprint twice")
                      && again.state == .failed && again.report?.step == .refused && server.hits("/od.tar.gz") == hits, "\(n) \(again)")
            }
        }
        run("m1c owner failure hold") {
            try withServer { server in
                var pin = try commandPin("oe", server: server)
                for k in pin.platforms.keys { pin.platforms[k]?.artifacts[0].urls = [server.url("/missing.tar.gz")] }
                use([pin])
                let owner = try testOwner()
                _ = owner.request("oe", pins: table.digest, origin: .launcher)
                _ = owner.waitForJob("oe", timeout: 30)
                let hits = server.hits("/missing.tar.gz")
                let held = owner.request("oe", pins: table.digest, origin: .launcher)
                let explicit = owner.request("oe", pins: table.digest, origin: .explicit)
                _ = owner.waitForJob("oe", timeout: 30)
                check("TU58", "owner: a launcher asking right after a failed attempt gets that failure (no new download); an explicit request tries again",
                      held.state == .failed && held.report?.step == .download && explicit.state == .installing
                      && server.hits("/missing.tar.gz") > hits, "\(held) \(explicit)")
            }
        }
        run("m1c owner notices") {
            PackNoticeOutbox.fileOverride = group.appendingPathComponent("pack-notices.json")
            defer { PackNoticeOutbox.fileOverride = nil }
            let box = PackNoticeOutbox()
            box.retrySeconds = 1
            let sent = PacksSendLog()
            box.sender = { text in sent.attempt(text) }
            sent.accept = false
            box.enqueue("first")
            box.enqueue("second")
            usleep(300_000)
            let kept = box.load().map(\.text)
            sent.accept = true
            _ = waitFor(10) { box.load().isEmpty }
            check("TU59", "notices: undelivered owner notices stay on disk and go out in order once a channel takes them",
                  kept == ["first", "second"] && sent.delivered == ["first", "second"] && RuntimeFS.kind(PackNoticeOutbox.file.path) == .absent,
                  "\(kept) \(sent.delivered)")
            // Plan §30.9: the macOS app installer's chat line goes through
            // this queue, and its download waits (bounded) for the delivery.
            sent.accept = false
            let t0 = Date()
            let late = PacksAsyncResult<Bool>()
            late.start { await box.enqueueAndWait("line", timeout: 0.5) }
            let lateValue = late.wait(10)
            let waited = Date().timeIntervalSince(t0)
            let queued = box.load().map(\.text)
            sent.accept = true
            let taken = PacksAsyncResult<Bool>()
            taken.start { await box.enqueueAndWait("next", timeout: 10) }
            let takenValue = taken.wait(15)
            check("TU93", "notices: enqueueAndWait gives up after its timeout leaving the notice queued, and returns true once a channel took it, in order",
                  lateValue == false && waited >= 0.5 && queued == ["line"] && takenValue == true
                    && sent.delivered == ["first", "second", "line", "next"] && box.load().isEmpty,
                  "\(String(describing: lateValue)) \(waited) \(queued) \(String(describing: takenValue)) \(sent.delivered)")
        }
    }
}

/// The value of one async call, waited for from synchronous selftest code.
final class PacksAsyncResult<T: Sendable>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var value: T?
    func start(_ body: @escaping @Sendable () async -> T) { Task { self.value = await body(); self.done.signal() } }
    func wait(_ seconds: TimeInterval) -> T? { done.wait(timeout: .now() + seconds) == .timedOut ? nil : value }
}

/// A sender that can refuse (no channel) and records what it delivered.
final class PacksSendLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _accept = true
    private var _delivered: [String] = []
    var accept: Bool { get { lock.lock(); defer { lock.unlock() }; return _accept } set { lock.lock(); _accept = newValue; lock.unlock() } }
    var delivered: [String] { lock.lock(); defer { lock.unlock() }; return _delivered }
    func attempt(_ text: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if _accept { _delivered.append(text) }
        return _accept
    }
}
