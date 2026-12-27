import BrigliaLink
import Foundation

// MARK: - The phone channel across the assistant's lifecycle (experimental, stage S7: plan §11.5)
//
// Everything here is behind `BRIGLIA_EXPERIMENTAL_PHONE=1`, with one
// exception that the plan names: `/deleteuserdata` clears what a phone link
// left on disk also with the switch off (file work only: no link object,
// no relay, no task, and the secret store is not read for it).
//
// What is here: the four exits that replace the process (`/restart`, the
// standalone `/upgrade`, the coordinated upgrade's coordinator and its
// followers), the wipe, the Mind import's mark, a reply whose question a
// reset has released, the channel a restart was asked on, and the lines of
// `/status` and `doctor`.

extension ConversationManager {
    // MARK: The exits

    /// Called by every path that ends in `execv`, immediately before it.
    /// With no phone link (the switch off, or nothing ever paired) it does
    /// nothing at all. With one: what the host kept is written if it can
    /// be, one relay's acceptance is awaited for what is on its way (3 s
    /// at most), the link is stopped and its connections closed, and any
    /// internet socket that is still open is marked close-on-exec (a TLS
    /// close can outlast the time there is; NIO's sockets are not
    /// close-on-exec, and before this stage every restart left the relay
    /// connections open in the next image).
    func settlePhoneLinkBeforeExec() async {
        await settlePhoneLinkBeforeExecBody()
        await HostReexecSeam.pauseBeforeExec()   // development builds only
        // Host contract: after an accepted quit no exec follows; the
        // graceful shutdown that quit started is the only way out.
        // An accepted quit owns the exit even if a signal arrived too.
        // A signal on its own has no host exit plan.
        await HostQuit.parkIfClosing(signalExit: upgradeShutdown.exiting && !HostQuit.shared.accepted)
    }

    private func settlePhoneLinkBeforeExecBody() async {
        // Stage S8 (Codex round 1, R1): a phone's command that ends in the
        // exec (`/restart`, `/upgrade` alone or coordinated) hands its
        // captured result over first, so it is in the requesting phone's
        // outgoing log before the drain below publishes it. Every exec path
        // calls this hook on the line before the exec (XL11); the terminal's
        // and the app socket's captures are not touched here.
        if Self.phoneCommandChannel != nil { Self.commandCapture?.deliverBeforeExit() }
        if let hook = Self.phoneBeforeExecDrainForTesting { await hook() }
        guard let service = phoneLink else { return }
        await service.settleBeforeExit(drainSeconds: Self.phoneExitDrainSecondsForTesting ?? 3)
        phoneExitsSettled += 1
        phoneSocketsMarkedAtExit += PhoneLinkService.markInternetSocketsCloseOnExec()
        // (Selftests only: what the exec would find; the hook ends the
        // process itself, as the restart intercept does.)
        if let hook = Self.phoneExecObservedForTesting { await hook() }
    }

    /// Selftests only: runs after the result was handed over and before the
    /// drain (what is durable at that moment).
    nonisolated(unsafe) static var phoneBeforeExecDrainForTesting: (@MainActor () async -> Void)?
    /// Selftests only: runs after the drain, in place of what follows it.
    nonisolated(unsafe) static var phoneExecObservedForTesting: (@MainActor () async -> Void)?

    /// Selftests only: the bound of the relay drain before an exec.
    nonisolated(unsafe) static var phoneExitDrainSecondsForTesting: Double?

    /// The channel a `/restart` or an `/upgrade` was asked on, to be
    /// carried across the exec next to the restart record (plan §3.4).
    /// Only with a phone link: without one the latest channel is Telegram
    /// or nothing, the record is written as it always was, and "back
    /// online" goes where it always went. The terminal and the app window
    /// are not carried (their answer is the line the new process prints).
    var restartCommandChannel: ChannelAddress? {
        guard phoneLink != nil else { return nil }
        // Stage S8: a phone's command (its capture names the app chat).
        if let phone = Self.phoneCommandChannel { return phone }
        guard let address = replyAddress, address.kind == .telegram || address.kind == .phone else { return nil }
        return address
    }

    /// Stage S8: the app chat, while a phone's captured command is handled
    /// (the terminal's and the app socket's captures name nothing).
    static var phoneCommandChannel: ChannelAddress? {
        guard let capture = commandCapture, capture.isOpen, let address = capture.followUpAddress, address.kind == .phone else { return nil }
        return address
    }

    /// The same for a command whose channel was read when it was given
    /// (the coordinated upgrade keeps it while the others pause).
    func restartChannel(carrying address: ChannelAddress?) -> ChannelAddress? {
        guard phoneLink != nil else { return nil }
        // Stage S8: a phone's `/upgrade` read the capture's address (the app
        // window's) when it was given; its capture names the app chat.
        if address?.kind == .app, let phone = Self.phoneCommandChannel { return phone }
        guard let address, address.kind == .telegram || address.kind == .phone else { return nil }
        return address
    }

    /// Where "restarted and back online" and "update installed" go after
    /// the start (plan §3.4: the channel that gave the command; if it came
    /// from the terminal or was automatic, the latest channel). A carried
    /// channel is used only if it still stands: Telegram, if it is still
    /// the paired chat; the app chat, if a phone can get the text now.
    /// Otherwise, and whenever there is no phone link, the destination
    /// these notices had before.
    func restartNoticeAddress(carried: ChannelAddress?) -> ChannelAddress? {
        guard phoneLink != nil, let carried else { return formerlyTelegramNoticeAddress }
        switch carried.kind {
        case .telegram where carried == telegramAddress:
            return carried
        case .phone where carried == PhoneLinkService.address && phoneReach == .paired:
            return carried
        default:
            return formerlyTelegramNoticeAddress
        }
    }

