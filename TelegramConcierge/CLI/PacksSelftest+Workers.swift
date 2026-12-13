import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// MARK: - M1b: self-test harness (§7.4), worker groups and their recovery (§4.1)

extension PacksHarness {
    func runSelfTestHarness() {
        run("selftest harness") {
            try withServer { s in
                use([try toolPin("st", server: s, selfTest: PackSelfTestSpec(timeoutSeconds: 20, steps: [.init(argv: ["bin/st", "hello"], stdoutContains: ["ok hello"])]))])
                let ok = try install("st")
                check("TB75", "self-test: a passing self-test publishes, its result in .complete", ok.outcome == .installed
                      && PackStore.marker(PackGenRef(pin: ref("st"), generation: 1))?.selfTest.result == "passed", outcome(ok))
                use([try toolPin("sf", server: s, script: "#!/bin/sh\necho token=abc123 >&2\nexit 3\n",
                                 selfTest: PackSelfTestSpec(timeoutSeconds: 20, steps: [.init(argv: ["bin/sf"])]))])
                let bad = try install("sf")
                check("TB76", "self-test: a failing step is step selftest, its exit code and a redacted stderr tail, nothing published",
                      bad.report?.step == .selftest && bad.report?.details["exit_code"] == "3" && bad.report?.details["stderr_tail"]?.contains("abc123") == false
                      && PackStore.generations(of: ref("sf")).isEmpty && attemptLeftovers("sf").isEmpty, outcome(bad))
                use([try toolPin("sh", server: s, script: "#!/bin/sh\nexec sleep 300\n", selfTest: PackSelfTestSpec(timeoutSeconds: 2, steps: [.init(argv: ["bin/sh"])]))])
                let t0 = Date()
                let hang = try install("sh")
                check("TB77", "self-test: a hang (e.g. at a prompt) fails at its deadline and its group is gone",
                      hang.report?.step == .selftest && hang.report?.details["reason"]?.contains("did not finish") == true
                      && Date().timeIntervalSince(t0) < 15 && attemptLeftovers("sh").isEmpty, outcome(hang))
                use([try toolPin("so", server: s, selfTest: PackSelfTestSpec(timeoutSeconds: 20, steps: [.init(argv: ["bin/so"], stdoutContains: ["never printed"])]))])
                let out = try install("so")
                check("TB78", "self-test: missing expected output fails", out.report?.cause == .selftest_failed, outcome(out))
            }
        }
    }

    /// A pack whose self-test leaves `started` in its scratch and then
    /// sleeps (optionally forking a child first): a running worker to kill.
    func sleeperPin(_ id: String, server s: PacksHTTPServer, script: String) throws -> PackPin {
        try toolPin(id, server: s, script: script,
                    selfTest: PackSelfTestSpec(timeoutSeconds: 120, steps: [.init(argv: ["bin/\(id)", "{scratch}"])]))
    }

    func scratchOf(_ id: String) -> URL? {
        guard let a = attempt(id) else { return nil }
        return PackRecovery.scratchDir(ref(id), attemptId: a.attemptId).appendingPathComponent("selftest")
    }

