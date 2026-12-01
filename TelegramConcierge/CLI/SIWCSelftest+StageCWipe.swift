import Foundation

/// Stage C: `/deleteuserdata` with several assistants (SIWC plan §3.6,
/// §3.8 "Wipe", D24) and the own → shared scope transition (§3.8, R4).
extension SIWCSelftest {
    final class WipeProbe: @unchecked Sendable {
        var revoked: [String] = []
        var cleared = 0
        var confirm = true
    }

    static func wipeContext(_ root: URL, multi: Bool, isExtra: Bool, scopeOwn: Bool, own: SIWCStore, machine: SIWCStore,
                            others: [String], extraStores: [URL] = [], probe: WipeProbe, paths: SIWCHost.Paths) -> SIWCWipe.Context {
        SIWCWipe.Context(multi: multi, isExtra: isExtra, scopeOwn: scopeOwn, ownStore: own, machineStore: machine,
                         otherSharers: { others }, hostPaths: paths,
                         revoke: { t in probe.revoked.append(t.clientId); return probe.confirm },
                         clearSelection: { probe.cleared += 1 }, now: { Int(Date().timeIntervalSince1970) })
    }

    static func stageCWipeTests(_ root: URL, _ c: Checks) async throws {
        func fixture(_ name: String) -> (machine: SIWCStore, own: SIWCStore, extra: SIWCStore, paths: SIWCHost.Paths) {
            let base = root.appendingPathComponent(name)
            let machine = SIWCStore(directory: base.appendingPathComponent("machine-config"))
            let own = SIWCStore(directory: base.appendingPathComponent("extra-own"))
            let extra = SIWCStore(directory: base.appendingPathComponent("extra-other"))
            let paths = SIWCHost.Paths(machineConfigRoot: machine.directory, machineDir: base.appendingPathComponent("machine"),
                                       storeDirectories: { [machine.directory, own.directory, extra.directory] },
                                       shareLock: base.appendingPathComponent("machine/chatgpt-share.lock"))
            return (machine, own, extra, paths)
        }
        // 1. Never-multi: every registration signed out, revoked, files removed, host removed.
        do {
            let f = fixture("wipe-never")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipe1", sub: "s1", new: true, tokens: tokens("w1"))
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipe2", sub: "s2", new: true, tokens: tokens("w2"))
            let probe = WipeProbe()
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                           others: [], probe: probe, paths: f.paths), shareLocked: false, into: &result)
            c.check("wipe never-multi: every registration revoked", Set(probe.revoked) == ["oaiappWipe1", "oaiappWipe2"])
            c.check("wipe never-multi: the three SIWC files are removed", !FileManager.default.fileExists(atPath: f.machine.tokenFile.path)
                    && !FileManager.default.fileExists(atPath: f.machine.registrationsFile.path) && !FileManager.default.fileExists(atPath: f.machine.keyFile.path))
            c.check("wipe never-multi: the host file is removed (no registration left)", !FileManager.default.fileExists(atPath: f.paths.hostFile.path))
            c.check("wipe never-multi: the selection is cleared, no failure", probe.cleared == 1 && result.failures.isEmpty)
            // Phone polish §1.4 (Part B): the outcome facts describe what the
            // step did. Registrations were signed out; this probe's clear
            // changed no runtime keys, so no active selection was removed.
            c.check("WF1 wipe facts: registrations signed out → signedOut; a clear that removes no active endpoint → not selectionCleared",
                    result.signedOut && !result.selectionCleared)
        }
        // Phone polish §1.4 (Part B, round-9 note): a step that finds nothing
        // reports nothing, and a clear counts only when it removed this
        // assistant's ACTIVE SIWC runtime endpoint.
        do {
            let f = fixture("wipe-facts-empty")
            let probe = WipeProbe()
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                           others: [], probe: probe, paths: f.paths), shareLocked: false, into: &result)
            c.check("WF2 wipe facts: no SIWC login found → not signedOut (a successful no-op is not a sign-out), no failure",
                    !result.signedOut && result.failures.isEmpty && probe.revoked.isEmpty)
            // A store that still holds a record, already signed out (its
            // tombstone): the step retires and removes it, and still
            // signed nobody out.
            let g = fixture("wipe-facts-retired")
            _ = try await signIn(g.machine, g.paths, clientId: "oaiappWipeR", new: true, tokens: tokens("wr"))
            _ = try await g.machine.tombstone("oaiappWipeR")
            let retiredProbe = WipeProbe()
            var retired = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: g.machine, machine: g.machine,
                                           others: [], probe: retiredProbe, paths: g.paths), shareLocked: false, into: &retired)
            c.check("WF2b wipe facts: a store holding only an already signed-out record → not signedOut; its files removed",
                    !retired.signedOut && retired.failures.isEmpty && !FileManager.default.fileExists(atPath: g.machine.tokenFile.path),
                    "signedOut \(retired.signedOut) failures \(retired.failures)")
        }
        do {
            let f = fixture("wipe-facts-active")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipeF", new: true, tokens: tokens("wf"))
            let runtimeKeys = [ProviderProfiles.activeProfileKey, ChatGPTRoute.routeKey, KeychainHelper.openAICompatibleBaseURLKey]
            let saved = KeychainHelper.loadSnapshot()
            defer {
                var restore: [String: String?] = [:]
                for key in runtimeKeys { restore[key] = saved[key] }
                try? KeychainHelper.saveBatch(restore)
            }
            try KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.chatgpt.rawValue,
                                          ChatGPTRoute.routeKey: "siwc", KeychainHelper.openAICompatibleBaseURLKey: SIWCEndpoint.apiBase])
            let probe = WipeProbe()
            var ctx = wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                  others: [], probe: probe, paths: f.paths)
            // The clear removes the runtime endpoint, as SIWCSelection.clearDelta does.
            ctx.clearSelection = { probe.cleared += 1; try KeychainHelper.saveBatch([KeychainHelper.openAICompatibleBaseURLKey: String?.none]) }
            var result = SIWCWipe.Result()
            await SIWCWipe.run(ctx, shareLocked: false, into: &result)
            c.check("WF3 wipe facts: the active SIWC endpoint removed by the clear → selectionCleared (and signedOut)",
                    result.selectionCleared && result.signedOut && probe.cleared == 1)
        }
        // Codex R1-3: the login was signed out elsewhere (only its tombstone
        // is left) while this assistant's SIWC selection is still active.
        do {
            let f = fixture("wipe-facts-nologin-active")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipeN", new: true, tokens: tokens("wn"))
            _ = try await f.machine.tombstone("oaiappWipeN")
            let runtimeKeys = [ProviderProfiles.activeProfileKey, ChatGPTRoute.routeKey, KeychainHelper.openAICompatibleBaseURLKey]
            let saved = KeychainHelper.loadSnapshot()
            defer {
                var restore: [String: String?] = [:]
                for key in runtimeKeys { restore[key] = saved[key] }
                try? KeychainHelper.saveBatch(restore)
            }
            try KeychainHelper.saveBatch([ProviderProfiles.activeProfileKey: ProviderProfiles.Profile.chatgpt.rawValue,
                                          ChatGPTRoute.routeKey: "siwc", KeychainHelper.openAICompatibleBaseURLKey: SIWCEndpoint.apiBase])
            let probe = WipeProbe()
            var ctx = wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                  others: [], probe: probe, paths: f.paths)
            ctx.clearSelection = { probe.cleared += 1; try KeychainHelper.saveBatch([KeychainHelper.openAICompatibleBaseURLKey: String?.none]) }
            var result = SIWCWipe.Result()
            await SIWCWipe.run(ctx, shareLocked: false, into: &result)
            var outcome = SubscriptionSharing.WipeOutcome()
            outcome.siwcSignedOut = result.signedOut
            outcome.siwcSelectionCleared = result.selectionCleared
            let line = ConversationManager.chatGPTWipeLine(chatgptWasActive: true, onSIWC: true, outcome: outcome, after: KeychainHelper.loadSnapshot())
            c.check("WF5 wipe facts: no live login, the active selection cleared → selectionCleared, not signedOut, and no added line",
                    result.selectionCleared && !result.signedOut && line == nil, "line \(line ?? "nil")")
        }
        // 2. Revoke not confirmed: still cleared locally, the note says so.
        do {
            let f = fixture("wipe-unconfirmed")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipe3", new: true, tokens: tokens("w3"))
            let probe = WipeProbe(); probe.confirm = false
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                           others: [], probe: probe, paths: f.paths), shareLocked: false, into: &result)
            c.check("wipe: remote revoke not confirmed → reported", result.notes.contains(SIWCLogoutOutcome.unconfirmedMessage)
                    && !FileManager.default.fileExists(atPath: f.machine.tokenFile.path))
        }
        // 3. A shared extra: only its own selection; the shared login stays; host kept.
        do {
            let f = fixture("wipe-shared-extra")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipe4", new: true, tokens: tokens("w4"))
            let probe = WipeProbe()
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: true, isExtra: true, scopeOwn: false, own: f.own, machine: f.machine,
                                           others: ["Bree", "Health"], probe: probe, paths: f.paths), shareLocked: true, into: &result)
            c.check("wipe shared extra: nothing revoked, the shared login stays", probe.revoked.isEmpty
                    && (try? f.machine.readTokens())?.record("oaiappWipe4")?.tokens != nil)
            c.check("wipe shared extra: its own selection is cleared and the note names who keeps it",
                    probe.cleared == 1 && result.notes.contains { $0.contains("Bree, Health") })
            c.check("wipe shared extra: the host file is kept, and says so", FileManager.default.fileExists(atPath: f.paths.hostFile.path)
                    && result.notes.contains(SIWCHost.keptMessage))
            c.check("WF4 wipe facts: a shared extra keeps the shared login → not signedOut", !result.signedOut)
        }
        // (Codex Part B R1-3, R2-2) loginKept means the shared login stays
        // USABLE (the active registration's record classifies .usable), and
        // only for a shared selection.
        func keptFixture(_ name: String, _ clientId: String) async throws -> (f: (machine: SIWCStore, own: SIWCStore, extra: SIWCStore, paths: SIWCHost.Paths), generation: String) {
            let f = fixture(name)
            let outcome = try await signIn(f.machine, f.paths, clientId: clientId, new: true, tokens: tokens(clientId))
            guard case .saved(_, let generation) = outcome else { throw SIWCError(.local, "fixture") }
            let active = try await f.machine.activate(.init(clientId: clientId, generation: generation, replacementId: nil))
            return (f, active)
        }
        func wipeKept(_ f: (machine: SIWCStore, own: SIWCStore, extra: SIWCStore, paths: SIWCHost.Paths), scopeOwn: Bool = false) async -> SIWCWipe.Result {
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: true, isExtra: true, scopeOwn: scopeOwn, own: f.own, machine: f.machine,
                                           others: ["Bree"], probe: WipeProbe(), paths: f.paths), shareLocked: true, into: &result)
            return result
        }
        do {
            let k = try await keptFixture("wipe-kept-live", "oaiappKeptL")
            let result = await wipeKept(k.f)
            c.check("WF6 wipe facts: a shared extra whose shared login is usable → loginKept", result.loginKept && !result.signedOut)
        }
        do {
            let k = try await keptFixture("wipe-kept-invalid", "oaiappKeptI")
            try await k.f.machine.requireLogin("oaiappKeptI", generation: k.generation, invalidClient: true)
            let stillTokens = ((try? k.f.machine.readTokens()) ?? nil)?.record("oaiappKeptI")?.tokens != nil
            let result = await wipeKept(k.f)
            c.check("WF7 wipe facts: an invalidated client that still holds tokens → not loginKept", stillTokens && !result.loginKept)
        }
        do {
            let k = try await keptFixture("wipe-kept-relogin", "oaiappKeptR")
            if var file = try k.f.machine.readTokens(), var record = file.record("oaiappKeptR"), let key = try k.f.machine.integrityKey(create: false) {
                record.requiresLogin = true
                try SIWCStore.bind(&record, key: key)
                file.update("oaiappKeptR") { $0 = record }
                try k.f.machine.writeTokens(file)
            }
            let stillTokens = ((try? k.f.machine.readTokens()) ?? nil)?.record("oaiappKeptR")?.tokens != nil
            let result = await wipeKept(k.f)
            c.check("WF8 wipe facts: a record that needs sign-in but kept its tokens → not loginKept", stillTokens && !result.loginKept)
        }
        do {
            let k = try await keptFixture("wipe-kept-ownscope", "oaiappKeptO")
            let result = await wipeKept(k.f, scopeOwn: true)
            c.check("WF9 wipe facts: an own-scope extra (its own login absent) with a usable machine login → not loginKept",
                    !result.loginKept && !result.signedOut)
        }
        // (Codex Part B R1-3) The same shared extra when the shared login was
        // already signed out (only its tombstone left): nothing is kept.
        do {
            let f = fixture("wipe-shared-extra-gone")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipeG", new: true, tokens: tokens("wg"))
            _ = try await f.machine.tombstone("oaiappWipeG")
            let probe = WipeProbe()
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: true, isExtra: true, scopeOwn: false, own: f.own, machine: f.machine,
                                           others: ["Bree"], probe: probe, paths: f.paths), shareLocked: true, into: &result)
            c.check("WF6b wipe facts: a shared extra whose shared login was already signed out → not loginKept",
                    !result.loginKept && !result.signedOut && probe.cleared == 1)
        }
        // 4. An own extra: its own store is retired and removed before the scope moves; the machine store stays.
        do {
            let f = fixture("wipe-own-extra")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipe5", new: true, tokens: tokens("w5"))
            _ = try await signIn(f.own, f.paths, clientId: "oaiappWipe6", sub: "s6", new: true, tokens: tokens("w6"))
            let probe = WipeProbe()
            let ctx = wipeContext(root, multi: true, isExtra: true, scopeOwn: true, own: f.own, machine: f.machine,
                                  others: ["Bree"], probe: probe, paths: f.paths)
            var result = SIWCWipe.Result()
            await SIWCWipe.retireOwn(ctx, into: &result)
            c.check("wipe own extra: its own registrations are signed out, revoked and removed", !result.ownRetirementFailed
                    && probe.revoked == ["oaiappWipe6"] && !FileManager.default.fileExists(atPath: f.own.tokenFile.path))
            await SIWCWipe.run(ctx, shareLocked: true, into: &result)
            c.check("wipe own extra: the shared login is untouched", (try? f.machine.readTokens())?.record("oaiappWipe5")?.tokens != nil)
        }
        // 5. An own extra whose store can't be retired: the scope must stay own.
        do {
            let f = fixture("wipe-own-fails")
            _ = try await signIn(f.own, f.paths, clientId: "oaiappWipe7", new: true, tokens: tokens("w7"))
            chmod(f.own.tokenFile.path, 0o644)   // not owner-only: unreadable for the store
            let probe = WipeProbe()
            var result = SIWCWipe.Result()
            await SIWCWipe.retireOwn(wipeContext(root, multi: true, isExtra: true, scopeOwn: true, own: f.own, machine: f.machine,
                                                 others: [], probe: probe, paths: f.paths), into: &result)
            chmod(f.own.tokenFile.path, 0o600)
            c.check("wipe own extra: a failed retirement keeps the scope own and reports it", result.ownRetirementFailed
                    && result.failures.contains { $0.contains("keeps its own ChatGPT login") } && probe.revoked.isEmpty)
        }
        // 6. Default with sharers: nothing signed out; default as last sharer: signed out.
        do {
            let f = fixture("wipe-default")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipe8", new: true, tokens: tokens("w8"))
            let probe = WipeProbe()
            var result = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: true, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                           others: ["Health"], probe: probe, paths: f.paths), shareLocked: true, into: &result)
            c.check("wipe default with sharers: the shared login stays, the note names them", probe.revoked.isEmpty
                    && (try? f.machine.readTokens())?.record("oaiappWipe8")?.tokens != nil && result.notes.contains { $0.contains("Health") })
            // An own extra elsewhere still has a registration: host kept (D24).
            _ = try await signIn(f.extra, f.paths, clientId: "oaiappWipe9", sub: "s9", new: true, tokens: tokens("w9"))
            var last = SIWCWipe.Result()
            await SIWCWipe.run(wipeContext(root, multi: true, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                           others: [], probe: probe, paths: f.paths), shareLocked: true, into: &last)
            c.check("wipe default as last sharer: the shared login is signed out and removed", probe.revoked == ["oaiappWipe8"]
                    && !FileManager.default.fileExists(atPath: f.machine.tokenFile.path))
            c.check("wipe (D24): the host stays while another store still has a registration", FileManager.default.fileExists(atPath: f.paths.hostFile.path)
                    && last.notes.contains(SIWCHost.keptMessage))
            _ = try await f.extra.retireAll(); _ = try f.extra.removeFiles()
            var final = SIWCWipe.Result()
            SIWCWipe.removeHost(wipeContext(root, multi: true, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                            others: [], probe: probe, paths: f.paths), shareLocked: false, into: &final)
            c.check("wipe (D24): removed once no registration is left anywhere", !FileManager.default.fileExists(atPath: f.paths.hostFile.path))
        }
        // 7. A live reservation keeps the host (a sign-in in progress elsewhere).
        do {
            let f = fixture("wipe-reservation")
            _ = try SIWCHost.reserve(f.paths, attemptId: UUID().uuidString, profile: "health", storePath: f.extra.directory.path,
                                     ownerLease: nil, now: Int(Date().timeIntervalSince1970))
            var result = SIWCWipe.Result()
            SIWCWipe.removeHost(wipeContext(root, multi: false, isExtra: false, scopeOwn: false, own: f.machine, machine: f.machine,
                                            others: [], probe: WipeProbe(), paths: f.paths), shareLocked: false, into: &result)
            c.check("wipe (R5): a live host reservation keeps the host", FileManager.default.fileExists(atPath: f.paths.hostFile.path)
                    && result.notes.contains(SIWCHost.keptMessage))
        }
        // 8. Integration: the never-multi `/deleteuserdata` ChatGPT step runs the SIWC step and merges its report.
        do {
            let f = fixture("wipe-integration")
            _ = try await signIn(f.machine, f.paths, clientId: "oaiappWipeI", new: true, tokens: tokens("wI"))
            let probe = WipeProbe(); probe.confirm = false
            let legacy = SubscriptionAuthStore(directory: root.appendingPathComponent("wipe-integration/legacy"))
            let report = await SubscriptionSharing.wipe(store: legacy, siwc: wipeContext(root, multi: false, isExtra: false, scopeOwn: false,
                own: f.machine, machine: f.machine, others: [], probe: probe, paths: f.paths))
            c.check("wipe integration: the SIWC step runs inside the ChatGPT step and its notes are reported",
                    probe.revoked == ["oaiappWipeI"] && report.notes.contains(SIWCLogoutOutcome.unconfirmedMessage))
        }
    }
}
