import BrigliaLink
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// 0.2.80 (`removal-guards`): the guarded bot removal, `setup-api
/// telegram-remove` (`expect_masked_token`, `keep_a_way`). `setup-api`
/// children under the group's private roots; the seams between
/// preparation and commit run in this process. Synthetic tokens only.
enum HostContractRemovalGuards {
    static let token = "123456789:AAsyntheticRemovalGuardTokenxxxxxxxxx"
    static let sameMask = "12345XXXXsyntheticRemovalGuardTokenOTHERxxxx"   // the same first five and last four characters
    static let otherToken = "987654321:AAotherSyntheticTokenzzzzzzzzzzzzzzzzz"
    static let phoneKey = String(repeating: "07", count: 32)
    static let otherPhoneKey = String(repeating: "09", count: 32)

    static func seedBot(_ value: String = token) {
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: value, KeychainHelper.telegramChatIdKey: "4242"])
    }
    static var bot: String? { HostContractPairing.stored(KeychainHelper.telegramBotTokenKey) }
    static var masked: String { WizardIO.masked(token) }
    static var pairingsFile: URL { StoragePaths.dataRoot.appendingPathComponent("phone-link.json") }
    static var relaysFile: URL { StoragePaths.dataRoot.appendingPathComponent(PhoneLinkDisk.relaysFileName) }

    static let validRelays = "[\"wss://relay.example.org\"]"
    static let seededRelayStateID = String(repeating: "5e", count: 16)
    static var relayStateFile: URL { StoragePaths.dataRoot.appendingPathComponent(PhoneSideFiles.relayStateFileName) }

    /// The digest a running service records for the seeded saved list.
    static var seededRelayDigest: String {
        PhoneLinkConfirmations.relayDigest(["wss://relay.example.org"], canonical: PhoneLinkConfirmations.productionCanonical)
    }

    static var devicePublic: LinkPublicKey? { (try? LinkSecretKey(hex: String(repeating: "01", count: 32)))?.publicKey }
    static var receiptsFile: URL { StoragePaths.dataRoot.appendingPathComponent(LinkFile.receipts.rawValue) }

    /// The seeded phone's pairing id under the phone link key `key`.
    static func seededPairingID(key: String = phoneKey) -> String? {
        guard let assistant = try? LinkSecretKey(hex: key), let device = devicePublic else { return nil }
        return ConversationManager.pairingID(assistant: assistant.publicKey.hex, phone: device, generation: 1, pairedAt: 1,
                                             resetEpoch: PhoneLinkEpoch.read())
    }

    /// One paired phone on disk under `phoneKey` (as the link writes it),
    /// with one usable saved relay address, confirmed for that key in the
    /// writer's record (as a pairing completed by the running service is).
    static let emptyReceipts = "{\"v\":1,\"devices\":[],\"requests\":[],\"dropped\":[]}"

    /// `acked`: what the phone acknowledged of its one numbered message (1:
    /// nothing is owed; 0: number 1 is owed, and must be in the outbox).
    /// A receipts document is written, as a running service's recovery
    /// writes one before any session.
    static func seedPhone(key: String? = phoneKey, confirmed: Bool = true, acked: Int = 1) {
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: key ?? phoneKey)
        try? Data(validRelays.utf8).write(to: relaysFile)
        let device = devicePublic?.hex ?? ""
        let json = "{\"v\":1,\"wipe\":0,\"pairings\":1,\"devices\":[{\"key\":\"\(device)\",\"name\":\"Guard phone\","
            + "\"paired\":1,\"pairing\":1,\"counter\":1,\"acked\":\(acked),\"floor\":0,\"cutoff\":0,\"wipeAcked\":0}],\"retired\":[]}"
        try? PrivateStorage.writeAtomically(Data(json.utf8), to: pairingsFile, mode: 0o600)
        try? PrivateStorage.writeAtomically(Data(emptyReceipts.utf8), to: receiptsFile, mode: 0o600)
        if confirmed, let id = seededPairingID(key: key ?? phoneKey) {
            var relayState = PhoneRelayStateDocument()
            relayState.id = seededRelayStateID
            _ = PhoneSideFiles(directory: StoragePaths.dataRoot).save(relayState, PhoneSideFiles.relayStateFileName)
            _ = PhoneLinkConfirmations.write(PhoneLinkConfirmations.Record(entries: [
                PhoneLinkConfirmations.Entry(id: id, relays: seededRelayDigest, version: relayState.version, state: seededRelayStateID)]))
        } else { try? PhoneLinkConfirmations.remove() }
    }
    static func clearPhones() {
        try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        try? FileManager.default.removeItem(at: pairingsFile)
        try? FileManager.default.removeItem(at: relaysFile)
        try? FileManager.default.removeItem(at: receiptsFile)
        try? FileManager.default.removeItem(at: relayStateFile)
        try? PhoneLinkConfirmations.remove()
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
    }

    static func remove(_ body: [String: Any]) -> [String: Any]? { HostContractProviderOps.setupAPI("telegram-remove", body) }
    static func code(_ reply: [String: Any]?) -> String? { HostContractProviderOps.code(reply) }

    static func run(_ log: HostCheckLog) async {
        clearPhones()
        seedBot()
        invalidFields(log)
        changedBot(log)
        lastWay(log)
        await betweenPreparationAndCommit(log)
        clearPhones()
    }

    // RG13: strict fields; the guard fields refused in `apply` at both levels.
    private static func invalidFields(_ log: HostCheckLog) {
        let bodies: [[String: Any]] = [
            ["keep_a_way": NSNull()], ["keep_a_way": 1], ["keep_a_way": 0], ["keep_a_way": "true"],
            ["expect_masked_token": 5], ["expect_masked_token": ""], ["expect_masked_token": String(repeating: "m", count: 201)],
            ["bogus": true], ["request_id": "abcdefgh1234"],
        ]
        let codes = bodies.map { code(remove($0)) }
        let topLevel = HostContractProviderOps.setupAPI("apply", ["telegram": ["remove": true], "keep_a_way": true, "expect_masked_token": masked])
        let inSection = HostContractProviderOps.setupAPI("apply", ["telegram": ["remove": true, "keep_a_way": true]])
        log.check("RG13 invalid telegram-remove fields → invalid_value; apply with a guard field at its top level or in its Telegram section → invalid_value; the bot stays",
                  codes.allSatisfy { $0 == "invalid_value" } && code(topLevel) == "invalid_value" && code(inSection) == "invalid_value" && bot == token,
                  "\(codes) \(String(describing: code(topLevel))) \(String(describing: code(inSection)))")
    }

    // RG6, RG10: another bot is stored; the unguarded apply as today.
    private static func changedBot(_ log: HostCheckLog) {
        let changed = remove(["expect_masked_token": WizardIO.masked(otherToken)])
        log.check("RG6 a replaced bot (its mask is not the displayed one) → bot_changed; the bot stays",
                  code(changed) == "bot_changed" && bot == token, "\(changed ?? [:])")
        let plain = HostContractProviderOps.setupAPI("apply", ["telegram": ["remove": true]])
        log.check("RG10 apply's removal without guard fields: removed, as before",
                  plain?["ok"] as? Bool == true && bot == nil, "\(plain ?? [:])")
        seedBot()
        let matching = remove(["expect_masked_token": masked])
        log.check("RG6b the displayed mask matches → removed", matching?["ok"] as? Bool == true && bot == nil, "\(matching ?? [:])")
        seedBot()
    }

    // RG8, RG9, the saved switch: the remaining way, offline.
    private static func lastWay(_ log: HostCheckLog) {
        let none = remove(["keep_a_way": true])
        log.check("RG8 keep_a_way with no paired phone → last_way; the bot stays", code(none) == "last_way" && bot == token, "\(none ?? [:])")
        seedPhone()
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "false")
        let off = remove(["keep_a_way": true])
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        log.check("RG4b a paired phone with the phone app saved off → last_way", code(off) == "last_way" && bot == token, "\(off ?? [:])")
        _ = chmod(pairingsFile.path, 0)
        let unreadablePairings = remove(["keep_a_way": true])
        _ = chmod(pairingsFile.path, 0o600)
        try? Data("{not json".utf8).write(to: relaysFile)
        let badRelays = remove(["keep_a_way": true])
        try? Data(validRelays.utf8).write(to: relaysFile)
        _ = chmod(relaysFile.path, 0)
        let unreadableRelays = remove(["keep_a_way": true])
        _ = chmod(relaysFile.path, 0o600)
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: " " + phoneKey + " ")
        let spacedKey = remove(["keep_a_way": true])
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: phoneKey)
        log.check("RG9 unreadable pairing files, an undecodable or unreadable relay file, a stored key with spaces around it → last_way; the bot stays",
                  [unreadablePairings, badRelays, unreadableRelays, spacedKey].allSatisfy { code($0) == "last_way" } && bot == token,
                  "\([unreadablePairings, badRelays, unreadableRelays, spacedKey].map { code($0) ?? "-" })")
        // RG9b (0.2.80, round 4): a phone with no usable transport is no way.
        try? FileManager.default.removeItem(at: relaysFile)
        let noFile = remove(["keep_a_way": true])
        try? Data("[]".utf8).write(to: relaysFile)
        let empty = remove(["keep_a_way": true])
        try? Data("[\"not a relay\", \"ws://insecure.example.org\"]".utf8).write(to: relaysFile)
        let invalidOnly = remove(["keep_a_way": true])
        try? Data(validRelays.utf8).write(to: relaysFile)
        log.check("RG9b a paired phone with no saved relay file, [], or only addresses the service refuses → last_way; the bot stays",
                  [noFile, empty, invalidOnly].allSatisfy { code($0) == "last_way" } && bot == token,
                  "\([noFile, empty, invalidOnly].map { code($0) ?? "-" })")
        confirmations(log)
        let removed = remove(["keep_a_way": true, "expect_masked_token": masked])
        log.check("RG8b one confirmed paired phone with a usable saved relay, the switch at its default → removed",
                  removed?["ok"] as? Bool == true && bot == nil, "\(removed ?? [:])")
        seedBot()
    }

    // RG9c (0.2.80, C.0): a phone counts only when confirmed for the stored
    // key; a request in flight in the receipts does not refuse.
    private static func confirmations(_ log: HostCheckLog) {
        // The files made under phoneKey; another valid key stored since.
        seedPhone()
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: otherPhoneKey)
        let otherKey = remove(["keep_a_way": true])
        seedPhone(confirmed: false)
        let unconfirmed = remove(["keep_a_way": true])
        seedPhone()
        try? Data("{not json".utf8).write(to: PhoneLinkConfirmations.url(StoragePaths.dataRoot))
        let unreadableRecord = remove(["keep_a_way": true])
        seedPhone()
        // The saved relay list changed since the evidence was seen.
        try? Data("[\"wss://relay.example.net\"]".utf8).write(to: relaysFile)
        let movedRelays = remove(["keep_a_way": true])
        try? Data(validRelays.utf8).write(to: relaysFile)
        // Readable, valid files whose receipts replacement the production
        // writer would refuse (a link in its place).
        let elsewhere = URL(fileURLWithPath: HostContractRoles.labTemporary).appendingPathComponent("rg9c-receipts.json")
        try? Data("{\"v\":1,\"devices\":[],\"requests\":[],\"dropped\":[]}".utf8).write(to: elsewhere)
        try? FileManager.default.removeItem(at: receiptsFile)
        try? FileManager.default.createSymbolicLink(at: receiptsFile, withDestinationURL: elsewhere)
        let linkedReceipts = remove(["keep_a_way": true])
        try? FileManager.default.removeItem(at: receiptsFile)
        // Gaps in the saved state: no receipts document; a number still owed
        // (counter 1, nothing acknowledged) and no outbox holding it.
        seedPhone()
        try? FileManager.default.removeItem(at: receiptsFile)
        let noReceipts = remove(["keep_a_way": true])
        seedPhone(acked: 0)
        let owedMissing = remove(["keep_a_way": true])
        // The relay state lost (its identity gone) or unreadable after the
        // evidence: an old version cannot pass for the current one.
        seedPhone()
        try? FileManager.default.removeItem(at: relayStateFile)
        let relayStateLost = remove(["keep_a_way": true])
        seedPhone()
        try? Data("{not json".utf8).write(to: relayStateFile)
        let relayStateUnreadable = remove(["keep_a_way": true])
        // The relay version moved since the evidence (a change announced
        // and settled, the list itself as it was) and no outbox, so no
        // announcement is owed: the version comparison alone refuses.
        seedPhone()
        var movedState = PhoneRelayStateDocument()
        movedState.id = seededRelayStateID
        movedState.version = 2   // the evidence was seen under version 1
        _ = PhoneSideFiles(directory: StoragePaths.dataRoot).save(movedState, PhoneSideFiles.relayStateFileName)
        try? FileManager.default.removeItem(at: StoragePaths.dataRoot.appendingPathComponent(LinkFile.outbox.rawValue))
        let relayVersionMoved = remove(["keep_a_way": true])
        // Lost continuity recorded by a recovery (no receipts found then):
        // the phone does not count, receipts present again or not.
        seedPhone()
        if let device = devicePublic, case .value(var record) = PhoneLinkConfirmations.read() {
            record.lost = [PhoneLinkConfirmations.Lost(device: PhoneLinkConfirmations.deviceID(key: device, generation: 1, pairedAt: 1), wipe: 0)]
            _ = PhoneLinkConfirmations.write(record)
        }
        let lostContinuity = remove(["keep_a_way": true])
        seedPhone()
        let answers = [otherKey, unconfirmed, unreadableRecord, movedRelays, linkedReceipts, noReceipts, owedMissing, relayStateLost, relayStateUnreadable,
                       relayVersionMoved, lostContinuity]
        log.check("RG9c another valid key stored (the files made under the first), a phone missing from the confirmation record (as after a lost pairing answer), an undecodable record, the saved relay list changed since the evidence, a receipts file the production writer would refuse (a link), no receipts document, a number still owed missing from the outbox, the relay state lost or unreadable, the relay version moved since the evidence with no announcement owed, a continuity loss recorded by a recovery → last_way; the bot stays",
                  answers.allSatisfy { code($0) == "last_way" } && bot == token, "\(answers.map { code($0) ?? "-" })")
        // RG9e: no evidence yet. A relay state the service can use (absent,
        // or a version-1 document with no identity) leaves the phone
        // awaiting a session (opening the app confirms it); one the service
        // cannot use (unreadable, another document version) means no session
        // could confirm it: not known.
        func withoutBot() -> [String: String] {
            var store = KeychainHelper.loadSnapshot()
            store[KeychainHelper.telegramBotTokenKey] = nil
            store[KeychainHelper.telegramChatIdKey] = nil
            return store
        }
        seedPhone(confirmed: false)
        try? FileManager.default.removeItem(at: relayStateFile)
        let awaitingAbsent = ReachRule.wayAfterBotRemoval(withoutBot())
        _ = PhoneSideFiles(directory: StoragePaths.dataRoot).save(PhoneRelayStateDocument(), PhoneSideFiles.relayStateFileName)
        let awaitingNoIdentity = ReachRule.wayAfterBotRemoval(withoutBot())
        try? Data("{not json".utf8).write(to: relayStateFile)
        let unusableUnreadable = ReachRule.wayAfterBotRemoval(withoutBot())
        var otherVersion = PhoneRelayStateDocument()
        otherVersion.v = 2
        _ = PhoneSideFiles(directory: StoragePaths.dataRoot).save(otherVersion, PhoneSideFiles.relayStateFileName)
        let unusableVersion = ReachRule.wayAfterBotRemoval(withoutBot())
        let unusableReply = remove(["keep_a_way": true])
        let unusableMessage = ((unusableReply?["error"] as? [String: Any])?["message"] as? String) ?? (unusableReply?["message"] as? String) ?? ""
        log.check("RG9e no evidence yet: a usable relay state (absent, or with no identity) → not confirmed yet (opening the app confirms it); an unusable one (unreadable, another document version) → not known, and the refusal says it could not confirm a phone remains; the bot stays",
                  awaitingAbsent == .notConfirmed && awaitingNoIdentity == .notConfirmed && unusableUnreadable == .notKnown && unusableVersion == .notKnown
                    && code(unusableReply) == "last_way" && unusableMessage == ReachRule.botWayNotKnownMessage && bot == token,
                  "\(awaitingAbsent) \(awaitingNoIdentity) \(unusableUnreadable) \(unusableVersion) \(unusableMessage)")
        seedPhone()
        // A data folder without write access: the check refuses it.
        let locked = URL(fileURLWithPath: HostContractRoles.labTemporary).appendingPathComponent("rg9c-locked", isDirectory: true)
        try? FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        _ = chmod(locked.path, 0o500)
        let lockedRefused = geteuid() == 0 || !PhoneLinkRecovery.replaceable(directory: locked)   // (root may write anyway)
        _ = chmod(locked.path, 0o700)
        // Writing and traversal allowed, reading not: the durability
        // barrier's open of the folder fails (checked first in the fixture).
        _ = chmod(locked.path, 0o300)
        let folder = open(locked.path, O_RDONLY | O_CLOEXEC)
        let openFails = folder < 0
        if folder >= 0 { close(folder) }
        let unreadableRefused = !openFails || !PhoneLinkRecovery.replaceable(directory: locked)   // (a process that can open it anyway: nothing to refuse)
        _ = chmod(locked.path, 0o700)
        log.check("RG9c a data folder that allows no writing, or that cannot be opened for reading (the durability barrier's open), is refused by the check; a writable empty one is accepted",
                  lockedRefused && unreadableRefused && (geteuid() == 0 || openFails) && PhoneLinkRecovery.replaceable(directory: locked),
                  "open fails \(openFails)")
        // A `.started` request record (a request in flight) in the receipts
        // of a confirmed phone: what a restart settles with a save is
        // simulated, not refused. The phone is confirmed, and the bot
        // removal's own decision finds that a way remains.
        seedPhone()
        let started = "{\"v\":1,\"devices\":[],\"requests\":[{\"key\":\"\(devicePublic?.hex ?? "")\",\"pairing\":1,\"id\":\"rg9c-in-flight\","
            + "\"type\":\"\(ControlType.keyAdd.rawValue)\",\"gen\":0,\"deadline\":\(Int(Date().timeIntervalSince1970) + 3600),\"state\":\"started\"}],\"dropped\":[]}"
        try? PrivateStorage.writeAtomically(Data(started.utf8), to: receiptsFile, mode: 0o600)
        let startedInFile = (try? Data(contentsOf: receiptsFile)).map { String(decoding: $0, as: UTF8.self).contains("rg9c-in-flight") } ?? false
        let device = devicePublic
        let recoverable = device.flatMap { _ in try? LinkSecretKey(hex: phoneKey) }.flatMap { PhoneLinkRecovery.recoverableDevices(assistant: $0.publicKey) }
        let savedList = (try? JSONSerialization.jsonObject(with: Data(validRelays.utf8))) as? [String] ?? []
        let confirmedWithStarted = seededPairingID().map { id in PhoneLinkRecovery.countable(keyHex: phoneKey, relays: savedList)?.confirmed.contains(id) == true } ?? false
        var withoutBot = KeychainHelper.loadSnapshot()
        withoutBot[KeychainHelper.telegramBotTokenKey] = nil
        withoutBot[KeychainHelper.telegramChatIdKey] = nil
        let decisionWithStarted = ReachRule.wayAfterBotRemoval(withoutBot)
        log.check("RG9c a confirmed phone whose receipts hold a `.started` request record: recovered by the simulation, confirmed, and the bot removal's decision finds that a way remains",
                  startedInFile && recoverable?.count == 1 && confirmedWithStarted && decisionWithStarted == .remains,
                  "recovered \(String(describing: recoverable?.count)) confirmed \(confirmedWithStarted) \(decisionWithStarted)")
        // A relay announcement still owed to the phone in the outbox: it may
        // still move to another list, so it does not count.
        if let device = recoverable?.first, let announcement = try? ControlMessage(.relays, [.init("version", .integer(2)), .init("set", .array([.string("wss://relay.example.net")]))]) {
            func outbox(_ seq: Int64) -> [UInt8] {
                let entry: [String: Any] = ["id": "rg9c-relays", "at": 1, "kind": LinkEnvelope.controlKind, "content": announcement.encoded(), "tags": [Any](),
                                            "to": [["key": device.key.hex, "pairing": device.pairingGeneration, "seq": seq]]]
                return Array((try? JSONSerialization.data(withJSONObject: ["v": 1, "entries": [entry]])) ?? Data())
            }
            let settled = max(device.acknowledged, device.floor, device.cutoff)
            let noRecipients = Array((try? JSONSerialization.data(withJSONObject: ["v": 1, "entries": [["id": "x", "at": 1, "kind": LinkEnvelope.controlKind,
                                                                                                 "content": announcement.encoded(), "tags": [Any]()]]])) ?? Data())
            log.check("RG9c an outbox entry announcing relays above the phone's settled position is owed; at or below it, not; no outbox, none; an outbox that cannot be read through (not JSON, an announcement without its recipients) → not known",
                      PhoneLinkRecovery.owedRelayAnnouncements(outbox: outbox(settled + 1), devices: [device]) == [device.key.hex.lowercased()]
                        && PhoneLinkRecovery.owedRelayAnnouncements(outbox: outbox(settled), devices: [device]) == []
                        && PhoneLinkRecovery.owedRelayAnnouncements(outbox: nil, devices: [device]) == []
                        && PhoneLinkRecovery.owedRelayAnnouncements(outbox: Array("{not json".utf8), devices: [device]) == nil
                        && PhoneLinkRecovery.owedRelayAnnouncements(outbox: noRecipients, devices: [device]) == nil)
        } else { log.check("RG9c owed-announcement fixture", false) }
    }

    /// Prepares `body` the way setup-api does, runs `between`, commits.
    @MainActor
    private static func prepareThenCommit(guardValue: TelegramRemoveGuard, between: () -> Void,
                                          body: (() async -> [String: Any])? = nil) async -> (code: String?, ok: Bool) {
        let request: [String: Any] = ["telegram": ["remove": true]]
        let (change, prepared) = await SettingsCapture.prepare(origin: "setup-api", label: "Telegram", acceptPending: false) {
            if let body { return await body() }
            return await SetupAPICore.apply(request, ownsLease: true, telegramGuard: guardValue)
        }
        guard let change else { return (HostContractProviderOps.code(prepared), false) }
        between()
        let reply = SettingsClient.reply(await SettingsClient.commit(change), prepared: prepared)
        return (HostContractProviderOps.code(reply), reply["ok"] as? Bool == true)
    }

    // RG7, RG12: what changes between preparation and commit.
    @MainActor
    private static func betweenPreparationAndCommit(_ log: HostCheckLog) async {
        seedBot(); seedPhone()
        let keep = TelegramRemoveGuard(expectMaskedToken: masked, keepAWay: true)
        let replaced = await prepareThenCommit(guardValue: keep) { seedBot(otherToken) }
        log.check("RG7 the bot replaced between preparation and commit → bot_changed (not conflict); nothing removed",
                  replaced.code == "bot_changed" && !replaced.ok && bot == otherToken, "\(replaced)")
        seedBot()
        let lookalike = await prepareThenCommit(guardValue: keep) { seedBot(sameMask) }
        log.check("RG7b a replacement with the same mask → conflict (the full-value check still applies); nothing removed",
                  WizardIO.masked(sameMask) == masked && lookalike.code == "conflict" && bot == sameMask, "\(lookalike)")
        seedBot()
        let switchedOff = await prepareThenCommit(guardValue: keep) { try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "false") }
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        let reset = await prepareThenCommit(guardValue: keep) {
            try? FileManager.default.removeItem(at: pairingsFile)
            try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        }
        log.check("RG12 between preparation and commit, the switch turned off → last_way; a phone link reset (files and key) → last_way; the bot stays",
                  switchedOff.code == "last_way" && reset.code == "last_way" && bot == token, "\(switchedOff) \(reset)")
        seedPhone()
        // Synthetic changes: the same change deleting the phone key, or
        // replacing it with another one.
        func synthetic(_ phone: String?) async -> (code: String?, ok: Bool) {
            await prepareThenCommit(guardValue: keep, between: {}) {
                do {
                    // As `applyTelegram` removes a bot (its identity change), plus the key.
                    try IdentityChange.apply(kind: .bot, rawValue: nil) {
                        try KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: String?.none, KeychainHelper.telegramChatIdKey: String?.none,
                                                      KeychainHelper.telegramPairOperationKey: String?.none, KeychainHelper.phoneLinkKeyKey: phone])
                    }
                    SettingsCapture.current?.recordTelegramRemoveGuard(keep)
                    return ["schema": SetupAPICore.schemaVersion, "ok": true]
                } catch { return SetupAPICore.errorResponse(code: "error", message: "\(error)") }
            }
        }
        let deletedKey = await synthetic(nil)
        let otherKey = await synthetic(otherPhoneKey)
        log.check("RG12b a change that also deletes the phone key → last_way; one that replaces it with another key → refused, not confirmed; the bot stays",
                  deletedKey.code == "last_way" && otherKey.code == "last_way" && bot == token
                    && HostContractPairing.stored(KeychainHelper.phoneLinkKeyKey) == phoneKey, "\(deletedKey) \(otherKey)")
    }
}