    // MARK: The wipe (`/deleteuserdata`)

    /// Asked first, before anything is cancelled: nil when the phone link
    /// does not stand in the way of a wipe.
    ///
    /// Since this stage the wipe raises the link's wipe generation, so it
    /// no longer waits for every receipt to be settled (stage S5a did):
    /// what a phone sends again under the old generation is refused as
    /// stale and cannot be taken a second time. What still refuses is a
    /// link whose files are not known: the generation cannot be raised
    /// then, and unreadable state is never treated as empty.
    func phoneWipeRefusal() -> String? {
        guard let link = phoneLink else { return nil }
        return link.canWipeNow ? nil : Self.phoneWipeFilesWords
    }

    static let phoneWipeFilesWords =
        "the phone link's files cannot be read right now, so the phones could not be told. Try again in a moment; if it stays like this, reset the phone link (briglia phone reset) and delete again"

    /// With the restore gate up (a phone's text is answered `unresolved`
    /// and not stored, a pairing does not complete): waits for a text that
    /// was already inside the assistant, bounded. Nil when the phone link
    /// is quiet, else why the wipe must not go on.
    func phoneLinkQuietForReplacement(timeoutSeconds: Double) async -> String? {
        guard let link = phoneLink else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while !link.isQuietForReplacement, ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return link.isQuietForReplacement ? nil : "a message from the phone app is still being taken in"
    }

    /// What the wipe's commit point is told.
    enum PhoneWipeCommit: Equatable {
        /// The generation is raised (or there was nothing to raise). `note`:
        /// something the owner should read among the wipe's results.
        case done(note: String?)
        /// Nothing of the phone link was changed: the wipe aborts.
        case refused(String)
        /// The save reported a failure and could not be read back: the
        /// wipe aborts, and says that the phones may be told all the same.
        case notKnown(String, retry: Bool = true)
    }

    /// The phone link's part of the wipe: the wipe generation is raised,
    /// durably, **before anything is deleted**, as the last point at which
    /// the wipe can still abort (plan §11.5). With a phone link: by the
    /// link, which also tells the phones. With none (the switch off, or no
    /// phone key at launch): by file work only, if phone files are there.
    func commitPhoneWipe() -> PhoneWipeCommit {
        if let hook = Self.phoneWipeCommitForTesting { hook() }
        guard let link = phoneLink else {
            let disk = Self.phoneFileWipeDiskForTesting?(appFolder) ?? PhoneLinkDisk(directory: appFolder)
            switch PhoneLinkService.wipeFiles(disk: disk, now: (Self.phoneLinkClockForTesting ?? PhoneLinkClock()).now()) {
            case .nothing, .taken(clean: true):
                return .done(note: nil)
            case .taken(clean: false):
                return .done(note: "phone link: the outgoing log could not be cleared now; it is cleared when the phone link next starts")
            case .unreadable(let file):
                return .refused("a file of the phone app (\(file)) cannot be read, so the phones could not be told to erase their chats. Reset the phone link (briglia phone reset, which needs the phone app switched on: briglia menu → Phone app, or briglia phone on, then /restart) and delete again")
            case .failed:
                return .refused("the phone app's files could not be saved")
            case .notKnown:
                return .notKnown(Self.phoneWipeNotKnownWords)
            }
        }
        switch link.wipeForUserData() {
        case .taken:
            print("[ConversationManager] Phone app: the wipe generation was raised; the phones erase their chats when they are next online.")
            return .done(note: nil)
        case .refused(.link(.busy)), .refused(.busy):
            return .refused("a message from the phone app is still being taken in")
        case .refused(.filesNotKnown), .refused(.stopped):
            return .refused(Self.phoneWipeFilesWords)
        case .refused(.storage):
            return .refused("the phone link could not save to disk")
        case .refused:
            return .refused("the phone link refused")
        case .unknown:
            return .notKnown(Self.phoneWipeNotKnownWords)
        }
    }

    /// What the wipe says when the phone link's part may or may not be on
    /// disk: with a phone link and with none (the switch off), the same
    /// words. The wipe aborts before anything else is deleted and asks to
    /// be run again.
    static let phoneWipeNotKnownWords = "the phone link could not confirm that its part was saved (the disk reported a failure). The phones may be told to erase their chats all the same"

    /// Selftests only: runs at the wipe's commit point, before the phone
    /// link is asked (a crash there, a phone that pairs there).
    nonisolated(unsafe) static var phoneWipeCommitForTesting: (@MainActor () -> Void)?

    /// Selftests only: the disk the wipe with no phone link works on (a
    /// disk with a fault injected, S7 correction round 2). nil in
    /// production: a new disk over the data folder.
    nonisolated(unsafe) static var phoneFileWipeDiskForTesting: ((URL) -> PhoneLinkDisk)?

    // MARK: Mind import

    /// After a Mind import replaced the conversation: the messages of
    /// phones that came with the archive are another install's (or this
    /// install's from before, whose receipts were all settled when the
    /// import was let in). None of them can be sent again by a phone of
    /// this link as a new text, so the rule that keeps a phone's message
    /// in the stores while there is no phone link to ask
    /// (`phoneNoAuthorityRefusal`) must not hold them: on an install that
    /// never had a phone they would stay for ever. The mark that a reset
    /// writes is moved past them. With no such message in the imported
    /// conversation nothing is read or written.
    func releaseImportedPhoneCarriers() {
        guard let newest = (messages + pendingMidTurnMessages).filter(Self.isPhoneCarrier).map(\.timestamp).max() else { return }
        let mark = max(Date(), newest)
        if let current = phoneCarriersReleasedThrough, current >= mark { return }
        Prefs.store.set(mark.timeIntervalSince1970, forKey: Self.phoneCarriersReleasedKey)
    }

