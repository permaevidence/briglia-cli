import Foundation
import NIOPosix

// MARK: - The phone app switch, ON by default (PHONE_MENU_DEFAULT_ON_PLAN §4.1)
//
// Group `manager-phoneswitch`. It runs in a child of its own with
// `BRIGLIA_EXPERIMENTAL_PHONE` UNSET: the switch is the setting (absent =
// on). Every link of the group uses the battery's loopback configuration
// (`ChannelWorld.configuration()`), never `BRIGLIA_PHONE_LAB_RELAYS`.

extension PhoneManagerLab {
    func phoneSwitch() async {
        let env = ProcessInfo.processInfo.environment
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        PhoneAppSwitch.resetForTesting()
        let manager = await fresh()
        ConversationManager.phonePairingRelaysForTesting = addresses
        defer { ConversationManager.phonePairingRelaysForTesting = nil }
        let configured = ConversationManager.phoneLinkConfigurationForTesting
        let loopbackOnly = addresses.allSatisfy { $0.hasPrefix("ws://127.0.0.1:") } && configured != nil
        log.check("PS0 the group's environment leaves the switch to the setting, and every relay address of the group is on loopback (no public endpoint)",
                  env[PhoneExperiment.key] == nil && loopbackOnly, "env \(env[PhoneExperiment.key] ?? "unset") addresses \(addresses)")

        // PS1: default on, nothing stored, no key.
        let before = await relay?.currentStats().connections ?? -1
        await transportPause(1.0)
        let after = await relay?.currentStats().connections ?? -1
        let state = manager.phoneSwitchState()
        let running = state["running"] as? [String: Any] ?? [:]
        let phonesWord = await manager.handleControlCommandIfNeeded("/phones")
        let unknownWord = await manager.handleControlCommandIfNeeded("/phonez")
        log.check("PS1 default (no environment, nothing stored, no key): the app is on, from the default; no phone link and no channel are made, no relay is dialled; the status says available with no phones; /phones is a command",
                  PhoneExperiment.isEnabled() && running["on"] as? Bool == true && running["source"] as? String == "default"
                    && state["pending"] as? Bool == false && manager.phoneLink == nil && manager.channels[.phone] == nil
                    && before == after && after == 0
                    && manager.phoneStatus()["available"] as? Bool == true && (manager.phoneStatus()["phones"] as? [Any])?.isEmpty == true
                    && phonesWord != unknownWord,
                  "state \(state) connections \(before)→\(after) link \(manager.phoneLink != nil)")
        log.check("PS1b a laboratory relay list is read only with the environment's explicit =1, never because of the default",
                  ConversationManager.phoneLabRelays(["BRIGLIA_PHONE_LAB_RELAYS": "ws://127.0.0.1:7001"]).isEmpty
                    && ConversationManager.phoneLabRelays([PhoneExperiment.key: "0", "BRIGLIA_PHONE_LAB_RELAYS": "ws://127.0.0.1:7001"]).isEmpty
                    && ConversationManager.phoneLabRelays([PhoneExperiment.key: "1", "BRIGLIA_PHONE_LAB_RELAYS": "ws://127.0.0.1:7001"]) == ["ws://127.0.0.1:7001"])
        log.check("PS6a no phone ever paired, a readable store without a key, no phone file: no phone evidence (the shipped behaviour of an install without the app)",
                  !manager.hasPhoneEvidence)
        log.check("PS7a setup-mode texts with the app on by default and no phone paired: the shipped no-app wording, byte for byte",
                  !manager.setupTextPhoneOn && SetupModeText.reply(phoneOn: manager.setupTextPhoneOn) == SetupModeText.reply(phoneOn: false))
        log.check("PS8a /status in the default state has no phone-switch line",
                  manager.phoneSwitchStatusLines().isEmpty)

        // PS5b: a code offered and cancelled with nothing paired: the relay
        // set is made, then retired.
        guard case .success(let code) = manager.phonePairingCode() else {
            log.check("PS5b a code was made", false)
            return
        }
        let dialled = await transportEventually(8) { (await self.relay?.currentStats().open ?? 0) > 0 }
        log.check("PS6b a pairing code left a phone key: phone evidence", manager.hasPhoneEvidence)
        log.check("PS7b a key and an open code are not a paired phone: the setup-mode texts keep the no-app wording",
                  !manager.setupTextPhoneOn)
        manager.cancelPhonePairing(serial: code.serial)
        let retired = await transportEventually(8) {
            manager.phoneLink?.tickForTesting()
            return (await self.relay?.currentStats().open ?? 1) == 0
        }
        log.check("PS5b default on: a code connects to the relay; cancelled with nothing paired, the relay connection ends (nothing left to hear)",
                  dialled && retired, "dialled \(dialled) retired \(retired)")

        // PS5a: pair a phone, then offer and cancel another code: the
        // connection stays (a phone is paired).
        guard let paired = await pairThroughSurface(manager) else {
            log.check("PS5a a phone was paired with the app on by default", false)
            return
        }
        pairedPhones.append(paired.phone)
        if case .success(let second) = manager.phonePairingCode() { manager.cancelPhonePairing(serial: second.serial) }
        manager.phoneLink?.tickForTesting()
        await transportPause(0.6)
        let stillOpen = (await relay?.currentStats().open ?? 0) > 0
        log.check("PS5a default on: a phone pairs; a later code cancelled keeps the relay connection (a phone is paired)",
                  stillOpen && (manager.pairedPhoneEntries() ?? []).count == 1)
        log.check("PS7c with a phone paired the setup-mode texts mention the app",
                  manager.setupTextPhoneOn && SetupModeText.reply(phoneOn: manager.setupTextPhoneOn) != SetupModeText.reply(phoneOn: false))

        // PS4 / PS4b: a save in the running process changes no gate; the
        // saved choice and the pending flag show it; the live menu reads
        // both through the real wiring.
        let snapshotBefore = PhoneAppSwitch.snapshotForTesting
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "false")
        let saved = manager.phoneSwitchState()
        var live = MenuEnvironment()
        MenuHost.wireLive(&live, manager: manager)
        let menu = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
        let page = menu.phoneStatus() ?? [:]
        let pageRunning = page["switch_running"] as? [String: Any] ?? [:]
        let pageSaved = page["saved"] as? [String: Any] ?? [:]
        log.check("PS4 saved off while running on: every gate keeps the process's value (snapshot read once, unchanged), the saved choice reads off, a restart would apply off, pending",
                  PhoneExperiment.isEnabled() && manager.phoneLink != nil && snapshotBefore.initialized && snapshotBefore.value == nil
                    && PhoneAppSwitch.snapshotForTesting.initialized && PhoneAppSwitch.snapshotForTesting.value == nil
                    && (saved["saved"] as? [String: Any])?["on"] as? Bool == false && saved["applies_on_restart"] as? Bool == false
                    && saved["pending"] as? Bool == true,
                  "\(saved)")
        log.check("PS4b the live menu (real wiring) shows the running owner on with its phones, the saved choice off, and the pending change",
                  pageRunning["on"] as? Bool == true && pageSaved["on"] as? Bool == false && page["pending"] as? Bool == true
                    && (page["phones"] as? [Any])?.count == 1 && page["running"] as? Bool == true,
                  "\(page)")
        log.check("PS8b /status says the saved change waits for a restart",
                  manager.phoneSwitchStatusLines() == ["Phone app: switched off; takes effect when Briglia restarts (/restart)."],
                  "\(manager.phoneSwitchStatusLines())")
        // The words the command prints after that save, from the owner's
        // own answer (never this process's guess).
        let words = PhoneOwner.afterSaveWords(saved: false, answer: .state(saved))
        let forcedOn = PhoneAppSwitch.state([PhoneExperiment.key: "1"])
        let forcedWords = PhoneOwner.afterSaveWords(saved: false, answer: .state(forcedOn))
        log.check("PS4c after a save the command says when it applies: a restart for a pending change; an owner forced on by its environment keeps it on (no pending, never \"already in effect\"); not running: at the next start",
                  words.contains("takes effect when Briglia restarts")
                    && forcedOn["pending"] as? Bool == false && (forcedOn["running"] as? [String: Any])?["source"] as? String == "environment_on"
                    && forcedWords.contains("keeps it on") && !forcedWords.contains("already")
                    && PhoneOwner.afterSaveWords(saved: false, answer: .notRunning).contains("when Briglia starts")
                    && PhoneOwner.afterSaveWords(saved: true, answer: .older).contains("older version")
                    && PhoneOwner.afterSaveWords(saved: true, answer: .noAnswer).contains("did not answer"),
                  "\(words) | \(forcedWords)")
        // PS4d: the snapshot is read from the file, never from a settings
        // capture's overlay (a first use inside a preparation).
        PhoneAppSwitch.resetForTesting()
        let overlay = SettingsCaptureBox(base: [KeychainHelper.phoneAppEnabledKey: "true"])
        let insideCapture = SettingsCapture.$current.withValue(overlay) { PhoneAppSwitch.processStored }
        log.check("PS4d a first read inside a settings capture reads the file (saved \"false\"), not the capture's overlay (\"true\")",
                  insideCapture == false && PhoneAppSwitch.snapshotForTesting.initialized && PhoneAppSwitch.snapshotForTesting.value == false,
                  "inside \(String(describing: insideCapture))")
        PhoneAppSwitch.resetForTesting()
        PhoneAppSwitch.storedReaderForTesting = { nil }
        PhoneAppSwitch.initialize()
        PhoneAppSwitch.storedReaderForTesting = nil
        // PS3: the environment's force, either way, under either stored value.
        let forcedOff = PhoneAppSwitch.state([PhoneExperiment.key: "0"])
        try? KeychainHelper.save(key: KeychainHelper.phoneAppEnabledKey, value: "true")
        let forcedOffSavedOn = PhoneAppSwitch.state([PhoneExperiment.key: "0"])
        log.check("PS3 =1 forces on over a saved off, =0 forces off over a saved on; neither shows a pending change a restart cannot apply",
                  (forcedOn["running"] as? [String: Any])?["on"] as? Bool == true
                    && (forcedOff["running"] as? [String: Any])?["on"] as? Bool == false && forcedOff["pending"] as? Bool == false
                    && (forcedOffSavedOn["running"] as? [String: Any])?["source"] as? String == "environment_off"
                    && forcedOffSavedOn["pending"] as? Bool == false
                    && !PhoneAppSwitch.effective([PhoneExperiment.key: "0"]) && PhoneAppSwitch.effective([PhoneExperiment.key: "1"]),
                  "\(forcedOff) \(forcedOffSavedOn)")

