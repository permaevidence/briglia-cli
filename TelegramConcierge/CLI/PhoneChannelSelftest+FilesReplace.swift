import BrigliaLink
import Foundation

// Stage S10, Codex round 1 (R2), `manager-files-replace` of
// `__phone-channel-selftest`: the list of a phone's files that wait for their
// text (`phone-media.json`) across a memory replacement. A Mind import or
// `/deleteuserdata` replaces the folders those files are in; whatever happens
// to the list afterwards (its deletion fails, the process ends before it is
// deleted, the import fails half-way), an old entry is never turned into a
// message and never joins a later text. An import that stops before it
// replaces anything leaves the waiting files waiting. Every blob request goes
// to fake hosts on the loopback interface.

extension PhoneManagerLab {
    private func mfScratch(_ name: String) -> URL {
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        return scratch.appendingPathComponent("\(name)-\(UUID().uuidString).mind")
    }

    /// A photo of `phone` that waits for the text `of`, its receipt settled.
    private func mfBuffer(_ manager: ConversationManager, _ phone: TransportPhone, of: String, seed: UInt8, hosts: [String])
        async -> PhoneMediaEntry?
    {
        let before = manager.readPhoneMedia()?.count ?? 0
        _ = try? await phone.simulator.sendFile(flFile(5_000, seed: seed), mimeType: "image/png", fileClass: .photo, attachedTo: of, hosts: hosts, client: flClient)
        let waited = await transportEventually { (manager.readPhoneMedia()?.count ?? 0) == before + 1 }
        guard waited else { return nil }
        // The receipt settled: the replacement's gate is clear.
        let settled = await transportEventually { manager.phoneReplacementRefusal() == nil }
        guard settled else { return nil }
        return manager.readPhoneMedia()?.first { $0.of == of }
    }

    /// Whether a message holds any of the entry's files.
    private func mfHolds(_ manager: ConversationManager, _ entry: PhoneMediaEntry) -> Bool {
        let names = Set((entry.images + entry.documents).map(\.name))
        return manager._testMessages.contains { !names.isDisjoint(with: $0.imageFileNames + $0.documentFileNames) }
    }

    /// The window's pass with no window, then a little time for the link's
    /// own upkeep.
    private func mfExpire(_ manager: ConversationManager) async {
        ConversationManager.phoneMediaWindowSeconds = 0
        await manager.phoneFilesTick()
        await transportPause(0.6)
        await manager.phoneFilesTick()
        _ = await manager._testAwaitIdle()
        ConversationManager.phoneMediaWindowSeconds = 120
    }

    /// The text the entry waited for, sent now: one message, and whether it
    /// carries the entry's files.
    private func mfText(_ manager: ConversationManager, _ phone: TransportPhone, _ text: String, of: String) async -> (arrived: Bool, joined: Bool) {
        h.server.script([MidturnHarness.chatText(text + " answered")])
        _ = try? await phone.simulator.say(text, itemID: of)
        let arrived = await transportEventually { manager._testMessages.contains { $0.content == text } }
        _ = await manager._testAwaitIdle()
        let message = manager._testMessages.first { $0.content == text }
        return (arrived, !(message?.imageFileNames.isEmpty ?? true))
    }