    // MARK: A reply whose question a reset released (plan §29 row 30)

    /// Whether a reply must not go to the app chat because its question
    /// is a message of a phone that a reset of the phone link has released
    /// (`isProtectedPhoneCarrier`): the reset removed every pairing and
    /// the key, so the phones that are paired now are another audience,
    /// and a phone gets nothing from before its pairing. The reply is in
    /// history. Decided from the question and the durable mark when the
    /// reply is made: it also holds for a message that waited in the queue
    /// across the reset, and across a restart. False for every question
    /// that is not a phone's (nothing is read then).
    func phoneReplyIsReleased(question: Message?) -> Bool {
        guard let question, Self.isPhoneCarrier(question) else { return false }
        return !isProtectedPhoneCarrier(question)
    }

    /// A reply that was not sent to the app chat for that reason: counted,
    /// and said once per reply where the owner of the computer can read it
    /// (the terminal, the service's log). No channel is told: the reset was
    /// made on this computer, and the reply is in the conversation.
    func notePhoneReplyNotSent() {
        phoneRepliesNotSent += 1
        print("[ConversationManager] Phone app: a reply was not sent to the app chat, because the phone link was reset after its question was asked. It is in the conversation.")
    }

    /// Whether a reply of a turn for the app chat (a mid-turn answer, the
    /// final reply, the error reply) must not be sent: a message of a
    /// phone that the turn answers was released by a reset. Those are the
    /// message that started the turn and every phone's message that
    /// joined it while it ran (`turnPhoneQuestions`), whatever started
    /// the turn (a reminder or a finished job too) and in whatever order
    /// they came: one released message is enough, because the reply may
    /// be for it, and the phones paired now are another audience. A
    /// message stored after the reset is never released
    /// (`savePhoneCarrierReportingFirst` stamps it later than the mark),
    /// so this holds back only replies of turns that contain a message of
    /// before the reset. False, with nothing read, for a turn with no
    /// phone's message. (S7 correction round 2: Codex R1, and the final
    /// and error replies, which looked only at the message that started
    /// the turn.)
    func phoneTurnReplyIsReleased(run: UUID, trigger: Message?) -> Bool {
        if phoneReplyIsReleased(question: trigger) { return true }
        guard let released = phoneCarriersReleasedThrough else { return false }
        // (Round 3: a turn that took over a marker that could not be read
        // may answer a message of before the reset.)
        if turnPhoneQuestionsUnknown.contains(run) { return true }
        return (turnPhoneQuestions[run] ?? []).contains { $0.sentAt <= released }
    }

    // MARK: The turn's record (S7 correction round 4: Codex R5, R6, R7)

    /// The phone messages a turn answers, as one value: the record kept in
    /// the active-turn marker, and its in-memory copy (`turnPhoneQuestions`).
    struct TurnRecord: Equatable {
        var questions: [PhoneQuestionRef] = []
        var unknown = false
        var isEmpty: Bool { questions.isEmpty && !unknown }

        /// Whether everything in `self` is in `other` (what a failed write
        /// would leave on disk).
        func isCovered(by other: TurnRecord) -> Bool {
            let ids = Set(other.questions.map(\.id))
            return questions.allSatisfy { ids.contains($0.id) } && (!unknown || other.unknown)
        }
    }

    /// What `commitTurnRecord` did.
    enum TurnRecordCommit: Equatable {
        /// The marker on disk is the turn's record now.
        case written(TurnRecord)
        /// Nothing had to be written (a turn of a kind with no marker that
        /// answers no phone question): as shipped.
        case notNeeded(TurnRecord)
        /// The write failed, but everything the record holds was already on
        /// disk (a turn of Telegram, the terminal or a reminder, which adds
        /// no phone question): the work may be taken, as shipped.
        case covered(TurnRecord)
        /// The write failed and the record holds a phone question (or "not
        /// known") that is not on disk: nothing may be taken.
        case refused

        var record: TurnRecord? {
            switch self {
            case .written(let r), .notNeeded(let r), .covered(let r): return r
            case .refused: return nil
            }
        }
        /// The marker on disk is this turn's (or none was needed).
        var markerOnDisk: Bool {
            switch self {
            case .written, .notNeeded: return true
            case .covered, .refused: return false
            }
        }
    }

