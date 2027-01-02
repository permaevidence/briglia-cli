import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The wait before a version may be installed without anybody asking for it.
extension UpgradeIntentSelftest {
    /// As a server answers at `at` by its own clock.
    static func served(_ manifest: ReleaseSigning.Manifest, _ at: Int) -> ReleaseSigning.Manifest {
        var one = manifest
        one.servedAt = Date(timeIntervalSince1970: Double(at))
        return one
    }

    static func waitChecks(_ log: HostCheckLog) {
        let hour = 3600
        func seen(at: Int, _ manifest: ReleaseSigning.Manifest = manifest()) -> UpgradeObservation {
            .verified(manifest.servedAt == nil ? served(manifest, at) : manifest, now: at, floor: nil)
        }
        // `manifest()` is signed as released at `instant`.
        let normal = seen(at: instant + 60)
        log.check("without a signed wait a version waits three days", normal.waitHours == 72 && normal.automaticAt == instant + 72 * hour)
        let urgent = seen(at: instant + 60, manifest(wait: 4))
        log.check("a signed wait of 4 hours counts from when this computer first saw the version",
                  urgent.automaticAt == instant + 60 + 4 * hour)
        log.check("a longer signed wait counts", seen(at: instant, manifest(wait: 168)).automaticAt == instant + 168 * hour)
        for (name, bad) in [("0", 0), ("3", 3), ("-4", -4), ("721", 721), ("4.5", 4.5), ("true", true), ("text", "4"), ("null", NSNull())] as [(String, Any)] {
            let check = seen(at: instant, manifest(wait: bad))
            log.check("a wait that means nothing (\(name)) is the normal one, and the version is still offered",
                      check.check == "ok" && check.selection.cli != nil && check.automaticAt == instant + 72 * hour)
        }
        // The files were signed, then the owner's approval took two days.
        let late = seen(at: instant + 50 * hour, manifest(wait: 4))
        log.check("an approval that took long doesn't use up the wait", late.automaticAt == instant + 54 * hour)
        let later = seen(at: instant + 71 * hour)
        log.check("also with the normal wait at least 4 hours remain", later.automaticAt == instant + 75 * hour)

        let again = seen(at: instant + 56 * hour, manifest(wait: 4))
        log.check("seeing a version again doesn't start its wait again",
                  UpgradeObservation.last(of: [again, late], now: again.checkedAt)?.automaticAt == late.automaticAt
                    && UpgradeObservation.last(of: [again, late], now: again.checkedAt)?.checkedAt == again.checkedAt
                    && again.seen(since: [late]).firstSeen == late.firstSeen)
        let other = seen(at: instant + 56 * hour, manifest(artifact: "b", wait: 4))
        log.check("another build of the same version starts its own wait", other.seen(since: [late]).automaticAt == instant + 60 * hour)
        let next = seen(at: instant + 56 * hour, manifest(version: "9.9.22", sequence: 1000, wait: 4))
        log.check("the next version starts its own wait", next.seen(since: [late, again]).automaticAt == instant + 60 * hour)
        let outage = UpgradeObservation(checkedAt: instant + 57 * hour, check: "failed", failure: "offline")
        let kept = UpgradeObservation.last(of: [late, outage], now: instant + 57 * hour)
        log.check("what can't be confirmed now is still offered, but not installed by itself", kept?.selection.cli != nil && kept?.automaticAt == nil)
        log.check("nothing newer: nothing to install by itself",
                  seen(at: instant, manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence)).automaticAt == nil
                    && outage.automaticAt == nil
                    && UpgradeObservation.verified(manifest(), now: instant, floor: nil, platform: "missing").automaticAt == nil)
        var early = normal
        early.minimumHostAPI = 2
        log.check("a version that needs a newer Mac app says its time too, for an update of both",
                  early.needsApp(above: 1) && !early.needsApp(above: 2) && early.automaticAt == normal.automaticAt)
        var blocked = normal
        blocked.eligible = false
        log.check("a version that can't be installed here isn't installed by itself", !blocked.installable && blocked.automaticAt == nil)
        // The clock was slow when it was first seen, and was put right a minute later.
        let slow = seen(at: instant - 6 * hour, manifest(wait: 4))
        log.check("a version seen before it was signed starts its wait when it was signed", slow.automaticAt == instant + 4 * hour)
        // The clock was a month ahead, and was put right.
        let ahead = seen(at: instant + 720 * hour, manifest(wait: 4)), right = seen(at: instant + hour, manifest(wait: 4))
        log.check("a check from the future doesn't count once the clock is right",
                  UpgradeObservation.last(of: [ahead, right], now: instant + hour)?.automaticAt == instant + 5 * hour
                    && UpgradeObservation.last(of: [ahead], now: instant + hour) == nil && right.seen(since: [ahead]).firstSeen == right.checkedAt)
        func answered(_ at: Int, server: Int, _ hours: Int = 4) -> UpgradeObservation { seen(at: at, served(manifest(wait: hours), server)) }
        // Signed at `instant`, public seven hours later. This computer's clock is seven hours slow, and is put right a minute later.
        let early7 = answered(instant, server: instant + 7 * hour), righted = answered(instant + 7 * hour + 60, server: instant + 7 * hour + 60)
        log.check("a slow clock doesn't shorten the wait, also once it is right",
                  early7.automaticAt == instant + 11 * hour && UpgradeObservation.last(of: [early7, righted], now: righted.checkedAt)?.automaticAt == instant + 11 * hour)
        // The clock jumps five hours ahead between two looks.
        let before = answered(instant + hour, server: instant + hour), jumped = answered(instant + 7 * hour, server: instant + 2 * hour)
        log.check("a clock that jumped ahead doesn't shorten the wait: it is judged by the server's",
                  before.automaticAt == instant + 5 * hour && jumped.seen(since: [before]).automaticAt == instant + 10 * hour)
        log.check("a clock that is always a day ahead waits as long as a right one",
                  answered(instant + 25 * hour, server: instant + hour, 72).automaticAt == instant + 72 * hour + 24 * hour)
        log.check("…and the Mac app, which goes by the server's clock too, isn't told a later time because of it",
                  answered(instant + 25 * hour, server: instant + hour, 72).automaticFrom == instant + 72 * hour)
        // Signed at `instant`, public seven hours later, and one of the two clocks is wrong at the first look.
        let silent = UpgradeObservation.verified(manifest(wait: 4), now: instant, floor: nil)
        log.check("a look without the server's time proves nothing, and a later one doesn't build on it",
                  silent.selection.cli != nil && silent.automaticAt == nil && righted.seen(since: [silent]).automaticAt == righted.checkedAt + 4 * hour)
        log.check("nor is anything installed by itself after one, whatever was seen before",
                  UpgradeObservation.verified(manifest(wait: 4), now: instant + 30 * hour, floor: nil).seen(since: [early7]).automaticAt == nil)
        let stale = answered(instant + 7 * hour, server: instant)
        log.check("a server's time that is hours old doesn't shorten the wait either",
                  UpgradeObservation.last(of: [stale, righted], now: righted.checkedAt)?.automaticAt == instant + 11 * hour)
        func dated(_ headers: [String: String]) -> Date? {
            BoundedHTTP.served(HTTPURLResponse(url: URL(string: "https://example.invalid/manifest.json")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
        }
        log.check("the server's date is read",
                  dated(["Date": "Fri, 15 Jan 2027 08:00:00 GMT"])?.timeIntervalSince1970 == Double(instant)
                    && dated(["Date": "yesterday"]) == nil && dated([:]) == nil && BoundedHTTP.served(nil) == nil)
        // Measured on 1 January 2027: Date was the present time, Age 3174 and three minutes later 3366.
        log.check("the time GitHub's cache has kept the answer isn't added to it",
                  dated(["Date": "Fri, 15 Jan 2027 08:00:00 GMT", "Age": "3366"])?.timeIntervalSince1970 == Double(instant))

        for (name, damage) in [("a clock ahead", { $0.clockAhead = .max }), ("a wait", { $0.waitHours = .max }), ("no wait", { $0.waitHours = 0 }), ("a release time", { $0.published = .max }),
                               ("an early release time", { $0.published = -1 }), ("a first look", { $0.firstSeen = .max })]
            as [(String, (inout UpgradeObservation) -> Void)] {
            var damaged = normal
            damage(&damaged)
            log.check("a damaged record (\(name)) names no time", damaged.automaticAt == nil && damaged.selection == normal.selection)
        }
        // A record without the new fields, as versions before this one write it.
        if var fields = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(normal))) as? [String: Any] {
            for name in ["published", "waitHours", "firstSeen", "clockAhead"] { fields[name] = nil }
            let old = (try? JSONSerialization.data(withJSONObject: fields)).flatMap { try? JSONDecoder().decode(UpgradeObservation.self, from: $0) }
            log.check("a record from an earlier version is read, and names no time", old?.selection == normal.selection && old?.automaticAt == nil)
        } else { log.check("a record from an earlier version is read, and names no time", false) }
    }

    /// The automatic check itself: it keeps when it first saw the version, and what it says reaches the Mac app.
    @MainActor static func waitServiceChecks(_ log: HostCheckLog, root: URL) async throws {
        final class Net { var now = 0; var manifest = UpgradeIntentSelftest.manifest(wait: 4); var fetches = 0; var down = false }
        struct Down: Error {}
        let net = Net()
        let folder = root.appendingPathComponent("wait-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = UpdateNoticeStore.Paths(setting: folder.appendingPathComponent("setting"), lock: folder.appendingPathComponent("notice.lock"),
                                            state: folder.appendingPathComponent("notice.json"))
        /// As if Briglia had started ten minutes ago: right after a start it doesn't look yet.
        func service() -> UpdateNoticeService {
            net.now -= 600
            defer { net.now += 600 }
            return UpdateNoticeService(deps: .init(paths: paths, now: { Date(timeIntervalSince1970: Double(net.now)) }, installed: adaCLIReleaseSequence,
                installedVersion: adaCLIVersion, policy: .effective, platform: UpgradeService.platformKey,
                fetch: { net.fetches += 1; if net.down { throw Down() }; return UpgradeIntentSelftest.served(net.manifest, net.now) },
                trustFloor: { ReleaseTrustStore.floor(at: ReleaseTrustStore.fileURL, for: ReleasePolicy.effective.trustDomain) },
                jitter: { 0 }, newClassId: { "0000000000000001" }, language: { "en" }, isIdle: { false },
                destination: { .init(channelKind: "host", chatId: nil, channelGeneration: 0) },
                channelGeneration: { _ in 0 }, send: { _ in .ambiguous }, log: { _ in }))
        }
        func found() -> UpgradeObservation? { UpdateNoticeStore.snapshot(paths).1?.upgradeObservation }
        let first = instant + 600
        net.now = first
        await service().tick()
        log.check("automatic check: a version found starts its wait", net.fetches == 1 && found()?.automaticAt == first + 4 * 3600)
        net.now = first + 7 * 3600
        // A new start of Briglia: only the file knows when the version was first seen.
        await service().tick()
        log.check("automatic check: finding it again, also after a restart, keeps the time",
                  net.fetches == 2 && found()?.checkedAt == net.now && found()?.firstSeen == first && found()?.automaticAt == first + 4 * 3600)
        net.down = true
        net.now = first + 14 * 3600
        await service().tick()
        net.down = false
        net.now += 400
        await service().tick()
        log.check("automatic check: an outage in between doesn't start it again", net.fetches == 4 && found()?.firstSeen == first)
        net.manifest = manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence)
        net.now += 7 * 3600
        await service().tick()
        log.check("automatic check: a withdrawn version is no longer offered or installed by itself",
                  net.fetches == 5 && found()?.check == "ok" && found()?.selection.cli == nil && found()?.automaticAt == nil)
        let running = service()
        net.now -= 20 * 86400
        await running.tick()
        log.check("automatic check: a clock set back after the start doesn't stop it", net.fetches == 6)
    }
}

