import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S7 (lifecycle, plan §11.5), manager groups: the real
// `ConversationManager`, the scripted loopback model, a simulated phone
// over a loopback relay, a recording channel in the place of Telegram.
//
// `manager-wipe`: `/deleteuserdata` (the wipe generation before anything
// is deleted, what stays, what refuses, the switch off). `manager-mind`:
// Mind export and import. `manager-life`: the hook before an exec, a
// phone's text while a restart is on its way, the update's pause, the
// channel a restart was asked on, `/status` and `doctor`, the service
// unit, a reply whose question a reset released, `/stop`.
// `manager-restart` (PhoneChannelSelftest+Lifecycle3.swift): a real
// `/restart`, up to the exec.

extension PhoneManagerLab {
    static let pairingsFile = LinkFile.pairings.rawValue
    static let outboxFile = LinkFile.outbox.rawValue

    /// The switch as the next process finds it.
    func lifeSwitch(_ on: Bool) {
        if on { setenv(PhoneExperiment.key, "1", 1) } else { setenv(PhoneExperiment.key, "0", 1) }
    }

    func erasures(_ phone: TransportPhone) -> Int {
        phone.reports.reports.count { if case .erased = $0 { return true }; return false }
    }

    /// The wipe generation in the pairings file, read as JSON.
    func generationOnDisk() -> Int? {
        guard let data = try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent(Self.pairingsFile)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["wipe"] as? NSNumber)?.intValue
    }

    func fileText(_ name: String) -> String {
        (try? String(contentsOf: StoragePaths.dataRoot.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    func aborted(_ results: [String]) -> Bool { results.contains { $0.hasPrefix("ABORTED") } }

    /// A phone paired, and one exchange in history.
    func pairedWithHistory(_ tag: String) async -> (ConversationManager, TransportPhone, PhoneLinkService)? {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else {
            log.check("\(tag) a phone paired", false)
            return nil
        }
        h.server.script([MidturnHarness.chatText("\(tag) answered")])
        _ = try? await phone.simulator.say("\(tag) typed on the phone")
        let answered = await transportEventually { self.shown == ["\(tag) answered"] }
        _ = await manager._testAwaitIdle()
        await transportPause(0.3)
        guard answered else {
            log.check("\(tag) an exchange with the phone", false, "\(outcomes) \(shown)")
            return nil
        }
        return (manager, phone, service)
    }

    // MARK: manager-wipe

    func s7Wipe() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        defer {
            ConversationManager.phoneWipeCommitForTesting = nil
            ConversationManager.wipeAfterPhoneCommitForTesting = nil
            ConversationManager.wipeAfterFinalCheckForTesting = nil
            ConversationManager.phoneWipeQuietSecondsForTesting = nil
            lifeSwitch(true)
        }
        await wipePaired()
        await wipeUnsettled()
        await wipeRefused()
        await wipeNotKnown()
        await wipeTextAtCommit()
        await wipeAfterReset()
        await wipeSwitchOff()
        await wipeSwitchOffNotKnown()
        await wipeSwitchOffFiles()
    }

    private func wipePaired() async {
        guard let (manager, phone, service) = await pairedWithHistory("WM1") else { return }
        let key = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        let relays = try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent(PhoneLinkDisk.relaysFileName))
        var atCommit: (generation: Int?, history: Int) = (nil, -1)
        var afterCommit: (generation: Int?, history: Int) = (nil, -1)
        ConversationManager.phoneWipeCommitForTesting = { atCommit = (self.generationOnDisk(), self.savedHistory().count) }
        ConversationManager.wipeAfterPhoneCommitForTesting = { afterCommit = (self.generationOnDisk(), self.savedHistory().count) }
        let results = await manager.deleteAllMemory()
        ConversationManager.phoneWipeCommitForTesting = nil
        ConversationManager.wipeAfterPhoneCommitForTesting = nil
        let erased = await transportEventually(10) { self.erasures(phone) >= 1 }
        let acknowledged = await transportEventually(10) { service.snapshot().devices.first?.wipeAcknowledged == 1 }
        let snapshot = service.snapshot()
        log.check("WM1 /deleteuserdata with a paired phone: the conversation is deleted, the phone erases its chat and confirms the new generation; the pairing, the phone key, the relay list and the latest channel stay, and the same phone link goes on",
                  !aborted(results) && savedHistory().isEmpty && manager._testMessages.isEmpty && erased && acknowledged && snapshot.wipeGeneration == 1
                    && snapshot.devices.count == 1 && snapshot.started && snapshot.pause == nil && manager.phoneLink === service
                    && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) == key && key != nil
                    && (try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent(PhoneLinkDisk.relaysFileName))) == relays
                    && manager.lastUserChannelAddress == appChat && savedLatest() == appChat,
                  "results \(results) erased \(erased) acked \(acknowledged) generation \(snapshot.wipeGeneration) devices \(snapshot.devices.count) latest \(String(describing: manager.lastUserChannelAddress))")
        log.check("WM2 the wipe generation is raised and on disk before anything is deleted: at the commit point the generation is the old one and the conversation is whole; right after it the generation is raised and the conversation is still whole (a process that ends there leaves a wipe the phones finish, and /deleteuserdata finishes here when it is asked again)",
                  atCommit.generation == 0 && atCommit.history >= 2 && afterCommit.generation == 1 && afterCommit.history == atCommit.history,
                  "at the commit \(atCommit) after it \(afterCommit)")
        h.server.script([MidturnHarness.chatText("WM3 answered after the wipe")])
        _ = try? await phone.simulator.say("WM3 typed after the wipe")
        let again = await transportEventually { self.shown.last == "WM3 answered after the wipe" }
        _ = await manager._testAwaitIdle()
        let second = await manager.deleteAllMemory()
        let twice = await transportEventually(10) { service.snapshot().devices.first?.wipeAcknowledged == 2 }
        log.check("WM3 after the wipe the phone's next text is taken and answered in the new generation, once; a second /deleteuserdata raises the generation again and the phone follows",
                  again && savedHistory().isEmpty && !aborted(second) && twice && service.snapshot().wipeGeneration == 2,
                  "again \(again) second \(second) twice \(twice) generation \(service.snapshot().wipeGeneration)")
    }

    /// Stage S5a refused a wipe while a receipt was unsettled; the wipe
    /// generation replaces that.
    private func wipeUnsettled() async {
        guard let (manager, phone, service) = await pairedWithHistory("WM4") else { return }
        var saves = 0
        ConversationManager.historyPostWriteFaultForTesting = {
            saves += 1
            if saves == 1 { throw CocoaError(.fileWriteUnknown) }
        }
        ConversationManager.historyWriteFaultForTesting = { if saves >= 1 { throw CocoaError(.fileWriteUnknown) } }
        _ = try? await phone.simulator.say("WM4 uncertain carrier")
        let unresolved = await transportEventually { self.outcomes.last == "unresolved" }
        var blocked = 0
        if case .blocked(let ids) = service.removalGate() { blocked = ids.count }
        ConversationManager.historyWriteFaultForTesting = nil
        ConversationManager.historyPostWriteFaultForTesting = nil
        let importGate = manager.phoneReplacementRefusal() != nil
        let wipeGate = manager.phoneWipeRefusal() == nil
        let before = requests
        let results = await manager.deleteAllMemory()
        _ = await transportEventually(10) { service.snapshot().devices.first?.wipeAcknowledged == 1 }
        for seconds in [6, 16, 61] as [Int64] {
            clock.advance(seconds: seconds)
            await transportPause(0.5)
        }
        _ = await manager._testAwaitIdle()
        log.check("WM4 a message of the phone that was not confirmed to it (its save was uncertain) no longer holds a wipe back: the wipe goes on, the receipts are gone with the old generation, and the text is not taken a second time afterwards (no turn, not in history). A Mind import, which raises nothing, is still refused in that state",
                  unresolved && blocked == 1 && importGate && wipeGate && !aborted(results) && service.removalGate() == .clear && requests == before
                    && !savedHistory().contains { $0.content == "WM4 uncertain carrier" } && service.snapshot().wipeGeneration == 1,
                  "unresolved \(unresolved) blocked \(blocked) import \(importGate) wipe \(wipeGate) results \(results) gate \(service.removalGate()) requests \(requests - before)")
    }

    private func wipeRefused() async {
        guard let (manager, phone, service) = await pairedWithHistory("WM5") else { return }
        let disk = service.diskForTesting
        disk.failNextSaveForTesting(of: Self.outboxFile, .before, thenUnreadable: true)
        _ = service.post("WM5 a save that fails and cannot be read back")
        let epoch = (try? ReplacementEpoch.read()) ?? -1
        let unknown = await manager.deleteAllMemory()
        let early = ((try? ReplacementEpoch.read()) ?? -2) == epoch
        let kept = savedHistory().count
        disk.setUnreadableForTesting(Self.outboxFile, false)
        _ = await transportEventually { service.snapshot().pause == nil }
        log.check("WM5 while the phone link's files are not known /deleteuserdata refuses before it cancels or deletes anything: the generation could not be raised. The answer names the way out (try again; reset the phone link)",
                  unknown.count == 1 && aborted(unknown) && (unknown.first ?? "").contains("phone link") && (unknown.first ?? "").contains("briglia phone reset")
                    && (unknown.first ?? "").contains("nothing was deleted") && kept >= 2 && generationOnDisk() == 0 && early,
                  "\(unknown) history \(kept) generation \(generationOnDisk() as Any) before the replacement marker moved \(early)")
        // A text of the phone waits for the assistant (a restart is on its
        // way and the intake is closed): the wipe does not go on over it.
        ConversationManager.phoneWipeQuietSecondsForTesting = 0.4
        manager.phoneExitPending = true
        _ = try? await phone.simulator.say("WM6 waiting for the assistant")
        let waits = await transportEventually { service.snapshot().waiting == 1 }
        // (The wipe asks the same question a second time, right before it
        // marks anything: this refusal must be the first one, made before
        // any of the wipe's own quiesce steps ran.)
        final class Reached { var finalCheck = false }
        let reached = Reached()
        ConversationManager.wipeAfterFinalCheckForTesting = { @MainActor in reached.finalCheck = true }
        let busy = await manager.deleteAllMemory()
        ConversationManager.wipeAfterFinalCheckForTesting = nil
        let untouched = savedHistory().count == kept && generationOnDisk() == 0 && !manager.isRestoringMind
            && ((try? ReplacementEpoch.read()) ?? -2) == epoch && !reached.finalCheck
        manager.phoneExitPending = false
        h.server.script([MidturnHarness.chatText("WM6 answered afterwards")])
        let answered = await transportEventually { self.shown.last == "WM6 answered afterwards" }
        _ = await manager._testAwaitIdle()
        ConversationManager.phoneWipeQuietSecondsForTesting = nil
        log.check("WM6 a text of a phone that the assistant has not finished taking in holds the wipe back: it waits (bounded), then refuses before anything is cancelled or marked, with nothing deleted and the gate down again; the text is taken afterwards, once",
                  waits && busy.count == 1 && aborted(busy) && (busy.first ?? "").contains("still being taken in") && untouched && answered
                    && savedHistory().filter { $0.content == "WM6 waiting for the assistant" }.count == 1,
                  "waits \(waits) busy \(busy) untouched \(untouched) reached its final check \(reached.finalCheck) answered \(answered)")
    }

    /// The save of the generation takes effect, reports a failure and
    /// cannot be read back: at the wipe's commit point the outcome is not
    /// known. (Second session: the builder's weak spot 1.)
    private func wipeNotKnown() async {
        guard let (manager, _, service) = await pairedWithHistory("WM10") else { return }
        let disk = service.diskForTesting
        _ = try? UpgradeIntentStore.live.startup(now: manager.upgradeClock())
        let updateEpoch = UpgradeIntentStore.live.read(now: manager.upgradeClock()).value?.epoch.generation
        let epoch = (try? ReplacementEpoch.read()) ?? -1
        let kept = savedHistory().count
        disk.failNextSaveForTesting(of: Self.pairingsFile, .after, thenUnreadable: true)
        let first = await manager.deleteAllMemory()
        let said = first.count == 1 && aborted(first) && (first.first ?? "").contains("could not confirm")
            && (first.first ?? "").contains("run /deleteuserdata again")
        let whole = kept >= 2 && savedHistory().count == kept && manager._testMessages.count == kept && !manager.isRestoringMind
        let marked = ((try? ReplacementEpoch.read()) ?? -2) > epoch
        log.check("WM10a indeterminate phone commit invalidates update grants despite the abort",
                  updateEpoch != nil && UpgradeIntentStore.live.read(now: manager.upgradeClock()).value?.epoch.generation == updateEpoch.map { $0 + 1 })
        // Asked again while the files still cannot be read: refused before
        // anything is cancelled or marked.
        let between = (try? ReplacementEpoch.read()) ?? -2
        let again = await manager.deleteAllMemory()
        let early = again.count == 1 && aborted(again) && (again.first ?? "").contains("nothing was deleted") && savedHistory().count == kept
            && ((try? ReplacementEpoch.read()) ?? -3) == between
        disk.setUnreadableForTesting(Self.pairingsFile, false)
        _ = await transportEventually { service.snapshot().pause == nil }
        let recovered = service.snapshot().wipeGeneration
        let stillWhole = savedHistory().count == kept
        let second = await manager.deleteAllMemory()
        log.check("WM10 the save of the generation at the wipe's commit point takes effect, reports a failure and cannot be read back: the wipe aborts and says that it could not confirm and that /deleteuserdata must be run again; the conversation is whole (nothing is half deleted), the gate is down. Asked again while the files still cannot be read it refuses before it marks anything. When the files can be read the link recovers at the raised generation with the conversation still whole, and /deleteuserdata then finishes: the conversation is deleted and the generation raised once more",
                  said && whole && marked && early && recovered == 1 && stillWhole && !aborted(second) && savedHistory().isEmpty
                    && manager._testMessages.isEmpty && service.snapshot().wipeGeneration == 2 && generationOnDisk() == 2,
                  "first \(first) whole \(whole) marked \(marked) again \(again) early \(early) recovered \(recovered) second \(second) generation \(generationOnDisk() as Any)")
    }

    /// A phone's text that a relay delivers while the wipe is in its own
    /// quiesce steps, after the first look found the phone link quiet.
    /// (Second session, finding 1.)
    private func wipeTextAtCommit() async {
        guard let (manager, phone, service) = await pairedWithHistory("WM11") else { return }
        guard case .value(let device) = phone.store.loadKey(),
              let hex = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey), let assistant = try? LinkSecretKey(hex: hex) else {
            log.check("WM11 the keys of the pairing", false)
            return
        }
        var entropy = SystemEntropy()
        let text = "WM11 arrives as the wipe is about to commit"
        let envelope = LinkEnvelope(
            body: .chat(text), sentAt: clock.now(), messageID: "c1d2e3f4a5b60718", number: 2, generation: service.snapshot().wipeGeneration)
        guard let rumor = try? envelope.rumor(from: device.publicKey, to: assistant.publicKey),
              let wrap = try? GiftWrap.wrap(rumor, author: device, recipient: assistant.publicKey, delivery: .durable, now: clock.now().seconds, entropy: &entropy)
        else {
            log.check("WM11 the hand-made item", false)
            return
        }
        final class Seen { var busy = false, delivered = false }
        let seen = Seen()
        let epoch = (try? ReplacementEpoch.read()) ?? -1
        let before = requests
        // The hook runs after the wipe's last suspending step: the wrap is
        // handed to the host as a relay hands it, in the same step.
        ConversationManager.wipeAfterFinalCheckForTesting = { @MainActor in
            guard let set = service.currentSetForTesting() else { return }
            service.deliverForTesting(.wrap(wrap, relay: 0), from: set)
            seen.delivered = true
            seen.busy = !service.isQuietForReplacement
        }
        let results = await manager.deleteAllMemory()
        ConversationManager.wipeAfterFinalCheckForTesting = nil
        await transportPause(0.4)
        _ = await manager._testAwaitIdle()
        log.check("WM11 a text of a phone that a relay delivers while the wipe is in its own quiesce steps (after the first look found the phone link quiet) does not make the wipe abort after it has marked the replacement: the wipe looks again immediately before it marks anything, waits for the host to hand the text over and get its answer (not stored: the gate is up), and goes on. The conversation is deleted, the generation raised, and the text starts no turn and is in no store",
                  seen.delivered && seen.busy && !aborted(results) && savedHistory().isEmpty && manager._testMessages.isEmpty
                    && service.snapshot().wipeGeneration == 1 && requests == before && ((try? ReplacementEpoch.read()) ?? -2) > epoch,
                  "delivered \(seen.delivered) busy at the hook \(seen.busy) results \(results) generation \(service.snapshot().wipeGeneration) requests \(requests - before)")
    }

    /// A phone link with no key (after a reset): nothing to raise.
    private func wipeAfterReset() async {
        guard let (manager, _, service) = await pairedWithHistory("WM7") else { return }
        let reset = manager.resetPhoneLink()
        let results = await manager.deleteAllMemory()
        log.check("WM7 after a reset of the phone link (no key, nothing paired) /deleteuserdata goes on: there is nothing to raise, no phone file appears and no key is made",
                  reset.ok && !aborted(results) && savedHistory().isEmpty && phoneFilesPresent().isEmpty && service.snapshot().pause == .noKey
                    && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) == nil,
                  "reset \(reset.code) results \(results) files \(phoneFilesPresent()) pause \(service.snapshot().pause as Any)")
    }

    /// The experimental switch is off: file work only.
    private func wipeSwitchOff() async {
        guard let (_, phone, service) = await pairedWithHistory("WM8") else { return }
        await phone.simulator.stop()
        _ = service.post("WM8 in the outgoing log when the switch went off")
        let inLog = fileText(Self.outboxFile).contains("WM8 in the outgoing log")
        lifeSwitch(false)
        let off = await restartManager()
        let accepted = (await relay?.currentStats().accepted) ?? -1
        let key = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        let relays = fileText(PhoneLinkDisk.relaysFileName)
        let loaded = off._testMessages.contains { $0.originChannel == appChat }
        let results = await off.deleteAllMemory()
        let fileWork = off.phoneLink == nil && off.channels[.phone] == nil && generationOnDisk() == 1
            && !fileText(Self.outboxFile).contains("WM8 in the outgoing log") && fileText(PhoneLinkDisk.relaysFileName) == relays
            && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) == key && key != nil
        let dialled = ((await relay?.currentStats().accepted) ?? -1) - accepted
        lifeSwitch(true)
        let on = await restartManager()
        let back = on.phoneLink?.snapshot()
        await phone.simulator.start()
        let erased = await transportEventually(10) { self.erasures(phone) >= 1 }
        let acknowledged = await transportEventually(10) { on.phoneLink?.snapshot().devices.first?.wipeAcknowledged == 1 }
        log.check("WM8 /deleteuserdata with the experimental switch off and a phone paired earlier: it is not refused for the phone's messages any more. With no phone link, no relay and no task, the wipe generation is raised in the pairings file and the outgoing log is cleared (file work only); the pairing, the key and the relay list stay. With the switch on again the phone erases its chat at its next session",
                  inLog && loaded && !aborted(results) && savedHistory().isEmpty && fileWork && dialled == 0 && back?.wipeGeneration == 1
                    && back?.devices.count == 1 && erased && acknowledged,
                  "inLog \(inLog) loaded \(loaded) results \(results) fileWork \(fileWork) dialled \(dialled) back \(String(describing: back?.wipeGeneration))/\(String(describing: back?.devices.count)) erased \(erased) acked \(acknowledged)")
    }

    private func wipeSwitchOffFiles() async {
        await endSection()
        for name in Self.phoneFiles { try? FileManager.default.removeItem(at: StoragePaths.dataRoot.appendingPathComponent(name)) }
        try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        lifeSwitch(false)
        let garbage = Data("{\"left\":\"by an earlier experiment\"}".utf8)
        try? garbage.write(to: StoragePaths.dataRoot.appendingPathComponent(Self.pairingsFile))
        let made = await h.freshManager()
        manager = made
        made._testSeedHistory([h.user("WM9 typed in the terminal")])
        let refused = await made.deleteAllMemory()
        let untouched = (try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent(Self.pairingsFile))) == garbage && savedHistory().count == 1
        try? FileManager.default.removeItem(at: StoragePaths.dataRoot.appendingPathComponent(Self.pairingsFile))
        let plain = await made.deleteAllMemory()
        lifeSwitch(true)
        log.check("WM9 with the switch off: a phone file that is not what this build wrote refuses /deleteuserdata, names the file and the way out, and nothing is deleted or changed (unreadable state is not taken for empty); with no phone file on disk the wipe is the one it always was, and no phone file appears",
                  refused.count == 1 && aborted(refused) && (refused.first ?? "").contains(Self.pairingsFile) && (refused.first ?? "").contains("briglia phone reset")
                    && untouched && !aborted(plain) && savedHistory().isEmpty && phoneFilesPresent().isEmpty && made.phoneLink == nil,
                  "refused \(refused) untouched \(untouched) plain \(plain) files \(phoneFilesPresent())")
    }

    // MARK: manager-mind

    func s7Mind() async {
        // A Mind archive is made and opened with zip and unzip (the Mind
        // export's own PATH scan). Where they are not installed (a minimal
        // container) these rows are not run, and say so, as the shipped
        // Mind selftest does.
        func archiveTool(_ name: String) -> String? {
            var candidates = ["/usr/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
            if let path = ProcessInfo.processInfo.environment["PATH"] {
                candidates += path.split(separator: ":").map { "\($0)/\(name)" }
            }
            return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        guard archiveTool("zip") != nil, archiveTool("unzip") != nil else {
            print("· MI1 to MI4 not run: zip and unzip are not installed here (a Mind archive cannot be made or opened)")
            return
        }
        await mindExportAndImport()
        await mindImportedCarriers()
        await mindDiscardsRecord()
    }

    private func scratchFile(_ name: String) -> URL {
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        return scratch.appendingPathComponent("\(name)-\(UUID().uuidString).mind")
    }

    /// Every regular file under `root`, with its bytes.
    private func tree(_ root: URL) -> [(path: String, data: Data)] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var out: [(String, Data)] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true, let data = try? Data(contentsOf: url) else { continue }
            out.append((url.lastPathComponent, data))
        }
        return out
    }

    private func mindExportAndImport() async {
        guard let (manager, phone, service) = await pairedWithHistory("MI1") else { return }
        await phone.simulator.stop()
        _ = service.post("MI1 only in the outgoing log")
        let key = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) ?? ""
        _ = try? UpgradeIntentStore.live.startup(now: manager.upgradeClock())
        let archive = scratchFile("s7-export")
        defer { try? FileManager.default.removeItem(at: archive) }
        var exported = true
        do { try await MindExportService.shared.exportMind(to: archive) } catch { exported = false }
        var names: [String] = []
        var leaks = 0
        var carried = false
        var upgradeAbsent = false
        if let staged = try? await MindExportService.shared.stageMind(from: archive) {
            upgradeAbsent = !FileManager.default.fileExists(atPath: staged.tempDir.appendingPathComponent("upgrade").path)
            for (name, data) in tree(staged.tempDir) {
                names.append(name)
                if data.range(of: Data(key.utf8)) != nil || data.range(of: Data("MI1 only in the outgoing log".utf8)) != nil { leaks += 1 }
                if data.range(of: Data("MI1 typed on the phone".utf8)) != nil { carried = true }
            }
            await MindExportService.shared.discardStagedMind(staged)
        }
        let generation = StoragePaths.dataRoot.appendingPathComponent("upgrade/generation")
        let original = try? Data(contentsOf: generation)
        log.check("MI1a the Mind archive excludes upgrade state", original != nil && !names.isEmpty && upgradeAbsent)
        let phoneNames = names.filter { $0.hasPrefix("phone-") }
        log.check("MI1 a Mind export carries the conversation and nothing of the phone link: no phone file is in the archive, and neither the phone key nor a text that is only in the outgoing log is anywhere in it",
                  exported && !key.isEmpty && !names.isEmpty && carried && phoneNames.isEmpty && leaks == 0,
                  "exported \(exported) files \(names.count) carried \(carried) phone files \(phoneNames) leaks \(leaks)")

        func bytes() -> [Data?] { Self.phoneFiles.map { try? Data(contentsOf: StoragePaths.dataRoot.appendingPathComponent($0)) } }
        let before = bytes()
        let devices = service.snapshot().devices.count
        let outcome = await manager.performMindImport(from: archive)
        var imported = false
        if case .success = outcome { imported = true }
        log.check("MI1b the import preserves the local generation", imported && original == (try? Data(contentsOf: generation)))
        let same = bytes() == before && KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) == key && manager.phoneLink === service
            && service.snapshot().devices.count == devices && service.snapshot().wipeGeneration == 0 && devices == 1
        await phone.simulator.start()
        let delivered = await transportEventually(10) { self.shown.last == "MI1 only in the outgoing log" }
        h.server.script([MidturnHarness.chatText("MI2 answered after the import")])
        _ = try? await phone.simulator.say("MI2 typed after the import")
        let answered = await transportEventually { self.shown.last == "MI2 answered after the import" }
        _ = await manager._testAwaitIdle()
        log.check("MI2 a Mind import leaves the phone link as it was: its files have the same bytes, the key is the same, the pairing and the generation stand and the phone is not told to erase; what was in the outgoing log is still delivered, and the phone's next text is answered",
                  imported && same && delivered && answered && erasures(phone) == 0,
                  "outcome \(outcome) same \(same) delivered \(delivered) answered \(answered) erased \(erasures(phone))")
    }

    /// Messages of phones that came with an archive are not this install's
    /// to hold.
    private func mindImportedCarriers() async {
        let manager = await fresh()
        let carrier = Message(role: .user, content: "MI3 typed on a phone of another install", originChannel: PhoneLinkService.address)
        manager._testSeedHistory([carrier, Message(role: .assistant, content: "MI3 the answer")])
        let archive = scratchFile("s7-foreign")
        defer { try? FileManager.default.removeItem(at: archive) }
        var exported = true
        do { try await MindExportService.shared.exportMind(to: archive) } catch { exported = false }
        manager._testSeedHistory([h.user("MI3 typed in the terminal")])
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        let heldBefore = manager.phoneCarrierRemovalRefusal(of: [carrier]) == ConversationManager.phoneNoAuthorityRefusal
        let outcome = await manager.performMindImport(from: archive)
        var imported = false
        if case .success = outcome { imported = true }
        let arrived = manager._testMessages.first { $0.content == carrier.content }
        let released = arrived.map { manager.phoneCarrierRemovalRefusal(of: [$0]) == nil } ?? false
        let later = Message(
            role: .user, content: "MI3 typed on this install's phone later", timestamp: Date().addingTimeInterval(5), originChannel: PhoneLinkService.address)
        let stillHeld = manager.phoneCarrierRemovalRefusal(of: [later]) == ConversationManager.phoneNoAuthorityRefusal
        // An import with no message of a phone writes no mark.
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        manager._testSeedHistory([h.user("MI3 again in the terminal")])
        let plain = scratchFile("s7-plain")
        defer { try? FileManager.default.removeItem(at: plain) }
        try? await MindExportService.shared.exportMind(to: plain)
        _ = await manager.performMindImport(from: plain)
        let noMark = manager.phoneCarriersReleasedThrough == nil
        log.check("MI3 messages of phones that come with an imported Mind are another install's: with no phone link to ask about them they are not held in the stores for ever (the release mark is moved past them at the import); a message a phone of this install sends later is held as before; an import with no message of a phone writes no mark",
                  exported && heldBefore && imported && arrived != nil && released && stillHeld && noMark,
                  "exported \(exported) heldBefore \(heldBefore) outcome \(outcome) arrived \(arrived != nil) released \(released) stillHeld \(stillHeld) noMark \(noMark)")
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
    }
}
