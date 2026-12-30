import BrigliaLink
import Foundation

// MARK: - Settings, Status and Stop from the phone (experimental, stage S8: plan §3.8)
//
// Behind `BRIGLIA_EXPERIMENTAL_PHONE=1` like every phone file: nothing here
// runs without a phone link (no link object exists with the switch off),
// and nothing here changes what the terminal, the app socket or Telegram do.
//
// - `state_get` → `state` (`PhoneStateSnapshot`): no turn or history.
//   A separate authenticated directory inquiry may prepare the store and
//   gets the list as soon as it can be read, within three seconds.
// - `command` → `result`: a CLOSED table (`PhoneCommandTable`) with the
//   argument grammar of each entry; an accepted line runs through the
//   terminal's captured entry (`handleTerminalCommand`), so it takes the same
//   admission gates, the settings token and the same handlers; the captured
//   lines are the result. Anything else is refused and never reaches the
//   model.
// - `stop` → `result`: `/stop` through the same entry.
// - `route_set` → `result`: `PhoneRoutes` (the browser menu's own preparation
//   rules, committed by this assistant's settings writer, staged while busy).
// - `state_changed`: a hint to the phones that are present, after a
//   settings commit, a change of the assistants or first picker preparation.

/// The commands a phone may send (plan §3.8, `UI_COVERAGE.md`): each the
/// app's control for one Telegram command, with the arguments that control
/// can send. Nothing outside the table is a command, and a table word with
/// another argument is refused: `/spend` only bare (with arguments it changes
/// limits), `/prune` only bare (not `nosnapshot`), `/freesearch` not `reset`.
/// Not in the table, on purpose: `/stop` (its own request), `/provider`,
/// `/model`, `/effort`, `/orprovider` (`route_set`), `/subscription`
/// (stage S9b), `/deleteuserdata`, `/importmind`, `/switchbot`,
/// `/newassistant`, `/resumewatcher`, `/hide`, `/show`, `/status` (the
/// `state` document), `/commands`, `/cachestats`, `/phones`
/// (the `phones` section). Aliases (`/pulisci`, `/riavvia`, …) are not
/// accepted: the app sends the canonical word.
enum PhoneCommandTable {
    enum Argument: Equatable {
        /// One of these words (compared lower-cased).
        case word([String])
        case upgrade
        /// A number in the range, or one of the words.
        case count(ClosedRange<Int>, words: [String])
        /// Free text of 1...n characters on one line (a name).
        case text(Int)
        /// How many characters a cut answer says are left.
        case left
    }

    struct Entry: Equatable {
        let command: String
        /// Whether the bare word is accepted (it shows the current value).
        let bare: Bool
        let argument: Argument?
        /// The app's control (`UI_COVERAGE.md`).
        let control: String
    }

    static let onOff = Argument.word(["on", "off"])

