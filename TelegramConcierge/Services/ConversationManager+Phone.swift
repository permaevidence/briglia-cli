import BrigliaLink
import Foundation
import NIOPosix

// MARK: - The phone channel inside the assistant (experimental, stage S5a)
//
// Everything here is behind `BRIGLIA_EXPERIMENTAL_PHONE=1`. With the switch
// off no phone link exists: nothing below reads a file of the phone link,
// writes one, dials a relay or registers a channel, whatever an earlier
// experiment left on disk. One rule works without the link: a message a
// phone sent (read from the message itself) does not leave the stores
// while there is no link to ask about its receipt (`phoneNoAuthorityRefusal`).
//
// What this stage does not do (later stages): the latest-channel rule (the
// phone never becomes `lastUserChannelAddress` here, so the app receives
// only replies to what was typed in it), pairing surfaces, the lifecycle
// commands, typed requests, files and voice.

extension ConversationManager: PhoneLinkCarriers {
    /// Selftests only: how the next phone link created in this process is
    /// configured (loopback endpoints, short timings).
    nonisolated(unsafe) static var phoneLinkConfigurationForTesting: PhoneLinkService.Configuration?
    nonisolated(unsafe) static var phoneLinkClockForTesting: PhoneLinkClock?

    /// At launch: with the switch on and a phone key in the secret store
    /// (or a secret store that cannot be read: "no key" is then not
    /// known), the phone link is created and recovered from its files.
    /// With no key nothing is created: nothing was ever paired here.
    func startPhoneLinkIfPaired() {
        guard PhoneExperiment.isEnabled() else { return }
        if case .absent = PhoneLinkKeyStore.secretStore.load() { return }
        ensurePhoneLink()
    }

    /// The phone link, created on first use (lazy start): at launch when a
    /// key exists, otherwise when a pairing is first asked for (stage S6's
    /// commands; the selftest). Nil with the switch off.
    @discardableResult
    func ensurePhoneLink() -> PhoneLinkService? {
        guard PhoneExperiment.isEnabled() else { return nil }
        if let phoneLink { return phoneLink }
        let service = PhoneLinkService(
            disk: PhoneLinkDisk(directory: appFolder), keys: .secretStore,
            loop: MultiThreadedEventLoopGroup.singleton.any(),
            clock: Self.phoneLinkClockForTesting ?? PhoneLinkClock(),
            configuration: Self.phoneLinkConfigurationForTesting ?? PhoneLinkService.Configuration(),
            carriers: self)
        phoneLink = service
        channels[.phone] = service
        service.start()
        return service
    }

    /// Ends the phone link of this process (a selftest's "the process
    /// ends"; stage S7's lifecycle later).
    func stopPhoneLink() async {
        guard let service = phoneLink else { return }
        phoneLink = nil
        channels.removeValue(forKey: .phone)
        await service.stop()
    }

    // MARK: The inbound core, for the phone

    /// The phone's transport callbacks do nothing: what Telegram does at
    /// those points (the durability flag, the notices, the 👀) the phone
    /// gets as the outcome in its acknowledgement.
    private var phoneInboundTransport: InboundTransport {
        InboundTransport(
            notDurablyAccepted: {},
            heldUntilHistoryLoads: { _ in },
            refusedHeldQueueUnreadable: {},
            queuedForRunningTurn: { _ in })
    }

    /// A phone's text enters the shared inbound core as an ordinary user
    /// message: its id is the item's carrier id (the same on every
    /// resend), its origin the app chat, and nothing starts before it is
    /// saved. It is never a command: `handleControlCommandIfNeeded` is not
    /// on this path.
    ///
    /// This path does not pass through the poll loop, which is what holds
    /// Telegram off while the assistant's memory is being replaced
    /// (`/deleteuserdata`, a Mind import, a settings change of the browser
    /// menu) or an update has paused admission; like the app composer it
    /// has those two guards of its own. A text that arrives then is not
    /// stored and starts nothing: the outcome is "not known" (the stores
    /// are being swapped), the phone is answered `unresolved`, and its
    /// resend is a lookup.
    func savePhoneCarrier(id: String, text: String) async -> CarrierOutcome {
        guard let carrier = UUID(uuidString: id) else { return .saved(.refused(code: "carrier")) }
        guard !admissionPaused, !isRestoringMind else { return .uncertain }
        // (Custody of what an earlier process queued is looked at where the
        // queue file is written: the busy branch of `acceptInbound`, for
        // every item under the carrier rule, and `persistPendingMidTurnQueue`.
        // A text that would have replaced it comes back `saveUncertain`.)
        let message = Message(id: carrier, role: .user, content: text, originChannel: PhoneLinkService.address)
        switch await acceptInbound(InboundItem(message: message, requireSavedCarrier: true), via: phoneInboundTransport) {
        case .startedTurn(saved: true):
            return .saved(.message)
        case .queuedForRunningTurn(saved: true):
            return .saved(.queued)
        case .heldUntilHistoryLoads:
            return .saved(.held)
        case .alreadyStored:
            // A store already holds it (a copy a restart loaded, or an
            // earlier acceptance whose outcome never reached the link).
            if pendingMidTurnMessages.contains(where: { $0.id == carrier }) {
                return .saved(historyLoadFailure != nil ? .held : .queued)
            }
            return .saved(.message)
        case .notSaved, .refused:
            return .notSaved
        case .saveUncertain:
            return .uncertain
        case .startedTurn(saved: false), .queuedForRunningTurn(saved: false):
            // Not reachable under the carrier rule; never reported as saved.
            return .uncertain
        }
    }