/// An update the Mac app starts without anybody asking.
extension UpgradeIntentSelftest {
    @MainActor func automaticChecks(_ log: HostCheckLog) throws {
        let hour = 3600, start = Self.instant + 4 * hour
        var now = start
        let parent = HostPeer.Parent(pid: 7, seconds: 12345, micros: 123)
        var host = HostContractLab.hostedState()
        host.features.insert("unified_updates")
        host.parent = parent
        HostContext.setForTesting(host)
        let idle = Clock()
        UpgradeWork.shared.useClockForTesting { Double(idle.now) }
        defer {
            HostContext.setForTesting(nil)
            UpgradeWork.shared.useClockForTesting { ProcessInfo.processInfo.systemUptime }
        }
        let manager = ConversationManager()
        manager.upgradeClock = { now }
        // Nobody has had anything to do for two minutes. An assistant that starts counts as work, so they begin here.
        idle.now += 120
        let offer = HostReport.Offer(offer_id: "A", version: "2", sequence: 2, host_api: 1)

        /// A computer of its own, where this version was found at the hour it came out.
        func computer(app: Bool = false, wait: Int = 4, _ body: (UpgradeIntentStore) throws -> Void) throws {
            now = start
            let root = StoragePaths.dataRoot.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = UpgradeIntentStore(root: root, hostUpdates: HostUpdates(currentParent: { parent }))
            _ = try store.startup(now: now)
            let first = UpgradeObservation.verified(Self.served(Self.manifest(wait: wait), Self.instant), now: Self.instant, floor: nil)
            try look(store, UpgradeObservation.verified(Self.served(Self.manifest(wait: wait), now), now: now, floor: nil).seen(since: [first]))
            try store.accept(.init(generation: 0, adoption_id: Self.testAdoptionID, launch: .current, updater: "ok", host_api_max: 1,
                                   app: .init(version: "1", sequence: 1, offer: app ? offer : nil, checked_at: 10, check: "ok"),
                                   steps: [], notices_acked: []), now: now)
            try body(store)
        }
        func look(_ store: UpgradeIntentStore, _ check: UpgradeObservation) throws { try store.withFiles { try $0.write(check, "check.json") } }
        func status(_ store: UpgradeIntentStore) -> UpgradeStatus { UpgradeStatus(now: now, blocked: false, store: store) }
        func ask(_ store: UpgradeIntentStore, automatic: Any? = true, _ change: [String: Any] = [:], free: Bool = true) -> [String: Any] {
            let facts = status(store).host
            var body: [String: Any] = ["type": "upgrade_request", "origin": "app", "generation": 0, "id": facts["upgrade_token"] ?? NSNull(),
                                       "token": facts["token"] ?? NSNull(), "offer_id": status(store).management.offer?.offer_id ?? NSNull()]
            body["automatic"] = automatic
            body.merge(change) { $1 }
            return manager.updateRequestForTesting("upgrade_request", body, store: store, everyoneFree: free)
        }
        func cancel(_ store: UpgradeIntentStore, _ id: String, automatic: Bool) -> [String: Any] {
            var body: [String: Any] = ["type": "upgrade_cancel", "generation": 0, "id": id]
            if automatic { body["automatic"] = true }
            return manager.updateRequestForTesting("upgrade_cancel", body, store: store)
        }
        /// As the Mac app is told, by name.
        func outcomes(_ store: UpgradeIntentStore, _ id: String) -> [String] {
            let reply = manager.updateRequestForTesting("upgrade_get", ["type": "upgrade_get", "generation": 0, "id": id], store: store)
            return (intent(reply)?["steps"] as? [[String: Any]])?.compactMap { $0["outcome"] as? String } ?? []
        }
        func intent(_ reply: [String: Any]) -> [String: Any]? { reply["intent"] as? [String: Any] }
        func active(_ store: UpgradeIntentStore) -> UpgradeIntent? { store.read(now: now).value?.active }

        try computer { store in
            log.check("automatic: the status says that it is possible", status(store).host["automatic_requests"] as? Int == 1)
            let reply = ask(store)
            let id = intent(reply)?["id"] as? String ?? ""
            log.check("automatic: accepted once the wait is over, and it says what it is",
                      reply["ok"] as? Bool == true && intent(reply)?["automatic"] as? Bool == true && active(store)?.automatic == true
                        && (status(store).host["active"] as? [String: Any])?["automatic"] as? Bool == true)
            log.check("automatic: the same request again is the same update", intent(ask(store, ["id": id]))?["id"] as? String == id
                        && active(store)?.aliases.isEmpty == true)
            log.check("automatic: never beside another update", ask(store)["refused"] as? String == "busy" && active(store)?.aliases.isEmpty == true)
            let own = intent(ask(store, automatic: nil))?["id"] as? String ?? ""
            log.check("automatic: a person who asks before it began gets an update of their own",
                      own != id && active(store)?.id == own && active(store)?.automatic == nil && active(store)?.grants.map(\.steps) == [[.cli]])
            log.check("automatic: the one it replaces ended through a person, not through the app", outcomes(store, id) == ["cancelled_user"])
            log.check("automatic: the app can't take a person's update back as its own",
                      intent(cancel(store, own, automatic: true))?["outcome"] is NSNull && outcomes(store, id) == ["cancelled_user"] && active(store)?.id == own)
            log.check("automatic: the person still can", intent(cancel(store, own, automatic: false))?["outcome"] as? String == "cancelled" && active(store) == nil)
        }
        try computer { store in
            let id = intent(ask(store))?["id"] as? String ?? ""
            _ = cancel(store, id, automatic: false)
            log.check("automatic: a person's cancellation is told apart from the app's", outcomes(store, id) == ["cancelled_user"])
        }
        try computer { store in
            guard case .success(let lock) = UpgradeCoordinator.acquire() else { throw ExitCode(1) }
            let reply = ask(store)
            log.check("automatic: refused while an update from a terminal waits for its answer", reply["refused"] as? String == "busy" && active(store) == nil)
            lock.release()
            let id = intent(ask(store))?["id"] as? String ?? ""
            guard case .success(let again) = UpgradeCoordinator.acquire() else { throw ExitCode(1) }
            defer { again.release() }
            log.check("…but one that was taken is still found then", !id.isEmpty && intent(ask(store, ["id": id]))?["id"] as? String == id)
        }
        // Its engine is being put in: it can't make room any more, and the app's part is still to come.
        for all in [true, false] {
            try computer(app: true) { store in
                let id = intent(ask(store))?["id"] as? String ?? ""
                guard var record = active(store) else { throw ExitCode(1) }
                record.steps[0].state = .installing
                try store.withFiles { try $0.save(record) }
                let terminal = try store.admit(now: now, generation: 0, id: status(store).host["upgrade_token"] as? String ?? "",
                                               authority: .terminal, token: nil, bindCurrent: all)
                log.check("automatic: while its engine is being put in, a person who asks for \(all ? "both joins, and the rest is theirs" : "the engine only leaves the app's part one that nobody asked for")",
                          terminal?.intent.id == id && terminal?.excluded == [] && active(store)?.automatic == (all ? nil : true)
                            && active(store)?.app?.state == .wanted, "\(terminal?.excluded ?? []) \(active(store)?.automatic == true)")
            }
        }
        // The Mac app's part is under way: it can't make room any more.
        for all in [true, false] {
            try computer(app: true) { store in
                let id = intent(ask(store))?["id"] as? String ?? ""
                guard var record = active(store) else { throw ExitCode(1) }
                record.steps[0].state = .done
                record.steps[0].outcome = "done"
                record.settle(now)
                try store.withFiles { try $0.save(record) }
                let terminal = try store.admit(now: now, generation: 0, id: status(store).host["upgrade_token"] as? String ?? "",
                                               authority: .terminal, token: nil, bindCurrent: all)
                log.check("automatic: once its engine is in, a person who asks for \(all ? "the rest joins, and it is theirs" : "the engine only changes nothing for the app")",
                          terminal?.intent.id == id && active(store)?.automatic == (all ? nil : true) && active(store)?.app?.state == .wanted)
                log.check("automatic: what a person hears then \(all ? "is that they joined it" : "isn't that they joined it")",
                          terminal?.line.hasPrefix(all ? "Joined the waiting update. " : "Another update is already running. ") == true)
                let again = try store.lookup(now: now, id: active(store)?.aliases.last ?? "")
                log.check("automatic: …and they hear the same when they ask for it again", again != nil && again?.line == terminal?.line, again?.line ?? "")
            }
        }
        try computer { store in
            let id = intent(ask(store))?["id"] as? String ?? ""
            log.check("automatic: the app takes back what it started, and the engine says so",
                      intent(cancel(store, id, automatic: true))?["outcome"] as? String == "cancelled" && outcomes(store, id) == ["taken_back"])
            let phone = status(store).phone
            log.check("automatic: one that began nothing is no news on the phone", active(store) == nil && phone != nil && phone?.member("settled") == nil)
        }
        // Another setup of the Mac app reports, or the one that started it is being left. Then the first one is back.
        func reported(_ updater: String = "ok", _ adoption: String = Self.testAdoptionID, steps: [HostReport.Receipt] = []) -> HostReport {
            .init(generation: 0, adoption_id: adoption, launch: .current, updater: updater, host_api_max: 1,
                  app: .init(version: "1", sequence: 1, offer: offer, checked_at: 10, check: "ok"), steps: steps, notices_acked: [])
        }
        let second = String(repeating: "b", count: 32)
        for (name, foreign) in [("the Mac app is being left", reported("leaving")), ("another setup of the Mac app reports", reported("ok", second))] {
            for state in ["the engine alone", "both", "the app, its engine is in", "the app, its window has it", "a person's"] {
                try computer(app: state != "the engine alone") { store in
                    let person = state == "a person's"
                    let id = intent(ask(store, automatic: person ? nil : true))?["id"] as? String ?? ""
                    guard var record = active(store) else { throw ExitCode(1) }
                    if state.hasPrefix("the app") {
                        record.steps[0].state = .done
                        record.steps[0].outcome = "done"
                        if state.hasSuffix("has it") { record.steps[1].state = .claimed; record.claim = "c"; record.adoptionID = Self.testAdoptionID }
                        record.settle(now)
                        try store.withFiles { try $0.save(record) }
                    }
                    try store.accept(foreign, now: now)
                    try store.accept(reported(), now: now + 1)
                    let ends = outcomes(store, id)
                    log.check("automatic: \(name) (\(state)): \(person ? "the engine's part goes on" : "what hasn't begun is over for good")",
                              person ? active(store)?.cli?.state == .waiting
                                : active(store) == nil && ends == (state == "the engine alone" ? ["not_started"] : state == "both" ? ["not_started", "not_started"] : ["done", "not_started"]), "\(ends)")
                }
            }
            for (person, end) in [(false, "released"), (false, "expired"), (false, "done"), (true, "released")] {
                try computer(app: true) { store in
                    let id = intent(ask(store, automatic: person ? nil : true))?["id"] as? String ?? ""
                    guard var record = active(store) else { throw ExitCode(1) }
                    record.steps[0].state = .done
                    record.steps[0].outcome = "done"
                    record.steps[1].state = .authorized
                    (record.claim, record.transactionID, record.adoptionID, record.authorizationImage) = ("c", "t", Self.testAdoptionID, .current)
                    record.settle(now)
                    try store.withFiles { try $0.save(record) }
                    try store.accept(foreign, now: now)
                    let kept = active(store)?.app?.state == .authorized
                    // The first one is back and says how that exchange ended.
                    try store.accept(reported(steps: [.init(id: id, step_gen: 1, state: end, txn: "t", outcome: end == "done" ? "done" : nil, claim: "c")]), now: now + 1)
                    let ends = outcomes(store, id)
                    log.check("automatic: \(name)\(person ? " (a person's)" : ""): an exchange that was allowed already keeps its record, and once it is \(end) \(person ? "the app is still wanted" : end == "done" ? "that counts" : "there is no other one")",
                              kept && (person ? active(store)?.app?.state == .wanted : active(store) == nil && ends == ["done", end == "done" ? "done" : "not_started"]), "\(kept) \(ends)")
                }
            }
        }
        // The Mac app's word that it may begin.
        func permit(_ store: UpgradeIntentStore, _ id: String, app: Bool = true, generation: Int = 0) -> [String: Any] {
            manager.updateRequestForTesting("upgrade_permit", ["type": "upgrade_permit", "generation": generation, "id": id], store: store, app: app)
        }
        try computer(app: true) { store in
            let host = store.hostUpdates, id = intent(ask(store))?["id"] as? String ?? ""
            let early = host.permitted(id)
            // The answer was lost, and the Mac app asks again by the same name.
            let repeated = intent(ask(store, ["id": id]))?["id"] as? String == id && host.permitted(id)
            log.check("automatic: taken doesn't mean that it may begin, also when asked twice: that is the Mac app's next word",
                      active(store)?.id == id && !early && !repeated, "\(early) \(repeated)")
            let first = permit(store, id)["ok"] as? Bool == true, said = ContinuousClock.now
            log.check("automatic: that word lasts seconds, and is for this one alone",
                      first && host.permitted(id) && !host.permitted(id, instant: said + .seconds(6)) && !host.permitted("another"))
            host.permit("another")
            let before = host.permitted(id)
            let ok = permit(store, id)["ok"] as? Bool == true && host.permitted(id)
            log.check("automatic: it is renewed by name", !before && ok)
            log.check("automatic: only by the Mac app, for this one and these settings",
                      permit(store, id, app: false)["refused"] as? String == "revoked" && permit(store, "another")["refused"] as? String == "unknown"
                        && permit(store, id, generation: 1)["refused"] as? String == "stale_generation")
            host.invalidate()
            log.check("automatic: without the Mac app there is no such word", !host.permitted(id))
            // The app is back, and somebody asks there. Without its report the engine would take nothing from it.
            try store.accept(reported(), now: now)
            let own = intent(ask(store, automatic: nil))?["id"] as? String ?? ""
            log.check("automatic: a person's update has no need of one",
                      own != id && active(store)?.id == own && active(store)?.automatic == nil
                        && permit(store, id)["refused"] as? String == "unknown" && permit(store, own)["refused"] as? String == "unknown",
                      "\(own == id) \(active(store)?.automatic == true)")
        }
        try computer { store in
            let refused = ask(store, free: false)["refused"] as? String == "busy" && active(store) == nil
            log.check("automatic: while an assistant works it isn't taken, a person's is", refused && ask(store, automatic: nil, free: false)["ok"] as? Bool == true)
        }
        for person in [false, true] {
            try computer(app: true) { store in
                let id = intent(ask(store, automatic: person ? nil : true))?["id"] as? String ?? ""
                guard var record = active(store) else { throw ExitCode(1) }
                record.steps[0].state = .done
                record.steps[0].outcome = "done"
                record.settle(now)
                try store.withFiles { try $0.save(record) }
                let authorize = { (free: Bool, look: UInt64?) -> [String: Any] in
                    manager.updateRequestForTesting("upgrade_authorize", ["type": "upgrade_authorize", "id": id, "step_gen": 1, "offer_id": offer.offer_id,
                                                                          "claim": "c", "txn": "t", "generation": 0], store: store, everyoneFree: free, work: look)
                }
                if !person {
                    // Everybody was free in the look. By the time this is decided somebody has begun something.
                    let look = UpgradeWork.shared.free
                    UpgradeWork.shared.changed()
                    let begun = authorize(true, look)["refused"] as? String
                    idle.now += 120
                    let over = authorize(true, look)["refused"] as? String
                    log.check("automatic: an assistant that begins after the look keeps the app from being replaced, also when it is done again",
                              look != nil && begun == "busy" && over == "busy" && active(store)?.app?.state == .wanted, "\(look != nil) \(begun ?? "allowed") \(over ?? "allowed")")
                }
                let working = authorize(false, nil), waits = active(store)?.app?.state == .wanted
                let free = authorize(true, nil), again = authorize(false, nil)
                log.check("automatic: \(person ? "a person's app part doesn't wait for the assistants" : "while an assistant works the app isn't replaced; what was allowed stays allowed")",
                          (person ? working["ok"] as? Bool == true : working["refused"] as? String == "busy" && waits)
                            && free["ok"] as? Bool == true && again["ok"] as? Bool == true && active(store)?.app?.state == .authorized)
            }
        }
        // Every assistant looks at the one clock of this computer, and several do in the same moment.
        try computer { store in
            var at = 1000.0
            let paths = UpgradeBarrier.Paths(root: store.root.appendingPathComponent("clock"))
            let works = (0..<2).map { _ in UpgradeWork() }
            for work in works { work.useClockForTesting { at }; work.joinMachine(paths) }
            at += 120
            let alone = works[1].free
            let together = works[0].withFree { look in works[1].free == look }
            log.check("automatic: an assistant that looks at the clock doesn't make another one busy", alone != nil && together == true,
                      "\(alone.map(String.init) ?? "busy") \(together.map(String.init) ?? "busy")")
            // What begins while one decides can't be written into the clock before that is decided, and isn't forgotten.
            let kept = works[0].withFree { look -> Bool in
                works[1].changed()
                return works[1].free == nil && !works[1].participating
            }
            let after = [works[1].free, works[0].free]
            at += 120
            let later = works.map(\.free)
            log.check("automatic: what begins while another assistant decides waits for that, and then counts",
                      kept == true && after == [nil, nil] && later[0] != nil && later[0] == later[1] && later[0] != alone,
                      "\(kept.map(String.init) ?? "busy") \(after) \(later)")
        }
        // The app's part has an hour. It is asked for in the last second of it, and what comes first takes a second.
        for (name, person, seconds, goes) in [("over before it is decided: it isn't replaced any more", false, 1, false), ("decided in its last second: it is replaced", false, 0, true),
                                              ("over before it is decided, a person's: it is replaced", true, 1, true)] {
            try computer(app: true) { store in
                let id = intent(ask(store, automatic: person ? nil : true))?["id"] as? String ?? ""
                guard var record = active(store) else { throw ExitCode(1) }
                record.steps[0].state = .done
                record.steps[0].outcome = "done"
                record.settle(now)
                try store.withFiles { try $0.save(record) }
                idle.now += 120
                var asked = false
                manager.upgradeClock = { defer { asked = true }; return start + hour + (asked ? seconds : 0) }
                defer { manager.upgradeClock = { now } }
                let reply = manager.updateRequestForTesting("upgrade_authorize", ["type": "upgrade_authorize", "id": id, "step_gen": 1, "offer_id": offer.offer_id,
                                                                                  "claim": "c", "txn": "t", "generation": 0], store: store)
                let app = store.read(now: start + hour + seconds).value?.find(id)?.app
                log.check("automatic: the app's hour is \(name)", (reply["ok"] as? Bool == true) == goes && (app?.state == .authorized) == goes
                            && (goes || reply["refused"] as? String == "superseded" && app?.publicOutcome == "not_started"), "\(reply) \(app?.state.rawValue ?? "no app")")
            }
        }
        // The process that took it is gone, for example after a crash. The Mac app is the same one.
        for state in ["the app alone", "both", "the app first", "the app, its engine is in"] {
            for reports in [true, false] {
                try computer(app: true) { store in
                    let id = intent(ask(store))?["id"] as? String ?? ""
                    guard var record = active(store) else { throw ExitCode(1) }
                    if state == "the app alone" {
                        record.steps.removeFirst()
                        record.selection = UpgradeSelection(offerID: record.selection.offerID)
                    }
                    if state == "the app first" { record.appFirst = true }
                    if state.hasSuffix("is in") { record.steps[0].state = .done; record.steps[0].outcome = "done" }
                    record.startedIn = .init(instance: "another", image: 1)
                    record.settle(now)
                    try store.withFiles { try $0.save(record) }
                    let offered = !(status(store).host["app_step_wanted"] is NSNull)
                    if reports { try store.accept(reported(), now: now + 1) } else { _ = try store.hostWaitTick(record, now: now + 1) }
                    let ends = outcomes(store, id), goesOn = state.hasSuffix("is in")
                    log.check("automatic: in another process (\(state)) \(goesOn ? "the app still follows" : "nothing of it begins, \(reports ? "once the app reports" : "also without a report")")",
                              goesOn ? offered && active(store)?.app?.state == .wanted
                                : !offered && active(store) == nil && ends.allSatisfy { ["not_started", "prerequisite_failed"].contains($0) } && !ends.isEmpty, "\(offered) \(ends)")
                }
            }
        }
        try computer(wait: 72) { store in
            try look(store, .verified(Self.served(Self.manifest(wait: 72), now - 24 * hour), now: now, floor: nil))
            let told = ((status(store).host["cli"] as? [String: Any])?["latest"] as? [String: Any])?["automatic_at"] as? Int
            log.check("automatic: a clock that is a day ahead doesn't make the Mac app wait a day longer", told == Self.instant + 72 * hour, "\(told.map { $0 - Self.instant } ?? 0)")
        }
        try computer { store in
            let paths = UpdateNoticeStore.Paths.live, day = Date(timeIntervalSince1970: Double(now))
            defer { try? FileManager.default.removeItem(at: paths.state) }
            func plan() throws { _ = try UpdateNoticeStore.transaction(paths, now: day) { _, s in s.nextCheckAt = day.addingTimeInterval(5 * 3600); return (true, ()) } }
            func next() -> TimeInterval? { UpdateNoticeStore.snapshot(paths).1?.nextCheckAt?.timeIntervalSince(day) }
            try plan()
            let first = UpgradeObservation.verified(Self.served(Self.manifest(wait: 4), Self.instant), now: Self.instant, floor: nil)
            try look(store, UpgradeObservation.verified(Self.served(Self.manifest(wait: 4), now - 2 * hour), now: now - 2 * hour, floor: nil).seen(since: [first]))
            log.check("automatic: refused after a look from two hours ago, and the next look comes before the app asks again",
                      ask(store)["refused"] as? String == "busy" && active(store) == nil && next().map { $0 > 0 && $0 < 900 } == true)
            try plan()
            log.check("automatic: …a person who asks waits for a look of their own, and the plan stays", ask(store, automatic: nil)["ok"] as? Bool == true && next() == 5 * 3600)
        }
        try computer { store in
            let id = intent(ask(store))?["id"] as? String ?? ""
            let reply = manager.updateRequestForTesting("upgrade_cancel", ["type": "upgrade_cancel", "generation": 0, "id": id, "automatic": true], store: store, app: false)
            let still = active(store)?.id == id
            let person = manager.updateRequestForTesting("upgrade_cancel", ["type": "upgrade_cancel", "generation": 0, "id": id], store: store, app: false)
            log.check("automatic: only the Mac app takes one back as its own, and anybody here can cancel it as a person",
                      reply["refused"] as? String == "revoked" && still && person["ok"] as? Bool == true && outcomes(store, id) == ["cancelled_user"])
        }
        // The person's own one can't be stored when it takes the place of an automatic one.
        for (name, visible) in [("before", false), ("after", true)] {
            try computer { store in
                let id = intent(ask(store))?["id"] as? String ?? ""
                let own = status(store).host["upgrade_token"] as? String ?? ""
                let file = store.root.appendingPathComponent("upgrade/intents/" + own + ".json")
                defer { HostDir.failReplaceFlushForTesting = nil; HostDir.beforeFinalLookForTesting = nil }
                if visible { HostDir.failReplaceFlushForTesting = { $0 == own + ".json" } }
                else { HostDir.beforeFinalLookForTesting = { if $0 == own + ".json" { mkdir(file.path, 0o700) } } }
                var named: String?, uncertain = false
                do { _ = try store.admit(now: now, generation: 0, id: own, authority: .terminal, token: nil, bindCurrent: false) }
                catch let error as UpgradeIntentStore.Uncertain { uncertain = true; named = error.operationID }
                catch {}
                if !visible { rmdir(file.path) }
                log.check("automatic: a disk that fails \(name) the person's update is in its place names theirs, never the one it replaced",
                          outcomes(store, id) == ["cancelled_user"] && uncertain == visible && named == (visible ? own : nil) && (active(store)?.id == own) == visible)
                HostDir.failReplaceFlushForTesting = nil
                HostDir.beforeFinalLookForTesting = nil
                let again = try store.admit(now: now, generation: 0, id: own, authority: .terminal, token: nil, bindCurrent: false)
                log.check("…and asking again settles it", again?.intent.id == own && active(store)?.id == own)
            }
        }
        for (name, change) in [("without what was looked at", ["token": NSNull()]), ("another selection", ["token": "0123456789abcdef"]),
                               ("from a terminal", ["origin": "terminal"]), ("a word instead of true", ["automatic": "yes"]), ("false", ["automatic": false])]
            as [(String, [String: Any])] {
            try computer { store in log.check("automatic: refused \(name)", ask(store, change)["refused"] is String && active(store) == nil) }
        }
        try computer(wait: 5) { store in
            log.check("automatic: refused before the wait is over", ask(store)["refused"] as? String == "busy" && active(store) == nil)
            log.check("…while a person may", ask(store, automatic: nil)["ok"] as? Bool == true)
        }
        // A version that was put back on this computer, whoever had asked for it.
        let note = UpgradeBarrier.Paths.live.putBack
        defer { try? FileManager.default.removeItem(at: note) }
        for (name, app, last, word) in [("this version was put back here before", false, 999, "rolled_back"), ("…also with a newer Mac app beside it", true, 999, "rolled_back"),
                                        ("another version was", false, 998, nil)] as [(String, Bool, Int, String?)] {
            try? FileManager.default.removeItem(at: note)
            try computer(app: app) { store in
                try UpgradeBarrier.wasPutBack("9.9", last)
                let reply = ask(store)
                log.check("automatic: \(name): \(word ?? "it goes ahead")", reply["refused"] as? String == word && (active(store) == nil) == (word != nil), "\(reply)")
                log.check("…and a person may ask for it", ask(store, automatic: nil)["ok"] as? Bool == true && active(store).map { $0.automatic == nil } == true)
            }
        }
        try computer { store in
            try Data("damaged".utf8).write(to: note)
            log.check("automatic: refused while nobody can tell what was put back", ask(store)["refused"] as? String == "busy" && active(store) == nil)
            UpgradeBarrier.tookIn(998)
            log.check("…until some version is in place again", ask(store)["ok"] as? Bool == true)
        }
        try computer { store in
            try UpgradeBarrier.wasPutBack("9.9", 999)
            UpgradeBarrier.tookIn(998)
            log.check("automatic: an older version in its place changes nothing", ask(store)["refused"] as? String == "rolled_back")
            UpgradeBarrier.tookIn(999)
            log.check("…once it is installed after all, it is like any other", ask(store)["ok"] as? Bool == true)
        }
        try computer { store in
            now = start + 2 * hour
            log.check("automatic: refused when the last look is old", ask(store)["refused"] as? String == "busy" && active(store) == nil)
        }
        try computer(app: true) { store in
            let steps = (intent(ask(store))?["steps"] as? [[String: Any]])?.compactMap { $0["kind"] as? String }
            log.check("automatic: app and engine together", steps == ["cli", "app"])
        }

        // From here on the record alone.
        let target = UpgradeObservation.verified(Self.manifest(), now: Self.instant, floor: nil).selection
        let mac = HostUpdates(currentParent: { parent }), none = HostUpdates(currentParent: { parent })
        mac.record(.init(generation: 0, adoption_id: Self.testAdoptionID, launch: .current, updater: "ok", host_api_max: 1,
                         app: .init(version: "1", sequence: 1, offer: offer, checked_at: 10, check: "ok"), steps: [], notices_acked: []), now: start)
        func record(app: Bool = false, engine: Bool = true, automatic: Bool = true) -> UpgradeIntent {
            var one = UpgradeIntent(id: "one", generation: 0, now: start, selection: .init(cli: engine ? target.cli : nil, offerID: app ? "A" : nil), authority: .app)
            if app { one.offer = offer; one.lastHostAt = start }
            if automatic { one.startByItself(for: Self.testAdoptionID) }
            return one
        }
        let other = String(repeating: "b", count: 32)
        func allowed(_ one: inout UpgradeIntent, _ at: Int, host: HostUpdates? = nil) -> Bool { one.authorize(now: at, host: host ?? mac) { _ in .valid } }
        for (name, at, goes) in [("a minute", start + 60, true), ("15 minutes", start + 900, true), ("longer", start + 901, false),
                                 ("a night's sleep", start + 9 * hour, false), ("a clock set back", start - hour, false)] {
            var one = record(app: true)
            let ok = allowed(&one, at)
            log.check("automatic: begins after \(name): \(goes)", ok == goes && one.active == goes && one.valid
                        && (goes || (one.cli?.publicOutcome == "not_started" && one.app?.publicOutcome == "not_started")))
        }
        for (name, change) in [("the Mac app is gone", { _ in none }), ("another process of Briglia found it", { $0.startedIn = .init(instance: "other", image: 1); return mac }),
                               ("a version that didn't store the process began it", { $0.startedIn = nil; return mac }),
                               ("another setup of the Mac app started it", { $0.startedFor = other; return mac }),
                               ("a version that didn't store the setup began it", { $0.startedFor = nil; return mac })]
            as [(String, (inout UpgradeIntent) -> HostUpdates)] {
            var one = record(app: true)
            let host = change(&one)
            log.check("automatic: it ends when \(name)", !allowed(&one, start + 60, host: host) && !one.active && one.valid
                        && one.cli?.publicOutcome == "not_started" && one.validity(for: .cli, host: host) { _ in .valid } == .revoked)
        }
        var person = record(automatic: false)
        log.check("…and a person's goes on without it", allowed(&person, start + 60, host: none))
        var ancient = record()
        ancient = try JSONDecoder().decode(UpgradeIntent.self, from: Self.changed(ancient) { $0["created"] = Int.max })
        log.check("automatic: a damaged date ends it, and nothing worse", !allowed(&ancient, start) && ancient.cli?.publicOutcome == "not_started")
        var asked = record(automatic: false)
        log.check("…and a person's update waits as long as it takes", allowed(&asked, start + 9 * hour))
        for (reason, rollback, code) in [("stuck_recovery", true, "rolled_back"), ("offline", false, "offline"), ("older_feed", false, "older_feed")] {
            var one = record(), other = record(automatic: false)
            log.check("automatic: nothing began yet", !one.began)
            one.stopped(reason, now: start, rollback: rollback)
            log.check("…and only what was put back counts as begun", one.began == rollback)
            other.stopped(reason, now: start, rollback: rollback)
            log.check("automatic: \(code) ends it, without another try from here", !one.active && one.cli?.publicOutcome == code && one.retryAt == nil && one.valid)
            log.check("…and a person's is tried again", other.active && other.retryAt == start + 900 && other.valid)
        }
        var busy = record()
        busy.stopped("busy_return", now: start)
        log.check("automatic: somebody at work for a moment doesn't end it", busy.active && busy.valid)

        func report(_ state: String, gen: Int, _ claim: String) -> HostReport {
            .init(generation: 0, adoption_id: Self.testAdoptionID, launch: .current, updater: "ok", host_api_max: 1,
                  app: .init(version: "1", sequence: 1, offer: offer, checked_at: 10, check: "ok"),
                  steps: [.init(id: "one", step_gen: gen, state: state, txn: nil, outcome: state, claim: claim)], notices_acked: [])
        }
        for automatic in [true, false] {
            var one = record(app: true, engine: false, automatic: automatic)
            for gen in 1 ... 3 {
                one.apply(report("claimed", gen: gen, "c\(gen)"), now: start + gen)
                one.apply(report("released", gen: gen, "c\(gen)"), now: start + gen)
            }
            log.check("a window that ends three times before the exchange: \(automatic ? "over" : "a person's goes on")",
                      one.valid && one.active != automatic && one.app?.outcome == (automatic ? "not_opened" : nil),
                      "\(one.active) \(one.app?.outcome ?? "no outcome")")
            var late = record(app: true, engine: false, automatic: automatic)
            late.observeHost(true, now: start + hour)
            let inTime = late.active
            late.observeHost(true, now: start + hour + 1)
            log.check("the app's part an hour later: \(automatic ? "over" : "a person's goes on")",
                      inTime && late.valid && late.active != automatic && late.app?.outcome == (automatic ? "not_started" : nil),
                      "\(inTime) \(late.active) \(late.app?.outcome ?? "no outcome")")
        }
        let saved = try JSONDecoder().decode(UpgradeIntent.self, from: JSONEncoder().encode(record()))
        log.check("automatic: it is stored", saved.automatic == true && saved.startedIn == .current && saved.startedFor == Self.testAdoptionID)
        // The app goes first when the engine needs a newer one. The engine then follows on a night of its own.
        for automatic in [true, false] {
            var one = record(app: true, automatic: automatic)
            one.appFirst = true
            one.apply(report("claimed", gen: 1, "c"), now: start + 1)
            let given = one.authorizeApp(.init(id: "one", step_gen: 1, offer_id: "A", claim: "c", txn: "t", generation: 0), host: mac.view(generation: 0), now: start + 2) { _ in .valid }
            one.endApp(.done, "done", now: start + 3)
            log.check("the app first: once it is in, \(automatic ? "the engine is left for another night" : "a person's goes on with the engine")",
                      given == nil && one.valid && one.active != automatic && one.cli?.publicOutcome == (automatic ? "not_started" : nil))
            var older = record(app: true, automatic: automatic)
            older.steps[0].state = .done
            older.steps[0].outcome = "done"
            if automatic { older.startedFor = nil }
            let refused = older.authorizeApp(.init(id: "one", step_gen: 1, offer_id: "A", claim: "c", txn: "t", generation: 0), host: mac.view(generation: 0), now: start + 2) { _ in .valid }
            log.check("the app's part without a word on who started it: \(automatic ? "over" : "a person's goes on")",
                      (refused == nil) != automatic && older.valid && older.active != automatic)
        }
        func told(_ change: (inout UpgradeIntent) -> Void) -> String { var one = record(); change(&one); return one.line }
        log.check("nobody is told to repair what was put back or never began",
                  told { $0.stopped("stuck_recovery", now: start, rollback: true) } == "Engine update one — rolled_back"
                    && told { $0.notStarted(start) } == "Engine update one — not_started" && told { $0.stopped("stuck_recovery", now: start) }.contains("--recover"))
        for damaged in ["busy_return", "anything"] {
            var one = record()
            one.notStarted(start)
            one.steps[0].detail = damaged
            log.check("a word that means nothing (\(damaged)) is a damaged record", !one.valid)
        }

        // 0.2.89 reads the same folder after somebody went back to it. It must neither go on with an update that
        // nobody asked for, nor refuse the whole store over one.
        func ended(_ change: (inout UpgradeIntent) -> Void) -> UpgradeIntent { var one = record(app: true); change(&one); return one }
        let endings: [(String, UpgradeIntent)] = [
            ("waiting", record(app: true)), ("the engine alone", record()), ("the app alone", record(app: true, engine: false)),
            ("never began", ended { $0.notStarted(start) }), ("taken back", ended { $0.cancel("cancelled_user", detail: "taken_back", now: start) }),
            ("put back", ended { $0.stopped("stuck_recovery", now: start, rollback: true) }), ("offline", ended { $0.stopped("offline", now: start) }),
            ("too late for the app", ended { $0.steps[0].state = .done; $0.steps[0].outcome = "done"; $0.endLateApp(start + 2 * hour) })]
        for (name, one) in endings {
            log.check("0.2.89 can read it: \(name)", one.valid && Self.readableBefore290(one))
            log.check("0.2.89 doesn't go on with it: \(name)", !one.active || one.grants.allSatisfy(\.steps.isEmpty), "\(one.grants.map(\.steps))")
        }
        let words = Set(endings.flatMap { $0.1.steps.compactMap(\.outcome) })
        log.check("…and that check looks at real endings", words.isSuperset(of: ["cancelled_user", "stuck_recovery", "offline", "not_started"]), "\(words)")
        var failed = record(app: true, engine: false)
        failed.endApp(.failed, "offline", now: start)
        log.check("a lost connection of the app's part is named", failed.valid && failed.app?.publicOutcome == "offline")
    }
}

extension UpgradeIntentSelftest {
    static func changed(_ one: UpgradeIntent, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(one)) as? [String: Any] ?? [:]
        change(&fields)
        return try JSONSerialization.data(withJSONObject: fields)
    }

