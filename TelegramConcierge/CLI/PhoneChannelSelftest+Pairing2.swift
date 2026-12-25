import ArgumentParser
import BrigliaLink
import Foundation
import NIOCore
import NIOPosix

// Manager groups of stage S6 (pairing): the real `ConversationManager`,
// simulated phones over a loopback relay. `manager-pairing` (codes, the
// notices, the list, removal by name and id, the copy to the other phone
// through a real turn), `manager-reset` (the reset and the release of the
// messages the switch-off guard holds). And `menu-phone`: the menu page's
// server side with a stand-in for the running assistant.

extension PhoneManagerLab {
    private func simulatedPhone() async -> TransportPhone {
        let reports = TransportReports()
        var configuration = PhoneSimulator.Configuration()
        configuration.tickMilliseconds = 40
        configuration.sessionSpacing = 0
        configuration.timing = RelayTiming.forTests
        let store = TransportSimStore()
        let simulator = PhoneSimulator(store: store, loop: group.next(), clock: clock, configuration: configuration) { reports.add($0) }
        await simulator.start()
        return TransportPhone(store: store, reports: reports, simulator: simulator)
    }

    /// Pairs a phone through the surface the menu page and `briglia phone
    /// pair` use.
    func pairThroughSurface(_ manager: ConversationManager) async -> (phone: TransportPhone, code: ConversationManager.PhonePairingCode)? {
        guard case .success(let code) = manager.phonePairingCode() else { return nil }
        let made = await simulatedPhone()
        guard (try? await made.simulator.pair(payload: code.payload)) != nil,
              await transportEventually(8, { await made.simulator.snapshot().reconciled }) else { return nil }
        return (made, code)
    }

    private func pairingNotices(_ texts: [String]) -> [String] { texts.filter { $0.contains("was paired with the Briglia app") } }

    // MARK: manager-pairing

    func s6Pairing() async {
        let manager = await fresh()
        ConversationManager.phoneSecurityNoticesMutedForTesting = false
        ConversationManager.phonePairingRelaysForTesting = addresses
        defer {
            ConversationManager.phoneSecurityNoticesMutedForTesting = true
            ConversationManager.phonePairingRelaysForTesting = nil
        }
        let telegram = addTelegram(manager)
        manager.noteUserActivity(on: telegramAddress)
        let lazy = manager.phoneLink == nil && manager.pairedPhoneEntries() == []
        guard let first = await pairThroughSurface(manager) else { log.check("MP1 the first phone was paired through the surface", false); return }
        let offer = try? PairingOffer(payload: first.code.payload)
        let now = clock.now().seconds
        let told = await transportEventually(4) { self.pairingNotices(telegram.delivered).count == 1 }
        let entries = manager.pairedPhoneEntries() ?? []
        // Positive evidence before "the new phone is told nothing" (S9b correction round 1: P22 was missed once
        // because MP2 looked before the notice could arrive). A later notice, the sentinel, goes to the phones through
        // the same held queue. It shows only after every earlier entry meant for that phone:
        //  - the pairing notice is queued before Telegram is told (`phoneWasPaired`: `notifyPhones` comes before
        //    the Telegram send);
        //  - the held queue is first in, first out (`PhoneLinkService.flush`: `held.removeFirst()`; `notifyPhones`
        //    appends);
        //  - each phone's entries are numbered in send order (`AssistantLink+Outgoing`: `counter += 1` per device);
        //  - the phone hands on only the next number (`PhoneLink.drain`: `waiting[delivered + 1]`).
        // So no grace period is needed: once the sentinel shows and nothing is held, a pairing notice for this phone
        // would already be showing.
        let sentinel2 = "MP2 sentinel, queued after the pairing"
        manager.phoneLink?.notifyPhones(sentinel2, except: nil)
        let settled2 = await transportEventually(8) {
            first.phone.reports.shown.map(\.text).contains(sentinel2) && manager.phoneLink?.snapshot().heldSends == 0
        }
        log.check("MP1 a code from the surface: the phone link is made on first use, the code names this assistant and is good for ten minutes, and its picture is the code's own text",
                  lazy && manager.phoneLink != nil && offer != nil && offer?.name == AssistantName.current()
                    && (now + 590...now + 600).contains(first.code.expiresAt) && first.code.qr == QRCode.encode(first.code.payload)
                    && first.code.qr?.rows.count == first.code.qr?.size,
                  "lazy \(lazy) expires in \(first.code.expiresAt - now)")
        log.check("MP2 the pairing is told on Telegram, once, naming the phone by its id and saying how to remove it; the new phone itself is told nothing (seen against a later notice it did get, nothing held); pairing made the app the latest channel",
                  told && settled2 && entries.count == 1 && telegram.delivered.first?.contains("/unpair \(entries.first?.id ?? "?") erase") == true
                    && first.phone.reports.shown.map(\.text) == [sentinel2] && savedLatest() == appChat && manager.phoneSecurityNotices == 1,
                  "\(telegram.delivered) settled \(settled2) shown \(first.phone.reports.shown.map(\.text)) latest \(savedLatest() as Any)")

        guard let second = await pairThroughSurface(manager) else { log.check("MP3 the second phone was paired", false); return }
        let firstTold = await transportEventually(6) { self.pairingNotices(first.phone.reports.shown.map(\.text)).count == 1 }
        // The same sentinel evidence as MP2, now for both phones (the ordering argument is MP2's).
        let sentinel3 = "MP3 sentinel, queued after the second pairing"
        manager.phoneLink?.notifyPhones(sentinel3, except: nil)
        let settled3 = await transportEventually(8) {
            first.phone.reports.shown.map(\.text).contains(sentinel3) && second.phone.reports.shown.map(\.text).contains(sentinel3)
                && manager.phoneLink?.snapshot().heldSends == 0
        }
        let all = manager.pairedPhoneEntries() ?? []
        let firstNotice = first.phone.reports.shown.first { !self.pairingNotices([$0.text]).isEmpty }
        log.check("MP3 a second pairing is told to the phone that was already paired (as a notice) and on Telegram; the new phone gets nothing from before its pairing (seen against a later notice it did get, nothing held)",
                  firstTold && settled3 && firstNotice?.role == "notice" && second.phone.reports.shown.map(\.text) == [sentinel3]
                    && pairingNotices(telegram.delivered).count == 2 && all.count == 2,
                  "settled \(settled3) \(first.phone.reports.shown) \(second.phone.reports.shown.map(\.text)) \(telegram.delivered.count)")
        await s6ListAndRemove(manager, telegram, first: first.phone, second: second.phone, entries: all)
        await first.phone.simulator.stop()
        await second.phone.simulator.stop()
        await s6MirrorThroughTurn()
    }