    func runWorkers() {
        run("workers") {
            try withServer { s in
                use([try sleeperPin("wk", server: s, script: "#!/bin/sh\ntouch \"$1/started\"\nexec sleep 300\n")])
                let (p, out) = try startInstallChild("wk")
                let started = waitFor(30) { scratchOf("wk").map { RuntimeFS.kind($0.appendingPathComponent("started").path) != .absent } ?? false }
                let a = attempt("wk")
                let g = a?.workerGroups.last
                check("TB79", "workers: each step is recorded {pgid, leader pid+start, step} before it runs", started && g?.step == "selftest-0"
                      && g?.leaderStart == RuntimeProcessIdentity.startTime(pid: g?.leaderPid ?? -1), "\(String(describing: a))")
                let supervisorGroup = a?.supervisor.map { getpgid($0.pid) } ?? -1
                check("TB80", "workers: the leader leads its own group, apart from the supervisor's",
                      g.map { getpgid($0.leaderPid) == $0.pgid && $0.pgid == $0.leaderPid && $0.pgid != supervisorGroup } == true)
                if let sup = a?.supervisor { kill(sup.pid, SIGKILL) }
                _ = childResult(p, out)
                let lockFree: Bool = {
                    if case .acquired(let l) = PackInstallLock.acquire(ref("wk"), timeout: 2) { l.release(); return true }
                    return false
                }()
                check("TB81", "workers: the install lock is not inherited (free while the orphaned worker lives)",
                      lockFree && g.map { kill($0.leaderPid, 0) == 0 } == true)
                guard case .acquired(let lock) = PackInstallLock.acquire(ref("wk"), timeout: 2) else { throw PackStoreError("lock") }
                let rec = PackRecovery.recover(lock)
                lock.release()
                check("TB82", "recovery: a recorded leader alive with its start time → its group is killed and confirmed gone, then cleanup",
                      rec.kind == .clean && rec.killedGroups == [g?.pgid ?? -2] && g.map { PackProcessTable.groupGone($0.pgid) == true } == true
                      && attemptLeftovers("wk").isEmpty && PackStore.generations(of: ref("wk")).isEmpty, "\(rec)")
                // Supervisor death before the gate opens: the worker never runs.
                use([try sleeperPin("wg", server: s, script: "#!/bin/sh\ntouch \"$1/started\"\nexec sleep 300\n")])
                let gate = try install("wg", env: ["BRIGLIA_PACK_TEST_CRASH": "worker-recorded-selftest-0"])
                let ran = scratchOf("wg").map { RuntimeFS.kind($0.appendingPathComponent("started").path) != .absent } ?? false
                let gg = attempt("wg")?.workerGroups.last
                check("TB83", "workers: a supervisor that dies before release leaves a worker that never runs",
                      gate.outcome == .failed && !ran && gg.map { g in waitFor(10) { PackProcessTable.groupGone(g.pgid) == true } } == true, outcome(gate))
                guard case .acquired(let l2) = PackInstallLock.acquire(ref("wg"), timeout: 2) else { throw PackStoreError("lock") }
                let rec2 = PackRecovery.recover(l2)
                l2.release()
                check("TB84", "recovery: groups already gone need no signal; the attempt is cleaned", rec2.kind == .clean && rec2.killedGroups.isEmpty
                      && attemptLeftovers("wg").isEmpty, "\(rec2)")
            }
        }
    }

    func recoverNow(_ id: String) -> PackRecoveryOutcome? {
        guard case .acquired(let l) = PackInstallLock.acquire(ref(id), timeout: 5) else { return nil }
        defer { l.release() }
        return PackRecovery.recover(l)
    }