    /// What `UpgradeIntent.valid` of 0.2.89 asks of how a step stands, word for word. Everything else in it is as today.
    static func readableBefore290(_ one: UpgradeIntent) -> Bool {
        guard !one.grants.isEmpty else { return false }
        if let app = one.app {
            guard app.state.terminal == (app.outcome != nil) else { return false }
            switch app.state {
            case .failed: guard let code = app.outcome, HostReport.Receipt.failureCode(code) else { return false }
            case .cancelled, .revoked, .superseded:
                guard ["cancelled_user", "cancelled_stop", "leaving", "revoked", "host_gone", "not_started", "rolled_back", "damaged",
                       "superseded", "not_opened", "failed", "expired"].contains(app.outcome ?? "") else { return false }
            default: break
            }
        }
        guard let step = one.cli else { return true }
        switch step.state {
        case .done: return step.outcome == "done"
        case .waiting, .checking, .accepted, .deciding, .installing, .restartPending: return step.outcome == nil
        case .cancelled: return step.outcome == "cancelled_user" || step.outcome == "cancelled_stop"
        case .revoked: return step.outcome == "revoked"
        case .superseded: return step.outcome == "superseded"
        case .failed:
            return ["older_feed", "offline", "trust_refused", "manifest_invalid", "no_build", "prerequisite_failed",
                    "unwritable", "needs_newer_host", "stuck_recovery", "unknown_outcome", "terminal_owner"].contains(step.outcome ?? "")
        default: return false
        }
    }
}