    private func s6ListAndRemove(_ manager: ConversationManager, _ telegram: SVRecordingChannel, first: TransportPhone, second: TransportPhone,
                                 entries: [ConversationManager.PhoneEntry]) async {
        guard entries.count == 2 else { log.check("MP4 two phones are listed", false); return }
        let list = manager.phonesListText()
        var ambiguous = false, unknown = false, empty = false
        if case .failure(let why) = manager.resolvePhone(entries[0].name) { ambiguous = why.text.contains(entries[0].id) && why.text.contains(entries[1].id) }
        if case .failure = manager.resolvePhone("nobody's phone") { unknown = true }
        if case .failure = manager.resolvePhone("  ") { empty = true }
        var byID = false
        if case .success(let found) = manager.resolvePhone(entries[1].id.uppercased()) { byID = found == entries[1] }
        log.check("MP4 the list names each phone with its id; a name two phones share is not guessed (the answer lists the ids), an unknown or empty word finds nothing, an id finds its phone",
                  list.contains(entries[0].id) && list.contains(entries[1].id) && ambiguous && unknown && empty && byID,
                  "ambiguous \(ambiguous) unknown \(unknown) byID \(byID)")
        // Removed on the computer (the menu, the terminal): Telegram is told.
        let noticesBefore = manager.phoneSecurityNotices
        let plain = manager.removePhone(entries[0].id, erase: false)
        let toldPhone = await transportEventually(6) { second.reports.shown.contains { $0.text.contains("was removed from the Briglia app") } }
        let toldTelegram = await transportEventually(4) { telegram.delivered.contains { $0.contains("was removed from the Briglia app") } }
        log.check("MP5 a removal asked on the computer: the phone is gone from the list, its chat is not asked to be erased, and Telegram and the other phone are told",
                  plain.ok && plain.code == "removed" && manager.pairedPhoneEntries() == [entries[1]] && toldPhone && toldTelegram
                    && manager.phoneSecurityNotices == noticesBefore + 1 && manager.phoneLink?.snapshot().erasuresOwed == 0,
                  "\(plain) phone \(toldPhone) telegram \(toldTelegram)")
        // Removed with /unpair on Telegram, with erase: the reply says it; no second notice there.
        let before = manager.phoneSecurityNotices
        await manager.handleUnpairCommand("\(entries[1].id) erase", fromTelegram: true)
        await transportPause(0.4)
        let gone = manager.removePhone(entries[1].id, erase: false)
        log.check("MP6 /unpair <id> erase: the phone is removed and owed an erase; asked on Telegram, no separate notice goes there; removing it again says it is not paired",
                  manager.pairedPhoneEntries() == [] && manager.phoneLink?.snapshot().erasuresOwed == 1 && manager.phoneSecurityNotices == before
                    && !gone.ok && gone.code == "gone" && manager.phoneReach == .none,
                  "owed \(manager.phoneLink?.snapshot().erasuresOwed ?? -1) notices \(manager.phoneSecurityNotices - before) again \(gone)")
        let handled = await manager.handleControlCommandIfNeeded("/phones")
        log.check("MP7 with the switch on /phones is a command and the command list names the phone commands",
                  handled && ConversationManager.phoneCommandLines.contains("/unpair"))
    }

    /// A text typed on one phone starts a real turn; the other phone shows
    /// the question and then the answer.
    private func s6MirrorThroughTurn() async {
        let manager = await fresh()
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        guard let first = await pair(manager), let second = await pair(manager) else { log.check("MP8 two phones paired", false); return }
        h.server.script([MidturnHarness.chatText("MP8 the answer")])
        _ = try? await first.simulator.say("MP8 the question, typed on the first phone")
        let done = await transportEventually(15) {
            second.reports.shown.map(\.text) == ["MP8 the question, typed on the first phone", "MP8 the answer"]
                && first.reports.shown.map(\.text) == ["MP8 the answer"]
        }
        await transportPause(0.4)
        _ = await manager._testAwaitIdle()
        log.check("MP8 through a real turn: the phone that typed shows the answer; the other phone shows the question (as the user's text) and then the answer, each once; history holds the question once",
                  done && second.reports.shown.first?.role == "user" && second.reports.shown.last?.role == "assistant"
                    && savedHistory().filter { $0.content == "MP8 the question, typed on the first phone" }.count == 1,
                  "\(first.reports.shown) \(second.reports.shown)")
        await first.simulator.stop()
        await second.simulator.stop()
    }

