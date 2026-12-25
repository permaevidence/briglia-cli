import BrigliaLink
import Foundation
import NIOPosix

/// More of `phone-assistant-changes`: a phone that asks another assistant
/// than the first one, a phone link that is reset and a memory that is
/// deleted around a change, and a change whose outcome stays open while
/// Briglia runs on.
extension PhoneChannelSelftest {
    /// Only the first assistant changes the assistants of a computer. The
    /// other ones refuse, also for a phone of the whole computer.
    @MainActor static func changesAskedOfAnotherAssistant(_ log: TransportLog, _ group: MultiThreadedEventLoopGroup) async {
        let title = "AC11 another assistant creates, renames and deletes nothing for a phone"
        let world = MembershipWorld(log, group)
        do {
            let whole = try await world.start()
            let extra = world.extra
            guard let offer = world.issue(whole), world.publish(offer, whole), let own = extra.keys.current?.publicKey
            else { throw ChangeProblem("no way in for the phone of the whole computer") }
            _ = try await world.redeem(offer)
            guard await extra.pairPhone() else { throw ChangeProblem("the phone of this assistant alone did not pair") }

            // It names itself as the first one, then the real first one.
            let itself = try AssistantIdentity(id: AssistantProfile.defaultName, generation: "first", key: own)
            let real = try AssistantIdentity(id: AssistantProfile.defaultName, generation: "first", key: whole.computer)
            let work = try AssistantIdentity(id: whole.target.id, generation: whole.target.generation, key: nil)
            let create = AssistantOperation.Action.create(name: "Home", character: .tofu, choice: nil)
            let changes: [(LinkPublicKey, AssistantIdentity, AssistantOperation.Action)] = [
                (own, itself, create), (own, work, .edit(name: "Office", character: nil)),
                (own, work, .delete(confirmedName: "Work")), (whole.computer, real, create),
            ]
            var refused: [Bool] = []
            for index in extra.phones.indices {
                let phone = extra.phones[index]
                guard let key = await extra.device(index),
                      let device = extra.service.pairedPhones()?.first(where: { $0.key == key })
                else { throw ChangeProblem("phone \(index) is not paired") }
                for (number, change) in changes.enumerated() {
                    let id = "other-\(index)-\(number)"
                    let op = try AssistantOperation(operationID: id, computer: change.0, target: change.1, revision: 1, action: change.2)
                    try await phone.simulator.request(op.request(id: id, pairing: device.pairingGeneration))
                    let told = await transportEventually(10) {
                        extra.service.tickForTesting()
                        return phone.reports.reports.contains {
                            guard case .outcome(let item, let word, _, let code, _) = $0 else { return false }
                            return item == id && word == "refused" && code == "invalid"
                        }
                    }
                    refused.append(told)
                }
            }
            log.check(title, refused.count == 8 && !refused.contains(false) && extra.store.operations == 0,
                      "\(refused) \(extra.store.operations)")
        } catch { log.check(title, false, "\(error)") }
        await world.stop()
    }
}

extension AssistantChangesLab {
    /// The phone that is paired now is the one that scanned last.
    private var phone: Int { world.phones.count - 1 }

    func rules() async throws {
        try await listInUse()
        try await resets()
        try await openOutcome()
        try await deletedMemory()
    }

    private func isIdle(within seconds: Double) async -> Bool {
        await transportEventually(seconds) { self.service.requestsInFlightForTesting == 0 }
    }

    /// A create that has begun and can neither go on nor be undone, because
    /// another program writes the list of assistants for so long. It ends
    /// when that lock is released.
    private func openCreate(_ op: AssistantOperation) async throws -> (request: ControlMessage, id: String, writer: ProfileFileLock) {
        var writer: ProfileFileLock?
        var id = ""
        AssistantControl.afterProvisionalForTesting = { new in
            id = new
            if case .acquired(let lock) = ProfileFileLock.take(AssistantRegistry.Paths.live.lock, waitSeconds: 5) { writer = lock }
            throw AssistantLifecycle.Refusal(.busy)
        }
        defer { AssistantControl.afterProvisionalForTesting = nil }
        let request = try await submit(op, phone)
        let over = await transportEventually(60) { !id.isEmpty && self.service.requestsInFlightForTesting == 0 }
        seen.insert(id)
        guard over, let lock = writer, (try? row(id)) != nil else {
            writer?.release()
            throw ChangeProblem("the create did not stay open: \(over) \(results(request, phone).map(\.rawValue))")
        }
        return (request, id, lock)
    }