        // PS9: the setting is written and removed exactly (setup-api's
        // apply: the menu's and the command's path).
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        // A first apply runs setup-api's own one-time migrations (provider
        // profiles); the comparison starts after it.
        _ = await SetupAPICore.apply(["phone_app": ["enabled": "default"]])
        let start = KeychainHelper.loadSnapshot()
        let off = await SetupAPICore.apply(["phone_app": ["enabled": false]])
        let afterOff = KeychainHelper.loadSnapshot()
        let back = await SetupAPICore.apply(["phone_app": ["enabled": "default"]])
        let afterDefault = KeychainHelper.loadSnapshot()
        let bad = await SetupAPICore.apply(["phone_app": ["enabled": "maybe"]])
        var expected = start
        expected[KeychainHelper.phoneAppEnabledKey] = "false"
        log.check("PS9 the switch is saved as exactly one key (\"false\"), \"default\" removes it, nothing else in the store changes, and a bad value is refused",
                  off["ok"] as? Bool == true && afterOff == expected && back["ok"] as? Bool == true && afterDefault == start
                    && bad["ok"] as? Bool != true && KeychainHelper.loadSnapshot() == start,
                  "off \(off) bad \(bad) changed by off: \(Set(afterOff.keys).union(expected.keys).filter { afterOff[$0] != expected[$0] }.sorted()) by default: \(Set(afterDefault.keys).union(start.keys).filter { afterDefault[$0] != start[$0] }.sorted())")
        log.check("PS9b setup-api's status block: the saved choice, and why the owner's state is absent when none can be asked",
                  (SetupAPICore.phoneAppStatus(.notRunning)["saved"] as? [String: Any])?["source"] as? String == "default"
                    && SetupAPICore.phoneAppStatus(.notRunning)["owner"] as? String == "not_running"
                    && SetupAPICore.phoneAppStatus(.older)["running"] == nil
                    && (SetupAPICore.phoneAppStatus(.state(saved))["running"] as? [String: Any])?["enabled"] as? Bool == true)