    // MARK: manager-reset

    private func carrier(_ text: String, at stamp: Date) -> Message {
        Message(role: .user, content: text, timestamp: stamp, originChannel: PhoneLinkService.address)
    }

    func s6Reset() async {
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        defer { Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey) }
        let manager = await fresh()
        ConversationManager.phoneSecurityNoticesMutedForTesting = false
        defer { ConversationManager.phoneSecurityNoticesMutedForTesting = true }
        guard let phone = await pair(manager) else { log.check("MZ1 a phone was paired", false); return }
        h.server.script([MidturnHarness.chatText("MZ1 the answer")])
        _ = try? await phone.simulator.say("MZ1 typed before the reset")
        _ = await transportEventually(15) { self.shown.last == "MZ1 the answer" }
        _ = await manager._testAwaitIdle()
        guard let old = manager._testMessages.first(where: { $0.content == "MZ1 typed before the reset" }) else {
            log.check("MZ1 the phone's message is in history", false); return
        }
        // (Phone polish Part B, Codex R4) not while the setup → full switch
        // runs: refused, still paired, no release mark written.
        manager.runMode = .starting
        let refusedReset = manager.resetPhoneLink()
        manager.runMode = .full
        log.check("MZ0 reset phone link while the switch to full mode runs: refused, the phone still paired, no release mark",
                  !refusedReset.ok && refusedReset.code == "starting" && manager.pairedPhoneEntries() != []
                    && Prefs.store.object(forKey: ConversationManager.phoneCarriersReleasedKey) == nil, "\(refusedReset)")
        let telegram = addTelegram(manager)
        let latestBefore = manager.ambientAddress
        let answer = manager.resetPhoneLink()
        let told = await transportEventually(4) { telegram.delivered.contains { $0.contains("phone link was reset") } }
        log.check("MZ1 reset phone link through the surface: the link has no key and no file, no phone is paired, the owner is told on Telegram, and what Briglia sends unasked goes to Telegram again",
                  answer.ok && answer.code == "reset" && manager.phoneLink?.snapshot().pause == .noKey && phoneFilesPresent().isEmpty
                    && (KeychainHelper.load(key: KeychainHelper.phoneLinkKeyKey) ?? "").isEmpty && manager.pairedPhoneEntries() == []
                    && latestBefore == appChat && manager.ambientAddress == telegramAddress && told,
                  "\(answer) pause \(manager.phoneLink?.snapshot().pause as Any) files \(phoneFilesPresent()) ambient \(manager.ambientAddress as Any)")
        let everywhere = "for all assistants on this computer"
        log.check("MZ1a the first assistant's reset says that it is for all assistants",
                  answer.message.contains(everywhere) && telegram.delivered.contains { $0.contains(everywhere) }, "\(answer)")
        let mark = manager.phoneCarriersReleasedThrough
        log.check("MZ2 the reset released the messages phones sent before it: with no phone link to ask, the message is no longer held (a removal and a replacement of the stores may go on)",
                  mark != nil && old.timestamp <= (mark ?? .distantPast) && manager.phoneCarrierRemovalRefusal(of: [old]) == nil
                    && manager.phoneReplacementRefusal() == nil && !manager.isProtectedPhoneCarrier(old),
                  "mark \(mark as Any) refusal \(manager.phoneCarrierRemovalRefusal(of: [old]) ?? "nil")")
        // The control: without the mark the rule of stage S5a holds the same message.
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        let heldWithout = manager.phoneCarrierRemovalRefusal(of: [old]) == ConversationManager.phoneNoAuthorityRefusal
            && manager.phoneReplacementRefusal() == ConversationManager.phoneNoAuthorityRefusal
        if let mark { Prefs.store.set(mark.timeIntervalSince1970, forKey: ConversationManager.phoneCarriersReleasedKey) }
        let later = carrier("MZ3 stored after the reset", at: (mark ?? Date()).addingTimeInterval(1))
        log.check("MZ3 without the mark the same message is held (the rule of the switch-off guard); with the mark a phone's message stored after the reset is held, one stored before it is not",
                  heldWithout && manager.phoneCarrierRemovalRefusal(of: [later]) == ConversationManager.phoneNoAuthorityRefusal
                    && manager.phoneCarrierRemovalRefusal(of: [old, later]) == ConversationManager.phoneNoAuthorityRefusal
                    && manager.phoneCarrierRemovalRefusal(of: [old]) == nil,
                  "without \(heldWithout)")
        await manager.dropPhoneLinkWithoutKey()
        log.check("MZ3a the phone link without a key can go, as after a restart (the next pairing, MZ4, makes it again)",
                  manager.phoneLink == nil && manager.channels[.phone] == nil)
        await s6ResetClock(manager)
        await phone.simulator.stop()
        await s6ResetFailed()
    }

    /// The clock went back after a reset: a message a phone sends then is
    /// still stamped later than the reset.
    private func s6ResetClock(_ manager: ConversationManager) async {
        let future = Date().addingTimeInterval(3_600)
        Prefs.store.set(future.timeIntervalSince1970, forKey: ConversationManager.phoneCarriersReleasedKey)
        guard let again = await pair(manager) else { log.check("MZ4 a phone was paired after the reset", false); return }
        h.server.script([MidturnHarness.chatText("MZ4 the answer")])
        _ = try? await again.simulator.say("MZ4 typed after the reset")
        _ = await transportEventually(15) { again.reports.shown.last?.text == "MZ4 the answer" }
        _ = await manager._testAwaitIdle()
        let stored = manager._testMessages.first { $0.content == "MZ4 typed after the reset" }
        log.check("MZ4 the reset's mark is ahead of the clock (the clock went back): a message a phone sends afterwards is stamped later than the mark, so the rule holds it again when there is no phone link to ask",
                  stored != nil && (stored?.timestamp ?? .distantPast) > future && stored.map { manager.isProtectedPhoneCarrier($0) } == true,
                  "stored \(stored?.timestamp as Any) mark \(future)")
        await again.simulator.stop()
    }

    /// A reset that does not finish writes no mark.
    private func s6ResetFailed() async {
        Prefs.store.removeObject(forKey: ConversationManager.phoneCarriersReleasedKey)
        let manager = await fresh()
        guard let phone = await pair(manager) else { log.check("MZ5 a phone was paired", false); return }
        h.server.script([MidturnHarness.chatText("MZ5 the answer")])
        _ = try? await phone.simulator.say("MZ5 typed before a reset that fails")
        _ = await transportEventually(15) { self.shown.last == "MZ5 the answer" }
        _ = await manager._testAwaitIdle()
        manager.phoneLink?.diskForTesting.failNextSaveForTesting(of: LinkFile.pairings.rawValue, .before)
        let answer = manager.resetPhoneLink()
        let held = manager._testMessages.first { $0.content == "MZ5 typed before a reset that fails" }.map { manager.isProtectedPhoneCarrier($0) }
        log.check("MZ5 a reset that does not finish says so and releases nothing: no mark is written",
                  !answer.ok && answer.code == "unknown_outcome" && manager.phoneCarriersReleasedThrough == nil && held == true,
                  "\(answer) mark \(manager.phoneCarriersReleasedThrough as Any)")
        await phone.simulator.stop()
    }
}