    /// THE choke point of the invariant (S7 correction round 4): before any
    /// work counts as taken (a message saved to history, removed from the
    /// queue, a job's or a reminder's wake consumed), the turn that takes it
    /// has a durable record of every phone question it answers, its trigger
    /// included. Every turn start, every takeover, every mid-turn join and
    /// the stall's re-mark go through here. The marker's content has two
    /// writers, this and `keepMarkerAsCarriedOrClear` (a record no turn
    /// resumes), both through the one encoder `turnMarker`.
    ///
    /// The record is: what the marker on disk carries (`carriedRecordOnDisk`:
    /// a turn that starts while it is there takes that work over, the old
    /// trigger included; read from disk, never from a copy in memory), plus
    /// `current` (the running turn's record, for a join and the re-mark),
    /// plus the phone messages among `trigger` and `taking`.
    ///
    /// `trigger` nil: no turn starts on the work (the startup queue taken
    /// while the /stop marker cannot be read), and the record is kept for
    /// the next turn to carry (`carryOnly`).
    ///
    /// A marker is written when the trigger's kind is resumable (as
    /// shipped: user text and reminder/watcher fires) or the record is not
    /// empty; a marker of another kind, or with no trigger, is `carryOnly`.
    /// A record with no phone question writes the marker as shipped.
    func commitTurnRecord(trigger: Message?, taking work: [Message] = [], current: TurnRecord? = nil,
                          keepingStart: Bool = false) -> TurnRecordCommit {
        let disk = readActiveTurnMarkerState()
        let carried = carriedRecordOnDisk(disk)
        var record = carried
        if let current {
            record.questions = Self.mergedPhoneQuestions(record.questions, current.questions)
            record.unknown = record.unknown || current.unknown
        }
        record.questions = Self.mergedPhoneQuestions(record.questions, Self.turnMembers(trigger: trigger, work: work))
        let resumable = trigger.map { $0.kind == .userText || $0.kind == .reminderFired } ?? false
        let includesSubmission = trigger?.submission != nil || work.contains { $0.submission != nil }
        guard resumable || !record.isEmpty || includesSubmission else { return .notNeeded(record) }
        // (`keepingStart`: a rewrite of the same turn's marker keeps the time
        // the turn started, which a /stop of an unreadable marker compares
        // with.)
        var startedAt = Date()
        var triggerId = trigger?.id ?? UUID()
        if case .readable(let current) = disk {
            if keepingStart, current.triggerMessageId == trigger?.id { startedAt = current.startedAt }
            // (No trigger: the record keeps the trigger and start of the
            // marker it replaces, which a /stop's coverage compares with.)
            if trigger == nil { triggerId = current.triggerMessageId; startedAt = current.startedAt }
        }
        let marker = Self.turnMarker(triggerId: triggerId, startedAt: startedAt, record: record, carryOnly: !resumable)
        if persistActiveTurnMarker(marker) { return .written(record) }
        // Coverage proves only that the phone questions survived. It
        // cannot prove that the trigger of this submission reached disk.
        if includesSubmission { return .refused }
        return record.isCovered(by: carried) ? .covered(record) : .refused
    }

    /// The one encoding of a record into a marker (S7 correction round 5:
    /// shared by `commitTurnRecord` and `keepMarkerAsCarriedOrClear`, the two
    /// writers of the marker's content). A record with no phone question and
    /// no "not known", not carry-only, is the marker as shipped.
    static func turnMarker(triggerId: UUID, startedAt: Date, record: TurnRecord, carryOnly: Bool) -> ActiveTurnMarker {
        var marker = ActiveTurnMarker(triggerMessageId: triggerId, startedAt: startedAt)
        if !record.questions.isEmpty { marker.phoneQuestions = record.questions }
        if record.unknown { marker.phoneQuestionsUnknown = true }
        if carryOnly { marker.carryOnly = true }
        return marker
    }

    /// What the marker on disk carries for a turn that starts while it is
    /// there: its phone questions, its trigger when that is a phone's message
    /// (looked up in history and the queue: markers written before this
    /// round did not list it), and "not known" for a file that cannot be
    /// read or a trigger of a list-less marker that cannot be found, when the
    /// install has phone evidence (`hasPhoneEvidence`), whatever the switch.
    /// An install that never had a phone reads nothing more than shipped.
    func carriedRecordOnDisk(_ state: TurnMarkerState) -> TurnRecord {
        switch state {
        case .absent:
            return TurnRecord()
        case .unreadable:
            return TurnRecord(questions: [], unknown: hasPhoneEvidence)
        case .readable(let marker):
            var record = TurnRecord(questions: marker.phoneQuestions ?? [], unknown: marker.phoneQuestionsUnknown == true)
            if let trigger = (messages + pendingMidTurnMessages).last(where: { $0.id == marker.triggerMessageId }) {
                record.questions = Self.mergedPhoneQuestions(record.questions, Self.turnMembers(trigger: trigger, work: []))
            } else if marker.phoneQuestions == nil, marker.phoneQuestionsUnknown == nil, marker.carryOnly == nil, hasPhoneEvidence {
                // (Not in history or the queue, so no turn has it in its
                // context; but a list-less marker cannot say what it was.)
                record.unknown = true
            }
            return record
        }
    }

    /// Whether this install has ever had the phone app: the switch, a
    /// release mark, or a phone link's file in the data folder. Read where
    /// a record cannot be read or resolved, and (since S7 round 5) by the
    /// startup resume and the stall re-mark, which keep the shipped
    /// behaviour on an install without it.
    ///
    /// Since the switch is ON by default (PHONE_MENU_DEFAULT_ON_PLAN §3.2)
    /// "switched on" no longer means "used": the switch counts only when the
    /// environment forces it on (the labs), and the other terms read what an
    /// install that used the app leaves behind: a phone link in this
    /// process, a phone key in the secret store (or a store that cannot say
    /// there is none), a release mark, a phone link's file. Switching the app
    /// off never removes evidence.
    var hasPhoneEvidence: Bool {
        if PhoneExperiment.forcedOn() || phoneLink != nil { return true }
        if case .absent = PhoneLinkKeyStore.secretStore.load() {} else { return true }
        return phoneCarriersReleasedThrough != nil || !PhoneDoctor.filesOnDisk(in: appFolder).isEmpty
    }

