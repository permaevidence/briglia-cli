import BrigliaLink
import Foundation

extension PhonePickerWriterLab {
    func damage() async throws {
        busy = true
        let pick = try choice("damaged")
        try await send(pick, .pending)
        busy = false
        let saved = try SettingsPendingStore.read()
        let store = try KeychainHelper.strictSnapshot()
        guard let stage = saved.slots["ai"]?.staged, let intent = stage.change.pickerIntent,
              let original = intent.phone, let forged = saved.callerRequests?.first?.phonePicker,
              let index = saved.callerRequests?.firstIndex(where: { $0.id == stage.change.id }),
              forged != original else { throw Denied() }
        func unchanged() -> Bool { (try? KeychainHelper.strictSnapshot()) == store && reconciles == 3 }
        func deny(_ name: String, ends: Bool = false, _ edit: (inout SettingsPendingStore.Document) -> Void) async throws {
            try SettingsPendingStore.update { doc in
                doc = saved
                edit(&doc)
            }
            writer = SettingsWriter(host: self)
            let result = await writer.applyStaged(category: "ai")
            log.check(name, (ends ? result?.pickerCode == .stale : result == nil) && unchanged())
        }
        try await deny("PW20 missing stage proof") { doc in
            doc.slots["ai"]?.staged?.change.pickerIntent = .init(pick, authority: intent.authority)
        }
        try await deny("PW21 missing caller proof") { $0.callerRequests?[index].phonePicker = nil }
        try await deny("PW22 substituted proof in both records", ends: true) { doc in
            doc.callerRequests?[index].phonePicker = forged
            doc.slots["ai"]?.staged?.change.pickerIntent = .init(pick, authority: intent.authority, phone: forged)
        }
        try await deny("PW23 changed ticket cannot inherit a pending decision") { $0.callerRequests?[index].ticket = "other" }
        try await deny("PW24 terminal caller cannot be restaged") { $0.callerRequests?[index].state = "applied" }
        try await deny("PW25 forged prepared delta cannot enter settlement") { doc in
            doc.slots["ai"]?.staged?.change.writes = [ProviderProfiles.openaiEffortKey: "low"]
        }
        try await deny("PW26 projection for another choice") { $0.picker = .init(id: stage.change.id, body: "{}") }
        try SettingsPendingStore.update { $0 = saved }
        let bytes = try Data(contentsOf: SettingsPendingStore.url)
        let damaged = String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\"digest\":\"" + original.proof.fingerprint + "\"", with: "\"digest\":false")
        try PhonePrivateFile.write(Data(damaged.utf8), SettingsPendingStore.url)
        let unreadable = await writer.applyStaged(category: "ai")
        log.check("PW27 unreadable proof stays unreadable and has no effect",
                  unreadable == nil && (try? SettingsPendingStore.read()) == nil && unchanged())
        try PhonePrivateFile.write(bytes, SettingsPendingStore.url)

        let confirmed = root.appendingPathComponent(PhoneOperationStore.confirmed)
        let stamp = try Data(contentsOf: confirmed)
        try FileManager.default.removeItem(at: confirmed)
        let unavailable = await writer.applyStaged(category: "ai")
        log.check("PW28 missing activation evidence never recreated", unavailable == nil && unchanged() &&
                  !FileManager.default.fileExists(atPath: confirmed.path))
        try PhonePrivateFile.write(stamp, confirmed)
        let cancelled = try SettingsWriter.cancelStaged(ticket: stage.ticket)
        try await send(pick, .failed)
        let none = await writer.applyStaged(category: "ai")
        log.check("PW29 cancelled stage stays terminal", cancelled == "cancelled" && none == nil && unchanged())