// MARK: - menu-phone

/// The running assistant as the menu page's server side sees it.
@MainActor
final class MenuPhoneStandIn {
    /// The running assistant's switch state the page reads (on, from the
    /// default; PHONE_MENU_DEFAULT_ON_PLAN §3.3).
    static let runningOn: [String: Any] = [
        "running": ["on": true, "source": "default"] as [String: Any],
        "saved": ["on": true, "source": "default"] as [String: Any],
        "applies_on_restart": true, "pending": false,
    ]
    var requests: [[String: Any]] = []
    var phones: [[String: Any]] = []
    var pairingOpen = false
    var nextReply: [String: Any]?
    /// The number of the offer that is open (stage S6, second session).
    var serial = 0
    /// False: the assistant recovered its phone link from its files and
    /// no longer knows the number of the code that is open.
    var serialKnown = true

    func status() -> [String: Any] {
        ["available": true, "phones": phones, "known": true, "pairing_open": pairingOpen,
         "pairing_serial": pairingOpen && serialKnown ? serial : 0, "erase_owed": 0]
    }

    func answer(_ request: [String: Any]) -> [String: Any] {
        requests.append(request)
        if let forced = nextReply, request["action"] as? String != "status" {
            nextReply = nil
            return forced
        }
        switch request["action"] as? String ?? "" {
        case "pair":
            pairingOpen = true
            serial += 1
            return ["ok": true, "payload": "briglia://pair?stand-in", "expires_at": Int64(Date().timeIntervalSince1970) + 600,
                    "qr": ["101", "010", "101"], "serial": serial, "status": status()]
        case "pair_cancel":
            if (request["serial"] as? NSNumber)?.intValue == serial { pairingOpen = false }
            return ["ok": true, "status": status()]
        case "unpair", "reset":
            return ["ok": true, "code": "removed", "message": "done", "status": status()]
        default:
            return ["ok": true, "status": status()]
        }
    }
}

private extension MenuWorkflow {
    /// A phone action as the adapter's own checks make it: called
    /// directly, with nothing that could have revoked it (ME10 to ME12 go
    /// through `handle`, where a request can lose its authority between
    /// its admission and its turn).
    func phoneAction(_ action: String, _ body: [String: Any]) -> (Bool, String?)? {
        (try? performPhoneAction(action, body, checkpoint: {})) ?? nil
    }
}

/// What a check of the menu's authority does to it, and in which order
/// things happened.
final class MenuAuthoritySeam: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 1
    private var armed = false
    private var events: [String] = []

    var current: Int { lock.withLock { generation } }
    var order: [String] { lock.withLock { events } }
    func note(_ event: String) { lock.withLock { events.append(event) } }
    func arm() { lock.withLock { armed = true } }
    /// True once: the first check after `arm()`.
    func fire() -> Bool {
        lock.withLock {
            guard armed else { return false }
            armed = false
            return true
        }
    }
    /// The link is replaced: every check of the old generation throws.
    func rotate() { lock.withLock { generation += 1 } }
}