    func runWorkerRecovery() {
        run("worker recovery") {
            try withServer { s in
                // Post-record descendant: leader and supervisor die, a child stays.
                use([try sleeperPin("wd", server: s, script: "#!/bin/sh\nsleep 300 &\necho $! > \"$1/child\"\ntouch \"$1/started\"\nexec sleep 300\n")])
                let (p, out) = try startInstallChild("wd")
                let ready = waitFor(30) { scratchOf("wd").map { RuntimeFS.kind($0.appendingPathComponent("started").path) != .absent } ?? false }
                guard ready, let a = attempt("wd"), let sup = a.supervisor, sup.pid > 0,
                      let supStart = sup.start, RuntimeProcessIdentity.startTime(pid: sup.pid) == supStart,
                      let g = a.workerGroups.last, g.pgid > 0, g.leaderPid == g.pgid,
                      let start = g.leaderStart, RuntimeProcessIdentity.startTime(pid: g.leaderPid) == start,
                      let scratch = scratchOf("wd"),
                      let raw = try? String(contentsOf: scratch.appendingPathComponent("child"), encoding: .utf8),
                      let child = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)), child > 0,
                      let member = PackProcessTable.liveMembers(of: g.pgid)?.first(where: {
                          $0.pid == child && $0.ppid == g.leaderPid && $0.start > 0
                      }) else {
                    _ = try? PackCancel.request(ref("wd"))
                    _ = childResult(p, out)
                    throw PackStoreError("TB85 could not identify the worker and its child")
                }
                kill(sup.pid, SIGKILL)
                kill(g.leaderPid, SIGKILL)
                _ = childResult(p, out)
                usleep(300_000)
                let rec = recoverNow("wd")
                var survivorsOK = false
                if case .survivors(let list)? = rec?.kind {
                    survivorsOK = list.contains { $0.pid == child && $0.ppid > 0 && !$0.command.isEmpty && $0.start == member.start }
                }
                check("TB85", "recovery: leader gone, member present → survivors_unconfirmed (pid, parent, start, command), never signalled",
                      survivorsOK && kill(child, 0) == 0, "\(String(describing: rec))")
                check("TB86", "recovery: with survivors nothing is deleted and the report says what to check",
                      attempt("wd") != nil && rec?.report?.userAction?.contains("kill -TERM \(child)") == true && rec?.report?.userMustAct == true)
                // Recovery may itself have killed the child (P60). Never
                // signal a reused PID after the original parent has exited.
                guard let live = PackProcessTable.liveMembers(of: g.pgid) else { throw PackStoreError("TB85 process table") }
                if let current = live.first(where: { $0.pid == child }) {
                    guard current.start == member.start else { throw PackStoreError("TB85 child PID reused") }
                    kill(child, SIGKILL)
                    _ = waitFor(5) { kill(child, 0) != 0 }
                } else if survivorsOK {
                    throw PackStoreError("TB85 could not confirm the surviving child's identity")
                }
                let rec2 = recoverNow("wd")
                check("TB87", "recovery: once the group is gone the next recovery cleans", rec2?.kind == .clean && attemptLeftovers("wd").isEmpty, "\(String(describing: rec2))")
                try runLeaderExitRecovery()
                try runPgidReuse()
            }
        }
    }

    /// TB88 (r7-1). Own and reap the leader ourselves so the second leader
    /// check does not depend on a container's init reaping an orphan.
    private func runLeaderExitRecovery() throws {
        let label = "recovery: a leader that exits after SIGTERM leaving a child → survivors_unconfirmed, no SIGKILL"
        let pin = PackPinRef(pack: "wt", version: "1.0", digest: String(repeating: "b", count: 64))
        guard case .acquired(let lock) = PackInstallLock.acquire(pin, timeout: 2) else { throw PackStoreError("lock") }
        defer { lock.release() }
        _ = try PackStore.allocateGeneration(lock, attemptId: "wt")

        // The child's read sees EOF only when we close the sole writer.
        // Publish readiness from the child after it has opened the FIFO
        // and installed its signal dispositions, before recovery sends TERM.
        let fifo = group.appendingPathComponent("wt-release").path
        let ready = fifo + ".ready"
        guard mkfifo(fifo, 0o600) == 0 else { throw PackStoreError("TB88 mkfifo") }
        defer { unlink(fifo); unlink(ready) }
        let gate = open(fifo, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard gate >= 0 else { throw PackStoreError("TB88 open FIFO") }
        guard let leader = PacksRun.spawnGroup([selfPath, "__packs-selftest", "--op", "tb88-leader", "--pack", fifo]) else {
            close(gate)
            throw PackStoreError("TB88 spawn")
        }
        let exitedOnTerm = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var status: Int32 = 0
            var result: Int32
            repeat { result = waitpid(leader, &status, 0) } while result == -1 && errno == EINTR
            if result == leader && status == 0 { exitedOnTerm.signal() }
        }
        defer {
            close(gate)
            if waitFor(5, { PackProcessTable.groupGone(leader) == true }) { _ = PackRecovery.recover(lock) }
        }
        var child: PackProcessInfo?
        let started = waitFor(30) {
            guard let raw = try? String(contentsOfFile: ready, encoding: .utf8),
                  let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
            child = PackProcessTable.liveMembers(of: leader)?.first { $0.pid == pid && $0.ppid == leader && $0.start > 0 }
            return child != nil
        }
        guard started, let child, let start = RuntimeProcessIdentity.startTime(pid: leader), getpgid(leader) == leader else {
            setupFailed("TB88", "leader \(leader) and its live child were not ready in the same group")
            return
        }
        try PackSupervisorRecords.appendWorker(lock, .init(pgid: leader, leaderPid: leader, leaderStart: start, step: "selftest-0"))
        let rec = PackRecovery.recover(lock)
        guard exitedOnTerm.wait(timeout: .now() + 1) == .success else {
            setupFailed("TB88", "could not confirm leader \(leader) exited on TERM")
            return
        }
        func sameChild(_ p: PackProcessInfo) -> Bool { p.pid == child.pid && p.start == child.start && p.pgid == leader }
        var reported = false
        if case .survivors(let list) = rec.kind { reported = list.contains(where: sameChild) }
        let alive = PackProcessTable.liveMembers(of: leader)?.contains(where: sameChild) == true
        check("TB88", label, reported && rec.report?.cause == .survivors_unconfirmed
              && rec.killedGroups.isEmpty && alive && kill(child.pid, 0) == 0,
              "\(rec) leader=\(leader) exitedOnTerm=true child=\(child.pid) alive=\(alive)")
    }

    /// The recorded group's number now belongs to an unrelated group whose
    /// leader identity differs: recovery kills nothing.
    func runPgidReuse() throws {
        guard let sh = PacksRun.spawnGroup(["/bin/sh", "-c", "sleep 300 & exit 0"]) else { throw PackStoreError("spawn") }
        var st: Int32 = 0
        waitpid(sh, &st, 0)
        let fake = PackPinRef(pack: "reuse", version: "1.0", digest: String(repeating: "c", count: 64))
        guard case .acquired(let lock) = PackInstallLock.acquire(fake, timeout: 2) else { throw PackStoreError("lock") }
        defer { lock.release() }
        _ = try PackStore.allocateGeneration(lock, attemptId: "reuse")
        try PackSupervisorRecords.appendWorker(lock, .init(pgid: sh, leaderPid: sh, leaderStart: 12345, step: "extract"))
        let members = PackProcessTable.liveMembers(of: sh) ?? []
        let rec = PackRecovery.recover(lock)
        var ok = false
        if case .survivors = rec.kind { ok = true }
        check("TB89", "PGID reuse: the group's leader is gone (foreign members remain) → nothing killed, survivors reported",
              ok && !members.isEmpty && members.allSatisfy { kill($0.pid, 0) == 0 }, "\(rec)")
        guard let leader = PacksRun.spawnGroup(["/bin/sleep", "300"]) else { throw PackStoreError("spawn") }
        var a = try PackStore.attempt(fake)!
        a.workerGroups = [.init(pgid: leader, leaderPid: leader, leaderStart: (RuntimeProcessIdentity.startTime(pid: leader) ?? 0) &+ 7, step: "extract")]
        try PackFS.writeJSON(a, PackStorePaths.pinFile(fake, "attempt.json"))
        let rec2 = PackRecovery.recover(lock)
        var ok2 = false
        if case .survivors = rec2.kind { ok2 = true }
        check("TB90", "PGID reuse: a live process with the pid but another start time is never signalled", ok2 && kill(leader, 0) == 0, "\(rec2)")
        a.bootId = "another-boot"
        try PackFS.writeJSON(a, PackStorePaths.pinFile(fake, "attempt.json"))
        let rec3 = PackRecovery.recover(lock)
        check("TB91", "recovery: a different boot id counts every group as gone (nothing signalled)", rec3.kind == .clean && kill(leader, 0) == 0, "\(rec3)")
        for m in members { kill(m.pid, SIGKILL) }
        kill(leader, SIGKILL); waitpid(leader, &st, 0)
    }
}

extension PacksSelftestOps {
    /// TB88's group leader. Unlike the worker launcher, spawnGroup inherits
    /// ignored signals and the calling thread's mask. Handle TERM directly
    /// before the child can announce readiness, even while blocked in waitpid.
    static func tb88Leader(fifo: String) -> Never {
        signal(SIGTERM, { _ in _exit(0) })
        var term = sigset_t()
        sigemptyset(&term)
        sigaddset(&term, SIGTERM)
        guard pthread_sigmask(SIG_UNBLOCK, &term, nil) == 0 else { _exit(2) }

        // No new process group. Only the harness holds the FIFO writer.
        let script = """
        exec < "$1" >/dev/null 2>&1
        trap "" TERM HUP
        echo "$$" > "$1.ready" || exit 2
        read -r release
        """
        let words = ["/bin/sh", "-c", script, "child", fifo]
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        var child: pid_t = 0
        let rc = posix_spawn(&child, "/bin/sh", nil, nil, argv, environ)
        for arg in argv { free(arg) }
        guard rc == 0 else { _exit(2) }
        var status: Int32 = 0
        while waitpid(child, &status, 0) < 0 && errno == EINTR {}
        _exit(1) // Child ended first. Only the TERM handler may exit zero.
    }
}