    /// Whether a carrier is in the stores (plan §4.7 item 11).
    ///
    /// Found: it is in memory in a store the next write keeps (the queue,
    /// or history that loaded). Absent: it is in no store in memory, and
    /// the history file and the queue file were both read and neither
    /// holds it. Anything else is not known: a store that cannot be read,
    /// and a copy that only a file holds while memory does not (the item
    /// an uncertain save took back out: the next write from memory drops
    /// it, a restart loads it). One exception: until this process has
    /// written or recovered the queue file, that file is ahead of memory,
    /// and a carrier in it counts as found.
    ///
    /// While the stores are being replaced nothing is inferred from them.
    func lookupPhoneCarrier(id: String) -> LookupResult {
        guard let carrier = UUID(uuidString: id) else { return .absent }
        guard !isRestoringMind else { return .unreadable }
        if pendingMidTurnMessages.contains(where: { $0.id == carrier }) {
            return .found(historyLoadFailure != nil ? .held : .queued)
        }
        guard historyLoadFailure == nil else { return .unreadable }
        if messages.contains(where: { $0.id == carrier }) { return .found(.message) }
        guard heldQueueFileProblem == nil,
              let history = Self.storedMessageIds(at: conversationFileURL),
              let queue = Self.storedMessageIds(at: pendingMidTurnFileURL) else { return .unreadable }
        if queue.contains(carrier) { return midTurnQueueFileLeadsMemory ? .found(.queued) : .unreadable }
        if history.contains(carrier) { return .unreadable }
        return .absent
    }

    func isPhoneSignInAddress(_ text: String) -> Bool {
        CallbackPaste.looksLikeCallback(text)
    }

    func takePhoneSignIn(_ text: String) async -> String? {
        let taken = await takeSignInPaste(text)
        return taken.reportedBySignIn ? nil : taken.reply
    }

    // MARK: The removal gate

    // MARK: Custody of the queue file

    /// A message a phone sent: a user message whose origin is the app
    /// chat. Read from the message alone.
    static func isPhoneCarrier(_ message: Message) -> Bool {
        message.role == .user && message.originChannel?.kind == .phone
    }

    static func holdsPhoneCarrier(_ batch: [Message]) -> Bool {
        batch.contains(where: isPhoneCarrier)
    }

    /// Whether a write of the queue from memory keeps what the queue file
    /// holds of other processes' or other passes' work. The file is ahead
    /// of memory in two situations, and only in these:
    ///
    /// - this process has not yet written or recovered it: what it holds
    ///   was queued by an earlier process, and the startup pass has not
    ///   taken it. In custody when every message in the file is in the
    ///   queue in memory or committed in history (false for a file that
    ///   cannot be read);
    /// - the startup pass took it and its history save failed: the pass
    ///   kept the file as the only durable copy of those messages
    ///   (`queueIdsKeptByFailedStartupSave`). In custody when each of them
    ///   is in the queue in memory, or committed in history by now, or no
    ///   longer in the file (a wipe, or a write of another channel as in
    ///   the shipped assistant, took the file since).
    ///
    /// (A copy that this process's own failed write left in the file, and
    /// took back out of memory, is neither: the next write drops it, as
    /// the carrier rule says.)
    func queueFileIsInCustody() -> Bool {
        let queued = Set(pendingMidTurnMessages.map(\.id))
        if midTurnQueueFileLeadsMemory {
            guard let onDisk = Self.storedMessageIds(at: pendingMidTurnFileURL) else { return false }
            return onDisk.allSatisfy { queued.contains($0) || lastSavedMessageIDs.contains($0) }
        }
        if queueIdsKeptByFailedStartupSave.isEmpty { return true }
        guard let onDisk = Self.storedMessageIds(at: pendingMidTurnFileURL) else { return false }
        return queueIdsKeptByFailedStartupSave.allSatisfy { !onDisk.contains($0) || queued.contains($0) || lastSavedMessageIDs.contains($0) }
    }

