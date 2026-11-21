import BrigliaLink
import Foundation

// Stage S8, Codex round 3 checks (in `manager-authority2` and
// `manager-upgrade-revoked`).
//
// AU11/AU12: a phone's REPEATED `stop` of a run that is still finishing
//   (the run is held inside its tool body by `SVToolHold`, the repeat-stop
//   fixture of the stop-visibility selftest, so cancellation cannot end it;
//   the repeat is matched by the interrupted-turn marker's trigger). AU11:
//   the repeat is held at the stop's own cutoff (`stopCutoffInterleave`
//   seam) while its phone is removed and another one paired; AU12: the
//   valid control.
// XR7: the real install path's last decision before the swap
//   (`UpgradeService.installVerified`, the tail `downloadAndInstall` runs
//   after its download and verification) on a scratch installation.

extension PhoneManagerLab {
    /// AU11–AU12 (C3, repeated stop).
    func auRepeatStop(_ label: String, revoke: Bool) async {
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("\(label) a phone paired", false); return }
        let hold = SVToolHold(tool: "bash")
        final class Gate: @unchecked Sendable { var armed = false; var held = false }
        let cutoff = LifeGate()
        let flags = Gate()
        defer {
            hold.release()
            ConversationManager.stopCutoffInterleaveForTesting = nil
            cutoff.release()
        }
        let local = rsLocalModel()
        h.server.script([
            MidturnHarness.chatTools([(id: "\(label.lowercased())-held", name: "bash", args: ["command": "true"])]),
            MidturnHarness.chatText("\(label) the answer of the stopped turn"),
        ])
        let arrived0 = hold.arrived
        manager._testStartTurn(for: terminal("\(label) a task in the terminal"))
        let running = await transportEventually(15) { hold.arrived > arrived0 }
        guard let run = manager._svActiveRunId else { log.check("\(label) the held turn runs", false, "running \(running)"); return }
        // The first stop: "still finishing" (the tool body cannot be cancelled).
        let first = "\(label.lowercased())a", second = "\(label.lowercased())b"
        await sgStop(phone, first)
        let firstResult = await sgAwaitResult(phone, first, 30)
        let stillFirst = firstResult?.lines.contains { $0.hasPrefix("⛔") && $0.contains("still finishing") } ?? false
        let seriesIds0 = Set(manager.stoppedRunsFinishing[run]?.series.values.map { $0 } ?? [])
        let oldSeries = seriesIds0.first.flatMap { manager.noticeSeriesRegistry[$0] }
        // The repeat, held at the stop's own cutoff (only the repeat).
        flags.armed = true
        ConversationManager.stopCutoffInterleaveForTesting = {
            guard flags.armed, !flags.held else { return }
            flags.held = true
            await cutoff.wait()
        }
        let revoked0 = service.requestsRevokedForTesting
        await sgStop(phone, second)
        let atCutoff = await transportEventually(15) { cutoff.hasEntered }
        var removed = false
        var other: TransportPhone?
        if revoke {
            removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
            other = await pair(manager)
        }
        let oldInvalidated = oldSeries?.invalidated ?? false
        cutoff.release()
        // The repeat decides with the run still unfinished, then ends.
        let repeatEnded = await transportEventually(30) { service.requestsInFlightForTesting <= 0 && (revoke || self.auResults(phone, second).count == 1) }
        let seriesIdsAfter = Set(manager.stoppedRunsFinishing[run]?.series.values.map { $0 } ?? [])
        let replacement = !seriesIdsAfter.subtracting(seriesIds0).isEmpty
        let finishingBeforeRelease = manager.stoppedRunsFinishing[run] != nil
        // Now the run ends, under the stop's rules.
        hold.release()
        let idle = await manager._testAwaitIdle(timeout: 20)
        await transportPause(2.0)
        if revoke {
            let shownB = other?.reports.shown.map(\.text) ?? []
            log.check("\(label) a phone's repeated `stop` of a run still finishing (the first answered \"still finishing\"), held at the stop's cutoff while its phone is removed and another paired: the old follow-up series was invalidated, the repeat's authority was revoked, no replacement series was made for the run, the old phone gets no repeat result, and the new phone is shown neither \"⛔\" nor the old completion after the run ends (on the local test model)",
                      local && running && stillFirst && oldSeries != nil && atCutoff && removed && other != nil && oldInvalidated
                        && service.requestsRevokedForTesting > revoked0 && repeatEnded && finishingBeforeRelease && !replacement
                        && auResults(phone, second).isEmpty && !shownB.contains { $0.hasPrefix("⛔") || $0.hasPrefix("✅") } && idle,
                      "local \(local) running \(running) first still \(stillFirst) old series \(oldSeries != nil) at cutoff \(atCutoff) removed \(removed) other \(other != nil) old invalidated \(oldInvalidated) revoked \(revoked0)→\(service.requestsRevokedForTesting) repeat ended \(repeatEnded) finishing \(finishingBeforeRelease) series \(seriesIds0.count)→\(seriesIdsAfter.count) replacement \(replacement) results \(auResults(phone, second)) B shown \(shownB.map { $0.prefix(50) }) idle \(idle)")
        } else {
            let shown = phone.reports.shown.map(\.text)
            let firstAt = shown.firstIndex { $0.contains("\"\(first)\"") }
            let secondAt = shown.firstIndex { $0.contains("\"\(second)\"") }
            let doneAt = shown.firstIndex { $0.hasPrefix("✅") }
            let repeatText = auResults(phone, second).first?.lines.joined(separator: " ") ?? ""
            let ordered = firstAt.flatMap { f in secondAt.flatMap { s in doneAt.map { d in f < s && s < d } } } ?? false
            log.check("\(label) (control) a phone's repeated `stop` of a run still finishing, with nothing changing: the first result (\"still finishing\"), then the repeat's (\"Already stopping\"), then exactly one completion after both; the repeat joined the run's one series",
                      local && running && stillFirst && atCutoff && repeatEnded && repeatText.hasPrefix("⛔ Already stopping") && ordered
                        && shown.filter { $0.hasPrefix("✅") }.count == 1 && !replacement && idle,
                      "local \(local) running \(running) first still \(stillFirst) at cutoff \(atCutoff) repeat \(repeatText.prefix(60)) order \(String(describing: firstAt)) \(String(describing: secondAt)) \(String(describing: doneAt)) completions \(shown.filter { $0.hasPrefix("✅") }.count) replacement \(replacement) idle \(idle)")
        }
    }

    /// XR7 (Codex round 3 note): the real install path's decision before
    /// the swap. A throwing decision leaves a scratch installation as it was
    /// (binary and bundle, no staging leftovers); a passing one swaps it
    /// (control). The scratch binaries are shell scripts (`bundle-check`
    /// exits 0); nothing is downloaded, no live installation is touched.
    func xrRealSwapGuard() {
        let fm = FileManager.default
        let root = StoragePaths.dataRoot.appendingPathComponent("xr7-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: root) }
        let installDir = root.appendingPathComponent("install"), staged = root.appendingPathComponent("staged")
        let executable = installDir.appendingPathComponent("briglia-xr7")
        let bundle = installDir.appendingPathComponent(BundleCheck.bundleName)
        let newBinary = staged.appendingPathComponent("briglia-xr7-new")
        let newBundle = staged.appendingPathComponent(BundleCheck.bundleName)
        func write(_ url: URL, _ text: String, executable: Bool = false) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
            if executable { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        }
        write(executable, "#!/bin/sh\n# old\nexit 0\n", executable: true)
        write(bundle.appendingPathComponent("marker"), "old")
        write(newBinary, "#!/bin/sh\n# new\nexit 0\n", executable: true)
        write(newBundle.appendingPathComponent("marker"), "new")
        func state() -> String {
            let bin = (try? String(contentsOf: executable, encoding: .utf8))?.contains("# new") == true ? "new" : "old"
            let mark = (try? String(contentsOf: bundle.appendingPathComponent("marker"), encoding: .utf8)) ?? "none"
            let leftovers = ((try? fm.contentsOfDirectory(atPath: installDir.path)) ?? []).filter { $0.hasPrefix(".briglia-upgrade-") }
            return "\(bin)/\(mark)/\(leftovers.count)"
        }
        var refused = false
        do {
            try UpgradeService.installVerified(newBinary: newBinary, newBundle: newBundle, executable: executable, installedBundle: bundle,
                                               allowSudo: false, proceed: { throw UpgradeService.UpgradeError(message: "revoked") }, progress: { _ in })
        } catch { refused = true }
        let afterRefusal = state()
        var applied = true
        do {
            try UpgradeService.installVerified(newBinary: newBinary, newBundle: newBundle, executable: executable, installedBundle: bundle,
                                               allowSudo: false, proceed: {}, progress: { _ in })
        } catch { applied = false }
        let afterControl = state()
        log.check("XR7 the real install path's last decision before the swap: on a scratch installation a throwing decision changes nothing (old binary, old bundle, no staging leftovers) and a passing one swaps both in (control)",
                  refused && afterRefusal == "old/old/0" && applied && afterControl == "new/new/0",
                  "refused \(refused) after refusal \(afterRefusal) applied \(applied) after control \(afterControl)")
    }
}