    static let entries: [Entry] = [
        Entry(command: "/continue", bare: false, argument: .left, control: "Chat › Show more, under a cut answer"),
        Entry(command: "/prune", bare: true, argument: nil, control: "Settings › Memory › Free up memory now"),
        Entry(command: "/keepsummaries", bare: true, argument: .count(1...50, words: ["all"]), control: "Settings › Memory › Recent tasks kept in detail"),
        Entry(command: "/prunebackground", bare: true, argument: onOff, control: "Settings › Memory › Tidy up in the background"),
        Entry(command: "/archiveinline", bare: true, argument: onOff, control: "Settings › Advanced › Wait for archiving before replying"),
        Entry(command: "/gptpatch", bare: true, argument: onOff, control: "Settings › Advanced › GPT models edit files with patches"),
        Entry(command: "/websearch", bare: true, argument: .word(["openai", "opencode", "openrouter"]), control: "Settings › Web › Reading pages"),
        Entry(command: "/freesearch", bare: true, argument: onOff, control: "Settings › Web › Searching"),
        Entry(command: "/websubagent", bare: true, argument: onOff, control: "Settings › Web › Web researcher"),
        Entry(command: "/subagents", bare: true, argument: onOff, control: "Settings › Helpers › Use helpers"),
        Entry(command: "/subagentmodels", bare: true, argument: nil, control: "Settings › Helpers › Helper models (shown, not editable)"),
        Entry(command: "/spend", bare: true, argument: nil, control: "Settings › Spending"),
        Entry(command: "/more1", bare: true, argument: nil, control: "Settings › Spending › Allow more today (+$1)"),
        Entry(command: "/more5", bare: true, argument: nil, control: "Settings › Spending › Allow more today (+$5)"),
        Entry(command: "/more10", bare: true, argument: nil, control: "Settings › Spending › Allow more today (+$10)"),
        Entry(command: "/transcribe_local", bare: true, argument: nil, control: "Settings › Voice notes"),
        Entry(command: "/transcribe_openai", bare: true, argument: nil, control: "Settings › Voice notes"),
        Entry(command: "/upgrade", bare: true, argument: .upgrade, control: "Status › Update"),
        Entry(command: "/upgradecheck", bare: true, argument: onOff, control: "Settings › Notifications › Tell me about updates"),
        Entry(command: "/restart", bare: true, argument: nil, control: "Settings › Advanced › Restart"),
        Entry(command: "/setname", bare: true, argument: .text(100), control: "Settings › Advanced › Your name"),
        Entry(command: "/assistantname", bare: true, argument: .text(64), control: "Settings › Rename"),
        Entry(command: "/board", bare: true, argument: nil, control: "Assistants"),
        Entry(command: "/exportmind", bare: true, argument: .word(["lite"]), control: "Settings › Advanced › Save a memory backup on the computer"),
        Entry(command: "/rotateaffinity", bare: true, argument: nil, control: "Settings › Advanced › Use a fresh session identity"),
        // (`/unpair <name>`, or `/unpair --erase <name>` for "Remove and
        // erase": a phone may remove-and-erase another, the lost-phone
        // case; the erase is never read from the end of a name.)
        Entry(command: "/unpair", bare: false, argument: .text(80), control: "Settings › Connection › Remove a phone"),
    ]

    enum Check: Equatable {
        /// The line, as it is run (its word and argument as the table read them).
        case accepted(String)
        /// `unknown_command` or `bad_argument`.
        case refused(String)
    }

    static let unknownCommand = "unknown_command"
    static let badArgument = "bad_argument"

    /// Whether a line is in the table. Read by bytes: one line, no control
    /// character, the word exactly as in the table (lower case), at most one
    /// space before the argument.
    static func check(_ line: String) -> Check {
        guard !line.isEmpty, line.utf8.count <= 512,
              !line.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else {
            return .refused(unknownCommand)
        }
        let word: String
        let argument: String?
        if let space = line.firstIndex(of: " ") {
            word = String(line[..<space])
            argument = String(line[line.index(after: space)...])
        } else {
            word = line
            argument = nil
        }
        guard let entry = entries.first(where: { $0.command == word }) else { return .refused(unknownCommand) }
        guard let argument else { return entry.bare ? .accepted(word) : .refused(badArgument) }
        guard let rule = entry.argument, !argument.isEmpty, argument == argument.trimmingCharacters(in: .whitespaces) else {
            return .refused(badArgument)
        }
        switch rule {
        case .upgrade:
            let arg = argument.lowercased()
            let fields = arg.components(separatedBy: " ")
            let named = fields.count == 2 && ((fields[0] == "all" && UpgradeGeneration.hex(fields[1], length: 16))
                || (fields[0] == "cancel" && UpgradeGeneration.hex(fields[1])))
            return named || ["check", "status", "cancel"].contains(arg) ? .accepted("\(word) \(arg)") : .refused(badArgument)
        case .word(let words):
            return words.contains(argument.lowercased()) ? .accepted("\(word) \(argument.lowercased())") : .refused(badArgument)
        case .count(let range, let words):
            if words.contains(argument.lowercased()) { return .accepted("\(word) \(argument.lowercased())") }
            guard argument.range(of: #"^[1-9][0-9]*$"#, options: .regularExpression) != nil, argument.count <= 3,
                  let value = Int(argument), range.contains(value) else { return .refused(badArgument) }
            return .accepted("\(word) \(value)")
        case .left:
            return ConversationManager.continuationCount(argument) != nil ? .accepted("\(word) \(argument)") : .refused(badArgument)
        case .text(let maximum):
            guard argument.count <= maximum else { return .refused(badArgument) }
            return .accepted("\(word) \(argument)")
        }
    }
}

extension ConversationManager {
    // MARK: state_get