    /// The same question for the phone's messages only, asked by
    /// `persistPendingMidTurnQueue` before this process has written or
    /// recovered the queue file: whether every message of a phone that the
    /// file holds is in the queue in memory or committed in history. It
    /// reads the manager's own queue file and nothing of the phone link,
    /// with the switch on or off; a file with no message of a phone (every
    /// Telegram-only install) is always in custody. A file that cannot be
    /// read is not this guard's matter: one that could not be read at
    /// launch is refused by the backstop of `persistPendingMidTurnQueue`,
    /// and one that became unreadable since is treated as in the shipped
    /// assistant (the phone's own queue write is refused for it by
    /// `queueFileIsInCustody`).
    func earlierQueuePhoneCarriersAreInCustody() -> Bool {
        guard case .readable(let onDisk) = readHeldQueueFile() else { return true }
        let queued = Set(pendingMidTurnMessages.map(\.id))
        return onDisk.allSatisfy { !Self.isPhoneCarrier($0) || queued.contains($0.id) || lastSavedMessageIDs.contains($0.id) }
    }

    // MARK: The removal gate

    /// The phone link when its receipts can be asked about: it exists and
    /// has a phone key. Nil with the switch off, with nothing ever paired,
    /// and when the key is gone.
    private var phoneReceiptAuthority: PhoneLinkService? {
        guard let phoneLink, phoneLink.hasReceipts else { return nil }
        return phoneLink
    }

    /// What a removal is told when messages of a phone are loaded and
    /// there is no phone link to ask about their receipts.
    ///
    /// PROVISIONAL DEFAULT pending the owner's confirmation (Codex S5a
    /// round 1, question 3): without the receipts it cannot be known
    /// whether the phone still holds such a message unconfirmed and will
    /// send it again; if the message had left the stores by then, the
    /// text would be taken a second time (a turn, with its tools). So the
    /// messages a phone sent stay where they are. The way out today is to
    /// run the phone link again (the switch on, the key present); a reset
    /// command comes with stages S6/S7.
    static let phoneNoAuthorityRefusal =
        "messages from the phone app are in this conversation and the phone link is not running (the experimental switch is off, or there is no phone key); they stay until it runs again"

    /// Whether a message of a phone is loaded: in history, in the queue in
    /// memory, or in a queue file that this process has not yet written or
    /// recovered. Memory and the manager's own queue file only.
    private func holdsLoadedPhoneCarrier() -> Bool {
        if Self.holdsPhoneCarrier(messages) || Self.holdsPhoneCarrier(pendingMidTurnMessages) { return true }
        guard midTurnQueueFileLeadsMemory, case .readable(let onDisk) = readHeldQueueFile() else { return false }
        return Self.holdsPhoneCarrier(onDisk)
    }

    /// Asked before history is replaced whole (a wipe, a Mind import): nil
    /// when it may go on. A replacement takes every store with it, also a
    /// copy that only a file holds (the item of an uncertain save, which
    /// is in no store in memory): so with a phone link it waits for every
    /// receipt to be settled, whatever memory holds. With no phone link to
    /// ask (see `phoneNoAuthorityRefusal`) it refuses while a message of a
    /// phone is loaded, the queue included; a conversation with none is
    /// answered nil.
    func phoneReplacementRefusal() -> String? {
        guard let link = phoneReceiptAuthority else {
            return holdsLoadedPhoneCarrier() ? Self.phoneNoAuthorityRefusal : nil
        }
        switch link.removalGate() {
        case .clear:
            return nil
        case .blocked:
            return "a message from the phone app has not been confirmed to it yet"
        case .unknown:
            return "the phone link's files are not known right now"
        }
    }

    /// Asked wherever messages leave the stores one by one (archiving,
    /// pruning, the tool loop, background pruning): nil when the removal
    /// may go on, otherwise why it must not happen now.
    ///
    /// A carrier is a user message whose origin is the app chat. With no
    /// carrier among what would leave the answer is nil and nothing is
    /// asked or read (every Telegram-only conversation). With one and no
    /// phone link to ask, it stays (see `phoneNoAuthorityRefusal`).
    func phoneCarrierRemovalRefusal(of removed: [Message]) -> String? {
        let carriers = removed.filter(Self.isPhoneCarrier)
        guard !carriers.isEmpty else { return nil }
        guard let phoneLink = phoneReceiptAuthority else { return Self.phoneNoAuthorityRefusal }
        switch phoneLink.removalGate() {
        case .clear:
            return nil
        case .blocked(let ids):
            let held = Set(ids)
            guard carriers.contains(where: { held.contains($0.id.uuidString) }) else { return nil }
            return "a message from the phone app has not been confirmed to it yet and stays in history until it is"
        case .unknown:
            return "the phone link's files are not known right now; messages from the phone app stay in history until they are"
        }
    }
}
