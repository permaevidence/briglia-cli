import BrigliaLink
import Foundation
import NIOPosix

/// Another assistant reads the first one's list of phones before it answers
/// a phone. A lock held for a moment, or a setting saved just then, only
/// means "ask again": nothing for the phone is lost, and it is not told that
/// it was removed. A phone that was removed still gets nothing.
extension PhoneChannelSelftest {
    @MainActor
    static func phoneAccessMoments(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        await momentsWhileSending(log, group)
        await momentsWithTheFirstOff(log, group)
        await momentsInAnAIChange(log, group)
        do { try listWrittenForOthers(log) } catch { log.check("AM17 setup completed", false, "\(error)") }
        await preparedAgain(log)
    }

    /// The list of assistants is written for many reasons. An AI choice on
    /// its way ends only when it says something else about its assistant.
    private static func listWrittenForOthers(_ log: TransportLog) throws {
        typealias Document = AssistantRegistry.Document
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(rootPrefix + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AssistantRegistry.Paths(root: root, machineRoot: root.appendingPathComponent("machine"))
        func row(_ name: String, _ shown: String) -> AssistantRegistry.Record {
            .init(name: name, generation: name + "-1", state: "active", removingOp: nil, autostart: true,
                  displayName: shown, activeTx: [:], bot: .init(), inbox: .init())
        }
        func written(_ change: (inout Document) -> Void) throws -> String? {
            try AssistantRegistry.withLock(paths) { saved in
                var next = saved ?? Document(version: 1, records: [row(AssistantProfile.defaultName, "First"), row("desk", "Desk")])
                change(&next)
                saved = next
            }
            return try PhoneExtraPicker.Pin.roster("desk", paths: paths)
        }
        let none = try PhoneExtraPicker.Pin.roster("desk", paths: paths)
        let first = try written { _ in }
        let started = try written { $0.records[0].startRevision = 5 }
        let renamed = try written { $0.records[1].displayName = "Office" }
        log.check("AM17 a list written again for the first assistant leaves another one's AI choice alone, a new name ends it",
                  none == nil && first != nil && started == first && renamed != nil && renamed != first)
    }

    /// An AI choice is prepared again while a file is only in use, and once
    /// when the answer is a real no.
    @MainActor private static func preparedAgain(_ log: TransportLog) async {
        typealias Code = PickerService.Code
        func asked(_ answers: [Code], seconds: Double = 2) async -> (last: Code, times: Int) {
            var times = 0
            let last = await PhonePickerWrite.again(seconds: seconds, { () -> Code in
                times += 1
                return answers[min(times, answers.count) - 1]
            }, while: { $0 == .busy })
            return (last, times)
        }
        let passed = await asked([.busy, .busy, .applied])
        let refused = await asked([.stale, .applied])
        let stuck = await asked([.busy], seconds: 0.35)
        log.check("AM18 an AI choice is prepared again while a file is in use, for a moment, and only once after a real no",
                  passed == (.applied, 3) && refused == (.stale, 1) && stuck.last == .busy && (2...6).contains(stuck.times),
                  "\(passed) \(refused) \(stuck)")
    }

    private static func times(_ text: String, on phone: TransportPhone) -> Int {
        phone.reports.shown.filter { $0.text == text }.count
    }

    @MainActor private static func isNew(_ world: ChannelWorld) -> Bool {
        let left = world.service.snapshot()
        return world.keys.current == nil && left.pause == .noKey && left.devices.isEmpty
    }

    /// A phone paired after a reset: its key, if it is still the only one
    /// after a restart that resets nothing.
    @MainActor private static func pairedAgain(_ world: ChannelWorld) async -> LinkPublicKey? {
        guard await world.pairPhone(), let phone = world.service.pairedPhones()?.first?.key else { return nil }
        await world.restart()
        return world.service.pairedPhones()?.map(\.key) == [phone] && world.service.snapshot().resets == 0 ? phone : nil
    }

    // MARK: An answer, a tick, a question

    @MainActor
    private static func momentsWhileSending(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group, storeLock: true)
        do {
            let a = try await world.start()
            let extra = world.extra
            guard let offer = world.issue(a), world.publish(offer, a), let settings = world.publisher.storeLock
            else { throw PhonePrivateFile.Unknown() }
            let phone = try await world.redeem(offer)
            func send(_ text: String) async throws {
                try await extra.service.sendText(chatId: PhoneLinkService.chatId, text: text)
            }

            for (name, file) in [("list of assistants", world.paths.lock), ("list of phones", world.publisher.lockURL)] {
                let answer = "answer, \(name)", question = "question, \(name)"
                let before = extra.service.snapshot()
                let lock = try PhonePrivateFile.lock(file, exclusive: true)
                try await send(answer)
                _ = try await phone.simulator.say(question)
                let arrived = await transportEventually { await extra.relayTook(question, from: phone) }
                extra.service.tickForTesting()
                await transportPause(0.3)
                let during = extra.service.snapshot()
                let kept = during.heldSends == 1 && !extra.outboxHolds(answer) && arrived && extra.store.saveCalls[question] == nil
                let connected = during.hasSet && during.setsMade == before.setsMade && during.idleUnplugs == before.idleUnplugs
                let dropped = during.refusedSends + during.lostSends + during.outdatedSends
                    - before.refusedSends - before.lostSends - before.outdatedSends
                lock.release()
                extra.service.tickForTesting()
                extra.resendDue()
                let delivered = await transportEventually {
                    times(answer, on: phone) > 0 && extra.store.saveCalls[question] != nil
                }
                await transportPause(0.3)
                log.check("AM1 \(name) busy: the answer waits and arrives once, the question is taken once, the connection stays",
                          kept && connected && dropped == 0 && delivered && times(answer, on: phone) == 1 &&
                          extra.store.saveCalls[question] == 1 && extra.service.snapshot().heldSends == 0)
            }

            let store = try PhonePrivateFile.lock(settings, exclusive: true)
            try await send("answer, settings")
            let atOnce = await transportEventually { times("answer, settings", on: phone) == 1 }
            store.release()
            log.check("AM1 settings of the first assistant busy: another assistant's answer needs no look at them and goes out at once",
                      atOnce && extra.service.snapshot().heldSends == 0)

            extra.store.holdInquiry = true
            try await phone.simulator.request(ControlMessage(.stateGet, [.init("id", .string("moment")),
                                                                         .init("sections", .array([.string("status")]))]))
            let asked = await transportEventually { extra.store.inquiry?.requestID == "moment" }
            guard asked, let request = extra.store.inquiry else { throw PhonePrivateFile.Unknown() }
            let lock = try PhonePrivateFile.lock(world.publisher.lockURL, exclusive: true)
            extra.service.tickForTesting()
            lock.release()
            extra.service.tickForTesting()
            log.check("AM2 a request of the phone that runs meanwhile is not ended", request.validity.isValid)
            world.ownSaves.saveDuringNextLook()
            let saving = request.validity.isValid
            log.check("AM12 nor is it when this assistant saves its own settings in the middle of a look",
                      !saving && world.ownSaves.count == 1 && request.validity.isValid)
            let read = await readingWhileSaved(extra.directory.appendingPathComponent("saved-often"))
            log.check("AM13 a file that is saved while it is read is in use, not unreadable", read.good > 0 && read.refused == 0, "\(read)")
            extra.store.holdInquiry = false
            extra.store.release()

            try await momentsBeforeAnAnswer(log, world, a, phone)

            // A failed save would end the link and every question with it.
            func stays(_ side: ChannelWorld, _ text: String) async throws -> Bool {
                let before = side.service.snapshot()
                try await side.service.sendText(chatId: PhoneLinkService.chatId, text: text)
                let after = side.service.snapshot()
                return after.pause == nil && after.recoveries == before.recoveries && after.setsMade == before.setsMade
                    && after.heldSends == 0 && side.outboxHolds(text)
            }
            heldElsewhere { wait in
                UpgradeAuthority.publication.lock()
                wait()
                UpgradeAuthority.publication.unlock()
            }
            let decided = try await stays(extra, "saved during another decision")
            let phones = world.publisher.lockURL
            heldElsewhere { wait in
                let reader = try? PhonePrivateFile.lock(phones)
                wait()
                reader?.release()
            }
            let listed = try await stays(world.main, "saved while another assistant reads")
            func canPair() -> Bool {
                guard case .success = world.main.service.pairingOffer(relays: world.main.addresses, name: "First") else { return false }
                world.main.service.cancelPairingOffer()
                return true
            }
            heldElsewhere { wait in
                let reader = try? PhonePrivateFile.lock(phones)
                wait()
                reader?.release()
            }
            let offered = canPair()
            log.check("AM14 a save that meets a lock in use for a moment waits for it, and the connection to the phones stays",
                      decided && listed && offered, "own \(decided) list of phones \(listed) pairing \(offered)")

            // Another assistant hangs in the middle of a look: it keeps both
            // locks until somebody ends it.
            guard let mainPhone = world.main.phones.first else { throw PhonePrivateFile.Unknown() }
            guard case .success = world.main.service.pairingOffer(relays: world.main.addresses, name: "First") else {
                throw PhonePrivateFile.Unknown()
            }
            let hanging = [try PhonePrivateFile.lock(world.paths.lock), try PhonePrivateFile.lock(phones)]
            // Its time is up meanwhile.
            let recoveries = world.main.service.snapshot().recoveries
            world.main.service.cancelPairingOffer()
            world.main.service.tickForTesting()
            var kept = world.main.service.snapshot().pause == nil && world.main.service.snapshot().recoveries == recoveries
            var arrived = true
            for text in ["first text while it hangs", "second text while it hangs"] {
                let stayed = try await stays(world.main, text)
                let came = await transportEventually { times(text, on: mainPhone) == 1 }
                world.main.service.tickForTesting()
                kept = kept && stayed
                arrived = arrived && came
            }
            log.check("AM15 while another assistant hangs in a look at the list, the first one stays connected, also when a pairing code ends, and its answers arrive",
                      kept && arrived, "connected \(kept) arrived \(arrived)")
            let paired = canPair()
            world.main.service.tickForTesting()
            let unpaired = world.main.service.unpair(a.mainPhone) == .taken
            world.main.service.tickForTesting()
            let back = await transportEventually {
                let now = world.main.service.snapshot()
                return now.pause == nil && now.relaysUp > 0
            }
            let after = "text after a pairing that was refused"
            try await world.main.service.sendText(chatId: PhoneLinkService.chatId, text: after)
            let delivered = await transportEventually { times(after, on: mainPhone) == 1 }
            hanging.forEach { $0.release() }
            log.check("AM16 who is paired doesn't change under that look, and the first assistant is back at once",
                      !paired && !unpaired && back && delivered && canPair(),
                      "paired \(paired) removed \(unpaired) back \(back) arrived \(delivered)")

            // One phone of the whole computer and one of this assistant alone.
            guard await extra.pairPhone(), let own = await extra.device(1) else { throw PhonePrivateFile.Unknown() }
            let other = extra.phones[1]
            func whileBusy(_ text: String) async throws -> Bool {
                let lock = try PhonePrivateFile.lock(world.publisher.lockURL, exclusive: true)
                defer { lock.release() }
                try await send(text)
                return await transportEventually { times(text, on: other) == 1 } && times(text, on: phone) == 0
                    && extra.service.snapshot().heldSends == 1
            }
            let both = "for both phones"
            let first = try await whileBusy(both)
            extra.service.tickForTesting()
            let second = await transportEventually { times(both, on: phone) == 1 }
            await transportPause(0.3)
            log.check("AM3 a phone that needs no check gets the answer at once, the other one after, both once",
                      first && second && times(both, on: other) == 1 && times(both, on: phone) == 1)

            let late = "kept for a phone that is removed"
            let waits = try await whileBusy(late)
            let removed = world.main.service.unpair(a.mainPhone)
            extra.service.tickForTesting()
            await transportPause(0.6)
            log.check("AM4 a phone removed meanwhile never gets what was kept for it",
                      waits && removed == .taken && times(late, on: phone) == 0 && times(late, on: other) == 1 &&
                      extra.service.snapshot().heldSends == 0 && extra.service.pairedPhones()?.map(\.key) == [own])
        } catch { log.check("AM1 setup and transitions completed", false) }
        await world.stop()
    }