    /// Only Link's live main inquiry calls this. Keep the read registered
    /// until Link has chosen between the original and the proposed listing.
    func phoneHostState(_ request: ControlMessage, context: PhoneRequestContext,
                        deliver: @MainActor (ControlMessage, ControlMessage, PhonePickerRead?) -> Void) async {
        let picker = PhonePickerRead.begin(self, request, context)
        defer { picker?.finish() }
        guard let original = await PhoneStateSnapshot.build(self, request: request, context: context) else { return }
        guard let picker else { return deliver(original, original, nil) }
        do {
            try await PhoneOperationActivation.reopen(manager: self, picker: picker)
            let result = await picker.hostReply(to: original)
            deliver(original, result, picker)
        } catch { deliver(original, original, nil) }
    }

    func phoneState(_ request: ControlMessage, context: PhoneRequestContext) async -> ControlMessage? {
        await phoneState(request, context: context, deliverDirectory: nil)
    }

    // Only Link can take a production listing while this callback owns
    // the writer. A successful handoff spends the one unnumbered reply.
    func phoneState(_ request: ControlMessage, context: PhoneRequestContext,
                    deliverDirectory: (@MainActor (ControlMessage, PhonePermission) -> Bool)?) async -> ControlMessage? {
        if request.has("host_query") {
            return await PhoneStateSnapshot.build(self, request: request, context: context)
        }
        let admission = beginPhoneInquiry(request, context: context)
        // Never reuse a directory admission for a picker.
        phoneDiscovery.pickerObstacle = "question not admitted"
        let picker = PhonePickerRead.begin(self, request, context)
        defer { picker?.finish() }
        defer { if let admission { phoneDiscovery.end(self, admission) } }
        if let admission, case .mainDirectory = admission.purpose,
           deliverDirectory == nil || (try? admission.check(self)) == nil {
            return await PhoneStateSnapshot.build(self, request: request, context: context)
        }
        if let hook = Self.phoneRequestStartForTesting {
            await hook(request)
            do {
                try admission?.check(self)
                try picker?.check()
            } catch {
                return await PhoneStateSnapshot.build(self, request: request, context: context)
            }
        }
        guard let original = await PhoneStateSnapshot.build(self, request: request, context: context) else { return nil }
        if let picker {
            do {
                phoneDiscovery.pickerObstacle = "reading them"
                try await PhoneOperationActivation.reopen(manager: self, picker: picker)
                return picker.reply(to: original)
            } catch {
                phoneDiscovery.pickerObstacle = PhoneDiscovery.named("record of requests", error)
                return original
            }
        }
        guard let current = admission,
              original.value("sections")?.member("assistants")?.member("lines") != nil else { return original }
        do { try current.check(self) } catch {
            phoneDiscovery.stopped(self, at: "question", error)
            return original
        }
        let preparing: Bool
        if case .mainDirectory = current.purpose { preparing = false }
        else { preparing = true }
        var step = "record of requests"
        do {
            let evidence = try await PhoneOperationActivation.directory(manager: self, source: current.service,
                                                                        inquiry: request, context: context,
                                                                        preparing: preparing, original: original)
            try current.check(self)
            let result = await current.purpose.reply(to: original) {
                await phoneDirectoryState(original, for: request, admission: current, evidence: evidence)
            }
            if preparing { phoneDiscovery.obstacle = "record of requests just made" }
            if case .mainDirectory = current.purpose, result == original { return original }
            step = "confirming the list"
            try current.confirmReply(self, evidence: evidence)
            if case .mainDirectory = current.purpose {
                guard let permission = current.directoryDelivery,
                      deliverDirectory?(result, permission) == true else {
                    phoneDiscovery.stopped(self, at: "sending the list")
                    return original
                }
                return nil
            }
            return result
        } catch {
            phoneDiscovery.stopped(self, at: step, error)
            return original
        }
    }