#if os(macOS)
/// The engine's part of an update that nobody asked for, up to the moment before something is replaced. Only the Mac
/// app starts one, so there is none on Linux.
extension UpgradeIntentSelftest {
    /// Every part first shows that an automatic update gets to the last step here, and at the end that nothing was replaced.
    @MainActor func automaticExecutionChecks(_ log: HostCheckLog, _ part: Part) async throws {
        struct Down: Error {}
        let hour = 3600, clock = Clock()
        clock.now += 5 * hour
        var host = HostContractLab.hostedState()
        host.features.insert("unified_updates")
        host.parent = HostPeer.parent()
        HostContext.setForTesting(host)
        let m = ConversationManager()
        let fx = try Fixture(m, clock: clock)
        m.upgradeOwner = fx.owner
        let store = UpgradeIntentStore.live
        let generation = try store.startup(now: clock.now).epoch.generation
        let lasts = HostUpdates.permissionLasts
        HostUpdates.permissionLasts = .seconds(300)
        // Raised for good by the last step before a version is put in place, also when that then fails.
        let trust = ReleaseTrustStore.fileURL
        let prior = try? Data(contentsOf: trust)
        func lowerFloor() { if let prior { try? prior.write(to: trust) } else { try? FileManager.default.removeItem(at: trust) } }
        func floor() -> Int? { ReleaseTrustStore.floor(at: trust, for: ReleasePolicy.effective.trustDomain).sequence }
        // One that is really put in place restarts Briglia, and with it these checks. Only what is put back may get that far.
        UpgradeService.restartInterceptForTesting = {
            print("✖ automatic, engine: an update was put in place, and the checks end here")
            fflush(stdout)
            Foundation.exit(1)
        }
        defer {
            UpgradeService.restartInterceptForTesting = nil
            lowerFloor()
            HostUpdates.permissionLasts = lasts
            m.upgradeOwner = nil
            UpgradeCoordinator.runOverrideForTesting = nil
            ConversationManager.upgradeFetchForTesting = nil
            fx.finish()
            HostUpdates.shared.invalidate()
            HostContext.setForTesting(nil)
        }
        var fetches = 0
        func current() -> UpgradeIntent? { store.read(now: clock.now).value?.active }
        func word(_ one: UpgradeIntent) -> String? { store.read(now: clock.now).value?.find(one.id)?.cli?.publicOutcome }
        /// A quiet Mac with a version whose wait is over; the Mac app has just reported.
        func quiet() throws {
            fetches = 0
            ConversationManager.upgradeFetchForTesting = { fetches += 1; return Self.served(Self.manifest(wait: 4), clock.now) }
            m.upgradeEventForTesting = nil
            UpgradeCoordinator.runOverrideForTesting = nil
            HostUpdates.shared.record(.init(generation: generation, adoption_id: Self.testAdoptionID, launch: .current, updater: "ok", host_api_max: 1,
                                            app: .init(version: "1", sequence: 1, offer: nil, checked_at: 10, check: "ok"), steps: [], notices_acked: []), now: clock.now)
            let first = UpgradeObservation.verified(Self.served(Self.manifest(wait: 4), Self.instant), now: Self.instant, floor: nil)
            try store.transaction(now: clock.now) { files, _ in
                try files.write(UpgradeObservation.verified(Self.served(Self.manifest(wait: 4), clock.now), now: clock.now, floor: nil).seen(since: [first]), "check.json")
            }
            UpgradeWork.shared.changed()
            clock.now += 120
        }
        /// `word`: the Mac app has said since that it may begin.
        func start(automatic: Bool = true, word: Bool = true) throws -> UpgradeIntent {
            let seen = store.read(now: clock.now)
            guard let view = seen.value else {
                log.check("automatic, engine: the next one can be asked for", false, "the update store: \(seen)")
                throw ExitCode(1)
            }
            let token = HostUpdates.shared.view(generation: generation).selection(UpgradeObservation.current(view, now: clock.now)).token
            guard let made = try store.admit(now: clock.now, generation: generation, id: view.epoch.issue(now: clock.now),
                                             authority: automatic ? .app : .terminal, token: automatic ? token : nil, bindCurrent: false, automatic: automatic)
            else { throw ExitCode(1) }
            if automatic, word { HostUpdates.shared.permit(made.intent.id) }
            return made.intent
        }
        let folder = fx.executable.deletingLastPathComponent().path
        func putBack() -> Int? {
            guard case .value(let last) = UpgradeBarrier.readFile(UpgradeBarrier.Paths.live.putBack, as: UpgradeBarrier.PutBack.self) else { return nil }
            return last.sequence
        }

        // The other way round first: what is tested below really gets as far as the last step.
        try quiet()
        var reached = 0
        UpgradeCoordinator.runOverrideForTesting = { _, _, _ in reached += 1; return .publicationFailed(.busy) }
        let good = try start()
        try await m.executeUpgrade(good)
        log.check("automatic, engine: on a quiet Mac it gets to the last step", reached == 1 && fetches == 1 && current()?.id == good.id && current()?.cli?.state == .waiting)
        _ = try store.cancel(now: clock.now, generation: generation, id: good.id)
        if part != .engineLooks { m.discardUpgradeStaging() }  // the others begin without a download

        if part == .engineLooks {
            // The Mac app says no more that it may begin: somebody is back, it was switched off, or the app hangs.
            for when in ["before it looks", "while it looks", "at the very end"] {
                try quiet()
                var ran = 0, silent = when == "before it looks"
                func hush() { if silent { HostUpdates.shared.permit("another") } }
                ConversationManager.upgradeFetchForTesting = {
                    fetches += 1
                    silent = silent || when == "while it looks"
                    hush()
                    return Self.served(Self.manifest(wait: 4), clock.now)
                }
                UpgradeCoordinator.runOverrideForTesting = { _, settings, _ in
                    ran += 1
                    silent = true
                    hush()
                    return await settings.ready() ? .publicationFailed(.trust) : .publicationFailed(.busy)
                }
                let one = try start()
                hush()
                try await m.executeUpgrade(one)
                let waits = current()?.id == one.id && current()?.cli?.state == .waiting && fetches == (when == "before it looks" ? 0 : 1)
                    && ran == (when == "at the very end" ? 1 : 0)
                clock.now += UpgradeIntent.automaticStart + 1
                if let again = current() { try await m.executeUpgrade(again) }
                log.check("automatic, engine: without the Mac app's word \(when) it doesn't begin, and is over after 15 minutes",
                          waits && word(one) == "not_started" && current() == nil, "\(waits) \(word(one) ?? "?") \(fetches) \(ran)")
            }
            // Taken, but the Mac app hasn't said yet that it may begin.
            for back in [true, false] {
                try quiet()
                var ran = 0
                UpgradeCoordinator.runOverrideForTesting = { _, _, _ in ran += 1; return .publicationFailed(.busy) }
                let one = try start(word: false)
                for _ in 1...3 {
                    try await m.executeUpgrade(one)
                    clock.now += 60
                }
                let waits = current()?.id == one.id && current()?.cli?.state == .waiting && fetches == 0 && ran == 0
                if back { _ = try store.cancel(now: clock.now, generation: generation, id: one.id, automatic: true) } else { HostUpdates.shared.permit(one.id) }
                try await m.executeUpgrade(one)
                log.check(back ? "automatic, engine: taken, and somebody comes back before the first word: nothing of it begins"
                            : "automatic, engine: taken, it waits for the first word and then begins",
                          waits && (back ? word(one) == "taken_back" && current() == nil && fetches == 0 && ran == 0 : fetches == 1 && ran == 1),
                          "\(waits) \(word(one) ?? "?") \(fetches) \(ran)")
                if let left = current() { _ = try store.cancel(now: clock.now, generation: generation, id: left.id) }
            }
            // The Mac sleeps at the very last step, where it waits for its turn to store that it begins.
            for (what, meanwhile) in [("the word is too old", { HostUpdates.shared.permit("another") }), ("its 15 minutes are over", { clock.now += UpgradeIntent.automaticStart + 1 })] {
                var asleep: Thread?, slept = false, began = false
                UpgradeWork.shared.useClockForTesting {
                    if asleep == Thread.current { asleep = nil; slept = true; meanwhile() }
                    return Double(clock.now)
                }
                try quiet()
                UpgradeService.swapHookForTesting = { event, _ in
                    if event == "locked" { asleep = Thread.current }
                    if event == "installing" { began = true; chmod(folder, 0o500) }  // so that it wouldn't get far
                }
                let one = try start()
                try await m.executeUpgrade(one)
                chmod(folder, 0o700)
                UpgradeService.swapHookForTesting = nil
                UpgradeWork.shared.useClockForTesting { Double(clock.now) }
                log.check("automatic, engine: \(what) when it finally gets its turn: it doesn't begin",
                          slept && !began && fx.installed == fx.old && !m.admissionPaused, "\(slept) \(began) \(word(one) ?? "waits")")
                if let left = current() { _ = try store.cancel(now: clock.now, generation: generation, id: left.id) }
                m.discardUpgradeStaging()
                lowerFloor()
            }
            for busy in [false, true] {
                try quiet()
                ConversationManager.upgradeFetchForTesting = { fetches += 1; if busy { UpgradeWork.shared.changed() }; throw Down() }
                let one = try start()
                try await m.executeUpgrade(one)
                clock.now += 120
                if let again = current() { try await m.executeUpgrade(again) }
                log.check("automatic, engine: a lost connection ends it\(busy ? ", also when an assistant began to work meanwhile" : "")",
                          word(one) == "offline" && current() == nil && fetches == 1)
            }
            for busy in [false, true] {
                try quiet()
                UpgradeService.stageOverrideForTesting = { _ in if busy { UpgradeWork.shared.changed() }; throw Down() }
                let one = try start()
                try await m.executeUpgrade(one)
                UpgradeService.stageOverrideForTesting = { [staged = fx.staged] _ in staged }
                log.check("automatic, engine: so does a download that breaks off\(busy ? " while an assistant begins to work" : "")", word(one) == "offline" && current() == nil)
            }
            // It failed, and by then nothing of it might begin any more: its time ran out (the Mac slept), the Mac app is gone.
            for (name, meanwhile) in [("after its time", { clock.now += UpgradeIntent.automaticStart + 1 }), ("while the Mac app goes", { HostUpdates.shared.invalidate() })] {
                for (what, code) in [("a lost connection", "offline"), ("an older one", "superseded"), ("a download that breaks off", "offline")] {
                    try quiet()
                    ConversationManager.upgradeFetchForTesting = {
                        fetches += 1
                        if code == "superseded" { meanwhile(); return Self.served(Self.manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence, wait: 4), clock.now) }
                        if what == "a lost connection" { meanwhile(); throw Down() }
                        return Self.served(Self.manifest(wait: 4), clock.now)
                    }
                    if what.hasPrefix("a download") { UpgradeService.stageOverrideForTesting = { _ in meanwhile(); throw Down() } }
                    let one = try start()
                    try await m.executeUpgrade(one)
                    UpgradeService.stageOverrideForTesting = { [staged = fx.staged] _ in staged }
                    log.check("automatic, engine: \(what) \(name) counts as what it was", word(one) == code && current() == nil && m.upgradeStaging == nil, word(one) ?? "?")
                }
            }
            // The store is busy longer than a moment. Another process holds it; here another thread.
            try quiet()
            let holding = DispatchSemaphore(value: 0)
            ConversationManager.upgradeFetchForTesting = {
                fetches += 1
                DispatchQueue.global().async { try? store.withFiles { _ in holding.signal(); Thread.sleep(forTimeInterval: 6) } }
                holding.wait()
                throw Down()
            }
            let held = try start()
            try await m.executeUpgrade(held)
            log.check("automatic, engine: a failure is kept until it can be stored", word(held) == "offline" && current() == nil && fetches == 1, word(held) ?? "?")
            // What came back counts, whoever begins to work in that moment.
            for busy in [false, true] {
                for (name, manifest, code) in [("an older one", Self.manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence, wait: 4), "superseded"),
                                               ("another build", Self.manifest(artifact: "b", wait: 4), "superseded"),
                                               ("one for a newer Mac app", Self.manifest(wait: 4, minimum: 9), "needs_newer_host")] {
                    try quiet()
                    ConversationManager.upgradeFetchForTesting = { fetches += 1; if busy { UpgradeWork.shared.changed() }; return Self.served(manifest, clock.now) }
                    let one = try start()
                    try await m.executeUpgrade(one)
                    clock.now += 120
                    if let again = current() { try await m.executeUpgrade(again) }
                    log.check("automatic, engine: \(name) is offered by now\(busy ? " while an assistant begins to work" : ""): over after one look",
                              word(one) == code && current() == nil && fetches == 1, "\(word(one) ?? "?") \(fetches)")
                }
                try quiet()
                m.upgradeEventForTesting = { event in
                    guard event == "probe" else { return }
                    try? Data("damaged".utf8).write(to: fx.staged.bundle.appendingPathComponent("extra"))
                    if busy { UpgradeWork.shared.changed() }
                }
                var runs = 0
                UpgradeCoordinator.runOverrideForTesting = { _, _, _ in runs += 1; return .publicationFailed(.busy) }
                let damaged = try start()
                try await m.executeUpgrade(damaged)
                m.upgradeEventForTesting = nil
                try? FileManager.default.removeItem(at: fx.staged.bundle.appendingPathComponent("extra"))
                clock.now += 120
                if let again = current() { try await m.executeUpgrade(again) }
                log.check("automatic, engine: a download that fails its test\(busy ? " while an assistant begins to work" : "") isn't tested again",
                          word(damaged) == "manifest_invalid" && current() == nil && runs == 0 && m.upgradeStaging == nil)
            }
            for state in [UpgradeIntent.State.checking, .accepted] {
                try quiet()
                var one = try start()
                one.steps[0].state = state
                try store.withFiles { try $0.save(one) }
                try await m.executeUpgrade(one)
                log.check("automatic, engine: interrupted while \(state.rawValue), it isn't taken up again", word(one) == "not_started" && current() == nil && fetches == 0)
            }
            try quiet()
            let alone = try start()
            HostUpdates.shared.invalidate()
            try await m.executeUpgrade(alone)
            log.check("automatic, engine: without the Mac app it doesn't begin", word(alone) == "not_started" && current() == nil && fetches == 0)
        }
        if part == .engineClock {
            try quiet()
            // By the server's clock its 4 hours have an hour to go, however long the checks above took by this one.
            ConversationManager.upgradeFetchForTesting = { fetches += 1; return Self.served(Self.manifest(wait: 4), Self.instant + 3 * hour) }
            let jumped = try start()
            try await m.executeUpgrade(jumped)
            log.check("automatic, engine: a clock that jumped ahead is noticed before anything is downloaded",
                      word(jumped) == "not_started" && current() == nil && fetches == 1 && m.upgradeStaging == nil)

            try quiet()
            UpgradeCoordinator.runOverrideForTesting = { _, _, _ in .publicationFailed(.recovery) }
            let blocked = try start()
            try await m.executeUpgrade(blocked)
            log.check("automatic, engine: something else unfinished isn't told as put back", word(blocked) == "not_started" && current() == nil)
        }
        if part == .enginePutBack {
            try quiet()
            UpgradeService.swapHookForTesting = { event, _ in if event == "installing" { chmod(folder, 0o500) } }
            let unmoved = try start()
            try await m.executeUpgrade(unmoved)
            chmod(folder, 0o700)
            UpgradeService.swapHookForTesting = nil
            log.check("automatic, engine: when the first file can't be moved, nothing is told as put back",
                      word(unmoved) == "not_started" && UpgradeBarrier.current()?.untouched == true && current() == nil && fx.installed == fx.old && !m.admissionPaused, word(unmoved) ?? "?")
            log.check("automatic, engine: …and from then on this computer takes nothing older", floor() == 999, "\(floor() ?? -1)")
            lowerFloor()
            try quiet()
            let next = try? start()
            log.check("automatic, engine: …and it may try that version on another night", putBack() == nil && next != nil && current()?.id == next?.id)
            if let next { _ = try store.cancel(now: clock.now, generation: generation, id: next.id) }

            // Sound as a download, and doesn't start in its place.
            let bad = try Fixture.pair(fx.root.appendingPathComponent("fails"), sequence: 999, version: "9.9.21")
            try Data(String(contentsOf: bad.binary, encoding: .utf8)
                .replacingOccurrences(of: "bundle-check) ", with: "bundle-check) case \"$0\" in */install/*) exit 1 ;; esac; ").utf8).write(to: bad.binary)
            m.discardUpgradeStaging()
            UpgradeService.stageOverrideForTesting = { _ in bad }
            // Only the note can't be stored: a folder is in its place. Everything else can.
            let note = UpgradeBarrier.Paths.live.putBack
            for (when, hook, told) in [("before the first file is moved nothing is moved", "installing", "not_started"),
                                       ("while it is put back it is put back all the same", "binary-aside", "rolled_back")] {
                try quiet()
                UpgradeService.swapHookForTesting = { event, _ in
                    guard event == hook else { return }
                    try? FileManager.default.removeItem(at: note)
                    mkdir(note.path, 0o700)
                }
                let one = try start()
                try await m.executeUpgrade(one)
                UpgradeService.swapHookForTesting = nil
                let barrier = UpgradeBarrier.current()
                rmdir(note.path)
                log.check("automatic, engine: if it can't be noted \(when)",
                          word(one) == told && current() == nil && fx.installed == fx.old && barrier?.state == .cancelled && barrier?.untouched == (hook == "installing" ? true : nil)
                            && !FileManager.default.fileExists(atPath: UpgradeBarrier.Paths.live.journal.path) && !m.admissionPaused, "\(word(one) ?? "?") \(barrier?.state.rawValue ?? "no barrier") \(barrier?.reason ?? "")")
                lowerFloor()
            }

            // A person's update, the same way.
            try quiet()
            let theirs = try start(automatic: false)
            try await m.executeUpgrade(theirs)
            UpgradeService.stageOverrideForTesting = { [staged = fx.staged] _ in staged }
            log.check("a person's update that doesn't start is put back, and that is remembered",
                      putBack() == 999 && UpgradeBarrier.current()?.rolledBack == fx.old && UpgradeBarrier.current()?.untouched == nil && fx.installed == fx.old && !m.admissionPaused,
                      "\(putBack() ?? -1) \(UpgradeBarrier.current()?.state.rawValue ?? "no barrier") \(UpgradeBarrier.current()?.reason ?? "") \(current()?.cli?.state.rawValue ?? "over")")
            if let left = current() { _ = try store.cancel(now: clock.now, generation: generation, id: left.id) }
            try quiet()
            log.check("automatic, engine: nobody starts that version by itself again", refuses(.putBack) { _ = try start() } && current() == nil)
            let retried = try start(automatic: false)
            log.check("…and a person can", current()?.id == retried.id && retried.automatic == nil)
            // Theirs stops before the first file is moved this time. The barrier now tells of that one alone.
            UpgradeService.swapHookForTesting = { event, _ in if event == "installing" { chmod(folder, 0o500) } }
            try await m.executeUpgrade(retried)
            chmod(folder, 0o700)
            UpgradeService.swapHookForTesting = nil
            if let left = current() { _ = try store.cancel(now: clock.now, generation: generation, id: left.id) }
            try quiet()
            log.check("automatic, engine: …nor after another try of theirs that stopped before the first file",
                      UpgradeBarrier.current()?.untouched == true && putBack() == 999 && refuses(.putBack) { _ = try start() } && current() == nil)

            // Theirs is tried again by the engine: after 15 minutes, an hour and four hours. Then it is over.
            UpgradeBarrier.tookIn(999)
            try quiet()
            m.discardUpgradeStaging()
            UpgradeService.stageOverrideForTesting = { _ in bad }
            let stubborn = try start(automatic: false)
            var waits = [Int](), tries = 0
            while let again = current(), again.id == stubborn.id, tries < 6 {
                if let at = again.retryAt { waits.append(at - clock.now); clock.now = at + 120 }
                tries += 1
                try await m.executeUpgrade(again)
            }
            UpgradeService.stageOverrideForTesting = { [staged = fx.staged] _ in staged }
            log.check("a person's update that is put back each time is over after three more tries, and that is remembered",
                      tries == 4 && waits == [900, 3600, 14400] && current() == nil && word(stubborn) == "stuck_recovery" && putBack() == 999 && fx.installed == fx.old,
                      "\(tries) \(waits) \(word(stubborn) ?? "?") \(putBack() ?? -1)")
            try quiet()
            log.check("automatic, engine: …and nobody starts it by itself after that", refuses(.putBack) { _ = try start() } && current() == nil)

            // `briglia upgrade`, all the way. This program isn't the one in the Mac app then.
            let fm = FileManager.default, bundle = URL(fileURLWithPath: folder).appendingPathComponent(BundleCheck.bundleName)
            var settings = UpgradeCoordinator.Settings()
            settings.executable = fx.executable
            settings.solo = true
            settings.unleased = { [] }
            settings.progress = { _ in }
            /// `damaged`: in its place and recorded, a file of it goes before the update is closed. Then a person puts the previous version back.
            func install(_ pair: StagedUpgrade, damaged: Bool) async throws -> Bool {
                HostContext.setForTesting(nil)
                defer { HostContext.setForTesting(host) }
                let lock = try UpgradeCoordinator.acquire().get()
                defer { lock.release() }
                guard UpgradeCoordinator.settlePrevious(settings) == nil else { return false }
                let outcome = await UpgradeCoordinator.run(staged: pair, settings: settings, holding: lock) { _ in
                    if damaged { try? fm.removeItem(at: bundle.appendingPathComponent(String(pair.sequence))) }
                }
                lock.release()
                guard damaged else { if case .committed = outcome { return fx.installed == UpgradeBarrier.identity(binary: pair.binary, bundle: pair.bundle) }; return false }
                guard case .stuck = outcome, UpgradeCoordinator.recoverCommand(settings).ok, case .absent = UpgradeBarrier.journal() else { return false }
                return fx.installed == fx.old && UpgradeBarrier.current()?.rolledBack == fx.old
            }
            UpgradeBarrier.tookIn(999)
            lowerFloor()
            var unstored = false
            HostDir.beforeFinalLookForTesting = { name in
                // The note can't be stored: its new file goes right before it would take the old one's place.
                guard name == note.lastPathComponent, UpgradeBarrier.current()?.state == .stuck else { return }
                unstored = true
                let folder = note.deletingLastPathComponent()
                for left in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where left.hasPrefix(".\(name).tmp-") { unlink(folder.appendingPathComponent(left).path) }
            }
            defer { HostDir.beforeFinalLookForTesting = nil }
            let late = try await install(fx.staged, damaged: true)
            HostDir.beforeFinalLookForTesting = nil
            try quiet()
            log.check("automatic, engine: put back only after it had been recorded, and it can't be noted then: nobody starts it by itself",
                      late && unstored && refuses(.putBack) { _ = try start() } && current() == nil, "\(late) \(unstored) \(putBack() ?? -1)")
            let byHand = try start(automatic: false)
            log.check("…and a person still can", current()?.id == byHand.id)
            _ = try store.cancel(now: clock.now, generation: generation, id: byHand.id)

            // That one is still noted. Now an older version, which this computer still takes.
            let older = try Fixture.pair(fx.root.appendingPathComponent("older"), sequence: 998, version: "9.9.20")
            let undone = try await install(older, damaged: true)
            try quiet()
            log.check("automatic, engine: an older version is put back after a newer one was: nobody starts either by itself",
                      undone && refuses(.putBack) { _ = try start() } && UpgradeBarrier.automaticRefusal(998) == .putBack && current() == nil, "\(undone) \(putBack() ?? -1)")
            let taken = try await install(older, damaged: false)
            try quiet()
            log.check("automatic, engine: an older version is installed after a newer one was put back: nobody starts the newer one by itself",
                      taken && refuses(.putBack) { _ = try start() } && current() == nil, "\(taken) \(putBack() ?? -1)")
            try fm.removeItem(at: fx.executable)
            try fm.removeItem(at: bundle)
            _ = try Fixture.pair(URL(fileURLWithPath: folder), sequence: 138, version: "0.2.83")
            m.discardUpgradeStaging()
            UpgradeBarrier.tookIn(999)
            lowerFloor()
        }
        if part == .engineOthers {
            try quiet()
            let waiting = try start()
            guard case .success(let lock) = UpgradeCoordinator.acquire() else { throw ExitCode(1) }
            try await m.executeUpgrade(waiting)
            let still = current()?.id == waiting.id
            clock.now += UpgradeIntent.automaticStart + 1
            try await m.executeUpgrade(waiting)
            lock.release()
            log.check("automatic, engine: behind another update it waits 15 minutes and no longer", still && word(waiting) == "not_started" && current() == nil)

            try quiet()
            let gate = LifeGate()
            ConversationManager.upgradeFetchForTesting = { fetches += 1; await gate.wait(); return Self.served(Self.manifest(wait: 4), clock.now) }
            let replaced = try start()
            let work = Task { try await m.executeUpgrade(replaced) }
            let entered = await transportEventually(3) { gate.hasEntered }
            let own = try start(automatic: false)
            gate.release()
            try await work.value
            log.check("automatic, engine: a person who asks while it looks gets their own, and the first one stops",
                      entered && word(replaced) == "cancelled_user" && current()?.id == own.id && current()?.cli?.state == .waiting && current()?.automatic == nil && own.id != replaced.id)
            _ = try store.cancel(now: clock.now, generation: generation, id: own.id)
        }
        if part == .engineWithdrawn {
            // A person's update looks first, and the version the notices still know has been withdrawn since.
            func known() -> DomainRecord? { UpdateNoticeStore.snapshot().1?.domain(UpdateNoticeService.noticeDomain(.effective)) }
            defer { try? FileManager.default.removeItem(at: UpdateNoticeStore.Paths.live.state) }
            // `tried`: an update to it got to the last step here, so this computer takes nothing older any more.
            for (pending, tried) in [(true, false), (false, false), (true, true), (false, true)] {
                try quiet()
                if tried { _ = try ReleaseTrustStore.store(999, domain: ReleasePolicy.effective.trustDomain) }
                let day = Date(timeIntervalSince1970: Double(clock.now))
                try UpdateNoticeStore.transaction(.live, now: day) { _, s in
                    s.withDomain(UpdateNoticeService.noticeDomain(.effective), now: day) {
                        $0.lowerSince = nil
                        $0.observed = .init(sequence: 999, version: "9.9.21", contentId: String(repeating: "c", count: 64), manifestDigest: String(repeating: "m", count: 64),
                                            expires: day.addingTimeInterval(86400), firstSeenAt: day, lastConfirmedAt: day,
                                            security: .init(.absent), components: .none, hasBuild: true)
                    }
                    return (true, ())
                }
                let offered = known()?.lowerSince == nil && known()?.observed?.sequence == 999
                ConversationManager.upgradeFetchForTesting = { fetches += 1; return Self.served(Self.manifest(version: adaCLIVersion, sequence: adaCLIReleaseSequence), clock.now) }
                if pending { clock.now += 2 * hour }
                let asked = try start(automatic: false)
                if pending { m.resumeUpgradeIntent() } else { try await m.executeUpgrade(asked) }
                if tried {
                    // What is offered now can't be taken here. Theirs isn't over: it looks again, for a newer one.
                    let again = await transportEventually(5) { current()?.retryAt != nil }
                    log.check("…and where an update to it had got to the last step (\(pending ? "at its first look" : "just before the download")): no notice either, and theirs looks again in 15 minutes",
                              offered && again && asked.pending == pending && fetches == 1 && known()?.lowerSince != nil
                                && current()?.id == asked.id && current()?.retryAt == clock.now + 900 && m.upgradeStaging == nil,
                              "\(offered) \(again) \(asked.pending) \(fetches) \(known()?.lowerSince.map { "\($0)" } ?? "still recommended") \(current()?.retryAt.map { $0 - clock.now } ?? -1)")
                    _ = try store.cancel(now: clock.now, generation: generation, id: asked.id)
                    m.cancelPendingCheck()
                    lowerFloor()
                    continue
                }
                let over = await transportEventually(5) { current() == nil }
                log.check("an update a person asked for finds its version withdrawn \(pending ? "at its first look" : "just before the download"): no notice recommends it any more",
                          offered && over && asked.pending == pending && fetches == 1 && known()?.lowerSince != nil,
                          "\(offered) \(over) \(asked.pending) \(fetches) \(known()?.lowerSince.map { "\($0)" } ?? "still recommended") \(word(asked) ?? "?")")
                if let left = current() { _ = try store.cancel(now: clock.now, generation: generation, id: left.id) }
            }
        }
        log.check("automatic, engine: nothing was replaced by any of these", fx.installed == fx.old && !m.admissionPaused)
    }
}
#endif