extension PhoneChannelSelftest {
    /// The four requests of the Phone app card that change the running
    /// assistant, each on a page of its own, through `MenuWorkflow.handle`
    /// (the way the router calls it: the request is admitted, then a task
    /// of the main actor carries it out). `interfere` is called once, by
    /// the check that admits the request, and takes the page's authority
    /// away before that task runs.
    @MainActor
    private static func menuPhoneRevoked(
        _ interfere: @escaping @Sendable (MenuAuthoritySeam, MenuWorkflow) -> Void
    ) async -> (refused: Int, changes: [String], pageKept: Bool, interfered: Int, ordered: Int, detail: String) {
        var refused = 0, interfered = 0, ordered = 0, pageKept = true
        var changes: [String] = [], detail: [String] = []
        for action in ["phone_pair", "phone_pair_cancel", "phone_remove", "phone_reset"] {
            let assistant = MenuPhoneStandIn()
            var live = MenuEnvironment()
            live.phone.enabled = { true }
            live.phone.remote = { assistant.answer($0) }
            live.phone.switchState = { MenuPhoneStandIn.runningOn }
            let menu = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
            let seam = MenuAuthoritySeam()
            // The page shows a code of its own (Cancel and the reset would
            // take it off the page).
            if action != "phone_pair" { _ = menu.phoneAction("phone_pair", [:]) }
            let before = assistant.requests.count
            let shown = menu.phoneCode != nil
            // The three points, written down as they happen: the request
            // is admitted (the first check after `arm()`), its authority is
            // taken away (`interfere` notes it when it has run), and the
            // deferred action asks before it changes anything (every later
            // check). The order is asserted, not assumed.
            menu.validity.authCheck = { [weak menu] generation in
                if seam.fire() {
                    guard generation == seam.current else { throw PageAuthorizer.Superseded() }
                    seam.note("admitted")
                    if let menu { interfere(seam, menu) }
                    return
                }
                seam.note("action")
                guard generation == seam.current else { throw PageAuthorizer.Superseded() }
            }
            seam.arm()
            let reply = await menu.handle(["action": action, "id": "0a0b0c0d", "pairing": String(repeating: "5e", count: 16), "name": "iPhone", "erase": true],
                                          generation: 1)
            // (A revocation that was handed to the main actor has run by now.)
            await Task.yield()
            let made = assistant.requests[before...].compactMap { $0["action"] as? String }.filter { $0 != "status" }
            if reply == nil { refused += 1 }
            if seam.order.contains("interfered") { interfered += 1 }
            if Array(seam.order.prefix(3)) == ["admitted", "interfered", "action"] { ordered += 1 }
            if (menu.phoneCode != nil) != shown { pageKept = false }
            changes += made
            detail.append("\(action): reply \(reply == nil ? "none" : "given") changes \(made) order \(seam.order)")
        }
        return (refused, changes, pageKept, interfered, ordered, detail.joined(separator: "; "))
    }

    @MainActor
    static func menuPhoneAuthority(_ log: TransportLog) async {
        // The link is replaced right after the request was admitted (the
        // authorizer revokes before it waits for anything): the generation
        // the request carries is not the current one when its task runs.
        let rotated = await menuPhoneRevoked { seam, _ in
            seam.rotate()
            seam.note("interfered")
        }
        log.check("ME10 a phone request of the page whose link is replaced after it was admitted and before its task runs changes nothing in the assistant: pair, cancel, remove and reset each get no answer, make no request that changes anything, and leave the page's own code as it was",
                  rotated.refused == 4 && rotated.changes.isEmpty && rotated.pageKept && rotated.interfered == 4 && rotated.ordered == 4, rotated.detail)
        // The page is closed or the menu shuts down in between (every
        // ticket is voided), with the link's generation unchanged: a ticket
        // taken when the task runs would be of the new epoch, and valid.
        let voided = await menuPhoneRevoked { seam, menu in
            Task { @MainActor in
                menu.validity.revokeAll()
                seam.note("interfered")
            }
        }
        log.check("ME11 the same when every ticket of the menu is voided in between (the page closed, the menu shutting down) and the link's generation is unchanged: the request acts on the ticket it was admitted under, not on one taken when its task runs; the three points happened in this order for each request: admitted, voided, the deferred action's check",
                  voided.refused == 4 && voided.changes.isEmpty && voided.pageKept && voided.interfered == 4 && voided.ordered == 4, voided.detail)
        // The control: with its authority intact each request reaches the
        // assistant, once, through the same path.
        let intact = await menuPhoneRevoked { seam, _ in seam.note("interfered") }
        log.check("ME12 the control: through the same path, with the link and the tickets as they were, each of the four requests is answered and makes its one change in the assistant",
                  intact.refused == 0 && intact.changes == ["pair", "pair_cancel", "unpair", "reset"] && intact.interfered == 4 && intact.ordered == 4,
                  intact.detail)
        // Stated, not a guard: nothing of the menu's own end cancels a code.
        let assistant = MenuPhoneStandIn()
        var live = MenuEnvironment()
        live.phone.enabled = { true }
        live.phone.remote = { assistant.answer($0) }
        live.phone.switchState = { MenuPhoneStandIn.runningOn }
        let menu = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
        _ = menu.phoneAction("phone_pair", [:])
        let asked = assistant.requests.count
        await menu.revoke()
        await menu.shutdown()
        log.check("ME13 (a stated limit, pinned) replacing the page's link and shutting the menu down ask the assistant nothing: the code the page showed is not cancelled and stays good until it is used, replaced or ten minutes old",
                  assistant.pairingOpen && assistant.requests.count == asked,
                  "open \(assistant.pairingOpen) asked \(assistant.requests.count - asked)")
    }

