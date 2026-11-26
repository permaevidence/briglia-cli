import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Stage S11: `manager-presence`. With the real manager: after a restart a
// phone that is gone is not "connected" in `/status` or `doctor` (the menu
// shows no per-phone presence, only the relays), and a file it still owes
// is not uploaded again after the 72-hour sweep because its backlog was
// served; once the phone speaks again (a live frame) it is connected, and
// the owed file is uploaded again for it, as S10 intends.

extension PhoneManagerLab {
    func s11Presence() async {
        let hosts = await flHosts(2)
        guard hosts.count == 2 else { log.check("SETUP-LP0 two fake hosts", false); return }
        defer { for host in hosts { Task { await host.stop() } } }
        flConfigure(hosts)
        defer { ConversationManager.phoneLinkConfigurationForTesting = ChannelWorld.configuration() }
        let manager = await fresh()
        guard let phone = await pair(manager), let service = manager.phoneLink, let key = service.snapshot().devices.first?.key else {
            log.check("LP0p a phone paired", false); return
        }
        // A file the phone never acknowledges (its store fails): owed.
        phone.store.failStores(1_000)
        try? await manager.sendDocument(Data(flFile(3_000, seed: 71)), filename: "LP.txt", caption: nil, mimeType: "text/plain", to: PhoneLinkService.address)
        let owed = await transportEventually { service.blobs.known?.count == 1 && service.blobs.known?.first?.uploads.filter(\.accepted).count == 2 }
        let sha = service.blobs.known?.first?.sha ?? "-"

        // The computer's link ends; the phone sends a text the relay keeps
        // and goes away; 72 hours later the assistant starts again.
        await manager.stopPhoneLink()
        let leftBefore = await relay?.currentStats().left ?? 0
        h.server.script([MidturnHarness.chatText("LP answered")])
        _ = try? await phone.simulator.say("LP1 sent while the computer was off")
        await transportPause(0.3)
        await phone.simulator.stop()
        let phoneGone = await transportEventually { (await self.relay?.currentStats().left ?? 0) > leftBefore }
        clock.advance(seconds: PhoneBlobs.sweepSeconds + 60)
        let next = await h.restart()
        self.manager = next
        guard let after = next.phoneLink else { log.check("LP0q the link started again at launch", false); return }
        let caughtUp = await transportEventually(10) {
            guard let status = await after.relayStatus(), !status.relays.isEmpty else { return false }
            return status.relays.allSatisfy { $0.up && $0.caughtUp }
        }
        let taken = await transportEventually(10) {
            self.h.server.completeRequests.contains { String(decoding: $0.body, as: UTF8.self).contains("LP1 sent while the computer was off") }
        }
        _ = await next._testAwaitIdle()
        await after.upkeepFilesForTesting()
        let lines = next.phoneStatusLines().joined(separator: "\n")
        let report = next.phoneStatus()["doctor"] as? [String: Any]
        let doctor = PhoneDoctor.findings(enabled: true, status: next.phoneStatus(), files: PhoneDoctor.filesOnDisk()).map(\.text)
        let absent = !after.isConnected(key) && after.snapshot().heard[key.hex] == nil
        log.check("LP1 after a restart that served only the gone phone's backlog (its text taken), `/status` does not call it connected and `doctor` counts 0 heard in the last two minutes",
                  owed && phoneGone && caughtUp && taken && absent && !lines.contains(", connected") && (report?["connected"] as? Int) == 0
                      && doctor.contains { $0.contains("0 heard in the last two minutes") },
                  "owed \(owed) gone \(phoneGone) caughtUp \(caughtUp) taken \(taken) absent \(absent) lines \(lines) connected \(String(describing: report?["connected"]))")
        let swept = hosts.allSatisfy { $0.stored[sha] == nil }
        log.check("LP2 S10's 72-hour sweep after that restart deletes the owed file's uploads and does not upload it again: the phone that owes it is gone (only its backlog was served)",
                  absent && swept && after.blobs.reuploads == 0 && after.blobs.known?.count == 1,
                  "swept \(swept) reuploads \(after.blobs.reuploads) \(String(describing: after.blobs.known))")

        // The phone comes back: a live frame.
        await phone.simulator.start()
        let back = await transportEventually(10) { after.isConnected(key) }
        let backLines = next.phoneStatusLines().joined(separator: "\n")
        let backReport = next.phoneStatus()["doctor"] as? [String: Any]
        log.check("LP3 the phone speaks again (a frame after the relay's end-of-stored marker): `/status` says connected and `doctor` counts it heard",
                  back && backLines.contains(", connected") && (backReport?["connected"] as? Int) == 1,
                  "back \(back) lines \(backLines) connected \(String(describing: backReport?["connected"]))")
        await after.upkeepFilesForTesting()
        let again = hosts.allSatisfy { $0.stored[sha] != nil } && after.blobs.reuploads == 2
        log.check("LP4 now present and still owing the file (its store fails), the phone gets it uploaded again (S10's rule, unchanged)",
                  back && again, "again \(again) reuploads \(after.blobs.reuploads)")
        phone.store.failStores(0)
    }
}
