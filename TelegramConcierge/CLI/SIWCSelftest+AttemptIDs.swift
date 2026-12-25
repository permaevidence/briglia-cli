import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 0.2.80: Sign in with ChatGPT attempts named by their id
/// (`siwc_attempt_ids`): one immutable final answer per attempt, naming it;
/// the named actions act only on that attempt and refuse `other_attempt`
/// otherwise; an owner from before 0.2.80 is refused before it can act;
/// every ending leaves no marker, reservation or owned activity behind.
extension SIWCSelftest {
    /// Holds the flow at its named suspension points (`start`, `end`,
    /// `watch`) until released.
    @MainActor
    final class SeamGate {
        private var held: Set<String> = []
        private(set) var arrived: [String] = []
        private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

        func hold(_ point: String) { held.insert(point) }
        func arrive(_ point: String) async {
            arrived.append(point)
            guard held.contains(point) else { return }
            await withCheckedContinuation { waiting[point, default: []].append($0) }
        }
        func release(_ point: String) {
            held.remove(point)
            for c in waiting[point] ?? [] { c.resume() }
            waiting[point] = nil
        }
        func isWaiting(_ point: String) -> Bool { !(waiting[point] ?? []).isEmpty }
        func releaseAll() { for point in Array(held) { release(point) } }
    }

    /// A flag another thread or task may set.
    final class TestFlag: @unchecked Sendable { var value = false }

    @MainActor
    static func until(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
        let steps = Int(seconds * 50)
        for _ in 0..<steps where !condition() { try? await Task.sleep(nanoseconds: 20_000_000) }
        return condition()
    }

    /// No marker in the store, no host reservation, no owned attempt: each
    /// read successfully (a file that cannot be read is never clean; an
    /// absent one is).
    static func signInClean(_ store: SIWCStore = SIWCStore.resolved()) -> Bool {
        let tokens: SIWCTokenFile?
        do { tokens = try store.readTokens() } catch { return false }
        guard tokens?.pendingLogin == nil else { return false }
        do {
            guard try SIWCHost.readReservations(.live).reservations.isEmpty else { return false }
        } catch { return false }
        return SIWCActivity.shared.ownedAttemptIds().isEmpty
    }

    /// Lines collected by `printed`.
    final class PrintedTerminalLines: @unchecked Sendable { var all: [String] = [] }

    /// What `SIWCTerminal` prints while `body` runs.
    @MainActor
    static func printed<T>(_ body: () async -> T) async -> (T, [String]) {
        let lines = PrintedTerminalLines()
        SIWCTerminal.printForTesting = { lines.all.append($0) }
        defer { SIWCTerminal.printForTesting = nil }
        let value = await body()
        return (value, lines.all)
    }

    static func errorCode(_ reply: [String: Any]) -> String? { (reply["error"] as? [String: Any])?["code"] as? String }

    /// A browser callback to the attempt's own listener (127.0.0.1 only).
    static func deliverCallback(_ status: SIWCFlow.Status, code: String = "CODE-CB", error: String? = nil) async -> Int? {
        var text = "http://" + callbackURL(status, code: code)
        if let error { text = text.replacingOccurrences(of: "code=\(code)", with: "error=\(error)") }
        guard let url = URL(string: text) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }

