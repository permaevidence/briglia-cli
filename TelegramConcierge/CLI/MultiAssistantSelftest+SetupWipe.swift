import Foundation

/// Phone polish plan v9 §1.4 (Part B): `/deleteuserdata`'s ChatGPT step
/// with several assistants reports what it actually did, and the added line
/// follows the settings it leaves (round-9 notes: the lock-unavailable cases
/// in shared and own scope, and the no-op facts). Every wipe runs in a child
/// process of the selected profile (`__shared-login-probe wipe`).
extension ProfileHarness {
    func setupWipeBind(_ profile: String?, generation: String, account: String) {
        let fp = SubscriptionSharing.fingerprint(account)
        let secrets: [String: String] = [
            ProviderProfiles.activeProfileKey: "chatgpt",
            KeychainHelper.llmProviderKey: LLMProvider.openAICompatible.rawValue,
            KeychainHelper.openAICompatibleBaseURLKey: SubscriptionEndpoint.inference,
            KeychainHelper.openAICompatibleModelKey: "gpt-test",
            KeychainHelper.openAICompatibleApiKeyKey: generation,
            ProviderProfiles.subscriptionGenerationKey: generation,
            SubscriptionSharing.accountFingerprintKey: fp,
            ProviderProfiles.subscriptionModelKey: "gpt-test",
        ]
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: secrets, options: [.sortedKeys]), as: UTF8.self)
        _ = sharedProbe(profile, "set-secrets", json)
    }

    func setupWipeSection() {
        // Stay under the 8-assistant cap (D7) when earlier sections ran: this
        // section runs last and needs two extras of its own.
        for name in (registryDoc()?.records.map(\.name) ?? []) where !["default", "wa", "wb"].contains(name) {
            guard (registryDoc()?.records.count ?? 0) > 6 else { break }
            _ = run(["profiles", "remove", name, "--yes", "--no-export"])
        }
        guard ensureExtra("wa", display: "Wa"), ensureExtra("wb", display: "Wb") else { check("WL: extras", false); return }
        func flag(_ o: [String: Any], _ key: String) -> Bool? { (o[key] as? NSNumber)?.boolValue ?? o[key] as? Bool }
        let shareLock = URL(fileURLWithPath: machineDir + "/chatgpt-share.lock")
        // The line names the settings command of the assistant it is about.
        func line(_ text: String, of name: String) -> String {
            text.replacingOccurrences(of: "`briglia menu`", with: "`briglia --profile \(name) menu`")
        }

        // A shared extra, active on the shared login: its selection is
        // cleared, the login stays for the others (kind a, line 2).
        let g1 = UUID().uuidString
        var shared = SubscriptionAuthState(generation: g1)
        shared.credential = Self.credential("acct-wl")
        writeMachineStore(shared)
        setupWipeBind("wa", generation: g1, account: "acct-wl")
        let wa = sharedProbe("wa", "wipe")
        check("WL8 shared extra: selection cleared, login kept → line 2; not ready after (setup mode at the next start)",
              flag(wa, "legacySelectionCleared") == true && flag(wa, "legacySignedOut") == false
              && wa["line"] as? String == line(SetupModeText.wipeSelectionCleared, of: "wa") && flag(wa, "readyAfter") == false
              && wa["storeSignedIn"] as? Bool == true, "\(wa)")

        // The sharing lock unavailable, shared scope: the binding is cleared
        // anyway, nothing is signed out (not a failure) → line 2.
        setupWipeBind("wb", generation: g1, account: "acct-wl")
        if case .acquired(let held) = ProfileFileLock.take(shareLock) {
            let wb = sharedProbe("wb", "wipe", extraEnv: ["BRIGLIA_TEST_SHARE_WAIT": "0.1"])
            held.release()
            check("WL9 lock unavailable, shared scope: selection cleared, no sign-out, no failure → line 2",
                  flag(wb, "legacySelectionCleared") == true && flag(wb, "legacySignedOut") == false
                  && flag(wb, "outcomeFailed") == false && wb["line"] as? String == line(SetupModeText.wipeSelectionCleared, of: "wb")
                  && wb["storeSignedIn"] as? Bool == true, "\(wb)")
        } else {
            check("WL9 lock unavailable, shared scope (the test could not take the sharing lock)", false)
        }

        // The sharing lock unavailable, own scope: the own login is kept and
        // the step reports a failure → no added line.
        _ = run(["--profile", "wb", "subscription", "scope", "own"])
        let ownDir = URL(fileURLWithPath: configBase + "/briglia-profiles/wb", isDirectory: true)
        let g2 = UUID().uuidString
        var own = SubscriptionAuthState(generation: g2)
        own.credential = Self.credential("acct-wl-own")
        writeMachineStore(own, dir: ownDir)
        setupWipeBind("wb", generation: g2, account: "acct-wl-own")
        if case .acquired(let held) = ProfileFileLock.take(shareLock) {
            let busy = sharedProbe("wb", "wipe", extraEnv: ["BRIGLIA_TEST_SHARE_WAIT": "0.1"])
            held.release()
            check("WL10 lock unavailable, own scope: a reported failure, the own login kept → no added line",
                  flag(busy, "outcomeFailed") == true && busy["line"] as? String == "" && busy["ownSignedIn"] as? Bool == true, "\(busy)")
        } else {
            check("WL10 lock unavailable, own scope (the test could not take the sharing lock)", false)
        }

        // An extra with its own login, the lock free: signed out and its
        // binding cleared (kind a, line 3).
        setupWipeBind("wb", generation: g2, account: "acct-wl-own")
        let wbOwn = sharedProbe("wb", "wipe")
        check("WL11 own-login extra: signed out and selection cleared → line 3",
              flag(wbOwn, "legacySignedOut") == true && flag(wbOwn, "legacySelectionCleared") == true
              && wbOwn["line"] as? String == line(SetupModeText.wipeSignedOutAndCleared, of: "wb") && flag(wbOwn, "readyAfter") == false
              && wbOwn["ownSignedIn"] as? Bool == false, "\(wbOwn)")

        // Codex R2-2, provenance: an own-scope extra whose own login is
        // already gone, while the machine store still holds a usable login
        // for others. Its cleared selection referred to its OWN login: no
        // "shared login" fact, no added line.
        _ = run(["--profile", "wb", "subscription", "scope", "own"])
        setupWipeBind("wb", generation: g2, account: "acct-wl-own")
        let ownGone = sharedProbe("wb", "wipe")
        check("WL18 own-scope extra, own login absent, a usable machine login for others: cleared, not kept, no added line",
              flag(ownGone, "legacySelectionCleared") == true && flag(ownGone, "legacySignedOut") == false
              && flag(ownGone, "legacyLoginKept") == false && ownGone["line"] as? String == ""
              && ownGone["storeSignedIn"] as? Bool == true, "\(ownGone)")

        // Default, no other sharer (every extra own): the machine store is
        // signed out and the binding kept (kind b, line 1).
        for name in (registryDoc()?.records.map(\.name) ?? []) where name != "default" {
            _ = run(["--profile", name, "subscription", "scope", "own"])
        }
        let g3 = UUID().uuidString
        var machine = SubscriptionAuthState(generation: g3)
        machine.credential = Self.credential("acct-wl-default")
        writeMachineStore(machine)
        setupWipeBind(nil, generation: g3, account: "acct-wl-default")
        let def = sharedProbe(nil, "wipe")
        check("WL12 default with no sharer: signed out, settings still ready → line 1 (full mode at the next start)",
              flag(def, "legacySignedOut") == true && flag(def, "legacySelectionCleared") == false
              && def["line"] as? String == SetupModeText.wipeSignedOutStillReady && flag(def, "readyAfter") == true
              && def["storeSignedIn"] as? Bool == false, "\(def)")

        // No login found (the store holds only the tombstone now): nothing
        // signed out, nothing added.
        setupWipeBind(nil, generation: g3, account: "acct-wl-default")
        let none = sharedProbe(nil, "wipe")
        check("WL13 no login found: no sign-out fact, no added line (a no-op is not a sign-out)",
              flag(none, "legacySignedOut") == false && none["line"] as? String == "", "\(none)")

        for name in (registryDoc()?.records.map(\.name) ?? []) where name != "default" {
            _ = run(["--profile", name, "subscription", "scope", "shared"])
        }

        // Codex R1-3, legacy: a shared extra bound to a machine login that
        // was signed out elsewhere (no credential left): its selection is
        // cleared, but no login is kept for anyone → no added line.
        let g4 = UUID().uuidString
        writeMachineStore(SubscriptionAuthState(generation: g4))
        setupWipeBind("wa", generation: g4, account: "acct-wl-gone")
        let gone = sharedProbe("wa", "wipe")
        check("WL17 shared extra, no login left in the machine store: selection cleared, no added line",
              flag(gone, "legacySelectionCleared") == true && flag(gone, "legacySignedOut") == false
              && gone["line"] as? String == "", "\(gone)")
    }
}