    /// A marker that no turn resumes now (startup did not resume it, a
    /// takeover's own write failed, salvage recovery recorded an
    /// interruption): kept as the record the next turn carries when it
    /// carries a phone question or "not known" (rewritten `carryOnly`, so
    /// that no startup resumes it; a file that cannot be read is replaced by
    /// a "not known" record and never deleted first). Removed as shipped
    /// otherwise: a readable marker, or bytes that do not decode, are
    /// removed; a file whose bytes cannot be read stays (as the startup pass
    /// always did), unless `removingUnreadable` (salvage recovery, which
    /// always removed it). A rewrite that fails leaves the file as it is.
    func keepMarkerAsCarriedOrClear(_ state: TurnMarkerState, removingUnreadable: Bool = false) {
        let record = carriedRecordOnDisk(state)
        guard !record.isEmpty else {
            switch state {
            case .absent: return
            case .readable: clearActiveTurnMarker()
            case .unreadable:
                if removingUnreadable || (try? Data(contentsOf: activeTurnMarkerFileURL)) != nil { clearActiveTurnMarker() }
            }
            return
        }
        let marker: ActiveTurnMarker
        switch state {
        case .readable(let old): marker = Self.turnMarker(triggerId: old.triggerMessageId, startedAt: old.startedAt, record: record, carryOnly: true)
        default: marker = Self.turnMarker(triggerId: UUID(), startedAt: Date(), record: record, carryOnly: true)
        }
        if !persistActiveTurnMarker(marker) {
            print("[ConversationManager] Phone app: the record of interrupted work could not be rewritten; the file is kept as it is.")
        }
    }

    /// After a Mind import replaced the conversation: a record of phone
    /// questions refers to messages of the conversation that is gone, and is
    /// discarded (the import's own disposal rule). A marker with no phone
    /// field is left as shipped.
    func discardPhoneRecordAfterReplacement() {
        switch readActiveTurnMarkerState() {
        case .absent: return
        case .readable(let marker):
            guard marker.phoneQuestions != nil || marker.phoneQuestionsUnknown != nil || marker.carryOnly != nil else { return }
        case .unreadable:
            guard hasPhoneEvidence else { return }
        }
        clearActiveTurnMarker()
    }

    /// A mid-turn batch joins the running turn: its phone messages join the
    /// turn's record, on disk, before they are delivered. False when that
    /// cannot be done: nothing is delivered or taken, the in-memory record is
    /// unchanged, and the caller leaves the batch queued for a later boundary.
    /// (A write that failed after it replaced the file may leave the joining
    /// messages in the record on disk: a conservative extra reference, never
    /// a rollback.) A batch without a protected message writes
    /// nothing. (Through `commitTurnRecord`, for every kind of turn: a turn
    /// a finished job started gets its `carryOnly` marker here.)
    func recordJoiningPhoneQuestions(_ batch: [Message]) -> Bool {
        guard Self.holdsSavedCarrier(batch), let run = activeRunId, let trigger = activeTurnTriggerMessage else { return true }
        let commit = commitTurnRecord(trigger: trigger, taking: batch, current: turnRecord(of: run), keepingStart: true)
        // (`.covered` only when every joining message is already on disk.)
        guard let record = commit.record else {
            print("[ConversationManager] Phone app: the turn's record could not be saved; the messages wait for the next boundary.")
            return false
        }
        adoptTurnRecord(record, for: run)
        return true
    }

    /// The running turn's record, from memory.
    func turnRecord(of run: UUID) -> TurnRecord {
        TurnRecord(questions: turnPhoneQuestions[run] ?? [], unknown: turnPhoneQuestionsUnknown.contains(run))
    }

    /// The in-memory copy of a run's record.
    func adoptTurnRecord(_ record: TurnRecord, for run: UUID) {
        if record.questions.isEmpty { turnPhoneQuestions[run] = nil } else { turnPhoneQuestions[run] = record.questions }
        if record.unknown { turnPhoneQuestionsUnknown.insert(run) } else { turnPhoneQuestionsUnknown.remove(run) }
    }

    /// The phone messages a turn answers by what starts it and what it
    /// takes: its trigger (when a phone's) and the work. The one place
    /// trigger membership is decided, for a turn that starts and for the
    /// record a later turn takes over.
    static func turnMembers(trigger: Message?, work: [Message]) -> [PhoneQuestionRef] {
        phoneQuestionRefs((trigger.map { [$0] } ?? []) + work)
    }

    /// The phone messages of a batch, as the reset rule reads them.
    static func phoneQuestionRefs(_ batch: [Message]) -> [PhoneQuestionRef] {
        batch.filter(isPhoneCarrier).map { PhoneQuestionRef(id: $0.id, sentAt: $0.timestamp) }
    }

    /// Two lists of phone messages as one, each message once, in order.
    static func mergedPhoneQuestions(_ first: [PhoneQuestionRef], _ second: [PhoneQuestionRef]) -> [PhoneQuestionRef] {
        var seen = Set(first.map(\.id))
        return first + second.filter { seen.insert($0.id).inserted }
    }

    // MARK: The list of phones can't be read

    /// The first assistant's list of phones is the one of the whole computer,
    /// so the first assistant tells for all of them.
    func phoneListProblem() -> PhoneListNotice.Problem? {
        guard AssistantProfile.isDefault else { return nil }
        switch phoneReach {
        case .none: return nil
        case .notKnown: return .all
        case .paired:
            guard let doc = try? AssistantRegistry.read(.live),
                  doc.records.contains(where: { $0.name != AssistantProfile.defaultName && $0.state == "active" }),
                  (try? PhoneMainMembership.live.current()) == nil else { return nil }
            return .others
        }
    }

    func tellIfPhoneListUnreadable() async {
        guard !admissionPaused, !isRestoringMind, phoneListNotice.looks(Date()) else { return }
        await notePhoneList(phoneListProblem(), now: Date())
    }