    @MainActor
    static func attemptIDTests(_ root: URL, _ c: Checks) async throws {
        try resetLive()
        SIWCPlanState.destination = { nil }
        let owner = FakeSettingsOwner()
        let fake = FakeAuth()
        var exchanges: [String] = []
        let flow = flowFixture(owner, fake: fake, exchanged: { code, _ in exchanges.append(code) })
        let gate = SeamGate()
        SIWCFlow.suspendForTesting = { point in await gate.arrive(point) }
        defer { SIWCFlow.suspendForTesting = nil; gate.releaseAll() }
        // setup-api against this flow, as a running owner would answer it.
        var forwarded: [[String: Any]] = []
        func api(_ request: [String: Any], on target: SIWCFlow? = nil) async -> [String: Any] {
            let f = target ?? flow
            return await SIWCSetupAPI.perform(request, forward: { body in
                forwarded.append(body)
                return .reply(await SIWCRemote.handle(body, flow: f))
            }, flow: f)
        }

        // AI1 / AI2: another attempt's id is refused, the live one continues.
        let a = await flow.start(mode: .paste)
        let pendingA = a.pending ?? ""
        c.check("AI0: a started attempt names its pending", !pendingA.isEmpty)
        let other = await api(["action": "siwc_cancel_attempt", "pending": "not-\(pendingA)"])
        c.check("AI1: cancel naming another attempt → other_attempt; the live attempt still waits with its own pending",
                errorCode(other) == "other_attempt" && other["ok"] as? Bool == false && flow.isWaiting && flow.status.pending == pendingA, "\(other)")
        let mine = await api(["action": "siwc_cancel_attempt", "pending": pendingA])
        c.check("AI2: cancel naming the live attempt → cancelled, carrying that pending, store/reservation/activity clean",
                mine["state"] as? String == "cancelled" && mine["pending"] as? String == pendingA && !flow.isWaiting && signInClean(), "\(mine)")
        c.check("AI2b: forwarded as the attempt-named owner action, with the pending",
                forwarded.last?["action"] as? String == "cancel_attempt" && forwarded.last?["pending"] as? String == pendingA)
        c.check("AI2c: no internal marker reaches the caller", mine["attempt_checked"] == nil && other["attempt_checked"] == nil)

        // AI5: the ended attempt's own id answers its final answer, even
        // after a refused start; another id is refused.
        setenv("BRIGLIA_CHATGPT_ROUTE", "legacy", 1)
        let refusedStart = await flow.start(mode: .paste)
        unsetenv("BRIGLIA_CHATGPT_ROUTE")
        let again = await api(["action": "siwc_cancel_attempt", "pending": pendingA])
        c.check("AI5: after a refused start, cancel naming the ended attempt → its final answer, unchanged",
                refusedStart.state == "failed" && refusedStart.pending == nil
                    && again["state"] as? String == "cancelled" && again["pending"] as? String == pendingA, "\(again)")
        let stranger = await api(["action": "siwc_failed_attempt", "pending": "someone-else"])
        c.check("AI5b: a failed report naming another attempt with none live → other_attempt", errorCode(stranger) == "other_attempt")

        // AI9: the complete refusal, for all three named actions.
        let b0 = await flow.start(mode: .paste)
        for action in ["siwc_cancel_attempt", "siwc_failed_attempt", "siwc_paste_attempt"] {
            var request: [String: Any] = ["action": action, "pending": "elsewhere-1"]
            if action == "siwc_paste_attempt" { request["text"] = callbackURL(b0, code: "NOT-USED") }
            let r = await api(request)
            let error = r["error"] as? [String: Any] ?? [:]
            c.check("AI9: \(action) naming another attempt → the full refusal (schema, ok false, owner daemon, error.code other_attempt, a message)",
                    Set(r.keys) == ["schema", "ok", "error", "owner"] && r["schema"] as? Int == SetupAPICore.schemaVersion
                        && r["ok"] as? Bool == false && r["owner"] as? String == "daemon" && error["code"] as? String == "other_attempt"
                        && (error["message"] as? String)?.isEmpty == false && flow.isWaiting && flow.status.pending == b0.pending, "\(r)")
        }

        // AI4: a paste naming another attempt is not used.
        let before = exchanges.count
        let wrongPaste = await api(["action": "siwc_paste_attempt", "pending": pendingA, "text": callbackURL(b0, code: "CODE-NOT-USED")])
        c.check("AI4: paste naming another attempt → other_attempt, no exchange, the attempt still waits",
                errorCode(wrongPaste) == "other_attempt" && exchanges.count == before && flow.isWaiting && flow.status.pending == b0.pending)
        let rightPaste = await api(["action": "siwc_paste_attempt", "pending": b0.pending ?? "", "text": callbackURL(b0, code: "CODE-B")])
        c.check("AI3a: a paste naming the live attempt finishes it; its final names it; clean",
                rightPaste["state"] as? String == "done" && rightPaste["pending"] as? String == b0.pending && exchanges.last == "CODE-B"
                    && signInClean(), "\(rightPaste)")
        let latePaste = await api(["action": "siwc_paste_attempt", "pending": b0.pending ?? "", "text": callbackURL(b0, code: "CODE-LATE")])
        c.check("AI3b: a paste naming the ended attempt → its final and the fixed none-waiting reply, no exchange",
                latePaste["state"] as? String == "done" && latePaste["pending"] as? String == b0.pending
                    && latePaste["reply"] as? String == CallbackPaste.Rejection.noneWaiting.rawValue && exchanges.last == "CODE-B")

        // AI3: every ending names its attempt and leaves nothing behind.
        let e = await flow.start(mode: .paste)
        _ = await flow.paste(callbackURL(e).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied"))
        c.check("AI3c: a browser error (paste) names the attempt; clean", flow.status.state == "failed" && flow.status.pending == e.pending && signInClean())
        var now = Int(Date().timeIntervalSince1970)
        flow.clock = { now }
        let x = await flow.start(mode: .paste)
        now += 601
        _ = await until { flow.status.outcome == "expired" }
        _ = await until { signInClean() }
        c.check("AI3d: the watcher's expiry names the attempt and clears its own marker (its cleanup is not cancelled)",
                flow.status.outcome == "expired" && flow.status.pending == x.pending && signInClean(),
                "marker \(String(describing: (try? SIWCStore.resolved().readTokens())?.pendingLogin))")
        flow.clock = { Int(Date().timeIntervalSince1970) }
        let q = await flow.start(mode: .paste)
        await SIWCActivity.shared.cancelOwned()
        _ = await until { flow.status.state == "cancelled" }
        c.check("AI3e: a memory operation's cancel names the attempt; clean", flow.status.state == "cancelled" && flow.status.pending == q.pending && signInClean())
        let f = await flow.start(mode: .browser)
        let failedReport = await flow.cancel(browserFailed: true)
        c.check("AI3f: a browser-failed report names the attempt; clean", failedReport.outcome == "browser_failed" && failedReport.pending == f.pending && signInClean())
        let refusedFlow = flowFixture(owner, fake: fake, sub: "sub-refused-ai")
        refusedFlow.writer = SIWCWriterAccess(run: { _ in SIWCFlow.ownerChangedMessage })
        let r0 = await refusedFlow.start(mode: .paste)
        _ = await refusedFlow.paste(callbackURL(r0))
        c.check("AI3g: a refused save names the attempt; clean", refusedFlow.status.state == "failed" && refusedFlow.status.pending == r0.pending && signInClean())

        // The watcher's own endings, through a real 127.0.0.1 listener.
        let live = flowFixture(owner, fake: fake, exchanged: { code, _ in exchanges.append(code) })
        live.startListener = true
        let l1 = await live.start(mode: .browser)
        let s1 = await deliverCallback(l1, error: "access_denied")
        _ = await until { live.status.state == "failed" }
        _ = await until { signInClean() }
        c.check("AI3h: a browser error at the listener (the watcher ends it) names the attempt and leaves no marker",
                s1 == 200 && live.status.outcome == "browser_error" && live.status.pending == l1.pending && signInClean(), "\(String(describing: s1))")
        live.exchange = { _, _, _, _ in throw SIWCError(.local, "selftest: exchange refused") }
        let l2 = await live.start(mode: .browser)
        _ = await deliverCallback(l2, code: "CODE-EXFAIL")
        _ = await until { live.status.state == "failed" }
        _ = await until { signInClean() }
        c.check("AI3i: a failed exchange after a listener callback names the attempt and leaves no marker",
                live.status.outcome == "error" && live.status.pending == l2.pending && signInClean())
        live.exchange = flowFixture(owner, fake: fake, exchanged: { code, _ in exchanges.append(code) }).exchange

        // AI12: callback versus paste. The watcher is held after `take()`;
        // the paste claims the attempt; exactly one exchange.
        gate.hold("watch")
        let l3 = await live.start(mode: .browser)
        let cbTask = Task { await deliverCallback(l3, code: "CODE-RACE") }
        _ = await until { gate.isWaiting("watch") }
        let raceBefore = exchanges.count
        let raced = await live.pasteResult(callbackURL(l3, code: "CODE-RACE"))
        gate.release("watch")
        _ = await cbTask.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        c.check("AI12: a paste claims the attempt while the watcher holds a callback: one exchange, the paste's result (final) names the attempt",
                exchanges.count == raceBefore + 1 && !["waiting", "finishing", "cancelling"].contains(raced.status.state)
                    && raced.status.pending == l3.pending && signInClean(),
                "\(exchanges.count - raceBefore) \(raced.status)")
        // A paste naming an attempt that is finishing: the rejection, with
        // that attempt's own finishing status.
        let held = HeldExchange()
        let slow = flowFixture(owner, fake: fake)
        let fast = slow.exchange
        slow.exchange = { signIn, attempt, code, client in await held.wait(); return try await fast(signIn, attempt, code, client) }
        let sw = await slow.start(mode: .paste)
        let firstPaste = Task { await slow.pasteResult(callbackURL(sw, code: "CODE-SLOW")) }
        _ = await until { slow.status.state == "finishing" }
        let duringFinish = await SIWCSetupAPI.perform(["action": "siwc_paste_attempt", "pending": sw.pending ?? "", "text": callbackURL(sw, code: "CODE-2ND")],
                                                      forward: { .reply(await SIWCRemote.handle($0, flow: slow)) }, flow: slow)
        c.check("AI12b: a paste naming a finishing attempt → the fixed rejection with that attempt's finishing status and pending",
                duringFinish["state"] as? String == "finishing" && duringFinish["pending"] as? String == sw.pending
                    && duringFinish["reply"] as? String == CallbackPaste.Rejection.noneWaiting.rawValue, "\(duringFinish)")
        held.open()
        _ = await firstPaste.value

        // AI10: overlapping starts.
        gate.hold("start")
        let startA = Task { await flow.start(mode: .paste) }
        _ = await until { gate.isWaiting("start") }
        let startB = await flow.start(mode: .paste)
        gate.release("start")
        let gotA = await startA.value
        c.check("AI10: a second start while the first is between its check and its session → refused; the first completes with its marker",
                startB.state == "failed" && startB.message == SIWCFlow.alreadyWaitingMessage && gotA.state == "waiting"
                    && (try? SIWCStore.resolved().readTokens())?.pendingLogin == gotA.pending, "\(startB) \(gotA)")

        // AI11: the cleanup window. A named cancel gets the fixed final; an
        // unnamed cancel answers idle, as today.
        gate.hold("end")
        let ending = Task { await flow.cancel() }
        _ = await until { gate.isWaiting("end") }
        let named = await flow.cancelAttempt(gotA.pending ?? "")
        let unnamed = await flow.cancel()
        gate.release("end")
        let endedA = await ending.value
        if case .answer(let final) = named {
            c.check("AI11: during cleanup a named cancel gets the fixed final (not idle); an unnamed cancel answers idle",
                    final.state == "cancelled" && final.pending == gotA.pending && unnamed.state == "idle" && endedA.pending == gotA.pending)
        } else { c.check("AI11: during cleanup a named cancel gets the fixed final", false) }

        // AI13 / AI16: a new start before the earlier attempt's waiter and
        // its paste resume: each gets its own attempt's result.
        let w = await flow.start(mode: .paste)
        let waiter = Task { await flow.waitForEnd(pending: w.pending) }
        gate.hold("end")
        let pasting = Task { await flow.pasteResult(callbackURL(w, code: "CODE-W")) }
        _ = await until { gate.isWaiting("end") }
        let newer = await flow.start(mode: .paste)
        gate.release("end")
        let waited = await waiter.value
        let pasted = await pasting.value
        c.check("AI13: a new start before the earlier waiter resumes: the waiter gets its own attempt's final",
                newer.state == "waiting" && waited.state == "done" && waited.pending == w.pending && newer.pending != w.pending)
        c.check("AI16: the paste's result is its own attempt's (done, its pending), not the newer attempt's; the flow shows the newer one",
                pasted.status.state == "done" && pasted.status.pending == w.pending && flow.status.pending == newer.pending && flow.isWaiting)
        _ = await flow.cancel()

        // AI14: two flows sharing a store and a profile; a staged change of
        // the store, unrelated to either, survives the stale cancellation.
        let flowZero = flowFixture(owner, fake: fake)
        owner.busy = true
        let zero = await flowZero.start(mode: .paste)
        _ = await flowZero.paste(callbackURL(zero, code: "CODE-ZERO"))
        owner.busy = false
        let stagedBefore = (try? SettingsPendingStore.read())?.slots["ai"]?.staged != nil
        let flowOne = flowFixture(owner, fake: fake, sub: "sub-one")
        let flowTwo = flowFixture(owner, fake: fake, sub: "sub-two")
        let one = await flowOne.start(mode: .paste)
        let two = await flowTwo.start(mode: .paste)
        _ = await flowOne.cancel()
        c.check("AI14: cancelling the first of two flows on one store and profile leaves the second's marker and activity",
                one.pending != two.pending && (try? SIWCStore.resolved().readTokens())?.pendingLogin == two.pending
                    && SIWCActivity.shared.ownedAttemptIds().count == 1 && flowTwo.isWaiting)
        let stagedAfter = (try? SettingsPendingStore.read())?.slots["ai"]?.staged != nil
        c.check("AI14b: the store's staged change survives the stale cancellation",
                stagedBefore && stagedAfter,
                "before \(stagedBefore) after \(stagedAfter) slots \(((try? SettingsPendingStore.read())?.slots.keys.sorted()) ?? [])")
        _ = await flowTwo.cancel()
        _ = await SettingsWriter(host: owner).applyStaged(category: "ai")
        flowZero.resetForTests()

        // AI14c: an exact cancellation whose own write fails before it
        // replaced the file, while another writer changes the marker: it is
        // classified by what it did (nothing), never by the marker it finds
        // afterwards; the store's staged change survives, the other marker
        // stays.
        owner.busy = true
        let zeroC = await flowZero.start(mode: .paste)
        _ = await flowZero.paste(callbackURL(zeroC, code: "CODE-ZERO-C"))
        owner.busy = false
        let stagedBeforeC = (try? SettingsPendingStore.read())?.slots["ai"]?.staged != nil
        let flowThree = flowFixture(owner, fake: fake, sub: "sub-three")
        let three = await flowThree.start(mode: .paste)
        let plainStore = SIWCStore.resolved()
        let otherMarker = UUID().uuidString
        var failingStore = plainStore
        let injectedC = TestFlag()
        failingStore.beforeTokenWrite = {
            guard var file = try plainStore.readTokens() else { throw SIWCError(.local, "selftest: no token file") }
            file.pendingLogin = otherMarker
            file.pendingLoginBy = AssistantProfile.selectedName
            file.pendingExpiresAt = Int(Date().timeIntervalSince1970) + 600
            try plainStore.writeTokens(file)
            injectedC.value = true
            throw SIWCError(.local, "selftest: injected failure before the replacement")
        }
        let cancelC = await SettingsWriter(host: owner).commitSIWCCancel(store: failingStore, pending: three.pending)
        let markerC = (try? plainStore.readTokens())?.pendingLogin
        let stagedAfterC = (try? SettingsPendingStore.read())?.slots["ai"]?.staged != nil
        c.check("AI14c: an exact cancellation whose write failed before replacing the file, another marker written meanwhile → not applied (error); the other marker stays; the store's staged change survives",
                injectedC.value && stagedBeforeC && cancelC.state == .error && markerC == otherMarker && stagedAfterC,
                "\(cancelC.state) marker \(String(describing: markerC)) staged \(stagedBeforeC)→\(stagedAfterC)")
        if var file = try? plainStore.readTokens() {
            file.pendingLogin = nil; file.pendingLoginBy = nil; file.pendingExpiresAt = nil
            try? plainStore.writeTokens(file)
        }
        _ = await flowThree.cancel()
        _ = await SettingsWriter(host: owner).applyStaged(category: "ai")
        flowZero.resetForTests(); flowThree.resetForTests()

        // AI19: a memory operation while the watcher holds a callback.
        gate.hold("watch")
        let l4 = await live.start(mode: .browser)
        let cb4 = Task { await deliverCallback(l4, code: "CODE-MEM") }
        _ = await until { gate.isWaiting("watch") }
        let memBefore = exchanges.count
        await SIWCActivity.shared.cancelOwned()
        gate.release("watch")
        _ = await cb4.value
        _ = await until { live.status.state == "cancelled" }
        c.check("AI19: a memory operation's cancel while the watcher holds a callback: settled cancelled, no exchange, clean",
                live.status.state == "cancelled" && live.status.message == SIWCFlow.cancelledElsewhere && exchanges.count == memBefore && signInClean())

        // AI6: an owner without the new actions.
        let w6 = await flow.start(mode: .paste)
        let old = await SIWCSetupAPI.perform(["action": "siwc_cancel_attempt", "pending": w6.pending ?? ""], forward: { _ in
            .reply(["state": "failed", "message": "unknown Sign in with ChatGPT action", "owner": "daemon"])
        }, flow: flow)
        c.check("AI6: an older owner's answer → owner_protocol_unsupported; nothing was cancelled",
                errorCode(old) == "owner_protocol_unsupported" && flow.isWaiting)

        // AI7: the unnamed actions' request bodies, byte for byte (each
        // serialized with sorted keys, compared with the 0.2.79 body
        // serialized the same way).
        forwarded = []
        _ = await api(["action": "siwc_status"])
        let pasteBody = callbackURL(w6, code: "CODE-AI7").replacingOccurrences(of: "state=", with: "state=X")
        _ = await api(["action": "siwc_paste", "text": pasteBody])
        _ = await api(["action": "siwc_cancel"])
        _ = await api(["action": "siwc_start", "mode": "paste"])
        _ = await api(["action": "siwc_failed"])
        func serialized(_ object: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        func body(_ i: Int) -> String { i < forwarded.count ? serialized(forwarded[i]) : "" }
        let expected = [serialized(["action": "status"]), serialized(["action": "paste", "text": pasteBody]), serialized(["action": "cancel"]),
                        serialized(["action": "start", "mode": "paste"]), serialized(["action": "failed"])]
        c.check("AI7: unnamed status, paste, cancel, start and failed forward exactly their 0.2.79 bodies",
                forwarded.count == 5 && (0..<5).allSatisfy { body($0) == expected[$0] } && !flow.isWaiting,
                "\((0..<forwarded.count).map(body))")
        // AI7b: an unnamed paste that ends the attempt it was sent to: its
        // final alone. (0.2.79 merged the status read before the paste into
        // the answer, so a paste that ended a waiting attempt still showed
        // that attempt's url and expiry.)
        let w7 = await flow.start(mode: .paste)
        let endedByPaste = await api(["action": "siwc_paste", "text": callbackURL(w7, code: "CODE-AI7B")])
        c.check("AI7b: an unnamed paste that ends a waiting attempt: that attempt's final, without its url or expiry",
                w7.state == "waiting" && w7.url != nil && w7.expiresAt != nil && endedByPaste["state"] as? String == "done"
                    && endedByPaste["url"] == nil && endedByPaste["expires_at"] == nil && endedByPaste["pending"] as? String == w7.pending,
                "\(endedByPaste)")

        // AI8: invalid pendings; pending on a plain action.
        forwarded = []
        for bad: Any in ["", String(repeating: "p", count: 201), "line\nbreak", 42] {
            let r = await api(["action": "siwc_cancel_attempt", "pending": bad])
            c.check("AI8: invalid pending (\(type(of: bad))) → invalid_value, nothing forwarded", errorCode(r) == "invalid_value" && forwarded.isEmpty)
        }
        let missing = await api(["action": "siwc_failed_attempt"])
        let onPlain = await api(["action": "siwc_cancel", "pending": "x"])
        c.check("AI8b: a named action without pending, and pending on a plain action → invalid_value, nothing forwarded",
                errorCode(missing) == "invalid_value" && errorCode(onPlain) == "invalid_value" && forwarded.isEmpty)
        // AI8c: the owner marks every answer to a named action, a refused
        // `pending` included (the mark is what tells a direct caller this
        // owner knows them); setup-api checks a named action's attempt first.
        var markedRefusals = 0
        for action in ["cancel_attempt", "failed_attempt", "paste_attempt"] {
            for bad: Any? in [nil, 42, "", "line\nbreak"] {
                var request: [String: Any] = ["action": action, "text": "x"]
                if let bad { request["pending"] = bad }
                let r = await SIWCRemote.handle(request, flow: flow)
                if r["refused"] as? String == "invalid_value" && r["attempt_checked"] as? Bool == true { markedRefusals += 1 }
            }
        }
        let missingBoth = await api(["action": "siwc_paste_attempt"])
        c.check("AI8c: the owner's refusal of a missing or invalid pending on each named action carries attempt_checked (12 of 12); setup-api's paste_attempt with neither pending nor text → invalid_value (the attempt first), nothing forwarded",
                markedRefusals == 12 && errorCode(missingBoth) == "invalid_value" && forwarded.isEmpty, "\(markedRefusals) \(missingBoth)")

        // AI18: a start whose token or reservation write fails after the
        // rename leaves no marker and no reservation.
        let store = SIWCStore.resolved()
        final class Once: @unchecked Sendable { var fired = false }
        let onceBegin = Once()
        PrivateStorage.failPostRenameBarrierForTesting = { path in
            guard path.hasSuffix(SIWCEndpoint.tokenFileName) else { return false }
            onceBegin.fired = true
            return true
        }
        let begun = try? await store.beginPending(owner: nil)
        PrivateStorage.failPostRenameBarrierForTesting = nil
        var markerAfterBegin: String?? = .none
        do { let pendingNow = try store.readTokens()?.pendingLogin; markerAfterBegin = .some(pendingNow) } catch {}
        c.check("AI18: beginPending whose write is replaced but not durable (the injection ran) throws and leaves no marker (read successfully)",
                onceBegin.fired && begun == nil && markerAfterBegin == .some(nil))
        // A reservation of another attempt that must survive.
        let unrelated = "ai18-unrelated-\(UUID().uuidString.prefix(6))"
        _ = try? SIWCHost.reserve(.live, attemptId: unrelated, profile: "ai18-other", storePath: store.directory.path,
                                  ownerLease: nil, now: Int(Date().timeIntervalSince1970))
        let once = Once()
        PrivateStorage.failPostRenameBarrierForTesting = { path in
            guard !once.fired, path.hasSuffix(SIWCEndpoint.reservationsFileName) else { return false }
            once.fired = true
            return true
        }
        let failedStart = await flow.start(mode: .paste)
        PrivateStorage.failPostRenameBarrierForTesting = nil
        let left = ((try? SIWCHost.readReservations(.live))?.reservations ?? []).map(\.attemptId)
        var markerAfterFailedStart: String?? = .none
        do { let pendingNow = try store.readTokens()?.pendingLogin; markerAfterFailedStart = .some(pendingNow) } catch {}
        c.check("AI18b: a start whose reservation write fails after the rename: the injection ran, the start failed, its marker (read successfully) and reservation are gone, the unrelated reservation survives",
                once.fired && failedStart.state == "failed" && markerAfterFailedStart == .some(nil) && left == [unrelated]
                    && SIWCActivity.shared.ownedAttemptIds().isEmpty, "\(failedStart) \(left)")
        try? SIWCHost.release(.live, attemptId: unrelated)
        // AI18c: a publication whose token write fails after the rename
        // (saved, durability unconfirmed): the ending releases everything.
        let pub = await flow.start(mode: .paste)
        let onceToken = Once()
        PrivateStorage.failPostRenameBarrierForTesting = { path in
            guard !onceToken.fired, path.hasSuffix(SIWCEndpoint.tokenFileName) else { return false }
            onceToken.fired = true
            return true
        }
        _ = await flow.paste(callbackURL(pub, code: "CODE-UNCONFIRMED"))
        PrivateStorage.failPostRenameBarrierForTesting = nil
        _ = await until { signInClean() }
        c.check("AI18c: a publication whose token write fails after the rename ends saved with its durability unconfirmed (done, the disk notice), with no marker and no reservation left",
                onceToken.fired && flow.status.pending == pub.pending && !flow.isWaiting && flow.status.state == "done"
                    && (flow.status.message ?? "").contains("The disk did not confirm the save") && signInClean(), "\(flow.status)")

        // AI21: the owner refuses `pending` on its plain actions.
        let w21 = await flow.start(mode: .paste)
        var refusedPlain = 0
        for action in ["cancel", "failed", "paste"] {
            let r = await SIWCRemote.handle(["action": action, "pending": w21.pending ?? "", "text": "x"], flow: flow)
            if r["refused"] as? String == "invalid_value" { refusedPlain += 1 }
        }
        c.check("AI21: owner-socket cancel, failed and paste carrying pending → refused; the attempt still waits",
                refusedPlain == 3 && flow.isWaiting && flow.status.pending == w21.pending)
        _ = await flow.cancel()

        flow.resetForTests(); live.resetForTests(); slow.resetForTests(); refusedFlow.resetForTests(); flowOne.resetForTests(); flowTwo.resetForTests()
        try await menuAndTerminalAttemptTests(c)
        try await waitModeAttemptTests(c)
    }

    /// AI16b (the menu says a paste's own outcome when another attempt has
    /// started meanwhile) and AI20 (the terminal joins its attempt's
    /// cleanup, and waits through a paste rejected while finishing).
    @MainActor
    static func menuAndTerminalAttemptTests(_ c: Checks) async throws {
        try resetLive()
        let owner = FakeSettingsOwner()
        let fake = FakeAuth()
        let gate = SeamGate()
        SIWCFlow.suspendForTesting = { point in await gate.arrive(point) }
        defer { SIWCFlow.suspendForTesting = nil; gate.releaseAll() }

        let world = MenuFakeWorld(toolMarker: FileManager.default.temporaryDirectory.appendingPathComponent("siwc-ai-tool-\(UUID().uuidString)"))
        var env = MenuEnvironment()
        env.language = "en"
        env.browserLikely = false
        env.snapshot = { await MenuEnvironment.liveSnapshot() }
        env.toolchainStatus = { world.toolchain() }
        env.security = { [:] }
        let wf = MenuWorkflow(env: env, runner: SetupJobRunner(secrets: [:]))
        let flow = flowFixture(owner, fake: fake, sub: "sub-menu-ai")
        wf.siwcFlow = flow
        await wf.reload()
        // A browser refusal while B starts before the paste returns.
        let a = await flow.start(mode: .paste)
        gate.hold("end")
        let refused = Task { await wf.handle(["action": "siwc_paste", "text": callbackURL(a).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")]) }
        _ = await until { gate.isWaiting("end") }
        let b = await flow.start(mode: .paste)
        gate.release("end")
        let refusedReply = await refused.value
        func outcome(_ reply: [String: Any]?) -> [String: Any] { reply?["siwc_outcome"] as? [String: Any] ?? [:] }
        c.check("AI16b: the menu, B started before A's refused paste returned: the payload carries A's own outcome (refused, not ok); its own answer is today's (ok, no message)",
                outcome(refusedReply)["message"] as? String == SIWCFlow.cancelledInBrowser && outcome(refusedReply)["ok"] as? Bool == false
                    && outcome(refusedReply)["pending"] as? String == a.pending && refusedReply?["ok"] as? Bool == true && refusedReply?["message"] == nil
                    && flow.status.pending == b.pending, "\(String(describing: refusedReply))")
        // A saved login whose switch was not applied, the same way.
        _ = await flow.cancel()
        flow.commitActivation = { _, _ in .refused("selftest: not now") }
        let a2 = await flow.start(mode: .paste)
        gate.hold("end")
        let saved = Task { await wf.handle(["action": "siwc_paste", "text": callbackURL(a2, code: "CODE-SAVED")]) }
        _ = await until { gate.isWaiting("end") }
        let b2 = await flow.start(mode: .paste)
        gate.release("end")
        let savedReply = await saved.value
        c.check("AI16c: B started before A's paste (saved, not switched) returned: the payload carries A's own outcome, ok (a login was saved)",
                outcome(savedReply)["ok"] as? Bool == true && (outcome(savedReply)["message"] as? String)?.hasPrefix(SIWCFlow.notUsedYet.lead) == true
                    && outcome(savedReply)["pending"] as? String == a2.pending && flow.status.pending == b2.pending, "\(String(describing: savedReply))")
        // B started, or a start refused, after A's paste finished and before
        // the response is built (`afterPerformForTesting`).
        for refusedStart in [false, true] {
            _ = await flow.cancel()
            flow.commitActivation = flowFixture(owner, fake: fake, sub: "sub-menu-ai").commitActivation
            let a4 = await flow.start(mode: .paste)
            final class StartBox: @unchecked Sendable { var status: SIWCFlow.Status? }
            let between = StartBox()
            MenuWorkflow.afterPerformForTesting = { action in
                guard action == "siwc_paste" else { return }
                if refusedStart { setenv("BRIGLIA_CHATGPT_ROUTE", "legacy", 1) }
                between.status = await flow.start(mode: .paste)
                unsetenv("BRIGLIA_CHATGPT_ROUTE")
            }
            let late = await wf.handle(["action": "siwc_paste", "text": callbackURL(a4).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")])
            MenuWorkflow.afterPerformForTesting = nil
            let cardFlow = ((late?["status"] as? [String: Any])?["chatgpt"] as? [String: Any]).flatMap { $0["siwc"] as? [String: Any] }
                .flatMap { $0["flow"] as? [String: Any] }
            // The intervening start did what it was meant to, and the card
            // shows that, not A: B waiting (its own pending), or the refusal.
            let interleaved: Bool = {
                guard let started = between.status else { return false }
                if refusedStart { return started.state == "failed" && cardFlow?["state"] as? String == "failed" && cardFlow?["pending"] as? String != a4.pending }
                return started.state == "waiting" && started.pending != nil && started.pending != a4.pending && cardFlow?["pending"] as? String == started.pending
            }()
            c.check("AI16e: \(refusedStart ? "a refused start" : "B started") after A's refused paste finished and before the response: the payload carries A's refusal (not ok); the card shows \(refusedStart ? "the refused start" : "B")",
                    outcome(late)["message"] as? String == SIWCFlow.cancelledInBrowser && outcome(late)["ok"] as? Bool == false
                        && outcome(late)["pending"] as? String == a4.pending && interleaved,
                    "\(String(describing: late?["siwc_outcome"])) between \(String(describing: between.status?.state)) card \(String(describing: cardFlow))")
        }
        // AI16f: another page request completes while A's response is held
        // (after A's paste finished, before A's response is built): A's
        // response carries A's own outcome; the other response none.
        _ = await flow.cancel()
        let a5 = await flow.start(mode: .paste)
        final class ReplyBox: @unchecked Sendable { var reply: [String: Any]? }
        let other = ReplyBox()
        final class Asked: @unchecked Sendable { var done = false }
        let asked = Asked()
        MenuWorkflow.afterPerformForTesting = { action in
            guard action == "siwc_paste", !asked.done else { return }
            asked.done = true
            other.reply = await wf.handle(["action": "siwc_cancel"])
        }
        let own = await wf.handle(["action": "siwc_paste", "text": callbackURL(a5).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")])
        MenuWorkflow.afterPerformForTesting = nil
        c.check("AI16f: another page request completed while A's response was held: A's response carries A's own outcome (its refusal); the other response carries none",
                outcome(own)["pending"] as? String == a5.pending && outcome(own)["ok"] as? Bool == false
                    && other.reply?["ok"] as? Bool == true && other.reply?["siwc_outcome"] == nil,
                "own \(String(describing: own?["siwc_outcome"])) other \(String(describing: other.reply?["siwc_outcome"]))")
        _ = await flow.cancel()
        // With the card still showing A, the answer is as before (no message
        // for a refusal: the card says it).
        _ = await flow.cancel()
        let a3 = await flow.start(mode: .paste)
        let same = await wf.handle(["action": "siwc_paste", "text": callbackURL(a3).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")])
        c.check("AI16d: with the card still showing the attempt, a refusal answers as before (ok, no message); its outcome is attached for the page, naming the card's own attempt",
                same?["ok"] as? Bool == true && same?["message"] == nil && outcome(same)["pending"] as? String == a3.pending
                    && ((same?["status"] as? [String: Any]).flatMap { ($0["chatgpt"] as? [String: Any])?["siwc"] as? [String: Any] }
                        .flatMap { $0["flow"] as? [String: Any] })?["pending"] as? String == a3.pending, "\(String(describing: same))")
        // The stale page still submits A's callback. The card keeps the
        // current final, whether A's or a subsequent attempt's.
        let oldCallback = callbackURL(a3)
        func checkLatePaste(_ label: String, pending: String?) async {
            let reply = await wf.handle(["action": "siwc_paste", "text": oldCallback])
            let chat = (reply?["status"] as? [String: Any])?["chatgpt"] as? [String: Any]
            let card = (chat?["siwc"] as? [String: Any])?["flow"] as? [String: Any]
            c.check(label, pending != nil && card?["pending"] as? String == pending && card?["state"] as? String == "failed"
                    && reply?["ok"] as? Bool == true && reply?["message"] == nil && reply?["siwc_outcome"] == nil,
                    "\(String(describing: reply))")
        }
        await checkLatePaste("AI16i: late paste immediately after A ended keeps A's card and has no outcome", pending: a3.pending)
        let next = await flow.start(mode: .paste)
        let denied = callbackURL(next).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")
        _ = await flow.paste(denied)
        await checkLatePaste("AI16j: late paste for A after B ended keeps B's card and has no outcome",
                             pending: next.pending != a3.pending ? next.pending : nil)

        // AI16h: a paste from a stale page after the attempt ended and a new
        // start was refused: the unnamed paste's reply as before, and no
        // outcome attached (no final names an attempt).
        _ = await flow.cancel()
        setenv("BRIGLIA_CHATGPT_ROUTE", "legacy", 1)
        let refusedNew = await flow.start(mode: .paste)
        unsetenv("BRIGLIA_CHATGPT_ROUTE")
        let stale = await wf.handle(["action": "siwc_paste", "text": callbackURL(a3).replacingOccurrences(of: "code=CODE-1", with: "error=access_denied")])
        c.check("AI16h: a paste after the attempt ended and a new start was refused (no attempt id): answered as before (ok, no message), no outcome attached",
                refusedNew.state == "failed" && (refusedNew.pending ?? "").isEmpty && stale?["ok"] as? Bool == true && stale?["message"] == nil
                    && stale?["siwc_outcome"] == nil,
                "start \(refusedNew.state) \(String(describing: refusedNew.pending)) reply \(String(describing: stale))")
        flow.resetForTests()

        // AI20: the terminal's local owner joins the cleanup.
        try resetLive()
        let tflow = flowFixture(owner, fake: fake, sub: "sub-terminal-ai")
        var now = Int(Date().timeIntervalSince1970)
        tflow.clock = { now }
        let started = await tflow.start(mode: .paste)
        var reported: [String: Any]?
        gate.hold("end")
        let loop = Task { await SIWCTerminal.waitLoop(owner: SIWCTerminal.localOwner(tflow), pending: started.pending, take: { nil },
                                                      interrupted: { false }, report: { reported = $0; return 0 }, pollNanos: 10_000_000) }
        now += 601
        _ = await until { gate.isWaiting("end") }
        try? await Task.sleep(nanoseconds: 150_000_000)
        let reportedWhileHeld = reported != nil
        gate.release("end")
        _ = await loop.value
        c.check("AI20: the terminal reports only after the attempt's cleanup (final fixed, cleanup held: nothing reported); then clean",
                !reportedWhileHeld && reported?["outcome"] as? String == "expired" && reported?["pending"] as? String == started.pending && signInClean())
        // Ctrl-C, and a typed `cancel` answered `idle`, during that cleanup.
        for typed in [false, true] {
            var at = Int(Date().timeIntervalSince1970)
            tflow.clock = { at }
            let s1 = await tflow.start(mode: .paste)
            gate.hold("end")
            at += 601
            _ = await until { gate.isWaiting("end") }
            var done = false
            var lines1: [String] = typed ? ["cancel"] : []
            var reportedFinal: [String: Any]?
            let exit = Task { () -> Int32 in
                let code = await SIWCTerminal.waitLoop(owner: SIWCTerminal.localOwner(tflow), pending: s1.pending,
                                                       take: { lines1.isEmpty ? nil : lines1.removeFirst() }, interrupted: { !typed },
                                                       report: { reportedFinal = $0; return Self.reportStatus($0) }, pollNanos: 10_000_000)
                done = true
                return code
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
            let exitedWhileHeld = done
            gate.release("end")
            let code = await exit.value
            c.check("AI20c: \(typed ? "a typed cancel" : "Ctrl-C") during the held cleanup of an expiry it lost to: the command exits only after the cleanup, with the expired final's ordinary report (1), and leaves nothing behind",
                    !exitedWhileHeld && code == 1 && reportedFinal?["outcome"] as? String == "expired" && signInClean(), "\(String(describing: reportedFinal))")
        }
        tflow.clock = { Int(Date().timeIntervalSince1970) }
        // AI20d: a genuine SIGINT while the start runs: Ctrl-C is armed
        // before it (registered), so the attempt it returns is cancelled.
        // (Linux: a dispatch signal source receives its signal only in a
        // process that arms that signal once, as each real process does;
        // earlier groups of this run armed it already. There it runs in a
        // fresh process, with AI15a: `attempt-signals`.)
        #if os(Linux)
        await signalCasesInFreshProcess(c)
        #else
        await sigintDuringStart(c, flow: tflow, gate: gate)
        #endif
        // AI20f: a typed `cancel` and a typed `failed` that win print their
        // own message (no report) and exit 1.
        for word in ["cancel", "failed"] {
            let attempt = await tflow.start(mode: .paste)
            var typedLines = [word]
            var reportedTyped = false
            let (typedCode, typedPrinted) = await Self.printed {
                await SIWCTerminal.waitLoop(owner: SIWCTerminal.localOwner(tflow), pending: attempt.pending,
                                            take: { typedLines.isEmpty ? nil : typedLines.removeFirst() }, interrupted: { false },
                                            report: { reportedTyped = true; return Self.reportStatus($0) }, pollNanos: 10_000_000)
            }
            let ownMessage = word == "cancel" ? SIWCFlow.cancelledMessage : SIWCFlow.browserFailedHelp
            c.check("AI20f: a typed `\(word)` that wins prints its own message (no report) and exits 1; nothing left behind",
                    typedCode == 1 && !reportedTyped && typedPrinted == [ownMessage] && !tflow.isWaiting && signInClean(), "\(typedPrinted)")
        }
        // AI20e: a cancel that loses to a success already fixed exits 0.
        let won = await tflow.start(mode: .paste)
        gate.hold("end")
        let winning = Task { await tflow.paste(callbackURL(won, code: "CODE-WIN")) }
        _ = await until { gate.isWaiting("end") }
        var reportedWin: [String: Any]?
        let winLines = PrintedTerminalLines()
        SIWCTerminal.printForTesting = { winLines.all.append($0) }
        // The production report (its own predicate and lines), not a stand-in.
        let lost = Task { await SIWCTerminal.waitLoop(owner: SIWCTerminal.localOwner(tflow), pending: won.pending, take: { nil }, interrupted: { true },
                                                      report: { reportedWin = $0; return SIWCTerminal.report($0) }, pollNanos: 10_000_000) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        gate.release("end")
        _ = await winning.value
        let lostCode = await lost.value
        SIWCTerminal.printForTesting = nil
        c.check("AI20e: a cancel that loses to an already settled success exits 0 (the report's own predicate) and prints that success, not the cancel message",
                lostCode == 0 && reportedWin?["state"] as? String == "done" && reportedWin?["pending"] as? String == won.pending
                    && winLines.all.first == (reportedWin?["message"] as? String) && !winLines.all.contains(SIWCFlow.cancelledMessage),
                "\(String(describing: reportedWin)) \(winLines.all)")
        // A paste while a browser callback is finishing does not end it.
        tflow.startListener = true
        let held = HeldExchange()
        let fast = tflow.exchange
        tflow.exchange = { signIn, attempt, code, client in await held.wait(); return try await fast(signIn, attempt, code, client) }
        let s2 = await tflow.start(mode: .browser)
        _ = await deliverCallbackDetached(s2, code: "CODE-TERM")
        _ = await until { tflow.status.state == "finishing" }
        var lines = [callbackURL(s2, code: "CODE-TERM-PASTE")]
        reported = nil
        let loop2 = Task { await SIWCTerminal.waitLoop(owner: SIWCTerminal.localOwner(tflow), pending: s2.pending,
                                                       take: { lines.isEmpty ? nil : lines.removeFirst() },
                                                       interrupted: { false }, report: { reported = $0; return 0 }, pollNanos: 10_000_000) }
        _ = await until { lines.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let reportedEarly = reported != nil
        held.open()
        _ = await loop2.value
        c.check("AI20b: a paste while the browser callback is finishing does not end the command; it reports the final (done)",
                !reportedEarly && reported?["state"] as? String == "done" && reported?["pending"] as? String == s2.pending, "\(String(describing: reported))")
        tflow.resetForTests()
    }

    /// The same, sent without waiting for the answer (the listener answers
    /// only after the handling it starts, which a test may be holding).
    static func deliverCallbackDetached(_ status: SIWCFlow.Status, code: String) async -> Bool {
        let text = "http://" + callbackURL(status, code: code)
        guard let url = URL(string: text) else { return false }
        Task.detached { var request = URLRequest(url: url); request.timeoutInterval = 10; _ = try? await URLSession.shared.data(for: request) }
        return true
    }

    /// An exchange held until opened.
    @MainActor
    final class HeldExchange {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async { if opened { return }; await withCheckedContinuation { waiters.append($0) } }
        func open() { opened = true; for w in waiters { w.resume() }; waiters = [] }
    }

    /// AI20d: a genuine SIGINT while the start runs. Ctrl-C is armed before
    /// it (registered), so the attempt it returns is cancelled and joined.
    @MainActor
    static func sigintDuringStart(_ c: Checks, flow tflow: SIWCFlow, gate: SeamGate) async {
        gate.hold("start")
        var reportedInterrupt = false
        let interruptLines = PrintedTerminalLines()
        SIWCTerminal.printForTesting = { interruptLines.all.append($0) }
        let login = Task { await SIWCTerminal.runLogin(owner: SIWCTerminal.localOwner(tflow), mode: .paste, lines: { nil },
                                                       report: { reportedInterrupt = true; return Self.reportStatus($0) }) }
        // runLogin set SIGINT ignored and registered its source before the
        // start it is held in. (Not restated here: on Linux that would
        // replace the dispatch source's own handler.)
        _ = await until { gate.isWaiting("start") }
        kill(getpid(), SIGINT)
        try? await Task.sleep(nanoseconds: 150_000_000)
        gate.release("start")
        let loginCode = await login.value
        SIWCTerminal.printForTesting = nil
        signal(SIGINT, SIG_DFL)
        c.check("AI20d: a SIGINT while the start runs is latched: the returned attempt is cancelled and joined; the cancel won, so it prints its own message (the cancelled message, no report), exit 1; nothing left behind",
                loginCode == 1 && !reportedInterrupt && interruptLines.all == [SIWCFlow.cancelledMessage] && !tflow.isWaiting && signInClean(),
                "\(interruptLines.all)")
    }

    /// AI15a: a signal before the authorize event: wait mode armed before
    /// the start, zero events, one cancelled final naming the attempt.
    @MainActor
    static func signalBeforeEvent(_ c: Checks, owner: FakeSettingsOwner, gate: SeamGate) async {
        var events: [[String: Any]] = []
        SIWCSetupAPI.progressForTesting = { line in
            if let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { events.append(o) }
            return true
        }
        defer { SIWCSetupAPI.progressForTesting = nil }
        let flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-1")
        gate.hold("start")
        let run = Task { @MainActor in await SIWCSetupAPI.perform(["action": "siwc_start", "wait": true, "mode": "paste"], forward: { _ in .noOwner }, flow: flow) }
        _ = await until { gate.isWaiting("start") }
        kill(getpid(), SIGTERM)
        try? await Task.sleep(nanoseconds: 150_000_000)
        gate.release("start")
        let final = await run.value
        c.check("AI15a: a signal before the authorize event → zero events and one cancelled final naming the attempt; clean",
                events.isEmpty && final["state"] as? String == "cancelled" && (final["pending"] as? String)?.isEmpty == false
                    && final["owner"] as? String == "this_process" && signInClean(), "\(events) \(final)")
    }

    /// `attempt-signals` (never part of a plain run): AI20d, then AI15a, the
    /// first arming of SIGINT and of SIGTERM in this process, as in every
    /// real one. Linux runs it in a fresh process (`signalCasesInFreshProcess`).
    @MainActor
    static func attemptSignalTests(_ root: URL, _ c: Checks) async throws {
        try resetLive()
        SIWCPlanState.destination = { nil }
        let owner = FakeSettingsOwner()
        let gate = SeamGate()
        SIWCFlow.suspendForTesting = { point in await gate.arrive(point) }
        defer { SIWCFlow.suspendForTesting = nil; gate.releaseAll(); signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL) }
        let tflow = flowFixture(owner, fake: FakeAuth(), sub: "sub-terminal-ai")
        await sigintDuringStart(c, flow: tflow, gate: gate)
        tflow.resetForTests()
        try resetLive()
        await signalBeforeEvent(c, owner: owner, gate: gate)
    }

    /// Linux: AI20d and AI15a in a fresh process (`__siwc-selftest --only
    /// attempt-signals`), each passing there as it does in process elsewhere.
    @MainActor
    static func signalCasesInFreshProcess(_ c: Checks) async {
        guard let child = ChildProcess([UpgradeService.executableURL.path, "__siwc-selftest", "--only", "attempt-signals"], input: "", extra: [:], closedStderr: false) else {
            return c.check("AI20d/AI15a: the fresh process started", false)
        }
        let done = child.finish(within: 180)
        let lines = done.output.split(separator: "\n").map(String.init)
        c.check("AI20d (a fresh process): a SIGINT while the start runs is latched: the attempt cancelled and joined, its own message, exit 1; clean",
                done.status == 0 && lines.contains { $0.hasPrefix("✔ AI20d") } && !lines.contains { $0.hasPrefix("✖") }, done.output)
        c.check("AI15a (a fresh process): a signal before the authorize event → zero events and one cancelled final naming the attempt; clean",
                done.status == 0 && lines.contains { $0.hasPrefix("✔ AI15a") } && !lines.contains { $0.hasPrefix("✖") }, done.output)
    }

    /// AI15: wait mode, in this process (the signals are this process's own,
    /// with SIGTERM and SIGINT ignored at the process level before any is
    /// sent; the dispatch sources still see them; on Linux once per process).
    @MainActor
    static func waitModeAttemptTests(_ c: Checks) async throws {
        try resetLive()
        let owner = FakeSettingsOwner()
        let gate = SeamGate()
        SIWCFlow.suspendForTesting = { point in await gate.arrive(point) }
        defer {
            SIWCFlow.suspendForTesting = nil; gate.releaseAll()
            SIWCSetupAPI.progressForTesting = nil
            signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL)
        }
        var events: [[String: Any]] = []
        var stderrOpen = true
        SIWCSetupAPI.progressForTesting = { line in
            if stderrOpen, let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] { events.append(o) }
            return stderrOpen
        }
        func waitRun(_ flow: SIWCFlow) -> Task<[String: Any], Never> {
            Task { @MainActor in await SIWCSetupAPI.perform(["action": "siwc_start", "wait": true, "mode": "paste"], forward: { _ in .noOwner }, flow: flow) }
        }
        // Wait mode set SIGTERM ignored and registered its source before the
        // attempt starts. (Not restated here: on Linux that would replace
        // the dispatch source's own handler, and the signal would be lost.)
        func terminate() { kill(getpid(), SIGTERM) }

        // A signal before the event: zero events, one cancelled final.
        // (Linux: in a fresh process, `attempt-signals`, run from AI20d's
        // place; see there.)
        var flow: SIWCFlow
        var run: Task<[String: Any], Never>
        var final: [String: Any]
        #if !os(Linux)
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-1")
        gate.hold("start")
        run = waitRun(flow)
        _ = await until { gate.isWaiting("start") }
        terminate()
        try? await Task.sleep(nanoseconds: 150_000_000)
        gate.release("start")
        final = await run.value
        c.check("AI15a: a signal before the authorize event → zero events and one cancelled final naming the attempt; clean",
                events.isEmpty && final["state"] as? String == "cancelled" && (final["pending"] as? String)?.isEmpty == false
                    && final["owner"] as? String == "this_process" && signInClean(), "\(events) \(final)")
        #endif

        // A signal after the event: one event, one final, the same pending.
        // (Linux: a dispatch signal source's handler is installed once per
        // process, and this second wait mode in one process sets the signal
        // ignored over it; each real process runs wait mode once. The same
        // case runs there in a fresh process: AI15b(e).)
        #if !os(Linux)
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-2")
        run = waitRun(flow)
        _ = await until { events.count == 1 }
        terminate()
        final = await run.value
        c.check("AI15b: a signal after the event → one event and a cancelled final with the same pending; clean",
                events.count == 1 && final["state"] as? String == "cancelled" && final["pending"] as? String == events.first?["pending"] as? String
                    && events.first?["pending"] != nil && signInClean(), "\(events) \(final)")
        #endif

        // The callback (a paste in this process), the expiry, a refused save.
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-3")
        run = waitRun(flow)
        _ = await until { events.count == 1 }
        _ = await flow.paste(callbackURL(flow.status, code: "WAIT-DONE"))
        final = await run.value
        c.check("AI15c: signed in → one event and a done final with the same pending; clean",
                events.count == 1 && final["state"] as? String == "done" && final["pending"] as? String == events.first?["pending"] as? String && signInClean())
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-4")
        var now = Int(Date().timeIntervalSince1970)
        flow.clock = { now }
        run = waitRun(flow)
        _ = await until { events.count == 1 }
        now += 601
        final = await run.value
        c.check("AI15d: the expiry → one event and an expired final with the same pending; clean",
                events.count == 1 && final["outcome"] as? String == "expired" && final["pending"] as? String == events.first?["pending"] as? String && signInClean())
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-5")
        flow.writer = SIWCWriterAccess(run: { _ in SIWCFlow.ownerChangedMessage })
        run = waitRun(flow)
        _ = await until { events.count == 1 }
        _ = await flow.paste(callbackURL(flow.status, code: "WAIT-REFUSED"))
        final = await run.value
        c.check("AI15e: a refused save → one event and a failed final with the same pending; clean",
                events.count == 1 && final["state"] as? String == "failed" && final["pending"] as? String == events.first?["pending"] as? String && signInClean())

        // A closed stderr: the attempt is cancelled, nothing left behind.
        events = []
        stderrOpen = false
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-6")
        run = waitRun(flow)
        final = await run.value
        stderrOpen = true
        c.check("AI15f: an authorize event that cannot be written cancels the attempt; its final names it; clean",
                final["state"] as? String == "cancelled" && (final["pending"] as? String)?.isEmpty == false && signInClean(), "\(final)")
        flow.resetForTests()

        // AI22 (in process): the session exit gate, with the handshake run
        // as the watcher runs it (on its own thread).
        SIWCSetupAPI.barrierBound = 3
        defer { SIWCSetupAPI.barrierBound = 15; SessionExitGate.shared = SessionExitGate() }
        func decideOnThread(_ done: TestFlag? = nil) -> SessionExitGate.WatcherAction {
            let action = SessionExitGate.shared.watcherDecides()
            if case .handshake(let handshake) = action { Thread.detachNewThread { _ = handshake(); done?.value = true } }
            return action
        }
        SessionExitGate.shared = SessionExitGate()
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-barrier")
        run = waitRun(flow)
        _ = await until { events.count == 1 }
        let handshakeReturned = TestFlag()
        let firstAction = decideOnThread(handshakeReturned)
        final = await run.value
        let began = SessionExitGate.shared.beginAnswer()
        let status = SessionExitGate.shared.answerWritten(normal: 0)
        _ = await until { handshakeReturned.value }
        var isHandshake = false
        if case .handshake = firstAction { isHandshake = true }
        c.check("AI22a: the handshake after authorization → one cancelled final naming the attempt (the event's pending); its answer exits 75; clean",
                isHandshake && events.count == 1 && final["state"] as? String == "cancelled" && final["pending"] as? String == events.first?["pending"] as? String
                    && began && status == 75 && handshakeReturned.value && signInClean(), "\(final) \(status)")

        SessionExitGate.shared = SessionExitGate()
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-barrier-2")
        var at = Int(Date().timeIntervalSince1970)
        flow.clock = { at }
        let finished = TestFlag()
        let heldRun = Task { @MainActor () -> [String: Any] in
            let r = await SIWCSetupAPI.perform(["action": "siwc_start", "wait": true, "mode": "paste"], forward: { _ in .noOwner }, flow: flow)
            finished.value = true
            return r
        }
        _ = await until { events.count == 1 }
        gate.hold("end")
        at += 601
        _ = await until { gate.isWaiting("end") }
        _ = decideOnThread()
        try? await Task.sleep(nanoseconds: 150_000_000)
        let answeredWhileHeld = finished.value
        gate.release("end")
        final = await heldRun.value
        _ = SessionExitGate.shared.answerWritten(normal: 0)
        c.check("AI22b: the handshake while a fixed final's cleanup is held: that final (expired), once, only after the cleanup; clean",
                !answeredWhileHeld && final["outcome"] as? String == "expired" && final["pending"] as? String == events.first?["pending"] as? String
                    && signInClean(), "\(final)")
        flow.resetForTests()

        // AI22c: the watcher decides while the owner lookup is held; the
        // lookup then answers no_owner: nothing starts, nothing is answered.
        SessionExitGate.shared = SessionExitGate()
        events = []
        flow = flowFixture(owner, fake: FakeAuth(), sub: "sub-wait-barrier-3")
        let lookup = HeldLookup()
        let refusedRun = Task { @MainActor in
            await SIWCSetupAPI.perform(["action": "siwc_start", "wait": true, "mode": "paste"], forward: { _ in await lookup.wait(); return .noOwner }, flow: flow)
        }
        _ = await until { lookup.isWaiting }
        let decidedFirst = SessionExitGate.shared.watcherDecides()
        lookup.release()
        let refused = await refusedRun.value
        var decidedExit = false
        if case .exitNow = decidedFirst { decidedExit = true }
        c.check("AI22c: the barrier decided while the owner lookup was held → wait mode starts nothing and answers nothing (no event, no marker, reservation or listener)",
                decidedExit && refused[SIWCSetupAPI.barrierEndingKey] as? Bool == true && refused.count == 1 && events.isEmpty
                    && !flow.isWaiting && signInClean(), "\(refused)")
        flow.resetForTests()

        // AI22d: the gate's boundaries.
        let noop: @Sendable () -> Bool = { true }
        var g = SessionExitGate()
        _ = g.register(noop)
        let beforeDecision = (g.beginAnswer(), g.answerWritten(normal: 0))
        var late = false
        if case .answerOwnsExit = g.watcherDecides() { late = true }
        g = SessionExitGate()
        _ = g.register(noop)
        _ = g.watcherDecides()
        g.watcherForces(grace: 0.1)
        let afterForce = g.beginAnswer()
        g = SessionExitGate()
        var plain = false
        if case .exitNow = g.watcherDecides() { plain = true }
        let plainStatus = (g.beginAnswer(), g.answerWritten(normal: 0))
        g = SessionExitGate()
        _ = g.register(noop)
        _ = g.watcherDecides()
        let registeredStatus = (g.beginAnswer(), g.answerWritten(normal: 0))
        let refusedLate = g.register(noop)
        c.check("AI22d: an answer before the decision keeps its status and owns the exit; a forced gate makes an unstarted answer write nothing; an unregistered verb's status is unchanged; a registered wait mode's answer after the decision exits 75; registration after the decision is refused",
                beforeDecision == (true, 0) && late && !afterForce && plain && plainStatus == (true, 0) && registeredStatus == (true, 75) && !refusedLate)
        SessionExitGate.shared = SessionExitGate()

        try await childTests(c)
    }

    /// The terminal report's exit status, without printing (the same
    /// predicate as `SIWCTerminal.report`).
    static func reportStatus(_ r: [String: Any]) -> Int32 {
        r["state"] as? String == "done" && r["outcome"] as? String != "plan_usage_off" ? 0 : 1
    }

    /// Async hold for a test's owner lookup.
    @MainActor
    final class HeldLookup {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        var isWaiting: Bool { continuation != nil }
        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    /// AI15b and AI22e–g: `setup-api` children in these private roots (no
    /// daemon), coordination active, with a real barrier where asked.
    @MainActor
    static func childTests(_ c: Checks) async throws {
        let exe = UpgradeService.executableURL.path
        let request = #"{"action":"siwc_start","wait":true,"mode":"paste"}"#
        let coordinated = [AssistantProfile.experimentalKey: "1"]
        let barrierPaths = UpgradeBarrier.Paths.live
        func openBarrier(_ id: String) {
            try? PrivateStorage.ensureDirectory(barrierPaths.root, mode: 0o700)
            try? UpgradeBarrier.writeBarrier(.init(id: id, state: .open, targetVersion: "test-999", targetSequence: 999, openedAt: Date(),
                                                   coordinator: .init(lease: "gone", pid: 1, processStartTime: "x"), participants: [],
                                                   committedBinarySHA256: nil, reason: nil), barrierPaths)
        }
        func closeBarrier() { try? FileManager.default.removeItem(at: barrierPaths.barrier) }
        defer { closeBarrier() }
        func answers(_ output: String) -> [[String: Any]] {
            output.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        }
        func leaseSidecar(of pid: pid_t) -> URL? {
            guard let dir = MemberLeases.directory(profile: AssistantProfile.selectedName, generation: nil),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
            for name in names where name.hasSuffix(".json") {
                if MemberLeases.readSidecar(dir.appendingPathComponent(name))?.pid == pid { return dir.appendingPathComponent(name) }
            }
            return nil
        }
        func waitLease(_ pid: pid_t) async -> URL? {
            var found: URL?
            _ = await until(20) { found = leaseSidecar(of: pid); return found != nil }
            return found
        }

        // stdout can close before several more reads of stderr are due.
        if let child = ChildProcess(["/bin/sh", "-c", "exec 1>&-; printf '%16384sEND' '' >&2"],
                                    input: nil, extra: [:], closedStderr: false) {
            let result = child.finish(within: 5)
            c.check("AI15b: stderr drains past stdout EOF", result.status == 0 && result.output.isEmpty
                    && child.stderrText == String(repeating: " ", count: 16384) + "END")
        } else { c.check("AI15b: stderr drain fixture", false) }

        // AI15b(a): descriptor 2 closed at start → the prompt cancelled final.
        var started = Date()
        if let child = ChildProcess([exe, "setup-api", "subscription"], input: request, extra: coordinated, closedStderr: true) {
            let done = child.finish()
            let list = answers(done.output)
            c.check("AI15b(a): setup-api started with descriptor 2 closed and coordination active: promptly, exactly one JSON object on stdout, the cancelled final naming its attempt; clean",
                    list.count == 1 && done.output.split(separator: "\n").count == 1 && list.first?["state"] as? String == "cancelled"
                        && (list.first?["pending"] as? String)?.isEmpty == false && list.first?["owner"] as? String == "this_process"
                        && Date().timeIntervalSince(started) < 30 && signInClean(), done.output)
        } else { c.check("AI15b(a): child", false) }

        // AI15b(b): held at registration: descriptor 2 is /dev/null; its own
        // session lease is held at another descriptor.
        started = Date()
        if let child = ChildProcess([exe, "setup-api", "subscription"], input: request,
                                    extra: coordinated.merging(["BRIGLIA_TEST_WAIT_REGISTER_PAUSE_MS": "6000"]) { $1 }, closedStderr: true) {
            let sidecar = await waitLease(child.pid)
            let lock = sidecar.map { $0.deletingPathExtension().appendingPathExtension("lock").resolvingSymlinksInPath().path }
            let fd2 = ProcessDescriptors.path(child.pid, 2)
            let lockFDs = ProcessDescriptors.list(child.pid).filter { fd in lock != nil && ProcessDescriptors.path(child.pid, fd).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == lock }
            let done = child.finish()
            c.check("AI15b(b): while held, the child's descriptor 2 is /dev/null and its own session lease file is open at another descriptor; then the cancelled final",
                    sidecar != nil && fd2 == "/dev/null" && !lockFDs.isEmpty && !lockFDs.contains(2)
                        && answers(done.output).first?["state"] as? String == "cancelled" && signInClean(),
                    "fd2=\(fd2 ?? "-") lock=\(lock ?? "-") fds=\(lockFDs) \(done.output)")
        } else { c.check("AI15b(b): child", false) }

        // AI15b(c): an actual coordinated re-execution into a newer image.
        await reexecCase(c, request: request)

        // AI15b(d): the fact stays in the process: a child started with
        // descriptor 2 closed has no variable in its environment, and its own
        // child with a working stderr is not told; an inherited variable is
        // consumed at entry.
        if let parent = ChildProcess([exe, "__host-contract-selftest", "--role", "stderr-fact", "spawn"], input: "", extra: [:], closedStderr: true) {
            let report = answers(parent.finish().output).first
            let grandchild = report?["child"] as? [String: Any]
            c.check("AI15b(d): started with descriptor 2 closed: the fact is true and no variable is in its environment; its child, given a working stderr, has the fact false",
                    report?["was_closed"] as? Bool == true && report?["env"] as? Bool == false
                        && grandchild?["was_closed"] as? Bool == false && grandchild?["env"] as? Bool == false, "\(String(describing: report))")
        } else { c.check("AI15b(d): child", false) }
        if let inherited = ChildProcess([exe, "__host-contract-selftest", "--role", "stderr-fact"], input: "", extra: [AdaCLI.stderrWasClosedKey: "1"], closedStderr: false) {
            let report = answers(inherited.finish().output).first
            c.check("AI15b(d): an inherited variable (a coordinated re-exec's) is consumed at entry: the fact is true, the variable is gone",
                    report?["was_closed"] as? Bool == true && report?["env"] as? Bool == false, "\(String(describing: report))")
        } else { c.check("AI15b(d): inherited child", false) }

        // AI15b(e): a fresh child with a working stderr pipe gets the event.
        if let child = ChildProcess([exe, "setup-api", "subscription"], input: request, extra: coordinated, closedStderr: false) {
            let event = child.stderrJSON(within: 30) { $0["event"] as? String == "siwc_authorize" }
            kill(child.pid, SIGTERM)
            let done = child.finish()
            // The complete streams: exactly one authorize event, exactly one
            // final answer, the same nonempty pending.
            let authorizeEvents = child.stderrText.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                .filter { $0["event"] as? String == "siwc_authorize" }
            let finals = answers(done.output)
            let pendingE = event?["pending"] as? String ?? ""
            c.check("AI15b(e): a child with a working stderr pipe gets exactly one authorize event on it; a signal → exactly one final, cancelled, with the same nonempty pending",
                    !pendingE.isEmpty && authorizeEvents.count == 1 && finals.count == 1 && finals.first?["state"] as? String == "cancelled"
                        && finals.first?["pending"] as? String == pendingE && done.status == 0 && signInClean(), "\(child.stderrText) \(done.output)")
        } else { c.check("AI15b(e): child", false) }

        // AI22e: a barrier after the authorize event → the cancelled final, exit 75.
        if let child = ChildProcess([exe, "setup-api", "subscription"], input: request, extra: coordinated, closedStderr: false) {
            let event = child.stderrJSON(within: 30) { $0["event"] as? String == "siwc_authorize" }
            openBarrier("ai22e")
            let done = child.finish()
            closeBarrier()
            let list = answers(done.output)
            c.check("AI22e: a barrier after the authorize event → exactly the cancelled final with the event's pending; exit 75; clean",
                    event?["pending"] != nil && list.count == 1 && list.first?["state"] as? String == "cancelled"
                        && list.first?["pending"] as? String == event?["pending"] as? String && done.status == 75 && signInClean(),
                    "\(done.status) \(done.output)")
        } else { c.check("AI22e: child", false) }

        // AI22f: the barrier opens while the answer is being written.
        if let child = ChildProcess([exe, "setup-api", "subscription"], input: request,
                                    extra: coordinated.merging(["BRIGLIA_TEST_ANSWER_PAUSE_MS": "5000"]) { $1 }, closedStderr: false) {
            let event = child.stderrJSON(within: 30) { $0["event"] as? String == "siwc_authorize" }
            kill(child.pid, SIGTERM)
            // The answer's writing interval has begun (the child says so
            // before its pause): the barrier opens inside it.
            let writing = child.stderrJSON(within: 20) { $0["event"] as? String == "test_answer_writing" }
            openBarrier("ai22f")
            let done = child.finish()
            closeBarrier()
            let list = answers(done.output)
            c.check("AI22f: a barrier opening while the answer is written (the writing interval entered first) → the complete cancelled final (the event's pending); exit 75; clean",
                    writing != nil && list.count == 1 && list.first?["state"] as? String == "cancelled" && list.first?["pending"] as? String == event?["pending"] as? String
                        && done.status == 75 && signInClean(), "\(done.status) \(done.output)")
        } else { c.check("AI22f: child", false) }

        // AI22g: the barrier opens before wait mode registers → nothing
        // started, nothing on stdout (not even the entry's refusal line), 75.
        if let child = ChildProcess([exe, "setup-api", "subscription"], input: request,
                                    extra: coordinated.merging(["BRIGLIA_TEST_WAIT_REGISTER_PAUSE_MS": "7000"]) { $1 }, closedStderr: false) {
            let leased = await waitLease(child.pid) != nil
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            openBarrier("ai22g")
            let done = child.finish()
            closeBarrier()
            let sawEvent = child.stderrText.contains("siwc_authorize")
            c.check("AI22g: a barrier before registration → no answer (stdout empty), no authorize event, exit 75; no marker or reservation",
                    leased && done.output.isEmpty && !sawEvent && done.status == 75 && signInClean(), "\(done.status) [\(done.output)]")
        } else { c.check("AI22g: child", false) }
    }

    /// AI15b(c): the child starts from an install older than the installed
    /// record (the test release sequence) and re-execs into the newer image
    /// at member entry; held there, its start environment carries the
    /// re-exec guard and the stderr variable (the one boundary it crosses);
    /// its answer is still the prompt cancelled final.
    @MainActor
    static func reexecCase(_ c: Checks, request: String) async {
        let fm = FileManager.default
        let paths = UpgradeBarrier.Paths.live
        let root = fm.temporaryDirectory.appendingPathComponent("ai15b-reexec-\(getpid())", isDirectory: true)
        try? fm.removeItem(at: root)
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: paths.installed) }
        let realExe = UpgradeService.executableURL
        let beside = realExe.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)
        let realBundle = fm.fileExists(atPath: beside.path) ? beside : Bundle.module.bundleURL
        var why = ""
        func install(_ name: String, sequence: String) -> URL? {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            let exe = dir.appendingPathComponent(realExe.lastPathComponent)
            let bundle = dir.appendingPathComponent(BundleCheck.bundleName)
            guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { why = "folder \(dir.path)"; return nil }
            guard link(realExe.path, exe.path) == 0 || (try? fm.copyItem(at: realExe, to: exe)) != nil else { why = "binary from \(realExe.path)"; return nil }
            do { try fm.copyItem(at: realBundle, to: bundle) } catch { why = "bundle from \(realBundle.path): \(error)"; return nil }
            do { try sequence.write(to: bundle.appendingPathComponent(ReleaseSequence.testFileName), atomically: true, encoding: .utf8) } catch {
                why = "sequence file: \(error)"; return nil
            }
            return exe
        }
        guard let older = install("older", sequence: "123"), let newer = install("newer", sequence: "124") else {
            return c.check("AI15b(c): fixture (two installs, the installed record)", false, why)
        }
        guard let sha = UpgradeBarrier.sha256(file: newer) else { return c.check("AI15b(c): fixture (two installs, the installed record)", false, "binary hash") }
        guard let hash = UpgradeBarrier.bundleHash(newer.deletingLastPathComponent().appendingPathComponent(BundleCheck.bundleName)) else {
            return c.check("AI15b(c): fixture (two installs, the installed record)", false, "bundle hash")
        }
        do {
            try PrivateStorage.ensureDirectory(paths.root, mode: 0o700)
            try UpgradeBarrier.writeFile(UpgradeBarrier.Installed(version: "test-124", sequence: 124, executable: newer.resolvingSymlinksInPath().path,
                                                                  binarySHA256: sha, bundleHash: hash), to: paths.installed)
        } catch { return c.check("AI15b(c): fixture (two installs, the installed record)", false, "installed record at \(paths.installed.path): \(error)") }
        let extra = [AssistantProfile.experimentalKey: "1", ReleaseSequence.testKey: "1", "BRIGLIA_TEST_NO_BROWSER_BOOTSTRAP": "1",
                     "BRIGLIA_TEST_WAIT_REGISTER_PAUSE_MS": "5000"]
        let started = Date()
        guard let child = ChildProcess([older.path, "setup-api", "subscription"], input: request, extra: extra, closedStderr: true) else {
            return c.check("AI15b(c): child", false)
        }
        var environment: [String: String]?
        _ = await until(20) {
            environment = HostContractRoles.startEnvironment(of: child.pid)
            return environment?[UpgradeBarrier.reexecGuardKey] != nil
        }
        let done = child.finish()
        let answer = done.output.split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        c.check("AI15b(c): a coordinated re-exec into the newer image: its start environment carries the re-exec guard and the stderr variable; its answer is the prompt cancelled final (no progress channel); clean",
                environment?[UpgradeBarrier.reexecGuardKey]?.hasSuffix(":124") == true && environment?[AdaCLI.stderrWasClosedKey] == "1"
                    && answer.count == 1 && answer.first?["state"] as? String == "cancelled" && Date().timeIntervalSince(started) < 40 && signInClean(),
                "\(String(describing: environment?[UpgradeBarrier.reexecGuardKey])) \(done.output)")
    }

    /// Runs `argv` with stdin from `input`, stdout captured, descriptor 2
    /// closed; waits for it (60 s at most).
    static func spawnWithClosedStderr(_ argv: [String], input: String, extra: [String: String] = [:]) -> (status: Int32, output: String)? {
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0, pipe(&fromChild) == 0 else { return nil }
        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        #else
        var actions: posix_spawn_file_actions_t? = nil
        #endif
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        posix_spawn_file_actions_addclose(&actions, 2)
        for fd in toChild + fromChild { posix_spawn_file_actions_addclose(&actions, fd) }
        var cargs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.merging(extra) { $1 }
        var cenv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in cargs { free(pointer) }; for pointer in cenv { free(pointer) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, argv[0], &actions, nil, &cargs, &cenv)
        close(toChild[0]); close(fromChild[1])
        guard rc == 0 else { close(toChild[1]); close(fromChild[0]); return nil }
        _ = input.withCString { write(toChild[1], $0, strlen($0)) }
        close(toChild[1])
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let n = read(fromChild[0], &chunk, chunk.count)
            if n <= 0 { break }
            data.append(contentsOf: chunk.prefix(n))
        }
        close(fromChild[0])
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return (status, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
