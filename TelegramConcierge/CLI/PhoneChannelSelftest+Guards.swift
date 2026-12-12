import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// 0.2.80 (`manager-guards`): a managing program's checked phone removal
/// (`unpair_checked`): by the opaque pairing id only, `keep_a_way` decided
/// in the same main-actor section as the removal on the owner's own phone
/// list and its stored settings, strict fields, every answer marked
/// `checked`; plain `unpair`'s optional `pairing` (the menu).
extension PhoneManagerLab {
    private func guardPhone(_ name: String) async -> TransportPhone {
        let reports = TransportReports()
        var configuration = PhoneSimulator.Configuration()
        configuration.tickMilliseconds = 40
        configuration.sessionSpacing = 0
        configuration.timing = RelayTiming.forTests
        configuration.deviceName = name
        let store = TransportSimStore()
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: clock, configuration: configuration) { reports.add($0) }
        await simulator.start()
        return TransportPhone(store: store, reports: reports, simulator: simulator)
    }

    private func guardPair(_ manager: ConversationManager, _ name: String) async -> TransportPhone? {
        guard case .success(let code) = manager.phonePairingCode() else { return nil }
        let made = await guardPhone(name)
        guard (try? await made.simulator.pair(payload: code.payload)) != nil,
              await transportEventually(8, { await made.simulator.snapshot().reconciled }) else { return nil }
        pairedPhones.append(made)
        return made
    }

    /// A valid phone key whose hex starts with `prefix` (8 hex characters).
    private static func keyStarting(_ prefix: String) -> LinkPublicKey {
        while true {
            let rest = (0..<56).map { _ in "0123456789abcdef".randomElement()! }
            if let key = try? LinkPublicKey(hex: prefix + String(rest)) { return key }
        }
    }

    func guards() async {
        ConversationManager.phonePairingRelaysForTesting = addresses
        defer {
            ConversationManager.phonePairingRelaysForTesting = nil
            ConversationManager.phoneEntriesForTesting = nil
        }
        var manager = await fresh()
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: String?.none, KeychainHelper.telegramChatIdKey: String?.none,
                                       KeychainHelper.phoneAppEnabledKey: String?.none])
        guard let phoneOne = await guardPair(manager, "One"), let phoneTwo = await guardPair(manager, "Two"),
              let entries = manager.pairedPhoneEntries(), entries.count == 2,
              let one = entries.first(where: { $0.name == "One" }), let two = entries.first(where: { $0.name == "Two" }) else {
            log.check("RG setup: two phones paired", false); return
        }
        // A restart of the assistant over the same files and settings.
        func restart() async -> ConversationManager {
            _ = await manager._testAwaitIdle(timeout: 10)
            await manager.stopPhoneLink()
            let made = await h.freshManager()
            self.manager = made
            _ = made.ensurePhoneLink()
            return made
        }
        let dataRoot = manager.phoneLink?.dataDirectory ?? StoragePaths.dataRoot
        func confirmed() -> Set<String> {
            if case .value(let record) = PhoneLinkConfirmations.read(directory: dataRoot) { return Set(record.entries.map(\.id)) }
            return []
        }
        let firstSessions = await transportEventually(10, { confirmed().isSuperset(of: [one.pairing, two.pairing]) })
        log.check("RG21 a phone paired through the running service is confirmed by its first completed session (both pairing ids in the record, with the saved list's digest)",
                  firstSessions, "\(confirmed())")
        // RG21b: what is observed. The link's own `sync` to the phone with no
        // `staleReconcile` count is a newly completed session; with one (a
        // repeat of the `sync` that already reconciled the session, the
        // link's SE14 case) it is not; nor is a `sync` to another phone.
        if let assistantHex = manager.phoneLink?.assistantPublicKeyHex, let assistant = try? LinkPublicKey(hex: assistantHex),
           let message = try? ControlMessage(.reconcile, [.init("echo", .string(String(repeating: "0a", count: 16))), .init("have", .integer(0)), .init("wipe", .integer(0))]),
           let rumor = try? LinkEnvelope(body: .control(message), sentAt: LinkTime(milliseconds: 1)).rumor(from: assistant, to: one.key) {
            let sync = AssistantEffect.transmit(Transmission(recipient: one.key, rumor: rumor, delivery: .ephemeral))
            log.check("RG21b a fresh reconciliation is evidence; a repeated confirmation (staleReconcile) is not; nor a sync to another phone",
                      PhoneLinkService.newlyCompletesSession([sync], with: one.key)
                        && !PhoneLinkService.newlyCompletesSession([.counted(.staleReconcile), sync], with: one.key)
                        && !PhoneLinkService.newlyCompletesSession([sync], with: two.key))
        } else { log.check("RG21b fixture", false) }
        func checked(_ fields: [String: Any]) -> [String: Any] {
            manager.phoneRemote(["action": "unpair_checked"].merging(fields) { $1 })
        }
        func count() -> Int { manager.pairedPhoneEntries()?.count ?? -1 }
        log.check("RG0 every phone in the status carries its pairing id (32 lowercase hex characters), distinct, unlike the short id it is not the key's prefix",
                  ((manager.phoneStatus()["phones"] as? [[String: Any]]) ?? []).compactMap { $0["pairing"] as? String }.count == 2
                    && one.pairing != two.pairing && ConversationManager.validPairingID(one.pairing) && !one.key.hex.hasPrefix(one.pairing))

        // RG17: strict fields; keep_a_way on plain unpair.
        let invalid: [[String: Any]] = [
            [:], ["pairing": 5], ["pairing": "XYZ"], ["pairing": one.pairing.uppercased()],
            ["pairing": one.pairing, "erase": NSNull()], ["pairing": one.pairing, "erase": 1], ["pairing": one.pairing, "erase": "true"],
            ["pairing": one.pairing, "keep_a_way": NSNull()], ["pairing": one.pairing, "keep_a_way": 1], ["pairing": one.pairing, "keep_a_way": "true"],
        ]
        let answers = invalid.map(checked)
        let plainKeep = manager.phoneRemote(["action": "unpair", "phone": one.id, "keep_a_way": true])
        let plainBadPairing = manager.phoneRemote(["action": "unpair", "pairing": "nope"])
        log.check("RG17 invalid fields for unpair_checked → invalid_value, marked; keep_a_way or a bad pairing on plain unpair → invalid_value; nothing removed",
                  answers.allSatisfy { $0["code"] as? String == "invalid_value" && $0["checked"] as? Bool == true }
                    && plainKeep["code"] as? String == "invalid_value" && plainKeep["checked"] == nil
                    && plainBadPairing["code"] as? String == "invalid_value" && count() == 2,
                  "\(answers.map { $0["code"] ?? "?" }) \(plainKeep["code"] ?? "?")")

        // RG5: a pairing nobody has → gone, nothing removed.
        let nobody = String(repeating: "0", count: 32)
        let goneChecked = checked(["pairing": nobody, "erase": true])
        let gonePlain = manager.phoneRemote(["action": "unpair", "pairing": nobody, "erase": true])
        log.check("RG5 a pairing id no phone has → gone (unpair_checked, marked; plain unpair with pairing); nothing removed, no erase owed",
                  goneChecked["code"] as? String == "gone" && goneChecked["checked"] as? Bool == true && gonePlain["code"] as? String == "gone"
                    && count() == 2 && manager.phoneLink?.snapshot().erasuresOwed == 0)

        // RG4: the saved switch off (the running one is on here) → the
        // phones do not count.
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "false")
        let savedOff = checked(["pairing": one.pairing, "keep_a_way": true])
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        log.check("RG4 two phones, no Telegram, the running switch on and the saved switch off → last_way, marked; nothing removed",
                  PhoneExperiment.isEnabled() && savedOff["code"] as? String == "last_way" && savedOff["checked"] as? Bool == true && count() == 2,
                  "\(savedOff)")

        // RG18: the other phone counts only with a usable transport: a saved
        // relay address the service's own conversion accepts.
        let relays = StoragePaths.dataRoot.appendingPathComponent(PhoneLinkDisk.relaysFileName)
        let savedRelays = try? Data(contentsOf: relays)
        var noTransport: [String] = []
        for variant in [nil, "[]", "[\"not a relay\", \"ws://insecure.example.org\"]"] as [String?] {
            if let variant { try? Data(variant.utf8).write(to: relays) } else { try? FileManager.default.removeItem(at: relays) }
            noTransport.append(checked(["pairing": one.pairing, "keep_a_way": true])["code"] as? String ?? "-")
        }
        if let savedRelays { try? savedRelays.write(to: relays) }
        log.check("RG18 the other phone with no saved relay file, [], or only addresses the service refuses, and no Telegram → last_way each time; nothing removed",
                  savedRelays != nil && noTransport == ["last_way", "last_way", "last_way"] && count() == 2, "\(noTransport)")
        let production = PhoneLinkService.Configuration()
        log.check("RG18b the service's own production conversion accepts none of the refused addresses, and a wss:// address",
                  production.endpoint("not a relay") == nil && production.endpoint("ws://insecure.example.org") == nil
                    && production.endpoint("wss://relay.example.org") != nil)

        // RG18c: the saved phone link key must be the running service's
        // (the other phone would not reconnect after a restart otherwise).
        let savedKey = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        var wrongKey: [String] = []
        for variant in [nil, "not-hex", String(repeating: "0b", count: 32), (savedKey.map { " " + $0 + " " })] as [String?] {
            if let variant { try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: variant) }
            else { try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey) }
            wrongKey.append(checked(["pairing": one.pairing, "keep_a_way": true])["code"] as? String ?? "-")
        }
        if let savedKey { try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: savedKey) }
        log.check("RG18c with the service running, the saved phone link key absent, malformed, another key, or with spaces around it, and no Telegram → last_way each time; nothing removed",
                  savedKey != nil && wrongKey == ["last_way", "last_way", "last_way", "last_way"] && count() == 2, "\(wrongKey)")

        // RG18d: the other phone counts only if a restart would recover it
        // from the saved files: a damaged receipts or outbox document,
        // while the service that knows both phones runs, refuses.
        var damaged: [String] = []
        for file in [LinkFile.receipts, LinkFile.outbox] {
            let url = dataRoot.appendingPathComponent(file.rawValue)
            let before = try? Data(contentsOf: url)
            try? Data("{not json".utf8).write(to: url)
            damaged.append(checked(["pairing": one.pairing, "keep_a_way": true, "erase": true])["code"] as? String ?? "-")
            if let before { _ = try? PrivateStorage.writeAtomically(before, to: url, mode: 0o600) } else { try? FileManager.default.removeItem(at: url) }
        }
        log.check("RG18d with the service running, a damaged receipts document, then outbox document → last_way each time; nothing removed, no erase owed",
                  damaged == ["last_way", "last_way"] && count() == 2 && manager.phoneLink?.snapshot().erasuresOwed == 0, "\(damaged)")

        // RG18d (gaps): an established pairing whose receipts document is
        // gone, or whose outbox lacks a number still owed to the other phone
        // (recovery reaches ready either way, with a stream that cannot go
        // on): refused, nothing removed, no erase asked.
        let receiptsFile = dataRoot.appendingPathComponent(LinkFile.receipts.rawValue)
        let receiptsSaved = try? Data(contentsOf: receiptsFile)
        try? FileManager.default.removeItem(at: receiptsFile)
        let noReceipts = checked(["pairing": one.pairing, "keep_a_way": true, "erase": true])["code"] as? String ?? "-"
        if let receiptsSaved { _ = try? PrivateStorage.writeAtomically(receiptsSaved, to: receiptsFile, mode: 0o600) }
        await phoneTwo.simulator.stop()
        manager.phoneLink?.notifyPhones("RG18d: a numbered text the other phone is owed", except: one.key)
        let outboxFile = dataRoot.appendingPathComponent(LinkFile.outbox.rawValue)
        let owed = await transportEventually(10, {
            ((try? Data(contentsOf: outboxFile)).map { String(decoding: $0, as: UTF8.self).contains(two.key.hex) }) ?? false
        })
        let outboxSaved = try? Data(contentsOf: outboxFile)
        try? Data("{\"v\":1,\"entries\":[]}".utf8).write(to: outboxFile)
        let missingOwed = checked(["pairing": one.pairing, "keep_a_way": true, "erase": true])["code"] as? String ?? "-"
        if let outboxSaved { _ = try? PrivateStorage.writeAtomically(outboxSaved, to: outboxFile, mode: 0o600) }
        await phoneTwo.simulator.start()
        _ = await transportEventually(15, { await phoneTwo.simulator.snapshot().reconciled })
        log.check("RG18d the receipts document gone, then a number owed to the other phone missing from the outbox → last_way each time; nothing removed, no erase asked",
                  noReceipts == "last_way" && owed && missingOwed == "last_way" && count() == 2 && manager.phoneLink?.snapshot().erasuresOwed == 0,
                  "\(noReceipts) owed \(owed) \(missingOwed)")

        // RG18f: the evidence is bound to the saved relay list: changed
        // (an address no phone was told), nothing counts; restored, the
        // same evidence counts again.
        let relaysURL = dataRoot.appendingPathComponent(PhoneLinkDisk.relaysFileName)
        let relaysBefore = try? Data(contentsOf: relaysURL)
        var moved = (relaysBefore.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String]) ?? []
        moved.append(moved.first.map { $0.replacingOccurrences(of: "127.0.0.1", with: "127.0.0.2") } ?? "ws://127.0.0.2:1")
        if let data = try? JSONSerialization.data(withJSONObject: moved) { try? data.write(to: relaysURL) }
        let afterMove = checked(["pairing": one.pairing, "keep_a_way": true])["code"] as? String ?? "-"
        if let relaysBefore { try? relaysBefore.write(to: relaysURL) }
        // What the guard counts now, read only (nothing is removed).
        func countsNow() -> Set<String> {
            guard let link = manager.phoneLink, let key = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey), let relays = link.relayList,
                  let counted = PhoneLinkRecovery.countable(keyHex: key, relays: relays, canonical: link.canonicalRelay, directory: dataRoot) else { return [] }
            return counted.confirmed
        }
        let afterRestore = countsNow()
        log.check("RG18f the saved relay file changed in isolation after the phones were confirmed → last_way; restored with nothing else changed (the relay version did not move) → the same evidence counts again; nothing removed",
                  moved.count >= 2 && afterMove == "last_way" && count() == 2 && afterRestore.isSuperset(of: [one.pairing, two.pairing]),
                  "\(afterMove) \(afterRestore)")

        // RG18f (migration): a real change A → B → A through the service
        // (the version moves twice; the online phones take the
        // announcements but open no new session): the old evidence never
        // counts again, until each phone completes a session.
        let dialled = (relaysBefore.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String])?.first ?? ""
        let extra = dialled.replacingOccurrences(of: ":\(URL(string: dialled)?.port ?? 0)", with: ":\((URL(string: dialled)?.port ?? 0) + 1)")
        var migrated = false
        if let link = manager.phoneLink, extra != dialled, case .success = link.changeRelays(.add(extra), defaults: []),
           case .success = link.changeRelays(.remove(extra), defaults: []) { migrated = true }
        let afterMigration = checked(["pairing": one.pairing, "keep_a_way": true])["code"] as? String ?? "-"
        let staleAfterMigration = countsNow().isEmpty
        await phoneOne.simulator.stop(); await phoneTwo.simulator.stop()
        await phoneOne.simulator.start(); await phoneTwo.simulator.start()
        let reacquired = await transportEventually(15, { countsNow().isSuperset(of: [one.pairing, two.pairing]) })
        log.check("RG18f a migration A → B → A: the evidence from before does not count (last_way), even with the first list back; new sessions at the current version count again",
                  migrated && afterMigration == "last_way" && staleAfterMigration && reacquired && count() == 2,
                  "migrated \(migrated) \(afterMigration) reacquired \(reacquired)")
        // RG18f (relay state lost): after the migration, the relay state's
        // file gone (or unreadable): its identity with it, so no version can
        // pass for the recorded one; nothing counts until it is back.
        let relayStateURL = dataRoot.appendingPathComponent(PhoneSideFiles.relayStateFileName)
        let relayStateSaved = try? Data(contentsOf: relayStateURL)
        try? FileManager.default.removeItem(at: relayStateURL)
        let stateGone = countsNow().isEmpty
        try? Data("{not json".utf8).write(to: relayStateURL)
        let stateUnreadable = countsNow().isEmpty
        if let relayStateSaved { _ = try? PrivateStorage.writeAtomically(relayStateSaved, to: relayStateURL, mode: 0o600) }
        log.check("RG18f the relay state's file gone, or unreadable, after a migration → nothing counts; restored → the evidence counts again",
                  relayStateSaved != nil && stateGone && stateUnreadable && countsNow().isSuperset(of: [one.pairing, two.pairing]))

        // Provenance: a saved list whose first address the service refuses
        // (the relay set's endpoints skip it): a session through the valid
        // one is still seen as through a saved relay.
        if let relaysBefore, let list = try? JSONSerialization.jsonObject(with: relaysBefore) as? [String],
           let mixed = try? JSONSerialization.data(withJSONObject: ["not a relay"] + list) {
            try? mixed.write(to: relaysURL)
            manager = await restart()
            await phoneOne.simulator.stop(); await phoneTwo.simulator.stop()
            await phoneOne.simulator.start(); await phoneTwo.simulator.start()
            let mixedSeen = await transportEventually(15, { countsNow().isSuperset(of: [one.pairing, two.pairing]) })
            try? relaysBefore.write(to: relaysURL)
            manager = await restart()
            await phoneOne.simulator.stop(); await phoneTwo.simulator.stop()
            await phoneOne.simulator.start(); await phoneTwo.simulator.start()
            let back = await transportEventually(15, { countsNow().isSuperset(of: [one.pairing, two.pairing]) })
            log.check("RG18f a saved list with a refused address before the valid one: sessions through the valid relay are seen as through a saved relay (the endpoint index is the relay set's own)",
                      mixedSeen && back, "mixed \(mixedSeen) back \(back)")
        } else { log.check("RG18f provenance fixture", false) }

        // RG18e: confirmed for the saved key. Another valid key saved before
        // the assistant starts (the files made under the first): nothing
        // counts. Then a legacy installation (no record): nothing counts
        // until a message from the other phone is opened.
        let firstKey = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: String(repeating: "0c", count: 32))
        manager = await restart()
        let underOther = manager.pairedPhoneEntries() ?? []
        let otherKeyAnswer = underOther.first(where: { $0.name == "One" }).map { checked(["pairing": $0.pairing, "keep_a_way": true])["code"] as? String ?? "-" } ?? "no entry"
        if let firstKey { try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: firstKey) }
        await phoneOne.simulator.stop()
        await phoneTwo.simulator.stop()
        try? FileManager.default.removeItem(at: PhoneLinkConfirmations.url(dataRoot))
        manager = await restart()
        let legacyAnswer = checked(["pairing": one.pairing, "keep_a_way": true])["code"] as? String ?? "-"
        await phoneOne.simulator.start()
        await phoneTwo.simulator.start()
        let reconfirmed = await transportEventually(15, { confirmed().isSuperset(of: [one.pairing, two.pairing]) })
        log.check("RG18e another valid key saved before the restart → last_way (the phones are not confirmed for it); a legacy installation (no record) → last_way until each phone completes a session",
                  underOther.count == 2 && otherKeyAnswer == "last_way" && legacyAnswer == "last_way" && reconfirmed && count() == 2,
                  "\(otherKeyAnswer) \(legacyAnswer) \(confirmed())")

        // RG18h: the record's write failing before its rename, then after
        // it: the sessions go through, the link's own failed saves do not
        // move; the first leaves the phones unconfirmed until a later
        // session, the second leaves the entries readable (also after a
        // restart).
        let recordURL = PhoneLinkConfirmations.url(dataRoot)
        func sessionsAgain() async {
            await phoneOne.simulator.stop(); await phoneTwo.simulator.stop()
            await phoneOne.simulator.start(); await phoneTwo.simulator.start()
        }
        try? FileManager.default.removeItem(at: recordURL)
        try? FileManager.default.createDirectory(at: recordURL, withIntermediateDirectories: false)
        manager = await restart()
        let savesBefore = manager.phoneLink?.failedLinkSavesForTesting ?? -1
        await sessionsAgain()
        let failedOnce = await transportEventually(15, { (manager.phoneLink?.confirmationWriteFailuresForTesting ?? 0) >= 1 })
        let linkSaves = manager.phoneLink?.failedLinkSavesForTesting ?? -2
        let readyAfterFailure = manager.phoneLink?.snapshot().pause == nil
        try? FileManager.default.removeItem(at: recordURL)
        await sessionsAgain()
        let laterSession = await transportEventually(15, { confirmed().isSuperset(of: [one.pairing, two.pairing]) })
        try? FileManager.default.removeItem(at: recordURL)
        PrivateStorage.failPostRenameBarrierForTesting = { $0.hasSuffix(PhoneLinkConfirmations.fileName) }
        manager = await restart()
        await sessionsAgain()
        let afterUncertain = await transportEventually(15, { confirmed().isSuperset(of: [one.pairing, two.pairing]) })
        PrivateStorage.failPostRenameBarrierForTesting = nil
        manager = await restart()
        let afterRestart = confirmed().isSuperset(of: [one.pairing, two.pairing])
        _ = await transportEventually(10, { await phoneTwo.simulator.snapshot().reconciled })
        log.check("RG18h the record's write failing before its rename → the sessions complete, the link's failed saves unchanged, the link ready, the phones unconfirmed until a later session; failing after its rename → the entries read back and count, and after a restart",
                  failedOnce && linkSaves == savesBefore && readyAfterFailure && laterSession && afterUncertain && afterRestart && count() == 2,
                  "failed \(failedOnce) saves \(savesBefore)→\(linkSaves) later \(laterSession) uncertain \(afterUncertain) restart \(afterRestart)")

        // RG19: a pairing offer that would make the assistant's key while
        // the pairing file lists phones is refused; no key is made.
        let pairingsURL = dataRoot.appendingPathComponent(LinkFile.pairings.rawValue)
        let pairingsBefore = try? Data(contentsOf: pairingsURL)
        try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        manager = await restart()
        var offerCode = "made"
        if case .failure(let why) = manager.phonePairingCode() { offerCode = why.code }
        // Through the menu's own action: the page shows the instruction.
        var page = MenuEnvironment()
        let current = manager
        page.phone.enabled = { true }
        page.phone.remote = { current.phoneRemote($0) }
        let menu = MenuWorkflow(env: page, runner: SetupJobRunner(secrets: [:]))
        let shown = (try? menu.performPhoneAction("phone_pair", [:], checkpoint: {})) ?? nil
        _ = chmod(pairingsURL.path, 0)
        var unreadableCode = "made"
        if case .failure(let why) = manager.phonePairingCode() { unreadableCode = why.code }
        _ = chmod(pairingsURL.path, 0o600)
        let keyMade = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) != nil
        let pairingsAfter = try? Data(contentsOf: pairingsURL)
        if let firstKey { try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: firstKey) }
        manager = await restart()
        let shownText = shown?.1 ?? ""
        log.check("RG19 an offer while no key is saved and the pairing file lists phones, or cannot be read → refused (files), no key made, the pairing file unchanged; the menu's Pair shows the reset-and-pair-again instruction",
                  offerCode == "files" && unreadableCode == "files" && !keyMade && pairingsBefore != nil && pairingsAfter == pairingsBefore && count() == 2
                    && shown?.0 == false && (shownText.contains("Reset phone link") || shownText.contains("Azzera il collegamento")),
                  "\(offerCode) \(unreadableCode) key made \(keyMade) shown \(shownText)")
        _ = await transportEventually(10, { await phoneTwo.simulator.snapshot().reconciled })

        // A request in flight on disk (a `.started` record, which a restart
        // settles with a save) is simulated by the check, not refused.
        let receiptsURL = dataRoot.appendingPathComponent(LinkFile.receipts.rawValue)
        var receipts = ((try? Data(contentsOf: receiptsURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])
            ?? ["v": 1, "devices": [Any](), "requests": [Any](), "dropped": [Any]()]
        let generation = manager.phoneLink?.assistantPublicKeyHex.flatMap { try? LinkPublicKey(hex: $0) }
            .flatMap { PhoneLinkRecovery.recoverableDevices(assistant: $0, directory: dataRoot) }?
            .first(where: { $0.key.hex == one.key.hex })?.pairingGeneration ?? 1
        var requests = receipts["requests"] as? [[String: Any]] ?? []
        requests.append(["key": one.key.hex, "pairing": generation, "id": "rg-in-flight-1", "type": ControlType.keyAdd.rawValue, "gen": 0,
                         "deadline": Int(Date().timeIntervalSince1970) + 3600, "state": "started"])
        receipts["requests"] = requests
        if let data = try? JSONSerialization.data(withJSONObject: receipts) { _ = try? PrivateStorage.writeAtomically(data, to: receiptsURL, mode: 0o600) }
        let plantedReads = (try? Data(contentsOf: receiptsURL)).map { String(decoding: $0, as: UTF8.self).contains("rg-in-flight-1") } ?? false

        // RG1 / RG3: with the saved relays back, the other phone may go;
        // then the last one with no Telegram → last_way.
        let first = checked(["pairing": one.pairing, "keep_a_way": true])
        let last = checked(["pairing": two.pairing, "keep_a_way": true, "erase": true])
        log.check("RG1/RG3 one phone removed while another with a usable relay remains (a `.started` request record on disk does not refuse); the last phone with no Telegram and keep_a_way → last_way; it stays, no erase owed",
                  plantedReads && first["ok"] as? Bool == true && last["code"] as? String == "last_way" && count() == 1
                    && manager.pairedPhoneEntries()?.first?.pairing == two.pairing && manager.phoneLink?.snapshot().erasuresOwed == 0,
                  "\(first) \(last)")

        // RG18g: RE39 through the running service. The relay ignores a new
        // phone's subscription, so the computer's pairing answer never
        // reaches it; it repeats its request, then restarts unpaired. The
        // computer lists it, it never completes a session, and it does not
        // count.
        await relay?.setFaults { $0.deafToRequests = true }
        var lostAnswer: TransportPhone?
        var listedAfterLoss = false
        if case .success(let code) = manager.phonePairingCode() {
            let made = await guardPhone("Lost answer")
            if (try? await made.simulator.pair(payload: code.payload)) != nil {
                lostAnswer = made
                pairedPhones.append(made)
                listedAfterLoss = await transportEventually(10, { count() == 2 })
                await transportPause(2)   // a repeated request, if it makes one
                await made.simulator.stop()
            }
        }
        await relay?.setFaults { $0.deafToRequests = false }
        let lostEntry = manager.pairedPhoneEntries()?.first { $0.name == "Lost answer" }
        let erasesBefore = manager.phoneLink?.snapshot().erasuresOwed ?? -1
        let onlyWorking = checked(["pairing": two.pairing, "keep_a_way": true, "erase": true])["code"] as? String ?? "-"
        log.check("RG18g a phone whose pairing answer was lost (it repeats, then restarts unpaired) is listed but never completes a session: removing the only working phone with keep_a_way → last_way; nothing removed, no erase asked",
                  lostAnswer != nil && listedAfterLoss && lostEntry != nil && !confirmed().contains(lostEntry?.pairing ?? "-")
                    && onlyWorking == "last_way" && count() == 2 && manager.phoneLink?.snapshot().erasuresOwed == erasesBefore,
                  "\(onlyWorking) listed \(listedAfterLoss)")
        if let lostEntry { _ = checked(["pairing": lostEntry.pairing]) }

        // RG16: unreadable settings are never the default-on switch nor
        // "no Telegram"; refused even with a bot that would count.
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: "424242:AAsyntheticGuardsTokenxxxxxxxxxx", KeychainHelper.telegramChatIdKey: "424242"])
        let secrets = HostStoredState.settingsFile.path
        _ = chmod(secrets, 0)
        let unreadable = checked(["pairing": two.pairing, "keep_a_way": true])
        _ = chmod(secrets, 0o600)
        log.check("RG16 unreadable settings → refused (last_way, could not confirm), marked; the phone stays",
                  unreadable["code"] as? String == "last_way" && unreadable["checked"] as? Bool == true && count() == 1, "\(unreadable)")

        // RG2: Telegram configured → the last phone may go.
        let removed = checked(["pairing": two.pairing, "keep_a_way": true])
        log.check("RG2 the last phone with Telegram configured and keep_a_way → removed, marked",
                  removed["ok"] as? Bool == true && removed["checked"] as? Bool == true && count() == 0, "\(removed)")

        // RG14: short ids that collide, and a key paired again (seam).
        let assistant = String(repeating: "ab", count: 32)
        let keyA = Self.keyStarting("c91f5fde"), keyB = Self.keyStarting("c91f5fde")
        func entry(_ key: LinkPublicKey, _ name: String, _ generation: Int64, at time: Int64 = 1_800_000_000, epoch: String = PhoneLinkEpoch.none) -> ConversationManager.PhoneEntry {
            ConversationManager.PhoneEntry(id: LinkEnvelope.shortID(of: key), key: key, name: name, pairedAt: time,
                                           pairing: ConversationManager.pairingID(assistant: assistant, phone: key, generation: generation,
                                                                                  pairedAt: time, resetEpoch: epoch))
        }
        let a1 = entry(keyA, "A", 1), b1 = entry(keyB, "B", 2), a3 = entry(keyA, "A", 3), a1Later = entry(keyA, "A", 1, at: 1_800_000_900)
        let a1AfterReset = entry(keyA, "A", 1, epoch: String(repeating: "5a", count: 16))   // same key, generation and second; the epoch moved
        ConversationManager.phoneEntriesForTesting = { [b1] }
        let afterAWent = checked(["pairing": a1.pairing, "erase": true])
        let plainAfterAWent = manager.phoneRemote(["action": "unpair", "pairing": a1.pairing, "erase": true])
        ConversationManager.phoneEntriesForTesting = { [a3] }
        let pairedAgain = checked(["pairing": a1.pairing, "erase": true])
        ConversationManager.phoneEntriesForTesting = { [a1Later] }
        let afterReset = checked(["pairing": a1.pairing, "erase": true])
        ConversationManager.phoneEntriesForTesting = { [a1AfterReset] }
        let sameSecond = checked(["pairing": a1.pairing, "erase": true])
        let sameSecondMenu = manager.phoneRemote(["action": "unpair", "pairing": a1.pairing, "erase": true])
        ConversationManager.phoneEntriesForTesting = nil
        log.check("RG14 the confirmed phone went and another with the same short id remains → gone; the same key paired again (later generation; or same generation at a later time, after an interrupted reset) → gone; nothing removed or erased",
                  a1.id == b1.id && a1.pairing != b1.pairing && a1.pairing != a3.pairing && a1.pairing != a1Later.pairing
                    && a1.pairing != a1AfterReset.pairing && sameSecond["code"] as? String == "gone" && sameSecondMenu["code"] as? String == "gone"
                    && afterAWent["code"] as? String == "gone" && plainAfterAWent["code"] as? String == "gone" && pairedAgain["code"] as? String == "gone"
                    && afterReset["code"] as? String == "gone" && manager.phoneLink?.snapshot().erasuresOwed == 0)
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: String?.none, KeychainHelper.telegramChatIdKey: String?.none])

        // RG14 (reset order): an epoch write that fails before its rename
        // refuses the reset (storage) and changes nothing; one whose
        // durability is not confirmed stops the reset before anything is
        // removed (unknown_outcome) with the ids changed; asking again
        // completes it.
        guard await guardPair(manager, "Three") != nil, await guardPair(manager, "Four") != nil,
              let pairedNow = manager.pairedPhoneEntries(), pairedNow.count == 2 else {
            log.check("RG14 reset: two phones paired again", false); return
        }
        let idsBefore = Set(pairedNow.map(\.pairing))
        // A waiting whole-store settings change, staged before both failed
        // epoch writes: the epoch write never touches the settings store.
        let stagedDigest = SettingsDigest.ofStore(KeychainHelper.loadSnapshot())
        var stagedChange = PreparedChange(origin: "rg14", label: "rg14", epoch: 0)
        stagedChange.storeDigest = stagedDigest
        _ = try? SettingsPendingStore.update { doc in
            doc.slots["ai"] = SettingsPendingStore.Slot(staged: SettingsPendingStore.Staged(ticket: "rg14-ticket", change: stagedChange, stagedAt: Date()), active: nil)
        }
        let epochURL = PhoneLinkEpoch.url(dataRoot)
        // Both failed resets through the menu's own action, with a code the
        // page shows: the reset's own instruction, and the code kept.
        var resetPage = MenuEnvironment()
        let resetManager = manager
        resetPage.phone.enabled = { true }
        resetPage.phone.remote = { resetManager.phoneRemote($0) }
        let resetMenu = MenuWorkflow(env: resetPage, runner: SetupJobRunner(secrets: [:]))
        let codeShown = ((try? resetMenu.performPhoneAction("phone_pair", [:], checkpoint: {})) ?? nil)?.0 == true && resetMenu.phoneCode != nil
        let serial = resetMenu.phoneCode?.serial
        try? FileManager.default.removeItem(at: epochURL)
        try? FileManager.default.createDirectory(at: epochURL, withIntermediateDirectories: false)
        let notWrittenShown = (try? resetMenu.performPhoneAction("phone_reset", [:], checkpoint: {})) ?? nil
        try? FileManager.default.removeItem(at: epochURL)
        let codeKeptAfterRefusal = resetMenu.phoneCode?.serial == serial && serial != nil
        let readyAfterRefusal = manager.phoneLink?.snapshot().pause == nil
        let idsAfterRefusal = Set(manager.pairedPhoneEntries()?.map(\.pairing) ?? [])
        PrivateStorage.failPostRenameBarrierForTesting = { $0.hasSuffix(PhoneLinkEpoch.fileName) }
        let notDurableShown = (try? resetMenu.performPhoneAction("phone_reset", [:], checkpoint: {})) ?? nil
        PrivateStorage.failPostRenameBarrierForTesting = nil
        let openBeforeCancel = manager.phoneLink?.openOfferSerial
        _ = try? resetMenu.performPhoneAction("phone_pair_cancel", [:], checkpoint: {})
        let cancelled = openBeforeCancel == serial && manager.phoneLink?.openOfferSerial == 0
        log.check("RG14 through the menu with a code showing: the reset refused by a failed epoch write says nothing changed and keeps the code; the uncertain one says to run the reset again; the code can still be cancelled",
                  codeShown && notWrittenShown?.0 == false
                    && ((notWrittenShown?.1 ?? "").contains("Nothing was changed") || (notWrittenShown?.1 ?? "").contains("Non \u{00e8} cambiato nulla")),
                  "\(String(describing: notWrittenShown)) \(String(describing: notDurableShown)) kept \(codeKeptAfterRefusal) cancelled \(String(describing: cancelled))")
        log.check("RG14 the menu: the code survives the refused reset; the uncertain reset's text is the run-it-again instruction; Cancel works",
                  codeKeptAfterRefusal && notDurableShown?.0 == false
                    && ((notDurableShown?.1 ?? "").contains("Run it again") || (notDurableShown?.1 ?? "").contains("Eseguilo di nuovo")) && cancelled == true,
                  "\(String(describing: notDurableShown)) cancelled \(String(describing: cancelled))")
        let idsAfterUncertain = Set(manager.pairedPhoneEntries()?.map(\.pairing) ?? [])
        let staleAnswer = checked(["pairing": pairedNow[0].pairing, "erase": true])["code"] as? String ?? "-"
        let epochRead = PhoneLinkEpoch.read(directory: dataRoot)
        let stagedSurvived = (try? SettingsPendingStore.read())?.slots["ai"]?.staged?.change.storeDigest == stagedDigest
            && SettingsDigest.ofStore(KeychainHelper.loadSnapshot()) == stagedDigest
        _ = try? SettingsPendingStore.update { doc in doc.slots["ai"] = nil }
        // The epoch unreadable: no removal by pairing id (checked or the
        // menu's), whatever the id; nothing removed, no erase asked.
        let epochSaved = try? Data(contentsOf: epochURL)
        try? Data("{not json".utf8).write(to: epochURL)
        let nowPaired = manager.pairedPhoneEntries() ?? []
        let unreadableChecked = nowPaired.first.map { checked(["pairing": $0.pairing, "erase": true])["code"] as? String ?? "-" } ?? "none"
        let unreadableMenu = nowPaired.first.map { manager.phoneRemote(["action": "unpair", "pairing": $0.pairing, "erase": true])["code"] as? String ?? "-" } ?? "none"
        let unreadableUntouched = (manager.pairedPhoneEntries()?.count ?? -1) == 2 && manager.phoneLink?.snapshot().erasuresOwed == 0
        // A session completed while the epoch cannot be read records nothing.
        let recordBefore = try? Data(contentsOf: PhoneLinkConfirmations.url(dataRoot))
        for phone in pairedPhones.suffix(2) { await phone.simulator.stop(); await phone.simulator.start() }
        await transportPause(3)
        let recordDuring = try? Data(contentsOf: PhoneLinkConfirmations.url(dataRoot))
        if let epochSaved { _ = try? PrivateStorage.writeAtomically(epochSaved, to: epochURL, mode: 0o600) }
        // Readable again: an id computed with the fallback authorizes nothing.
        let fallbackLater = nowPaired.first.map { checked(["pairing": $0.pairing, "erase": true])["code"] as? String ?? "-" } ?? "none"
        log.check("RG14 the epoch unreadable: a session completed meanwhile records no evidence; once readable, an id computed with the fallback → gone; nothing removed",
                  recordDuring == recordBefore && fallbackLater == "gone" && (manager.pairedPhoneEntries()?.count ?? -1) == 2, fallbackLater)
        manager = await restart()
        let idsAfterRestart = Set(manager.pairedPhoneEntries()?.map(\.pairing) ?? [])
        // RG18d (real recovery): the receipts document lost, then a real
        // restart (which writes an empty one), another completed session and
        // another restart: the phones never count again in this wipe
        // generation; nothing removed, no erase asked.
        let others = manager.pairedPhoneEntries() ?? []
        try? FileManager.default.removeItem(at: dataRoot.appendingPathComponent(LinkFile.receipts.rawValue))
        manager = await restart()
        let receiptsBack = FileManager.default.fileExists(atPath: dataRoot.appendingPathComponent(LinkFile.receipts.rawValue).path)
        for phone in pairedPhones.suffix(2) { await phone.simulator.stop(); await phone.simulator.start() }
        _ = await transportEventually(10, { await pairedPhones.last?.simulator.snapshot().reconciled ?? false })
        let afterSession = others.first.map { checked(["pairing": $0.pairing, "keep_a_way": true])["code"] as? String ?? "-" } ?? "none"
        manager = await restart()
        let afterSecondRestart = others.first.map { checked(["pairing": $0.pairing, "keep_a_way": true])["code"] as? String ?? "-" } ?? "none"
        log.check("RG18d through a real recovery: the receipts document lost, recreated empty by a restart; after another completed session and another restart → last_way each time; nothing removed, no erase asked",
                  receiptsBack && afterSession == "last_way" && afterSecondRestart == "last_way" && (manager.pairedPhoneEntries()?.count ?? -1) == 2
                    && manager.phoneLink?.snapshot().erasuresOwed == 0, "\(afterSession) \(afterSecondRestart)")
        let finished = manager.resetPhoneLink()
        log.check("RG14 the epoch unreadable → files for unpair_checked and the menu's unpair by pairing; the phones and their erase state unchanged",
                  unreadableChecked == "files" && unreadableMenu == "files" && unreadableUntouched, "\(unreadableChecked) \(unreadableMenu)")
        log.check("RG14 reset order: epoch not written → nothing changed, the link still ready; written without confirmed durability → no phone removed, the ids changed (an earlier confirmation → gone); a waiting whole-store settings change survives both; a fresh read and a restart see the new epoch; asking again completes the reset",
                  readyAfterRefusal && stagedSurvived && idsAfterRefusal == idsBefore && idsAfterUncertain.count == 2
                    && idsAfterUncertain.isDisjoint(with: idsBefore) && staleAnswer == "gone" && PhoneLinkEpoch.valid(epochRead)
                    && idsAfterRestart == idsAfterUncertain && finished.ok && (manager.pairedPhoneEntries() ?? [pairedNow[0]]).isEmpty,
                  "\(staleAnswer) \(finished.code)")
    }
}