    /// Another thread has something for a tenth of a second.
    private static func heldElsewhere(_ hold: @escaping @Sendable (_ wait: () -> Void) -> Void) {
        let taken = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            hold {
                taken.signal()
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        taken.wait()
    }

    private static func readingWhileSaved(_ file: URL) async -> (good: Int, refused: Int) {
        let saving = TransportFlag()
        async let saved: Void = Task.detached {
            defer { saving.turnOff() }
            for round in 0..<200 { try? PhonePrivateFile.write(Data(repeating: 1, count: round % 2 == 0 ? 100 : 50_000), file) }
        }.value
        let read = await Task.detached { () -> (good: Int, refused: Int) in
            var good = 0, refused = 0
            while saving.isOn {
                do { if try PhonePrivateFile.read(file) != nil { good += 1 } }
                catch let error as PhonePrivateFile.Unknown where error.busy {}
                catch { refused += 1 }
            }
            return (good, refused)
        }.value
        await saved
        return read
    }

    // MARK: The first assistant is off

    @MainActor
    private static func momentsWithTheFirstOff(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        do {
            let a = try await world.start()
            let main = world.main, extra = world.extra
            guard let offer = world.issue(a), world.publish(offer, a) else { throw PhonePrivateFile.Unknown() }
            let phone = try await world.redeem(offer)
            await main.service.stop()
            world.saves.add()
            let open = extra.service.pairedPhones()?.map(\.key) == [a.device]
            await extra.restart()
            try await world.reconnect(phone)
            let question = "asked while the first one is off", answer = "answered while the first one is off"
            _ = try await phone.simulator.say(question)
            let heard = await transportEventually { extra.store.saveCalls[question] == 1 }
            try await extra.service.sendText(chatId: PhoneLinkService.chatId, text: answer)
            let shown = await transportEventually { times(answer, on: phone) == 1 }
            log.check("AM5 a setting saved while the first assistant is off cuts no phone off", open && heard && shown)

            guard let key = main.keys.current else { throw PhonePrivateFile.Unknown() }
            main.keys.put(world.reserved)
            let refused = extra.service.pairedPhones()?.isEmpty == true
            main.keys.put(key)
            let back = extra.service.pairedPhones()?.map(\.key) == [a.device]
            await main.restart()
            let renewed = try world.publisher.record()?.stamp == world.publisher.identity.stamp()
            log.check("AM6 a list of another phone key stays refused, and the first assistant renews its own at its start",
                      refused && back && renewed && extra.service.pairedPhones()?.map(\.key) == [a.device])

            let pairing = extra.service.pairedPhones()?.first?.pairingGeneration ?? -1
            await main.service.stop()
            guard PhoneLinkEpoch.writeFresh(directory: main.directory) == .written else { throw PhonePrivateFile.Unknown() }
            extra.service.tickForTesting()
            let shut = world.holdsBack(a, pairing: pairing)
            let late = "asked after a reset that was cut off"
            _ = try? await phone.simulator.say(late)
            // The key can't be read at the very start: the reset is not forgotten.
            main.keys.setUnreadable(true)
            await main.restart()
            main.keys.setUnreadable(false)
            main.service.tickForTesting()
            let finished = isNew(main) && main.service.snapshot().resets == 1
            extra.service.tickForTesting()
            let followed = isNew(extra)
            await transportPause(0.6)
            let unheard = extra.store.saveCalls[late] == nil
            let next = await pairedAgain(main)
            log.check("AM7 a reset that was cut off is finished once at the next start, for every assistant",
                      shut && finished && followed && unheard && next != nil && next != a.mainPhone,
                      "shut \(shut), finished \(finished), followed \(followed), unheard \(unheard), " +
                      "stayed \(next != nil), another phone \(next != a.mainPhone)")

            await main.service.stop()
            guard PhoneLinkEpoch.writeFresh(directory: main.directory) == .written else { throw PhonePrivateFile.Unknown() }
            for name in [LinkFile.pairings.rawValue, LinkFile.receipts.rawValue, LinkFile.outbox.rawValue, PhoneLinkDisk.relaysFileName] {
                try main.disk.remove(name)
            }
            await main.restart()
            let again = isNew(main) && main.service.snapshot().resets == 1
            let last = await pairedAgain(main)
            log.check("AM7 the same when only the phone key was left",
                      again && last != nil && last != next, "finished \(again), stayed \(last != nil), another phone \(last != next)")
        } catch { log.check("AM5 setup and transitions completed", false) }
        await world.stop()

        let away = MembershipWorld(log, group)
        do {
            _ = try await away.start()
            let extra = away.extra, folder = extra.directory
            guard await extra.pairPhone() else { throw PhonePrivateFile.Unknown() }
            await extra.service.stop()
            // As an older version leaves it.
            try FileManager.default.removeItem(at: folder.appendingPathComponent(PhoneExtraMembership.resetName))
            away.publisher.remindOthers { _ in folder }
            guard PhoneLinkEpoch.writeFresh(directory: away.main.directory) == .written else { throw PhonePrivateFile.Unknown() }
            let reset = away.main.service.reset()
            await extra.restart()
            log.check("AM8 an assistant that was off since an older version follows a reset at its start",
                      reset == .taken && isNew(extra))
        } catch { log.check("AM8 setup and transitions completed", false) }
        await away.stop()
    }

    // MARK: The answer to a change

    /// A change is over, and the phone is looked up once more before it is
    /// told. While that can't be done, the answer waits.
    @MainActor
    private static func momentsBeforeAnAnswer(_ log: TransportLog, _ world: MembershipWorld, _ association: LinkAssociation,
                                              _ phone: TransportPhone) async throws {
        let extra = world.extra
        guard let device = extra.service.pairedPhones()?.first(where: { $0.association == association })
        else { throw PhonePrivateFile.Unknown() }
        /// Whether the phone is told how the change ended, and how often it
        /// was made. `over` runs when it is.
        func told(_ id: String, _ over: @escaping @MainActor () throws -> Void) async throws -> (answer: Bool, made: Int) {
            let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                       selection: PickerSelection(provider: "openai", model: "test", effort: .high))
            let operation = try AssistantOperation(operationID: id, computer: association.computer, target: association.target,
                                                   revision: nil, action: .pick(choice))
            let made = extra.store.operations
            extra.store.operationHandler = { (request: PhoneOperationRequest) throws -> PhoneOperationReceipt in
                try over()
                return try request.unavailable()
            }
            defer { extra.store.operationHandler = nil }
            try await phone.simulator.request(operation.request(id: id, pairing: device.pairingGeneration))
            let answer = await transportEventually(10) {
                phone.reports.reports.contains { report in
                    guard case .outcome(let item, let state, _, let code, _) = report else { return false }
                    return item == id && state == "result" && code == "unavailable"
                }
            }
            return (answer: answer, made: extra.store.operations - made)
        }

        let before = extra.service.snapshot()
        let long = try await told("long") {
            let writing = try PhonePrivateFile.lock(world.paths.lock, exclusive: true)
            Task { @MainActor in
                await transportPause(2.6)
                extra.service.tickForTesting()
                writing.release()
            }
        }
        extra.service.tickForTesting()
        let after = extra.service.snapshot()
        log.check("AM20 the list of assistants is in use for longer than two seconds when a change is over: the phone is told once it is free, and the connection stays",
                  long.answer && long.made == 1 && after.recoveries == before.recoveries && after.setsMade == before.setsMade,
                  "\(long) recoveries \(after.recoveries - before.recoveries)")

        // The phone is on the list, and right after that this assistant
        // saves its own settings.
        let saved = world.ownSaves.count
        let between = try await told("between") { world.ownSaves.saveDuringNextLook(after: 1) }
        log.check("AM21 the same when only the second part of that look meets a file in use",
                  between.answer && between.made == 1 && world.ownSaves.count == saved + 1, "\(between) saves \(world.ownSaves.count - saved)")
    }