    func s10FilesReplace() async {
        let hosts = await flHosts(2)
        guard hosts.count == 2 else { log.check("SETUP-MF0 two fake hosts", false); return }
        defer { for host in hosts { Task { await host.stop() } } }
        flConfigure(hosts)
        defer {
            ConversationManager.phoneLinkConfigurationForTesting = ChannelWorld.configuration()
            ConversationManager.phoneMediaWindowSeconds = 120
            ConversationManager.phoneMediaDiscardFaultForTesting = false
            MindExportService.failAfterFoldersForTesting = false
            ParallelSessionStore.fsyncDirectoryForTesting = nil
        }
        let bases = hosts.map(\.base)
        // A Mind archive is made and opened with zip and unzip; where they
        // are not installed (a minimal container) the import rows are not
        // run, and say so, as the S7 Mind rows do. MF4 needs no archive.
        func archiveTool(_ name: String) -> Bool {
            var candidates = ["/usr/bin/\(name)", "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
            if let path = ProcessInfo.processInfo.environment["PATH"] { candidates += path.split(separator: ":").map { "\($0)/\(name)" } }
            return candidates.contains { FileManager.default.isExecutableFile(atPath: $0) }
        }
        let canArchive = archiveTool("zip") && archiveTool("unzip")
        if !canArchive { print("· MF1, MF2, MF3, MF5 and MF6 not run: zip and unzip are not installed here (a Mind archive cannot be made or opened)") }

        // MF1: an import whose deletion of the list fails (the list stays,
        // readable). The old entry is not turned into a message by the
        // window's pass, and the text it waited for comes alone.
        if canArchive {
            let manager = await fresh()
            guard let phone = await pair(manager) else { log.check("SETUP-MF1 a phone paired", false); return }
            manager._testSeedHistory([h.user("MF1 typed in the terminal")])
            let archive = mfScratch("mf1")
            defer { try? FileManager.default.removeItem(at: archive) }
            try? await MindExportService.shared.exportMind(to: archive)
            let of = "ab00000000000001"
            guard let entry = await mfBuffer(manager, phone, of: of, seed: 71, hosts: bases) else { log.check("MF1p a photo waits for its text", false); return }
            ConversationManager.phoneMediaDiscardFaultForTesting = true
            let outcome = await manager.performMindImport(from: archive)
            ConversationManager.phoneMediaDiscardFaultForTesting = false
            var imported = false
            if case .success = outcome { imported = true }
            let listStays = FileManager.default.fileExists(atPath: manager.phoneMediaURL.path)
            await mfExpire(manager)
            let promoted = mfHolds(manager, entry)
            let text = await mfText(manager, phone, "MF1 the text the photo waited for", of: of)
            log.check("MF1 an import whose deletion of the waiting list fails (the list stays readable): the old entry is never turned into a message, and the text it waited for comes alone",
                      imported && listStays && !promoted && text.arrived && !text.joined,
                      "outcome \(outcome) listStays \(listStays) promoted \(promoted) text \(text)")
            log.check("MF6 that import does not report full success silently: the note it leaves says the waiting list could not be deleted",
                      imported && (manager.mindImportNote ?? "").contains("waiting for their text"), "\(String(describing: manager.mindImportNote))")
            await endSection()
        }

        // MF2: the process ends between the import's replacement and the
        // list's deletion; the assistant that starts afterwards does not
        // turn the old entry into a message.
        if canArchive {
            let manager = await fresh()
            guard let phone = await pair(manager) else { log.check("SETUP-MF2 a phone paired", false); return }
            manager._testSeedHistory([h.user("MF2 typed in the terminal")])
            let archive = mfScratch("mf2")
            defer { try? FileManager.default.removeItem(at: archive) }
            try? await MindExportService.shared.exportMind(to: archive)
            guard let entry = await mfBuffer(manager, phone, of: "ab00000000000002", seed: 72, hosts: bases) else {
                log.check("MF2p a photo waits for its text", false); return
            }
            // (The deletion is skipped, as if the process had ended there.)
            ConversationManager.phoneMediaDiscardFaultForTesting = true
            let outcome = await manager.performMindImport(from: archive)
            ConversationManager.phoneMediaDiscardFaultForTesting = false
            var imported = false
            if case .success = outcome { imported = true }
            let next = await restartManager()
            let open = await transportEventually { next.phoneLink != nil && next.phoneIntakeIsOpen }
            await mfExpire(next)
            let promoted = mfHolds(next, entry)
            log.check("MF2 the process ends between an import's replacement and the deletion of the waiting list: the assistant that starts afterwards never turns the old entry into a message",
                      imported && open && !promoted, "outcome \(outcome) open \(open) promoted \(promoted)")
            await endSection()
        }

        // MF3: an import that fails once the folders are replaced (a partly
        // applied import never reaches the list's deletion).
        if canArchive {
            let manager = await fresh()
            guard let phone = await pair(manager) else { log.check("SETUP-MF3 a phone paired", false); return }
            manager._testSeedHistory([h.user("MF3 typed in the terminal")])
            let archive = mfScratch("mf3")
            defer { try? FileManager.default.removeItem(at: archive) }
            try? await MindExportService.shared.exportMind(to: archive)
            let of = "ab00000000000003"
            guard let entry = await mfBuffer(manager, phone, of: of, seed: 73, hosts: bases) else { log.check("MF3p a photo waits for its text", false); return }
            MindExportService.failAfterFoldersForTesting = true
            let outcome = await manager.performMindImport(from: archive)
            MindExportService.failAfterFoldersForTesting = false
            var partly = false
            if case .failedApply = outcome { partly = true }
            await mfExpire(manager)
            let promoted = mfHolds(manager, entry)
            let text = await mfText(manager, phone, "MF3 the text the photo waited for", of: of)
            log.check("MF3 an import that fails once the folders are replaced: the old entry is never turned into a message, and the text it waited for comes alone",
                      partly && !promoted && text.arrived && !text.joined, "outcome \(outcome) promoted \(promoted) text \(text)")
            await endSection()
        }

        // MF4: /deleteuserdata whose deletion of the list fails.
        do {
            let manager = await fresh()
            guard let phone = await pair(manager) else { log.check("SETUP-MF4 a phone paired", false); return }
            guard let entry = await mfBuffer(manager, phone, of: "ab00000000000004", seed: 74, hosts: bases) else {
                log.check("MF4p a photo waits for its text", false); return
            }
            ConversationManager.phoneMediaDiscardFaultForTesting = true
            let failures = await manager.deleteAllMemory()
            ConversationManager.phoneMediaDiscardFaultForTesting = false
            let reported = failures.contains { $0.contains("waiting for their text") }
            await mfExpire(manager)
            let promoted = mfHolds(manager, entry)
            log.check("MF4 /deleteuserdata whose deletion of the waiting list fails: it says so, and the old entry is never turned into a message",
                      reported && !promoted, "reported \(reported) promoted \(promoted) \(failures)")
            await endSection()
        }

        // MF5: an import that stops before it replaces anything (here: the
        // free-search session file cannot be discarded) leaves the waiting
        // file waiting; its text joins it.
        if canArchive {
            let manager = await fresh()
            guard let phone = await pair(manager) else { log.check("SETUP-MF5 a phone paired", false); return }
            manager._testSeedHistory([h.user("MF5 typed in the terminal")])
            let archive = mfScratch("mf5")
            defer { try? FileManager.default.removeItem(at: archive) }
            try? await MindExportService.shared.exportMind(to: archive)
            let of = "ab00000000000005"
            guard await mfBuffer(manager, phone, of: of, seed: 75, hosts: bases) != nil else { log.check("MF5p a photo waits for its text", false); return }
            ParallelSessionStore.fsyncDirectoryForTesting = { _ in throw CocoaError(.fileWriteUnknown) }
            let outcome = await manager.performMindImport(from: archive)
            ParallelSessionStore.fsyncDirectoryForTesting = nil
            var before = false
            if case .failedBeforeApply = outcome { before = true }
            let waiting = manager.readPhoneMedia()?.count == 1
            let text = await mfText(manager, phone, "MF5 the text the photo waited for", of: of)
            log.check("MF5 an import that stops before it replaces anything leaves a waiting file waiting: its text comes and joins it",
                      before && waiting && text.arrived && text.joined, "outcome \(outcome) waiting \(waiting) text \(text)")
            await endSection()
        }
    }
}
