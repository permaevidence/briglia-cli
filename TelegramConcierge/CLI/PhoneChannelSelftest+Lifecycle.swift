import BrigliaLink
import Foundation
import NIOCore
import NIOPosix
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// Stage S7 (lifecycle, plan §11.5), host groups: the production host over
// real files in scratch directories and real relay connections on the
// loopback interface, a small store in the place of the inbound core.
//
// `host-exit`: what the host does before the process is replaced (the
// bounded relay drain, the stop, the sockets). `host-wipe`: the wipe for
// `/deleteuserdata` with a link that runs, a phone that returns after more
// than 30 days, what refuses a wipe. `host-filewipe`: the same on the files
// alone, with no link object (the experimental switch off). `host-life`:
// the offers' numbers across instances, "connected", a text inside the
// assistant.

extension PhoneChannelSelftest {
    private static let outboxFile = LinkFile.outbox.rawValue
    private static let pairingsFile = LinkFile.pairings.rawValue
    private static let receiptsFile = LinkFile.receipts.rawValue
    private static let longTick: Int64 = 3_600_000

    @MainActor
    private static func ticking(_ world: ChannelWorld, _ done: @escaping @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<80 {
            world.service.tickForTesting()
            await transportPause(0.05)
            if await done() { return true }
        }
        return false
    }

    private static func erasedCount(_ phone: TransportPhone) -> Int {
        phone.reports.reports.count { if case .erased = $0 { return true }; return false }
    }

    private static func unpairedCount(_ phone: TransportPhone) -> Int {
        phone.reports.reports.count { if case .unpaired = $0 { return true }; return false }
    }