        // PS6: each other evidence term on its own (round-1 finding 3): no
        // live link, no phone file, no release mark, no environment force.
        await manager.stopPhoneLink()
        let goodKey = KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey)
        for name in Self.phoneFiles { try? FileManager.default.removeItem(at: StoragePaths.dataRoot.appendingPathComponent(name)) }
        let isolated = manager.phoneLink == nil && PhoneDoctor.filesOnDisk().isEmpty && manager.phoneCarriersReleasedThrough == nil
            && ProcessInfo.processInfo.environment[PhoneExperiment.key] == nil
        let withKey = manager.hasPhoneEvidence
        try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: "not a key")
        let malformed = manager.hasPhoneEvidence
        setenv(PhoneExperiment.key, "0", 1)
        let forcedOffEvidence = manager.hasPhoneEvidence
        unsetenv(PhoneExperiment.key)
        try? KeychainHelper.delete(key: KeychainHelper.phoneLinkKeyKey)
        let control = manager.hasPhoneEvidence
        try? Data("{}".utf8).write(to: StoragePaths.dataRoot.appendingPathComponent(Self.phoneFiles[0]))
        let filesOnly = manager.hasPhoneEvidence && !PhoneDoctor.filesOnDisk().isEmpty
        try? FileManager.default.removeItem(at: StoragePaths.dataRoot.appendingPathComponent(Self.phoneFiles[0]))
        if let goodKey { try? KeychainHelper.save(key: KeychainHelper.phoneLinkKeyKey, value: goodKey) }
        log.check("PS6c phone evidence, each term alone (no link, no phone file, no release mark, no environment force): a key counts, a key that cannot be read counts, the environment's =0 with a malformed key still counts, a readable store without a key does not; phone files alone count",
                  isolated && withKey && malformed && forcedOffEvidence && !control && filesOnly,
                  "isolated \(isolated) key \(withKey) malformed \(malformed) forced off \(forcedOffEvidence) control \(control) files \(filesOnly)")

        // PS10: the owner cannot be asked: only a lock known to be free is
        // "not running" (round-1 finding 2).
        PhoneOwner.requestForTesting = { _ in throw OwnerSocket.Failure.unavailable }
        PhoneOwner.leaseProbeForTesting = { .free }
        let free = PhoneOwner.ask()
        PhoneOwner.leaseProbeForTesting = { .held }
        let held = PhoneOwner.ask()
        PhoneOwner.leaseProbeForTesting = { .unknown("ELOOP") }
        let unknown = PhoneOwner.ask()
        PhoneOwner.requestForTesting = { _ in throw OwnerSocket.Failure.nack("unknown request type") }
        let older = PhoneOwner.ask()
        PhoneOwner.requestForTesting = nil
        PhoneOwner.leaseProbeForTesting = nil
        func name(_ a: PhoneOwner.Answer) -> String { switch a { case .state: "state"; case .notRunning: "notRunning"; case .older: "older"; case .noAnswer: "noAnswer"; case .unknown: "unknown" } }
        log.check("PS10 an owner that cannot be asked: a free lock is not running, a held one did not answer, a lock that cannot be examined is unknown (never \"not running\"), an unknown request type is an older Briglia",
                  name(free) == "notRunning" && name(held) == "noAnswer" && name(unknown) == "unknown" && name(older) == "older"
                    && !PhoneOwner.statusWords(unknown).contains("not running") && SetupAPICore.phoneAppStatus(unknown)["owner"] as? String == "unknown",
                  "\(name(free)) \(name(held)) \(name(unknown)) \(name(older))")

        // PS2: started with "false" saved and a phone key: no link, the
        // surface says unavailable, the owner state says off from the store.
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        PhoneAppSwitch.resetForTesting()
        PhoneAppSwitch.storedReaderForTesting = { "false" }
        PhoneAppSwitch.initialize()
        PhoneAppSwitch.storedReaderForTesting = nil
        let connectionsBefore = await relay?.currentStats().connections ?? -1
        let offManager = await h.freshManager()
        await transportPause(1.0)
        let connectionsAfter = await relay?.currentStats().connections ?? -1
        let offRunning = offManager.phoneSwitchState()["running"] as? [String: Any] ?? [:]
        log.check("PS2 started with off saved and a phone key in the store: no phone link, no channel, no relay dialled; the surface says unavailable; the owner's state says off, from the store",
                  KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) != nil && offManager.phoneLink == nil && offManager.channels[.phone] == nil
                    && connectionsBefore == connectionsAfter && offManager.phoneStatus()["available"] as? Bool == false
                    && offRunning["on"] as? Bool == false && offRunning["source"] as? String == "stored",
                  "\(offRunning) connections \(connectionsBefore)→\(connectionsAfter)")
        try? KeychainHelper.delete(key: KeychainHelper.phoneAppEnabledKey)
        PhoneAppSwitch.resetForTesting()
    }
}