    // MARK: The phone link is reset

    private func reset() async throws {
        var answer = manager.resetPhoneLink()
        for _ in 0..<20 where answer.code == "busy" {
            await transportPause(0.1)
            answer = manager.resetPhoneLink()
        }
        guard answer.ok else { throw ChangeProblem("the phone link was not reset: \(answer.code)") }
    }

    /// A new phone scans the computer, which has a new key since its reset.
    private func scan() async throws {
        guard await world.pairPhone(), let text = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey),
              let key = try? LinkSecretKey(hex: text) else { throw ChangeProblem("no phone could be paired after the reset") }
        computer = key.publicKey
    }

    private func resets() async throws {
        phase = "a reset before a change begins"
        let before = try await list()
        let folders = PhoneChannelSelftest.assistantFolders()
        // Another change has its turn, so the phone's one waits.
        let turn = ChangeGate()
        Task.detached { try? await AssistantChanges.turn(until: .now() + 5) { await turn.pass("other") } }
        defer { turn.open() }
        guard await transportEventually(5, { turn.arrived != nil }) else { throw ChangeProblem("the other change did not begin") }
        let waiting = try await submit(operation("reset-1", .create(name: "Third", character: .domino, choice: nil), before))
        guard await transportEventually(5, { self.manager.assistantsMenuOperations == 1 })
        else { throw ChangeProblem("the change did not arrive") }
        await transportPause(0.3)
        try await reset()
        turn.open()
        let over = await isIdle(within: 15)
        let told = results(waiting)
        try await scan()
        let after = try await list(phone)
        log.check("AC12 a reset of the phone link ends a change that has not begun, and leaves the other assistants alone",
                  over && told.isEmpty && PhoneChannelSelftest.assistantFolders() == folders
                      && after.entries.dropFirst().map(\.identity) == before.entries.dropFirst().map(\.identity),
                  "\(over) \(told.map(\.rawValue)) \(after.entries.map(\.name))")

        phase = "a reset while an outcome is open"
        let title = "AC13 a change that is open when the phone link is reset is undone before a phone is connected, and then the new phone can create an assistant"
        let open = try await openCreate(operation("reset-2", .create(name: "Third", character: .domino, choice: nil), after))
        defer { open.writer.release() }
        try await reset()
        // What tries to undo it now began with the old key.
        let rested = await transportEventually(20) { self.manager.assistantsMenuOperations == 0 }
        open.writer.release()
        let settled = await transportEventually(30) { self.isGone(open.id) }
        guard rested, settled else { return log.check(title, false, "\(rested) \(settled)") }
        try await scan()
        let work = try operation("reset-3", .create(name: "Work", character: .ginger, choice: nil), await list(phone))
        let made = await result(try await submit(work, phone), phone)
        let three = try await names(phone)
        log.check(title, made == .applied && three == ["First", "Second", "Work"], "\(made?.rawValue ?? "none") \(three)")

        phase = "a reset halfway"
        var stopped = ""
        let half = try await create(operation("reset-4", .create(name: "Third", character: .domino, choice: nil), list(phone)), phone) { id in
            stopped = id
            try await reset()
        }
        let undone = await isIdle(within: 25) && isGone(stopped)
        let answers = results(half, phone)
        try await scan()
        let left = try await list(phone)
        log.check("AC14 a create that is half done when the phone link is reset is undone",
                  undone && answers.isEmpty && left.entries.map(\.name) == three,
                  "\(undone) \(answers.map(\.rawValue)) \(left.entries.map(\.name))")
    }

    // MARK: An outcome that stays open

    private func openOutcome() async throws {
        phase = "an outcome that stays open"
        guard await transportEventually(30, { self.manager.assistantsSettleTries == nil })
        else { throw ChangeProblem("an earlier change is still being settled") }
        let before = try await list(phone)
        let op = try operation("open", .create(name: "Fourth", character: .hugo, choice: nil), before)
        let open = try await openCreate(op)
        let told = results(open.request, phone)
        open.writer.release()
        let settled = await transportEventually(30) { self.isGone(open.id) }
        let again = await result(try await submit(op, phone), phone)
        let after = try await names(phone)
        log.check("AC15 a change whose outcome stays open is not told as refused, and is undone without another request",
                  told.isEmpty && settled && again == .failed && after == before.entries.map(\.name),
                  "\(told.map(\.rawValue)) \(settled) \(again?.rawValue ?? "none") \(after)")
    }

    // MARK: The memory is deleted

    /// The phone has erased its chat too, so it can ask again.
    private func phoneErased() async -> Bool {
        await transportEventually(20) {
            let now = self.service.snapshot()
            return now.wipeGeneration > 0 && now.devices.last?.wipeAcknowledged == now.wipeGeneration
        }
    }

    private func deletedMemory() async throws {
        phase = "the memory is deleted halfway"
        let before = try await list(phone)
        let talked = !manager._testMessages.isEmpty
        var wipe: Task<[String], Never>?
        var id = ""
        let half = try await create(operation("wipe-1", .create(name: "Fifth", character: .rigatoni, choice: nil), before), phone) { new in
            id = new
            wipe = Task { await self.manager.deleteAllMemory() }
            guard await transportEventually(5, { self.manager.isRestoringMind }) else { throw ChangeProblem("the deletion did not begin") }
        }
        let end = await wipe?.value ?? []
        let told = await result(half, phone, within: 5)
        let halfway = "AC16 a create that is half done when the memory is deleted ends whole or not at all, and the memory is deleted"
        guard !end.contains(where: { $0.hasPrefix("ABORTED") }), await phoneErased()
        else { return log.check(halfway, false, "\(end)") }
        let after = try await list(phone)
        let undone = told != .applied && isGone(id) && after.entries.map(\.identity) == before.entries.map(\.identity)
        let whole = (told ?? .applied) == .applied && hasFolders(id) && (try? row(id))?.state == "active"
            && after.entries.dropLast().map(\.identity) == before.entries.map(\.identity) && after.entries.last?.identity.id == id
        log.check(halfway, talked && manager._testMessages.isEmpty && (undone || whole),
                  "\(talked) \(manager._testMessages.count) \(told?.rawValue ?? "none") \(after.entries.map(\.name))")

        phase = "a change while the memory is deleted"
        let late = try operation("wipe-2", .create(name: "Sixth", character: .verdi, choice: nil), after)
        let folders = PhoneChannelSelftest.assistantFolders()
        var code: Code?
        ConversationManager.wipeBeforeSecondBackgroundCheckForTesting = { @MainActor in
            guard let request = try? await self.submit(late, self.phone) else { return }
            code = await self.result(request, self.phone, within: 8)
        }
        defer { ConversationManager.wipeBeforeSecondBackgroundCheckForTesting = nil }
        let second = await manager.deleteAllMemory()
        ConversationManager.wipeBeforeSecondBackgroundCheckForTesting = nil
        let meanwhile = "AC17 a change that arrives while the memory is deleted is told to wait, and changes nothing"
        guard !second.contains(where: { $0.hasPrefix("ABORTED") }), await phoneErased()
        else { return log.check(meanwhile, false, "\(second)") }
        let last = try await list(phone)
        log.check(meanwhile, code == .busy && last.entries.map(\.identity) == after.entries.map(\.identity)
                      && PhoneChannelSelftest.assistantFolders() == folders,
                  "\(code?.rawValue ?? "none") \(last.entries.map(\.name))")
    }
}