    /// The wipe generation the pairings file holds (read as JSON: the
    /// check does not go through the link it checks).
    @MainActor
    private static func generationOnDisk(_ world: ChannelWorld) -> Int? {
        guard let data = world.fileBytes(pairingsFile), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["wipe"] as? NSNumber)?.intValue
    }

    // MARK: host-exit

    @MainActor
    static func hostExit(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await exitDrains(log, group)
        await exitBounded(log, group)
        await exitNoRelay(log, group)
        exitSockets(log)
    }

    /// A text the host kept in memory is in the log's file before the
    /// link stops, and the phone has it before the exec.
    ///
    /// The failed save makes the host recover its link from the files: the
    /// recovery ends the relay set and dials a new one, and asks every
    /// paired phone to open a new session (`finishRecovery` nudges). The
    /// phone opens it at once, or, when it was asked less than five seconds
    /// before (`PhoneLink.helloSpacingSeconds`), at its tick after them. A
    /// phone shows a numbered entry only in a reconciled session, and only
    /// a running assistant answers one. So the check waits until the phone
    /// has saved a newer session number than before the failed save, and
    /// that session is reconciled and nothing is being opened, before it
    /// asks for the exit: what `got` then measures is the hook (written,
    /// published, accepted), not whether the new connection or the phone's
    /// handshake happened to be done before the link stopped. (Without that
    /// wait LX1 failed once in the smoke run of the S7 gate chain on
    /// `eca7e495` and once in 42 runs of the group alone. The race is the
    /// stated limit of write-up 12.6, item 8.)
    @MainActor
    private static func exitDrains(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: longTick)
        guard await world.startPaired() else { log.check("LX1 the world started", false); await world.stop(); return }
        // The phone's saved session number (its app file): every session
        // it opens, by its own rule or because it was asked, raises it.
        func savedSession() -> Int64? {
            guard case .bytes(let bytes) = world.phones[0].store.disk.load(.app),
                  let json = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any] else { return nil }
            return (json["session"] as? NSNumber)?.int64Value
        }
        let sessionBefore = savedSession() ?? -1
        world.disk.failNextSaveForTesting(of: outboxFile, .before)
        try? await world.service.sendText(chatId: PhoneLinkService.chatId, text: "LX1 kept in memory when the restart was asked")
        let kept = world.service.snapshot().heldSends
        let unwritten = !world.outboxHolds("LX1 kept in memory when the restart was asked")
        let resettled = await transportEventually(15) {
            let phone = await world.phones[0].simulator.snapshot()
            return (savedSession() ?? -1) > sessionBefore && phone.reconciled && !phone.opening
        }
        await world.service.settleBeforeExit(drainSeconds: 3)
        let after = world.service.snapshot()
        let got = await transportEventually(5) { world.shown() == ["LX1 kept in memory when the restart was asked"] }
        let refused = world.service.post("LX1 after the exit hook")
        log.check("LX1 before the process is replaced: a text the host kept in memory is written into the outgoing log, a relay's acceptance is awaited, then the link is stopped (nothing acts after it, no relay set is left); the phone has the text before the exec",
                  kept == 1 && unwritten && resettled && after.heldSends == 0 && after.lostSends == 0 && !after.started && !after.hasSet
                    && after.exitDrained == true && got && refused == .refused(.stopped),
                  "kept \(kept) resettled \(resettled) held \(after.heldSends) lost \(after.lostSends) started \(after.started) set \(after.hasSet) drained \(after.exitDrained as Any) got \(got) refused \(refused)")
        await world.stop()
    }

    /// A relay that answers no publish: the wait ends at its bound, and
    /// the next process transmits what the log holds.
    @MainActor
    private static func exitBounded(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: longTick)
        // The bound must be the only way out of the wait within this check.
        // With the tests' timing a relay that answers no publish has the
        // publish given up after 1.5 s and its line dropped as silent; the
        // wait then ends because no relay is connected, at about the time a
        // bound that ran past its limit would (planted bug L2 went uncaught
        // that way in the S7 round-2 chain). Here the relay is given 30 s.
        var configuration = ChannelWorld.configuration(tick: longTick)
        configuration.timing.publishTimeout = .seconds(30)
        world.service = PhoneLinkService(
            disk: world.disk, keys: world.keys.store, loop: group.next(), clock: world.clock, configuration: configuration, carriers: world.store)
        guard await world.startPaired() else { log.check("LX2 the world started", false); await world.stop(); return }
        await world.servers[0].setFaults { $0.silentToPublishes = true }
        let posted = world.service.post("LX2 on its way when the restart was asked")
        let began = ProcessInfo.processInfo.systemUptime
        await world.service.settleBeforeExit(drainSeconds: 0.6)
        let took = ProcessInfo.processInfo.systemUptime - began
        let after = world.service.snapshot()
        let unseen = world.shown().isEmpty
        let inLog = world.outboxHolds("LX2 on its way when the restart was asked")
        await world.servers[0].setFaults { $0.silentToPublishes = false }
        await world.restart()
        let got = await transportEventually(8) { world.shown() == ["LX2 on its way when the restart was asked"] }
        log.check("LX2 the wait for a relay's acceptance is bounded: with a relay that answers no publish the hook returns at its bound, not drained, with the link stopped; the text is in the log's file and the next process transmits it",
                  posted == .taken && took >= 0.5 && took < 2.5 && after.exitDrained == false && !after.started && unseen && inLog && got,
                  "posted \(posted) took \(took) drained \(after.exitDrained as Any) started \(after.started) unseen \(unseen) got \(got)")
        await world.stop()
    }

    /// No relay connected: nothing is waited for.
    @MainActor
    private static func exitNoRelay(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: longTick)
        guard await world.startPaired() else { log.check("LX3 the world started", false); await world.stop(); return }
        await world.relaysDown()
        _ = await transportEventually(5) { (await world.service.relayStatus()?.up ?? 1) == 0 }
        let posted = world.service.post("LX3 written while no relay was connected")
        let began = ProcessInfo.processInfo.systemUptime
        await world.service.settleBeforeExit(drainSeconds: 3)
        let took = ProcessInfo.processInfo.systemUptime - began
        let after = world.service.snapshot()
        // A host that was never started, and one that was stopped: nothing to do.
        let idle = ChannelWorld(log, group)
        await idle.service.settleBeforeExit(drainSeconds: 3)
        log.check("LX3 with no relay connected the hook waits for nothing (nothing could be accepted in the time there is) and stops the link; the text is in the log's file. On a host that does not run the hook does nothing",
                  posted == .taken && took < 1.5 && after.exitDrained == false && !after.started && world.outboxHolds("LX3 written while no relay was connected")
                    && idle.service.snapshot().exitDrained == nil && idle.filesInDirectory().isEmpty,
                  "posted \(posted) took \(took) drained \(after.exitDrained as Any) idle \(idle.service.snapshot().exitDrained as Any)")
        await idle.stop()
        await world.relaysUp()
        await world.stop()
    }

    private static func closeOnExec(_ descriptor: Int32) -> Bool { fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0 }

    /// The sockets a relay connection may leave open are closed by the
    /// exec itself.
    private static func exitSockets(_ log: TransportLog) {
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        let internet = socket(AF_INET, stream, 0)
        let six = socket(AF_INET6, stream, 0)
        let local = socket(AF_UNIX, stream, 0)
        var pipes: [Int32] = [0, 0]
        _ = pipe(&pipes)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(internet, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        for descriptor in [internet, six, local, pipes[0], pipes[1]] { _ = fcntl(descriptor, F_SETFD, 0) }
        let before = [internet, six, local, pipes[0]].map(closeOnExec)
        let marked = PhoneLinkService.markInternetSocketsCloseOnExec()
        let after = [internet, six, local, pipes[0], pipes[1]].map(closeOnExec)
        let again = PhoneLinkService.markInternetSocketsCloseOnExec()
        let standard = [0, 1, 2].map { fcntl(Int32($0), F_GETFD) }
        log.check("LX4 before an exec every internet socket still open in the process is marked close-on-exec (a relay connection whose close has not finished does not live on in the next image), and nothing else is: a local socket, a pipe and the standard streams are left as they were; a second pass marks nothing",
                  internet >= 0 && six >= 0 && local >= 0 && bound == 0 && before == [false, false, false, false] && marked >= 2
                    && after == [true, true, false, false, false] && again == 0 && standard.allSatisfy { $0 >= 0 && $0 & FD_CLOEXEC == 0 },
                  "before \(before) marked \(marked) after \(after) again \(again) standard \(standard) bound \(bound)")
        for descriptor in [internet, six, local, pipes[0], pipes[1]] { close(descriptor) }
    }

    // MARK: host-wipe

    @MainActor
    static func hostWipe(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await wipePaired(log, group)
        await wipeAfterThirtyDays(log, group)
        await wipeRefusals(log, group)
        await wipeWithoutKey(log, group)
        await wipeThenPairing(log, group)
        await wipeAndPendingRemoval(log, group)
    }

    /// The wipe with a link that runs: what goes, what stays, what the
    /// phone does, and what a text of before becomes.
    @MainActor
    private static func wipePaired(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("LW1 the world started", false); await world.stop(); return }
        _ = try? await world.phones[0].simulator.say("LW1 typed before the wipe")
        _ = await transportEventually(6) { world.store.order.count == 1 }
        _ = world.service.post("LW1 a reply before the wipe")
        _ = await transportEventually(6) { world.shown() == ["LW1 a reply before the wipe"] }
        await transportPause(0.3)
        let key = world.keys.current.map { LinkHex.encode($0.secretBytes()) }
        let relaysBefore = world.fileBytes(PhoneLinkDisk.relaysFileName)
        let counterBefore = world.service.snapshot().devices.first?.counter ?? -1
        // An entry the phone never acknowledged (it is not listening).
        await world.phones[0].simulator.stop()
        _ = world.service.post("LW1 still in the log at the wipe")
        let inLog = world.outboxHolds("LW1 still in the log at the wipe")
        // An item the phone numbered before the wipe (made now, under the
        // generation of now), arriving after it.
        let stale = world.handMade(.chat("LW1 numbered under the old generation"), number: 2, id: "a1b2c3d4e5f60718")
        let outcome = world.service.wipeForUserData()
        let snapshot = world.service.snapshot()
        let cleared = !world.outboxHolds("LW1 still in the log at the wipe")
        if let stale, let set = world.service.currentSetForTesting() { world.service.deliverForTesting(.wrap(stale, relay: 0), from: set) }
        await transportPause(0.3)
        let refusedStale = world.store.order == ["LW1 typed before the wipe"] && (world.service.snapshot().counted["staleGeneration"] ?? 0) >= 1
        await world.phones[0].simulator.start()
        let erased = await transportEventually(8) { erasedCount(world.phones[0]) >= 1 }
        let acknowledged = await transportEventually(8) { world.service.snapshot().devices.first?.wipeAcknowledged == 1 }
        let end = world.service.snapshot()
        log.check("LW1 the wipe for /deleteuserdata with a link that runs: the generation is raised in the pairings file, the outgoing log's entries are gone, the pairing, the key, the relay list and the device's counter stay, an item the phone numbered before the wipe is refused as stale and reaches no store, and the phone erases its chat and confirms the generation when it is next heard",
                  inLog && outcome == .taken && snapshot.wipeGeneration == 1 && generationOnDisk(world) == 1 && cleared && stale != nil && refusedStale
                    && erased && acknowledged && end.devices.count == 1 && (end.devices.first?.counter ?? -1) >= counterBefore && end.userDataWipes == 1
                    && world.keys.current.map { LinkHex.encode($0.secretBytes()) } == key && world.fileBytes(PhoneLinkDisk.relaysFileName) == relaysBefore,
                  "inLog \(inLog) outcome \(outcome) generation \(snapshot.wipeGeneration)/\(generationOnDisk(world) as Any) cleared \(cleared) stale \(refusedStale) \(end.counted) erased \(erased) acked \(acknowledged) devices \(end.devices.count)")
        await world.stop()
    }

    /// Plan §14.1, row S7: "a phone returning after the 30-day limit still wipes".
    @MainActor
    private static func wipeAfterThirtyDays(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("LW2 the world started", false); await world.stop(); return }
        _ = world.service.post("LW2 shown before the phone went away")
        _ = await transportEventually(6) { world.shown() == ["LW2 shown before the phone went away"] }
        await transportPause(0.3)
        await world.phones[0].simulator.stop()
        let outcome = world.service.wipeForUserData()
        let erasedBefore = erasedCount(world.phones[0])
        // Thirty-one days later, with the assistant restarted in between.
        world.clock.advance(seconds: 31 * 24 * 3600)
        await world.restart()
        _ = await ticking(world) { world.service.snapshot().pause == nil }
        let still = world.service.snapshot()
        await world.phones[0].simulator.start()
        let erased = await transportEventually(12) { erasedCount(world.phones[0]) > erasedBefore }
        let acknowledged = await transportEventually(12) { world.service.snapshot().devices.first?.wipeAcknowledged == 1 }
        _ = world.service.post("LW2 written after the phone returned")
        let resumed = await transportEventually(12) { world.shown().last == "LW2 written after the phone returned" }
        log.check("LW2 a phone that returns more than 30 days after the wipe (the assistant restarted meanwhile) still learns of it: the wipe generation is kept with the pairing with no time limit, the phone erases its chat and confirms, and the pairing goes on in the new generation",
                  outcome == .taken && still.devices.count == 1 && still.wipeGeneration == 1 && still.devices.first?.wipeAcknowledged == 0 && erased && acknowledged
                    && resumed,
                  "outcome \(outcome) devices \(still.devices.count) generation \(still.wipeGeneration) acked before \(still.devices.first?.wipeAcknowledged as Any) erased \(erased) acked \(acknowledged) resumed \(resumed)")
        await world.stop()
    }

    /// What refuses a wipe, with nothing changed.
    @MainActor
    private static func wipeRefusals(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group, tick: longTick)
        guard await world.startPaired() else { log.check("LW3 the world started", false); await world.stop(); return }
        // A text of the phone is inside the assistant.
        world.store.held = true
        _ = try? await world.phones[0].simulator.say("LW3 inside the assistant at the wipe")
        let inside = await transportEventually(6) { world.service.snapshot().handing }
        let busy = world.service.wipeForUserData()
        let notQuiet = !world.service.isQuietForReplacement && world.service.isHandingOver
        world.store.release()
        let quiet = await transportEventually(6) { world.service.isQuietForReplacement && !world.service.isHandingOver }
        log.check("LW3 a wipe is refused while a text of a phone is inside the assistant (the host knows of it although the link may not), and nothing is changed; the host says so (not quiet, handing over) until the assistant has returned the text",
                  inside && busy == .refused(.link(.busy)) && notQuiet && quiet && generationOnDisk(world) == 0 && world.service.snapshot().wipeGeneration == 0,
                  "inside \(inside) busy \(busy) notQuiet \(notQuiet) quiet \(quiet) generation \(generationOnDisk(world) as Any)")
        // The files are not known.
        world.disk.failNextSaveForTesting(of: outboxFile, .before, thenUnreadable: true)
        _ = world.service.post("LW4 a save that fails and cannot be read back")
        let can = world.service.canWipeNow
        let unknown = world.service.wipeForUserData()
        world.disk.setUnreadableForTesting(outboxFile, false)
        _ = await ticking(world) { world.service.snapshot().pause == nil }
        let known = world.service.canWipeNow
        log.check("LW4 a wipe is refused while the link's files are not known (the generation could not be raised: unreadable state is not taken for empty), and nothing is changed; when they are known again it can be asked",
                  !can && unknown == .refused(.filesNotKnown) && known && generationOnDisk(world) == 0 && world.service.snapshot().userDataWipes == 0,
                  "can \(can) unknown \(unknown) known \(known) generation \(generationOnDisk(world) as Any)")
        // The save of the generation fails with the file as it was, and
        // after it replaced the file.
        world.disk.failNextSaveForTesting(of: pairingsFile, .before)
        let before = world.service.wipeForUserData()
        _ = await ticking(world) { world.service.snapshot().pause == nil }
        let unchanged = generationOnDisk(world) == 0 && world.service.snapshot().wipeGeneration == 0
        world.disk.failNextSaveForTesting(of: pairingsFile, .after)
        let after = world.service.wipeForUserData()
        _ = await ticking(world) { world.service.snapshot().pause == nil }
        log.check("LW5 the save of the generation reports a failure: with the file as it was the wipe is refused and nothing changed; after it replaced the file the wipe is said as taken, read back from the file (the caller deletes only after a generation that is on disk)",
                  before == .refused(.storage) && unchanged && after == .taken && generationOnDisk(world) == 1 && world.service.snapshot().wipeGeneration == 1,
                  "before \(before) unchanged \(unchanged) after \(after) generation \(generationOnDisk(world) as Any)")
        await world.stop()
    }

    /// No phone key: nothing to raise, nothing written.
    @MainActor
    private static func wipeWithoutKey(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        world.service.start()
        let saves = world.disk.activity.saves
        let outcome = world.service.wipeForUserData()
        let stopped = ChannelWorld(log, group)
        let never = stopped.service.wipeForUserData()
        log.check("LW6 with no phone key (nothing was ever paired, or a reset removed it) the wipe has nothing to raise: it is taken, nothing is written, no file appears and no relay is dialled. A host that does not run refuses",
                  outcome == .taken && world.service.snapshot().pause == .noKey && world.disk.activity.saves == saves && world.filesInDirectory().isEmpty
                    && !world.service.snapshot().hasSet && world.keys.current == nil && never == .refused(.stopped),
                  "outcome \(outcome) saves \(world.disk.activity.saves - saves) files \(world.filesInDirectory()) never \(never)")
        await stopped.stop()
        await world.stop()
    }

    /// Plan §29 row 31, pinned as it is: what a phone that pairs after a
    /// wipe is told.
    @MainActor
    private static func wipeThenPairing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let first = await world.device() else { log.check("LW7 the world started", false); await world.stop(); return }
        let removed = world.service.unpair(first)
        _ = await transportEventually(6) { unpairedCount(world.phones[0]) == 1 }
        let wiped = world.service.wipeForUserData()
        let paired = await world.pairPhone()
        let device = world.service.snapshot().devices.first
        log.check("LW7 (a stated limit, pinned: plan §29 row 31) a wipe while no phone is paired raises the generation all the same, and a phone that pairs afterwards starts at it: its pairing is recorded as having confirmed the new generation, so nothing tells it to erase a chat it kept from before the wipe. The app's rule covers it (a chat saved under a lower generation of the same assistant is erased by the app)",
                  removed == .taken && wiped == .taken && paired && world.service.snapshot().wipeGeneration == 1 && device?.wipeAcknowledged == 1
                    && world.service.snapshot().devices.count == 1,
                  "removed \(removed) wiped \(wiped) paired \(paired) generation \(world.service.snapshot().wipeGeneration) acked \(device?.wipeAcknowledged as Any)")
        await world.stop()
    }

    /// Finding F7, pinned as it is: a plain removal the phone has not
    /// heard yet stays plain across a wipe.
    @MainActor
    private static func wipeAndPendingRemoval(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let device = await world.device() else { log.check("LW8 the world started", false); await world.stop(); return }
        await world.phones[0].simulator.stop()
        let erasedBefore = erasedCount(world.phones[0])
        let removed = world.service.unpair(device)
        let wiped = world.service.wipeForUserData()
        await world.phones[0].simulator.start()
        let told = await transportEventually(12) { unpairedCount(world.phones[0]) >= 1 }
        await transportPause(0.5)
        log.check("LW8 (a stated limit, pinned) a phone that was removed with a plain Remove and had not heard it yet when the computer was wiped is told \"removed\", not \"erase\": it keeps its chat. The wipe does not turn a pending removal into Remove and erase",
                  removed == .taken && wiped == .taken && told && erasedCount(world.phones[0]) == erasedBefore && world.service.snapshot().erasuresOwed == 0,
                  "removed \(removed) wiped \(wiped) told \(told) erased \(erasedCount(world.phones[0]) - erasedBefore)")
        await world.stop()
    }

    // MARK: host-filewipe

    @MainActor
    static func hostFileWipe(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await fileWipePaired(log, group)
        await fileWipeNothing(log, group)
        await fileWipeUnreadable(log, group)
        await fileWipeFaults(log, group)
        await hostFileWipeNotKnown(log, group)
    }

    /// A paired state on disk and no link object: the wipe is file work.
    @MainActor
    private static func fileWipePaired(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("LF1 the world started", false); await world.stop(); return }
        _ = try? await world.phones[0].simulator.say("LF1 typed before the switch went off")
        _ = await transportEventually(6) { world.store.order.count == 1 }
        await transportPause(0.3)
        await world.phones[0].simulator.stop()
        _ = world.service.post("LF1 still in the log when the switch went off")
        await world.service.stop()
        // The experiment is off: nobody holds the files. (The function
        // is given the disk and nothing else: it has no key store to read.
        // That is by construction and is not checked here.)
        let accepted = await world.accepted()
        let relaysBefore = world.fileBytes(PhoneLinkDisk.relaysFileName)
        let result = PhoneLinkService.wipeFiles(disk: world.disk, now: world.clock.now())
        let fileWork = generationOnDisk(world) == 1 && !world.outboxHolds("LF1 still in the log when the switch went off")
            && world.fileBytes(PhoneLinkDisk.relaysFileName) == relaysBefore
        let dialled = await world.accepted() - accepted
        // The experiment is switched on again.
        await world.restart()
        _ = await ticking(world) { world.service.snapshot().pause == nil }
        let back = world.service.snapshot()
        await world.phones[0].simulator.start()
        let erased = await transportEventually(10) { erasedCount(world.phones[0]) >= 1 }
        let acknowledged = await transportEventually(10) { world.service.snapshot().devices.first?.wipeAcknowledged == 1 }
        log.check("LF1 /deleteuserdata with no phone link in the process (the experimental switch off): file work only. The generation is raised in the pairings file and the outgoing log's entries are gone; no relay is dialled, the relay list and the pairing stay. When the experiment is switched on again the link recovers at the raised generation and the phone erases its chat at its next session",
                  result == .taken(clean: true) && fileWork && dialled == 0 && back.wipeGeneration == 1 && back.devices.count == 1 && erased && acknowledged,
                  "result \(result) fileWork \(fileWork) dialled \(dialled) generation \(back.wipeGeneration) devices \(back.devices.count) erased \(erased) acked \(acknowledged)")
        await world.stop()
    }

    @MainActor
    private static func fileWipeNothing(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        let empty = PhoneLinkService.wipeFiles(disk: world.disk, now: world.clock.now())
        try? world.disk.saveRelays(["ws://127.0.0.1:9"])
        let saves = world.disk.activity.saves
        let relaysOnly = PhoneLinkService.wipeFiles(disk: world.disk, now: world.clock.now())
        log.check("LF2 with no file of a phone link on disk the file-only wipe does nothing: nothing is written and no file appears (every install that never used the phone app). A relay list alone is not a link's state",
                  empty == .nothing && relaysOnly == .nothing && world.disk.activity.saves == saves && world.filesInDirectory() == [PhoneLinkDisk.relaysFileName],
                  "empty \(empty) relaysOnly \(relaysOnly) saves \(world.disk.activity.saves - saves) files \(world.filesInDirectory())")
        await world.stop()
    }

    @MainActor
    private static func fileWipeUnreadable(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        let garbage = Data("{\"left\":\"by an earlier experiment\"}".utf8)
        try? garbage.write(to: world.directory.appendingPathComponent(pairingsFile))
        let notOurs = PhoneLinkService.wipeFiles(disk: world.disk, now: world.clock.now())
        let untouched = world.fileBytes(pairingsFile) == garbage
        let paired = ChannelWorld(log, group)
        guard await paired.startPaired() else { log.check("LF3 the world started", false); await world.stop(); await paired.stop(); return }
        await paired.service.stop()
        let bytes = paired.fileBytes(pairingsFile)
        paired.disk.setUnreadableForTesting(receiptsFile, true)
        let hidden = PhoneLinkService.wipeFiles(disk: paired.disk, now: paired.clock.now())
        paired.disk.setUnreadableForTesting(receiptsFile, false)
        log.check("LF3 a file of the phone link that cannot be read, or is not what this build wrote, refuses the file-only wipe and names the file; nothing is changed (unreadable state is not taken for empty)",
                  notOurs == .unreadable(pairingsFile) && untouched && hidden == .unreadable(receiptsFile) && paired.fileBytes(pairingsFile) == bytes
                    && generationOnDisk(paired) == 0,
                  "notOurs \(notOurs) untouched \(untouched) hidden \(hidden) generation \(generationOnDisk(paired) as Any)")
        await paired.stop()
        await world.stop()
    }

    /// Crash points of the file-only wipe: the commit is the generation
    /// in the pairings file.
    @MainActor
    private static func fileWipeFaults(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        func stoppedWorld(_ text: String) async -> ChannelWorld? {
            let world = ChannelWorld(log, group)
            guard await world.startPaired() else { await world.stop(); return nil }
            await world.phones[0].simulator.stop()
            _ = world.service.post(text)
            await world.service.stop()
            return world
        }
        guard let before = await stoppedWorld("LF4 in the log"), let after = await stoppedWorld("LF4 in the log"), let later = await stoppedWorld("LF4 in the log") else {
            log.check("LF4 the worlds started", false)
            return
        }
        before.disk.failNextSaveForTesting(of: pairingsFile, .before)
        let failed = PhoneLinkService.wipeFiles(disk: before.disk, now: before.clock.now())
        let unchanged = generationOnDisk(before) == 0 && before.outboxHolds("LF4 in the log")
        after.disk.failNextSaveForTesting(of: pairingsFile, .after)
        let replaced = PhoneLinkService.wipeFiles(disk: after.disk, now: after.clock.now())
        let committed = generationOnDisk(after) == 1 && !after.outboxHolds("LF4 in the log")
        // The generation is saved; the log cannot be cleared, twice.
        later.disk.failNextSaveForTesting(of: outboxFile, .before)
        later.disk.failNextSaveForTesting(of: outboxFile, .before)
        let partial = PhoneLinkService.wipeFiles(disk: later.disk, now: later.clock.now())
        let left = generationOnDisk(later) == 1 && later.outboxHolds("LF4 in the log")
        await later.restart()
        _ = await ticking(later) { later.service.snapshot().pause == nil }
        let finished = !later.outboxHolds("LF4 in the log") && later.service.snapshot().wipeGeneration == 1
        log.check("LF4 the file-only wipe's commit is the generation in the pairings file, read back: a save that fails with the file as it was is a failure with nothing changed; one that fails after it replaced the file is taken; when the generation is saved and the outgoing log cannot be cleared the wipe is taken and said as not clean, and the next recovery of the link clears the log",
                  failed == .failed && unchanged && replaced == .taken(clean: false) && committed && partial == .taken(clean: false) && left && finished,
                  "failed \(failed) unchanged \(unchanged) replaced \(replaced) committed \(committed) partial \(partial) left \(left) finished \(finished)")
        await before.stop()
        await after.stop()
        await later.stop()
    }

    // MARK: host-life

    @MainActor
    static func hostLife(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await lifeOfferNumbers(log, group)
        await lifeConnected(log, group)
        await lifeHanding(log, group)
    }

    /// The offers' numbers when a host replaces another.
    @MainActor
    private static func lifeOfferNumbers(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let one = ChannelWorld(log, group, tick: longTick)
        let other = ChannelWorld(log, group, tick: longTick)
        await one.startRelays()
        await other.startRelays()
        one.service.start()
        other.service.start()
        _ = one.service.pairingOffer(name: "Bree", defaultRelays: one.addresses)
        let first = one.service.snapshot().offerSerial
        _ = other.service.pairingOffer(name: "Bree", defaultRelays: other.addresses)
        let elsewhere = other.service.snapshot().offerSerial
        // The host is replaced under a surface that still shows the first code.
        await one.restart()
        _ = await ticking(one) { one.service.snapshot().pause == nil }
        let recovered = one.service.snapshot().offerSerial
        _ = one.service.pairingOffer(name: "Bree", defaultRelays: one.addresses)
        let second = one.service.snapshot().offerSerial
        one.service.cancelPairingOffer(serial: first)
        let stillOpen = one.service.snapshot().pairingOpen
        log.check("LO1 an offer's number is never handed out twice in a process: a host that replaces another (a restart over the same files, another assistant's host) goes on from the last number, so a surface that still shows a code of the replaced host does not find its number on a newer offer, and its Cancel does not end that offer",
                  first >= 1 && elsewhere > first && recovered == 0 && second > elsewhere && stillOpen,
                  "first \(first) elsewhere \(elsewhere) recovered \(recovered) second \(second) open \(stillOpen)")
        await one.stop()
        await other.stop()
    }

    /// "Connected": heard in the last two minutes of this run.
    @MainActor
    private static func lifeConnected(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired(), let device = await world.device() else { log.check("LO2 the world started", false); await world.stop(); return }
        let fresh = world.service.isConnected(device)
        await world.phones[0].simulator.stop()
        world.clock.advance(seconds: AssistantLink.presenceSeconds + 5)
        let away = world.service.isConnected(device)
        await world.phones[0].simulator.start()
        let back = await transportEventually(10) { world.service.isConnected(device) }
        await world.restart()
        _ = await ticking(world) { world.service.snapshot().pause == nil }
        let afterRestart = world.service.isConnected(device) && world.service.snapshot().heard.isEmpty
        _ = await transportEventually(10) { world.service.isConnected(device) }
        let removed = world.service.unpair(device)
        log.check("LO2 a paired phone counts as connected while it was heard in the last two minutes of this run: after its pairing, not after two minutes of silence, again when it speaks; a new process has heard nobody yet, and a phone that is removed is forgotten",
                  fresh && !away && back && !afterRestart && removed == .taken && !world.service.isConnected(device) && world.service.snapshot().heard.isEmpty,
                  "fresh \(fresh) away \(away) back \(back) afterRestart \(afterRestart) removed \(removed) heard \(world.service.snapshot().heard.count)")
        await world.stop()
    }

    /// "A text is inside the assistant": true exactly while it is.
    @MainActor
    private static func lifeHanding(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = ChannelWorld(log, group)
        guard await world.startPaired() else { log.check("LO3 the world started", false); await world.stop(); return }
        let idle = world.service.isHandingOver
        // The intake is closed (a restart is on its way): the text waits.
        world.store.phoneIntakeIsOpen = false
        _ = try? await world.phones[0].simulator.say("LO3 typed while a restart was on its way")
        let waits = await transportEventually(6) { world.service.snapshot().waiting == 1 }
        await transportPause(0.3)
        let closed = !world.service.isHandingOver && world.store.order.isEmpty && !world.service.isQuietForReplacement
        world.store.held = true
        world.store.phoneIntakeIsOpen = true
        let inside = await transportEventually(6) { world.service.isHandingOver }
        world.store.release()
        let done = await transportEventually(6) { !world.service.isHandingOver && world.store.order.count == 1 }
        // A sign-in address is inside the sign-in.
        world.store.signInHeld = true
        _ = try? await world.phones[0].simulator.say("signin:LO3")
        let signing = await transportEventually(6) { world.service.isHandingOver }
        world.store.release()
        let signed = await transportEventually(6) { !world.service.isHandingOver }
        log.check("LO3 \"a text of a phone is inside the assistant\" is true exactly while the inbound core or the sign-in has it: not while the text waits in the host with the intake closed (an update's pause is not held by a text that nothing is working on; a wipe is), true from the hand-over until the return",
                  !idle && waits && closed && inside && done && signing && signed,
                  "idle \(idle) waits \(waits) closed \(closed) inside \(inside) done \(done) signing \(signing) signed \(signed)")
        await world.stop()
    }
}
