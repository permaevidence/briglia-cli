import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Sign in with ChatGPT in the running assistant (SIWC plan §3.4, §3.10,
// §5.1, D2, D23): the `/subscription` commands on the SIWC route, the paste
// interceptor (before any persistence), the plan-state notices this
// assistant owns, and the one-time invitation.

/// The destination identity of this process's pushes (bot fingerprint +
/// paired chat), read from any task by `SIWCPlanState.destination`.
enum SIWCNoticeDestination {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: String?
    static var current: String? { lock.lock(); defer { lock.unlock() }; return value }
    static func set(_ new: String?) { lock.lock(); value = new; lock.unlock() }

    // (Experimental phone channel, stage S9b: plan §3.4.) The app chat's
    // identity (assistant key, wipe generation, paired phones with their
    // pairing generations; nil when no phone can get a text) and whether
    // it is the latest channel. Nil and false with the switch off.
    nonisolated(unsafe) private static var phone: String?
    nonisolated(unsafe) private static var phoneLatest = false
    static var currentPhone: String? { lock.lock(); defer { lock.unlock() }; return phone }
    static func setPhone(_ identity: String?, latest: Bool) { lock.lock(); phone = identity; phoneLatest = latest; lock.unlock() }

    /// Where a notice opened now is queued for, as the latest-channel rule
    /// chooses (`ambientAddress`): the app chat when it is the latest
    /// channel, or when there is no Telegram destination; otherwise the
    /// Telegram identity exactly as before (always so with no phone).
    static var chosen: String? {
        lock.lock(); defer { lock.unlock() }
        if let phone, phoneLatest || value == nil { return phone }
        return value
    }

    static func identity(token: String?, chat: Int?) -> String? {
        guard let token, !token.isEmpty, let chat, chat > 0 else { return nil }
        let digest = SHA256.hash(data: Data(("briglia-siwc-destination:" + token).utf8)).map { String(format: "%02x", $0) }.joined()
        return String(digest.prefix(24)) + ":" + String(chat)
    }
}

extension ConversationManager {
    // MARK: /subscription on the SIWC route

    /// The SIWC part of `/subscription`. Returns the legacy action to run
    /// when the command is not for Sign in with ChatGPT (nil = handled).
    func handleSIWCSubscription(_ argument: String) async -> String? {
        let words = argument.lowercased().split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        let verb = words.first ?? "status"
        let legacy = words.contains("legacy"), official = words.contains("official")
        let legacyAction = legacy ? verb : argument.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if legacy { return verb }
        let stored = KeychainHelper.loadSnapshot()
        let onRoute = SIWCSurface.route(stored) == "siwc"
        let optedIn = SIWCSurface.optedIn(stored)
        switch verb {
        case "method":
            try? await sendText("ChatGPT sign-in methods:\n• \(SIWCSurface.label): /subscription login official\n• \(SIWCSurface.legacyLabel): /subscription login legacy\nNeither changes anything until you sign in. After choosing Sign in with ChatGPT, don't install an older Briglia: an older version only knows the legacy sign-in and will switch to it if you change ChatGPT settings there.")
            return nil
        case "status" where optedIn || onRoute:
            var lines = SIWCSurface.statusLines(stored: stored, waiting: SIWCFlow.shared.isWaiting)
            let legacyState = (try? SubscriptionAuthStore().read()) ?? nil
            lines.append("\(SIWCSurface.legacyLabel): " + (legacyState?.requiresLogin == true ? "sign in again" : legacyState?.credential == nil ? "signed out" : "signed in"))
            lines.append("Use /subscription login|cancel|logout|use (add legacy for the legacy sign-in), /subscription method.")
            try? await sendText(lines.joined(separator: "\n"))
            return nil
        case "login" where official || optedIn:
            await startSIWCLogin()
            return nil
        case "cancel" where SIWCFlow.shared.isWaiting || official:
            let status = await SIWCFlow.shared.cancel()
            try? await sendText(status.message ?? "ChatGPT sign-in cancelled.")
            return nil
        case "failed" where SIWCFlow.shared.isWaiting:
            let status = await SIWCFlow.shared.cancel(browserFailed: true)
            try? await sendText(status.message ?? SIWCFlow.browserFailedHelp)
            return nil
        case "logout" where official || onRoute:
            guard idleForSIWCCommand(allowBusy: true) else { return nil }
            let r = await SIWCSurface.logout()
            try? await sendText(r.message)
            return nil
        case "use":
            switch await SIWCFlow.shared.activate(origin: "telegram") {
            case .success(let applied):
                try? await sendText(applied ? "Briglia now uses \(SIWCSurface.label)." : "Saved. Briglia is busy with a task, so it switches when the task finishes.")
            case .failure(let why): try? await sendText("Not switched: " + why)
            }
            return nil
        default:
            return legacyAction
        }
    }

    private func idleForSIWCCommand(allowBusy: Bool) -> Bool { allowBusy || (activeRunId == nil && activeProcessingTask == nil) }

    /// Telegram: paste-back link (no hints, previews off). The terminal chat
    /// on this computer: the browser link (the local listener catches it).
    func startSIWCLogin() async {
        guard let address = replyAddress else { return }
        guard !isRestoringMind else { try? await sendText("Wait until the memory operation finishes before signing in."); return }
        let telegram = address.kind == .telegram
        if telegram {
            guard let paired = pairedChatId, paired > 0, address.chatId == String(paired) else {
                try? await sendText("Use the paired private Telegram chat, or briglia menu on the computer."); return
            }
        }
        // The result goes back through the bot this command came from, never
        // through a replacement (Codex D-R3).
        let generation = telegram ? NoticeChannelGenerations.current(.telegram) : nil
        let status = await SIWCFlow.shared.start(mode: telegram ? .paste : .browser, onFinish: { [weak self] final in
            Task { @MainActor in await self?.reportSIWCFinish(final, to: address, generation: generation) }
        })
        guard status.state == "waiting", let url = status.url else {
            try? await sendText(status.message ?? "ChatGPT sign-in could not start."); return
        }
        _ = await SIWCSurface.setOptIn(true, origin: "telegram")
        if telegram, let chat = Int(address.chatId) {
            let text = "Sign in with ChatGPT here: \(url)\n\nAfter you approve, your browser shows a page that can't load. That's expected: copy that page's address and paste it here. \(SIWCFlow.pasteHint) The link expires in 10 minutes.\n\(SIWCFlow.telegramCaveat)\nIf ChatGPT shows an error instead, send /subscription failed."
            do { try await telegramService.sendNoticeNoPreview(chatId: chat, text: text, expectedGeneration: generation ?? 0) } catch {
                // (0.2.80) Only the attempt whose link failed, never one
                // started since.
                if let pending = status.pending { _ = await SIWCFlow.shared.cancelAttempt(pending) }
                try? await sendText("The sign-in link couldn't be sent; nothing was started. Try again.")
            }
        } else {
            try? await sendText("Open this link in a browser on this computer to sign in with ChatGPT:\n\(url)\nIt expires in 10 minutes. /subscription cancel stops it; if ChatGPT shows an error, /subscription failed.")
        }
    }

    func reportSIWCFinish(_ final: SIWCFlow.Status, to address: ChannelAddress, generation: UInt64? = nil) async {
        var text = final.message ?? "ChatGPT sign-in finished."
        if final.firstUse, final.outcome == "signed_in" || final.outcome == "pending" { text += "\n\n" + SIWCFlow.firstUseNotice }
        if final.outcome == "plan_usage_off" { text += "\nTo allow it, send /subscription login official again and accept plan usage." }
        if final.legacyLoginKept, final.outcome == "signed_in" || final.outcome == "pending" {
            let others = SubscriptionSharing.sharingSentence(signOut: true).map { " " + $0 } ?? ""
            text += "\n\nYour legacy ChatGPT login is still saved on this computer. To remove it: /subscription logout legacy." + others
        }
        if final.outcome == "browser_error" || final.outcome == "browser_failed" || final.outcome == "expired" {
            text += "\nTo choose a different sign-in method: /subscription method."
        }
        if let generation, address.kind == .telegram, let chat = Int(address.chatId) {
            do { try await telegramService.sendNoticeNoPreview(chatId: chat, text: text, expectedGeneration: generation) }
            catch { print("[SIWC] sign-in result not sent: the bot changed or the send failed") }
            return
        }
        try? await sendText(text, to: address)
    }

    // MARK: Paste interceptor (§3.4 inbound)

    /// Holds back anything that looks like a sign-in callback BEFORE it can
    /// reach history, memory, the mid-turn queue, logs or the model —
    /// whether or not a sign-in is waiting. Replies with a fixed text and
    /// deletes the pasted message where Telegram allows.
    func interceptSIWCPaste(_ text: String, chatId: Int, messageId: Int) async {
        let taken = await takeSignInPaste(text)
        Task { [telegramService] in try? await telegramService.deleteMessage(chatId: chatId, messageId: messageId) }
        if taken.reportedBySignIn { return }
        try? await telegramService.sendMessageNoPreview(chatId: chatId, text: taken.reply)
    }

    /// The transport-neutral part of the interception: the pasted address is
    /// handed to the sign-in (waiting or not) and never goes further. Returns
    /// the fixed reply for the sender; what is done with it, and with the
    /// pasted message, is the transport's.
    func takeSignInPaste(_ text: String) async -> SignInPasteOutcome {
        // A paste that finished a sign-in with its own result message is
        // reported by that message; anything else gets the reply. (0.2.80)
        // Decided on the attempt this paste acted on, not on the flow's
        // state after the suspension.
        let result = await SIWCFlow.shared.pasteResult(text)
        return SignInPasteOutcome(reply: result.reply, reportedBySignIn: result.reportedByFinish)
    }

    // MARK: Plan-state notices (§5.1, D23) and the invitation (D2)

    func refreshSIWCDestination() {
        let token = KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey)
        SIWCNoticeDestination.set(SIWCNoticeDestination.identity(token: token, chat: pairedChatId))
        refreshSIWCPhoneDestination()
    }

    /// Stage S9b: the app chat's part of the destination (nothing with the
    /// switch off or no phone link: no phone identity).
    func refreshSIWCPhoneDestination() {
        guard let phoneLink else { SIWCNoticeDestination.setPhone(nil, latest: false); return }
        SIWCNoticeDestination.setPhone(phoneLink.noticeIdentity, latest: lastUserChannelAddress?.kind == .phone)
    }

    func startSIWCSurfaces() {
        refreshSIWCDestination()
        SIWCPlanState.destination = { SIWCNoticeDestination.chosen }
        SIWCPlanState.onNotice = { [weak self] in Task { @MainActor in await self?.deliverSIWCNotices() } }
        Task { @MainActor [weak self] in
            await self?.deliverSIWCNotices()
            await self?.sendSIWCInvitationIfDue()
        }
    }

    /// Deliver the notices THIS assistant owns (opener / recovery claimer),
    /// only to the destination they were queued for. At-least-once: marked
    /// delivered after the send.
    func deliverSIWCNotices() async {
        refreshSIWCDestination()
        guard !siwcNoticeDelivery else { return }
        siwcNoticeDelivery = true
        defer { siwcNoticeDelivery = false }
        let store = SIWCStore.resolved()
        // Bound at the start (Codex D-R3): this bot generation, this
        // destination, this paired chat; rechecked after every await and at
        // credential capture by the transport.
        let generation = NoticeChannelGenerations.current(.telegram)
        let destination = SIWCNoticeDestination.current
        // (Stage S9b) The app chat is a destination of its own, bound the
        // same way: its identity and its channel generation, rechecked
        // after every await and at the send itself.
        let phoneGeneration = NoticeChannelGenerations.current(.phone)
        let phoneDestination = SIWCNoticeDestination.currentPhone
        let telegram = telegramAddress.flatMap { address in pairedChatId.map { (address, $0) } }
        guard telegram != nil || phoneDestination != nil else { return }
        func stillBound() -> Bool {
            guard let (_, chat) = telegram else { return false }
            return NoticeChannelGenerations.current(.telegram) == generation && pairedChatId == chat
                && SIWCNoticeDestination.identity(token: KeychainHelper.load(key: KeychainHelper.telegramBotTokenKey), chat: pairedChatId) == destination
        }
        func phoneStillBound() -> Bool {
            NoticeChannelGenerations.current(.phone) == phoneGeneration && phoneLink?.noticeIdentity == phoneDestination
        }
        // (With no phone this asks for Telegram's destination alone, as
        // before; with no Telegram, for the app chat's alone.)
        let destinations = (telegram != nil ? [destination].compactMap { $0 } : []) + [phoneDestination].compactMap { $0 }
        // The store lock (bounded) is never waited for on the main actor.
        let due = await Task.detached { SIWCPlanState.pendingNotices(store, destinations: destinations) }.value
        for notice in due {
            if let phoneDestination, notice.destination == phoneDestination {
                await deliverSIWCNoticeToPhone(notice, store: store, identity: phoneDestination, stillBound: phoneStillBound)
                continue
            }
            guard let (address, chat) = telegram else { continue }
            guard stillBound(), SIWCPlanState.stillDue(store, notice) else { continue }
            var text = notice.text
            var startedFlow: String?
            // The sign-in notice carries its own paste-back link (§5.1 item 4).
            if !notice.recovery, notice.state == .signInRequired, !SIWCFlow.shared.isWaiting {
                let status = await SIWCFlow.shared.start(mode: .paste, onFinish: { [weak self] final in
                    Task { @MainActor in await self?.reportSIWCFinish(final, to: address, generation: generation) }
                })
                if status.state == "waiting", let url = status.url, let pending = status.pending {
                    startedFlow = pending
                    text = SIWCPlanState.signInNotice + " Sign in again: \(url)\nPaste the address your browser ends on here. \(SIWCFlow.pasteHint)\n\(SIWCFlow.telegramCaveat)"
                }
            }
            // Recheck after the await: a newer episode or a replaced bot
            // drops this notice (and the sign-in it opened).
            guard stillBound(), SIWCPlanState.stillDue(store, notice) else {
                // (0.2.80) Only the attempt this notice opened.
                if let pending = startedFlow { _ = await SIWCFlow.shared.cancelAttempt(pending) }
                continue
            }
            do {
                try await telegramService.sendNoticeNoPreview(chatId: chat, text: text, expectedGeneration: generation)
                _ = await Task.detached { SIWCPlanState.markDelivered(store, notice) }.value
            } catch {
                if let pending = startedFlow { _ = await SIWCFlow.shared.cancelAttempt(pending) }
                print("[SIWC] plan notice not delivered now; it stays queued unless the bot changed")
            }
        }
    }

    func sendSIWCInvitationIfDue() async {
        let stored = KeychainHelper.loadSnapshot()
        // (Stage S9b) To the app chat when the rule chooses it (it is the
        // latest channel, or there is no Telegram), bound to its identity.
        refreshSIWCDestination()
        if let invite = SIWCSurface.invitation(stored), stored[SIWCSurface.invitedKey] != "1",
           let phone = SIWCNoticeDestination.currentPhone, SIWCNoticeDestination.chosen == phone {
            _ = invite
            let text = PhoneSignInText.invitation(PhoneSignInText.language())
            // Marked only once the invitation is in the outgoing log's file;
            // otherwise the next pass tries again (Codex S9b round 1, C3).
            if phoneLink?.sendBoundNotice(text, identity: phone) == .written { await SIWCSurface.markInvited(origin: "phone") }
            return
        }
        guard let invite = SIWCSurface.invitation(stored), stored[SIWCSurface.invitedKey] != "1",
              let chat = pairedChatId, chat > 0 else { return }
        do {
            try await telegramService.sendMessage(chatId: chat, text: invite + " — send /subscription login to switch to \(SIWCSurface.label). Your current ChatGPT sign-in keeps working until you do.")
            await SIWCSurface.markInvited(origin: "telegram")
        } catch {}
    }

    // MARK: The app chat (experimental phone channel, stage S9b)

    /// One plan-state notice for the app chat, only while the app chat is
    /// still the destination it was queued for. A sign-in notice does not
    /// open a sign-in here (on Telegram it carries a paste-back link): the
    /// app starts its own from Settings. Marked delivered only once it is
    /// in the outgoing log's file (`.written`); one that is not stays
    /// queued, owned by this pass alone (the phone link keeps no copy of
    /// it), and is tried again at the next pass or dropped then if the app
    /// chat's identity changed (Codex S9b round 1, C3).
    func deliverSIWCNoticeToPhone(_ notice: SIWCPlanState.PendingNotice, store: SIWCStore, identity: String,
                                  stillBound: () -> Bool) async {
        guard stillBound(), SIWCPlanState.stillDue(store, notice) else { return }
        // The app's own words (English or Italian), never a command.
        let text = PhoneSignInText.plan(notice, PhoneSignInText.language())
        guard let phoneLink, phoneLink.sendBoundNotice(text, identity: identity) == .written else {
            print("[SIWC] plan notice for the app not delivered now; it stays queued unless the app chat changed")
            return
        }
        _ = await Task.detached { SIWCPlanState.markDelivered(store, notice) }.value
    }

    /// The end of a sign-in a phone started, when no `siwc finish` of a
    /// phone ended it (it expired, was cancelled elsewhere, or a paste on
    /// another channel ended it): to the app chat it was started from, and
    /// only while the app chat is still that.
    func reportPhoneSignInFinish(_ final: SIWCFlow.Status, identity: String?) async {
        guard let identity, let phoneLink else { return }
        // The app's own words for the outcome (the flow's messages name
        // Telegram and terminal commands), never a command.
        let text = PhoneSignInText.end(final, PhoneSignInText.language())
        // (No mark depends on it: kept in memory as a chat text is.)
        _ = phoneLink.sendBoundNotice(text, identity: identity, durable: false)
    }
}