    @MainActor
    static func menuPhone(_ log: TransportLog) async {
        var hidden = MenuEnvironment()
        hidden.phone.enabled = { false }
        let off = MenuWorkflow(env: hidden, runner: SetupJobRunner(secrets: [:]))
        log.check("ME1 with the card hidden the page status has no phone block and a phone action does nothing",
                  off.phoneStatus() == nil && off.phoneAction("phone_pair", [:])?.0 == false && off.phoneAction("name", [:]) == nil)

        var offline = MenuEnvironment()
        offline.phone.enabled = { true }
        let stopped = MenuWorkflow(env: offline, runner: SetupJobRunner(secrets: [:]))
        let block = stopped.phoneStatus()
        _ = await stopped.handle(["action": "lang", "lang": "en"])
        let english = stopped.phoneAction("phone_pair", [:])
        _ = await stopped.handle(["action": "lang", "lang": "it"])
        let italian = stopped.phoneAction("phone_pair", [:])
        log.check("ME2 a menu opened while Briglia is stopped shows the card and says, in the page's language, that Briglia must run to pair a phone",
                  block?["running"] as? Bool == false && english?.0 == false && italian?.0 == false && english?.1?.contains("not running") == true
                    && italian?.1?.contains("non") == true && english?.1 != italian?.1,
                  "\(String(describing: english)) \(String(describing: italian))")

        let assistant = MenuPhoneStandIn()
        var live = MenuEnvironment()
        live.phone.enabled = { true }
        live.phone.remote = { assistant.answer($0) }
        live.phone.switchState = { MenuPhoneStandIn.runningOn }
        let menu = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
        let none = menu.phoneStatus()
        let made = menu.phoneAction("phone_pair", [:])
        let showing = menu.phoneStatus()?["code"] as? [String: Any]
        log.check("ME3 Pair a phone: the page asks the running assistant for a code and shows it (its text, its picture, the time left) for as long as it is good",
                  none?["running"] as? Bool == true && none?["code"] == nil && made?.0 == true && showing?["payload"] as? String == "briglia://pair?stand-in"
                    && (showing?["qr"] as? [String])?.count == 3 && (showing?["seconds_left"] as? Int64 ?? 0) > 590,
                  "\(String(describing: showing))")
        assistant.phones = [["id": "0a0b0c0d", "name": "iPhone", "paired_at": Int64(1)]]
        assistant.pairingOpen = false
        let joined = menu.phoneStatus()
        let afterwards = menu.phoneStatus()
        log.check("ME4 when a phone used the code the page is told which one, once, and stops showing the code",
                  joined?["just_paired"] as? String == "0a0b0c0d" && joined?["code"] == nil && afterwards?["just_paired"] == nil && menu.phoneCode == nil)
        _ = menu.phoneAction("phone_pair", [:])
        assistant.pairingOpen = false
        let ended = menu.phoneStatus()
        log.check("ME5 a code that ended without a new phone (it ran out, was used up or cancelled: no code is open) is taken off the page and said as ended",
                  ended?["code_ended"] as? Bool == true && ended?["code"] == nil && menu.phoneCode == nil)
        _ = menu.phoneAction("phone_pair", [:])
        _ = menu.phoneAction("phone_pair_cancel", [:])
        log.check("ME6 the page's Cancel takes the code off the page and tells the assistant to end it (the adapter called directly; closing the page is ME13)",
                  menu.phoneCode == nil && assistant.requests.last?["action"] as? String == "pair_cancel" && !assistant.pairingOpen)
        // Another surface (the terminal) makes a newer code while the page
        // shows its own: the page's code is dead, though a code is open.
        _ = menu.phoneAction("phone_pair", [:])
        let mine = menu.phoneCode?.serial ?? -1
        let shownFirst = menu.phoneStatus()?["code"] != nil
        _ = assistant.answer(["action": "pair"])
        let replaced = menu.phoneStatus()
        let cancelsBefore = assistant.requests.filter { $0["action"] as? String == "pair_cancel" }.count
        _ = menu.phoneAction("phone_pair_cancel", [:])
        log.check("ME9 a newer code made on another surface ends the page's code: the page stops showing it at once (it would only spend a try of the newer one) and says so, and its Cancel does not end the newer code",
                  mine >= 1 && shownFirst && replaced?["code_ended"] as? Bool == true && replaced?["code"] == nil && assistant.pairingOpen
                    && assistant.serial == mine + 1
                    && assistant.requests.filter { $0["action"] as? String == "pair_cancel" }.count == cancelsBefore,
                  "mine \(mine) serial \(assistant.serial) replaced \(String(describing: replaced?["code_ended"])) open \(assistant.pairingOpen)")
        // The assistant recovered its phone link from its files (a save
        // reported a failure) or was started again: a code is open and its
        // number is not known any more. The page's code may still be good.
        _ = menu.phoneAction("phone_pair", [:])
        let shownAgain = menu.phoneStatus()?["code"] != nil
        assistant.serialKnown = false
        let untracked = menu.phoneStatus()
        let once = menu.phoneStatus()
        assistant.serialKnown = true
        log.check("ME14 when the assistant no longer knows the number of the code that is open (it recovered its phone link from its files, or was started again) the page stops showing its code and says that the code is no longer tracked, once; it does not say that the code ended",
                  shownAgain && untracked?["code_untracked"] as? Bool == true && untracked?["code_ended"] == nil && untracked?["code"] == nil
                    && menu.phoneCode == nil && assistant.pairingOpen && once?["code_untracked"] == nil,
                  "\(String(describing: untracked?["code_untracked"])) \(String(describing: untracked?["code_ended"]))")
        typealias Wait = PhoneCommand.WaitVerdict
        log.check("ME15 briglia phone pair, while it waits: a code that is open under its own number is waited for; one that is no longer open, or open under another number, ended; one that is open with no number known is said as no longer tracked, in words that do not call it invalid",
                  PhoneCommand.waitVerdict(open: true, openSerial: 7, mine: 7) == Wait.waiting
                    && PhoneCommand.waitVerdict(open: false, openSerial: 0, mine: 7) == Wait.ended
                    && PhoneCommand.waitVerdict(open: true, openSerial: 8, mine: 7) == Wait.ended
                    && PhoneCommand.waitVerdict(open: true, openSerial: 0, mine: 7) == Wait.untracked
                    && PhoneCommand.untrackedCodeWords.contains("no longer tracked") && PhoneCommand.untrackedCodeWords.contains("may still work")
                    && !PhoneCommand.untrackedCodeWords.contains("no longer valid"))
        assistant.pairingOpen = false
        let pairing = String(repeating: "5e", count: 16)
        let erased = menu.phoneAction("phone_remove", ["id": "0a0b0c0d", "pairing": pairing, "name": "iPhone", "erase": true])
        let sent = assistant.requests.last
        let plain = menu.phoneAction("phone_remove", ["id": "0a0b0c0d", "pairing": pairing, "name": "iPhone"])
        // (0.2.80, RG11) By the row's pairing id only: no short id is sent,
        // so a phone that went is never replaced by another with that id.
        log.check("ME7 Remove and Remove and erase reach the assistant with the row's pairing id (no short id) and the right form, and the page says which of the two happened",
                  erased?.0 == true && sent?["action"] as? String == "unpair" && sent?["pairing"] as? String == pairing && sent?["phone"] == nil
                    && sent?["erase"] as? Bool == true
                    && assistant.requests.last?["erase"] as? Bool == false && plain?.0 == true && erased?.1 != plain?.1 && erased?.1?.contains("iPhone") == true,
                  "\(String(describing: erased)) \(String(describing: plain))")
        _ = await menu.handle(["action": "lang", "lang": "en"])
        assistant.nextReply = ["ok": false, "code": "busy", "message": "ENGLISH-FROM-THE-ASSISTANT"]
        let busyEN = menu.phoneAction("phone_reset", [:])
        _ = await menu.handle(["action": "lang", "lang": "it"])
        assistant.nextReply = ["ok": false, "code": "busy", "message": "ENGLISH-FROM-THE-ASSISTANT"]
        let busyIT = menu.phoneAction("phone_reset", [:])
        assistant.nextReply = ["ok": false, "code": "something-new", "message": "ENGLISH-FROM-THE-ASSISTANT"]
        let other = menu.phoneAction("phone_reset", [:])
        let reset = menu.phoneAction("phone_reset", [:])
        log.check("ME8 a refusal of the assistant is said in the page's language when the page knows it, and in the assistant's words otherwise; a reset that was taken is said",
                  busyEN?.0 == false && busyIT?.0 == false && busyEN?.1 != busyIT?.1 && busyEN?.1?.contains("ENGLISH") == false
                    && other?.1 == "ENGLISH-FROM-THE-ASSISTANT" && reset?.0 == true && assistant.requests.last?["action"] as? String == "reset"
                    && reset?.1?.contains("tutti gli assistenti") == true,
                  "\(String(describing: busyEN)) \(String(describing: busyIT)) \(String(describing: other))")
        await menuPhoneAuthority(log)
        await menuPhoneSwitch(log)
        pairingConfirmation(log)
    }