    // MARK: An AI change

    @MainActor
    private static func momentsInAnAIChange(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let world = MembershipWorld(log, group)
        do {
            let a = try await world.start()
            let main = world.main, extra = world.extra
            guard let offer = world.issue(a) else { throw PhonePrivateFile.Unknown() }
            try world.submit(offer, signer: world.reserved)
            try PhonePrivateFile.write(Data(), main.directory.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent))
            guard let device = extra.service.pairedPhones()?.first else { throw PhonePrivateFile.Unknown() }
            let wipe = extra.service.snapshot().wipeGeneration
            let caller = PhoneRequestContext(device: device.key, requestID: "moment", pairingGeneration: device.pairingGeneration,
                                             wipeGeneration: wipe, validity: PhoneRequestValidity())
            let owner = try PhonePickerOwner.fixture(
                source: extra.service, input: .discovery(AssistantDiscovery.pickerRequest(id: caller.requestID), caller),
                main: world.publisher, extra: extra.configured().extraMembership, generation: world.generation)
            func refusal() -> PickerService.Code? {
                do { try owner.service.checkGrant(owner.access); return nil } catch { return (error as? PickerService.Refusal)?.code }
            }
            // What a choice that waits is asked before it is applied.
            func listed() -> UpgradeAuthority.Validity {
                UpgradeAuthority.listed(a, for: a.target.key ?? a.computer, by: extra.configured().extraMembership)
            }
            var busy = true, free = refusal() == nil, waits = listed() == .valid
            for file in [world.paths.lock, world.publisher.lockURL] {
                let lock = try PhonePrivateFile.lock(file, exclusive: true)
                if refusal() != .busy { busy = false }
                if listed() != .unknown { waits = false }
                lock.release()
                if refusal() != nil { free = false }
                if listed() != .valid { waits = false }
            }
            if whileHeldElsewhere(UpgradeAuthority.publication, { refusal() }) != .busy { busy = false }
            world.saves.add()
            if refusal() != nil { free = false }
            try requestInUse(log, world, device, wipe: wipe)
            let stored = Array(try Data(contentsOf: extra.directory.appendingPathComponent(LinkFile.pairings.rawValue)))
            let removed = main.service.unpair(a.mainPhone)
            log.check("AM9 an AI change is busy while a file is, goes on after it, and is revoked only when the phone was removed",
                      busy && free && removed == .taken && refusal() == .revoked)
            log.check("AM11 a phone known through the first assistant is paired while that one's list has it, and not known while it can't be read",
                      try waits && listed() == .revoked && AssistantLink.storedDelegations(stored).map(\.association) == [a]
                        && AssistantLink.storedPairings(stored).devices.isEmpty)
            try await waitingAIChange(log, target: a.target, computer: a.computer, device: device, wipe: wipe)
        } catch { log.check("AM9 setup and transitions completed", false) }
        await world.stop()
    }

    /// What a request may do is looked up in files too. While one of them is
    /// in use that is no answer, and a request that is over is a no.
    @MainActor
    private static func requestInUse(_ log: TransportLog, _ world: MembershipWorld, _ device: LinkDevice, wipe: Int64) throws {
        let inUse = SIRound1Box()
        let look: @Sendable () throws -> Bool = {
            if inUse.value { throw PhonePrivateFile.Unknown(busy: true) }
            return true
        }
        let validity = PhoneRequestValidity(permission: PhonePermission(handoff: { commit in
            guard (try? look()) == true else { return false }
            commit()
            return true
        }, look: look))
        let caller = PhoneRequestContext(device: device.key, requestID: "in-use", pairingGeneration: device.pairingGeneration,
                                         wipeGeneration: wipe, validity: validity)
        let owner = try PhonePickerOwner.fixture(
            source: world.extra.service, input: .discovery(AssistantDiscovery.pickerRequest(id: caller.requestID), caller),
            main: world.publisher, extra: world.extra.configured().extraMembership, generation: world.generation)
        let free = owner.isFinal(.stale)
        inUse.value = true
        let held = owner.isFinal(.stale)
        inUse.value = false
        validity.revoke()
        let over = owner.isFinal(.stale)
        log.check("AM19 an AI change whose request can't be looked up while a file is in use is no refusal, one whose request is over is",
                  !free && !held && over, "free \(free) in use \(held) over \(over)")
    }

    /// The choice of a phone waits for the assistant to be free. This process
    /// has no phone key of its own, so that phone is no longer paired.
    @MainActor
    private static func waitingAIChange(_ log: TransportLog, target: AssistantIdentity, computer: LinkPublicKey,
                                        device: LinkDevice, wipe: Int64) async throws {
        guard let key = target.key else { throw PhonePrivateFile.Unknown() }
        let choice = try AssistantOperation.Choice(basis: String(repeating: "a", count: 64),
                                                   selection: PickerSelection(provider: "openai", model: "test", effort: .high))
        let operation = try AssistantOperation(operationID: "waiting", computer: computer, target: target, revision: nil,
                                               action: .pick(choice))
        let proof = try JSONDecoder().decode(PhonePickerOwner.Proof.self,
                                             from: JSONEncoder().encode(["digest": String(repeating: "c", count: 64)]))
        let binding = PhonePickerBinding(proof: proof, installation: String(repeating: "d", count: 64))
        let intent = PickerIntent(operation, authority: .phone(device, link: key.hex, epoch: PhoneLinkEpoch.none, wipe: wipe),
                                  phone: binding)
        let journal = try PhonePickerReservation(intent)
        let ticket = UUID().uuidString
        var change = PreparedChange(id: journal.id, origin: "picker_v2", label: "AI selection", epoch: 0)
        change.routePickerProvider = "openai"
        change.acceptPending = true
        change.routeDigest = "route"
        change.storeDigest = "store"
        change.pickerIntent = intent
        change.requestDigest = intent.digest
        change.version = .phonePicker
        var waiting = SettingsPendingStore.Document()
        waiting.callerRequests = [.init(id: journal.id, digest: intent.digest, phonePicker: binding, state: "in_flight", at: Date())]
        try journal.stage(in: &waiting, ticket: ticket)
        waiting.picker = PickerReceipt(id: journal.id, body: intent.body)
        waiting.slots["ai"] = .init(staged: .init(ticket: ticket, change: change, stagedAt: Date()))

        let phoneKey = KeychainHelper.phoneLinkKeyKey
        let before = try SettingsPendingStore.read(), saved = KeychainHelper.load(key: phoneKey)
        defer {
            _ = try? SettingsPendingStore.update { $0 = before }
            try? KeychainHelper.saveBatch([phoneKey: saved])
        }
        let staged = waiting
        try SettingsPendingStore.update { $0 = staged }
        let host = FakeSettingsOwner()
        let writer = SettingsWriter(host: host)
        try KeychainHelper.saveBatch([phoneKey: "unreadable"])
        let unknown = await writer.applyStaged(category: "ai")
        let stays = try unknown == nil && journal.outcome(in: SettingsPendingStore.read()) == .pending
        try KeychainHelper.saveBatch([phoneKey: nil])
        let result = await writer.applyStaged(category: "ai")
        let after = try SettingsPendingStore.read()
        log.check("AM10 a waiting AI change goes away with a result when its phone was removed, and stays while that can't be told",
                  stays && result?.pickerCode == .revoked && after.slots["ai"] == nil &&
                  (try? journal.outcome(in: after)) == .revoked)
        withExtendedLifetime(host) {}
    }

    private static func whileHeldElsewhere<T>(_ lock: NSRecursiveLock, _ body: () -> T) -> T {
        let held = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0), over = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            lock.lock()
            held.signal()
            done.wait()
            lock.unlock()
            over.signal()
        }
        held.wait()
        defer {
            done.signal()
            over.wait()
        }
        return body()
    }
}