    // MARK: command, route_set, stop

    /// A phone's typed mutation. Counts as use of the app chat, as a
    /// Telegram command or button counts for Telegram (a `state_get` does
    /// not).
    func runPhoneRequest(_ request: ControlMessage, context: PhoneRequestContext,
                         deliver: @escaping @MainActor (PhoneRequestResult) -> Void) async -> PhoneRequestResult {
        // The phone is told what a change of its route did: the result is
        // owed from here until the link has it. (The link takes the result
        // in the step this call returns in; the task below runs after that
        // step.)
        let owed = request.type == .routeSet ? HostQuit.shared.beginSave() : 0
        defer { if owed != 0 { Task { @MainActor in HostQuit.shared.endSave(owed) } } }
        // (Codex round 1, R2: at the handler's start, nothing runs for a
        // request that lost its authority while it waited for its task.)
        if let hook = Self.phoneRequestStartForTesting { await hook(request) }
        guard context.validity.isValid else { return Self.revokedResult }
        noteUserActivity(on: context.address)
        switch request.type {
        case .stop:
            return await runPhoneCommandLine("/stop", context: context, deliver: deliver)
        case .command:
            if admissionPaused {
                let line = request.text("line") ?? ""
                if line == "/stop" || line == "/status" {
                    return await runPhoneCommandLine(line, context: context, deliver: deliver)
                }
                guard case .accepted(let allowed) = PhoneCommandTable.check(line), Self.pausedControl(allowed) else {
                    return PhoneRequestResult(ok: false, code: "busy", lines: [])
                }
            }
            switch PhoneCommandTable.check(request.text("line") ?? "") {
            case .refused(let code):
                return PhoneRequestResult(ok: false, code: code, lines: [])
            case .accepted(let line):
                return await runPhoneCommandLine(line, context: context, deliver: deliver)
            }
        case .routeSet:
            if admissionPaused { return PhoneRequestResult(ok: false, code: "busy", lines: []) }
            upgradeIngress += 1
            defer { upgradeIngress -= 1 }
            phoneRequestsRunForTesting += 1
            var result = await phoneRoutes.apply(request, validity: context.validity)
            result.lines = phoneReplyLines(result.lines, context: context)
            sendPhoneStateChanged()
            return result
        default:
            return PhoneRequestResult(ok: false, code: PhoneLinkService.unsupportedCode, lines: [])
        }
    }

    // MARK: key_add, key_replace, server_save, server_check (stage S9a)

    /// A phone's provider request (plan §3.9). A save counts as use of the
    /// app chat, as a `route_set` does; a check does not (it changes
    /// nothing). The request's key lives only in this call: nothing of it
    /// is recorded, printed or sent back.
    func runPhoneProviderRequest(_ request: ControlMessage, context: PhoneRequestContext) async -> PhoneProviderResult {
        // (Stage S9b: a `siwc status` asks, as a check does.)
        let saves = request.type != .serverCheck && request.requestClass != .inquiry
        // (As for a route change: a save's result is owed until the link
        // has it.)
        let owed = saves ? HostQuit.shared.beginSave() : 0
        defer { if owed != 0 { Task { @MainActor in HostQuit.shared.endSave(owed) } } }
        if let hook = Self.phoneRequestStartForTesting { await hook(request) }
        guard context.validity.isValid else { return .refused("revoked") }
        if admissionPaused { return .refused("busy") }
        upgradeIngress += 1
        defer { upgradeIngress -= 1 }
        if saves {
            noteUserActivity(on: context.address)
            phoneRequestsRunForTesting += 1
        }
        let result: PhoneProviderResult
        switch request.type {
        case .signIn, .computerLogin, .removal:
            result = await PhoneSignIn(manager: self, context: context).run(request)
        default:
            result = await PhoneKeys(manager: self).run(request, validity: context.validity)
        }
        if saves { sendPhoneStateChanged() }
        return result
    }

