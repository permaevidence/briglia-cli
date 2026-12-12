import BrigliaLink
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Stage S9b groups of `__phone-channel-selftest` (plan §3.4 the Sign in with
// ChatGPT exception, §3.9 `siwc`, `chatgpt_computer_login`, `remove`, §14.1
// row S9b, §15.1 "Keys"): the real `ConversationManager`, a simulated phone
// on a loopback relay. Every OAuth request (discovery, keys, revocation) is
// answered in this process by the SIWC selftests' fake (`SIWCAuthClient`'s
// development seam: nothing leaves the computer), the code exchange is
// answered in process, and Telegram is a recording transport (a synthetic
// bot token; no request leaves). Every turn runs on the local test model.
//
// `manager-signin` (SI): `siwc start` (paste mode), `finish`, `status`,
//   `cancel`; a sign-in a phone started and that ended elsewhere is
//   reported to the app chat only while the app chat is still the one it
//   was started from.
// `manager-signin-login` (SL): `siwc use` and `logout` (route,
//   registration, login generation; the same account signing in again
//   makes the request stale), `chatgpt_computer_login use` and `logout`;
//   the older login cannot be started by any phone request.
// `manager-remove` (RM): `remove` as one writer transaction.
// `manager-siwcnotice` (SN): the plan-state notices and the invitation with
//   the app chat as a destination of its own (assistant key, wipe
//   generation, paired phones and their pairing generations), rechecked
//   before the send; Telegram's own rechecks as they were.
// `manager-signin-canary` (SC): the sign-in address and a removed key
//   followed through their life (see +SignInCanary.swift).

/// The codes the fake code exchange received (memory only).
final class SICodes: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ code: String) { lock.lock(); list.append(code); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
}

