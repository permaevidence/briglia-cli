import BrigliaLink
import Foundation

extension PhonePickerWriterLab {
    func immediate() async throws {
        let first = try choice("immediate")
        let conflict = try choice("immediate", .medium)
        let before = try KeychainHelper.strictSnapshot()
        var interrupted: SettingsPendingStore.Document?
        var protected = false
        SettingsPendingStore.afterWriteForTesting = { doc in
            if !doc.attempts.isEmpty, interrupted == nil {
                interrupted = doc
                protected = ProfileFileLock.probeAnyHolder(self.world.paths.lock) == .live &&
                    ProfileFileLock.probeAnyHolder(self.world.publisher.lockURL) == .live
            }
        }
        var terminal = false
        writer.duringReconciliationForTesting = { [weak self] in
            guard let self, let doc = try? SettingsPendingStore.read(),
                  let caller = doc.callerRequests?.last else { return }
            terminal = doc.attempts.isEmpty && caller.state == "applied" && caller.pickerAttempt == nil
            var other = PreparedChange(id: caller.id, origin: "menu", label: "ordinary", epoch: 0)
            other.requestDigest = caller.digest
            SettingsCallerRequests.record(other, .init(state: .uncertain))
            _ = await self.writer.commit(other)
        }
        try await send(first, .applied, .forged)
        writer.duringReconciliationForTesting = nil
        SettingsPendingStore.afterWriteForTesting = nil
        let saved = try KeychainHelper.strictSnapshot()
        guard let interrupted, let attempt = interrupted.attempts.values.first else { throw Denied() }
        log.check("PW04 immediate handoff holds both readers and journals the attempt",
                  protected && saved[ProviderProfiles.openaiEffortKey] == "high" && reconciles == 1 &&
                  saved[SettingsWriter.attemptMarkerKey("ai")] == attempt.attempt && attempt.phonePicker != nil)
        let completed = try SettingsPendingStore.read()
        log.check("PW04a reentrant save cannot replace an immediate outcome",
                  terminal && completed.callerRequests?.last?.state == "applied" && completed.attempts.isEmpty)
        try SettingsPendingStore.update { doc in
            guard let index = doc.lastResults.lastIndex(where: { $0.clientRequestId == attempt.clientRequestId })
            else { throw Denied() }
            doc.lastResults[index].state = "uncertain"
        }
        let contradiction = (try? await send(first, .expired)) != nil
        log.check("PW04b inconsistent terminal record cannot imply success",
                  contradiction && reconciles == 1 && (try? KeychainHelper.strictSnapshot()) == saved)
        try SettingsPendingStore.update { $0 = completed }
        try await send(first, .applied)
        try await send(conflict, .conflict)
        log.check("PW05 replay precedes basis checks and conflicting contents never commit",
                  reconciles == 1 && (try? KeychainHelper.strictSnapshot()) == saved)

        try SettingsPendingStore.update { $0 = interrupted }
        let failed = try SettingsRecovery.run(secrets: before, exclusive: true)
        log.check("PW06 interrupted intent without marker is a failure", failed.results.map(\.state) == ["failed"])
        try SettingsPendingStore.update { $0 = interrupted }
        let recovered = try SettingsRecovery.run(secrets: saved, exclusive: true)
        writer = SettingsWriter(host: self)
        try await send(first, .applied)
        log.check("PW07 exact immediate marker recovers the original result once",
                  recovered.persisted == [attempt.attempt] && reconciles == 1 &&
                  (try? SettingsRecovery.run(secrets: saved, exclusive: true).results.isEmpty) == true)

        let lost = try choice("lost", .medium)
        try await send(lost, nil, .lost)
        let once = try KeychainHelper.strictSnapshot()
        try await send(lost, .applied)
        log.check("PW08 lost reply replays without another write",
                  once[ProviderProfiles.openaiEffortKey] == "medium" && reconciles == 2 &&
                  (try? KeychainHelper.strictSnapshot()) == once)
        let failure = try choice("write-failure")
        KeychainHelper._testFailWrites = true
        try await send(failure, .failed)
        KeychainHelper._testFailWrites = false
        try await send(failure, .failed)
        log.check("PW09 failed store write stays failed", reconciles == 2 && (try? KeychainHelper.strictSnapshot()) == once)
        let dropped = try choice("cancel")
        let told = (try? await send(dropped, .busy, .cancel)) != nil
        let repeated = (try? await send(dropped, .busy)) != nil
        log.check("PW10 cancellation at the last look prevents the write, and the phone hears that nothing changed",
                  told && repeated && (try? KeychainHelper.strictSnapshot()) == once)
        let unavailable = try choice("interrupted")
        let over = (try? await send(unavailable, .expired, .interrupted)) != nil
        let ended = (try? await send(unavailable, .expired)) != nil
        log.check("PW11 interrupted machine reservation ends without a second decision",
                  over && ended && (try? KeychainHelper.strictSnapshot()) == once && reconciles == 2)
        try await send(choice("task-cancel"), nil, .taskCancel)
        log.check("PW12 task cancellation refuses entry", (try? KeychainHelper.strictSnapshot()) == once)
    }