    /// Resolve the requesting pairing when composing the reply. A state_get
    /// can advertise updates_ui while the command is suspended. The shared
    /// phone chat address says nothing about this particular device.
    func phoneShowsUpdates(_ context: PhoneRequestContext) -> Bool {
        phoneLink?.pairedPhones()?.contains {
            $0.key.hex == context.device.hex && $0.pairingGeneration == context.pairingGeneration && $0.updatesUI
        } == true
    }

    var commandPhoneShowsUpdates: Bool {
        guard let capture = Self.commandCapture, capture.isOpen, let context = capture.upgradePhone else { return false }
        return phoneShowsUpdates(context)
    }

    /// S8 still settles once, with the handler's own ok/code. Stop and
    /// status omit only their update sections at the point of composition.
    private func phoneReplyLines(_ lines: [String], context: PhoneRequestContext, updateOnly: Bool = false) -> [String] {
        guard phoneShowsUpdates(context) else { return lines }
        if updateOnly { return [] }
        // Admission can close while a settings command or route change
        // waits for the writer. Match only the gate's fixed refusal.
        return lines.filter { $0 != Self.updatingRefusal }
    }

    /// The captured entry of the terminal and the app socket, with the app
    /// chat as the destination of the command's follow-up notices (a
    /// stopped request's "still finishing" and completion) and as the
    /// channel a `/restart` or `/upgrade` was asked on. The capture hands
    /// its lines over (`deliver`) before it releases the follow-ups, and
    /// before an exec when the command replaces the process: the result is
    /// written into the requesting phone's stream then, so it comes first,
    /// and is in the outgoing log before an exec.
    private func runPhoneCommandLine(_ line: String, context: PhoneRequestContext,
                                     deliver: @escaping @MainActor (PhoneRequestResult) -> Void) async -> PhoneRequestResult {
        let box = PhoneCaptureBox()
        // A general command gate may refuse before routeUpgrade runs.
        if line == "/upgrade" || line == "/upgrade check" || line.hasPrefix("/upgrade all ")
            || line.hasPrefix("/upgrade cancel ") { box.code = "busy" }
        phoneRequestsRunForTesting += 1
        await Self.$phoneCapture.withValue(box) {
            await handleTerminalCommand(line, followUps: context.address, validity: context.validity, upgradePhone: context, deliver: { lines in
                box.lines = lines.map { self.phoneReplyLines($0, context: context, updateOnly: box.updateOnly) }
                deliver(box.result)
                if line == "/upgrade" { Self.upgradeDeliveredForTesting?() }
            })
        }
        let result = box.result
        sendPhoneStateChanged()
        return result
    }

    /// Selftests only: awaited when a request's handler starts, before its
    /// authority is checked (a delayed start, Codex round 1 R2).
    nonisolated(unsafe) static var phoneRequestStartForTesting: (@MainActor (ControlMessage) async -> Void)?

    nonisolated(unsafe) static var upgradeDeliveredForTesting: (@MainActor () -> Void)?

    /// Scoped to one S8 capture so concurrent commands never share codes.
    @TaskLocal private static var phoneCapture: PhoneCaptureBox?
    static func markPhoneUpdateReply() {
        phoneCapture?.updateOnly = true
    }

    static func phoneUpgradeCode(_ code: String) {
        phoneCapture?.code = code
    }

    static let revokedResult = PhoneRequestResult(ok: false, code: "revoked", lines: [])

    static func phoneResult(_ lines: [String]?) -> PhoneRequestResult {
        guard let lines else { return PhoneRequestResult(ok: false, code: PhoneCommandTable.unknownCommand, lines: []) }
        return PhoneRequestResult(ok: true, code: "done", lines: lines)
    }

    /// "Read `state` again", to the phones that are present (ephemeral).
    func sendPhoneStateChanged() {
        phoneLink?.sendStateChanged()
    }
}

@MainActor
private final class PhoneCaptureBox {
    var lines: [String]?
    var updateOnly = false
    var code = "done"
    var result: PhoneRequestResult {
        guard code != "done" else { return ConversationManager.phoneResult(lines) }
        return PhoneRequestResult(ok: UpgradeRefusal(rawValue: code) == nil, code: code, lines: lines ?? [])
    }
}