    func notePhoneList(_ problem: PhoneListNotice.Problem?, now: Date) async {
        guard let told = phoneListNotice.due(problem, now: now) else { return }
        let text = told.text(MenuEnvironment.defaultLanguage())
        // The app is not a channel that works while no phone can be answered.
        let working = [ambientAddress, telegramAddress].compactMap { $0 }
            .first { channels[$0.kind] != nil && (told == .others || $0.kind != .phone) }
        if let working { try? await sendText(text, to: working) } else { stopNoticeEvents.send(text) }
    }

    // MARK: /status and doctor

    /// The line of `/status` (plan §12): one line when at least one phone
    /// is paired, with which channel is the latest when Telegram is paired
    /// too; a line when the link's files are not known or a removed phone
    /// is still to be told to erase. Nothing with the switch off, with no
    /// phone link, and with nothing paired and nothing owed.
    func phoneStatusLines() -> [String] {
        guard PhoneExperiment.isEnabled(), let link = phoneLink else { return [] }
        let snapshot = link.snapshot()
        guard snapshot.pause != .noKey else { return [] }
        guard let phones = pairedPhoneEntries() else {
            return ["Phone app: the phone link's files cannot be read right now (Briglia tries again by itself; if it stays like this: briglia phone reset)."]
        }
        var lines: [String] = []
        if !phones.isEmpty {
            let names = phones.map { $0.name + (link.isConnected($0.key) ? ", connected" : "") }.joined(separator: "; ")
            var line = "Phone app: \(names) · \(snapshot.relaysUp)/\(snapshot.relayCount) relays"
            if telegramAddress != nil {
                line += " · latest channel: " + (lastUserChannelAddress?.kind == .phone ? "the app" : "Telegram")
            }
            lines.append(line)
        }
        if snapshot.erasuresOwed > 0 {
            lines.append("Phone app: \(snapshot.erasuresOwed) removed phone\(snapshot.erasuresOwed == 1 ? "" : "s") still to be told to erase \(snapshot.erasuresOwed == 1 ? "its" : "their") chat (when next online).")
        }
        return lines
    }

    /// What `doctor` is told about the phone link by the running assistant
    /// (part of the owner socket's `phone` status; numbers and words, no
    /// secret and no text of a message).
    func phoneDoctorReport() -> [String: Any] {
        guard let link = phoneLink else { return ["link": "none"] }
        let snapshot = link.snapshot()
        var state = "ready"
        switch snapshot.pause {
        case nil: break
        case .noKey?: state = "no key"
        case .keyUnreadable?: state = "the phone key cannot be read"
        case .relaysUnreadable?: state = "the relay list cannot be read"
        case .file(let file)?: state = "\(file.rawValue) cannot be read"
        case .failedSave?: state = "a save failed; reading the files again"
        case .stopped?: state = "stopped"
        }
        return [
            "link": state, "wipe_generation": snapshot.wipeGeneration, "relays": snapshot.relayCount, "relays_up": snapshot.relaysUp,
            "kept": snapshot.heldSends, "lost": snapshot.lostSends, "outdated": snapshot.outdatedSends, "refused": snapshot.refusedSends,
            "unknown_wraps": snapshot.unknownWraps, "marker_failures": snapshot.markerFailures,
            "connected": snapshot.devices.filter { link.isConnected($0.key) }.count,
            "files": phoneFilesDoctorReport(link),
            "delivery": phoneDeliveryDoctorReport(link),
        ]
    }

    /// Stage S10: the files of the app chat, for `doctor` (counts and host
    /// addresses, nothing of a file). -1: that list cannot be read. What it
    /// says about the hosts is what this run saw when it used them: `doctor`
    /// contacts no host.
    func phoneFilesDoctorReport(_ link: PhoneLinkService) -> [String: Any] {
        let counts = link.fileCountsForTesting
        let uploads = link.blobs.lastUpload
        return [
            "hosts": link.blobHosts?.count ?? -1,
            "own_hosts": PhoneBlobs.ownHosts(in: appFolder)?.count ?? -1,
            "records": link.blobs.known?.count ?? -1,
            "waiting_text": readPhoneMedia()?.count ?? -1,
            "hosts_ok": uploads.filter { $0.value.ok }.map(\.key).sorted(),
            "hosts_failed": uploads.filter { !$0.value.ok }.map(\.key).sorted(),
            "taken": counts.taken, "refused": counts.refused, "not_fetched": counts.notFetched, "sent": counts.sent, "inline": counts.inline,
            "failed_deletes": link.blobs.failedDeletes,
            // (Codex S10 round 1, note 9) the copies of a phone's file for
            // the other phones: made, and not made (best effort, counted).
            "copies": link.fileMirrorCountsForTesting.mirrored, "copies_lost": link.fileMirrorCountsForTesting.lost,
        ]
    }
}

/// The lines `briglia doctor` prints about the phone app (stage S7; plan
/// §12). Only with the experimental switch on: with it off `doctor` prints
/// what it always printed. `doctor` is its own process: what the running
/// assistant knows it asks over the owner socket (the request `briglia
/// phone list` makes); with no assistant running it looks at the files
/// only, and reads none of them.
enum PhoneDoctor {
    struct Finding: Equatable {
        enum Kind: Equatable { case note, passed, failed }
        let text: String
        let kind: Kind
        var hint: String?
    }

