import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

extension MidturnHarness {

    /// Drive the same migration as startPolling, without starting pollers.
    /// Use the child's private preferences and a fake bridge process table.
    @MainActor
    func riManagerSection(_ scratch: URL) async throws {
        let env = RIUnits.env(root: scratch)
        RetiredIntegrations.envOverrideForTesting = env
        defer { RetiredIntegrations.envOverrideForTesting = nil }
        let defaults = env.defaults
        let lastKey = RetiredIntegrations.lastUserChannelDefaultsKey
        let wa = ChannelAddress(kind: .whatsapp, chatId: "393330000000@s.whatsapp.net")
        let tg = ChannelAddress(kind: .telegram, chatId: "42")
        // No automatic startPolling from the initializer: these checks drive
        // the startup steps by hand.
        defaults.set(false, forKey: "should_resume_polling_on_launch")
        func clear() { RIUnits.resetStore(env) }

        // The terminal and app socket share stopNoticeEvents. Also watch
        // every live channel and the undelivered queue, including on restart.
        @MainActor func silentStart(_ label: String) async {
            let manager = ConversationManager()
            manager._svSetPairedChatId(42)
            let channels = [SVRecordingChannel(kind: .telegram), SVRecordingChannel(kind: .phone),
                            SVRecordingChannel(kind: .app)]
            for channel in channels { manager._svRegisterChannel(channel) }
            var local: [String] = []
            let subscription = manager.stopNoticeEvents.sink { local.append($0) }
            defer { subscription.cancel() }
            manager.isPolling = true
            manager.applyRetiredIntegrationsMigration()
            await Task.yield()
            manager.isPolling = false
            check(label, manager.ambientAddress == tg && channels.allSatisfy { $0.callCount == 0 }
                    && local.isEmpty && manager._svParkedTexts.isEmpty && manager.messages.isEmpty)
        }

        clear()
        RIUnits.plantExecutable(env.userBinGws)
        let writes = KeychainHelper._testWriteCount
        check("M5 empty secret store and a private executable at a former candidate path",
              KeychainHelper.loadSnapshot().isEmpty && FileManager.default.isExecutableFile(atPath: env.userBinGws))
        for start in 1...2 {
            await silentStart("M5.\(start) fresh install with gws sends nothing")
            let state = RIUnits.state(env)
            check("M5.\(start)b no settings written or integration detected",
                  KeychainHelper._testWriteCount == writes && KeychainHelper.loadSnapshot().isEmpty
                    && RIUnits.defaultsKeys.allSatisfy { defaults.object(forKey: $0) == nil }
                    && state?.evaluated == true && state?.gws == nil && state?.whatsapp == nil)
        }

        clear()
        try KeychainHelper.save(key: KeychainHelper.emailCalendarProviderKey, value: "gws")
        await silentStart("M6 explicit gws sends nothing")
        check("M6b explicit gws becomes none without scheduling a notice",
              KeychainHelper.load(key: KeychainHelper.emailCalendarProviderKey) == "none"
                && RIUnits.state(env)?.gws?.notice == RetiredIntegrations.NoticeState.none)

        for notice in [RetiredIntegrations.NoticeState.pending, .attempted] {
            clear()
            try RetiredIntegrations.save(.init(version: 1, evaluated: true,
                gws: .init(legacyUnset: true, conversion: .pending, notice: notice),
                whatsapp: .init(wasEnabled: true, settings: .done, folder: .absent, notice: notice)), to: env.stateURL)
            await silentStart("M7 v1 \(notice) sends nothing")
            let state = RIUnits.state(env)
            check("M7b legacy conversion finishes and both notices are retired",
                  KeychainHelper.load(key: KeychainHelper.emailCalendarProviderKey) == "none"
                    && state?.gws?.conversion == .done && state?.gws?.notice == RetiredIntegrations.NoticeState.none
                    && state?.whatsapp?.notice == RetiredIntegrations.NoticeState.none)
            await silentStart("M7c v1 \(notice) remains silent after restart")
        }

        // Even a fully eligible old record that cannot be rewritten is inert.
        clear()
        try RetiredIntegrations.save(.init(version: 1, evaluated: true,
            gws: .init(legacyUnset: false, conversion: .done, notice: .pending),
            whatsapp: .init(wasEnabled: true, settings: .done, folder: .absent, notice: .pending)), to: env.stateURL)
        RetiredIntegrations.saveFaultForTesting = { _ in true }
        await silentStart("M8 old pending notices stay silent when state writes fail")
        RetiredIntegrations.saveFaultForTesting = nil
        let pending = RIUnits.state(env)
        check("M8b pending notices survive the failed write without a doctor warning",
              pending?.gws?.notice == .pending && pending?.whatsapp?.notice == .pending
                && !RetiredIntegrations.doctorLines(env).contains { $0.contains("notice") })
        await silentStart("M8c retrying the state write is silent")

        // M1/M2: the already-loaded WhatsApp fallback is corrected before configure().
        for paired in [true, false] {
            clear()
            if paired {
                try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: "123:synthetic-token",
                                               KeychainHelper.telegramChatIdKey: "42"])
            }
            defaults.set(try JSONEncoder().encode(wa), forKey: lastKey)
            let manager = ConversationManager()
            let loaded = manager.lastUserChannelAddress
            manager.applyRetiredIntegrationsMigration()
            check("M\(paired ? 1 : 2) init loaded the WhatsApp fallback; migration makes it \(paired ? "the paired Telegram address" : "nil")",
                  loaded == wa && manager.lastUserChannelAddress == (paired ? tg : nil),
                  "loaded \(String(describing: loaded)) now \(String(describing: manager.lastUserChannelAddress))")
        }

        // M3: routing hygiene even when the durable steps stay inert.
        clear()
        try? KeychainHelper.saveBatch([KeychainHelper.telegramBotTokenKey: "123:synthetic-token", KeychainHelper.telegramChatIdKey: "42"])
        defaults.set(try JSONEncoder().encode(wa), forKey: lastKey)
        try PrivateStorage.writeAtomically(Data("{corrupt".utf8), to: env.stateURL)
        var manager = ConversationManager()
        manager.applyRetiredIntegrationsMigration()
        check("M3 unreadable state: durable steps inert, but the in-memory fallback still moves to Telegram",
              manager.lastUserChannelAddress == tg && defaults.data(forKey: lastKey) != nil)

        // M4: historical WhatsApp origins decode, are kept, and stay unroutable.
        clear()
        let old = Message(role: .user, content: "from whatsapp")
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json["originChannel"] = ["kind": "whatsapp", "chatId": wa.chatId]
        let decoded = try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: json))
        check("M4 a saved message with a WhatsApp origin decodes and keeps it", decoded.originChannel == wa)
        manager = ConversationManager()
        manager._testSeedHistory([decoded])
        let telegram = SVRecordingChannel(kind: .telegram)
        manager._svRegisterChannel(telegram)
        manager._svSetLastUserAddress(tg)
        await manager._svSendOrdinary("reply to the old whatsapp turn", to: decoded.originChannel!)
        check("M4b a reply addressed to a WhatsApp origin is a no-op, never rerouted to Telegram",
              telegram.delivered.isEmpty && manager._svParkedTexts.isEmpty)
        check("M4c a recovered WhatsApp-origin history still loads", manager._testMessages.contains { $0.originChannel == wa })

        clear()
    }
}