        let stale = try choice("stale")
        busy = true
        try await send(stale, .pending)
        busy = false
        try KeychainHelper.save(key: ProviderProfiles.openaiEffortKey, value: "medium")
        let updated = try KeychainHelper.strictSnapshot()
        _ = await writer.applyStaged(category: "ai")
        try await send(stale, .stale)
        log.check("PW30 edited settings win over a waiting phone selection",
                  updated != store && (try? KeychainHelper.strictSnapshot()) == updated && reconciles == 3)
        let main = try AssistantIdentity(id: AssistantProfile.selectedName, generation: "test", key: stale.computer)
        let selected = PickerService.Scope(computer: stale.computer, target: main)
        let application = PickerService(current: { selected }, authorized: { _, grant in grant == .app })
        let access = PickerService.Access(scope: selected, authority: .app)
        writer.pickerService = application
        let op = try HostContractPickerV2.operation("app", application.snapshot(access), "openai", api, .low)
        let answer = try await writer.applyPicker(op, access: access)
        let retry = try await writer.applyPicker(op, access: access)
        log.check("PW31 application entry and receipt still work",
                  answer.code == .applied && retry == answer && reconciles == 4)
        writer.pickerService = nil
    }

    func uncertainty() async throws {
        let op = try choice("unconfirmed", .high)
        SettingsWriter.afterSecretsWriteForTesting = { SettingsPendingStore.failWritesForTesting = true }
        try await send(op, nil)
        SettingsWriter.afterSecretsWriteForTesting = nil
        SettingsPendingStore.failWritesForTesting = false
        let saved = try KeychainHelper.strictSnapshot()
        let doc = try SettingsPendingStore.read()
        guard let attempt = doc.attempts.values.first else { throw Denied() }
        try await send(op, nil)
        log.check("PW31a failed terminal write leaves only the original journal",
                  saved[SettingsWriter.attemptMarkerKey("ai")] == attempt.attempt && reconciles == 5 &&
                  (try? SettingsPendingStore.read().attempts.count) == 1)
        try SettingsPendingStore.update { $0.attempts[attempt.attempt]?.phonePicker = nil }
        let unknown = try SettingsRecovery.run(secrets: saved, exclusive: true)
        log.check("PW31b missing journal proof cannot convert a marker into success",
                  unknown.persisted.isEmpty && unknown.results.isEmpty &&
                  (try? SettingsPendingStore.read().attempts.count) == 1)
        try SettingsPendingStore.update { $0 = doc }
        let result = try SettingsRecovery.run(secrets: saved, exclusive: true)
        try await send(op, .applied)
        log.check("PW31c exclusive recovery confirms one write after the lost outcome",
                  result.persisted == [attempt.attempt] && reconciles == 5 && (try? KeychainHelper.strictSnapshot()) == saved)
    }

    /// Briglia ended after it noted a choice of the phone.
    func stopped() async throws {
        let op = try choice("stopped", .medium)
        var noted: SettingsPendingStore.Document?
        SettingsPendingStore.afterWriteForTesting = { doc in
            if noted == nil, doc.attempts.isEmpty, doc.callerRequests?.last?.state == "in_flight" { noted = doc }
        }
        KeychainHelper._testFailWrites = true
        try await send(op, .failed)
        KeychainHelper._testFailWrites = false
        SettingsPendingStore.afterWriteForTesting = nil
        let saved = try KeychainHelper.strictSnapshot()
        guard let doc = noted, let last = doc.callerRequests?.indices.last else { throw Denied() }
        func unchanged() -> Bool { (try? KeychainHelper.strictSnapshot()) == saved && reconciles == 5 }

        try SettingsPendingStore.update { $0 = doc }
        let same = (try? await send(op, .busy)) != nil
        try SettingsPendingStore.update { $0 = doc }
        _ = try SettingsRecovery.run(secrets: saved, exclusive: true)
        let after = (try? await send(op, .busy)) != nil
        let repeated = (try? await send(op, .busy)) != nil
        log.check("PW37 a choice that ended before any change is told as busy, at once and after a start",
                  same && after && repeated && unchanged())

        // It had begun, and what it left behind is gone.
        try SettingsPendingStore.update {
            $0 = doc
            $0.callerRequests?[last].pickerAttempt = "lost"
        }
        _ = try SettingsRecovery.run(secrets: saved, exclusive: true)
        let unknown = (try? await send(op, .expired)) != nil
        log.check("PW38 a choice that nothing tells about is over, and is not made again", unknown && unchanged())
    }

    /// A choice can wait for hours. Only what it was made of counts then.
    func meanwhile() async throws {
        let prior = try KeychainHelper.strictSnapshot(), done = reconciles
        SettingsSupersede.install()
        defer {
            SettingsSupersede.uninstall()
            reconciles = done
        }
        func staged() -> String? { (try? SettingsPendingStore.read())?.slots["ai"]?.staged?.ticket }
        func wait(_ id: String, _ effort: PickerEffort) async throws -> (operation: AssistantOperation, ticket: String) {
            busy = true
            defer { busy = false }
            let op = try choice(id, effort)
            try await send(op, .pending)
            guard let ticket = staged() else { throw Denied() }
            return (operation: op, ticket: ticket)
        }

        let kept = try await wait("other-saves", .medium)
        try KeychainHelper.save(key: KeychainHelper.structuredUserContextKey, value: "a new fact")
        try KeychainHelper.saveBatch([KeychainHelper.openRouterToolSpendLimitDailyUSDKey: "5", KeychainHelper.serperApiKeyKey: "fixture-search",
                                      KeychainHelper.voiceTranscriptionProviderKey: "local", "a_key_of_a_later_version": "1"])
        let waits = staged() == kept.ticket
        let taken = await writer.applyStaged(category: "ai")
        let after = try KeychainHelper.strictSnapshot()
        log.check("PW34 new memories, a limit and a tool's settings leave a waiting choice alone",
                  waits && taken?.state == .applied && after[ProviderProfiles.openaiEffortKey] == "medium" &&
                  after[KeychainHelper.structuredUserContextKey] == "a new fact" && after["a_key_of_a_later_version"] == "1",
                  "\(waits) \(String(describing: taken?.state))")

        let keyed = try await wait("other-key", .low)
        try KeychainHelper.save(key: ProviderProfiles.openaiApiKeyKey, value: "fixture-picker-replaced")
        let gone = staged() == nil
        let none = await writer.applyStaged(category: "ai")
        let replaced = try KeychainHelper.strictSnapshot()
        try await send(keyed.operation, .stale)
        log.check("PW35 a choice whose provider got another key is not taken", gone && none == nil &&
                  replaced[ProviderProfiles.openaiEffortKey] == "medium" &&
                  replaced[ProviderProfiles.openaiApiKeyKey] == "fixture-picker-replaced")
        try KeychainHelper.transaction { $0 = after }

        let same = try await wait("same-on-computer", .low)
        busy = true
        let (change, _) = await SettingsCapture.prepare(origin: "menu", label: "AI model", acceptPending: true) {
            do {
                try KeychainHelper.saveBatch([ProviderProfiles.openaiEffortKey: "low", KeychainHelper.openAICompatibleReasoningEffortKey: "low"])
                return ["ok": true]
            } catch { return ["ok": false] }
        }
        guard let change else { throw Denied() }
        let computer = await writer.commit(change)
        let newer = staged()
        busy = false
        let once = await writer.applyStaged(category: "ai")
        let twice = await writer.applyStaged(category: "ai")
        try await send(same.operation, .stale)
        log.check("PW36 the same choice made on the computer takes the place of the waiting one, and is taken once",
                  computer.state == .pending && newer != nil && newer != same.ticket && once?.state == .applied && twice == nil &&
                  (try? KeychainHelper.strictSnapshot())?[ProviderProfiles.openaiEffortKey] == "low")

        let count = reconciles
        let met = try choice("in-use", .high)
        let applied = (try? await send(met, .applied, .inUse)) != nil
        let written = try KeychainHelper.strictSnapshot()
        let repeated = (try? await send(met, .applied)) != nil
        log.check("PW41 a choice that meets a file in use while it is noted, before and after that is saved, is still taken, and once",
                  applied && repeated && reconciles == count + 1 && written[ProviderProfiles.openaiEffortKey] == "high" &&
                  (try? KeychainHelper.strictSnapshot()) == written,
                  "taken \(applied) again \(repeated) changes \(reconciles - count) effort \(written[ProviderProfiles.openaiEffortKey] ?? "none")")
        try KeychainHelper.transaction { $0 = prior }
    }

    /// Keep the exact local public tuple. Replace just the upstream
    /// association and regenerate the pairing file's binding checksum.
    func replacing(_ bytes: Data, with other: LinkDevice) throws -> Data {
        guard let fields = try LinkJSON.parse(bytes: Array(bytes), maximumBytes: PhonePrivateFile.limit).members,
              let rows = fields.first(where: { $0.name == "devices" })?.value.arrayValue else { throw Denied() }
        let updated = rows.map { row -> LinkJSON in
            guard let items = row.members else { return row }
            return .object(items.map { item in
                guard item.name == "pairing", let binding = item.value.members else { return item }
                return .init(item.name, .object(binding.map { field in
                    guard field.name == "association", let association = field.value.members else { return field }
                    return .init(field.name, .object(association.map { value in
                        switch value.name {
                        case "mainPhone": return .init(value.name, .string(other.key.hex))
                        case "mainPairing": return .init(value.name, .integer(other.pairingGeneration))
                        default: return value
                        }
                    }))
                }))
            })
        }
        let bindings = updated.compactMap { $0.member("pairing") }.filter { $0.members != nil }
        let digest = RuntimeFS.sha256(Data(LinkJSON.array(bindings).encoded().utf8))
        return Data(LinkJSON.object(fields.map { field in
            switch field.name {
            case "devices": return .init(field.name, .array(updated))
            case "bindings": return .init(field.name, .string(digest))
            default: return field
            }
        }).encoded().utf8)
    }

    func replacement() async throws {
        guard let device = extra.service.pairedPhones()?.first, let association = device.association,
              let second, let phone else { throw Denied() }
        let waiting = try choice("replace", .low)
        busy = true
        try await send(waiting, .pending)
        busy = false
        let saved = try KeychainHelper.strictSnapshot()
        let url = extra.directory.appendingPathComponent(LinkFile.pairings.rawValue)
        await extra.service.stop()
        let bytes = try Data(contentsOf: url)
        try PhonePrivateFile.write(replacing(bytes, with: second), url)
        await world.restartExtra()
        writer = SettingsWriter(host: self)
        guard let now = extra.service.pairedPhones()?.first, now.association?.mainPhone == second.key else { throw Denied() }
        let staged = try SettingsPendingStore.read()
        let denied = await writer.applyStaged(category: "ai")
        let left = try SettingsPendingStore.read()
        try await world.reconnect(phone)
        let ended = (try? await send(waiting, .expired)) != nil
        log.check("PW32 same local tuple under another association cannot settle or replay",
                  ended && device.key == now.key && device.pairedAt == now.pairedAt && device.pairingGeneration == now.pairingGeneration &&
                  denied?.state == .refused && (try? KeychainHelper.strictSnapshot()) == saved)
        // It can never be taken any more. Waiting for ever, it would keep
        // every later choice out.
        let next = (try? await send(choice("replaced", .medium), .applied)) != nil
        log.check("PW39 a waiting choice that was made for something else ends as outdated, and the next one is taken",
                  denied?.pickerCode == .stale && staged.slots["ai"]?.staged != nil && left.slots["ai"] == nil &&
                  left.callerRequests?.last?.code == "stale" && next &&
                  (try? KeychainHelper.strictSnapshot())?[ProviderProfiles.openaiEffortKey] == "medium",
                  "answer \(denied?.pickerCode.rawValue ?? "none"), waiting \(left.slots["ai"] != nil), " +
                  "noted \(left.callerRequests?.last?.code ?? "nothing"), next \(next)")
        try KeychainHelper.transaction { $0 = saved }
        try SettingsPendingStore.update { $0 = staged }
        reconciles = 5
        await extra.service.stop()
        try PhonePrivateFile.write(bytes, url)
        guard world.main.service.unpair(association.mainPhone) == .taken else { throw Denied() }
        await world.restartExtra()
        writer = SettingsWriter(host: self)
        let first = await writer.applyStaged(category: "ai")
        let again = await writer.applyStaged(category: "ai")
        log.check("PW33 offline revocation remains denied after restart and repeated settlement",
                  first == nil && again == nil && (try? KeychainHelper.strictSnapshot()) == saved && reconciles == 5)
    }
}