    /// `status`: the running assistant's answer to the `phone` status
    /// request, nil when no assistant answers. `files`: the phone link's
    /// files that exist, with their sizes.
    static func findings(enabled: Bool, status: [String: Any]?, files: [(name: String, bytes: Int)]) -> [Finding] {
        guard enabled else { return [] }
        var out: [Finding] = []
        let onDisk = files.isEmpty ? "no phone link file on disk" : files.map { "\($0.name) \($0.bytes) B" }.joined(separator: ", ")
        guard let status else {
            out.append(Finding(text: "phone app: no running Briglia answered (it is not running, or was started without the switch), so the phone link was not asked (\(onDisk))", kind: .note))
            return out
        }
        let report = status["doctor"] as? [String: Any] ?? [:]
        let link = report["link"] as? String ?? "none"
        let phones = (status["phones"] as? [[String: Any]])?.count ?? 0
        let known = status["known"] as? Bool ?? false
        if link == "none" || link == "no key" {
            out.append(Finding(text: "phone app: no phone is paired with this assistant and it has no phone key (\(onDisk))", kind: .note))
            return out
        }
        let readable = known && link == "ready"
        out.append(Finding(
            text: "phone link's files readable", kind: readable ? .passed : .failed,
            hint: readable ? nil : "\(link). Briglia reads them again by itself; if it stays like this, run `briglia phone reset` and pair the phones again"))
        func number(_ key: String) -> Int { (report[key] as? NSNumber)?.intValue ?? 0 }
        out.append(Finding(
            text: "phone app: \(phones) phone\(phones == 1 ? "" : "s") paired, \(number("connected")) heard in the last two minutes; relays \(number("relays_up"))/\(number("relays")) connected; wipe generation \(number("wipe_generation")); \(onDisk)",
            kind: .note))
        let counters = ["kept": "texts kept in memory to be written", "lost": "texts lost from memory", "outdated": "kept texts dropped as outdated",
                        "refused": "sends refused for good", "unknown_wraps": "wraps from unknown senders", "marker_failures": "turn markers that could not be written",
                        "erase_owed": "removed phones still to be told to erase"]
        var noted: [String] = []
        for key in counters.keys.sorted() {
            let value = key == "erase_owed" ? ((status["erase_owed"] as? NSNumber)?.intValue ?? 0) : number(key)
            if value > 0, let words = counters[key] { noted.append("\(value) \(words)") }
        }
        if !noted.isEmpty { out.append(Finding(text: "phone link counters: " + noted.joined(separator: "; "), kind: .note)) }
        out += fileFindings(report["files"] as? [String: Any])
        out += deliveryFindings(report["delivery"] as? [String: Any], relays: status["relays"] as? [String: Any])
        return out
    }

    /// Stage S11: each relay's reachability and last accepted publish (as
    /// the running relay set last said: `doctor` dials nothing), the push
    /// endpoint, and the fallback to Telegram.
    static func deliveryFindings(_ delivery: [String: Any]?, relays: [String: Any]?) -> [Finding] {
        var out: [Finding] = []
        if let relays {
            let list = relays["list"] as? [String] ?? []
            let health = relays["health"] as? [[String: Any]] ?? []
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            var parts: [String] = []
            for address in list + (relays["kept"] as? [String] ?? []) {
                let bare = address.components(separatedBy: " (").first ?? address
                // (Codex S11 round 1 note) A list address and the relay set's
                // health name the same relay in their canonical form.
                let key = RelayEndpoint.canonicalText(bare)
                guard let entry = health.first(where: { ($0["address"] as? String).map(RelayEndpoint.canonicalText) == key }) else {
                    parts.append("\(address): not dialled now")
                    continue
                }
                let up = entry["up"] as? Bool == true ? "connected" : "not connected"
                let last = (entry["last_ok"] as? NSNumber).map { "last OK " + formatter.string(from: Date(timeIntervalSince1970: $0.doubleValue)) } ?? "no OK yet"
                parts.append("\(address): \(up), \(last)")
            }
            let readable = relays["known"] as? Bool ?? true
            out.append(Finding(
                text: "phone app relays (\(relays["custom"] as? Bool == true ? "your own list" : "default list")\(relays["pending"] as? Bool == true ? "; a change waits for the phones" : "")): " + (parts.isEmpty ? "none" : parts.joined(separator: "; ")),
                kind: readable ? .note : .failed,
                hint: readable ? nil : "the relay list or \(PhoneSideFiles.relayStateFileName) cannot be read; Briglia dials the list alone until it can"))
        }
        guard let delivery else { return out }
        func number(_ key: String) -> Int { (delivery[key] as? NSNumber)?.intValue ?? 0 }
        let recordsUnreadable = number("records") < 0
        let pushUnreadable = number("registrations") < 0
        let relayStateUnreadable = (delivery["relay_state"] as? String) == "unreadable"
        let readable = !recordsUnreadable && !pushUnreadable && !relayStateUnreadable
        // (Codex S11 round 1 note) Each file stops only its own part.
        var effects: [String] = []
        if recordsUnreadable { effects.append("\(PhoneSideFiles.deliveryFileName) cannot be read: no message falls back to Telegram until it can") }
        if pushUnreadable { effects.append("\(PhoneSideFiles.pushFileName) cannot be read: no phone is woken until it can") }
        if relayStateUnreadable { effects.append("\(PhoneSideFiles.relayStateFileName) cannot be read: Briglia dials the relay list alone until it can") }
        out.append(Finding(
            text: "phone app delivery files readable", kind: readable ? .passed : .failed,
            hint: readable ? nil : effects.joined(separator: "; ") + ". Move the file aside and restart Briglia"))
        let endpoint = delivery["push_endpoint"] as? String ?? "none"
        var line = "phone app delivery: fallback to Telegram \(delivery["fallback"] as? String ?? "?"); \(max(number("records"), 0)) message(s) waiting to be picked up"
        line += "; this run: \(number("supervised")) supervised, \(number("picked_up")) picked up, \(number("handed")) handed to Telegram"
        if number("not_handed") > 0 { line += ", \(number("not_handed")) not handed (the attempt could not be saved)" }
        if number("unsupervised") > 0 { line += ", \(number("unsupervised")) not supervised (the record could not be saved)" }
        line += "; push: " + (endpoint == "none" ? "no push service configured in this build" : endpoint)
        line += ", \(max(number("registrations"), 0)) phone(s) registered, \(number("pings")) ping(s) sent"
        if number("ping_failures") > 0 { line += ", \(number("ping_failures")) failed" }
        if number("registrations_unpingable") > 0 { line += ", \(number("registrations_unpingable")) registration(s) not in the Worker's format (no ping sent for them)" }
        if let ok = delivery["last_ping_ok"] as? Bool { line += ok ? ", the last one accepted" : ", the last one refused or unreachable" }
        out.append(Finding(text: line, kind: .note))
        return out
    }