    func staging() async throws {
        let before = try KeychainHelper.strictSnapshot()
        busy = true
        for (index, probe) in [Probe.pause, .revoke, .lockStage, .cancel].enumerated() {
            let told = (try? await send(choice("stage-refused-\(index)"), .busy, probe)) != nil
            log.check("PW13.\(index) host, lifetime and upgrade fences at staging: nothing waits, and the phone hears it",
                      told && (try? SettingsPendingStore.read().slots.isEmpty) == true && (try? KeychainHelper.strictSnapshot()) == before)
        }
        let selection = try choice("wait", .xhigh)
        var atomic = false
        SettingsPendingStore.afterWriteForTesting = { doc in
            guard let stage = doc.slots["ai"]?.staged, let proof = stage.change.pickerIntent?.phone,
                  let caller = doc.callerRequests?.first(where: { $0.id == stage.change.id }) else { return }
            atomic = caller.phonePicker == proof && caller.ticket == stage.ticket && caller.state == "pending" &&
                caller.digest == stage.change.requestDigest && doc.picker?.id == caller.id &&
                ProfileFileLock.probeAnyHolder(self.world.publisher.lockURL) == .live
        }
        try await send(selection, .pending)
        SettingsPendingStore.afterWriteForTesting = nil
        let pending = try SettingsPendingStore.read()
        guard let stage = pending.slots["ai"]?.staged else { throw Denied() }
        try await send(selection, .pending)
        let text = try String(decoding: Data(contentsOf: SettingsPendingStore.url), as: UTF8.self)
        log.check("PW14 stage, projection, ticket, caller and proof persist together",
                  atomic && stage.change.writes.isEmpty && stage.change.deletes.isEmpty && stage.change.validFormat &&
                  !text.contains("fixture-picker-private") && !text.contains("writer-") &&
                  (try? SettingsPendingStore.read().slots["ai"]?.staged?.ticket) == stage.ticket)
        let told = (try? await send(selection, .pending, .listBusy)) != nil
        log.check("PW40 a choice that waits is told as waiting, although the list of phones was being written at its end", told)
        let refused = await writer.applyStaged(category: "ai")
        log.check("PW15 repeated busy settlement keeps the same ticket", refused == nil && (try? KeychainHelper.strictSnapshot()) == before)
        try SettingsPendingStore.update { doc in
            doc.slots["ai"] = .init(active: .init(ticket: stage.ticket, attempt: "lost", change: stage.change,
                                                  state: "claimed", claimedAt: stage.stagedAt))
        }
        let report = try SettingsRecovery.run(secrets: before, exclusive: true)
        await world.restartExtra()
        writer = SettingsWriter(host: self)
        busy = false
        log.check("PW16 pre-intent crash restores the claim and proof",
                  report.restaged == [stage.ticket] && writer.pickerService == nil &&
                  (try? SettingsPendingStore.read().slots["ai"]?.staged?.change.pickerIntent?.phone) == stage.change.pickerIntent?.phone)
        for (i, url) in [world.publisher.lockURL, world.paths.lock, root.appendingPathComponent("machine/upgrade/upgrade.lock"),
                         root.appendingPathComponent("machine/" + PhoneOperationStore.mutex),
                         root.appendingPathComponent(MemoryReplacementLock.url.lastPathComponent)].enumerated() {
            let lock = try PhonePrivateFile.lock(url, exclusive: true)
            let denied = await writer.applyStaged(category: "ai")
            lock.release()
            log.check("PW17.\(i) contention keeps the stage without effects",
                      denied == nil && (try? KeychainHelper.strictSnapshot()) == before &&
                      (try? SettingsPendingStore.read().slots["ai"]?.staged?.ticket) == stage.ticket)
        }
        writer.beforeDecisionPointForTesting = { [weak self] in self?.blocked = true }
        let paused = await writer.applyStaged(category: "ai")
        blocked = false
        writer.beforeDecisionPointForTesting = nil
        log.check("PW17a admission closed after preparation restores the original stage",
                  paused == nil && (try? SettingsPendingStore.read().slots["ai"]?.staged?.ticket) == stage.ticket &&
                  (try? KeychainHelper.strictSnapshot()) == before)
        writer.beforeDecisionPointForTesting = { [weak self] in
            self?.writer.gate.closeAdmission(reason: "paused")
            self?.writer.gate.reopenAdmission()
        }
        let interruptedWait = await writer.applyStaged(category: "ai")
        writer.beforeDecisionPointForTesting = nil
        log.check("PW17b closing and reopening admission still cancels this attempt",
                  interruptedWait == nil && (try? SettingsPendingStore.read().slots["ai"]?.staged?.ticket) == stage.ticket &&
                  (try? KeychainHelper.strictSnapshot()) == before)
        let replacement = extra.directory.appendingPathComponent(ReplacementEpoch.fileName)
        guard try PhonePrivateFile.info(replacement) == nil else { throw Denied() }
        writer.beforeDecisionPointForTesting = { try? PhonePrivateFile.write(Data("1\n".utf8), replacement) }
        let wiped = await writer.applyStaged(category: "ai")
        writer.beforeDecisionPointForTesting = nil
        guard try PhonePrivateFile.read(replacement) == Data("1\n".utf8) else { throw Denied() }
        try FileManager.default.removeItem(at: replacement)
        log.check("PW17c replacement after owner capture denies the final handoff",
                  wiped == nil && (try? SettingsPendingStore.read().slots["ai"]?.staged?.ticket) == stage.ticket &&
                  (try? KeychainHelper.strictSnapshot()) == before)
        var interrupted: SettingsPendingStore.Document?
        SettingsPendingStore.afterWriteForTesting = { doc in
            if interrupted == nil && !doc.attempts.isEmpty { interrupted = doc }
        }
        var terminal = false
        writer.duringReconciliationForTesting = { [weak self] in
            guard let self, let doc = try? SettingsPendingStore.read() else { return }
            terminal = doc.attempts.isEmpty && doc.slots.isEmpty && doc.picker?.code == "applied"
            let ordinary = PreparedChange(origin: "menu", label: "ordinary", epoch: stage.change.epoch)
            _ = await self.writer.commit(ordinary)
            SettingsCallerRequests.record(stage.change, .init(state: .pending, ticket: stage.ticket))
        }
        let applied = await writer.applyStaged(category: "ai")
        writer.duringReconciliationForTesting = nil
        SettingsPendingStore.afterWriteForTesting = nil
        let again = await writer.applyStaged(category: "ai")
        let saved = try KeychainHelper.strictSnapshot()
        log.check("PW18 fresh owner applies once before reentrant reconciliation",
                  terminal && applied?.state == .applied && again == nil && saved[ProviderProfiles.openaiEffortKey] == "xhigh" &&
                  reconciles == 3 && (try? SettingsPendingStore.read().callerRequests?.last?.state) == "applied")
        guard let interrupted, let phone else { throw Denied() }
        try SettingsPendingStore.update { $0 = interrupted }
        let restored = try SettingsRecovery.run(secrets: saved, exclusive: true)
        let none = await writer.applyStaged(category: "ai")
        try await world.reconnect(phone)
        try await send(selection, .applied)
        log.check("PW19 pending journal recovers by marker and ticket without replaying",
                  restored.results.first?.ticket == stage.ticket && restored.persisted.count == 1 && none == nil &&
                  reconciles == 3 && (try? KeychainHelper.strictSnapshot()) == saved)
    }
}