/// Telegram as a recording transport: every request is answered `ok` and
/// recorded (method and text); nothing leaves the computer.
final class SITelegramWire: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [(method: String, text: String)] = []
    var texts: [String] { lock.lock(); defer { lock.unlock() }; return sent.filter { $0.method == "sendMessage" }.map(\.text) }
    var count: Int { lock.lock(); defer { lock.unlock() }; return sent.count }

    func install() {
        TelegramBotService.transportOverrideForTesting = { [self] request in
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            lock.lock(); sent.append((request.url?.lastPathComponent ?? "", body["text"] as? String ?? "")); lock.unlock()
            let reply: [String: Any] = ["ok": true, "result": ["message_id": 1, "date": 0, "chat": ["id": 424242, "type": "private"]] as [String: Any]]
            let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
            return (data, HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
    }
}

extension PhoneManagerLab {
    static let signInGroups = ["manager-signin", "manager-signin-login", "manager-remove", "manager-siwcnotice", "manager-signin-canary"]

    // MARK: Set-up

    /// The sign-in flow of this process as a running assistant has it, with
    /// its OAuth requests and its code exchange answered in process, and
    /// this manager's writer as the settings owner.
    func siFlow(_ manager: ConversationManager, _ codes: SICodes) -> SIWCSelftest.FakeAuth {
        let fake = SIWCSelftest.FakeAuth()
        SIWCAuthClient.sendOverride = fake.client.send
        rsOwner(manager)
        let flow = SIWCFlow.shared
        flow.resetForTests()
        flow.startListener = false
        flow.pollNanos = 20_000_000
        flow.makeSignIn = { SIWCSignIn(store: SIWCStore.resolved(), auth: fake.client, hostPaths: .live, ownerLease: { nil }) }
        flow.exchange = { _, attempt, code, clientId in
            codes.add(code)
            return SIWCSignInResult(clientId: clientId, newRegistration: attempt.newRegistration, tokens: SIWCSelftest.tokens("s9b"),
                                    claims: SIWCSelftest.claims(sub: "sub-s9b"))
        }
        return fake
    }

    /// Ends what a section left: a waiting sign-in, the seams, the logins,
    /// the secret store as it was, no waiting settings.
    func siClean(_ saved: [String: String]) async {
        if SIWCFlow.shared.isWaiting { _ = await SIWCFlow.shared.cancel() }
        SIWCFlow.shared.resetForTests()
        PhoneSignIn.beforeWorkForTesting = nil
        PhoneSignIn.beforeCommitForTesting = nil
        PhoneSignIn.finishingByRequest = nil
        TelegramBotService.transportOverrideForTesting = nil
        SIWCPlanState.destination = { nil }
        SIWCPlanState.onNotice = nil
        SIWCNoticeDestination.set(nil)
        SIWCNoticeDestination.setPhone(nil, latest: false)
        rsClearLogins()
        await kpClean(saved)
    }

    func siHold(_ id: String, commit: Bool = false) -> KPHold {
        let hold = KPHold()
        let seam: @MainActor (String) async -> Void = { rid in if rid == id { await hold.wait() } }
        if commit { PhoneSignIn.beforeCommitForTesting = seam } else { PhoneSignIn.beforeWorkForTesting = seam }
        return hold
    }

    // MARK: Requests

    func siSignIn(_ id: String, _ action: String, address: String? = nil, attempt: String? = nil,
                  login: (client: String, generation: Int64)? = nil, route: String = "official") -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id)), .init("action", .string(action))]
        if let address { members.append(.init("address", .string(address))) }
        if let attempt { members.append(.init("expect", .object([.init("attempt", .string(attempt))]))) }
        if let login {
            members.append(.init("expect", .object([.init("route", .string(route)), .init("client", .string(login.client)),
                                                    .init("generation", .integer(login.generation))])))
        }
        return try? ControlMessage(.signIn, members)
    }

    func siComputer(_ id: String, _ action: String, generation: Int64, route: String = "computer") -> ControlMessage? {
        try? ControlMessage(.computerLogin, [.init("id", .string(id)), .init("action", .string(action)),
                                             .init("expect", .object([.init("route", .string(route)), .init("generation", .integer(generation))]))])
    }

    func siRemove(_ id: String, provider: String? = nil, server: String? = nil, revision: String) -> ControlMessage? {
        var members: [LinkJSON.Member] = [.init("id", .string(id))]
        if let provider { members.append(.init("provider", .string(provider))) }
        if let server { members.append(.init("server", .string(server))) }
        members.append(.init("expect", .object([.init("revision", .string(revision))])))
        return try? ControlMessage(.removal, members)
    }

    // MARK: Answers

    /// A member of a result's state (text or number, as text).
    func siState(_ result: KPResult?, _ name: String) -> String? {
        guard let text = result?.state, let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let value = object[name] else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    /// The plain texts (not control messages) a phone was shown.
    func siTexts(_ phone: TransportPhone) -> [String] {
        phone.reports.shown.map(\.text).filter { (try? ControlMessage(content: $0)) == nil }
    }

    /// The official login as the store has it: its registration
    /// fingerprint and its generation as the app sees it.
    func siOfficialLogin() -> (client: String, generation: Int64, raw: String)? {
        let store = SIWCStore.resolved()
        guard let clientId = SIWCSurface.savedTarget(store), let record = (try? store.readTokens())??.record(clientId),
              let token = PhoneLoginGeneration.token(record.generation) else { return nil }
        return (SIWCEndpoint.registrationFingerprint(clientId: clientId), token, record.generation)
    }

    func siComputerGeneration() -> (token: Int64, raw: String)? {
        guard let state = try? SubscriptionAuthStore().read(), let token = PhoneLoginGeneration.token(state.generation) else { return nil }
        return (token, state.generation)
    }

    /// The `providers` section's ChatGPT entry, as the phone read it.
    func siChatGPTState(_ phone: TransportPhone, _ id: String) async -> String {
        let entry = await kpProviderState(phone, id, "chatgpt")
        return LinkJSON.object(entry.sorted { $0.key < $1.key }.map { .init($0.key, $0.value) }).encoded()
    }

    // MARK: manager-signin

    func s9bSignIn() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        await siClean(saved); await siStartFinish(saved)
        await siClean(saved); await siCancelAndElsewhere(saved)
        await siClean(saved); await siElsewhereRePaired(saved)
        await siClean(saved); await siRemovedWhileExchanging(saved)
        await s9bSignInRound1(saved)
        await siClean(saved)
    }

    /// SI10: the phone that sent `finish` is removed while the address is
    /// being exchanged: the authority check after the exchange cancels the
    /// sign-in (Briglia is not switched to it) and nobody is told a result.
    /// (It never depended on the `finish` watcher, cleanup only since S9b
    /// correction round 1 and removed in stage S10.)
    private func siRemovedWhileExchanging(_ saved: [String: String]) async {
        let manager = await fresh()
        let codes = SICodes()
        _ = siFlow(manager, codes)
        let hold = KPHold()
        SIWCFlow.shared.exchange = { _, attempt, code, clientId in
            codes.add(code)
            await hold.wait()
            return SIWCSignInResult(clientId: clientId, newRegistration: attempt.newRegistration, tokens: SIWCSelftest.tokens("s9b-si10"),
                                    claims: SIWCSelftest.claims(sub: "sub-s9b-si10"))
        }
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("SI10 a phone paired", false); return }
        await kpSend(phone, siSignIn("si10a", "start"))
        let started = await kpAwait(phone, "si10a")
        guard let attempt = siState(started, "attempt"), let url = siState(started, "url") else { log.check("SI10 a sign-in started", false); return }
        await kpSend(phone, siSignIn("si10", "finish", address: SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: "SI10-CODE"), attempt: attempt))
        let held = await transportEventually(10) { hold.entered }
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        await transportPause(0.4)
        hold.released = true
        let ended = await transportEventually(15) { service.requestsInFlightForTesting == 0 && !SIWCFlow.shared.isWaiting
            && !["finishing", "cancelling"].contains(SIWCFlow.shared.status.state) }
        await transportPause(0.5)
        log.check("SI10 the phone that sent `finish` is removed while its address is being exchanged: the request's authority, checked after the exchange, cancels the sign-in (Briglia is not switched to it; the local test model stays in use) and nobody is shown a result",
                  held && removed && ended && rsLocalModel() && KeychainHelper.load(key: ChatGPTRoute.routeKey) != "siwc" && kpResults(phone, "si10").isEmpty,
                  "held \(held) removed \(removed) ended \(ended) route \(KeychainHelper.load(key: ChatGPTRoute.routeKey) ?? "none") state \(SIWCFlow.shared.status.state) results \(kpResults(phone, "si10"))")
    }

    /// SI0–SI6: start (paste mode), the attempt in `state`, a finish with
    /// another attempt, a malformed address, the right one; `status`.
    private func siStartFinish(_ saved: [String: String]) async {
        let manager = await fresh()
        let codes = SICodes()
        let fake = siFlow(manager, codes)
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("SI0 a phone paired", false); return }
        log.check("SI0 every sign-in request of this group is answered in this process (the OAuth fake, the code exchange), the flow opens no local listener, and the local test model runs",
                  SIWCAuthClient.sendOverride != nil && !SIWCFlow.shared.startListener && rsLocalModel())
        let requests0 = requests
        let legacyBefore = (try? SubscriptionAuthStore().read())?.pendingLogin

        await kpSend(phone, siSignIn("si1", "start"))
        let started = await kpAwait(phone, "si1")
        let attempt = siState(started, "attempt")
        let url = siState(started, "url") ?? ""
        let flow = SIWCFlow.shared
        log.check("SI1 `siwc start` from the phone: a waiting sign-in in paste mode (never a browser on the computer); the result carries the sign-in link and the attempt id, the opt-in is saved, the older login's device flow is not touched, and no model was asked anything",
                  started?.ok == true && started?.code == "waiting" && flow.isWaiting && flow.status.mode == .paste
                    && attempt != nil && attempt == flow.status.pending && url.hasPrefix(SIWCEndpoint.authorizeURL)
                    && siState(started, "mode") == "paste" && SIWCSurface.optedIn(KeychainHelper.loadSnapshot())
                    && (try? SubscriptionAuthStore().read())?.pendingLogin == legacyBefore && requests == requests0,
                  "\(String(describing: started)) waiting \(flow.isWaiting) mode \(String(describing: flow.status.mode))")

        let listed = await siChatGPTState(phone, "si2")
        log.check("SI2 `state` lists the sign-in in progress with its attempt id (what `finish` and `cancel` name)",
                  attempt != nil && listed.contains("\"attempt\":\"\(attempt ?? "-")\"") && listed.contains("\"signin\""), listed)

        await kpSend(phone, siSignIn("si3", "finish", address: SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: "SI3-CODE"),
                                     attempt: UUID().uuidString))
        let stale = await kpAwait(phone, "si3")
        log.check("SI3 a `finish` that names another attempt is refused `stale`: the sign-in still waits and the address went nowhere (the exchange was not asked)",
                  stale?.ok == false && stale?.code == "stale" && flow.isWaiting && codes.all.isEmpty, "\(String(describing: stale)) codes \(codes.all.count)")

        await kpSend(phone, siSignIn("si4", "finish", address: "http://localhost:1/nothing-here", attempt: attempt))
        let bad = await kpAwait(phone, "si4")
        log.check("SI4 a `finish` whose address is not this sign-in's callback is refused `bad_address`: the sign-in still waits, nothing was exchanged",
                  bad?.ok == false && bad?.code == "bad_address" && flow.isWaiting && codes.all.isEmpty, "\(String(describing: bad))")

        let shownBefore = siTexts(phone).count
        let code = "SI5-" + UUID().uuidString
        await kpSend(phone, siSignIn("si5", "finish", address: SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: code), attempt: attempt))
        let done = await kpAwait(phone, "si5", 30)
        let acked = await transportEventually(10) { self.kpOutcomes(phone, "si5").last == "result" }
        await transportPause(0.5)
        let stored = KeychainHelper.loadSnapshot()
        log.check("SI5 the right `finish`: the address reaches the sign-in (one exchange, with its code), the login is saved and Briglia switches to it at once (`applied`, idle); the result carries no address and no code, and the app chat is not also sent the sign-in's own end notice",
                  done?.ok == true && done?.code == "applied" && codes.all == [code] && stored[ChatGPTRoute.routeKey] == "siwc"
                    && !flow.isWaiting && !(done?.state ?? "").contains(code)
                    && siTexts(phone).count == shownBefore && acked,
                  "\(String(describing: done)) codes \(codes.all.count) route \(stored[ChatGPTRoute.routeKey] ?? "none") texts \(siTexts(phone).dropFirst(shownBefore))")

        let answered = service.checkCountsForTesting.answered
        await kpSend(phone, siSignIn("si6", "status"))
        let status = await kpAwait(phone, "si6")
        let login = siOfficialLogin()
        log.check("SI6 `siwc status` asks (no record, no number: answered as a check is): it lists the official login with its registration and its generation as `use` and `logout` name them",
                  status?.ok == true && status?.code == "status" && login != nil
                    && (status?.state ?? "").contains("\"client\":\"\(login?.client ?? "-")\"")
                    && (status?.state ?? "").contains("\"generation\":\(login?.generation ?? -1)")
                    && service.checkCountsForTesting.answered == answered + 1 && kpOutcomes(phone, "si6").isEmpty,
                  "\(String(describing: status)) answered \(answered)→\(service.checkCountsForTesting.answered) outcomes \(kpOutcomes(phone, "si6"))")
        _ = fake
    }

    /// SI7–SI8: `cancel` names its attempt; a sign-in a phone started that
    /// ends elsewhere is reported to the app chat.
    private func siCancelAndElsewhere(_ saved: [String: String]) async {
        let manager = await fresh()
        let codes = SICodes()
        _ = siFlow(manager, codes)
        guard let phone = await pair(manager) else { log.check("SI7 a phone paired", false); return }
        let flow = SIWCFlow.shared
        await kpSend(phone, siSignIn("si7a", "start"))
        let started = await kpAwait(phone, "si7a")
        let attempt = siState(started, "attempt")
        await kpSend(phone, siSignIn("si7b", "cancel", attempt: UUID().uuidString))
        let wrong = await kpAwait(phone, "si7b")
        let stillWaiting = flow.isWaiting
        await kpSend(phone, siSignIn("si7c", "cancel", attempt: attempt))
        let cancelled = await kpAwait(phone, "si7c")
        await transportPause(0.5)
        log.check("SI7 `cancel` naming another attempt is refused `stale` and the sign-in keeps waiting; naming its own attempt it cancels it (and a phone's own cancel is not also reported as a notice)",
                  wrong?.code == "stale" && stillWaiting && cancelled?.ok == true && cancelled?.code == "cancelled" && !flow.isWaiting
                    && siTexts(phone).isEmpty,
                  "\(String(describing: wrong)) \(String(describing: cancelled)) texts \(siTexts(phone))")

        await kpSend(phone, siSignIn("si8a", "start"))
        let second = await kpAwait(phone, "si8a")
        let sent0 = manager.phoneLink?.boundNoticeCountsForTesting.sent ?? -1
        // Ended on the computer, as `/subscription cancel` does.
        _ = await flow.cancel()
        let told = await transportEventually(10) { self.siTexts(phone).contains(PhoneSignInText.end(SIWCFlow.Status(outcome: "cancelled"), PhoneSignInText.language())) }
        log.check("SI8 a sign-in a phone started that ends elsewhere (cancelled on the computer): its end is told to the app chat, once, bound to the app chat it was started from",
                  second?.code == "waiting" && told && siTexts(phone).filter { $0 == PhoneSignInText.end(SIWCFlow.Status(outcome: "cancelled"), PhoneSignInText.language()) }.count == 1
                    && manager.phoneLink?.boundNoticeCountsForTesting.sent == sent0 + 1,
                  "texts \(siTexts(phone)) sent \(sent0)→\(manager.phoneLink?.boundNoticeCountsForTesting.sent ?? -1)")

        await siCancelLoses(manager, phone)
    }

    struct SIExchangeFailure: Error {}

    /// AI16g (0.2.80): a phone's `cancel` while its attempt is finishing
    /// reports what actually ended it: a cancellation that wins is
    /// `cancelled`; one that loses to an exchange that fails reports that
    /// failure; one that loses to an activation already decided reports
    /// `applied`. One outcome each, no separate end notice.
    private func siCancelLoses(_ manager: ConversationManager, _ phone: TransportPhone) async {
        let flow = SIWCFlow.shared
        let gate = SIWCSelftest.SeamGate()
        let realExchange = flow.exchange
        let realCommit = flow.commitActivation
        defer { flow.exchange = realExchange; flow.commitActivation = realCommit; gate.releaseAll() }
        func finishing(_ label: String) async -> (attempt: String, paste: Task<String, Never>)? {
            await kpSend(phone, siSignIn("\(label)a", "start"))
            let started = await kpAwait(phone, "\(label)a")
            guard started?.code == "waiting", let attempt = siState(started, "attempt"), let url = flow.status.url else { return nil }
            let paste = Task { @MainActor in await flow.paste(SIWCSelftest.callbackURL(SIWCFlow.Status(url: url), code: "\(label)-" + UUID().uuidString)) }
            return (attempt, paste)
        }
        // Losing to an exchange that fails.
        gate.hold("exchange")
        flow.exchange = { _, _, _, _ in
            await gate.arrive("exchange")
            throw SIExchangeFailure()
        }
        let textsBefore = siTexts(phone).count
        guard let first = await finishing("si16ga") else { return log.check("AI16g: a finishing attempt (exchange)", false) }
        _ = await transportEventually(10) { await MainActor.run { gate.isWaiting("exchange") } }
        await kpSend(phone, siSignIn("si16gac", "cancel", attempt: first.attempt))
        await transportPause(0.3)
        gate.release("exchange")
        _ = await first.paste.value
        let lostToFailure = await kpAwait(phone, "si16gac", 30)
        await transportPause(0.5)
        log.check("AI16g a phone's cancel that loses to an exchange that fails → that failure's code (not cancelled, not ok), and no separate end notice",
                  lostToFailure?.ok == false && lostToFailure?.code != "cancelled" && lostToFailure?.code != nil
                    && (lostToFailure?.state ?? "").contains("\"state\":\"failed\"") && siTexts(phone).count == textsBefore,
                  "\(String(describing: lostToFailure)) texts \(siTexts(phone).dropFirst(textsBefore))")
        // Losing to an activation held after its successful decision.
        flow.exchange = realExchange
        gate.hold("activated")
        flow.commitActivation = { change, check in
            let decided = await realCommit(change, check)
            await gate.arrive("activated")
            return decided
        }
        guard let second = await finishing("si16gb") else { return log.check("AI16g: a finishing attempt (activation)", false) }
        _ = await transportEventually(10) { await MainActor.run { gate.isWaiting("activated") } }
        await kpSend(phone, siSignIn("si16gbc", "cancel", attempt: second.attempt))
        await transportPause(0.3)
        gate.release("activated")
        _ = await second.paste.value
        let lostToActivation = await kpAwait(phone, "si16gbc", 30)
        await transportPause(0.5)
        log.check("AI16g a phone's cancel that loses to an activation already decided → applied (ok), and no separate end notice",
                  lostToActivation?.ok == true && lostToActivation?.code == "applied" && siTexts(phone).count == textsBefore,
                  "\(String(describing: lostToActivation)) texts \(siTexts(phone).dropFirst(textsBefore))")
    }

    /// SI9: the phone that started a sign-in is removed and another is
    /// paired; when the sign-in ends, neither is told.
    private func siElsewhereRePaired(_ saved: [String: String]) async {
        let manager = await fresh()
        let codes = SICodes()
        _ = siFlow(manager, codes)
        guard let first = await pair(manager, deviceName: "First") else { log.check("SI9 a phone paired", false); return }
        await kpSend(first, siSignIn("si9a", "start"))
        let started = await kpAwait(first, "si9a")
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        guard let second = await pair(manager, deviceName: "Second") else { log.check("SI9 a second phone paired", false); return }
        let refused0 = manager.phoneLink?.boundNoticeCountsForTesting.refused ?? -1
        _ = await SIWCFlow.shared.cancel()
        let counted = await transportEventually(10) { (manager.phoneLink?.boundNoticeCountsForTesting.refused ?? -1) > refused0 }
        await transportPause(0.5)
        log.check("SI9 the phone that started a sign-in is removed and a new one paired: when the sign-in ends its notice goes to nobody (the app chat is another destination now), the new phone is not told and the attempt counts as refused at the send",
                  started?.code == "waiting" && removed && counted && !siTexts(second).contains(PhoneSignInText.end(SIWCFlow.Status(outcome: "cancelled"), PhoneSignInText.language()))
                    && !siTexts(first).contains(PhoneSignInText.end(SIWCFlow.Status(outcome: "cancelled"), PhoneSignInText.language())),
                  "removed \(removed) counted \(counted) second \(siTexts(second)) first \(siTexts(first))")
    }

    // MARK: manager-signin-login

    func s9bLogins() async {
        ConversationManager.phoneSecurityNoticesMutedForTesting = true
        let saved = KeychainHelper.loadSnapshot()
        await siClean(saved); await slUseOfficial(saved)
        await siClean(saved); await slLogoutOfficial(saved)
        await siClean(saved); await slLogoutRevoked(saved)
        await siClean(saved); await slComputer(saved)
        await siClean(saved); await slNeverStarted()
        await siClean(saved)
    }

    /// SL1–SL3: `siwc use` with the login's own basis, a stale generation,
    /// and the same account signing in again while the request waits.
    private func slUseOfficial(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        guard await rsSIWCFixture("SL1", legacy: false, active: false, saved: saved), let login = siOfficialLogin() else {
            log.check("SL1 a saved Sign in with ChatGPT login, not in use", false); return
        }
        guard let phone = await pair(manager) else { log.check("SL1 a phone paired", false); return }
        let store = auStore()
        await kpSend(phone, siSignIn("sl2", "use", login: (login.client, login.generation &+ 1)))
        let stale = await kpAwait(phone, "sl2")
        log.check("SL2 `siwc use` naming another login generation is refused `stale`; nothing changes",
                  stale?.code == "stale" && auStore() == store && rsLocalModel(), "\(String(describing: stale))")

        await kpSend(phone, siSignIn("sl1", "use", login: (login.client, login.generation)))
        let used = await kpAwait(phone, "sl1")
        var siwc = false
        if case .siwc = ChatGPTRoute.resolve(stored: KeychainHelper.loadSnapshot()) { siwc = true }
        log.check("SL1 `siwc use` naming the official login (route, registration, generation): Briglia uses it (`applied`, idle)",
                  used?.ok == true && used?.code == "applied" && siwc && ProviderProfiles.activeProfile() == .chatgpt, "\(String(describing: used))")

        // SL3: the same account signs in again while the request waits.
        await sgRestore(saved.merging(KeychainHelper.loadSnapshot().filter { SIWCSelection.selectionKeys.contains($0.key) }) { _, new in new })
        guard rsLocalModel(), let before = siOfficialLogin() else { log.check("SL3 the local test model in use again", false); return }
        let hold = siHold("sl3", commit: true)
        await kpSend(phone, siSignIn("sl3", "use", login: (before.client, before.generation)))
        let held = await transportEventually(10) { hold.entered }
        // The same account (same registration, same fingerprint) signs in
        // again: a new generation in the sign-in store. Its login is saved,
        // not switched to: the settings are put back exactly as they were,
        // so only the store's generation differs from what the request was
        // prepared from (not a settings-key conflict).
        let keep = KeychainHelper.loadSnapshot()
        _ = try? await SIWCSelftest.liveSelection(clientId: "oaiappS8SL1", sub: "sub-s8-SL1")
        await sgRestore(keep)
        let again = siOfficialLogin()
        hold.released = true
        let refused = await kpAwait(phone, "sl3")
        log.check("SL3 the same account signs in again (saved, not switched to; the settings unchanged) while a `siwc use` waits after its basis was read: the settings writer checks the login generation it was prepared from and refuses; the phone is told `stale`, the local model stays in use",
                  held && again?.client == before.client && again?.generation != before.generation && refused?.code == "stale" && rsLocalModel(),
                  "held \(held) same client \(again?.client == before.client) new gen \(again?.generation != before.generation) \(String(describing: refused))")
    }

    /// SL4–SL5: `siwc logout` stale after the same account signed in again;
    /// with the right basis it signs out (revoked at the OAuth fake).
    private func slLogoutOfficial(_ saved: [String: String]) async {
        let manager = await fresh()
        let fake = siFlow(manager, SICodes())
        guard await rsSIWCFixture("SL4", legacy: false, active: false, saved: saved), let old = siOfficialLogin() else {
            log.check("SL4 a saved Sign in with ChatGPT login", false); return
        }
        guard let phone = await pair(manager) else { log.check("SL4 a phone paired", false); return }
        // The same account signs in again before the request is delivered.
        _ = try? await SIWCSelftest.liveSelection(clientId: "oaiappS8SL4", sub: "sub-s8-SL4")
        await sgRestore(saved.merging(KeychainHelper.loadSnapshot().filter { SIWCSelection.selectionKeys.contains($0.key) }) { _, new in new })
        guard let now = siOfficialLogin(), now.client == old.client, now.generation != old.generation else {
            log.check("SL4 the same registration signed in again", false); return
        }
        let revoked0 = fake.revoked.count
        await kpSend(phone, siSignIn("sl4", "logout", login: (old.client, old.generation)))
        let stale = await kpAwait(phone, "sl4")
        log.check("SL4 a `siwc logout` issued before the same account signed in again (same registration fingerprint, new generation) is refused `stale` on its first delivery: the new login stays, nothing is revoked",
                  stale?.code == "stale" && siOfficialLogin()?.generation == now.generation && fake.revoked.count == revoked0
                    && SIWCSurface.info().login == "signed_in", "\(String(describing: stale)) login \(SIWCSurface.info().login)")

        await kpSend(phone, siSignIn("sl5", "logout", login: (now.client, now.generation)))
        let out = await kpAwait(phone, "sl5", 30)
        log.check("SL5 `siwc logout` naming the login as it is: signed out (`applied`), its tokens revoked at the OAuth fake, the login no longer usable",
                  out?.ok == true && out?.code == "applied" && fake.revoked.count > revoked0 && SIWCSurface.info().login != "signed_in",
                  "\(String(describing: out)) revoked \(revoked0)→\(fake.revoked.count) login \(SIWCSurface.info().login)")
    }

    /// SL6: the phone is removed while its `siwc logout` is held just
    /// before the logout's commit is entered (the hold sits in the writer
    /// access, before `commitSIWCLogout`; not inside the writer's wait for
    /// its token, Codex S9b round 1 note): the writer's last decision before
    /// it interrupts anything checks the request's authority; nothing is
    /// signed out.
    private func slLogoutRevoked(_ saved: [String: String]) async {
        let manager = await fresh()
        let fake = siFlow(manager, SICodes())
        guard await rsSIWCFixture("SL6", legacy: false, active: false, saved: saved), let login = siOfficialLogin() else {
            log.check("SL6 a saved Sign in with ChatGPT login", false); return
        }
        guard let phone = await pair(manager), let service = manager.phoneLink else { log.check("SL6 a phone paired", false); return }
        let hold = siHold("sl6", commit: true)
        let revoked0 = fake.revoked.count
        await kpSend(phone, siSignIn("sl6", "logout", login: (login.client, login.generation)))
        let held = await transportEventually(10) { hold.entered }
        let removed = manager.pairedPhoneEntries()?.first.map { manager.removePhone($0.id, erase: false).ok } ?? false
        hold.released = true
        let ended = await transportEventually(10) { service.requestsInFlightForTesting == 0 }
        await transportPause(0.5)
        log.check("SL6 the phone is removed while its `siwc logout` is held just before the logout's commit is entered: the writer checks the request's authority as its last decision before interrupting anything; nothing is signed out or revoked and nobody is told",
                  held && removed && ended && SIWCSurface.info().login == "signed_in" && fake.revoked.count == revoked0 && kpResults(phone, "sl6").isEmpty,
                  "held \(held) removed \(removed) ended \(ended) login \(SIWCSurface.info().login) revoked \(revoked0)→\(fake.revoked.count)")
    }

    /// SL7–SL9: the older route's login, `use` and `logout` only.
    private func slComputer(_ saved: [String: String]) async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        guard await rsSIWCFixture("SL7", legacy: true, active: false, saved: saved), let legacy = siComputerGeneration() else {
            log.check("SL7 a computer (older route) ChatGPT login and a Sign in with ChatGPT selection saved", false); return
        }
        guard let phone = await pair(manager) else { log.check("SL7 a phone paired", false); return }
        let listed = await siChatGPTState(phone, "sl7s")
        log.check("SL7s `state` lists the computer login with its route and its generation as the app names them",
                  listed.contains("\"route\":\"computer\"") && listed.contains("\"generation\":\(legacy.token)"), listed)
        let store = auStore()
        await kpSend(phone, siComputer("sl8", "use", generation: legacy.token &+ 1))
        let stale = await kpAwait(phone, "sl8")
        log.check("SL8 `chatgpt_computer_login use` naming another generation is refused `stale`; nothing changes",
                  stale?.code == "stale" && auStore() == store && rsLocalModel(), "\(String(describing: stale))")

        await kpSend(phone, siComputer("sl7", "use", generation: legacy.token))
        let used = await kpAwait(phone, "sl7")
        let stored = KeychainHelper.loadSnapshot()
        log.check("SL7 `chatgpt_computer_login use` with its generation: ChatGPT on the computer login is in use (the Sign in with ChatGPT selection keys are gone in the same change), `applied`",
                  used?.ok == true && used?.code == "applied" && ProviderProfiles.activeProfile() == .chatgpt
                    && ChatGPTRoute.resolve(stored: stored) == .legacy && stored[ProviderProfiles.subscriptionGenerationKey] == legacy.raw,
                  "\(String(describing: used)) route \(ChatGPTRoute.resolve(stored: stored))")

        await sgRestore(saved)
        await kpSend(phone, siComputer("sl9", "logout", generation: legacy.token))
        let out = await kpAwait(phone, "sl9")
        let state = try? SubscriptionAuthStore().read()
        log.check("SL9 `chatgpt_computer_login logout` with its generation: the computer login is signed out on this computer (`applied`)",
                  out?.ok == true && out?.code == "applied" && state?.credential == nil, "\(String(describing: out)) credential \(state?.credential != nil)")
    }

    /// SL10: the older login can never be started by a phone request.
    private func slNeverStarted() async {
        let manager = await fresh()
        _ = siFlow(manager, SICodes())
        guard let phone = await pair(manager) else { log.check("SL10 a phone paired", false); return }
        let codec = (try? ControlMessage(.computerLogin, [.init("id", .string("x")), .init("action", .string("start")),
                                                          .init("expect", .object([.init("route", .string("computer")), .init("generation", .integer(1))]))])) == nil
        let siwcLegacy = (try? ControlMessage(.signIn, [.init("id", .string("y")), .init("action", .string("legacy"))])) == nil
        await sgCommand(phone, "sl10c", "/subscription login legacy")
        let command = await sgAwaitResult(phone, "sl10c")
        let pending = (try? SubscriptionAuthStore().read())?.pendingLogin
        log.check("SL10 the older login can never be started from the phone: the codec has no `start` for `chatgpt_computer_login` and no older-route action for `siwc`, and `/subscription` is not in the command table (`unknown_command`); no device login is pending",
                  codec && siwcLegacy && command?.code == PhoneCommandTable.unknownCommand && pending == nil,
                  "codec \(codec) siwc \(siwcLegacy) command \(String(describing: command)) pending \(pending ?? "none")")
    }
}