    /// Stage S10: the file hosts and the files of the app chat. Recorded
    /// health only: `doctor` uploads nothing and asks no host.
    static func fileFindings(_ files: [String: Any]?) -> [Finding] {
        guard let files else { return [] }
        func number(_ key: String) -> Int { (files[key] as? NSNumber)?.intValue ?? 0 }
        var out: [Finding] = []
        let readable = number("records") >= 0 && number("waiting_text") >= 0 && number("hosts") >= 0
        out.append(Finding(
            text: "phone app's file lists readable", kind: readable ? .passed : .failed,
            hint: readable ? nil : "\(PhoneBlobs.recordsFileName), \(ConversationManager.phoneMediaFileName) or \(PhoneBlobs.hostsFileName) cannot be read; files are not sent (or taken with their text) until it can. Move the file aside and restart Briglia"))
        let ok = files["hosts_ok"] as? [String] ?? []
        let failed = files["hosts_failed"] as? [String] ?? []
        var line = "phone app files: \(max(number("hosts"), 0)) file host\(number("hosts") == 1 ? "" : "s") (\(max(number("own_hosts"), 0)) your own)"
        line += ok.isEmpty && failed.isEmpty ? "; no upload yet in this run" : "; last upload accepted by \(ok.isEmpty ? "none" : ok.joined(separator: ", "))" + (failed.isEmpty ? "" : ", refused or unreachable: \(failed.joined(separator: ", "))")
        line += "; \(max(number("records"), 0)) sent file\(number("records") == 1 ? "" : "s") still on hosts or waiting for deletion; \(max(number("waiting_text"), 0)) waiting for their text"
        line += "; this run: \(number("sent")) sent (\(number("inline")) through the relays), \(number("taken")) taken, \(number("refused")) refused, \(number("not_fetched")) not fetched yet"
        if number("copies") > 0 || number("copies_lost") > 0 {
            line += "; copies for the other phones: \(number("copies")) made, \(number("copies_lost")) not made"
        }
        if number("failed_deletes") > 0 { line += "; \(number("failed_deletes")) deletions to retry" }
        out.append(Finding(text: line, kind: .note))
        return out
    }

    /// The phone link's files in the data root, by `lstat` only.
    static func filesOnDisk(in directory: URL = StoragePaths.dataRoot) -> [(name: String, bytes: Int)] {
        (LinkFile.allCases.map(\.rawValue) + [PhoneLinkDisk.relaysFileName] + PhoneSideFiles.all).compactMap { name in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path),
                  let size = attributes[.size] as? NSNumber else { return nil }
            return (name, size.intValue)
        }
    }
}

/// The user is told once that the list of phones can't be read, and only if
/// it stays so: a save in progress or one failed look is not told.
struct PhoneListNotice {
    enum Problem: Equatable {
        /// No phone gets an answer from any assistant.
        case all
        /// Only the other assistants don't answer.
        case others

        func text(_ language: String) -> String {
            if language == "it" {
                return (self == .all
                    ? "📱 Briglia non riesce a leggere l’elenco dei tuoi telefoni, quindi per ora non risponde nell’app Briglia."
                    : "📱 Gli altri assistenti non riescono a leggere l’elenco dei tuoi telefoni, quindi per ora non rispondono nell’app Briglia.")
                    + " La memoria degli assistenti è al sicuro. Prima riavvia Briglia (/restart su Telegram). Se non basta, apri `briglia menu` sul computer, vai su App per il telefono, scegli Azzera il collegamento e abbina di nuovo i telefoni."
            }
            return (self == .all
                ? "📱 Briglia can’t read the list of your phones, so it doesn’t answer in the Briglia app for now."
                : "📱 Your other assistants can’t read the list of your phones, so they don’t answer in the Briglia app for now.")
                + " Your assistants’ memory is safe. First restart Briglia (/restart on Telegram). If that doesn’t help, open `briglia menu` on the computer, go to Phone app, choose Reset phone link and pair your phones again."
        }
    }

    static let wait: TimeInterval = 300
    static let pause: TimeInterval = 20
    private var looked: Date?
    private var since: Date?
    private var told = false

    mutating func looks(_ now: Date) -> Bool {
        if let looked, looked <= now, now.timeIntervalSince(looked) < Self.pause { return false }
        looked = now
        return true
    }

    /// The problem to tell now, or nil. Readable again: a later episode is
    /// told again.
    mutating func due(_ problem: Problem?, now: Date) -> Problem? {
        guard let problem else { since = nil; told = false; return nil }
        guard let start = since, start <= now else { since = now; return nil }
        guard !told, now.timeIntervalSince(start) >= Self.wait else { return nil }
        told = true
        return problem
    }
}