    @MainActor
    private static func pairingConfirmation(_ log: TransportLog) {
        let warning = "Only pair with someone you trust. This assistant can read all messages in the shared room, including those addressed to other assistants. It may also be able to read files on this computer."
        func terminal(_ args: [String], extra: Bool, answer: String?) -> (made: Bool, events: [String], text: String) {
            var events = [String](), text = ""
            guard let command = try? PhoneCommand.parse(args) else { return (false, ["parse failed"], "") }
            let result = command.beginPairing(isExtra: extra, read: {
                events.append("read")
                return answer
            }, write: { line in
                if line.contains(warning) { events.append("warning") }
                text += line
            }, request: { body in
                let action = body["action"] as? String ?? ""
                events.append(action)
                if action == "status" { return ["status": ["phones": [["id": "existing", "name": "Phone"]]]] }
                return ["ok": true, "payload": "test-code"]
            })
            let made = result?.known == Set(["existing"]) && result?.reply["payload"] as? String == "test-code"
            return (made, events, text)
        }
        let main = terminal(["pair"], extra: false, answer: nil)
        let accepted = terminal(["pair"], extra: true, answer: " YES ")
        let scripted = terminal(["pair", "--yes", "--no-wait"], extra: true, answer: nil)
        log.check("ME16 main pairs directly, extra asks once before making a code, explicit --yes skips input",
                  main.made && main.events == ["status", "pair"] && main.text.isEmpty
                    && accepted.made && accepted.events == ["warning", "read", "status", "pair"]
                    && accepted.text.contains("Show pairing code") && accepted.text.contains("Cancel")
                    && scripted.made && scripted.events == ["warning", "status", "pair"] && scripted.text == warning + "\n")
        let refusals: [String?] = [nil, "", "cancel", "no", "yes please"]
        let closed = refusals.allSatisfy { answer in
            let cancelled = terminal(["pair", "--no-wait"], extra: true, answer: answer)
            return !cancelled.made && cancelled.events == ["warning", "read"]
        }
        log.check("ME17 with --no-wait, EOF, blank, cancellation and unexpected input all stop before the first request", closed)

        let assistant = MenuPhoneStandIn()
        var live = MenuEnvironment()
        live.language = "en"
        live.phone.enabled = { true }
        live.phone.saved = { (true, .default) }
        live.phone.remote = { assistant.answer($0) }
        live.phone.switchState = { MenuPhoneStandIn.runningOn }
        live.phone.isExtra = false
        let first = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
        log.check("ME18 the main menu needs no confirmation to pair",
                  first.phoneStatus()?["pair_warning"] == nil && first.phoneAction("phone_pair", [:])?.0 == true && assistant.serial == 1)

        live.phone.isExtra = true
        let extra = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
        extra.now = { Date(timeIntervalSince1970: 0) }
        let prompt = extra.phoneStatus()?["pair_warning"] as? String
        let refused = extra.phoneAction("phone_pair", [:])
        let cancelled = extra.phoneAction("phone_pair", ["pair_confirmation": "cancel"])
        log.check("ME19 the extra menu refuses a missing or cancelled choice and leaves another page's code alone",
                  prompt == warning && refused?.0 == false && refused?.1 == warning && cancelled?.0 == false
                    && extra.phoneCode == nil && assistant.serial == 1 && assistant.pairingOpen)
        let confirm = ["pair_confirmation": "show_code"]
        let made = extra.phoneAction("phone_pair", confirm)
        let request = assistant.requests.last
        let shown = (extra.phoneStatus()?["code"] as? [String: Any])?["payload"] as? String
        let polled = (extra.phoneStatus()?["code"] as? [String: Any])?["payload"] as? String
        _ = extra.phoneAction("phone_pair_cancel", [:])
        let retry = extra.phoneAction("phone_pair", [:])
        log.check("ME23 confirmation makes one code, stays out of the phone request and is needed again after cancellation",
                  made?.0 == true && request?["action"] as? String == "pair" && request?.count == 1
                    && shown != nil && shown == polled
                    && retry?.0 == false && extra.phoneCode == nil && assistant.serial == 2 && !assistant.pairingOpen)
        live.language = "it"
        let italian = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:])).phoneStatus()?["pair_warning"] as? String
        live.phone.enabled = { false }
        let hidden = MenuWorkflow(env: live, runner: SetupJobRunner(secrets: [:]))
        log.check("ME24 localized warning and no pairing through a hidden settings card even with confirmation",
                  italian?.contains("persona di cui ti fidi") == true && italian?.contains("stanza condivisa") == true
                    && italian?.contains("altri assistenti") == true && italian?.contains("file su questo computer") == true
                    && hidden.phoneAction("phone_pair", confirm)?.0 == false && assistant.serial == 2)
    }

    /// PHONE_MENU_DEFAULT_ON_PLAN §3.3: the switch's action and the pages
    /// that show it, with the settings writer and the assistant faked.
    @MainActor
    static func menuPhoneSwitch(_ log: TransportLog) async {
        var applied: [[String: Any]] = []
        var stopped = MenuEnvironment()
        stopped.apply = { request, _ in applied.append(request); return ["ok": true] }
        stopped.phone.saved = { (false, .stored) }
        stopped.phone.unitForcesOn = { true }
        let page = MenuWorkflow(env: stopped, runner: SetupJobRunner(secrets: [:]))
        let block = page.phoneStatus() ?? [:]
        let saved = await page.handle(["action": "phone_switch", "on": true])
        log.check("ME20 Briglia stopped: the card shows the saved choice (off) and a unit that still forces it; the switch's action saves exactly phone_app.enabled through the settings writer",
                  block["running"] as? Bool == false && (block["saved"] as? [String: Any])?["on"] as? Bool == false && block["unit_forces_on"] as? Bool == true
                    && saved?["ok"] as? Bool == true && applied.count == 1
                    && (applied.first?["phone_app"] as? [String: Any])?["enabled"] as? Bool == true && applied.first?.count == 1,
                  "\(block) \(String(describing: saved)) \(applied)")
        var refusing = MenuEnvironment()
        refusing.apply = { _, _ in ["ok": false, "error": ["code": "busy", "message": "Briglia is replacing its memory right now."] as [String: Any]] }
        let refused = await MenuWorkflow(env: refusing, runner: SetupJobRunner(secrets: [:])).handle(["action": "phone_switch", "on": false])
        log.check("ME21 a refusal of the settings writer (its admission closed) is the page's answer: nothing is claimed saved",
                  refused?["ok"] as? Bool == false, "\(String(describing: refused))")
        var running = MenuEnvironment()
        let assistant = MenuPhoneStandIn()
        running.phone.remote = { assistant.answer($0) }
        running.phone.switchState = { ["running": ["on": false, "source": "stored"] as [String: Any],
                                       "saved": ["on": true, "source": "stored"] as [String: Any],
                                       "applies_on_restart": true, "pending": true] }
        let off = MenuWorkflow(env: running, runner: SetupJobRunner(secrets: [:])).phoneStatus() ?? [:]
        log.check("ME22 running with the app off and on saved: the page has the pending change and no pairing status, and the assistant's phone surface is asked nothing",
                  off["pending"] as? Bool == true && (off["switch_running"] as? [String: Any])?["on"] as? Bool == false
                    && off["phones"] == nil && assistant.requests.isEmpty, "\(off)")
    }
}
